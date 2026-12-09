// UYTRDPlan.h - pure C decision core of the resumable download engine.
//
// Everything here is free of Objective-C and of global state so that the
// scheduler, the response validation and the retry policy can be unit-tested
// on any host (see Tests/UYTRDPlanTests.c). UYTResumableDownloads.xm owns the
// I/O, the NSURLSession tasks and the threading; it asks this file what to do.
//
// Vocabulary
//   prefix   - bytes [0, prefix) are on disk and contiguous.
//   done set - sorted, disjoint, merged spans past the prefix that are on disk.
//   work     - spans that still have to be fetched, each with its own retry
//              state (attempts, deadline). Kept sorted by start.
//   piece    - one HTTP Range request in flight (owned by the .xm file).

#ifndef UYTRD_PLAN_H
#define UYTRD_PLAN_H

#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

#ifdef __cplusplus
extern "C" {
#endif

#define UYTRD_MIB (1024ULL * 1024ULL)
#define UYTRD_KIB (1024ULL)

// Tunables -----------------------------------------------------------------
static const uint64_t kUYTRDMinChunk = 1ULL * UYTRD_MIB;      // smallest new request
static const uint64_t kUYTRDMaxChunk = 4ULL * UYTRD_MIB;      // largest new request
static const uint64_t kUYTRDChunkAlign = 256ULL * UYTRD_KIB;
static const uint64_t kUYTRDMinSplit = 1ULL * UYTRD_MIB;      // never steal a tail smaller than this
static const uint64_t kUYTRDMinLookahead = 16ULL * UYTRD_MIB; // how far past the first gap we fetch
static const unsigned kUYTRDDefaultConnections = 4;           // unset preference
static const unsigned kUYTRDMaxConnections = 8;               // explicit preference ceiling
static const unsigned kUYTRDGlobalConnections = 16;           // all streams together
static const unsigned kUYTRDMaxAuthFailures = 2;              // 401/403/... on the same range after refreshes
static const unsigned kUYTRDServerFailuresBeforeRefresh = 3;  // 5xx/timeouts without bytes on one range
static const unsigned kUYTRDMaxHardFailures = 12;             // odd statuses on one range

typedef struct { uint64_t start, end; } UYTRDSpan;

// ---------------------------------------------------------------------------
// Done set
// ---------------------------------------------------------------------------

typedef struct { UYTRDSpan *v; size_t n, cap; } UYTRDSpanSet;

static inline void uytrd_set_free(UYTRDSpanSet *s) {
    free(s->v);
    s->v = NULL;
    s->n = s->cap = 0;
}

static inline void uytrd_set_clear(UYTRDSpanSet *s) { s->n = 0; }

static inline int uytrd_set_reserve(UYTRDSpanSet *s, size_t need) {
    if (need <= s->cap) return 1;
    size_t cap = s->cap ? s->cap * 2 : 8;
    while (cap < need) cap *= 2;
    UYTRDSpan *v = (UYTRDSpan *)realloc(s->v, cap * sizeof(UYTRDSpan));
    if (!v) return 0;
    s->v = v;
    s->cap = cap;
    return 1;
}

// Insert [a, b) and merge it with overlapping or touching spans.
static inline int uytrd_set_add(UYTRDSpanSet *s, uint64_t a, uint64_t b) {
    if (a >= b) return 1;
    size_t i = 0;
    while (i < s->n && s->v[i].end < a) i++;          // first span that may touch
    size_t j = i;
    while (j < s->n && s->v[j].start <= b) {          // spans merged into the new one
        if (s->v[j].start < a) a = s->v[j].start;
        if (s->v[j].end > b) b = s->v[j].end;
        j++;
    }
    if (j == i) {                                     // pure insert at i
        if (!uytrd_set_reserve(s, s->n + 1)) return 0;
        memmove(&s->v[i + 1], &s->v[i], (s->n - i) * sizeof(UYTRDSpan));
        s->n++;
    } else if (j > i + 1) {                           // collapse [i, j) into i
        memmove(&s->v[i + 1], &s->v[j], (s->n - j) * sizeof(UYTRDSpan));
        s->n -= (j - i - 1);
    }
    s->v[i].start = a;
    s->v[i].end = b;
    return 1;
}

// Pull spans that start at or before the prefix into it.
static inline void uytrd_set_absorb(UYTRDSpanSet *s, uint64_t *prefix) {
    size_t k = 0;
    while (k < s->n && s->v[k].start <= *prefix) {
        if (s->v[k].end > *prefix) *prefix = s->v[k].end;
        k++;
    }
    if (k) {
        memmove(&s->v[0], &s->v[k], (s->n - k) * sizeof(UYTRDSpan));
        s->n -= k;
    }
}

static inline uint64_t uytrd_set_bytes(const UYTRDSpanSet *s) {
    uint64_t sum = 0;
    for (size_t i = 0; i < s->n; i++) sum += s->v[i].end - s->v[i].start;
    return sum;
}

static inline int uytrd_set_contains(const UYTRDSpanSet *s, uint64_t a, uint64_t b) {
    for (size_t i = 0; i < s->n; i++) if (s->v[i].start <= a && s->v[i].end >= b) return 1;
    return 0;
}

// ---------------------------------------------------------------------------
// Work list: what is still missing, with per-range retry state
// ---------------------------------------------------------------------------

typedef struct {
    uint64_t start, end;
    double notBefore;        // absolute time; 0 = ready
    unsigned attempts;       // consecutive failures without a single byte
    unsigned authFailures;   // 401/403/404/410/400 while the link was current
    unsigned serverFailures; // 5xx/timeouts without bytes
    unsigned hardFailures;   // other refusals
} UYTRDWork;

typedef struct { UYTRDWork *v; size_t n, cap; } UYTRDWorkList;

static inline void uytrd_work_free(UYTRDWorkList *w) {
    free(w->v);
    w->v = NULL;
    w->n = w->cap = 0;
}

static inline void uytrd_work_clear(UYTRDWorkList *w) { w->n = 0; }

static inline UYTRDWork uytrd_work_make(uint64_t start, uint64_t end) {
    UYTRDWork x;
    memset(&x, 0, sizeof x);
    x.start = start;
    x.end = end;
    return x;
}

static inline int uytrd_work_add(UYTRDWorkList *w, UYTRDWork item) {
    if (item.start >= item.end) return 1;
    if (w->n + 1 > w->cap) {
        size_t cap = w->cap ? w->cap * 2 : 8;
        UYTRDWork *v = (UYTRDWork *)realloc(w->v, cap * sizeof(UYTRDWork));
        if (!v) return 0;
        w->v = v;
        w->cap = cap;
    }
    size_t i = 0;
    while (i < w->n && w->v[i].start < item.start) i++;
    memmove(&w->v[i + 1], &w->v[i], (w->n - i) * sizeof(UYTRDWork));
    w->v[i] = item;
    w->n++;
    return 1;
}

static inline uint64_t uytrd_work_bytes(const UYTRDWorkList *w) {
    uint64_t sum = 0;
    for (size_t i = 0; i < w->n; i++) sum += w->v[i].end - w->v[i].start;
    return sum;
}

// Fill `w` with [from, to) minus the done set.
static inline int uytrd_work_from_gaps(UYTRDWorkList *w, const UYTRDSpanSet *done, uint64_t from, uint64_t to) {
    uytrd_work_clear(w);
    uint64_t cur = from;
    for (size_t i = 0; i < done->n && cur < to; i++) {
        if (done->v[i].end <= cur) continue;
        if (done->v[i].start > cur) {
            uint64_t e = done->v[i].start < to ? done->v[i].start : to;
            if (!uytrd_work_add(w, uytrd_work_make(cur, e))) return 0;
        }
        if (done->v[i].end > cur) cur = done->v[i].end;
    }
    if (cur < to && !uytrd_work_add(w, uytrd_work_make(cur, to))) return 0;
    return 1;
}

// Request size for a fresh piece: spread what is left over twice the
// connections so the tail does not hang on one big request, within limits.
static inline uint64_t uytrd_chunk_size(uint64_t remaining, unsigned connections) {
    if (connections < 1) connections = 1;
    uint64_t c = remaining / ((uint64_t)connections * 2ULL);
    if (c < kUYTRDMinChunk) c = kUYTRDMinChunk;
    if (c > kUYTRDMaxChunk) c = kUYTRDMaxChunk;
    c = (c + kUYTRDChunkAlign - 1) / kUYTRDChunkAlign * kUYTRDChunkAlign;
    return c;
}

// Never fetch further than this past the first missing byte, so the bytes
// the client can actually consume keep up with the bytes on disk.
static inline uint64_t uytrd_lookahead_end(uint64_t firstMissing, uint64_t chunk, unsigned connections, uint64_t limit) {
    uint64_t span = chunk * (uint64_t)(connections ? connections : 1) * 2ULL;
    if (span < kUYTRDMinLookahead) span = kUYTRDMinLookahead;
    uint64_t end = firstMissing + span;
    if (end < firstMissing || end > limit) end = limit;   // overflow or past the request
    return end;
}

// Carve the next request out of the earliest ready work item that starts
// before `lookahead`. Returns 1 and fills `out`; the remainder stays queued
// and keeps the item's retry state.
static inline int uytrd_work_take(UYTRDWorkList *w, double now, uint64_t lookahead, uint64_t chunk, UYTRDWork *out) {
    for (size_t i = 0; i < w->n; i++) {
        UYTRDWork *it = &w->v[i];
        if (it->start >= lookahead) break;               // sorted: nothing later qualifies
        if (it->notBefore > now) continue;
        *out = *it;
        uint64_t end = it->start + chunk;
        if (end < it->start || end >= it->end) {
            out->end = it->end;
            memmove(&w->v[i], &w->v[i + 1], (w->n - i - 1) * sizeof(UYTRDWork));
            w->n--;
        } else {
            out->end = end;
            it->start = end;
        }
        return 1;
    }
    return 0;
}

// Earliest future deadline (> now) among items that could be started
// (start < lookahead). Returns a negative value when there is none.
static inline double uytrd_work_next_deadline(const UYTRDWorkList *w, double now, uint64_t lookahead) {
    double best = -1;
    for (size_t i = 0; i < w->n; i++) {
        if (w->v[i].start >= lookahead) break;
        double d = w->v[i].notBefore;
        if (d <= now) continue;
        if (best < 0 || d < best) best = d;
    }
    return best;
}

static inline void uytrd_work_wake(UYTRDWorkList *w) {
    for (size_t i = 0; i < w->n; i++) w->v[i].notBefore = 0;
}

// ---------------------------------------------------------------------------
// Work stealing: split the active request with the most bytes left
// ---------------------------------------------------------------------------

// `cursor[i]` is the next byte request i will write, `limit[i]` one past the
// last byte it is still responsible for. Picks the request with the most bytes
// left; its new limit is `*mid` and [mid, old limit) becomes free work.
static inline int uytrd_pick_steal(const uint64_t *cursor, const uint64_t *limit, size_t n,
                                   size_t *outIndex, uint64_t *outMid) {
    size_t best = n;
    uint64_t bestLeft = 0;
    for (size_t i = 0; i < n; i++) {
        uint64_t left = limit[i] > cursor[i] ? limit[i] - cursor[i] : 0;
        if (left > bestLeft) { bestLeft = left; best = i; }
    }
    if (best == n || bestLeft < 2 * kUYTRDMinSplit) return 0;
    uint64_t mid = cursor[best] + bestLeft / 2;
    mid = mid / (64ULL * UYTRD_KIB) * (64ULL * UYTRD_KIB);
    if (mid <= cursor[best] || mid >= limit[best]) return 0;
    *outIndex = best;
    *outMid = mid;
    return 1;
}

// ---------------------------------------------------------------------------
// Connection budget
// ---------------------------------------------------------------------------

static inline unsigned uytrd_preferred_connections(int stored, int hasValue) {
    if (!hasValue) return kUYTRDDefaultConnections;
    if (stored < 1) return 1;
    if ((unsigned)stored > kUYTRDMaxConnections) return kUYTRDMaxConnections;
    return (unsigned)stored;
}

// Each live stream may use its preference, but all streams together share
// kUYTRDGlobalConnections; every stream always keeps at least one.
static inline unsigned uytrd_fair_share(unsigned preferred, unsigned liveStreams) {
    if (liveStreams < 1) liveStreams = 1;
    unsigned share = kUYTRDGlobalConnections / liveStreams;
    if (share < 1) share = 1;
    return preferred < share ? preferred : share;
}

// May a stream with `mine` requests in flight start another one?
static inline int uytrd_may_start(unsigned mine, unsigned share, unsigned globalInFlight) {
    if (mine == 0) return 1;                       // never starve a stream
    if (mine >= share) return 0;
    return globalInFlight < kUYTRDGlobalConnections;
}

// ---------------------------------------------------------------------------
// Response validation
// ---------------------------------------------------------------------------

typedef enum {
    UYTRDResponseAccept = 0,
    UYTRDResponseRangeRejected,   // server ignored or mangled the Range header
    UYTRDResponseTotalMismatch,   // a different representation (length changed)
    UYTRDResponseHTTPError,       // status handled by the failure policy
} UYTRDResponseVerdict;

static inline int uytrd_ascii_lower(char c) {
    return (c >= 'A' && c <= 'Z') ? (c - 'A' + 'a') : c;
}

static inline int uytrd_strieq(const char *a, const char *b) {
    if (!a || !b) return 0;
    while (*a && *b) {
        if (uytrd_ascii_lower(*a) != uytrd_ascii_lower(*b)) return 0;
        a++; b++;
    }
    return *a == '\0' && *b == '\0';
}

static inline int uytrd_istarts_with(const char *s, const char *prefix) {
    if (!s || !prefix) return 0;
    while (*prefix) {
        if (uytrd_ascii_lower(*s) != uytrd_ascii_lower(*prefix)) return 0;
        s++; prefix++;
    }
    return 1;
}

static inline int uytrd_is_bad_mime(const char *mimeType) {
    if (!mimeType || !*mimeType) return 0;
    return uytrd_istarts_with(mimeType, "text/") ||
           uytrd_strieq(mimeType, "application/json") ||
           uytrd_strieq(mimeType, "application/xml");
}

// `contentRange` and `mimeType` may be NULL. On accept, *acceptEnd is one past
// the last byte this response will carry (clipped to the request).
static inline UYTRDResponseVerdict uytrd_classify_response(long status, const char *contentRange, long long contentLength,
                                                          const char *mimeType, uint64_t reqStart, uint64_t reqEnd,
                                                          uint64_t total, uint64_t *acceptEnd) {
    *acceptEnd = reqEnd;
    if (status == 416) return UYTRDResponseRangeRejected;
    if ((status == 200 || status == 206) && uytrd_is_bad_mime(mimeType)) return UYTRDResponseHTTPError;
    if (status == 206) {
        unsigned long long first = 0, last = 0, length = 0;
        int parsed = contentRange && sscanf(contentRange, "bytes %llu-%llu/%llu", &first, &last, &length) == 3;
        if (parsed && length != total) return UYTRDResponseTotalMismatch;
        if (!parsed || first != reqStart || last < first || last >= length) return UYTRDResponseRangeRejected;
        if (contentLength >= 0 && (unsigned long long)contentLength != last - first + 1) return UYTRDResponseRangeRejected;
        uint64_t end = (uint64_t)last + 1;
        *acceptEnd = end < reqEnd ? end : reqEnd;
        return UYTRDResponseAccept;
    }
    if (status == 200) {
        if (contentLength == 0) return UYTRDResponseHTTPError;
        if (contentLength > 0 && (unsigned long long)contentLength != total) return UYTRDResponseTotalMismatch;
        if (reqStart != 0) return UYTRDResponseRangeRejected;
        return UYTRDResponseAccept;   // whole file from 0: keep [0, reqEnd), drop the rest
    }
    return UYTRDResponseHTTPError;
}

// ---------------------------------------------------------------------------
// Failure policy for one request
// ---------------------------------------------------------------------------

typedef enum {
    UYTRDActionRequeue = 0,      // retry the remainder right away
    UYTRDActionBackoff,          // retry the remainder after uytrd_backoff_delay(attempts)
    UYTRDActionThrottle,         // server asked everyone to slow down (429)
    UYTRDActionRefresh,          // the link is dead: re-resolve, then retry
    UYTRDActionFailUnresolvable, // give the item to the healer
    UYTRDActionFailHard,         // the server keeps refusing for unknown reasons
} UYTRDAction;

typedef struct {
    long status;              // HTTP status, 0 when no response arrived
    int transientError;       // network-level error that is worth waiting out
    int timeoutLike;          // timed out / could not connect
    uint64_t received;        // bytes this request wrote
    int linkCurrent;          // the request used the link that is current now
} UYTRDFailure;

static inline int uytrd_is_auth_status(long st) {
    return st == 401 || st == 403 || st == 404 || st == 410 || st == 400;
}

// Updates the counters of `w` (the remainder of the failed request) and says
// what to do with it.
static inline UYTRDAction uytrd_failure_action(UYTRDWork *w, UYTRDFailure f) {
    if (f.received) {                 // progress: the range is healthy, just continue
        w->attempts = 0;
        w->serverFailures = 0;
        w->hardFailures = 0;
        w->authFailures = 0;
        if (!f.status || f.status == 200 || f.status == 206) return UYTRDActionRequeue;
    }
    if (uytrd_is_auth_status(f.status)) {
        if (!f.linkCurrent) return UYTRDActionRequeue;   // stale link: the refresh already happened
        w->authFailures++;
        if (w->authFailures > kUYTRDMaxAuthFailures) return UYTRDActionFailUnresolvable;
        return UYTRDActionRefresh;
    }
    if (f.status == 429) {
        w->attempts++;
        return UYTRDActionThrottle;
    }
    if (f.status >= 500 || (!f.status && f.timeoutLike)) {
        w->attempts++;
        w->serverFailures++;
        if (f.linkCurrent && w->serverFailures >= kUYTRDServerFailuresBeforeRefresh) {
            w->serverFailures = 0;
            return UYTRDActionRefresh;
        }
        return UYTRDActionBackoff;
    }
    if (f.transientError || (!f.status && f.received)) {
        w->attempts++;
        return UYTRDActionBackoff;
    }
    w->attempts++;
    w->hardFailures++;
    return w->hardFailures > kUYTRDMaxHardFailures ? UYTRDActionFailHard : UYTRDActionBackoff;
}

static inline double uytrd_backoff_delay(unsigned attempts) {
    static const double delays[] = {0, 0.5, 1, 2, 4, 8, 15, 30};
    unsigned n = (unsigned)(sizeof delays / sizeof delays[0]);
    return delays[attempts < n ? attempts : n - 1];
}

// ---------------------------------------------------------------------------
// Checkpoint batching
// ---------------------------------------------------------------------------

static const uint64_t kUYTRDCheckpointBytes = 8ULL * UYTRD_MIB;
static const double kUYTRDCheckpointInterval = 2.0;

// 1 = checkpoint now, 0 = schedule one after kUYTRDCheckpointInterval.
static inline int uytrd_checkpoint_now(uint64_t dirtyBytes, double sinceLast) {
    return dirtyBytes >= kUYTRDCheckpointBytes || (dirtyBytes && sinceLast >= kUYTRDCheckpointInterval);
}

// ---------------------------------------------------------------------------
// Progress calculation
// ---------------------------------------------------------------------------

// Monotonic percentage in [0.0, 100.0] for one download attempt. Capped at
// 99.9 until the finished file has been validated and handed off.
static inline float uytrd_progress_percent(uint64_t have, uint64_t total, float prevShown, int validated) {
    if (validated) return 100.0f;
    float pct = 0.0f;
    if (total > 0) {
        uint64_t clamped = have > total ? total : have;
        pct = (float)((double)clamped * 100.0 / (double)total);
    }
    if (pct > 99.9f) pct = 99.9f;
    if (pct < prevShown) pct = prevShown;
    if (pct > 99.9f) pct = 99.9f;
    return pct;
}

// ---------------------------------------------------------------------------
// Source healing: ranked candidates probed in parallel
// ---------------------------------------------------------------------------

// Per-candidate probe state, candidates in rank order (best first):
// UNPROBED = not asked yet, PENDING = in flight, 200/206 = usable,
// OFFLINE = device offline, anything else = unusable. Adaptive links carry
// their client as `group` (>= 0); a 401/403 on one of them means that client
// is cut off for this video, so its other adaptive links are not tried.
#define UYTRD_PROBE_UNPROBED (-100L)
#define UYTRD_PROBE_PENDING 0L
#define UYTRD_PROBE_OFFLINE (-2L)
enum { UYTRD_PLAN_PICK, UYTRD_PLAN_PROBE, UYTRD_PLAN_WAIT, UYTRD_PLAN_EXHAUSTED, UYTRD_PLAN_OFFLINE };

static inline int uytrd_probe_ok(long st) { return st == 200 || st == 206; }
static inline int uytrd_probe_refuses_group(long st) { return st == 401 || st == 403; }

static inline int uytrd_group_refused_before(const long *st, const int *group, size_t upto, int g) {
    if (g < 0) return 0;
    for (size_t k = 0; k < upto; k++) {
        if (group[k] == g && uytrd_probe_refuses_group(st[k])) return 1;
    }
    return 0;
}

// Replays the one-at-a-time search over the results known so far and says
// what it would do next: PICK *index, PROBE *index (it needs that answer),
// WAIT (the next answer it needs is in flight), EXHAUSTED or OFFLINE. Probes
// launched ahead of time therefore never change WHICH source wins - only how
// soon it is known. `impatient` passes over probes still in flight (they are
// timing out), so a working lower-ranked link is not held up by them.
static inline int uytrd_probe_plan(const long *st, const int *group, const unsigned char *excluded, size_t n,
                                   int impatient, size_t *index) {
    int pending = 0;
    for (size_t i = 0; i < n; i++) {
        if (excluded[i] || uytrd_group_refused_before(st, group, i, group[i])) continue;
        long s = st[i];
        if (s == UYTRD_PROBE_UNPROBED) {
            if (index) *index = i;
            return UYTRD_PLAN_PROBE;
        }
        if (s == UYTRD_PROBE_PENDING) {
            if (!impatient) return UYTRD_PLAN_WAIT;
            pending = 1;
            continue;
        }
        if (uytrd_probe_ok(s)) {
            if (index) *index = i;
            return UYTRD_PLAN_PICK;
        }
        if (s == UYTRD_PROBE_OFFLINE) return pending ? UYTRD_PLAN_WAIT : UYTRD_PLAN_OFFLINE;
    }
    return pending ? UYTRD_PLAN_WAIT : UYTRD_PLAN_EXHAUSTED;
}

// Probes to launch together once the plan needs candidate `first`: `first`
// itself, then the next unprobed candidates the search may need after it, at
// most one per client group that has nothing in flight and no refusal yet
// (a second link of a cut-off client would only waste a request). Writes up
// to `max` indices to `out` in rank order; returns how many.
static inline size_t uytrd_probe_batch(const long *st, const int *group, const unsigned char *excluded, size_t n,
                                       size_t first, size_t max, size_t *out) {
    size_t count = 0;
    if (!max || first >= n) return 0;
    out[count++] = first;
    for (size_t i = first + 1; i < n && count < max; i++) {
        if (excluded[i] || st[i] != UYTRD_PROBE_UNPROBED) continue;
        int g = group[i];
        if (g >= 0) {
            int busy = 0;
            for (size_t k = 0; k < n && !busy; k++) {
                if (group[k] != g || k == i) continue;
                if (st[k] == UYTRD_PROBE_PENDING || uytrd_probe_refuses_group(st[k])) busy = 1;
            }
            for (size_t k = 0; k < count && !busy; k++) {
                if (group[out[k]] == g) busy = 1;
            }
            if (busy) continue;
        }
        out[count++] = i;
    }
    return count;
}

// 1 when a lower-ranked candidate already works while a better one is still
// in flight: the caller then arms the patience timer.
static inline int uytrd_probe_should_wait_impatiently(const long *st, size_t n) {
    int pending = 0;
    for (size_t i = 0; i < n; i++) {
        if (st[i] == UYTRD_PROBE_PENDING) pending = 1;
        else if (pending && uytrd_probe_ok(st[i])) return 1;
    }
    return 0;
}

// Healing phases: 0-1 adaptive (two innertube rounds), 2 the player's SABR
// stream, 3 muxed progressive, 4 give up. Once adaptive links of two or more
// clients were refused for a video, YouTube is cutting it off for want of a
// PO token: another innertube round only hands out more cut-off links, so go
// straight to SABR when it is available.
static inline int uytrd_adaptive_cut_off(unsigned refusedClients) { return refusedClients >= 2; }

static inline unsigned uytrd_heal_first_phase(int cutOff, int sabrUsable) {
    return (cutOff && sabrUsable) ? 2u : 0u;
}

static inline unsigned uytrd_heal_next_phase(unsigned phase, int cutOff, int sabrUsable) {
    if (phase == 0) return (cutOff && sabrUsable) ? 2u : 1u;
    return phase + 1;
}

#ifdef __cplusplus
}
#endif

#endif
