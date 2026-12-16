// AudioStore.swift — ที่เก็บเสียงแบบวงแหวน อ้างตำแหน่งด้วยเลขตัวอย่างนับจากเริ่ม (ไม่วนกลับ)
// ผู้เขียนหนึ่งเธรด ผู้อ่านหลายเธรด: อ่านได้เฉพาะช่วงก่อน `end` ที่เขียนเสร็จแล้ว
import CSupport
import Foundation

final class AudioStore {
  let channels: Int
  let cap: Int            // ต้องเป็นเลขยกกำลัง 2
  private let mask: Int
  let buf: UnsafeMutablePointer<Float>   // channel-major: ch * cap + (i & mask)
  private let endPtr = UnsafeMutablePointer<wl_atomic64>.allocate(capacity: 1)
  private let pausedPtr = UnsafeMutablePointer<wl_atomic64>.allocate(capacity: 1)

  init(channels: Int, seconds: Double, rate: Int = DSP.SR) {
    self.channels = channels
    var c = 1; while c < Int(seconds * Double(rate)) { c <<= 1 }
    cap = c; mask = c - 1
    buf = .allocate(capacity: channels * c)
    buf.initialize(repeating: 0, count: channels * c)
    endPtr.initialize(to: wl_atomic64(v: 0))
    pausedPtr.initialize(to: wl_atomic64(v: 0))
  }
  deinit { buf.deallocate(); endPtr.deallocate(); pausedPtr.deallocate() }

  /// เสียงต้นทางเงียบสนิท (เช่น กดหยุดวิดีโอ): ไม่เก็บเสียงเงียบต่อ และให้ตัวเล่นหยุดรอที่จุดเดิม
  var paused: Bool {
    get { wl_atomic_load(pausedPtr) != 0 }
    set { wl_atomic_store(pausedPtr, newValue ? 1 : 0) }
  }

  /// ตำแหน่งถัดจากตัวอย่างสุดท้ายที่เขียนเสร็จ
  var end: Int { Int(wl_atomic_load(endPtr)) }
  func setEnd(_ v: Int) { wl_atomic_store(endPtr, Int64(v)) }
  func reset(to v: Int = 0) { setEnd(v); paused = false }

  @inline(__always) func put(_ ch: Int, _ i: Int, _ v: Float) { buf[ch * cap + (i & mask)] = v }
  @inline(__always) func get(_ ch: Int, _ i: Int) -> Float { buf[ch * cap + (i & mask)] }

  /// ต่อท้ายเสียงแบบ planar (ch0 ทั้งหมด แล้ว ch1) ยาว n ตัวอย่าง
  func append(planar p: UnsafePointer<Float>, n: Int) {
    let e = end
    for c in 0..<channels { let src = p + c * n; for j in 0..<n { put(c, e + j, src[j]) } }
    setEnd(e + n)
  }

  /// อ่านช่วง [a, a+n) แบบ planar; ส่วนที่ยังไม่มีหรือเก่าเกินไปเป็นเงียบ
  func read(from a: Int, count n: Int, into out: UnsafeMutablePointer<Float>) {
    let e = end, oldest = e - cap
    for c in 0..<channels {
      let dst = out + c * n
      for j in 0..<n { let i = a + j; dst[j] = (i >= 0 && i < e && i >= oldest) ? get(c, i) : 0 }
    }
  }
}
