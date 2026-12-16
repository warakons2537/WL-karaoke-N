// Lyrics.swift — เนื้อเพลงที่ผู้ใช้วางเอง และตัวจับว่าตอนนี้ร้องถึงตัวไหน
// วิธี: AI ฟังเสียงร้องที่แยกได้ (whisper) → ได้ตัวอักษรพร้อมเวลา → เทียบกับเนื้อเพลงที่วางไว้
// ตัวที่เทียบตรงกันกลายเป็น "หมุด" (ตัวอักษรที่ i ร้องตอนเวลา t) ระหว่างหมุดเดินตามช่วงที่มีเสียงร้องจริง
import Foundation

struct LyricWord { let text: String; let a: Int; let b: Int }      // ช่วงตัวอักษรหลัก [a, b)
struct LyricLine { let text: String; let words: [LyricWord]; let a: Int; let b: Int }

enum LyricKey {
  /// ตัวอักษรหลักที่ใช้เทียบ (ตัดวรรณยุกต์ เครื่องหมาย ช่องว่าง ตัวพิมพ์ใหญ่) ; nil = ไม่นับ
  static func key(_ s: Unicode.Scalar) -> UInt32? {
    let v = s.value
    switch v {
    case 0x0E01...0x0E2E, 0x0E30...0x0E3A, 0x0E40...0x0E45: return v       // พยัญชนะและสระไทย
    case 0x0E47...0x0E4E: return nil                                       // วรรณยุกต์ ไม้ไต่คู้ การันต์
    case 0x0E50...0x0E59: return v - 0x0E50 + 0x30                         // เลขไทย → เลขอารบิก
    case 0x30...0x39, 0x61...0x7A: return v
    case 0x41...0x5A: return v + 32
    default:
      if CharacterSet.letters.contains(s) { return String(s).lowercased().unicodeScalars.first?.value }
      return nil
    }
  }
  static func isThai(_ s: String) -> Bool { s.unicodeScalars.contains { (0x0E01...0x0E5B).contains($0.value) } }
}

final class LyricsDoc {
  let lines: [LyricLine]
  let keys: [UInt32]
  let thai: Bool

  init(text: String) {
    var lines: [LyricLine] = []
    var keys: [UInt32] = []
    for raw in text.components(separatedBy: .newlines) {
      let t = LyricsDoc.stripLRC(raw).trimmingCharacters(in: .whitespaces)
      if t.isEmpty { continue }
      let la = keys.count
      var words: [LyricWord] = []
      for w in LyricsDoc.words(t) {
        let wa = keys.count
        for s in w.unicodeScalars { if let k = LyricKey.key(s) { keys.append(k) } }
        words.append(LyricWord(text: w, a: wa, b: keys.count))
      }
      if keys.count == la { continue }   // บรรทัดที่ไม่มีตัวอักษร
      lines.append(LyricLine(text: t, words: words, a: la, b: keys.count))
    }
    self.lines = lines
    self.keys = keys
    self.thai = LyricKey.isThai(text)
  }

  /// ตัดป้ายเวลาแบบ LRC เช่น [01:23.45] <01:23.45> และบรรทัดข้อมูล [ar:...]
  static func stripLRC(_ s: String) -> String {
    var t = s.replacingOccurrences(of: #"\[\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?\]"#, with: "", options: .regularExpression)
    t = t.replacingOccurrences(of: #"<\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?>"#, with: "", options: .regularExpression)
    if t.range(of: #"^\s*\[[a-zA-Z]+:.*\]\s*$"#, options: .regularExpression) != nil { return "" }
    return t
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

  func line(containing k: Int) -> Int {
    if lines.isEmpty { return 0 }
    var lo = 0, hi = lines.count - 1
    while lo < hi { let m = (lo + hi + 1) / 2; if lines[m].a <= k { lo = m } else { hi = m - 1 } }
    return lo
  }
}

/// ตัวอักษรที่ AI ได้ยิน พร้อมเวลา (เลขตัวอย่าง 44.1 kHz ของเสียงที่รับเข้ามา)
struct HeardChar { let key: UInt32; let t: Int; let ok: Bool }

final class LyricAligner {
  let doc: LyricsDoc
  private(set) var anchors: [(k: Int, t: Int)] = []     // เรียงตาม k และ t
  private(set) var cursor = 0                           // ตัวอักษรล่าสุดที่จับได้
  private var lastMatchT = 0

  init(doc: LyricsDoc) { self.doc = doc }

  func reset() { anchors = []; cursor = 0; lastMatchT = 0 }

  /// เทียบตัวอักษรที่ได้ยินกับเนื้อเพลงรอบตำแหน่งปัจจุบัน (หรือทั้งเพลงถ้าหลงนาน) ; คืนจำนวนหมุดที่ได้
  @discardableResult
  func feed(_ heard: [HeardChar], now: Int, wide: Bool = false) -> Int {
    guard !heard.isEmpty, !doc.keys.isEmpty else { return 0 }
    let lost = anchors.isEmpty || now - lastMatchT > 20 * DSP.SR
    let lo = (wide || lost && !anchors.isEmpty) ? 0 : max(0, cursor - 40)
    let hi = (wide || lost && !anchors.isEmpty) ? doc.keys.count : min(doc.keys.count, cursor + 260)
    if hi <= lo { return 0 }
    let pairs = LyricAligner.localAlign(heard.map { $0.key }, Array(doc.keys[lo..<hi]))
    guard pairs.count >= 5 else { return 0 }
    // หมุดใหม่ (เฉพาะตัวที่มั่นใจ) และให้เวลาเพิ่มขึ้นตามลำดับ
    var fresh: [(k: Int, t: Int)] = []
    for (ri, li) in pairs where heard[ri].ok {
      let a = (k: lo + li, t: heard[ri].t)
      if let p = fresh.last, a.t <= p.t || a.k <= p.k { continue }
      fresh.append(a)
    }
    guard fresh.count >= 4, let f0 = fresh.first, let f1 = fresh.last else { return 0 }
    // แทนที่หมุดเก่าที่ขัดกับชุดใหม่
    anchors.removeAll { a in
      (a.k >= f0.k && a.k <= f1.k) || (a.t >= f0.t && a.t <= f1.t) ||
      (a.k > f1.k && a.t <= f1.t) || (a.k < f0.k && a.t >= f0.t)
    }
    anchors.append(contentsOf: fresh)
    anchors.sort { $0.k < $1.k }
    // ตัดหมุดที่เวลาย้อนกลับ
    var clean: [(k: Int, t: Int)] = []
    for a in anchors { if let p = clean.last, a.t <= p.t { continue }; clean.append(a) }
    anchors = clean
    cursor = max(cursor, f1.k)
    if let last = anchors.last { cursor = last.k }
    lastMatchT = now
    return fresh.count
  }

  /// Smith–Waterman: คืนคู่ (ตำแหน่งที่ได้ยิน, ตำแหน่งในเนื้อเพลง) ที่ตรงกัน
  static func localAlign(_ r: [UInt32], _ l: [UInt32]) -> [(Int, Int)] {
    let n = r.count, m = l.count
    if n == 0 || m == 0 { return [] }
    let MATCH: Int32 = 3, MIS: Int32 = -2, GAP: Int32 = -2
    var H = [Int32](repeating: 0, count: (n + 1) * (m + 1))
    var best: Int32 = 0, bi = 0, bj = 0
    for i in 1...n {
      for j in 1...m {
        let d = H[(i - 1) * (m + 1) + j - 1] + (r[i - 1] == l[j - 1] ? MATCH : MIS)
        let u = H[(i - 1) * (m + 1) + j] + GAP
        let lf = H[i * (m + 1) + j - 1] + GAP
        let v = max(0, d, u, lf)
        H[i * (m + 1) + j] = v
        if v > best { best = v; bi = i; bj = j }   // เท่ากันให้ตัวแรก (ใกล้ตำแหน่งปัจจุบันกว่า)
      }
    }
    if best < 15 { return [] }
    var out: [(Int, Int)] = []
    var i = bi, j = bj
    while i > 0 && j > 0 && H[i * (m + 1) + j] > 0 {
      let v = H[i * (m + 1) + j]
      if v == H[(i - 1) * (m + 1) + j - 1] + (r[i - 1] == l[j - 1] ? MATCH : MIS) {
        if r[i - 1] == l[j - 1] { out.append((i - 1, j - 1)) }
        i -= 1; j -= 1
      } else if v == H[(i - 1) * (m + 1) + j] + GAP { i -= 1 }
      else { j -= 1 }
    }
    return out.reversed()
  }

  /// ตำแหน่ง (ตัวอักษรหลัก แบบมีเศษ) ที่ควรร้องถึงตอนเวลา t
  /// voiced(a, b) = จำนวนตัวอย่างที่มีเสียงร้องในช่วง [a, b)
  func position(at t: Int, voiced: (Int, Int) -> Int) -> Double? {
    guard let first = anchors.first, let last = anchors.last else { return nil }
    let rate = charRate(voiced: voiced)   // ตัวอักษรต่อวินาทีที่มีเสียงร้อง
    if t <= first.t {
      let v = Double(voiced(t, first.t)) / Double(DSP.SR)
      return max(Double(doc.lines[doc.line(containing: first.k)].a), Double(first.k) - rate * v)
    }
    if t >= last.t {
      let v = Double(voiced(last.t, t)) / Double(DSP.SR)
      return min(Double(doc.keys.count), Double(last.k) + min(rate * v, 30))
    }
    // หาหมุดสองตัวที่ล้อม t
    var lo = 0, hi = anchors.count - 1
    while hi - lo > 1 { let m = (lo + hi) / 2; if anchors[m].t <= t { lo = m } else { hi = m } }
    let a = anchors[lo], b = anchors[hi]
    let vab = voiced(a.t, b.t), vat = voiced(a.t, t)
    let frac = vab > 0 ? Double(vat) / Double(vab) : Double(t - a.t) / Double(max(1, b.t - a.t))
    return Double(a.k) + Double(b.k - a.k) * frac
  }

  private func charRate(voiced: (Int, Int) -> Int) -> Double {
    guard anchors.count >= 2 else { return 7 }
    let tail = anchors.suffix(30)
    let a = tail.first!, b = tail.last!
    let v = Double(voiced(a.t, b.t)) / Double(DSP.SR)
    if b.k - a.k < 8 || v < 1 { return 7 }
    return min(15, max(2, Double(b.k - a.k) / v))
  }
}

// ---------- เนื้อเพลงที่ AI ฟังแล้วเขียนเอง ----------

/// ตัวอักษรที่ AI เขียน พร้อมเวลา (เลขตัวอย่าง 44.1 kHz) และความมั่นใจ
struct TChar { let s: Unicode.Scalar; let t: Int; let p: Float }

struct AutoWord { let text: String; let t0: Int; let t1: Int }
struct AutoLine { let words: [AutoWord]; let t0: Int; let t1: Int }

/// ต่อผลการฟังแต่ละครั้งเข้าด้วยกันโดยไม่ให้ซ้ำ แล้วแบ่งเป็นบรรทัดตามช่วงที่หยุดร้อง
final class AutoTranscript {
  private(set) var committed: [TChar] = []    // ส่วนที่ AI ฟังแน่นอนแล้ว
  private(set) var tentative: [TChar] = []    // ท้ายช่วงที่ฟังล่าสุด (อาจเปลี่ยนได้ในการฟังครั้งถัดไป)
  private var cache: [AutoLine] = []
  private var dirty = true
  static let STABLE = Int(1.0 * Double(DSP.SR))

  func reset() { committed = []; tentative = []; dirty = true }
  var isEmpty: Bool { committed.isEmpty && tentative.isEmpty }

  /// คำใบ้ให้ AI: เนื้อที่เขียนไปล่าสุด
  func promptText(_ n: Int = 40) -> String {
    var s = String.UnicodeScalarView(); s.append(contentsOf: committed.suffix(n).map { $0.s })
    return String(s).trimmingCharacters(in: .whitespaces)
  }

  /// text = สิ่งที่ได้ยินในช่วงเสียงที่จบที่ end (กรองช่วงไม่มีเสียงร้องออกแล้ว)
  func feed(_ text: [TChar], end: Int) {
    let lastT = committed.last?.t ?? Int.min / 2
    var from = text.count
    // หาว่าท้ายเนื้อที่เขียนแล้วตรงกับตรงไหนของการฟังครั้งนี้ แล้วเอาเฉพาะส่วนที่ต่อจากนั้น
    let tail = Array(committed.indices.filter { LyricKey.key(committed[$0].s) != nil }.suffix(30))
    let keyed = text.indices.filter { LyricKey.key(text[$0].s) != nil }
    var matched = false
    if tail.count >= 6 && keyed.count >= 6 {
      let pairs = LyricAligner.localAlign(keyed.map { LyricKey.key(text[$0].s)! }, tail.map { LyricKey.key(committed[$0].s)! })
      if pairs.count >= 5, let lp = pairs.last, lp.1 >= tail.count - 3 { from = keyed[lp.0] + 1; matched = true }
    }
    if !matched { from = text.firstIndex { $0.t > lastT + Int(0.12 * Double(DSP.SR)) } ?? text.count }
    let minT = matched ? lastT - Int(0.3 * Double(DSP.SR)) : lastT
    let fresh = text[from...].filter { $0.t >= minT }
    let cut = end - AutoTranscript.STABLE
    var add = fresh.filter { $0.t < cut }
    // ไม่เริ่มบรรทัดด้วยช่องว่าง
    while committed.isEmpty, let f = add.first, LyricKey.key(f.s) == nil { add.removeFirst() }
    committed.append(contentsOf: add)
    tentative = fresh.filter { $0.t >= cut }
    if committed.count > 6000 { committed.removeFirst(committed.count - 6000) }
    dirty = true
  }

  func lines() -> [AutoLine] {
    if !dirty { return cache }
    dirty = false
    let all = committed + tentative
    var groups: [[TChar]] = []
    var cur: [TChar] = []
    var keys = 0
    var lastKeyT = Int.min / 2
    let SR = Double(DSP.SR)
    for c in all {
      let isKey = LyricKey.key(c.s) != nil
      if isKey {
        let gap = Double(c.t - lastKeyT) / SR
        let brk = keys > 0 && (gap > 0.8 || (keys >= 28 && gap > 0.3) || (keys >= 44 && gap > 0.15) || keys >= 60)
        if brk { groups.append(cur); cur = []; keys = 0 }
        keys += 1; lastKeyT = c.t
      } else if keys >= 44 && c.s == " " {
        groups.append(cur); cur = []; keys = 0; continue
      }
      cur.append(c)
    }
    if keys > 0 { groups.append(cur) }
    cache = groups.compactMap(AutoTranscript.makeLine)
    return cache
  }

  private static func makeLine(_ g: [TChar]) -> AutoLine? {
    var chars = g
    while let f = chars.first, LyricKey.key(f.s) == nil { chars.removeFirst() }
    while let l = chars.last, LyricKey.key(l.s) == nil { chars.removeLast() }
    guard !chars.isEmpty else { return nil }
    var sv = String.UnicodeScalarView(); sv.append(contentsOf: chars.map { $0.s })
    let words = LyricsDoc.words(String(sv))
    var out: [AutoWord] = []
    var i = 0
    for w in words {
      let n = w.unicodeScalars.count
      let lo = min(i, chars.count)
      let part = chars[lo..<min(chars.count, lo + n)]
      i += n
      let t0 = part.first { LyricKey.key($0.s) != nil }?.t ?? part.first?.t ?? 0
      let tl = part.last { LyricKey.key($0.s) != nil }?.t ?? t0
      out.append(AutoWord(text: w, t0: t0, t1: tl))
    }
    // เวลาจบของคำ = เวลาเริ่มคำถัดไป (ไม่เกินตัวสุดท้าย + 0.3 วินาที)
    let pad = Int(0.3 * Double(DSP.SR))
    var fixed: [AutoWord] = []
    for (j, w) in out.enumerated() {
      let next = j + 1 < out.count ? out[j + 1].t0 : w.t1 + pad
      fixed.append(AutoWord(text: w.text, t0: w.t0, t1: max(w.t0 + 1, min(next, w.t1 + pad))))
    }
    guard let f = fixed.first, let l = fixed.last else { return nil }
    return AutoLine(words: fixed, t0: f.t0, t1: l.t1)
  }
}
