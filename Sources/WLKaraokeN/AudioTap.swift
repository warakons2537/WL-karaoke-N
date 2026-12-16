// AudioTap.swift — รับเสียงที่กำลังจะออกลำโพง (Core Audio process tap, macOS 14.4+)
// ทั้งเครื่อง (ยกเว้นแอปนี้เอง) หรือเฉพาะแอปที่เลือก และปิดเสียงต้นฉบับขณะรับ
import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

struct AudioApp: Identifiable, Hashable {
  let id: AudioObjectID      // process object ของ Core Audio
  let pid: pid_t
  let name: String
  let bundleID: String
  let playing: Bool
}

enum CA {
  static func get<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ def: T,
                     scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<T>.size)
    var v = def
    let st = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0) }
    return st == noErr ? v : def
  }
  static func getString(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<CFString?>.size)
    var s: Unmanaged<CFString>? = nil
    let st = withUnsafeMutablePointer(to: &s) { AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0) }
    guard st == noErr, let v = s else { return nil }
    return v.takeRetainedValue() as String
  }
  static func list(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> [AudioObjectID] {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(obj, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
  }
  static func processObject(pid: pid_t) -> AudioObjectID? {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var p = pid
    var obj = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<pid_t>.size), &p, &size, &obj)
    return st == noErr && obj != kAudioObjectUnknown ? obj : nil
  }

  /// แอปที่ใช้เสียงอยู่ (มีลำโพงหรือเคยเปิดเสียง)
  static func audioApps() -> [AudioApp] {
    let me = ProcessInfo.processInfo.processIdentifier
    var seen = Set<String>()
    var out: [AudioApp] = []
    for obj in list(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) {
      let pid: pid_t = get(obj, kAudioProcessPropertyPID, -1)
      if pid <= 0 || pid == me { continue }
      let bundle = getString(obj, kAudioProcessPropertyBundleID) ?? ""
      let running: UInt32 = get(obj, kAudioProcessPropertyIsRunningOutput, 0)
      // ตัวช่วยของเบราว์เซอร์ (เช่น Chrome Helper) ให้แสดงชื่อแอปหลัก
      var name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? ""
      if name.isEmpty { name = bundle.split(separator: ".").last.map(String.init) ?? "pid \(pid)" }
      let key = "\(name)|\(obj)"
      if seen.contains(key) { continue }
      seen.insert(key)
      out.append(AudioApp(id: obj, pid: pid, name: name, bundleID: bundle, playing: running != 0))
    }
    return out.sorted { ($0.playing ? 0 : 1, $0.name) < ($1.playing ? 0 : 1, $1.name) }
  }

  static func defaultOutputUID() -> String? {
    let dev: AudioObjectID = get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(kAudioObjectUnknown))
    guard dev != kAudioObjectUnknown else { return nil }
    return getString(dev, kAudioDevicePropertyDeviceUID)
  }
}

struct TapError: Error, CustomStringConvertible { let description: String }

/// ตัวรับเสียง: เขียนเสียงที่รับได้ (แปลงเป็น 44.1 kHz แล้ว) ลง `store`
final class AudioTap {
  let store: AudioStore
  private var tapID = AudioObjectID(kAudioObjectUnknown)
  private var aggID = AudioObjectID(kAudioObjectUnknown)
  private var procID: AudioDeviceIOProcID?
  private let ioQueue = DispatchQueue(label: "wl.tap.io", qos: .userInteractive)
  private let convQueue = DispatchQueue(label: "wl.tap.conv", qos: .userInteractive)
  private var raw: AudioStore!          // เสียงดิบที่อัตราของอุปกรณ์
  private var rawRead = 0
  private var silentRun = 0             // จำนวนตัวอย่างที่เงียบสนิทติดกัน
  /// เงียบสนิทนานเท่านี้ = ต้นทางหยุดเล่น (เพลงจริงแทบไม่มีช่วงเงียบสนิทกลางเพลง)
  static let PAUSE_AFTER = Int(0.25 * Double(DSP.SR))
  private var rate: Double = 48000
  private var converter: AVAudioConverter?
  private var timer: DispatchSourceTimer?
  private var scratch = [Float](repeating: 0, count: 2 * 16384)
  /// ความดังล่าสุดของเสียงที่รับ (ใช้บอกว่ามีเสียงเข้ามาไหม)
  private(set) var level: Float = 0

  init(store: AudioStore) { self.store = store }

  /// app = nil คือทั้งเครื่อง
  func start(app: AudioApp?) throws {
    stop()
    let desc: CATapDescription
    if let app {
      desc = CATapDescription(stereoMixdownOfProcesses: [app.id])
    } else {
      var exclude: [AudioObjectID] = []
      if let me = CA.processObject(pid: ProcessInfo.processInfo.processIdentifier) { exclude.append(me) }
      desc = CATapDescription(stereoGlobalTapButExcludeProcesses: exclude)
    }
    desc.name = "WL Karaoke N"
    desc.isPrivate = true
    desc.muteBehavior = .mutedWhenTapped     // ปิดเสียงต้นฉบับเฉพาะตอนที่แอปนี้กำลังรับเสียง
    var tap = AudioObjectID(kAudioObjectUnknown)
    var st = AudioHardwareCreateProcessTap(desc, &tap)
    guard st == noErr else { throw TapError(description: "สร้างตัวรับเสียงไม่ได้ (\(st)) ลองอนุญาตการบันทึกเสียงระบบใน การตั้งค่าระบบ > ความเป็นส่วนตัวและความปลอดภัย") }
    tapID = tap

    var asbd: AudioStreamBasicDescription = CA.get(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription())
    if asbd.mSampleRate <= 0 { asbd.mSampleRate = 48000 }
    rate = asbd.mSampleRate

    guard let outUID = CA.defaultOutputUID() else { throw TapError(description: "หาลำโพงหลักของเครื่องไม่เจอ") }
    let aggDesc: [String: Any] = [
      kAudioAggregateDeviceNameKey: "WL Karaoke N Tap",
      kAudioAggregateDeviceUIDKey: "wl-karaoke-n-" + UUID().uuidString,
      kAudioAggregateDeviceMainSubDeviceKey: outUID,
      kAudioAggregateDeviceIsPrivateKey: true,
      kAudioAggregateDeviceIsStackedKey: false,
      kAudioAggregateDeviceTapAutoStartKey: true,
      kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
      kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString]],
    ]
    var agg = AudioObjectID(kAudioObjectUnknown)
    st = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &agg)
    guard st == noErr else { stop(); throw TapError(description: "สร้างอุปกรณ์รับเสียงไม่ได้ (\(st))") }
    aggID = agg

    raw = AudioStore(channels: 2, seconds: 8, rate: Int(rate))
    rawRead = 0
    silentRun = 0
    if abs(rate - Double(DSP.SR)) > 0.5 {
      let inF = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false)!
      let outF = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(DSP.SR), channels: 2, interleaved: false)!
      converter = AVAudioConverter(from: inF, to: outF)
      converter?.sampleRateConverterQuality = AVAudioQuality.high.rawValue
    } else { converter = nil }

    var pid: AudioDeviceIOProcID?
    st = AudioDeviceCreateIOProcIDWithBlock(&pid, agg, ioQueue) { [weak self] _, inInput, _, _, _ in
      self?.onInput(inInput)
    }
    guard st == noErr, let pid else { stop(); throw TapError(description: "เปิดการรับเสียงไม่ได้ (\(st))") }
    procID = pid
    st = AudioDeviceStart(agg, pid)
    guard st == noErr else { stop(); throw TapError(description: "เริ่มรับเสียงไม่ได้ (\(st))") }

    let t = DispatchSource.makeTimerSource(queue: convQueue)
    t.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10))
    t.setEventHandler { [weak self] in self?.pumpConvert() }
    t.resume()
    timer = t
  }

  func stop() {
    timer?.cancel(); timer = nil
    if aggID != kAudioObjectUnknown, let p = procID { AudioDeviceStop(aggID, p); AudioDeviceDestroyIOProcID(aggID, p) }
    procID = nil
    if aggID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggID); aggID = AudioObjectID(kAudioObjectUnknown) }
    if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID); tapID = AudioObjectID(kAudioObjectUnknown) }
  }

  deinit { stop() }

  // เธรดรับเสียง: คัดลอกเสียงดิบลงที่เก็บ (แยกซ้ายขวา)
  private func onInput(_ list: UnsafePointer<AudioBufferList>) {
    let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
    guard abl.count > 0, let raw else { return }
    var n = 0
    var peak: Float = 0
    if abl.count >= 2 {
      // แยกช่องแล้ว: บัฟเฟอร์ละ 1 ช่อง
      let a = abl[0], b = abl[1]
      n = Int(a.mDataByteSize) / 4
      n = min(n, Int(b.mDataByteSize) / 4, scratch.count / 2)
      guard let pa = a.mData?.assumingMemoryBound(to: Float.self), let pb = b.mData?.assumingMemoryBound(to: Float.self) else { return }
      for j in 0..<n { scratch[j] = pa[j]; scratch[n + j] = pb[j]; peak = max(peak, abs(pa[j])) }
    } else {
      let a = abl[0]
      let ch = max(1, Int(a.mNumberChannels))
      n = min(Int(a.mDataByteSize) / (4 * ch), scratch.count / 2)
      guard let p = a.mData?.assumingMemoryBound(to: Float.self) else { return }
      for j in 0..<n {
        let l = p[j * ch], r = ch > 1 ? p[j * ch + 1] : l
        scratch[j] = l; scratch[n + j] = r; peak = max(peak, abs(l))
      }
    }
    if n == 0 { return }
    level = max(peak, level * 0.95)
    scratch.withUnsafeBufferPointer { raw.append(planar: $0.baseAddress!, n: n) }
  }

  // เธรดแปลงอัตรา: เสียงดิบ → 44.1 kHz → store
  private func pumpConvert() {
    guard let raw else { return }
    let avail = raw.end - rawRead
    if avail <= 0 { return }
    if rawRead < raw.end - raw.cap { rawRead = raw.end - raw.cap }  // ช้าจนตามไม่ทัน
    let n = min(avail, 8192)
    guard let conv = converter else {
      var tmp = [Float](repeating: 0, count: 2 * n)
      tmp.withUnsafeMutableBufferPointer { raw.read(from: rawRead, count: n, into: $0.baseAddress!) }
      rawRead += n
      tmp.withUnsafeBufferPointer { push($0, n: n) }
      return
    }
    let inBuf = AVAudioPCMBuffer(pcmFormat: conv.inputFormat, frameCapacity: AVAudioFrameCount(n))!
    inBuf.frameLength = AVAudioFrameCount(n)
    var tmp = [Float](repeating: 0, count: 2 * n)
    tmp.withUnsafeMutableBufferPointer { raw.read(from: rawRead, count: n, into: $0.baseAddress!) }
    rawRead += n
    for c in 0..<2 { let d = inBuf.floatChannelData![c]; for j in 0..<n { d[j] = tmp[c * n + j] } }
    let outCap = AVAudioFrameCount(Double(n) * Double(DSP.SR) / rate + 64)
    let outBuf = AVAudioPCMBuffer(pcmFormat: conv.outputFormat, frameCapacity: outCap)!
    var given = false
    var err: NSError?
    conv.convert(to: outBuf, error: &err) { _, status in
      if given { status.pointee = .noDataNow; return nil }
      given = true; status.pointee = .haveData; return inBuf
    }
    let m = Int(outBuf.frameLength)
    if m == 0 { return }
    var planar = [Float](repeating: 0, count: 2 * m)
    for c in 0..<2 { let s = outBuf.floatChannelData![c]; for j in 0..<m { planar[c * m + j] = s[j] } }
    planar.withUnsafeBufferPointer { push($0, n: m) }
  }

  /// ต่อเสียงลง store ; ถ้าเงียบสนิทเกิน PAUSE_AFTER ถือว่าต้นทางหยุด: ไม่เก็บเสียงเงียบ และบอกตัวเล่นให้หยุดรอ
  private func push(_ planar: UnsafeBufferPointer<Float>, n: Int) {
    var peak: Float = 0
    for x in planar { peak = max(peak, abs(x)) }
    if peak < 1e-6 {
      silentRun += n
      if silentRun > AudioTap.PAUSE_AFTER { if !store.paused { store.paused = true }; return }
    } else {
      silentRun = 0
      if store.paused { store.paused = false }
    }
    store.append(planar: planar.baseAddress!, n: n)
  }
}
