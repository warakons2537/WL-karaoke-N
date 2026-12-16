// AudioOut.swift — เล่นดนตรีที่ตัดเสียงร้องแล้วออกลำโพง พร้อมปรับคีย์ (AVAudioUnitTimePitch ของ macOS)
// ตำแหน่งที่เล่น = ตำแหน่งเสียงที่รับเข้ามาล่าสุด − ระยะช้า (lag) ; ถ้าเสียงยังไม่พร้อม จะหยุดรอ (lag เพิ่มเอง)
import AVFoundation
import CSupport
import Foundation

final class AudioOut {
  private let engine = AVAudioEngine()
  private let pitch = AVAudioUnitTimePitch()
  private var source: AVAudioSourceNode!
  private let capture: AudioStore
  private let out: AudioStore
  private let vocal: AudioStore?
  private let guidePtr = UnsafeMutablePointer<wl_atomic64>.allocate(capacity: 1)   // เสียงนักร้องนำทาง 0…100 %
  private var frac = 0.0       // ตำแหน่งเศษระหว่างตัวอย่าง (เล่นเร็ว/ช้าลงเล็กน้อยเพื่อปรับระยะช้า)
  private var rate = 1.0
  private var guideGain: Float = 0
  private let playPtr = UnsafeMutablePointer<wl_atomic64>.allocate(capacity: 1)
  private let targetPtr = UnsafeMutablePointer<wl_atomic64>.allocate(capacity: 1)  // lag เป้าหมาย (ตัวอย่าง)
  private let holdsPtr = UnsafeMutablePointer<wl_atomic64>.allocate(capacity: 1)
  private var started = false
  // สถานะในเธรดเล่นเสียง
  private var lagAvg: Double = 0
  private var sinceCheck = 0
  private var gain: Float = 0
  private var raised = 0     // เป้าหมายที่ถูกยกขึ้นหลังต้องหยุดรอ

  init(capture: AudioStore, out: AudioStore, vocal: AudioStore? = nil) {
    self.capture = capture
    self.out = out
    self.vocal = vocal
    guidePtr.initialize(to: wl_atomic64(v: 0))
    playPtr.initialize(to: wl_atomic64(v: -1))
    targetPtr.initialize(to: wl_atomic64(v: 0))
    holdsPtr.initialize(to: wl_atomic64(v: 0))
    let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(DSP.SR), channels: 2, interleaved: false)!
    source = AVAudioSourceNode(format: fmt) { [unowned self] _, _, frameCount, abl in
      self.render(Int(frameCount), UnsafeMutableAudioBufferListPointer(abl))
      return noErr
    }
    engine.attach(source)
    engine.attach(pitch)
    engine.connect(source, to: pitch, format: fmt)
    engine.connect(pitch, to: engine.mainMixerNode, format: fmt)
    pitch.bypass = true
  }
  deinit { playPtr.deallocate(); targetPtr.deallocate(); holdsPtr.deallocate(); guidePtr.deallocate() }

  /// เสียงนักร้องนำทาง (ไกด์) 0, 25, 50, 100 %
  func setGuide(_ percent: Int) { wl_atomic_store(guidePtr, Int64(max(0, min(100, percent)))) }

  /// ตำแหน่งที่กำลังเล่น (เลขตัวอย่างของเสียงที่รับเข้ามา) ; −1 = ยังไม่เริ่ม
  var playIndex: Int { Int(wl_atomic_load(playPtr)) }
  var holds: Int { Int(wl_atomic_load(holdsPtr)) }
  var currentLag: Double { let p = playIndex; return p < 0 ? 0 : Double(capture.end - p) / Double(DSP.SR) }

  func setTargetLag(_ sec: Double) { wl_atomic_store(targetPtr, Int64(sec * Double(DSP.SR))) }

  /// คีย์ −6…+6 (ครึ่งเสียง)
  func setKey(_ k: Int) {
    pitch.pitch = Float(k * 100)
    pitch.bypass = (k == 0)
  }

  func start(lag: Double) throws {
    setTargetLag(lag)
    wl_atomic_store(playPtr, -1)
    lagAvg = 0; gain = 0; raised = 0; frac = 0; rate = 1
    if !started { try engine.start(); started = true }
  }

  func stop() {
    if started { engine.stop(); started = false }
    wl_atomic_store(playPtr, -1)
  }

  private func render(_ n: Int, _ abl: UnsafeMutableAudioBufferListPointer) {
    guard abl.count >= 2, let L = abl[0].mData?.assumingMemoryBound(to: Float.self),
          let R = abl[1].mData?.assumingMemoryBound(to: Float.self) else { return }
    let target = max(Int(wl_atomic_load(targetPtr)), raised)
    var p = Int(wl_atomic_load(playPtr))
    let capEnd = capture.end
    let outEnd = out.end
    if p < 0 {
      // เริ่มเล่นเมื่อมีดนตรีที่ตำแหน่ง (ล่าสุด − lag) แล้ว
      let want = capEnd - target
      if target <= 0 || want < 0 || outEnd <= want || want < outEnd - out.cap + 4096 {
        for j in 0..<n { L[j] = 0; R[j] = 0 }
        return
      }
      p = want
      lagAvg = Double(target)
      raised = 0
    }
    // ปรับระยะช้าให้ใกล้เป้าหมายแบบค่อยเป็นค่อยไป: เล่นเร็ว/ช้าลงไม่เกิน 0.5% (หูแทบไม่ได้ยิน ไม่มีเสียงคลิก)
    sinceCheck += n
    if sinceCheck >= 2048 {
      sinceCheck = 0
      let lag = Double(capEnd - p)
      lagAvg = lagAvg * 0.9 + lag * 0.1
      let err = (lagAvg - Double(target)) / Double(DSP.SR)     // วินาที (+ = ช้าเกิน ให้เร่ง)
      rate = abs(err) < 0.04 ? 1 : 1 + max(-0.005, min(0.005, err * 0.01))
    }
    let gTarget = Float(wl_atomic_load(guidePtr)) / 100
    let paused = capture.paused      // ต้นทางหยุดเล่น: ค่อย ๆ เงียบ แล้วหยุดอยู่ที่จุดเดิม จนเสียงกลับมา
    var held = false
    for j in 0..<n {
      if paused && gain <= 0 { L[j] = 0; R[j] = 0; continue }
      if p + 1 < outEnd {
        gain = paused ? max(0, gain - 1.0 / 256) : min(1, gain + 1.0 / 256)
        guideGain += (gTarget - guideGain) * (1.0 / 2048)
        let f = Float(frac)
        var l = out.get(0, p) * (1 - f) + out.get(0, p + 1) * f
        var r = out.get(1, p) * (1 - f) + out.get(1, p + 1) * f
        if let vocal, guideGain > 0.0005 {
          let v = (vocal.get(0, p) * (1 - f) + vocal.get(0, p + 1) * f) * guideGain
          l += v; r += v
        }
        L[j] = l * gain; R[j] = r * gain
        frac += rate
        while frac >= 1 { frac -= 1; p += 1 }
      } else {
        // ดนตรียังไม่พร้อม: หยุดรอ (ระยะช้าจะเพิ่มขึ้นเอง)
        if gain > 0 && !paused { wl_atomic_add(holdsPtr, 1) }
        held = !paused
        gain = 0
        L[j] = 0; R[j] = 0
      }
    }
    if held { raised = max(raised, capEnd - p + Int(0.3 * Double(DSP.SR))) }
    wl_atomic_store(playPtr, Int64(p))
  }
}
