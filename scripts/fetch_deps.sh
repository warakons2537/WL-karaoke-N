#!/bin/bash
# ดึงไลบรารีที่แอปใช้ (ใบอนุญาต MIT ทั้งหมด) ไว้ใน vendor/
#   ONNX Runtime (ตัวรัน AI แยกเสียง) และ whisper.cpp (AI ฟังเนื้อร้อง)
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

# ---------- whisper.cpp ----------
WVER=v1.8.3
if [ ! -f "$V/whisper/lib/libwhisper.a" ]; then
  rm -rf /tmp/whisper.cpp
  git clone --depth 1 --branch "$WVER" https://github.com/ggml-org/whisper.cpp /tmp/whisper.cpp
  cmake -S /tmp/whisper.cpp -B /tmp/whisper.cpp/build -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF -DWHISPER_BUILD_EXAMPLES=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF \
    -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_NATIVE=OFF \
    -DGGML_BLAS=ON -DGGML_BLAS_VENDOR=Apple -DGGML_ACCELERATE=ON \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.4
  cmake --build /tmp/whisper.cpp/build --config Release -j "$(sysctl -n hw.ncpu)"
  rm -rf "$V/whisper" && mkdir -p "$V/whisper/include" "$V/whisper/lib"
  cp /tmp/whisper.cpp/include/*.h "$V/whisper/include/"
  cp /tmp/whisper.cpp/ggml/include/*.h "$V/whisper/include/"
  find /tmp/whisper.cpp/build -name "*.a" -exec cp {} "$V/whisper/lib/" \;
  cp /tmp/whisper.cpp/LICENSE "$V/whisper/LICENSE"
fi
ls -la "$V/whisper/lib"
for lib in whisper ggml ggml-base ggml-cpu ggml-metal ggml-blas; do
  test -f "$V/whisper/lib/lib$lib.a" || { echo "ไม่พบ lib$lib.a"; exit 1; }
done
