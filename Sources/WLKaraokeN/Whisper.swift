// Whisper.swift — AI ฟังเสียงร้อง (whisper.cpp) ให้ตัวอักษรพร้อมเวลา
import AVFoundation
import CSupport
import Foundation

final class Whisper {
  // whisper large-v3-turbo (MIT) ย่อขนาดแบบ q5_0 ~550 MB รองรับภาษาไทย
  static let modelURL = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin")!
  static let modelFile = "ggml-large-v3-turbo-q5_0.bin"
  static let modelMB = 547
  static let AHEADS_LARGE_V3_TURBO: Int32 = 14   // enum whisper_alignment_heads_preset
  static let AHEADS_TINY: Int32 = 4

  private let w: OpaquePointer
  init?(path: String, aheads: Int32 = Whisper.AHEADS_LARGE_V3_TURBO, gpu: Bool = true) {
    guard let p = wl_whisper_open(path, aheads, gpu) else { return nil }
    w = p
  }
  deinit { wl_whisper_close(w) }

  /// ผลการฟังหนึ่งครั้ง: chars = ตัวอักษรหลักที่ใช้เทียบ, text = ทุกตัว (รวมช่องว่าง) ไว้แสดงผล, lang = ภาษาที่ AI ใช้
  struct Heard { var chars: [HeardChar] = []; var text: [TChar] = []; var lang = "" }

  /// mono44 = เสียงร้องโมโน 44.1 kHz เริ่มที่ตัวอย่าง start ; คืนตัวอักษรที่ได้ยินพร้อมเวลา (เลขตัวอย่าง 44.1 kHz)
  func hear(mono44: [Float], start: Int, lang: String, prompt: String) -> [HeardChar] {
    listen(mono44: mono44, start: start, lang: lang, prompt: prompt).chars
  }

  func listen(mono44: [Float], start: Int, lang: String, prompt: String) -> Heard {
    let pcm16 = Whisper.to16k(mono44)
    let threads = max(2, ProcessInfo.processInfo.activeProcessorCount / 2)
    let n = wl_whisper_run(w, pcm16, Int32(pcm16.count), lang, prompt, Int32(threads))
    if n <= 0 { return Heard() }
    var res = Heard()
    res.lang = String(cString: wl_whisper_lang(w))
    struct Tok { var bytes: [UInt8]; var t0: Int; var t1: Int; var p: Float }
    var toks: [Tok] = []
    var buf = [CChar](repeating: 0, count: 256)
    for i in 0..<Int(n) {
      var t0: Int64 = 0, t1: Int64 = 0, td: Int64 = 0, p: Float = 0
      let len = wl_whisper_token(w, Int32(i), &buf, Int32(buf.count), &t0, &t1, &td, &p)
      if len <= 0 { continue }
      let bytes = buf[0..<Int(len)].map { UInt8(bitPattern: $0) }
      let s = td >= 0 ? Int(td) : Int(t0)
      toks.append(Tok(bytes: bytes, t0: s, t1: max(s, Int(t1)), p: p))
    }
    // เวลาจบของแต่ละ token = เวลาเริ่มของ token ถัดไป (ถ้าสมเหตุสมผล)
    for i in 0..<toks.count {
      let next = i + 1 < toks.count ? toks[i + 1].t0 : toks[i].t1
      toks[i].t1 = next > toks[i].t0 ? min(next, toks[i].t0 + 100) : toks[i].t0 + 10
    }
    // ถอด UTF-8 ทีละไบต์ (ตัวอักษรไทยหนึ่งตัวอาจอยู่คร่อม token) ให้เวลาตามตำแหน่งไบต์แรก
    var all: [UInt8] = [], times: [Double] = [], conf: [Float] = []
    for t in toks {
      for (j, b) in t.bytes.enumerated() {
        all.append(b)
        times.append(Double(t.t0) + Double(t.t1 - t.t0) * Double(j) / Double(t.bytes.count))
        conf.append(t.p)
      }
    }
    var i = 0
    let skip = start + Int(0.4 * Double(DSP.SR))   // ต้นช่วงอาจเป็นคำที่ถูกตัดครึ่ง
    while i < all.count {
      let b = all[i]
      let len = b < 0x80 ? 1 : (b >> 5 == 0x6 ? 2 : (b >> 4 == 0xE ? 3 : (b >> 3 == 0x1E ? 4 : 1)))
      var v: UInt32 = len == 1 ? UInt32(b) : len == 2 ? UInt32(b & 0x1F) : len == 3 ? UInt32(b & 0x0F) : UInt32(b & 0x07)
      var good = i + len <= all.count
      if good { for k in 1..<len { let c = all[i + k]; if c >> 6 != 0x2 { good = false; break }; v = (v << 6) | UInt32(c & 0x3F) } }
      if good, let sc = Unicode.Scalar(v) {
        let t = start + Int(times[i] * 441)   // หน่วย 10 ms → ตัวอย่าง 44.1 kHz
        if t >= skip {
          res.text.append(TChar(s: sc, t: t, p: conf[i]))
          if let key = LyricKey.key(sc) { res.chars.append(HeardChar(key: key, t: t, ok: conf[i] >= 0.2)) }
        }
      }
      i += good ? len : 1
    }
    return res
  }

  static func to16k(_ x: [Float]) -> [Float] {
    let inF = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(DSP.SR), channels: 1, interleaved: false)!
    let outF = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    guard let conv = AVAudioConverter(from: inF, to: outF),
          let ib = AVAudioPCMBuffer(pcmFormat: inF, frameCapacity: AVAudioFrameCount(x.count)) else { return [] }
    ib.frameLength = AVAudioFrameCount(x.count)
    x.withUnsafeBufferPointer { ib.floatChannelData![0].update(from: $0.baseAddress!, count: x.count) }
    let ob = AVAudioPCMBuffer(pcmFormat: outF, frameCapacity: AVAudioFrameCount(Double(x.count) * 16000 / Double(DSP.SR) + 64))!
    var given = false
    var err: NSError?
    conv.convert(to: ob, error: &err) { _, st in
      if given { st.pointee = .endOfStream; return nil }
      given = true; st.pointee = .haveData; return ib
    }
    let n = Int(ob.frameLength)
    return Array(UnsafeBufferPointer(start: ob.floatChannelData![0], count: n))
  }
}

/// ดาวน์โหลดไฟล์ใหญ่พร้อมบอกความคืบหน้า
final class Downloader: NSObject, URLSessionDownloadDelegate {
  private var progress: (Double) -> Void = { _ in }
  private var done: (Result<URL, Error>) -> Void = { _ in }
  private var dest: URL!
  private var session: URLSession!

  func fetch(_ url: URL, to dest: URL, progress: @escaping (Double) -> Void, done: @escaping (Result<URL, Error>) -> Void) {
    self.progress = progress; self.done = done; self.dest = dest
    session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
    session.downloadTask(with: url).resume()
  }
  func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten w: Int64, totalBytesExpectedToWrite e: Int64) {
    if e > 0 { progress(Double(w) / Double(e)) }
  }
  func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo loc: URL) {
    do {
      if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 { throw SepError(description: "ดาวน์โหลดไม่สำเร็จ (\(http.statusCode))") }
      try? FileManager.default.removeItem(at: dest)
      try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
      try FileManager.default.moveItem(at: loc, to: dest)
      done(.success(dest))
    } catch { done(.failure(error)) }
    s.finishTasksAndInvalidate()
  }
  func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let error { done(.failure(error)); s.finishTasksAndInvalidate() }
  }
}
