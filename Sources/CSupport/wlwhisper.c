// wlwhisper.c — ตัวเรียก whisper.cpp แบบย่อ: ถอดเสียงพร้อมเวลาของแต่ละ token
#include "wlsupport.h"
#include <whisper.h>
#include <stdlib.h>
#include <string.h>

typedef struct { int seg, tok; } tokref;

struct wl_whisper {
  struct whisper_context *ctx;
  bool dtw;
  tokref *toks;
  int ntok, cap;
};

static void quiet_log(enum ggml_log_level level, const char *text, void *user) { (void)level; (void)text; (void)user; }

wl_whisper *wl_whisper_open(const char *model_path, int aheads, bool use_gpu) {
  whisper_log_set(quiet_log, NULL);
  struct whisper_context_params cp = whisper_context_default_params();
  cp.use_gpu = use_gpu;
  cp.flash_attn = false;               // DTW ใช้ร่วมกับ flash attention ไม่ได้
  cp.dtw_token_timestamps = aheads > 0;
  cp.dtw_aheads_preset = (enum whisper_alignment_heads_preset)aheads;
  struct whisper_context *ctx = whisper_init_from_file_with_params(model_path, cp);
  if (!ctx && aheads > 0) {            // เผื่อรุ่นนี้ใช้ DTW ไม่ได้
    cp.dtw_token_timestamps = false; cp.dtw_aheads_preset = WHISPER_AHEADS_NONE;
    ctx = whisper_init_from_file_with_params(model_path, cp);
    aheads = 0;
  }
  if (!ctx) return NULL;
  wl_whisper *w = calloc(1, sizeof(wl_whisper));
  w->ctx = ctx; w->dtw = aheads > 0;
  return w;
}

int wl_whisper_run(wl_whisper *w, const float *samples, int n, const char *lang, const char *prompt, int threads) {
  struct whisper_full_params p = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
  p.n_threads = threads > 0 ? threads : 4;
  p.translate = false;
  p.no_context = true;
  p.single_segment = false;
  p.print_special = false; p.print_progress = false; p.print_realtime = false; p.print_timestamps = false;
  p.token_timestamps = true;
  p.language = lang && lang[0] ? lang : "auto";
  p.detect_language = false;
  p.initial_prompt = prompt && prompt[0] ? prompt : NULL;
  p.suppress_blank = true;
  p.suppress_nst = true;
  p.temperature = 0.0f;
  p.temperature_inc = 0.0f;            // ไม่ลองซ้ำที่อุณหภูมิสูง (เร็วขึ้น และไม่เดาเนื้อ)
  if (whisper_full(w->ctx, p, samples, n) != 0) return -1;
  w->ntok = 0;
  int eot = whisper_token_eot(w->ctx);
  int nseg = whisper_full_n_segments(w->ctx);
  for (int s = 0; s < nseg; s++) {
    int nt = whisper_full_n_tokens(w->ctx, s);
    for (int t = 0; t < nt; t++) {
      whisper_token_data d = whisper_full_get_token_data(w->ctx, s, t);
      if (d.id >= eot) continue;       // token พิเศษ (เวลา ภาษา ฯลฯ)
      if (w->ntok == w->cap) { w->cap = w->cap ? w->cap * 2 : 256; w->toks = realloc(w->toks, sizeof(tokref) * w->cap); }
      w->toks[w->ntok++] = (tokref){ s, t };
    }
  }
  return w->ntok;
}

int wl_whisper_token(wl_whisper *w, int i, char *buf, int len, int64_t *t0, int64_t *t1, int64_t *tdtw, float *p) {
  if (i < 0 || i >= w->ntok) return -1;
  tokref r = w->toks[i];
  whisper_token_data d = whisper_full_get_token_data(w->ctx, r.seg, r.tok);
  const char *txt = whisper_full_get_token_text(w->ctx, r.seg, r.tok);
  int n = txt ? (int)strlen(txt) : 0;
  if (n > len) n = len;
  if (n > 0) memcpy(buf, txt, n);
  *t0 = d.t0; *t1 = d.t1; *tdtw = w->dtw ? d.t_dtw : -1; *p = d.p;
  return n;
}

const char *wl_whisper_lang(wl_whisper *w) {
  int id = whisper_full_lang_id(w->ctx);
  const char *s = id >= 0 ? whisper_lang_str(id) : NULL;
  return s ? s : "";
}

void wl_whisper_close(wl_whisper *w) {
  if (!w) return;
  whisper_free(w->ctx);
  free(w->toks);
  free(w);
}
