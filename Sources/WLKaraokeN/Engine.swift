// Engine.swift — ตัวควบคุมหลักของแอป: เลือกแหล่งเสียง เริ่ม/หยุด คีย์ เนื้อเพลง
import AppKit
import Foundation
import SwiftUI

@MainActor
final class Engine: ObservableObject {
  // แหล่งเสียง
  @Published var apps: [AudioApp] = []
  @Published var selectedPID: pid_t = 0          // 0 = ทั้งเครื่อง
  @Published private(set) var running = false
  @Published private(set) var busy = false
  // สถานะ
  @Published private(set) var aiReady = false
  @Published private(set) var aiStatus = "กำลังเตรียม AI แยกเสียง…"
  @Published private(set) var status = "ยังไม่เริ่ม"
  @Published private(set) var errorText: String?
  // ตัวเลือก
  @Published var key = 0 { didSet { player?.setKey(key) } }
  @Published var allow2Pass = true { didSet { pipeline?.allowTTA = allow2Pass } }
  @Published var strong = true { didSet { pipeline?.clean = strong } }
  @Published var guide = 0 { didSet { player?.setGuide(guide); UserDefaults.standard.set(guide, forKey: "guide") } }   // เสียงนักร้องนำทาง %
  // เนื้อเพลง
  @Published var lyricsText = "" { didSet { lyricsChanged() } }
  @Published var lyricsMode: LyricsMode = .auto { didSet { lyrics.setMode(lyricsMode); UserDefaults.standard.set(lyricsMode.rawValue, forKey: "lyricsMode") } }
  @Published var lyricsLang = "th" { didSet { lyrics.setLang(lyricsLang); UserDefaults.standard.set(lyricsLang, forKey: "lyricsLang") } }   // ภาษาเนื้อที่ AI เขียน
  @Published private(set) var line1: LineView?
  @Published private(set) var line2: LineView?
  @Published private(set) var heardStatus = ""
  @Published private(set) var whisperState: WhisperState = .missing
  enum WhisperState: Equatable { case missing, downloading(Double), loading, ready, failed(String) }

  private let capture = AudioStore(channels: 2, seconds: 40)
  private lazy var tap = AudioTap(store: capture)
  private var separator: Separator?
  private var pipeline: LivePipeline?
  private var player: AudioOut?
  private let lyrics = LyricsEngine()
  private var timer: Timer?
  private let ctl = DispatchQueue(label: "wl.ctl", qos: .userInitiated)
  private let downloader = Downloader()
  private var startedAt = Date()

  static var supportDir: URL {
    let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("WLKaraokeN")
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
  }
  /// ให้ดนตรีช้าลงเพิ่มเมื่อ AI ฟังเนื้อร้องทำงาน เพื่อให้ AI ได้ยินเสียงร้องก่อนเสียงจะออกลำโพง
  /// (แถบเนื้อร้องไม่ต้องเดาล่วงหน้า และเนื้อที่ AI เขียนเองขึ้นก่อนร้อง)
  nonisolated static let LYRIC_DELAY_PASTE = 1.5
  nonisolated static let LYRIC_DELAY_AUTO = 2.5
  private var lyricDelay: Double {
    guard lyrics.active else { return 0 }
    return lyrics.currentMode == .auto ? Engine.LYRIC_DELAY_AUTO : Engine.LYRIC_DELAY_PASTE
  }

  static var modelPath: String? { Bundle.main.path(forResource: "htdemucs_vocals", ofType: "onnx") }
  var whisperPath: URL { Engine.supportDir.appendingPathComponent(Whisper.modelFile) }

  init() {
    lyricsText = UserDefaults.standard.string(forKey: "lyrics") ?? ""
    lyricsMode = LyricsMode(rawValue: UserDefaults.standard.string(forKey: "lyricsMode") ?? "") ?? .auto
    lyrics.setLyrics(lyricsText)      // didSet ไม่ทำงานใน init
    lyrics.setMode(lyricsMode)
    lyricsLang = UserDefaults.standard.string(forKey: "lyricsLang") == "en" ? "en" : "th"
    lyrics.setLang(lyricsLang)
    guide = UserDefaults.standard.integer(forKey: "guide")
    refreshApps()
    prepareAI()
    // AI ฟังเนื้อร้อง: ถ้ายังไม่มีไฟล์ ให้โหลดเองตั้งแต่เปิดแอป (ครั้งเดียว) เนื้อร้องจะขึ้นได้โดยไม่ต้องกดอะไร
    if FileManager.default.fileExists(atPath: whisperPath.path) { loadWhisper() } else { downloadWhisper() }
    timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
  }

  // MARK: แหล่งเสียง
  func refreshApps() { apps = CA.audioApps() }
  var selectedApp: AudioApp? { selectedPID == 0 ? nil : apps.first { $0.pid == selectedPID } }

  // MARK: AI แยกเสียง: เลือกวิธีที่เร็วและให้ผลถูกต้องบนเครื่องนี้ (ครั้งแรกอาจนานหลายนาที)
  private func prepareAI() {
    guard let path = Engine.modelPath else { aiStatus = "ไม่พบไฟล์ AI ในแอป"; return }
    let cache = Engine.supportDir.appendingPathComponent("coreml-cache").path
    try? FileManager.default.createDirectory(atPath: cache, withIntermediateDirectories: true)
    let saved = UserDefaults.standard.string(forKey: "sepMode")
    ctl.async { [weak self] in
      var chosen: Separator?
      var note = ""
      let order: [Separator.Mode]
      if let saved, let m = Separator.Mode.allCases.first(where: { $0.label == saved }) { order = [m] + Separator.Mode.allCases.filter { $0 != m } }
      else { order = [.coremlAll, .coremlGPU, .cpu] }
      var best: (Separator, Double)?
      let mix = Separator.testMix()
      for m in order {
        Task { @MainActor in self?.aiStatus = "กำลังทดสอบ AI แบบ \(m.label)… (ครั้งแรกอาจนานหลายนาที)" }
        do {
          let s = try Separator(modelPath: path, mode: m, cacheDir: m == .cpu ? nil : cache)
          _ = try s.separate(mix: mix, tta: false)               // รอบแรกมักช้า (เตรียมตัว)
          let r = try s.separate(mix: mix, tta: false)
          if best == nil || r.passTime < best!.1 { best = (s, r.passTime) }
          if saved != nil || r.passTime < 0.5 { break }          // เร็วพอแล้ว ไม่ต้องลองแบบอื่น
        } catch { note = "\(m.label): \(error)" }
      }
      chosen = best?.0
      let pass = best?.1 ?? 0
      Task { @MainActor in
        guard let self else { return }
        if let chosen {
          self.separator = chosen
          self.aiReady = true
          UserDefaults.standard.set(chosen.mode.label, forKey: "sepMode")
          self.aiStatus = String(format: "AI พร้อม (%@, รอบละ %.2f วินาที)", chosen.mode.label, pass)
        } else {
          self.aiStatus = "เปิด AI ไม่ได้: \(note)"
        }
      }
    }
  }

  // MARK: เริ่ม/หยุด
  func toggle() { running ? stop() : start() }

  func start() {
    guard let sep = separator, !busy else { return }
    busy = true; errorText = nil
    let app = selectedApp
    let old = pipeline
    let capture = self.capture, tap = self.tap
    let allow = allow2Pass, strong = self.strong, key = self.key, guide = self.guide, extra = lyricDelay
    ctl.async { [weak self] in
      old?.stopAndWait()
      let pipe = LivePipeline(capture: capture, separator: sep)
      let out = AudioOut(capture: capture, out: pipe.out, vocal: pipe.vocal)
      pipe.allowTTA = allow; pipe.clean = strong
      out.setKey(key); out.setGuide(guide)
      capture.reset(to: 0)
      var err: String?
      do {
        try tap.start(app: app)
        pipe.start()
        try out.start(lag: pipe.targetLag + extra)
      } catch { err = "\(error)"; tap.stop(); pipe.stop(); out.stop() }
      Task { @MainActor in
        guard let self else { return }
        self.busy = false
        if let err { self.errorText = err; return }
        self.pipeline = pipe; self.player = out
        self.running = true; self.startedAt = Date()
        self.lyrics.reset()
      }
    }
  }

  func stop() {
    tap.stop()                 // คืนเสียงต้นฉบับทันที
    player?.stop()
    pipeline?.stop()
    running = false
    status = "หยุดแล้ว"
  }

  // MARK: เนื้อเพลง
  private func lyricsChanged() {
    UserDefaults.standard.set(lyricsText, forKey: "lyrics")
    lyrics.setLyrics(lyricsText)
  }
  func restartLyrics() { lyrics.reset() }

  func openLyricsFile() {
    let p = NSOpenPanel()
    p.allowedContentTypes = [.plainText, .init(filenameExtension: "lrc") ?? .plainText]
    p.allowsMultipleSelection = false
    if p.runModal() == .OK, let u = p.url {
      if let s = try? String(contentsOf: u, encoding: .utf8) { lyricsText = s }
      else if let d = try? Data(contentsOf: u), let s = String(data: d, encoding: .utf16) ?? String(data: d, encoding: .isoLatin1) { lyricsText = s }
    }
  }

  func downloadWhisper() {
    if case .downloading = whisperState { return }
    whisperState = .downloading(0)
    let dest = whisperPath
    downloader.fetch(Whisper.modelURL, to: dest, progress: { p in
      Task { @MainActor [weak self] in self?.whisperState = .downloading(p) }
    }, done: { r in
      Task { @MainActor [weak self] in
        switch r {
        case .success: self?.loadWhisper()
        case .failure(let e): self?.whisperState = .failed("ดาวน์โหลดไม่สำเร็จ: \(e.localizedDescription)")
        }
      }
    })
  }

  private func loadWhisper() {
    whisperState = .loading
    let path = whisperPath.path
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let w = Whisper(path: path, aheads: Whisper.AHEADS_LARGE_V3_TURBO, gpu: true)
      Task { @MainActor in
        guard let self else { return }
        if let w { self.lyrics.setWhisper(w); self.whisperState = .ready }
        else { self.whisperState = .failed("เปิด AI ฟังเนื้อร้องไม่ได้ (ไฟล์อาจเสีย ลองลบแล้วโหลดใหม่)") }
      }
    }
  }

  // MARK: อัปเดตหน้าจอ 30 ครั้งต่อวินาที
  private func tick() {
    guard running, let pipe = pipeline, let out = player else { return }
    out.setTargetLag(pipe.targetLag + lyricDelay)
    lyrics.tick(vocal: pipe.vocal, vad: pipe.vad)
    let (a, b) = lyrics.lines(at: out.playIndex, vad: pipe.vad)
    if a != line1 { line1 = a }
    if b != line2 { line2 = b }
    if let e = pipe.lastError { errorText = e }
    let lag = out.currentLag
    var s: String
    if out.playIndex < 0 {
      s = capture.end == 0 ? "รอเสียงเข้ามา… (เปิดเพลงได้เลย)" : String(format: "กำลังเริ่ม… %.0f วินาที", Date().timeIntervalSince(startedAt))
    } else {
      s = pipe.usingTwoPass ? "AI 2 รอบ" : "AI 1 รอบ"
      s += String(format: " · เสียงช้ากว่าต้นฉบับ %.1f วินาที", lag)
      if pipe.costSec > 0 { s += String(format: " · เร็ว %.1fx", Double(DSP.SEG) / Double(DSP.SR) / pipe.costSec) }
      if out.holds > 0 { s += " · สะดุด \(out.holds) ครั้ง" }
    }
    if status != s { status = s }
    var h = ""
    if lyrics.active {
      h = lyricsMode == .auto ? "AI กำลังเขียนเนื้อร้องจากเสียงร้อง: ได้ยิน \(lyrics.lastHeard) ตัวล่าสุด"
                              : "AI ฟังเนื้อร้อง: ได้ยิน \(lyrics.lastHeard) ตัวล่าสุด"
    }
    if heardStatus != h { heardStatus = h }
  }
}
