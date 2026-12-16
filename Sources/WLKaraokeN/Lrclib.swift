// Lrclib.swift — หาเนื้อเพลงจาก LRCLIB (lrclib.net ใช้ที่บ้าน) และอ่านชื่อเพลงที่กำลังเล่นบน Mac
import AppKit
import Foundation

struct LrcHit: Identifiable, Equatable {
  let id: Int
  let track: String
  let artist: String
  let duration: Double
  let synced: String?
  let plain: String?
  var label: String {
    let a = artist.isEmpty ? track : "\(track) – \(artist)"
    return a + (synced != nil ? "" : " (ไม่มีเวลากำกับ)")
  }
}

enum Lrclib {
  /// ค้นเนื้อเพลง: เพลงที่มีเวลากำกับมาก่อน
  static func search(_ q: String) async throws -> [LrcHit] {
    var c = URLComponents(string: "https://lrclib.net/api/search")!
    c.queryItems = [URLQueryItem(name: "q", value: q)]
    var r = URLRequest(url: c.url!)
    r.setValue("WLKaraokeN/0.3", forHTTPHeaderField: "User-Agent")
    r.timeoutInterval = 15
    let (data, resp) = try await URLSession.shared.data(for: r)
    if let h = resp as? HTTPURLResponse, h.statusCode != 200 { throw SepError(description: "LRCLIB ตอบกลับ \(h.statusCode)") }
    guard let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
    var hits: [LrcHit] = []
    for o in arr {
      if (o["instrumental"] as? Bool) == true { continue }
      let syn = (o["syncedLyrics"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      let pl = (o["plainLyrics"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      if syn == nil && pl == nil { continue }
      hits.append(LrcHit(id: o["id"] as? Int ?? hits.count, track: o["trackName"] as? String ?? "",
                         artist: o["artistName"] as? String ?? "", duration: o["duration"] as? Double ?? 0,
                         synced: syn, plain: pl))
    }
    return hits.filter { $0.synced != nil } + hits.filter { $0.synced == nil }
  }

  /// ค้นหลายแบบจากชื่อเดียว (ทั้งชื่อ แล้วแยกส่วนชื่อเพลง/ศิลปิน) จนกว่าจะเจอ
  static func find(_ title: String) async -> (query: String, hits: [LrcHit]) {
    var tried = Set<String>()
    for q in queries(title) where !tried.contains(q) {
      tried.insert(q)
      if let h = try? await search(q), !h.isEmpty { return (q, h) }
    }
    return (cleanTitle(title), [])
  }

  static func queries(_ title: String) -> [String] {
    let full = cleanTitle(title)
    var out = [full]
    let raw = title.replacingOccurrences(of: #"\s*[-–—]\s*YouTube( Music)?\s*$"#, with: "", options: .regularExpression)
    for part in raw.components(separatedBy: "|") + full.components(separatedBy: CharacterSet(charactersIn: "-–—")) {
      let c = cleanTitle(part)
      if LyricKey.count(c) >= 2 { out.append(c) }
    }
    return out.filter { LyricKey.count($0) >= 2 }
  }

  /// ตัดส่วนที่ไม่ใช่ชื่อเพลงออกจากชื่อแท็บ เช่น " - YouTube", (Official MV), | ค่ายเพลง
  static func cleanTitle(_ raw: String) -> String {
    var s = raw
    s = s.replacingOccurrences(of: #"^\(\d+\)\s*"#, with: "", options: .regularExpression)             // (3) แจ้งเตือน
    s = s.replacingOccurrences(of: #"\s*[-–—]\s*YouTube( Music)?\s*$"#, with: "", options: .regularExpression)
    if let r = s.range(of: "|") { s = String(s[..<r.lowerBound]) }
    s = s.replacingOccurrences(of: #"[\(\[【「『][^\)\]】」』]*[\)\]】」』]"#, with: " ", options: .regularExpression)
    let junk = ["official music video", "official lyric video", "official video", "official audio", "official mv",
                "lyric video", "lyrics video", "music video", "lyrics", "lyric", "karaoke", "mv", "4k", "hd", "audio",
                "คาราโอเกะ", "เนื้อเพลง", "ฟังเพลง"]
    for j in junk {
      s = s.replacingOccurrences(of: "(?i)(^|\\s)" + NSRegularExpression.escapedPattern(for: j) + "(?=\\s|$)", with: " ", options: .regularExpression)
    }
    s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    return s.trimmingCharacters(in: CharacterSet(charactersIn: " -–—|:・\t"))
  }
}

/// อ่านชื่อเพลงที่กำลังเล่น: แท็บ YouTube ใน Chrome/Edge/Brave/Safari หรือเพลงใน Music/Spotify
/// (ครั้งแรก macOS จะถามว่าให้ WL Karaoke N ควบคุมแอปนั้นได้ไหม)
enum NowPlaying {
  enum Kind { case chromium, safari, player }
  static let sources: [(bundle: String, name: String, kind: Kind)] = [
    ("com.google.Chrome", "Chrome", .chromium),
    ("com.microsoft.edgemac", "Edge", .chromium),
    ("com.brave.Browser", "Brave", .chromium),
    ("com.apple.Safari", "Safari", .safari),
    ("com.apple.Music", "Music", .player),
    ("com.spotify.client", "Spotify", .player),
  ]

  struct Found { let title: String; let from: String }
  enum Outcome { case found(Found), none, notAllowed(String) }

  /// อ่านชื่อ (ใช้เวลา เรียกนอกเธรดหลัก) ; prefer = bundle ของแอปที่เลือกเป็นแหล่งเสียง
  static func read(prefer: String?, running: Set<String>) -> Outcome {
    var order = sources.filter { running.contains($0.bundle) }
    if let prefer, let i = order.firstIndex(where: { $0.bundle == prefer }) { order.insert(order.remove(at: i), at: 0) }
    var denied: String?
    for s in order {
      switch run(script(s.bundle, s.kind)) {
      case .ok(let t) where !t.isEmpty: return .found(Found(title: t, from: s.name))
      case .denied: denied = denied ?? s.name
      default: break
      }
    }
    if let denied { return .notAllowed(denied) }
    return .none
  }

  static func script(_ id: String, _ k: Kind) -> String {
    switch k {
    case .chromium:
      return """
      tell application id "\(id)"
        try
          set t to active tab of front window
          if (URL of t) contains "youtube.com/watch" then return title of t
        end try
        repeat with w in windows
          repeat with t in tabs of w
            if (URL of t) contains "youtube.com/watch" then return title of t
          end repeat
        end repeat
        return ""
      end tell
      """
    case .safari:
      return """
      tell application id "\(id)"
        try
          set t to current tab of front window
          if (URL of t) contains "youtube.com/watch" then return name of t
        end try
        repeat with w in windows
          repeat with t in tabs of w
            if (URL of t) contains "youtube.com/watch" then return name of t
          end repeat
        end repeat
        return ""
      end tell
      """
    case .player:
      return """
      tell application id "\(id)"
        if player state is playing then return (name of current track) & " - " & (artist of current track)
        return ""
      end tell
      """
    }
  }

  enum RunResult { case ok(String), denied, failed }
  static func run(_ src: String) -> RunResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", src]
    let out = Pipe(), err = Pipe()
    p.standardOutput = out; p.standardError = err
    do { try p.run() } catch { return .failed }
    let deadline = Date().addingTimeInterval(60)      // ครั้งแรกรอผู้ใช้ตอบหน้าต่างขออนุญาต
    while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
    if p.isRunning { p.terminate(); return .failed }
    let o = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let e = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    if p.terminationStatus != 0 { return e.contains("-1743") ? .denied : .failed }
    return .ok(o.trimmingCharacters(in: .whitespacesAndNewlines))
  }
}
