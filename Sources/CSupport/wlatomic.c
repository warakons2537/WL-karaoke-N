#include "wlsupport.h"
#include <stdatomic.h>
int64_t wl_atomic_load(const wl_atomic64 *a) { return atomic_load_explicit((_Atomic int64_t *)&a->v, memory_order_acquire); }
void wl_atomic_store(wl_atomic64 *a, int64_t v) { atomic_store_explicit((_Atomic int64_t *)&a->v, v, memory_order_release); }
int64_t wl_atomic_add(wl_atomic64 *a, int64_t d) { return atomic_fetch_add_explicit((_Atomic int64_t *)&a->v, d, memory_order_acq_rel) + d; }
