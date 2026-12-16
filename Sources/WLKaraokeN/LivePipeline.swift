// LivePipeline.swift — ตัดเสียงร้องสด: ทุก ๆ H วินาที ให้ AI แยกช่วง 7.8 วินาทีล่าสุด
// แล้วเก็บผลส่วนที่อยู่ก่อนปลายช่วง M วินาที (ให้ AI ได้ฟังล่วงหน้า) ต่อกันแบบผสมรอยต่อ
import Foundation

final class LivePipeline {
  static let M = Int(1.0 * Double(DSP.SR))      // ให้ AI ฟังล่วงหน้า 1 วินาที
  static let X = Int(0.15 * Double(DSP.SR))     // ผสมรอยต่อ 0.15 วินาที
  static let VAD_HOP = 882                       // ความดังเสียงร้องทุก 0.02 วินาที
  static let MAX_LAG = 4.5                       // ถ้าแยก 2 รอบแล้วเสียงช้ากว่านี้ ใช้รอบเดียว
  /// ระยะเลื่อนสูงสุดที่ช่วง 7.8 วินาทียังครอบคลุมต่อกันได้
  static let HMAX = Double(DSP.SEG - M - X) / Double(DSP.SR) - 0.6

  let capture: AudioStore
  let out = AudioStore(channels: 2, seconds: 40)       // ดนตรีที่ตัดเสียงร้องแล้ว
  let vocal = AudioStore(channels: 1, seconds: 40)     // เสียงร้องที่ AI แยกได้ (โมโน) ให้ตัวจับเนื้อเพลง
  let vad = AudioStore(channels: 1, seconds: 40 * 44100 / 882 + 1, rate: 1) // dB ต่อช่วง 0.02 วินาที

  private let sep: Separator
  private var thread: Thread?
  private let lock = NSLock()
  private var running = false

  // ค่าที่หน้าจออ่าน (อ่านคร่าว ๆ ข้ามเธรดได้)
  private(set) var tta = true
  private(set) var hopSec: Double = 1.5
  private(set) var costSec: Double = 0
  private(set) var targetLag: Double = 3.0
  private(set) var windows = 0
  private(set) var lastError: String?
  var clean = true
  var allowTTA = true

  private var pass: Double = 0, rest: Double = 0   // เวลา 1 รอบของ AI และงานอื่นต่อช่วง (วินาที, เฉลี่ย)
  private var recent: [Double] = []                // เวลาต่อรอบของ AI ล่าสุด (ไว้กันกรณีเครื่องช้าลงชั่วคราว)
  var usingTwoPass: Bool { tta && allowTTA && !dropped }
  private var dropped = false                      // ลดเหลือ 1 รอบแล้ว: ไม่กลับเป็น 2 รอบระหว่างเพลง (กันเสียงสะดุดตอนสลับ)
  private var tail: [Float] = []                   // ส่วนท้ายที่ยังไม่เก็บ (L,R,voc ยาว X ต่อช่อง)
  private var tailStart = -1

  init(capture: AudioStore, separator: Separator) {
    self.capture = capture
    self.sep = separator
  }

  func start() {
    lock.lock(); defer { lock.unlock() }
    if running { return }
    running = true; finishedFlag = false; dropped = false; recent = []
    windows = 0; tailStart = -1; lastError = nil
    let th = Thread { [weak self] in self?.loop() }
    th.qualityOfService = .userInteractive
    th.name = "wl.separate"
    thread = th
    th.start()
  }

  func stop() { lock.lock(); running = false; lock.unlock() }
  /// หยุดแล้วรอให้ AI ทำช่วงสุดท้ายเสร็จ (ใช้ตัวแยกเสียงร่วมกับรอบถัดไปได้อย่างปลอดภัย)
  func stopAndWait() {
    stop()
    let t0 = Date()
    while !finished && Date().timeIntervalSince(t0) < 15 { Thread.sleep(forTimeInterval: 0.01) }
  }
  private var finishedFlag = false
  var finished: Bool { lock.lock(); defer { lock.unlock() }; return finishedFlag || thread == nil }
  private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

  private func loop() {
    let SEG = DSP.SEG
    var lastE = -1
    var mix = [Float](repeating: 0, count: 2 * SEG)
    while isRunning {
      let capEnd = capture.end
      let need = lastE < 0 ? Int(2.0 * Double(DSP.SR)) : lastE + Int(hopSec * Double(DSP.SR))
      if capEnd < need { Thread.sleep(forTimeInterval: 0.01); continue }
      let E = capEnd
      mix.withUnsafeMutableBufferPointer { capture.read(from: E - SEG, count: SEG, into: $0.baseAddress!) }
      let t0 = Date()
      var voc: [Float], acc: [Float]
      var rms: Float = 0
      var i = SEG - Int(3.0 * Double(DSP.SR)); while i < SEG { rms += mix[i] * mix[i] + mix[SEG + i] * mix[SEG + i]; i += 8 }
      let useTTA = tta && allowTTA && !dropped
      if rms < 1e-7 {
        // เงียบ: ไม่ต้องให้ AI ทำงาน
        voc = [Float](repeating: 0, count: 2 * SEG); acc = mix
      } else {
        do {
          let r = try sep.separate(mix: mix, tta: useTTA, clean: clean)
          voc = r.voc; acc = r.accomp
          let total = Date().timeIntervalSince(t0)
          let p = r.passTime, rs = max(0, total - p * (useTTA ? 2 : 1))
          pass = pass == 0 ? p : pass * 0.7 + p * 0.3
          rest = rest == 0 ? rs : rest * 0.7 + rs * 0.3
          if windows >= 1 { recent.append(p); if recent.count > 12 { recent.removeFirst() } }  // รอบแรกยังอุ่นเครื่อง
          adapt()
        } catch {
          lastError = "\(error)"
          voc = [Float](repeating: 0, count: 2 * SEG); acc = mix
          Thread.sleep(forTimeInterval: 0.2)
        }
      }
      commit(E: E, acc: acc, voc: voc)
      lastE = E
      windows += 1
    }
    lock.lock(); finishedFlag = true; lock.unlock()
  }

  /// เลือกจำนวนรอบและระยะเลื่อนจากความเร็วจริงของเครื่อง
  private func adapt() {
    // ใช้เวลาที่ช้าที่สุดในช่วงหลัง (ไม่ใช่ค่าเฉลี่ย) เพื่อให้มีเผื่อตอนเครื่องทำงานอื่นอยู่ด้วย เช่น AI ฟังเนื้อร้อง
    let worst = max(pass, recent.max() ?? pass)
    let c2 = 2 * worst + rest, c1 = worst + rest
    func plan(_ c: Double) -> (h: Double, lag: Double) {
      let h = min(LivePipeline.HMAX, max(1.0, c * 1.35))
      let margin = max(0.6, 0.35 * c)
      return (h, Double(LivePipeline.M + LivePipeline.X) / Double(DSP.SR) + h + c + margin)
    }
    let p2 = plan(c2), p1 = plan(c1)
    if tta, p2.lag > LivePipeline.MAX_LAG + 0.3 { tta = false; dropped = true }
    let use2 = tta && allowTTA && !dropped
    let p = use2 ? p2 : p1
    hopSec = p.h; costSec = use2 ? c2 : c1
    targetLag = p.lag
  }

  private func commit(E: Int, acc: [Float], voc: [Float]) {
    let SEG = DSP.SEG, M = LivePipeline.M, X = LivePipeline.X
    let base = E - SEG
    let to = E - M - X
    var from: Int
    if tailStart < 0 {
      from = max(base + Int(0.5 * Double(DSP.SR)), to - Int(hopSec * Double(DSP.SR)))
      out.reset(to: from); vocal.reset(to: from); vad.reset(to: (from + LivePipeline.VAD_HOP - 1) / LivePipeline.VAD_HOP)
    } else {
      from = tailStart
      if from < base + X {  // เครื่องช้าจนช่วงใหม่ไม่ครอบคลุม: เว้นเงียบแล้วต่อจากต้นช่วงใหม่
        let jump = base + Int(0.5 * Double(DSP.SR))
        writeSilence(from: out.end, to: jump)
        from = jump; tailStart = -1
      }
    }
    if to <= from { return }
    let n = to - from
    var L = [Float](repeating: 0, count: 2 * n), V = [Float](repeating: 0, count: n)
    for j in 0..<n {
      let li = from + j - base
      var l = acc[li], r = acc[SEG + li], v = 0.5 * (voc[li] + voc[SEG + li])
      if tailStart >= 0 && j < X {
        let w = Float(j) / Float(X)
        l = w * l + (1 - w) * tail[j]; r = w * r + (1 - w) * tail[X + j]; v = w * v + (1 - w) * tail[2 * X + j]
      }
      L[j] = l; L[n + j] = r; V[j] = v
    }
    // ส่วนท้าย X ตัวอย่างถัดไปเก็บไว้ผสมกับช่วงหน้า
    tail = [Float](repeating: 0, count: 3 * X)
    for j in 0..<X {
      let li = to + j - base
      tail[j] = acc[li]; tail[X + j] = acc[SEG + li]; tail[2 * X + j] = 0.5 * (voc[li] + voc[SEG + li])
    }
    tailStart = to
    L.withUnsafeBufferPointer { out.append(planar: $0.baseAddress!, n: n) }
    V.withUnsafeBufferPointer { vocal.append(planar: $0.baseAddress!, n: n) }
    updateVAD()
  }

  private func writeSilence(from a: Int, to b: Int) {
    guard b > a else { return }
    let z = [Float](repeating: 0, count: 2 * (b - a))
    z.withUnsafeBufferPointer { out.append(planar: $0.baseAddress!, n: b - a) }
    z.withUnsafeBufferPointer { vocal.append(planar: $0.baseAddress!, n: b - a) }
    updateVAD()
  }

  private func updateVAD() {
    let hop = LivePipeline.VAD_HOP
    var f = vad.end
    var frame = [Float](repeating: 0, count: hop)
    while (f + 1) * hop <= vocal.end {
      frame.withUnsafeMutableBufferPointer { vocal.read(from: f * hop, count: hop, into: $0.baseAddress!) }
      var s: Float = 0
      for x in frame { s += x * x }
      var db = 10 * log10(s / Float(hop) + 1e-10)
      vad.append(planar: &db, n: 1)
      f += 1
    }
  }
}
