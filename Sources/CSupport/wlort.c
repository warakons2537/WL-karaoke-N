// wlort.c — ตัวเรียก ONNX Runtime (C API) แบบย่อ
#include "wlsupport.h"
#include <onnxruntime_c_api.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct wl_ort {
  const OrtApi *api;
  OrtEnv *env;
  OrtSession *sess;
  OrtMemoryInfo *mem;
  OrtAllocator *alloc;
};

static const OrtApi *API(void) { return OrtGetApiBase()->GetApi(ORT_API_VERSION); }

static int fail(const OrtApi *api, OrtStatus *st, char *err, size_t errlen) {
  if (!st) return 0;
  if (err && errlen) snprintf(err, errlen, "%s", api->GetErrorMessage(st));
  api->ReleaseStatus(st);
  return 1;
}

wl_ort *wl_ort_open(const char *model_path, int mode, const char *cache_dir, int threads, char *err, size_t errlen) {
  const OrtApi *api = API();
  if (!api) { snprintf(err, errlen, "ONNX Runtime ไม่ตรงรุ่น"); return NULL; }
  wl_ort *s = calloc(1, sizeof(wl_ort));
  s->api = api;
  OrtSessionOptions *so = NULL;
  if (fail(api, api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "wl", &s->env), err, errlen)) goto bad;
  if (fail(api, api->CreateSessionOptions(&so), err, errlen)) goto bad;
  api->SetSessionGraphOptimizationLevel(so, ORT_ENABLE_ALL);
  api->SetSessionLogSeverityLevel(so, 3);
  if (threads > 0) api->SetIntraOpNumThreads(so, threads);
  if (mode == 1 || mode == 2) {
    const char *units = mode == 1 ? "ALL" : "CPUAndGPU";
    const char *k4[] = { "ModelFormat", "MLComputeUnits", "RequireStaticInputShapes", "ModelCacheDirectory" };
    const char *v4[] = { "MLProgram", units, "1", cache_dir ? cache_dir : "" };
    size_t n = (cache_dir && cache_dir[0]) ? 4 : 3;
    OrtStatus *st = api->SessionOptionsAppendExecutionProvider(so, "CoreML", k4, v4, n);
    if (st && n == 4) { api->ReleaseStatus(st); st = api->SessionOptionsAppendExecutionProvider(so, "CoreML", k4, v4, 3); }
    if (fail(api, st, err, errlen)) goto bad;
  }
  if (fail(api, api->CreateSession(s->env, model_path, so, &s->sess), err, errlen)) goto bad;
  api->ReleaseSessionOptions(so); so = NULL;
  if (fail(api, api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &s->mem), err, errlen)) goto bad;
  if (fail(api, api->GetAllocatorWithDefaultOptions(&s->alloc), err, errlen)) goto bad;
  return s;
bad:
  if (so) api->ReleaseSessionOptions(so);
  wl_ort_close(s);
  return NULL;
}

int wl_ort_name(wl_ort *s, int is_output, int i, char *buf, size_t len) {
  const OrtApi *api = s->api;
  size_t cnt = 0;
  if (is_output) api->SessionGetOutputCount(s->sess, &cnt); else api->SessionGetInputCount(s->sess, &cnt);
  if ((size_t)i >= cnt) return 0;
  char *name = NULL;
  OrtStatus *st = is_output ? api->SessionGetOutputName(s->sess, i, s->alloc, &name) : api->SessionGetInputName(s->sess, i, s->alloc, &name);
  if (st) { api->ReleaseStatus(st); return 0; }
  int n = snprintf(buf, len, "%s", name);
  api->AllocatorFree(s->alloc, name);
  return n;
}

static size_t count(const int64_t *shape, size_t nd) { size_t c = 1; for (size_t i = 0; i < nd; i++) c *= (size_t)shape[i]; return c; }

int wl_ort_run2(wl_ort *s,
                const char *in0, const float *d0, const int64_t *shape0, size_t nd0,
                const char *in1, const float *d1, const int64_t *shape1, size_t nd1,
                const char *out0, float *buf0, size_t n0,
                const char *out1, float *buf1, size_t n1,
                char *err, size_t errlen) {
  const OrtApi *api = s->api;
  OrtValue *iv[2] = { NULL, NULL }, *ov[2] = { NULL, NULL };
  int rc = -1;
  if (fail(api, api->CreateTensorWithDataAsOrtValue(s->mem, (void *)d0, count(shape0, nd0) * sizeof(float), shape0, nd0, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &iv[0]), err, errlen)) goto done;
  if (fail(api, api->CreateTensorWithDataAsOrtValue(s->mem, (void *)d1, count(shape1, nd1) * sizeof(float), shape1, nd1, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &iv[1]), err, errlen)) goto done;
  const char *inames[2] = { in0, in1 };
  const char *onames[2] = { out0, out1 };
  if (fail(api, api->Run(s->sess, NULL, inames, (const OrtValue *const *)iv, 2, onames, 2, ov), err, errlen)) goto done;
  float *bufs[2] = { buf0, buf1 };
  size_t ns[2] = { n0, n1 };
  for (int k = 0; k < 2; k++) {
    OrtTensorTypeAndShapeInfo *info = NULL;
    if (fail(api, api->GetTensorTypeAndShape(ov[k], &info), err, errlen)) goto done;
    size_t c = 0; ONNXTensorElementDataType ty;
    api->GetTensorShapeElementCount(info, &c);
    api->GetTensorElementType(info, &ty);
    api->ReleaseTensorTypeAndShapeInfo(info);
    if (ty != ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT) { snprintf(err, errlen, "ผลของ AI ไม่ใช่ float32"); goto done; }
    if (c != ns[k]) { snprintf(err, errlen, "ผลของ AI ขนาดไม่ตรง (%zu แทน %zu)", c, ns[k]); goto done; }
    void *p = NULL;
    if (fail(api, api->GetTensorMutableData(ov[k], &p), err, errlen)) goto done;
    memcpy(bufs[k], p, c * sizeof(float));
  }
  rc = 0;
done:
  for (int k = 0; k < 2; k++) { if (iv[k]) api->ReleaseValue(iv[k]); if (ov[k]) api->ReleaseValue(ov[k]); }
  return rc;
}

void wl_ort_close(wl_ort *s) {
  if (!s) return;
  const OrtApi *api = s->api;
  if (s->sess) api->ReleaseSession(s->sess);
  if (s->mem) api->ReleaseMemoryInfo(s->mem);
  if (s->env) api->ReleaseEnv(s->env);
  free(s);
}
