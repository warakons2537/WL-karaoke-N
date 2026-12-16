// LyricsEngine.swift — ให้ AI ฟังเสียงร้องเป็นระยะ แล้วบอกว่าตอนนี้ร้องถึงคำไหน
// สองแบบ: (1) AI ฟังแล้วเขียนเนื้อเอง  (2) ผู้ใช้วางเนื้อเพลงเอง แล้ว AI จับว่าร้องถึงตัวไหน
import Foundation

struct WordView: Identifiable, Equatable { let id: Int; let text: String; let fill: Double }
struct LineView: Identifiable, Equatable { let id: Int; let words: [WordView] }

enum LyricsMode: String { case auto, paste, off }

final class LyricsEngine {
  private let lock = NSLock()
  private var mode: LyricsMode = .auto
  private var doc: LyricsDoc?
  private var aligner: LyricAligner?
  private let auto = AutoTranscript()
  private var autoLang = "th"          // ภาษาที่ให้ AI เขียนเนื้อ (ผู้ใช้เลือก: th / en)
  private var lastEnd = -1
  private var whisper: Whisper?
  private let queue = DispatchQueue(label: "wl.lyrics", qos: .userInitiated)
  private var busy = false
  private var lastRun = Date.distantPast
  private var interval: Double = 1.0
  private var shown: Double = -1
  private var gen = 0
  private(set) var lastHeard = 0

  static let WIN = Int(6.0 * Double(DSP.SR))
  static let LEAD = Int(0.1 * Double(DSP.SR))     // แสดงล่วงหน้าเล็กน้อย (เผื่อเวลาที่เสียงออกลำโพง)

  var hasWhisper: Bool { lock.lock(); defer { lock.unlock() }; return whisper != nil }
  var hasLyrics: Bool { lock.lock(); defer { lock.unlock() }; return !(doc?.lines.isEmpty ?? true) }
  /// AI ฟังเนื้อร้องกำลังทำงาน (มี AI และมีเนื้อเพลงหรือให้ AI เขียนเอง)
  var active: Bool { lock.lock(); defer { lock.unlock() }; return whisper != nil && (mode == .auto || (mode == .paste && !(doc?.lines.isEmpty ?? true))) }
  var currentMode: LyricsMode { lock.lock(); defer { lock.unlock() }; return mode }

  func setLyrics(_ text: String) {
    let d = LyricsDoc(text: text)
    lock.lock(); doc = d; aligner = LyricAligner(doc: d); shown = -1; gen += 1; lock.unlock()
  }
  func setMode(_ m: LyricsMode) { lock.lock(); if mode != m { mode = m; shown = -1; gen += 1 }; lock.unlock() }
  func reset() { lock.lock(); aligner?.reset(); auto.reset(); shown = -1; lastEnd = -1; gen += 1; lock.unlock() }
  /// ภาษาของเนื้อที่ให้ AI เขียนเอง ("th" หรือ "en")
  func setLang(_ l: String) { lock.lock(); if autoLang != l { autoLang = l; auto.reset(); shown = -1; gen += 1 }; lock.unlock() }
  /// ฟังห่างขึ้น ไม่ให้ AI ฟังเนื้อร้องแย่งเครื่องกับ AI ตัดเสียงร้อง
  static func nextInterval(took: Double) -> Double { max(1.5, took * 2.0) }
  func setWhisper(_ w: Whisper?) { lock.lock(); whisper = w; lock.unlock() }

  // ---------- การฟังหนึ่งครั้ง ----------
  struct Job { let mono: [Float]; let start: Int; let end: Int; let lang: String; let prompt: String; let mode: LyricsMode; let gen: Int }
  struct Result { let job: Job; let lang: String; let kept: [HeardChar]; let keptText: [TChar]; let raw: [TChar] }

  /// เตรียมเสียงร้องช่วงล่าสุดที่จบที่ end ; nil = ยังไม่ต้องฟัง
  func makeJob(vocal: AudioStore, end: Int) -> Job? {
    lock.lock()
    let m = mode, g = gen
    var lang = "", prompt = ""
    if m == .off { lock.unlock(); return nil }
    if m == .paste {
      guard let d = doc, let al = aligner, !d.lines.isEmpty else { lock.unlock(); return nil }
      lang = d.thai ? "th" : "en"
      prompt = LyricsEngine.prompt(d, al.cursor)
    } else {
      lang = autoLang
      prompt = auto.promptText()
    }
    lock.unlock()
    let start = max(0, end - LyricsEngine.WIN)
    if end - start < DSP.SR * 2 { return nil }
    var mono = [Float](repeating: 0, count: end - start)
    mono.withUnsafeMutableBufferPointer { vocal.read(from: start, count: end - start, into: $0.baseAddress!) }
    return Job(mono: mono, start: start, end: end, lang: lang, prompt: prompt, mode: m, gen: g)
  }

  /// ให้ AI ฟัง (ใช้เวลา) ; nil = ไม่มีเสียงร้อง
  static func run(_ job: Job, vad: AudioStore, whisper w: Whisper) -> Result? {
    var e: Float = 0; for x in job.mono { e += x * x }
    let db = 10 * log10(e / Float(job.mono.count) + 1e-10)
    if db <= -50 { return nil }
    let h = w.listen(mono44: job.mono, start: job.start, lang: job.lang, prompt: job.prompt)
    // ใช้เฉพาะตัวที่อยู่ในช่วงที่มีเสียงร้องจริง (กัน AI เดาเนื้อจากคำใบ้หรือจากดนตรี)
    let thr = threshold(vad: vad, around: job.end)
    let kept = h.chars.filter { isVoiced(vad: vad, t: $0.t, thr: thr) }
    return Result(job: job, lang: h.lang, kept: kept, keptText: voicedText(h.text, vad: vad, thr: thr), raw: h.text)
  }

  func apply(_ r: Result) {
    lock.lock(); defer { lock.unlock() }
    guard r.job.gen == gen else { return }      // ผลเก่า (เปลี่ยนเพลง/เปลี่ยนแบบไปแล้ว)
    if r.job.mode == .paste {
      aligner?.feed(r.kept, now: r.job.end)
    } else {
      auto.feed(r.keptText, end: r.job.end)
    }
    lastHeard = r.kept.count
  }

  /// เรียกบ่อย ๆ: ถ้าถึงเวลาและว่าง ให้ AI ฟังเสียงร้องช่วงล่าสุด
  func tick(vocal: AudioStore, vad: AudioStore) {
    lock.lock()
    // ไม่ฟังซ้ำช่วงเดิม (เช่น ตอนหยุดวิดีโอ เสียงร้องไม่เพิ่ม)
    guard !busy, let w = whisper, vocal.end != lastEnd, Date().timeIntervalSince(lastRun) >= interval else { lock.unlock(); return }
    lock.unlock()
    guard let job = makeJob(vocal: vocal, end: vocal.end) else { return }
    lock.lock(); busy = true; lastRun = Date(); lastEnd = job.end; lock.unlock()
    queue.async { [weak self] in
      let t0 = Date()
      if let r = LyricsEngine.run(job, vad: vad, whisper: w) { self?.apply(r) }
      let took = Date().timeIntervalSince(t0)
      guard let self else { return }
      self.lock.lock(); self.busy = false; self.interval = LyricsEngine.nextInterval(took: took); self.lock.unlock()
    }
  }

  /// คำใบ้ให้ AI: เนื้อเพลงบรรทัดปัจจุบันและบรรทัดถัดไป
  static func prompt(_ d: LyricsDoc, _ cursor: Int) -> String {
    let li = d.line(containing: cursor)
    let a = max(0, li), b = min(d.lines.count, li + 2)
    return d.lines[a..<b].map { $0.text }.joined(separator: " ")
  }

  /// เก็บข้อความเป็นก้อน (คั่นด้วยช่องว่าง): เก็บทั้งก้อนถ้ามีบางตัวอยู่ในช่วงที่มีเสียงร้อง
  /// (เวลาของแต่ละตัวที่ AI บอกคลาดได้ ถ้ากรองทีละตัวคำจะแหว่ง) และให้เวลาเรียงไปข้างหน้าเสมอ
  static func voicedText(_ text: [TChar], vad: AudioStore, thr: Float) -> [TChar] {
    var out: [TChar] = []
    var chunk: [TChar] = []
    var any = false
    func flush() { if any { out += chunk }; chunk = []; any = false }
    for c in text {
      if c.s.properties.isWhitespace { flush(); if !out.isEmpty { out.append(c) }; continue }
      chunk.append(c)
      if !any, LyricKey.key(c.s) != nil, isVoiced(vad: vad, t: c.t, thr: thr) { any = true }
    }
    flush()
    var last = Int.min
    return out.map { c in last = max(last, c.t); return TChar(s: c.s, t: last, p: c.p) }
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

  /// บรรทัดที่ควรแสดงตอนเวลา t (เลขตัวอย่างของเสียงที่รับเข้ามา ณ ตำแหน่งที่กำลังเล่น)
  func lines(at t0: Int, vad: AudioStore) -> (LineView?, LineView?) {
    lock.lock(); defer { lock.unlock() }
    let t = t0 >= 0 ? t0 + LyricsEngine.LEAD : t0
    switch mode {
    case .auto: return autoLines(at: t)
    case .paste: return pasteLines(at: t, vad: vad)
    case .off: return (nil, nil)
    }
  }

  /// ตำแหน่งตัวอักษรของเนื้อเพลงที่วางไว้ ณ เวลา t (ไว้ทดสอบ)
  func pastePosition(at t: Int, vad: AudioStore) -> Double? {
    lock.lock(); defer { lock.unlock() }
    let thr = LyricsEngine.threshold(vad: vad, around: t)
    return aligner?.position(at: t + LyricsEngine.LEAD) { LyricsEngine.voiced(vad: vad, $0, $1, thr: thr) }
  }

  /// บรรทัดที่ AI เขียนเองทั้งหมด (ไว้ทดสอบ)
  func autoAll() -> [AutoLine] { lock.lock(); defer { lock.unlock() }; return auto.lines() }

  private func pasteLines(at t: Int, vad: AudioStore) -> (LineView?, LineView?) {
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

  private func autoLines(at t: Int) -> (LineView?, LineView?) {
    let L = auto.lines()
    guard !L.isEmpty, t >= 0 else { return (nil, nil) }
    // บรรทัดปัจจุบัน = บรรทัดล่าสุดที่เริ่มแล้ว (ขึ้นบรรทัดใหม่ก่อนร้องเล็กน้อย)
    let preview = Int(0.4 * Double(DSP.SR))
    let li = L.lastIndex { $0.t0 <= t + preview } ?? 0
    func view(_ i: Int, fill: Bool) -> LineView? {
      guard i < L.count else { return nil }
      return LineView(id: L[i].t0, words: L[i].words.enumerated().map { j, w in
        let f = fill ? min(1, max(0, Double(t - w.t0) / Double(max(1, w.t1 - w.t0)))) : 0
        return WordView(id: L[i].t0 &+ j, text: w.text, fill: f)
      })
    }
    return (view(li, fill: true), view(li + 1, fill: false))
  }
}
