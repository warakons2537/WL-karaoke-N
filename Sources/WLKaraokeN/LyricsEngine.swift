// LyricsEngine.swift — ให้ AI ฟังเสียงร้องเป็นระยะ แล้วบอกว่าตอนนี้ร้องถึงคำไหน
import Foundation

struct WordView: Identifiable, Equatable { let id: Int; let text: String; let fill: Double }
struct LineView: Identifiable, Equatable { let id: Int; let words: [WordView] }

final class LyricsEngine {
  private let lock = NSLock()
  private var doc: LyricsDoc?
  private var aligner: LyricAligner?
  private var whisper: Whisper?
  private let queue = DispatchQueue(label: "wl.lyrics", qos: .userInitiated)
  private var busy = false
  private var lastRun = Date.distantPast
  private var interval: Double = 1.5
  private var shown: Double = -1
  private(set) var lastHeard = 0

  static let WIN = Int(8.0 * Double(DSP.SR))

  var hasWhisper: Bool { lock.lock(); defer { lock.unlock() }; return whisper != nil }
  var hasLyrics: Bool { lock.lock(); defer { lock.unlock() }; return !(doc?.lines.isEmpty ?? true) }

  func setLyrics(_ text: String) {
    let d = LyricsDoc(text: text)
    lock.lock(); doc = d; aligner = LyricAligner(doc: d); shown = -1; lock.unlock()
  }
  func reset() { lock.lock(); aligner?.reset(); shown = -1; lock.unlock() }
  func setWhisper(_ w: Whisper?) { lock.lock(); whisper = w; lock.unlock() }

  /// เรียกบ่อย ๆ: ถ้าถึงเวลาและว่าง ให้ AI ฟังเสียงร้อง 8 วินาทีล่าสุด
  func tick(vocal: AudioStore, vad: AudioStore) {
    lock.lock()
    guard !busy, let w = whisper, let d = doc, let al = aligner, !d.lines.isEmpty,
          Date().timeIntervalSince(lastRun) >= interval else { lock.unlock(); return }
    busy = true; lastRun = Date()
    let cursor = al.cursor
    lock.unlock()
    let end = vocal.end
    let start = max(0, end - LyricsEngine.WIN)
    if end - start < DSP.SR * 2 { lock.lock(); busy = false; lock.unlock(); return }
    queue.async { [weak self] in
      guard let self else { return }
      let t0 = Date()
      var mono = [Float](repeating: 0, count: end - start)
      mono.withUnsafeMutableBufferPointer { vocal.read(from: start, count: end - start, into: $0.baseAddress!) }
      // ไม่มีเสียงร้อง: ไม่ต้องฟัง
      var e: Float = 0; for x in mono { e += x * x }
      let db = 10 * log10(e / Float(mono.count) + 1e-10)
      if db > -50 {
        let heard = w.hear(mono44: mono, start: start, lang: d.thai ? "th" : "en", prompt: self.prompt(d, cursor))
        // ใช้เฉพาะตัวที่อยู่ในช่วงที่มีเสียงร้องจริง (กัน AI เดาเนื้อจากคำใบ้)
        let thr = LyricsEngine.threshold(vad: vad, around: end)
        let kept = heard.filter { LyricsEngine.isVoiced(vad: vad, t: $0.t, thr: thr) }
        self.lock.lock()
        self.aligner?.feed(kept, now: end)
        self.lastHeard = kept.count
        self.lock.unlock()
      }
      let took = Date().timeIntervalSince(t0)
      self.lock.lock(); self.busy = false; self.interval = max(1.5, took * 2); self.lock.unlock()
    }
  }

  /// คำใบ้ให้ AI: เนื้อเพลงบรรทัดปัจจุบันและบรรทัดถัดไป
  private func prompt(_ d: LyricsDoc, _ cursor: Int) -> String {
    let li = d.line(containing: cursor)
    let a = max(0, li), b = min(d.lines.count, li + 2)
    return d.lines[a..<b].map { $0.text }.joined(separator: " ")
  }

  // ---------- ช่วงที่มีเสียงร้อง ----------
  static func threshold(vad: AudioStore, around t: Int) -> Float {
    let hop = LivePipeline.VAD_HOP
    let f1 = min(vad.end, t / hop + 100), f0 = max(vad.end - vad.cap + 1, max(0, f1 - 600))
    if f1 - f0 < 20 { return -45 }
    var v = [Float](repeating: 0, count: f1 - f0)
    v.withUnsafeMutableBufferPointer { vad.read(from: f0, count: f1 - f0, into: $0.baseAddress!) }
    v.sort()
    let p90 = v[Int(Double(v.count - 1) * 0.9)]
    return max(-50, p90 - 18)
  }
  static func isVoiced(vad: AudioStore, t: Int, thr: Float) -> Bool {
    let f = t / LivePipeline.VAD_HOP
    for g in (f - 5)...(f + 5) where g >= 0 && g < vad.end && g > vad.end - vad.cap { if vad.get(0, g) >= thr { return true } }
    return false
  }
  static func voiced(vad: AudioStore, _ a: Int, _ b: Int, thr: Float) -> Int {
    if b <= a { return 0 }
    let hop = LivePipeline.VAD_HOP
    var n = 0
    var f = a / hop
    let fe = b / hop
    let lo = vad.end - vad.cap + 1
    while f < fe { if f >= lo && f < vad.end && vad.get(0, f) >= thr { n += hop }; f += 1 }
    return n
  }

  /// บรรทัดที่ควรแสดงตอนเวลา t (เลขตัวอย่างของเสียงที่รับเข้ามา)
  func lines(at t: Int, vad: AudioStore) -> (LineView?, LineView?) {
    lock.lock(); defer { lock.unlock() }
    guard let d = doc, !d.lines.isEmpty else { return (nil, nil) }
    let thr = LyricsEngine.threshold(vad: vad, around: t)
    var pos = t >= 0 ? (aligner?.position(at: t) { LyricsEngine.voiced(vad: vad, $0, $1, thr: thr) } ?? -1) : -1
    // ไม่ให้แถบถอยหลังทีละนิด (ถอยได้ถ้า AI แก้ตำแหน่งมาก)
    if pos >= 0, shown >= 0, pos < shown, shown - pos < 6 { pos = shown }
    shown = pos
    let li = pos >= 0 ? d.line(containing: Int(pos)) : 0
    func view(_ i: Int, _ p: Double) -> LineView? {
      guard i < d.lines.count else { return nil }
      let l = d.lines[i]
      return LineView(id: i, words: l.words.enumerated().map { j, w in
        let f = w.b > w.a ? min(1, max(0, (p - Double(w.a)) / Double(w.b - w.a))) : (p >= Double(w.a) ? 1 : 0)
        return WordView(id: i * 1000 + j, text: w.text, fill: f)
      })
    }
    return (view(li, pos), view(li + 1, -1))
  }
}
