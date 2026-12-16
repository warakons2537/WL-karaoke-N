// Separator.swift — AI แยกเสียงร้อง (HTDemucs ที่ฝึกเฉพาะเสียงร้อง) ผ่าน ONNX Runtime
// "AI 2 รอบ": รอบที่ 2 สลับซ้ายขวาและกลับเฟส แล้วเฉลี่ยกับรอบแรก (เหมือนส่วนขยาย)
import CSupport
import Foundation

struct SepError: Error, CustomStringConvertible { let description: String }

final class Separator {
  static let VOCALS = 3   // ลำดับแหล่งเสียงของ htdemucs: drums, bass, other, vocals
  enum Mode: Int, CaseIterable { case cpu = 0, coremlAll = 1, coremlGPU = 2
    var label: String { switch self { case .cpu: return "CPU"; case .coremlAll: return "CoreML"; case .coremlGPU: return "CoreML GPU" } }
  }

  let mode: Mode
  private let sess: OpaquePointer
  private let fft = FFT4096()
  private var inNames = ["mix", "mag"], outNames = ["x", "xt"]
  private var xBuf = [Float](repeating: 0, count: 16 * DSP.P)
  private var xtBuf = [Float](repeating: 0, count: 8 * DSP.SEG)

  init(modelPath: String, mode: Mode, cacheDir: String?) throws {
    var err = [CChar](repeating: 0, count: 1024)
    let threads = max(2, ProcessInfo.processInfo.activeProcessorCount - 2)
    guard let s = wl_ort_open(modelPath, Int32(mode.rawValue), cacheDir, Int32(threads), &err, err.count) else {
      throw SepError(description: String(cString: err))
    }
    sess = s
    self.mode = mode
    // ใช้ชื่อจริงในไฟล์ ถ้ามี
    var names: [String] = []
    for i in 0..<2 { var b = [CChar](repeating: 0, count: 128); if wl_ort_name(s, 0, Int32(i), &b, b.count) > 0 { names.append(String(cString: b)) } }
    if names.count == 2 { inNames = names.contains("mix") && names.contains("mag") ? ["mix", "mag"] : names }
    names = []
    for i in 0..<4 { var b = [CChar](repeating: 0, count: 128); if wl_ort_name(s, 1, Int32(i), &b, b.count) > 0 { names.append(String(cString: b)) } }
    if !(names.contains("x") && names.contains("xt")) && names.count >= 2 { outNames = [names[0], names[1]] }
  }
  deinit { wl_ort_close(sess) }

  /// รันโมเดลหนึ่งรอบ → เสียงร้อง (planar L,R ยาว SEG ต่อช่อง)
  private func vocals(mix: [Float], mag: [Float]) throws -> [Float] {
    var err = [CChar](repeating: 0, count: 1024)
    let s0: [Int64] = [1, 2, Int64(DSP.SEG)]
    let s1: [Int64] = [1, 4, Int64(DSP.NBIN), Int64(DSP.NFR)]
    let rc = wl_ort_run2(sess, inNames[0], mix, s0, 3, inNames[1], mag, s1, 4,
                         outNames[0], &xBuf, xBuf.count, outNames[1], &xtBuf, xtBuf.count, &err, err.count)
    if rc != 0 { throw SepError(description: String(cString: err)) }
    var voc = [Float](repeating: 0, count: 2 * DSP.SEG)
    xBuf.withUnsafeBufferPointer { x in
      voc.withUnsafeMutableBufferPointer { v in
        for c in 0..<2 {
          let o = v.baseAddress! + c * DSP.SEG
          STFT.inverse(x.baseAddress!, src: Separator.VOCALS, ch: c, o, fft: fft)
          let tb = (Separator.VOCALS * 2 + c) * DSP.SEG
          for i in 0..<DSP.SEG { o[i] += xtBuf[tb + i] }
        }
      }
    }
    return voc
  }

  struct Result { var voc: [Float]; var accomp: [Float]; var passTime: Double }

  /// แยกหนึ่งช่วง (mix planar ยาว 2*SEG) ; tta = แยก 2 รอบ ; clean = ตัดเข้ม
  func separate(mix: [Float], tta: Bool, clean: Bool = true) throws -> Result {
    let P = DSP.P, SEG = DSP.SEG
    var mag = [Float](repeating: 0, count: 4 * P)
    mix.withUnsafeBufferPointer { m in mag.withUnsafeMutableBufferPointer { STFT.forward(m.baseAddress!, $0.baseAddress!, fft: fft) } }
    let t0 = Date()
    var voc = try vocals(mix: mix, mag: mag)
    let pass = Date().timeIntervalSince(t0)
    if !voc.allSatisfy({ $0.isFinite }) { throw SepError(description: "AI ให้ค่าผิดปกติ (NaN)") }
    if tta {
      var mix2 = [Float](repeating: 0, count: 2 * SEG), mag2 = [Float](repeating: 0, count: 4 * P)
      for i in 0..<SEG { mix2[i] = -mix[SEG + i]; mix2[SEG + i] = -mix[i] }
      for i in 0..<(2 * P) { mag2[i] = -mag[2 * P + i]; mag2[2 * P + i] = -mag[i] }
      let v2 = try vocals(mix: mix2, mag: mag2)
      if !v2.allSatisfy({ $0.isFinite }) { throw SepError(description: "AI ให้ค่าผิดปกติ (NaN)") }
      // สลับกลับให้ตรงกับรอบแรก แล้วเฉลี่ย
      for i in 0..<SEG {
        voc[i] = 0.5 * (voc[i] - v2[SEG + i])
        voc[SEG + i] = 0.5 * (voc[SEG + i] - v2[i])
      }
    }
    var acc: [Float]
    if clean {
      acc = Clean.accomp(mix: mix, voc: voc, mixSpec: mag, fft: fft)
      // ถ้าตัดเข้มกินดนตรีมากเกินไป ใช้ผลปกติแทน (เหมือนส่วนขยาย)
      var eMix: Float = 0, eAcc: Float = 0, eCl: Float = 0
      var i = 0
      while i < mix.count { let a = mix[i]; eMix += a * a; let b = a - voc[i]; eAcc += b * b; eCl += acc[i] * acc[i]; i += 4 }
      if eMix / Float(mix.count / 4) > 1e-4 && eCl < 0.2 * eAcc { acc = zip(mix, voc).map { $0 - $1 } }
    } else {
      acc = zip(mix, voc).map { $0 - $1 }
    }
    return Result(voc: voc, accomp: acc, passTime: pass)
  }

  /// เพลงจำลองสำหรับตรวจว่า AI ทำงานถูก (ไม่ได้ค่า NaN) และจับเวลา
  static func testMix() -> [Float] {
    let SEG = DSP.SEG
    var mix = [Float](repeating: 0, count: 2 * SEG)
    var seed: UInt32 = 1
    func rnd() -> Float { seed = seed &* 1103515245 &+ 12345; return Float(seed) / 4294967296 - 0.5 }
    for i in 0..<SEG {
      let t = Double(i) / 44100, env = 0.6 + 0.4 * sin(2 * .pi * 2 * t)
      let s = Float(0.35 * sin(2 * .pi * 110 * t) + 0.25 * env * sin(2 * .pi * 880 * t + 2 * sin(2 * .pi * 5 * t)))
      mix[i] = s + 0.1 * rnd(); mix[SEG + i] = 0.9 * s + 0.1 * rnd()
    }
    return mix
  }
}
