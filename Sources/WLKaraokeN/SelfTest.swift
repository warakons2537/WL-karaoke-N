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
      case "--selftest-lyrics": return try lyrics(model: a[2], aheads: Int32(a[3]) ?? 4, voice: a[4], text: a[5])
      case "--selftest-lyricslive": return try lyricsLive(model: a[2], aheads: Int32(a[3]) ?? 4, list: a[4], text: a[5])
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
    if pipe.windows < 2 || pipe.lastError != nil || produced <= 0 { print("FAIL: live output"); return 1 }
    if pipe.costSec > LivePipeline.HMAX { print("NOTE: this machine is too slow to keep up live (AI takes longer than the audio it gets)") }
    else if maxLag > pipe.targetLag + 1.5 { print("FAIL: output fell behind"); return 1 }
    return 0
  }

  /// AI ฟังเนื้อร้องจากเสียงพูด แล้วเทียบกับเนื้อเพลงที่ให้ไว้
  static func lyrics(model: String, aheads: Int32, voice: String, text: String) throws -> Int32 {
    let lyr = try String(contentsOfFile: text, encoding: .utf8)
    let v = try loadMono(voice)
    guard let w = Whisper(path: model, aheads: aheads, gpu: true) else { print("FAIL: whisper open"); return 1 }
    let doc = LyricsDoc(text: lyr)
    let al = LyricAligner(doc: doc)
    let win = LyricsEngine.WIN, hop = Int(1.5 * Double(DSP.SR))
    var end = min(v.count, 2 * DSP.SR)
    var heardAll = 0, runs = 0, slow = 0.0
    while true {
      let start = max(0, end - win)
      let t0 = Date()
      let li = doc.line(containing: al.cursor)
      let prompt = doc.lines[li..<min(doc.lines.count, li + 2)].map { $0.text }.joined(separator: " ")
      let h = w.hear(mono44: Array(v[start..<end]), start: start, lang: doc.thai ? "th" : "en", prompt: prompt)
      slow = max(slow, Date().timeIntervalSince(t0))
      heardAll += h.count; runs += 1
      al.feed(h, now: end)
      if end >= v.count { break }
      end = min(v.count, end + hop)
    }
    print(String(format: "RESULT lyrics: %d runs, slowest %.2fs, heard %d chars, %d anchors, reached char %d of %d",
                 runs, slow, heardAll, al.anchors.count, al.cursor, doc.keys.count))
    // ตำแหน่งต้องเดินหน้าเรื่อย ๆ ตามเวลา
    var last = -1.0, back = 0
    var t = 0
    while t < v.count {
      if let p = al.position(at: t, voiced: { max(0, $1 - $0) }) { if p < last - 0.5 { back += 1 }; last = p }
      t += DSP.SR / 2
    }
    print("RESULT lyrics: position went backwards \(back) times")
    if al.anchors.count < 5 || Double(al.cursor) < 0.6 * Double(doc.keys.count) || back > 0 { print("FAIL: lyrics alignment"); return 1 }
    return 0
  }

  // ---------- จำลองการเล่นจริง: แถบเนื้อร้องช้ากว่าเสียงร้องเท่าไร ----------
  // เสียงร้อง = ไฟล์เสียงทีละบรรทัดต่อกัน (รู้เวลาเริ่มร้องแต่ละบรรทัดแน่นอน)
  // นาฬิกาจำลอง: AI แยกเสียงได้ล่วงหน้าตำแหน่งที่เล่นอยู่ 1.0 วินาที (+ เวลาที่ให้ดนตรีช้าลงเพิ่ม)
  // และถือว่า AI ฟังเนื้อร้องใช้เวลาครั้งละ 1.0 วินาที (ประมาณบน M4 ขณะแยกเสียงไปด้วย)
  static func lyricsLive(model: String, aheads: Int32, list: String, text: String) throws -> Int32 {
    let SR = DSP.SR
    let paths = try String(contentsOfFile: list, encoding: .utf8).split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    let lyr = try String(contentsOfFile: text, encoding: .utf8)
    let doc = LyricsDoc(text: lyr)
    guard doc.lines.count == paths.count else { print("FAIL: \(paths.count) audio files for \(doc.lines.count) lines"); return 1 }
    var voice = [Float](repeating: 0, count: SR)
    var onsets: [Int] = []
    for p in paths {
      let v = try loadMono(p)
      var a = 0
      let fr = 441
      var i = 0
      while i + fr <= v.count {
        var e: Float = 0; for j in i..<(i + fr) { e += v[j] * v[j] }
        if 10 * log10(e / Float(fr) + 1e-10) > -40 { a = i; break }
        i += fr
      }
      onsets.append(voice.count + a)
      voice += v
      voice += [Float](repeating: 0, count: Int(0.7 * Double(SR)))
    }
    voice += [Float](repeating: 0, count: 2 * SR)
    guard let w = Whisper(path: model, aheads: aheads, gpu: true) else { print("FAIL: whisper open"); return 1 }
    let vocal = AudioStore(channels: 1, seconds: 160)
    let vad = AudioStore(channels: 1, seconds: 160 * 44100 / 882 + 1, rate: 1)
    let took = 1.0
    var ok = true

    func fill(_ e: Int) {
      let a = vocal.end, b = min(e, voice.count)
      if b > a { voice[a..<b].withUnsafeBufferPointer { vocal.append(planar: $0.baseAddress!, n: b - a) } }
      let hop = LivePipeline.VAD_HOP
      var f = vad.end
      while (f + 1) * hop <= vocal.end {
        var s: Float = 0
        for j in (f * hop)..<((f + 1) * hop) { s += voice[j] * voice[j] }
        var db = 10 * log10(s / Float(hop) + 1e-10)
        vad.append(planar: &db, n: 1)
        f += 1
      }
    }
    func median(_ x: [Double]) -> Double { let y = x.sorted(); return y.isEmpty ? .nan : y[y.count / 2] }

    for mode in [LyricsMode.paste, .auto] {
      let extras = mode == .paste ? [0.0, Engine.LYRIC_DELAY_PASTE] : [0.0, Engine.LYRIC_DELAY_AUTO]
      for extra in extras {
        vocal.reset(to: 0); vad.reset(to: 0)
        let eng = LyricsEngine()
        eng.setWhisper(w); eng.setMode(mode); eng.setLang(doc.thai ? "th" : "en")
        if mode == .paste { eng.setLyrics(lyr) }
        let lead = Int((1.0 + extra) * Double(SR))
        var pending: (r: LyricsEngine.Result?, at: Int)?
        var nextRun = 0, runs = 0
        var realSlow = 0.0
        var reach = [Int?](repeating: nil, count: doc.lines.count)
        var seen = [Int?](repeating: nil, count: doc.lines.count)
        var t = 0
        while t < voice.count {
          fill(t + lead)
          if let p = pending, t >= p.at { if let r = p.r { eng.apply(r) }; pending = nil }
          if pending == nil, t >= nextRun, let job = eng.makeJob(vocal: vocal, end: vocal.end) {
            let t0 = Date()
            let r = LyricsEngine.run(job, vad: vad, whisper: w)
            realSlow = max(realSlow, Date().timeIntervalSince(t0))
            if mode == .auto && extra > 0, let r {
              func str(_ x: [TChar]) -> String { var v = String.UnicodeScalarView(); v.append(contentsOf: x.map { $0.s }); return String(v) }
              print(String(format: "  run at %.1fs heard: ", Double(job.end) / Double(SR)) + str(r.raw) + "  | kept: " + str(r.keptText))
            }
            runs += 1
            pending = (r, t + Int(took * Double(SR)))
            nextRun = t + Int(LyricsEngine.nextInterval(took: took) * Double(SR))
          }
          if mode == .paste {
            if let pos = eng.pastePosition(at: t, vad: vad) {
              for k in 0..<doc.lines.count where reach[k] == nil && pos >= Double(doc.lines[k].a) + 0.5 { reach[k] = t }
            }
          } else {
            let L = eng.autoAll()
            for k in 0..<onsets.count where seen[k] == nil {
              let lo = onsets[k] - Int(0.3 * Double(SR)), hi = onsets[k] + Int(0.6 * Double(SR))
              if L.contains(where: { $0.words.contains { $0.t0 >= lo && $0.t0 <= hi } }) { seen[k] = t }
            }
          }
          t += SR / 20
        }
        if let p = pending, let r = p.r { eng.apply(r) }
        let tag = String(format: "%@ extra %.1fs", mode == .paste ? "paste" : "auto", extra)
        if mode == .paste {
          var d: [Double] = []
          var s = ""
          for k in 0..<doc.lines.count {
            if let r = reach[k] { let x = Double(r - onsets[k]) / Double(SR); d.append(x); s += String(format: " %+.2f", x) } else { s += " never" }
          }
          print(String(format: "RESULT lyricslive %@: %d runs (real slowest %.2fs), bar reaches each line start late by (s):%@ ; median %+.2f s, %d of %d lines reached",
                       tag, runs, realSlow, s, median(d), d.count, doc.lines.count))
          if extra > 0 && d.count < (doc.lines.count * 6 + 9) / 10 { ok = false }
        } else {
          let L = eng.autoAll()
          var leads: [Double] = []
          var s = ""
          for k in 0..<onsets.count {
            if let v = seen[k] { let x = Double(onsets[k] - v) / Double(SR); leads.append(x); s += String(format: " %+.2f", x) } else { s += " never" }
          }
          // เทียบเนื้อที่ AI เขียนกับเนื้อจริง
          var keys: [UInt32] = []
          var bias: [Double] = []
          for l in L { for wd in l.words { for sc in wd.text.unicodeScalars { if let k = LyricKey.key(sc) { keys.append(k) } } } }
          for o in onsets {
            if let first = L.flatMap({ $0.words }).first(where: { $0.t0 >= o - Int(0.3 * Double(SR)) }) { bias.append(Double(first.t0 - o) / Double(SR)) }
          }
          let pairs = LyricAligner.localAlign(keys, doc.keys)
          let acc = Double(pairs.count) / Double(max(1, doc.keys.count))
          print(String(format: "RESULT lyricslive %@: %d runs (real slowest %.2fs), each line appears before it is sung by (s):%@ ; median %+.2f s",
                       tag, runs, realSlow, s, median(leads)))
          print(String(format: "RESULT lyricslive %@: AI wrote %d lines, %.0f%% of the real characters, word time vs real start median %+.2f s",
                       tag, L.count, acc * 100, median(bias)))
          for l in L { print("  AI: " + l.words.map { $0.text }.joined()) }
          if extra > 0 && acc < 0.3 { ok = false }
        }
      }
    }
    if !ok { print("FAIL: lyrics live simulation") ; return 1 }
    return 0
  }
}
