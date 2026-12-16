// wlsupport.h — ส่วนภาษา C ที่แอปเรียกใช้: ตัวนับแบบ atomic, ตัวเรียก ONNX Runtime
#ifndef WLSUPPORT_H
#define WLSUPPORT_H
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---------- ตัวเลขที่อ่านเขียนข้ามเธรดได้ปลอดภัย ----------
typedef struct wl_atomic64 { _Alignas(8) int64_t v; } wl_atomic64;
int64_t wl_atomic_load(const wl_atomic64 *a);
void wl_atomic_store(wl_atomic64 *a, int64_t v);
int64_t wl_atomic_add(wl_atomic64 *a, int64_t d);

// ---------- ONNX Runtime ----------
// mode: 0 = CPU, 1 = CoreML (ALL), 2 = CoreML (CPU+GPU)
typedef struct wl_ort wl_ort;
// คืน NULL ถ้าเปิดไม่ได้ และเขียนเหตุผลลง err (ยาว errlen)
wl_ort *wl_ort_open(const char *model_path, int mode, const char *cache_dir, int threads, char *err, size_t errlen);
// รันหนึ่งครั้ง: inputs ชื่อ in0/in1 รูป shape0/shape1, outputs ชื่อ out0/out1 เขียนลง buf0/buf1 (ต้องยาวพอ n0/n1)
int wl_ort_run2(wl_ort *s,
                const char *in0, const float *d0, const int64_t *shape0, size_t nd0,
                const char *in1, const float *d1, const int64_t *shape1, size_t nd1,
                const char *out0, float *buf0, size_t n0,
                const char *out1, float *buf1, size_t n1,
                char *err, size_t errlen);
// ชื่อ input/output ลำดับที่ i (คืนจำนวนที่เขียน, 0 ถ้าไม่มี)
int wl_ort_name(wl_ort *s, int is_output, int i, char *buf, size_t len);
void wl_ort_close(wl_ort *s);

#ifdef __cplusplus
}
#endif
#endif
