#!/bin/bash
# สร้าง WL Karaoke N.app และไฟล์ zip ใน dist/
#   ต้องมี vendor/ (scripts/fetch_deps.sh) และ dist/htdemucs_vocals.onnx (scripts/convert_model.py)
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="${VERSION:-0.1.0}"
APP="dist/WL Karaoke N.app"
swift build -c release --arch arm64
BIN="$(swift build -c release --arch arm64 --show-bin-path)/WLKaraokeN"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/WLKaraokeN"
# ONNX Runtime: ใช้ไฟล์จริง (ไม่ใช่ลิงก์) ตามชื่อที่ตัวโปรแกรมอ้างถึง
for f in vendor/onnxruntime/lib/libonnxruntime*.dylib; do cp -L "$f" "$APP/Contents/Frameworks/$(basename "$f")"; done
otool -L "$APP/Contents/MacOS/WLKaraokeN" | grep -i onnx
cp dist/htdemucs_vocals.onnx "$APP/Contents/Resources/"
cp THIRD_PARTY_NOTICES.txt "$APP/Contents/Resources/"

# ไอคอน
if [ -f assets/icon.png ]; then
  IS=/tmp/AppIcon.iconset; rm -rf $IS; mkdir -p $IS
  for s in 16 32 128 256 512; do
    sips -z $s $s assets/icon.png --out $IS/icon_${s}x${s}.png >/dev/null
    sips -z $((s*2)) $((s*2)) assets/icon.png --out $IS/icon_${s}x${s}@2x.png >/dev/null
  done
  iconutil -c icns $IS -o "$APP/Contents/Resources/AppIcon.icns"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>WL Karaoke N</string>
  <key>CFBundleDisplayName</key><string>WL Karaoke N</string>
  <key>CFBundleIdentifier</key><string>com.wlkaraoke.n</string>
  <key>CFBundleExecutable</key><string>WLKaraokeN</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.4</string>
  <key>LSArchitecturePriority</key><array><string>arm64</string></array>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAudioCaptureUsageDescription</key><string>WL Karaoke N ต้องรับเสียงที่กำลังออกลำโพง เพื่อให้ AI ตัดเสียงร้องออกแล้วเล่นเฉพาะดนตรี เสียงไม่ถูกบันทึกหรือส่งออกไปที่ใด</string>
  <key>NSAppleEventsUsageDescription</key><string>WL Karaoke N อ่านเฉพาะชื่อเพลงจากแท็บ YouTube หรือแอปเพลงที่กำลังเล่น เพื่อค้นเนื้อเพลงให้เอง ไม่ได้อ่านหรือเปลี่ยนอย่างอื่น</string>
</dict>
</plist>
PLIST

codesign --force --deep -s - "$APP"
codesign --verify --deep "$APP"
cd dist && rm -f WL-Karaoke-N-mac.zip && ditto -c -k --keepParent "WL Karaoke N.app" WL-Karaoke-N-mac.zip
ls -la
