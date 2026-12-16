// DSP.swift — STFT/iSTFT แบบเดียวกับ HTDemucs (ยกมาจาก dsp.js ของส่วนขยาย) และ "ตัดเข้ม"
// ค่าทุกตัวตรงกับ demucs (htdemucs): nfft 4096, hop 1024, ช่วงละ 343980 ตัวอย่าง (7.8 วินาที) ที่ 44.1 kHz
import Accelerate
import Foundation

enum DSP {
  static let SR = 44100
  static let SEG = 343980
  static let NFFT = 4096
  static let HL = 1024
  static let NBIN = 2048
  static let NFR = 336
  static let PAD = (HL / 2) * 3          // 1536
  static let NFR_PAD = NFR + 4
  static let OFF = PAD + NFFT / 2        // 3584
  static let SCALE = Float(1.0 / sqrt(Double(NFFT)))
  static let P = NBIN * NFR              // จำนวนช่องในสเปกตรัมหนึ่งแผ่น

  static let win: [Float] = (0..<NFFT).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(NFFT))) }
  static let env: [Float] = {
    let len = NFFT + HL * (NFR_PAD - 1)
    var e = [Double](repeating: 0, count: len)
    for j in 0..<NFR_PAD { for n in 0..<NFFT { e[j * HL + n] += Double(win[n] * win[n]) } }
    return e.map { Float($0) }
  }()
}

/// FFT ขนาด 4096 แบบจำนวนเชิงซ้อน (ใช้ซ้ำได้ แต่ห้ามใช้พร้อมกันหลายเธรด)
final class FFT4096 {
  let fwd: vDSP_DFT_Setup
  let inv: vDSP_DFT_Setup
  var ir = [Float](repeating: 0, count: DSP.NFFT), ii = [Float](repeating: 0, count: DSP.NFFT)
  var or = [Float](repeating: 0, count: DSP.NFFT), oi = [Float](repeating: 0, count: DSP.NFFT)
  init() {
    fwd = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(DSP.NFFT), .FORWARD)!
    inv = vDSP_DFT_zop_CreateSetup(fwd, vDSP_Length(DSP.NFFT), .INVERSE)!
  }
  deinit { vDSP_DFT_DestroySetup(fwd); vDSP_DFT_DestroySetup(inv) }
  func run(inverse: Bool) {
    vDSP_DFT_Execute(inverse ? inv : fwd, ir, ii, &or, &oi)
  }
}

enum STFT {
  /// สัญญาณช่วงหนึ่ง (planar: L แล้ว R ยาว SEG ต่อช่อง) → สเปกตรัม [1,4,2048,336] แบบ L.re, L.im, R.re, R.im
  static func forward(_ mix: UnsafePointer<Float>, _ out: UnsafeMutablePointer<Float>, fft: FFT4096) {
    let SEG = DSP.SEG, NFFT = DSP.NFFT, NFR = DSP.NFR, NBIN = DSP.NBIN, HL = DSP.HL, PAD = DSP.PAD
    let w = DSP.win, sc = DSP.SCALE
    for c in 0..<2 {
      let x = mix + c * SEG
      let bRe = (c * 2) * NBIN * NFR, bIm = (c * 2 + 1) * NBIN * NFR
      for t in 0..<NFR {
        let start = (t + 2) * HL - NFFT / 2
        for n in 0..<NFFT {
          var j = start + n - PAD
          if j < 0 { j = -j } else if j >= SEG { j = 2 * (SEG - 1) - j }
          fft.ir[n] = x[j] * w[n]
          fft.ii[n] = 0
        }
        fft.run(inverse: false)
        for k in 0..<NBIN {
          out[bRe + k * NFR + t] = fft.or[k] * sc
          out[bIm + k * NFR + t] = fft.oi[k] * sc
        }
      }
    }
  }

  /// สเปกตรัม x (แหล่งที่ src จากผลรูป [1,S,4,2048,336]) ช่อง c → คลื่นเสียงยาว SEG เขียนลง out
  static func inverse(_ x: UnsafePointer<Float>, src: Int, ch c: Int, _ out: UnsafeMutablePointer<Float>, fft: FFT4096) {
    let SEG = DSP.SEG, NFFT = DSP.NFFT, NFR = DSP.NFR, NBIN = DSP.NBIN, HL = DSP.HL, OFF = DSP.OFF
    let w = DSP.win, sc = DSP.SCALE, env = DSP.env
    var acc = [Float](repeating: 0, count: SEG)
    let bRe = ((src * 4) + c * 2) * NBIN * NFR, bIm = ((src * 4) + c * 2 + 1) * NBIN * NFR
    for t in 0..<NFR {
      let j = t + 2
      for k in 0..<NBIN { fft.ir[k] = x[bRe + k * NFR + t]; fft.ii[k] = x[bIm + k * NFR + t] }
      fft.ii[0] = 0
      fft.ir[NBIN] = 0; fft.ii[NBIN] = 0
      for k in 1..<NBIN { fft.ir[NFFT - k] = fft.ir[k]; fft.ii[NFFT - k] = -fft.ii[k] }
      fft.run(inverse: true)
      let m0 = j * HL
      for n in 0..<NFFT {
        let i = m0 + n - OFF
        if i < 0 || i >= SEG { continue }
        acc[i] += fft.or[n] * sc * w[n]
      }
    }
    for i in 0..<SEG { out[i] = acc[i] / env[i + OFF] }
  }
}

/// "ตัดเข้ม" (เหมือนส่วนขยาย): เก็บเสียงร้องแหลมที่ยังหลุดอยู่ในดนตรี
/// ต่ำกว่า ~400 Hz ใช้ผลเดิม (เพลง − เสียงร้อง) สูงกว่า ~1.2 kHz ใช้หน้ากาก Wiener จากความแรงรวมซ้ายขวา
enum Clean {
  static let F0: Double = 400, F1: Double = 1200
  static func accomp(mix: [Float], voc: [Float], mixSpec: [Float], fft: FFT4096) -> [Float] {
    let SEG = DSP.SEG, NBIN = DSP.NBIN, NFR = DSP.NFR, P = DSP.P
    var acc = [Float](repeating: 0, count: 2 * SEG)
    vDSP.subtract(mix, voc, result: &acc)
    var A = [Float](repeating: 0, count: 4 * P), V = [Float](repeating: 0, count: 4 * P)
    acc.withUnsafeBufferPointer { a in A.withUnsafeMutableBufferPointer { STFT.forward(a.baseAddress!, $0.baseAddress!, fft: fft) } }
    voc.withUnsafeBufferPointer { v in V.withUnsafeMutableBufferPointer { STFT.forward(v.baseAddress!, $0.baseAddress!, fft: fft) } }
    var S = [Float](repeating: 0, count: 4 * P)
    for k in 0..<NBIN {
      let f = Double(k * DSP.SR) / Double(DSP.NFFT)
      let u = f <= F0 ? 0 : f >= F1 ? 1 : (f - F0) / (F1 - F0)
      let w = Float(0.5 - 0.5 * cos(Double.pi * u))
      for t in 0..<NFR {
        let i = k * NFR + t
        var pa: Float = 0, pv: Float = 0
        for ch in 0..<4 { let a = A[ch * P + i], v = V[ch * P + i]; pa += a * a; pv += v * v }
        let g: Float = pa + pv > 1e-20 ? pa / (pa + pv) : 1
        for ch in 0..<4 { S[ch * P + i] = w * g * mixSpec[ch * P + i] + (1 - w) * A[ch * P + i] }
      }
    }
    var out = [Float](repeating: 0, count: 2 * SEG)
    S.withUnsafeBufferPointer { s in
      out.withUnsafeMutableBufferPointer { o in
        STFT.inverse(s.baseAddress!, src: 0, ch: 0, o.baseAddress!, fft: fft)
        STFT.inverse(s.baseAddress!, src: 0, ch: 1, o.baseAddress! + SEG, fft: fft)
      }
    }
    // ขอบช่วง ~0.1 วินาที ข้อมูลความถี่ไม่ครบ ให้ค่อย ๆ กลับไปใช้ผลเดิม
    let E0 = 2048, E = 6144
    for c in 0..<2 {
      let o = c * SEG
      for i in 0..<E {
        let w: Float = i < E0 ? 0 : Float(i - E0) / Float(E - E0)
        out[o + i] = w * out[o + i] + (1 - w) * acc[o + i]
        let j = o + SEG - 1 - i
        out[j] = w * out[j] + (1 - w) * acc[j]
      }
    }
    return out
  }
}
