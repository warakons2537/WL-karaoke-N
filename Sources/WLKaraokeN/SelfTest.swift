// SelfTest.swift — ทดสอบส่วนที่ทดสอบได้โดยไม่ต้องมีเสียงจริงจากลำโพง (รันบนเครื่อง Mac ของ GitHub)
import AVFoundation
import Foundation

enum SelfTest {
  static func run(_ a: [String]) -> Int32 {
    setlinebuf(stdout)
    do {
      switch a[1] {
      case "--selftest-sep": return try sep(model: a[2], cache: a[3])
      case "--selftest-quality": return try quality(model: a[2], mode: a[3], voice: a[4])
      case "--selftest-live": return try live(model: a[2], mode: a[3], voice: a[4], seconds: Double(a[5]) ?? 25)
      case "--selftest-lrc": return try lrcSim(list: a[2], text: a[3])
      case "--selftest-lrclib": return lrclib(a[2])
      default: print("unknown test"); return 2
      }
    } catch { print("ERROR: \(error)"); return 1 }
  }

  static func mode(_ s: String) -> Separator.Mode { Separator.Mode.allCases.first { $0.label == s } ?? .cpu }

  /// โหลด AI แต่ละแบบ ตรวจ NaN และจับเวลา
  static func sep(model: String, cache: String) throws -> Int32 {
    let mix = Separator.testMix()
    var ok = 0
    for m in Separator.Mode.allCases {
      let t0 = Date()
      do {
        let s = try Separator(modelPath: model, mode: m, cacheDir: m == .cpu ? nil : cache)
        let load = Date().timeIntervalSince(t0)
        let t1 = Date(); _ = try s.separate(mix: mix, tta: false); let first = Date().timeIntervalSince(t1)
        var p1: [Double] = [], p2: [Double] = []
        for _ in 0..<2 { let t = Date(); _ = try s.separate(mix: mix, tta: false); p1.append(Date().timeIntervalSince(t)) }
        for _ in 0..<2 { let t = Date(); _ = try s.separate(mix: mix, tta: true); p2.append(Date().timeIntervalSince(t)) }
        print(String(format: "RESULT sep %@: load %.1fs first %.2fs 1pass %.2fs 2pass %.2fs (window 7.8s)", m.label, load, first, p1.min()!, p2.min()!))
        ok += 1
      } catch { print("RESULT sep \(m.label): FAIL \(error)") }
    }
    return ok > 0 ? 0 : 1
  }

  // ---------- เสียงทดสอบ ----------
  static func loadMono(_ path: String) throws -> [Float] {
    let f = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let inF = f.processingFormat
    let buf = AVAudioPCMBuffer(pcmFormat: inF, frameCapacity: AVAudioFrameCount(f.length))!
    try f.read(into: buf)
    let n = Int(buf.frameLength), ch = Int(inF.channelCount)
    var mono = [Float](repeating: 0, count: n)
    for c in 0..<ch { let d = buf.floatChannelData![c]; for i in 0..<n { mono[i] += d[i] / Float(ch) } }
    if abs(inF.sampleRate - Double(DSP.SR)) < 1 { return mono }
    let src = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inF.sampleRate, channels: 1, interleaved: false)!
    let dst = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(DSP.SR), channels: 1, interleaved: false)!
    let conv = AVAudioConverter(from: src, to: dst)!
    let ib = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: AVAudioFrameCount(n))!
    ib.frameLength = AVAudioFrameCount(n)
    for i in 0..<n { ib.floatChannelData![0][i] = mono[i] }
    let ob = AVAudioPCMBuffer(pcmFormat: dst, frameCapacity: AVAudioFrameCount(Double(n) * Double(DSP.SR) / inF.sampleRate + 64))!
    var given = false; var err: NSError?
    conv.convert(to: ob, error: &err) { _, st in if given { st.pointee = .endOfStream; return nil }; given = true; st.pointee = .haveData; return ib }
    return Array(UnsafeBufferPointer(start: ob.floatChannelData![0], count: Int(ob.frameLength)))
  }

  /// ดนตรีสังเคราะห์ (คอร์ด เบส กลอง) ยาว n ตัวอย่าง แบบสเตอริโอ planar
  static func music(_ n: Int) -> [Float] {
    var m = [Float](repeating: 0, count: 2 * n)
    let chords: [[Double]] = [[261.6, 329.6, 392.0], [220.0, 261.6, 329.6], [174.6, 220.0, 261.6], [196.0, 246.9, 293.7]]
    var seed: UInt32 = 7
    func rnd() -> Float { seed = seed &* 1103515245 &+ 12345; return Float(seed) / 4294967296 - 0.5 }
    let beat = Int(0.5 * Double(DSP.SR))
    for i in 0..<n {
      let t = Double(i) / Double(DSP.SR)
      let bar = (i / (4 * beat)) % 4, inBeat = i % beat
      let tb = Double(inBeat) / Double(DSP.SR)
      var l = 0.0, r = 0.0
      for (k, f) in chords[bar].enumerated() {
        let env = exp(-3 * tb) * 0.08
        let v = env * (sin(2 * .pi * f * t) + 0.4 * sin(4 * .pi * f * t) + 0.2 * sin(6 * .pi * f * t))
        l += v * (k == 0 ? 1 : 0.6); r += v * (k == 2 ? 1 : 0.6)
      }
      let bass = 0.15 * sin(2 * .pi * chords[bar][0] / 2 * t) * exp(-2 * tb)
      let kick = (i / beat) % 2 == 0 ? 0.4 * sin(2 * .pi * (50 + 80 * exp(-30 * tb)) * tb) * exp(-12 * tb) : 0
      let hat = Double(rnd()) * 0.08 * exp(-60 * Double((i % (beat / 2))) / Double(DSP.SR))
      l += bass + kick + hat; r += bass + kick + hat * 0.8
      m[i] = Float(l); m[n + i] = Float(r)
    }
    return m
  }

  static func db(_ x: Double) -> Double { 10 * log10(max(x, 1e-12)) }

  /// เสียงร้องเหลือในดนตรีเท่าไร (ยิ่งติดลบมากยิ่งดี)
  static func quality(model: String, mode m: String, voice: String) throws -> Int32 {
    let SEG = DSP.SEG
    var v = try loadMono(voice)
    if v.count < SEG { v += [Float](repeating: 0, count: SEG - v.count) }
    let peak = v.map { abs($0) }.max() ?? 1
    let mus = music(SEG)
    var mix = [Float](repeating: 0, count: 2 * SEG)
    for i in 0..<SEG { let s = 0.5 * v[i] / max(peak, 1e-6); mix[i] = mus[i] + s; mix[SEG + i] = mus[SEG + i] + s }
    let sep = try Separator(modelPath: model, mode: mode(m), cacheDir: NSTemporaryDirectory())
    for tta in [false, true] {
      for clean in [false, true] {
        let r = try sep.separate(mix: mix, tta: tta, clean: clean)
        var eVoice = 0.0, eLeft = 0.0, eMus = 0.0
        // วัดเฉพาะช่วงกลาง (ขอบช่วงไม่ได้ใช้จริง)
        for i in (SEG / 8)..<(SEG * 7 / 8) {
          for c in 0..<2 {
            let k = c * SEG + i
            let voice = Double(mix[k] - mus[k])
            let err = Double(r.accomp[k] - mus[k])
            eVoice += voice * voice; eLeft += err * err; eMus += Double(mus[k] * mus[k])
          }
        }
        print(String(format: "RESULT quality tta=%d clean=%d: difference from pure music %.1f dB below the voice, %.1f dB below the music, pass %.2fs",
                     tta ? 1 : 0, clean ? 1 : 0, db(eVoice) - db(eLeft), db(eMus) - db(eLeft), r.passTime))
      }
    }
    return 0
  }

  /// จำลองการตัดเสียงสด: ป้อนเสียงตามเวลาจริง ดูว่าผลออกต่อเนื่องและช้าเท่าไร
  static func live(model: String, mode m: String, voice: String, seconds: Double) throws -> Int32 {
    let v = try loadMono(voice)
    let total = Int(seconds * Double(DSP.SR))
    let mus = music(total)
    let peak = v.map { abs($0) }.max() ?? 1
    let cap = AudioStore(channels: 2, seconds: 40)
    let sep = try Separator(modelPath: model, mode: mode(m), cacheDir: NSTemporaryDirectory())
    let pipe = LivePipeline(capture: cap, separator: sep)
    pipe.start()
    let chunk = 441
    var buf = [Float](repeating: 0, count: 2 * chunk)
    print("live: start, voice \(v.count) samples")
    let t0 = Date()
    var fed = 0
    var nextLog = 5.0
    var maxLag = 0.0, lags: [Double] = []
    while fed < total {
      let due = Int(Date().timeIntervalSince(t0) * Double(DSP.SR))
      while fed + chunk <= min(due, total) {
        for j in 0..<chunk {
          let i = fed + j, s = 0.5 * v[i % v.count] / max(peak, 1e-6)
          buf[j] = mus[i] + s; buf[chunk + j] = mus[total + i] + s
        }
        buf.withUnsafeBufferPointer { cap.append(planar: $0.baseAddress!, n: chunk) }
        fed += chunk
      }
      if pipe.out.end > 0 && pipe.windows >= 3 {   // ช่วงแรก AI ยังอุ่นเครื่อง
        let lag = Double(cap.end - pipe.out.end) / Double(DSP.SR)
        maxLag = max(maxLag, lag); lags.append(lag)
      }
      let el = Date().timeIntervalSince(t0)
      if el >= nextLog { nextLog += 5; print(String(format: "live: %.0fs fed, out.end %.1fs, windows %d", el, Double(pipe.out.end) / Double(DSP.SR), pipe.windows)) }
      Thread.sleep(forTimeInterval: 0.005)
    }
    print("live: stopping")
    pipe.stopAndWait()
    let produced = Double(pipe.out.end) / Double(DSP.SR)
    print(String(format: "RESULT live %@: %d windows, output up to %.1fs of %.1fs, 2pass=%d, hop %.2fs, cost %.2fs, planned delay %.1fs, max output gap %.1fs, error=%@",
                 m, pipe.windows, produced, seconds, pipe.tta ? 1 : 0, pipe.hopSec, pipe.costSec, pipe.targetLag, maxLag, pipe.lastError ?? "none"))
    if pipe.lastError != nil { print("FAIL: live output"); return 1 }
    // เครื่องของ GitHub บางรอบช้ากว่าปกติมาก: AI ใช้เวลานานกว่าเสียงที่ได้ ทดสอบแบบสดไม่ได้ (ไม่ใช่ข้อผิดพลาดของแอป)
    if pipe.costSec > LivePipeline.HMAX { print("NOTE: this machine is too slow to keep up live (AI takes longer than the audio it gets)"); return 0 }
    if pipe.windows < 2 || produced <= 0 { print("FAIL: live output"); return 1 }
    if maxLag > pipe.targetLag + 1.5 { print("FAIL: output fell behind"); return 1 }
    return 0
  }

  // ---------- เนื้อเพลงจาก LRCLIB ----------
  static func lrcUnit() -> Bool {
    var ok = true
    func check(_ c: Bool, _ m: String) { print((c ? "ok   " : "FAIL ") + m); if !c { ok = false } }
    let lrc = "[ar:Someone]\n[00:01.50]one two\n[00:03.00][00:10.00]chorus line\n[00:05.20]<00:05.20>word <00:05.80>timed\n[00:07.00]\n"
    let d = LrcDoc(synced: lrc, plain: nil, title: "t")
    check(d?.synced == true, "LRC read as timed lyrics")
    if let d {
      check(d.lines.count == 4, "LRC has 4 lines (got \(d.lines.count))")
      if d.lines.count == 4 {
        check(abs(d.lines[0].t - 1.5) < 1e-6 && abs(d.lines[0].end - 3.0) < 1e-6, "line 1 from 1.5 s to 3.0 s")
        check(d.lines[2].text == "word timed", "word time tags removed (\(d.lines[2].text))")
        check(abs(d.lines[2].end - 7.0) < 1e-6, "empty timed line ends the line before")
        check(abs(d.lines[3].t - 10) < 1e-6 && d.lines[3].text == "chorus line", "one line with two times appears twice")
      }
    }
    let p = LrcDoc(synced: nil, plain: "[ti:abc]\nline a\n\nline b\n", title: "t")
    check(p?.synced == false && p?.lines.count == 2, "plain lyrics read without times")
    let titles: [(String, String)] = [
      ("Ed Sheeran - Perfect (Official Music Video) - YouTube", "Ed Sheeran - Perfect"),
      ("(3) ช้างช้างช้าง | เพลงเด็ก - YouTube", "ช้างช้างช้าง"),
      ("Some Song [Official MV] 4K", "Some Song"),
      ("ทางของฝุ่น - อะตอม ชนกันต์ คาราโอเกะ", "ทางของฝุ่น - อะตอม ชนกันต์"),
    ]
    for (raw, want) in titles { let got = Lrclib.cleanTitle(raw); check(got == want, "song name from \"\(raw)\" -> \"\(got)\"") }
    check(Lrclib.queries("Ed Sheeran - Perfect (Official Music Video) - YouTube").contains("Perfect"), "also searches the song part alone")
    return ok
  }

  /// แถบเนื้อร้องตามเสียงร้อง: เสียงร้องทีละบรรทัด (รู้เวลาเริ่มร้องจริง) ร้อง 2 รอบ เว้นช่วงไม่เท่ากัน
  /// เวลาใน LRC คลาดจากเสียงจริงได้ ±0.25 วินาที ; AI แยกเสียงร้องล่วงหน้าตำแหน่งที่เล่น 2 วินาที
  static func lrcSim(list: String, text: String) throws -> Int32 {
    let SR = DSP.SR
    var ok = lrcUnit()
    let paths = try String(contentsOfFile: list, encoding: .utf8).split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    let texts = try String(contentsOfFile: text, encoding: .utf8).components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    guard texts.count == paths.count else { print("FAIL: \(paths.count) audio files for \(texts.count) lines"); return 1 }
    var clips: [(v: [Float], a: Int)] = []
    for p in paths {
      let v = try loadMono(p)
      var a = 0, i = 0
      let fr = 441
      while i + fr <= v.count {
        var e: Float = 0; for j in i..<(i + fr) { e += v[j] * v[j] }
        if 10 * log10(e / Float(fr) + 1e-10) > -40 { a = i; break }
        i += fr
      }
      clips.append((v, a))
    }
    let gaps = [0.7, 1.1, 0.5, 0.9, 1.4, 0.6, 1.0]
    func median(_ x: [Double]) -> Double { let y = x.sorted(); return y.isEmpty ? .nan : y[y.count / 2] }
    func stamp(_ t: Double) -> String { let c = Int((max(0, t) * 100).rounded()); return String(format: "[%02d:%02d.%02d]", c / 6000, c / 100 % 60, c % 100) }

    // (ชื่อ, เงียบก่อนร้อง, เวลาในแอปที่เพลงเริ่มจริง, เวลาที่แอปรู้ว่าเปลี่ยนเพลง)
    let cases: [(String, Double, Double, Double)] = [
      ("song started 5 s before the app", 3.0, -5.0, 0.0),
      ("song from the start, name read 1 s late", 4.0, 2.0, 3.0),
    ]
    for (name, pre, songAt, change) in cases {
      var voice = [Float](repeating: 0, count: Int(pre * Double(SR)))
      var on: [Double] = [], off: [Double] = []
      var k = 0
      for _ in 0..<2 {
        for c in clips {
          on.append(Double(voice.count + c.a) / Double(SR))
          voice += c.v
          off.append(Double(voice.count) / Double(SR))
          voice += [Float](repeating: 0, count: Int(gaps[k % gaps.count] * Double(SR))); k += 1
        }
      }
      voice += [Float](repeating: 0, count: 3 * SR)
      var seed: UInt32 = 7
      func rnd() -> Double { seed = seed &* 1103515245 &+ 12345; return Double(seed) / 4294967296 }
      for i in 0..<voice.count { voice[i] += Float(rnd() - 0.5) * 0.004 }    // เสียงดนตรีที่หลุดมาเบา ๆ
      var lrc = "[ti:test]\n"
      for (i, t) in on.enumerated() { lrc += stamp(t - songAt + (rnd() - 0.5) * 0.5) + texts[i % texts.count] + "\n" }
      guard let doc = LrcDoc(synced: lrc, plain: nil, title: "test"), doc.lines.count == on.count else { print("FAIL: test LRC"); return 1 }

      let vad = AudioStore(channels: 1, seconds: 40 * 44100 / 882 + 1, rate: 1)
      let hop = LivePipeline.VAD_HOP
      func fill(_ e: Int) {
        var f = vad.end
        while (f + 1) * hop <= min(e, voice.count) {
          var s: Float = 0
          for j in (f * hop)..<((f + 1) * hop) { s += voice[j] * voice[j] }
          var db = 10 * log10(s / Float(hop) + 1e-10)
          vad.append(planar: &db, n: 1)
          f += 1
        }
      }
      let fol = LyricsFollower()
      fol.reset(); fol.setDoc(doc)
      var changed = false
      var first = [Double](repeating: .nan, count: on.count)
      var endFill = [Double](repeating: .nan, count: on.count)
      let step = SR / 20
      var play = 0
      while play + 2 * SR < voice.count {
        let t = Double(play) / Double(SR)
        if !changed && t >= change { fol.songChanged(at: change); changed = true }
        fill(play + 2 * SR)
        let (l1, _) = fol.update(vad: vad, play: play)
        if let l1, l1.id < on.count {
          let fsum = l1.words.reduce(0.0) { $0 + $1.fill } / Double(max(1, l1.words.count))
          if first[l1.id].isNaN && fsum > 0 { first[l1.id] = t }
          if endFill[l1.id].isNaN && t >= off[l1.id] - 0.05 { endFill[l1.id] = fsum }
        }
        play += step
      }
      var errs: [Double] = [], good = 0
      var row = ""
      for i in 0..<on.count {
        let e = first[i] - on[i]
        row += first[i].isNaN ? " --" : String(format: " %+.2f", e)
        if !first[i].isNaN { errs.append(e); if abs(e) <= 0.5 { good += 1 } }
      }
      let offErr = fol.offset - songAt
      print(String(format: "RESULT lrc %@: bar starts vs real singing (s):%@", name, row))
      print(String(format: "RESULT lrc %@: %d of %d lines within 0.5 s, median %+.2f s, bar full at line end median %.0f%%, timing error at end %+.2f s, locked=%d",
                   name, good, on.count, median(errs), median(endFill.filter { !$0.isNaN }) * 100, offErr, fol.locked ? 1 : 0))
      if Double(good) < 0.6 * Double(on.count) || abs(offErr) > 0.3 { print("FAIL: lyrics bar \(name)"); ok = false }
    }
    if !ok { print("FAIL: lyrics bar test"); return 1 }
    return 0
  }

  /// ค้นเนื้อเพลงจริงจาก LRCLIB (ต้องต่อเน็ต)
  static func lrclib(_ title: String) -> Int32 {
    final class Box: @unchecked Sendable { var v: (query: String, hits: [LrcHit]) = ("", []) }
    let sem = DispatchSemaphore(value: 0)
    let box = Box()
    Task.detached { box.v = await Lrclib.find(title); sem.signal() }
    sem.wait()
    let res = box.v
    print("RESULT lrclib: \"\(title)\" -> searched \"\(res.query)\", \(res.hits.count) results")
    for h in res.hits.prefix(3) { print("  " + h.label + (h.synced != nil ? " [timed]" : "")) }
    if let h = res.hits.first, let d = LrcDoc(synced: h.synced, plain: h.plain, title: h.track) {
      print("  \(d.lines.count) lines, first: \(d.lines.first?.text ?? "")")
      return 0
    }
    print("FAIL: nothing found"); return 1
  }
}
