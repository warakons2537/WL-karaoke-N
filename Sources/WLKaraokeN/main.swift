// main.swift — เปิดแอป หรือรันการทดสอบตัวเอง (ใช้ตอนสร้างแอปบน GitHub)
import Foundation

let args = CommandLine.arguments
if args.count > 1, args[1].hasPrefix("--selftest") {
  exit(SelfTest.run(args))
}
WLApp.main()
