// Lyrics.swift — เนื้อเพลงที่มีเวลากำกับ (LRC จาก LRCLIB) และตัวเลื่อนแถบสีตามเสียงร้องที่แอปตัดออกมา
// วิธี: หาจุดที่เสียงร้องเริ่มหลังช่วงเงียบ (จากเสียงร้องที่ AI ตัดออกมา) แล้วเทียบกับเวลาเริ่มบรรทัดใน LRC
// ได้ "ระยะเลื่อน" ระหว่างเวลาในแอปกับเวลาในเพลง ; ภายในบรรทัด แถบสีเดินตามช่วงที่มีเสียงร้องจริง
import Foundation

struct WordView: Identifiable, Equatable { let id: Int; let text: String; let fill: Double }
struct LineView: Identifiable, Equatable { let id: Int; let words: [WordView] }

enum LyricKey {
  /// ตัวอักษรหลัก (ไว้ถ่วงน้ำหนักความยาวคำ) ; nil = ไม่นับ (วรรณยุกต์ เครื่องหมาย ช่องว่าง)
  static func key(_ s: Unicode.Scalar) -> UInt32? {
    let v = s.value
    switch v {
    case 0x0E01...0x0E2E, 0x0E30...0x0E3A, 0x0E40...0x0E45: return v
    case 0x0E47...0x0E4E: return nil
    case 0x0E50...0x0E59: return v - 0x0E50 + 0x30
    case 0x30...0x39, 0x61...0x7A: return v
    case 0x41...0x5A: return v + 32
    default:
      if CharacterSet.letters.contains(s) { return String(s).lowercased().unicodeScalars.first?.value }
      return nil
    }
  }
  static func count(_ s: String) -> Int { s.unicodeScalars.reduce(0) { $0 + (key($1) != nil ? 1 : 0) } }
}

struct TimedWord { let text: String; let w: Int }
struct TimedLine { let text: String; let words: [TimedWord]; let t: Double; let end: Double }   // วินาทีในเพลง (ไม่มีเวลา = nan)

/// เนื้อเพลงหนึ่งเพลง
final class LrcDoc {
  let lines: [TimedLine]
  let synced: Bool
  let title: String

  init(lines: [TimedLine], synced: Bool, title: String) { self.lines = lines; self.synced = synced; self.title = title }

  /// อ่านเนื้อเพลง: ใช้แบบมีเวลากำกับถ้ามี ไม่งั้นใช้แบบธรรมดา
  convenience init?(synced: String?, plain: String?, title: String) {
    if let s = synced, let d = LrcDoc.parseSynced(s), !d.isEmpty { self.init(lines: d, synced: true, title: title); return }
    if let p = plain {
      let l = LrcDoc.parsePlain(p)
      if !l.isEmpty { self.init(lines: l, synced: false, title: title); return }
    }
    return nil
  }

  static func makeWords(_ t: String) -> [TimedWord] { words(t).map { TimedWord(text: $0, w: max(1, LyricKey.count($0))) } }

  /// [mm:ss.xx] เนื้อ  (บรรทัดเดียวมีหลายเวลาได้ ; บรรทัดว่างที่มีเวลา = จบท่อนก่อนหน้า)
  static func parseSynced(_ s: String) -> [TimedLine]? {
    let tag = try! NSRegularExpression(pattern: #"^\s*\[(\d{1,3}):(\d{1,2}(?:[.:]\d{1,3})?)\]"#)
    var entries: [(t: Double, text: String)] = []
    for raw in s.components(separatedBy: .newlines) {
      var rest = raw
      var times: [Double] = []
      while true {
        let ns = rest as NSString
        guard let m = tag.firstMatch(in: rest, range: NSRange(location: 0, length: ns.length)) else { break }
        let mm = Double(ns.substring(with: m.range(at: 1))) ?? 0
        let ss = Double(ns.substring(with: m.range(at: 2)).replacingOccurrences(of: ":", with: ".")) ?? 0
        times.append(mm * 60 + ss)
        rest = ns.substring(from: m.range.location + m.range.length)
      }
      if times.isEmpty { continue }
      var text = rest.replacingOccurrences(of: #"<\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?>"#, with: "", options: .regularExpression)
      text = text.trimmingCharacters(in: .whitespaces)
      for t in times { entries.append((t, text)) }
    }
    if entries.isEmpty { return nil }
    entries.sort { $0.t < $1.t }
    var out: [TimedLine] = []
    for (i, e) in entries.enumerated() where LyricKey.count(e.text) > 0 {
      let next = i + 1 < entries.count ? entries[i + 1].t : e.t + 6
      out.append(TimedLine(text: e.text, words: makeWords(e.text), t: e.t, end: min(next, e.t + 12)))
    }
    return out
  }

  static func parsePlain(_ s: String) -> [TimedLine] {
    s.components(separatedBy: .newlines).compactMap { raw in
      let t = raw.trimmingCharacters(in: .whitespaces)
      if LyricKey.count(t) == 0 { return nil }
      if t.range(of: #"^\[[a-zA-Z]+:.*\]$"#, options: .regularExpression) != nil { return nil }
      return TimedLine(text: t, words: makeWords(t), t: .nan, end: .nan)
    }
  }

  /// ตัดคำ (รองรับภาษาไทย) โดยเก็บช่องว่างติดไว้ท้ายคำ เพื่อแสดงผลได้เหมือนต้นฉบับ
  static func words(_ s: String) -> [String] {
    let ns = s as NSString
    let tok = CFStringTokenizerCreate(nil, ns, CFRange(location: 0, length: ns.length), kCFStringTokenizerUnitWordBoundary, Locale(identifier: "th_TH") as CFLocale)
    var out: [String] = []
    var last = 0
    while CFStringTokenizerAdvanceToNextToken(tok) != [] {
      let r = CFStringTokenizerGetCurrentTokenRange(tok)
      let end = r.location + r.length
      if end > last { out.append(ns.substring(with: NSRange(location: last, length: end - last))); last = end }
    }
    if last < ns.length {
      if out.isEmpty { out.append(ns.substring(from: last)) } else { out[out.count - 1] += ns.substring(from: last) }
    }
    // รวมคำที่เป็นแค่ช่องว่าง/เครื่องหมายเข้ากับคำหน้า
    var merged: [String] = []
    for w in out {
      if !merged.isEmpty && !w.unicodeScalars.contains(where: { LyricKey.key($0) != nil }) { merged[merged.count - 1] += w }
      else { merged.append(w) }
    }
    return merged
  }

}

/// เลื่อนแถบสีตามเสียงร้องที่แอปตัดออกมา (ไม่ใช้ AI ฟังเนื้อร้อง)
/// เวลา "ในแอป" = เลขตัวอย่างของเสียงที่รับเข้ามา / 44100 (ไม่นับช่วงที่หยุดวิดีโอ)
final class LyricsFollower {
  struct Onset { let t: Double; let gap: Double }     // จุดเริ่มร้องหลังเงียบ: เวลาในแอป และความยาวช่วงเงียบก่อนหน้า
  private(set) var doc: LrcDoc?
  private(set) var onsets: [Onset] = []
  private var scanned = 0               // เฟรมความดังเสียงร้องที่ดูแล้ว
  private var lastVoiced = -100000
  private var thr: Float = -45
  private var thrAt = -1000
  /// เวลาในแอป − เวลาในเพลง
  private(set) var offset: Double = 0
  private(set) var locked = false
  private var lastSearch = -100.0
  private var songStart = 0.0           // เวลาในแอปที่เริ่มเพลงนี้ (ตัดจุดเริ่มร้องของเพลงก่อนหน้าทิ้ง)
  private var useFirst = true           // ยังไม่ได้ใช้ "เสียงร้องแรกของเพลง = บรรทัดแรก"

  static let HOP = LivePipeline.VAD_HOP
  static let FPS = Double(DSP.SR) / Double(LivePipeline.VAD_HOP)
  static let LEAD = 0.1                 // แสดงล่วงหน้าเล็กน้อย (เผื่อเวลาที่เสียงออกลำโพง)
  static let PREVIEW = 0.3              // ขึ้นบรรทัดใหม่ก่อนร้องเล็กน้อย
  static let WINDOW = 45.0              // ใช้จุดเริ่มร้องย้อนหลังกี่วินาทีในการเทียบ

  /// เริ่มนับใหม่ทั้งหมด (กดเริ่มตัดเสียงใหม่)
  func reset() {
    onsets = []; scanned = 0; lastVoiced = -100000; thrAt = -1000
    offset = 0; locked = false; lastSearch = -100; songStart = 0; useFirst = true
  }
  /// เพลงใหม่เริ่มที่เวลาในแอป t (เดาไว้ก่อนว่าเพลงเริ่มตรงนี้ จนกว่าจะจับจังหวะได้)
  func songChanged(at t: Double) {
    songStart = t
    onsets.removeAll { $0.t < t }
    offset = t; locked = false; lastSearch = -100; useFirst = true
  }
  /// เปลี่ยนเนื้อเพลง (เพลงเดิม): จับจังหวะใหม่แต่เก็บจุดเริ่มร้องไว้
  func setDoc(_ d: LrcDoc?) { doc = d; locked = false; lastSearch = -100; useFirst = true }
  /// เริ่มจับจังหวะใหม่ ณ เวลาในแอป t (กลางเพลง: ใช้เฉพาะเสียงร้องหลังจากนี้ ไม่ถือว่าเพลงเริ่มใหม่)
  func resync(at t: Double) {
    songStart = t
    onsets.removeAll { $0.t < t }
    locked = false; lastSearch = -100; useFirst = false
  }

  // ---------- หาจุดเริ่มร้อง ----------
  private func voiced(_ vad: AudioStore, _ f: Int) -> Bool {
    f >= 0 && f < vad.end && f > vad.end - vad.cap && vad.get(0, f) >= thr
  }
  private func updateThreshold(_ vad: AudioStore) {
    let f1 = vad.end, f0 = max(max(0, vad.end - vad.cap + 1), f1 - 1500)
    if f1 - f0 < 50 { return }
    var v = [Float](repeating: 0, count: f1 - f0)
    v.withUnsafeMutableBufferPointer { vad.read(from: f0, count: f1 - f0, into: $0.baseAddress!) }
    v.sort()
    let p90 = v[Int(Double(v.count - 1) * 0.9)]
    thr = max(-50, p90 - 18)
  }
  func scan(_ vad: AudioStore) {
    if vad.end < scanned { scanned = vad.end }          // เริ่มใหม่
    if scanned < vad.end - vad.cap + 16 { scanned = vad.end - vad.cap + 16 }
    let gapMin = Int(0.34 * LyricsFollower.FPS)
    while scanned + 8 < vad.end {
      let f = scanned
      if f - thrAt >= 50 { updateThreshold(vad); thrAt = f }
      if voiced(vad, f) {
        if f - lastVoiced > gapMin {
          var n = 0; for g in f..<(f + 8) where voiced(vad, g) { n += 1 }
          if n >= 5 {
            let t = Double(f) / LyricsFollower.FPS
            if t >= songStart { onsets.append(Onset(t: t, gap: Double(f - lastVoiced) / LyricsFollower.FPS)) }
          }
        }
        lastVoiced = f
      }
      scanned += 1
    }
    if let first = onsets.first, onsets.count > 400, first.t < onsets[onsets.count - 1].t - 300 { onsets.removeFirst(onsets.count - 300) }
  }

  // ---------- เทียบกับเวลาใน LRC ----------
  private static func nearest(_ a: [Double], _ x: Double) -> Double {
    var lo = 0, hi = a.count
    while lo < hi { let m = (lo + hi) / 2; if a[m] < x { lo = m + 1 } else { hi = m } }
    var best = Double.infinity
    if lo < a.count { best = a[lo] - x }
    if lo > 0, x - a[lo - 1] < abs(best) { best = a[lo - 1] - x }
    return best
  }
  static let MATCH = 0.45               // เวลาใน LRC คลาดจากเสียงร้องจริงได้ประมาณนี้
  /// คะแนนของระยะเลื่อน o: จุดเริ่มร้องที่ตรงกับต้นบรรทัด (ใกล้กว่า MATCH) ได้คะแนน
  /// จุดเริ่มร้องที่ไม่ตรงบรรทัดไหน และต้นบรรทัดที่ควรร้องแล้วแต่ไม่มีเสียงร้อง (ตั้งแต่ from) ถูกหักเล็กน้อย
  static func score(_ o: Double, onsets w: [Double], starts: [Double], now: Double, from: Double) -> (s: Double, n: Int, refined: Double) {
    var s = 0.0, n = 0, sum = 0.0
    for x in w {
      let d = nearest(starts, x - o)
      if abs(d) < MATCH { s += 1 - abs(d) / MATCH; n += 1; sum += d } else { s -= 0.15 }
    }
    if !w.isEmpty {
      for T in starts {
        let c = o + T
        if c < from + 0.3 || c > now - 0.5 { continue }
        if abs(nearest(w, c)) > 0.6 { s -= 0.15 }
      }
    }
    return (s, n, n > 0 ? o - sum / Double(n) : o)
  }

  private func search(now: Double) {
    guard let doc, doc.synced else { return }
    let from = max(songStart, now - LyricsFollower.WINDOW)
    let w = onsets.filter { $0.t > from && $0.t >= songStart }.map { $0.t }
    // เสียงร้องแรกของเพลงมักเป็นบรรทัดแรก: ใช้ไปก่อนจนกว่าจะเทียบได้หลายบรรทัด
    if useFirst, !locked, let f = w.first, let T0 = doc.lines.first?.t {
      useFirst = false
      if abs(f - T0 - songStart) <= 8 { offset = f - T0 }
    }
    if w.count < 3 { return }
    let starts = doc.lines.map { $0.t }
    var cands: [(o: Double, s: Double, n: Int)] = []
    for x in w.suffix(24) {
      for T in starts {
        let o = x - T
        let r = LyricsFollower.score(o, onsets: w, starts: starts, now: now, from: from)
        if r.n >= 3 { cands.append((r.refined, r.s, r.n)) }
      }
    }
    guard let best = cands.max(by: { $0.s < $1.s }), best.s >= 1.8 else { return }
    // คะแนนใกล้กัน: เลือกที่ใกล้ระยะเลื่อนเดิม (เพลงมักเล่นต่อเนื่อง ไม่กระโดด)
    let close = cands.filter { $0.s >= best.s - 0.3 }
    guard let pick = close.min(by: { abs($0.o - offset) < abs($1.o - offset) }) else { return }
    let cur = LyricsFollower.score(offset, onsets: w, starts: starts, now: now, from: from)
    // ยังแยกไม่ออกว่าตรงกับท่อนไหน (เช่น ท่อนซ้ำ): รอฟังเพิ่ม
    let rival = cands.filter { abs($0.o - pick.o) > 1.0 }.map { $0.s }.max() ?? 0
    if abs(pick.o - offset) >= 0.5 && pick.s - rival < 0.5 { return }
    if abs(pick.o - offset) < 0.5 {
      offset = offset * 0.6 + pick.o * 0.4
      locked = locked || pick.n >= 3
    } else if !locked || pick.s > cur.s + 1.0 {
      offset = pick.o; locked = true
    }
  }

  // ---------- บรรทัดที่ต้องแสดง ----------
  /// play = ตำแหน่งที่กำลังเล่น (เลขตัวอย่างของเสียงที่รับเข้ามา) ; −1 = ยังไม่เล่น
  func update(vad: AudioStore, play: Int) -> (LineView?, LineView?) {
    scan(vad)
    let now = Double(vad.end) / LyricsFollower.FPS
    if now - lastSearch >= 1.0 { lastSearch = now; search(now: now) }
    guard let doc, !doc.lines.isEmpty, play >= 0 else { return (nil, nil) }
    let cs = Double(play) / Double(DSP.SR) + LyricsFollower.LEAD
    return doc.synced ? syncedLines(doc, vad: vad, cs: cs) : plainLines(doc, vad: vad, cs: cs)
  }

  /// วินาทีที่มีเสียงร้องในช่วง [a, b) (ช่วงที่ AI ยังตัดไม่ถึง ถือว่ามีเสียง)
  private func voicedSec(_ vad: AudioStore, _ a: Double, _ b: Double) -> Double {
    if b <= a { return 0 }
    var f = Int(a * LyricsFollower.FPS), n = 0
    let fe = Int(b * LyricsFollower.FPS)
    while f < fe { if f >= vad.end || voiced(vad, f) { n += 1 }; f += 1 }
    return Double(n) / LyricsFollower.FPS
  }

  private func view(_ doc: LrcDoc, _ i: Int, fill F: Double) -> LineView? {
    guard i >= 0, i < doc.lines.count else { return nil }
    let l = doc.lines[i]
    let W = Double(l.words.reduce(0) { $0 + $1.w })
    var acc = 0.0
    return LineView(id: i, words: l.words.enumerated().map { j, w in
      let f = F < 0 ? 0 : min(1, max(0, (F * W - acc) / Double(w.w)))
      acc += Double(w.w)
      return WordView(id: i * 1000 + j, text: w.text, fill: f)
    })
  }

  private func syncedLines(_ doc: LrcDoc, vad: AudioStore, cs: Double) -> (LineView?, LineView?) {
    let s = cs - offset
    let L = doc.lines
    guard let li = L.lastIndex(where: { $0.t <= s + LyricsFollower.PREVIEW }) else { return (view(doc, 0, fill: -1), view(doc, 1, fill: -1)) }
    let a = offset + L[li].t, b = offset + L[li].end
    var F = 0.0
    if cs > a {
      let total = voicedSec(vad, a, b)
      F = total > 0.05 ? voicedSec(vad, a, min(cs, b)) / total : min(1, (cs - a) / max(0.1, b - a))
    }
    return (view(doc, li, fill: F), view(doc, li + 1, fill: -1))
  }

  /// เนื้อเพลงไม่มีเวลากำกับ: ขึ้นบรรทัดใหม่ทุกครั้งที่เริ่มร้องหลังเงียบนาน (ประมาณ)
  private func plainLines(_ doc: LrcDoc, vad: AudioStore, cs: Double) -> (LineView?, LineView?) {
    let ph = onsets.filter { $0.t >= songStart && $0.gap >= 0.8 }.map { $0.t }
    let k = ph.lastIndex { $0 <= cs + LyricsFollower.PREVIEW } ?? -1
    if k < 0 { return (view(doc, 0, fill: -1), view(doc, 1, fill: -1)) }
    let li = min(k, doc.lines.count - 1)
    let a = ph[k]
    let b = k + 1 < ph.count ? ph[k + 1] : max(cs + 1, a + 4)
    let total = voicedSec(vad, a, b)
    let F = total > 0.05 ? voicedSec(vad, a, min(cs, b)) / total : 0
    return (view(doc, li, fill: F), view(doc, li + 1, fill: -1))
  }
}
