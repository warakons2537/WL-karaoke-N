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
  // เนื้อเพลง (ค้นจาก LRCLIB)
  @Published var songQuery = ""                       // ชื่อเพลงที่ใช้ค้น (แอปอ่านให้เอง หรือพิมพ์เอง)
  @Published private(set) var hits: [LrcHit] = []
  @Published private(set) var chosen: LrcHit?
  @Published private(set) var lyricsStatus = "เปิดเพลงใน YouTube หรือแอปเพลง แล้วกดเริ่ม แอปจะหาเนื้อเพลงให้เอง"
  @Published private(set) var line1: LineView?
  @Published private(set) var line2: LineView?

  private let capture = AudioStore(channels: 2, seconds: 40)
  private lazy var tap = AudioTap(store: capture)
  private var separator: Separator?
  private var pipeline: LivePipeline?
  private var player: AudioOut?
  private let follower = LyricsFollower()
  private var detectedTitle = ""
  private var reading = false
  private var lastRead = Date.distantPast
  private var searchID = 0
  private var timer: Timer?
  private let ctl = DispatchQueue(label: "wl.ctl", qos: .userInitiated)
  private var startedAt = Date()

  static var supportDir: URL {
    let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("WLKaraokeN")
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
  }
  static var modelPath: String? { Bundle.main.path(forResource: "htdemucs_vocals", ofType: "onnx") }

  init() {
    guide = UserDefaults.standard.integer(forKey: "guide")
    refreshApps()
    prepareAI()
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
    let allow = allow2Pass, strong = self.strong, key = self.key, guide = self.guide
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
        try out.start(lag: pipe.targetLag)
      } catch { err = "\(error)"; tap.stop(); pipe.stop(); out.stop() }
      Task { @MainActor in
        guard let self else { return }
        self.busy = false
        if let err { self.errorText = err; return }
        self.pipeline = pipe; self.player = out
        self.running = true; self.startedAt = Date()
        self.follower.reset()
        self.detectedTitle = ""
        self.lastRead = .distantPast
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
  /// เวลาในแอปตอนนี้ (วินาทีของเสียงที่รับเข้ามา)
  private var captureSec: Double { Double(capture.end) / Double(DSP.SR) }

  /// ค้นตามชื่อในช่อง (กดค้นหาเอง: เพลงเดิม จับจังหวะใหม่)
  func searchLyrics() { search(songQuery, newSong: false) }
  func restartLyrics() { follower.resync(at: captureSec) }

  func choose(_ h: LrcHit) {
    chosen = h
    let d = LrcDoc(synced: h.synced, plain: h.plain, title: h.label)
    follower.setDoc(d)
    if d == nil { lyricsStatus = "เนื้อเพลงนี้ว่าง"; return }
    lyricsStatus = "เนื้อเพลง: \(h.label)" + (d!.synced ? "" : " · ไม่มีเวลากำกับ แถบอาจไม่ตรง")
  }

  private func search(_ title: String, newSong: Bool) {
    let q = title.trimmingCharacters(in: .whitespaces)
    if q.isEmpty { return }
    if newSong { follower.songChanged(at: captureSec); follower.setDoc(nil); chosen = nil; hits = [] }
    searchID += 1
    let id = searchID
    lyricsStatus = "กำลังหาเนื้อเพลง: \(Lrclib.cleanTitle(q))…"
    Task { @MainActor [weak self] in
      let r = await Lrclib.find(q)
      guard let self, id == self.searchID else { return }
      self.hits = r.hits
      if let h = r.hits.first { self.choose(h) }
      else { self.follower.setDoc(nil); self.chosen = nil; self.lyricsStatus = "ไม่พบเนื้อเพลง \"\(r.query)\" ลองแก้ชื่อเพลงในช่องแล้วกดค้นหา" }
    }
  }

  /// อ่านชื่อเพลงที่กำลังเล่นทุก 3 วินาที ; เปลี่ยนเพลงเมื่อไร หาเนื้อใหม่ให้เอง
  private func pollTitle() {
    guard !reading, Date().timeIntervalSince(lastRead) >= 3 else { return }
    reading = true; lastRead = Date()
    let prefer = selectedApp?.bundleID
    let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier })
    DispatchQueue.global(qos: .utility).async { [weak self] in
      let r = NowPlaying.read(prefer: prefer, running: running)
      Task { @MainActor in
        guard let self else { return }
        self.reading = false
        switch r {
        case .found(let f):
          // เทียบชื่อที่ตัดส่วนเกินแล้ว (เช่น ตัวเลขแจ้งเตือน "(3)" หน้าชื่อแท็บเปลี่ยนได้ แต่เพลงเดิม)
          let clean = Lrclib.cleanTitle(f.title)
          if clean != self.detectedTitle {
            self.detectedTitle = clean
            self.songQuery = Lrclib.cleanTitle(f.title)
            self.search(f.title, newSong: true)
          }
        case .notAllowed(let app):
          if self.chosen == nil { self.lyricsStatus = "อ่านชื่อเพลงจาก \(app) ไม่ได้ (ยังไม่อนุญาต) พิมพ์ชื่อเพลงแล้วกดค้นหาได้ หรืออนุญาตที่ การตั้งค่าระบบ > ความเป็นส่วนตัวและความปลอดภัย > การทำงานอัตโนมัติ" }
        case .none:
          break
        }
      }
    }
  }

  // MARK: อัปเดตหน้าจอ 30 ครั้งต่อวินาที
  private func tick() {
    guard running, let pipe = pipeline, let out = player else { return }
    out.setTargetLag(pipe.targetLag)
    pollTitle()
    let (a, b) = follower.update(vad: pipe.vad, play: out.playIndex)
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
  }
}
