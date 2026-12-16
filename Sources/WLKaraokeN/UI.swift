// UI.swift — หน้าจอหลัก และหน้าต่างเนื้อเพลง (ขยายเต็มจอ/ต่อโปรเจกเตอร์ได้)
import AppKit
import SwiftUI

struct WLApp: App {
  @StateObject private var engine = Engine()
  var body: some Scene {
    WindowGroup("WL Karaoke N", id: "main") {
      ContentView().environmentObject(engine).frame(minWidth: 560, minHeight: 640)
    }
    Window("เนื้อเพลง", id: "lyrics") {
      LyricsWindow().environmentObject(engine)
    }
  }
}

struct ContentView: View {
  @EnvironmentObject var e: Engine
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      // แหล่งเสียง
      HStack {
        Picker("เสียงจาก", selection: $e.selectedPID) {
          Text("ทั้งเครื่อง").tag(pid_t(0))
          ForEach(e.apps) { a in Text(a.playing ? "\(a.name) ♪" : a.name).tag(a.pid) }
        }
        .disabled(e.running)
        Button("รีเฟรช") { e.refreshApps() }.disabled(e.running)
      }
      HStack(spacing: 12) {
        Button(action: { e.toggle() }) {
          Text(e.running ? "หยุด" : "เริ่มตัดเสียงร้อง").frame(minWidth: 150)
        }
        .controlSize(.large)
        .keyboardShortcut(.space, modifiers: [])
        .disabled(!e.aiReady || e.busy)
        VStack(alignment: .leading, spacing: 2) {
          Text(e.status).font(.callout)
          Text(e.aiStatus).font(.caption).foregroundStyle(.secondary)
        }
      }
      if let err = e.errorText { Text(err).font(.caption).foregroundStyle(.red).textSelection(.enabled) }

      // คีย์และตัวเลือก
      HStack(spacing: 10) {
        Text("คีย์")
        Button("−") { e.key -= 1 }.disabled(e.key <= -6)
        Text(e.key > 0 ? "+\(e.key)" : "\(e.key)").monospacedDigit().frame(width: 30)
        Button("+") { e.key += 1 }.disabled(e.key >= 6)
        Spacer()
        Toggle("AI 2 รอบ", isOn: $e.allow2Pass)
        Toggle("ตัดเข้ม", isOn: $e.strong)
      }
      HStack(spacing: 10) {
        Text("เสียงนักร้องนำทาง (%)")
        Picker("", selection: $e.guide) {
          Text("0").tag(0); Text("25").tag(25); Text("50").tag(50); Text("100").tag(100)
        }
        .pickerStyle(.segmented).labelsHidden().frame(width: 240)
      }

      Divider()

      // เนื้อเพลง
      HStack {
        Text("เนื้อเพลง").font(.headline)
        Spacer()
        if e.lyricsMode == .paste { Button("เปิดไฟล์ .txt / .lrc") { e.openLyricsFile() } }
        Button("เริ่มเนื้อเพลงใหม่") { e.restartLyrics() }
        Button("หน้าต่างเนื้อเพลง") { openWindow(id: "lyrics") }
      }
      Picker("", selection: $e.lyricsMode) {
        Text("AI ฟังแล้วเขียนเนื้อเอง").tag(LyricsMode.auto)
        Text("วางเนื้อเพลงเอง").tag(LyricsMode.paste)
        Text("ไม่แสดงเนื้อ").tag(LyricsMode.off)
      }
      .pickerStyle(.segmented).labelsHidden().frame(width: 460)
      if e.lyricsMode == .auto {
        HStack(spacing: 10) {
          Text("ภาษาของเพลง")
          Picker("", selection: $e.lyricsLang) {
            Text("ไทย").tag("th"); Text("อังกฤษ").tag("en")
          }
          .pickerStyle(.segmented).labelsHidden().frame(width: 160)
        }
      }
      if e.lyricsMode != .off {
        whisperRow
        LyricsBox(compact: true).frame(height: 110)
      }
      if e.lyricsMode == .off {
        Text("ไม่ใช้ AI ฟังเนื้อร้อง ดนตรีจึงไม่ต้องช้าลงเพิ่ม (เลือกก่อนกดเริ่มจะได้ผลทันที)")
          .font(.caption).foregroundStyle(.secondary)
        Spacer()
      } else if e.lyricsMode == .auto {
        Text("AI จะฟังเสียงร้องแล้วเขียนเนื้อขึ้นมาเอง (บางคำอาจผิด) ดนตรีจะช้าลงอีกประมาณ \(String(format: "%.1f", Engine.LYRIC_DELAY_AUTO)) วินาที เพื่อให้เนื้อขึ้นก่อนร้อง")
          .font(.caption).foregroundStyle(.secondary)
        Spacer()
      } else {
        Text("วางเนื้อเพลงด้านล่าง (บรรทัดละท่อน) แถบสีจะวิ่งตามเสียงร้องที่ AI ได้ยิน")
          .font(.caption).foregroundStyle(.secondary)
        TextEditor(text: $e.lyricsText)
          .font(.body)
          .border(Color.secondary.opacity(0.3))
      }
    }
    .padding(18)
    // กดเริ่มแล้วเปิดหน้าต่างเนื้อเพลงให้เอง (ไม่ต้องกดเพิ่ม)
    .onChange(of: e.running) { _, on in if on && e.lyricsMode != .off { openWindow(id: "lyrics") } }
  }

  @ViewBuilder private var whisperRow: some View {
    switch e.whisperState {
    case .missing:
      HStack {
        Text("ต้องโหลด AI ฟังเนื้อร้องก่อน (ครั้งเดียว ประมาณ \(Whisper.modelMB) MB)").font(.caption)
        Button("ดาวน์โหลด") { e.downloadWhisper() }
      }
    case .downloading(let p):
      HStack { Text("กำลังดาวน์โหลด AI ฟังเนื้อร้อง").font(.caption); ProgressView(value: p).frame(width: 200) }
    case .loading:
      Text("กำลังเปิด AI ฟังเนื้อร้อง…").font(.caption)
    case .ready:
      Text(e.heardStatus.isEmpty ? "AI ฟังเนื้อร้องพร้อม" : e.heardStatus).font(.caption).foregroundStyle(.secondary)
    case .failed(let m):
      HStack { Text(m).font(.caption).foregroundStyle(.red); Button("ลองใหม่") { e.downloadWhisper() } }
    }
  }
}

/// สองบรรทัด: บรรทัดที่กำลังร้อง (มีแถบสีวิ่งทีละคำ) และบรรทัดถัดไป
struct LyricsBox: View {
  @EnvironmentObject var e: Engine
  var compact: Bool
  var body: some View {
    GeometryReader { g in
      let size = compact ? 26.0 : max(28, min(g.size.width / 18, g.size.height / 5))
      VStack(spacing: size * 0.5) {
        LineText(line: e.line1, size: size, active: true)
        LineText(line: e.line2, size: size * 0.8, active: false)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Color.black)
    }
  }
}

struct LineText: View {
  let line: LineView?
  let size: Double
  let active: Bool
  var body: some View {
    if let line {
      FlowLayout(spacing: 0) {
        ForEach(line.words) { w in WordText(text: w.text, fill: active ? w.fill : 0, size: size) }
      }
      .padding(.horizontal, 12)
    } else {
      Text(" ").font(.system(size: size))
    }
  }
}

/// คำเดียว: สีขาว และสีเหลืองที่ค่อย ๆ ระบายจากซ้ายไปขวาตามที่ร้อง
struct WordText: View {
  let text: String
  let fill: Double
  let size: Double
  var body: some View {
    let t = Text(text).font(.system(size: size, weight: .bold))
    t.foregroundColor(.white)
      .overlay(alignment: .leading) {
        GeometryReader { g in
          t.foregroundColor(.yellow).fixedSize()
            .mask(alignment: .leading) { Rectangle().frame(width: g.size.width * fill) }
        }
      }
      .fixedSize()
  }
}

/// จัดคำต่อกันแล้วขึ้นบรรทัดใหม่เมื่อเต็ม (ตรงกลาง)
struct FlowLayout: Layout {
  var spacing: Double = 0
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let rows = arrange(proposal.width ?? .infinity, subviews)
    let w = rows.map { $0.w }.max() ?? 0
    let h = rows.reduce(0) { $0 + $1.h }
    return CGSize(width: proposal.width.map { min($0, w) } ?? w, height: h)
  }
  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    var y = bounds.minY
    for r in arrange(bounds.width, subviews) {
      var x = bounds.minX + (bounds.width - r.w) / 2
      for i in r.items {
        let s = subviews[i].sizeThatFits(.unspecified)
        subviews[i].place(at: CGPoint(x: x, y: y + (r.h - s.height) / 2), proposal: .unspecified)
        x += s.width + spacing
      }
      y += r.h
    }
  }
  private func arrange(_ maxW: Double, _ subviews: Subviews) -> [(items: [Int], w: Double, h: Double)] {
    var rows: [(items: [Int], w: Double, h: Double)] = []
    var cur: [Int] = [], w = 0.0, h = 0.0
    for i in subviews.indices {
      let s = subviews[i].sizeThatFits(.unspecified)
      if !cur.isEmpty && w + spacing + s.width > maxW { rows.append((cur, w, h)); cur = []; w = 0; h = 0 }
      w += (cur.isEmpty ? 0 : spacing) + s.width; h = max(h, s.height); cur.append(i)
    }
    if !cur.isEmpty { rows.append((cur, w, h)) }
    return rows
  }
}

struct LyricsWindow: View {
  var body: some View {
    LyricsBox(compact: false).frame(minWidth: 600, minHeight: 300).ignoresSafeArea()
  }
}
