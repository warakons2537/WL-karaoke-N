#!/bin/bash
# ดึงไลบรารีที่แอปใช้ (ใบอนุญาต MIT ทั้งหมด) ไว้ใน vendor/
#   ONNX Runtime (ตัวรัน AI แยกเสียง)
set -euo pipefail
cd "$(dirname "$0")/.."
V=vendor
mkdir -p "$V"

# ---------- ONNX Runtime ----------
if [ ! -f "$V/onnxruntime/include/onnxruntime_c_api.h" ]; then
  for ver in 1.23.2 1.22.0; do
    url="https://github.com/microsoft/onnxruntime/releases/download/v$ver/onnxruntime-osx-arm64-$ver.tgz"
    echo "ดาวน์โหลด ONNX Runtime $ver"
    if curl -fsSL "$url" -o /tmp/ort.tgz; then
      rm -rf /tmp/ortx && mkdir -p /tmp/ortx && tar -xzf /tmp/ort.tgz -C /tmp/ortx
      find /tmp/ortx -maxdepth 3 | head -40
      H=$(find /tmp/ortx -name onnxruntime_c_api.h | head -1)
      [ -n "$H" ] || continue
      rm -rf "$V/onnxruntime" && mkdir -p "$V/onnxruntime/include" "$V/onnxruntime/lib"
      cp -R "$(dirname "$H")"/. "$V/onnxruntime/include/"
      find /tmp/ortx -name "libonnxruntime*.dylib" -exec cp -a {} "$V/onnxruntime/lib/" \;
      L=$(find /tmp/ortx -name LICENSE | head -1); [ -n "$L" ] && cp "$L" "$V/onnxruntime/LICENSE"
      echo "$ver" > "$V/onnxruntime/VERSION"
      break
    fi
  done
fi
test -f "$V/onnxruntime/include/onnxruntime_c_api.h"
ls -la "$V/onnxruntime/lib"

