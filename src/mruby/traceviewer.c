/*
 * picoruby-traceviewer: records mruby-task context switches
 *
 * mruby-task reports every switch through its trace hook
 * (MRB_USE_TASK_TRACE, see patches/). The hook packs each event into a
 * fixed-size record in a RAM ring buffer; nothing touches the
 * filesystem per event. A scheduler service decides when the buffer is
 * worth flushing and spawns a short-lived Ruby task ("TraceViewer")
 * that appends the buffered records to the trace file through the
 * regular File API, so the same code writes to littlefs on a device and
 * to the host filesystem on POSIX. The flusher's own switches are
 * recorded but flagged (TV_NAME_FLAG_TRACER) so a viewer can tell them
 * apart, and they never trigger another flush by themselves.
 *
 * All state below is touched from the VM thread only: the trace hook
 * runs in the scheduler (never in the tick interrupt), and so do the
 * service and the Ruby methods. No locking is needed.
 *
 * The ring buffer comes from the C heap, not from the VM heap: it is
 * allocated when recording starts, and freed once recording has stopped and
 * its last event has been taken out.
 */

#include <mruby.h>
#include <mruby/data.h>
#include <mruby/error.h>
#include <mruby/hash.h>
#include <mruby/proc.h>
#include <mruby/string.h>
#include <mruby/variable.h>
#include <stdlib.h>
#include <string.h>

#include "task.h"
/* Spelled out: picoruby-mruby/include/hal.h shadows this one on the
   include path. */
#include "picoruby-machine/include/hal.h"

#if !defined(MRB_USE_TASK_TRACE)
#error "picoruby-traceviewer needs mruby-task built with MRB_USE_TASK_TRACE (see mrbgem.rake)"
#endif

#if (TRACEVIEWER_RING_SIZE % TV_RECORD_SIZE) != 0 || TRACEVIEWER_RING_SIZE < 256
#error "TRACEVIEWER_RING_SIZE must be a multiple of 8 and at least 256"
#endif

#define TV_SLOTS            (TRACEVIEWER_RING_SIZE / TV_RECORD_SIZE)
/* Emit a SYNC record at least this often so that a reader can extend the
   32-bit timestamps without ambiguity (the low word wraps every ~71 min). */
#define TV_SYNC_INTERVAL_US (1ULL << 30)
/* A half-full ring asks for a flush, but a flush may write nothing (the
   file is held during a PicoModem session, or it cannot be opened). Space
   the flushers out so they cannot be respawned on every scheduler pass. */
#define TV_MIN_FLUSH_GAP_US 50000
#define TV_ID_NONE          0
#define TV_ID_OVERFLOW      0xFFFF
#define TV_NAME_UNREPORTED  ((const void *)&tv_)

typedef struct {
  const mrb_task *task;      /* NULL: free slot */
  const void *name_obj;      /* name object last reported */
  uint16_t id;
  uint8_t len;
  uint8_t flags;
  char name[TV_NAME_MAX];
} tv_task_slot;

typedef struct {
  mrb_state *mrb;            /* owner VM; NULL when not initialized */
  uint32_t head;             /* next slot to write */
  uint32_t tail;             /* oldest slot */
  uint32_t used;             /* slots in use */
  uint32_t dropped_pending;  /* events lost since the last DROP record */
  uint32_t dropped_total;
  uint32_t recorded;
  uint32_t pending_user;     /* records since the last flush, flusher excluded */
  uint32_t flushes;
  uint64_t last_sync_us;
  uint64_t last_flush_us;
  uint32_t interval_us;
  uint16_t next_id;
  uint8_t flush_priority;
  mrb_bool synced;
  mrb_bool enabled;
  mrb_bool output;           /* a destination exists: spawn flushers */
  mrb_bool spawning;
  mrb_bool flusher_done;
  const mrb_task *flusher;
  mrb_value flusher_obj;
  mrb_value flush_proc;
  tv_task_slot *tasks;       /* TRACEVIEWER_MAX_TASKS slots, or NULL until the first
                                start. Kept over a stop: tasks keep their ids */
  uint8_t *ring;             /* TRACEVIEWER_RING_SIZE bytes, or NULL */
} tv_state;

static tv_state tv_;

/* ---- buffers ---- */

static mrb_bool
tv_alloc_buffers(void)
{
  if (tv_.tasks == NULL) {
    tv_.tasks = (tv_task_slot *)calloc(TRACEVIEWER_MAX_TASKS, sizeof(tv_task_slot));
  }
  if (tv_.ring == NULL) {
    tv_.ring = (uint8_t *)malloc(TRACEVIEWER_RING_SIZE);
  }
  return tv_.tasks != NULL && tv_.ring != NULL;
}

/* Free the ring if nothing records into it and nothing is left in it. The
   count of events lost (dropped_pending) stays: the next start reports it. */
static void
tv_release_ring(void)
{
  if (tv_.enabled || 0 < tv_.used) return;
  free(tv_.ring);
  tv_.ring = NULL;
}

/* ---- record packing ---- */

static void
tv_pack(uint8_t *b, uint32_t ts, uint16_t id, uint8_t type, uint8_t arg)
{
  b[0] = (uint8_t)ts;
  b[1] = (uint8_t)(ts >> 8);
  b[2] = (uint8_t)(ts >> 16);
  b[3] = (uint8_t)(ts >> 24);
  b[4] = (uint8_t)id;
  b[5] = (uint8_t)(id >> 8);
  b[6] = type;
  b[7] = arg;
}

static void
tv_put_slot(const uint8_t *slot)
{
  memcpy(&tv_.ring[tv_.head * TV_RECORD_SIZE], slot, TV_RECORD_SIZE);
  tv_.head++;
  if (tv_.head == TV_SLOTS) tv_.head = 0;
  tv_.used++;
}

/* Number of slots taken by the record whose first slot is b */
static uint32_t
tv_record_slots(const uint8_t *b)
{
  switch (b[6]) {
    case TV_REC_NAME:
      return 1 + (((uint32_t)(b[7] & 0x3F) + 7) / 8);
    case TV_REC_DROP:
      return 2;
    default:
      return 1;
  }
}

/* Append one record (plus payload slots) as a unit. A SYNC record goes in
   first when one is due, and a DROP record when events were lost since
   the last successful write. Without room for all of it the event is
   counted as dropped instead: the newest events are the ones lost, which
   keeps what is buffered a consistent stream. */
static mrb_bool
tv_emit(uint64_t now, uint16_t id, uint8_t type, uint8_t arg,
        const uint8_t *payload, uint32_t payload_slots)
{
  uint8_t slot[TV_RECORD_SIZE];
  mrb_bool need_sync = !tv_.synced || (now - tv_.last_sync_us) >= TV_SYNC_INTERVAL_US;
  uint32_t need = 1 + payload_slots + (need_sync ? 1 : 0) + (tv_.dropped_pending ? 2 : 0);
  uint32_t i;

  if (TV_SLOTS - tv_.used < need) {
    tv_.dropped_pending++;
    tv_.dropped_total++;
    return FALSE;
  }
  if (need_sync) {
    tv_pack(slot, (uint32_t)now, (uint16_t)(now >> 32), TV_REC_SYNC, 0);
    tv_put_slot(slot);
    tv_.synced = TRUE;
    tv_.last_sync_us = now;
  }
  if (tv_.dropped_pending) {
    tv_pack(slot, (uint32_t)now, TV_ID_NONE, TV_REC_DROP, 0);
    tv_put_slot(slot);
    memset(slot, 0, sizeof(slot));
    slot[0] = (uint8_t)tv_.dropped_pending;
    slot[1] = (uint8_t)(tv_.dropped_pending >> 8);
    slot[2] = (uint8_t)(tv_.dropped_pending >> 16);
    slot[3] = (uint8_t)(tv_.dropped_pending >> 24);
    tv_put_slot(slot);
    tv_.dropped_pending = 0;
  }
  tv_pack(slot, (uint32_t)now, id, type, arg);
  tv_put_slot(slot);
  for (i = 0; i < payload_slots; i++) {
    tv_put_slot(payload + i * TV_RECORD_SIZE);
  }
  tv_.recorded++;
  return TRUE;
}

/* Build a NAME record (header slot + payload) into buf; returns its size */
static uint32_t
tv_build_name(uint8_t *buf, uint32_t ts, const tv_task_slot *s)
{
  uint32_t payload = ((uint32_t)s->len + 7) / 8;

  tv_pack(buf, ts, s->id, TV_REC_NAME, (uint8_t)(s->len | s->flags));
  memset(buf + TV_RECORD_SIZE, 0, payload * TV_RECORD_SIZE);
  memcpy(buf + TV_RECORD_SIZE, s->name, s->len);
  return (1 + payload) * TV_RECORD_SIZE;
}

/* ---- task ids ---- */

static tv_task_slot *
tv_find(const mrb_task *t)
{
  int i = 0;

  if (tv_.tasks == NULL) return NULL;
  while (i < TRACEVIEWER_MAX_TASKS) {
    if (tv_.tasks[i].task == t) return &tv_.tasks[i];
    i++;
  }
  return NULL;
}

static tv_task_slot *
tv_assign(const mrb_task *t, mrb_bool tracer)
{
  tv_task_slot *s = tv_find(NULL);

  if (s == NULL) return NULL;
  s->task = t;
  s->id = tv_.next_id;
  tv_.next_id++;
  if (tv_.next_id == TV_ID_OVERFLOW) tv_.next_id = 1;
  s->name_obj = TV_NAME_UNREPORTED;
  s->len = 0;
  s->flags = tracer ? TV_NAME_FLAG_TRACER : 0;
  return s;
}

/* Report the task's name when it is new or has been replaced */
static void
tv_check_name(const mrb_task *t, tv_task_slot *s, uint64_t now)
{
  const void *obj = mrb_string_p(t->name) ? (const void *)mrb_ptr(t->name) : NULL;
  uint8_t buf[TV_RECORD_SIZE * (1 + TV_NAME_MAX / 8)];
  uint32_t size;

  if (s->name_obj == obj) return;
  if (obj) {
    mrb_int len = RSTRING_LEN(t->name);
    if (len > TV_NAME_MAX) len = TV_NAME_MAX;
    memcpy(s->name, RSTRING_PTR(t->name), (size_t)len);
    s->len = (uint8_t)len;
  }
  else {
    s->len = 0;
  }
  size = tv_build_name(buf, (uint32_t)now, s);
  if (tv_emit(now, s->id, TV_REC_NAME, buf[7], buf + TV_RECORD_SIZE,
              size / TV_RECORD_SIZE - 1)) {
    s->name_obj = obj;
  }
  /* else: dropped; name_obj stays stale so the next event retries */
}

/* ---- mruby-task trace hook ---- */

static void
tv_trace_hook(mrb_state *mrb, const mrb_task *t, int event, void *ud)
{
  tv_task_slot *s;
  mrb_bool tracer;
  uint64_t now;
  uint8_t arg;

  (void)ud;
  if (mrb != tv_.mrb) return;

  if (event == MRB_TASK_TRACE_FREE) {
    s = tv_find(t);
    if (s) {
      if (tv_.enabled) {
        tv_emit(traceviewer_hal_now_us(), s->id, TV_REC_FREE, 0, NULL, 0);
      }
      s->task = NULL;
    }
    if (t == tv_.flusher) {
      tv_.flusher = NULL;
      tv_.flusher_done = TRUE;
    }
    return;
  }

  if (tv_.spawning && event == MRB_TASK_TRACE_CREATE) {
    tv_.flusher = t;
  }
  tracer = (t == tv_.flusher);
  if (tracer && t->status == MRB_TASK_STATUS_DORMANT) {
    tv_.flusher_done = TRUE;
  }

  if (!tv_.enabled) return;

  now = traceviewer_hal_now_us();
  s = tv_find(t);
  if (s == NULL) s = tv_assign(t, tracer);
  if (s) tv_check_name(t, s, now);

  switch (event) {
    case MRB_TASK_TRACE_CREATE:
      event = TV_REC_CREATE;
      arg = t->priority;
      break;
    case MRB_TASK_TRACE_SWITCH_IN:
      event = TV_REC_SWITCH_IN;
      arg = t->priority;
      break;
    case MRB_TASK_TRACE_SWITCH_OUT:
      event = TV_REC_SWITCH_OUT;
      arg = (uint8_t)((t->status & 0x0F) | (t->reason << 4));
      break;
    case MRB_TASK_TRACE_STATE:
      event = TV_REC_STATE;
      arg = (uint8_t)((t->status & 0x0F) | (t->reason << 4));
      break;
    default:
      return;
  }
  tv_emit(now, s ? s->id : TV_ID_OVERFLOW, (uint8_t)event, arg, NULL, 0);
  if (!tracer) tv_.pending_user++;
}

/* ---- scheduler service: decides when to flush ---- */

static mrb_value
tv_spawn_body(mrb_state *mrb, void *ud)
{
  (void)ud;
  return mrb_create_task(mrb, mrb_proc_ptr(tv_.flush_proc),
                         mrb_str_new_lit(mrb, "TraceViewer"),
                         mrb_int_value(mrb, tv_.flush_priority),
                         mrb_nil_value());
}

static mrb_value
tv_close_body(mrb_state *mrb, void *ud)
{
  (void)ud;
  mrb_close_task(mrb, tv_.flusher_obj);
  return mrb_nil_value();
}

static mrb_bool
tv_scheduler_idle_out(mrb_state *mrb)
{
  mrb_bool exiting;

  /* Nothing left that could ever run again: the scheduler is about to
     return (a host program ending). Flush what is left before it does. */
  mrb_task_excl_enter(mrb);
  exiting = !q_ready_ && !q_waiting_ && !q_suspended_;
  mrb_task_excl_exit(mrb);
  return exiting;
}

static void
tv_service(mrb_state *mrb, void *ud)
{
  mrb_bool error = FALSE;
  mrb_bool due;
  uint64_t now;

  (void)ud;
  if (mrb != tv_.mrb) return;
  if (mrb->task.scheduler_lock) return;

  if (!mrb_nil_p(tv_.flusher_obj)) {
    if (!tv_.flusher_done) return;  /* still flushing */
    /* Finished: free it now rather than leave a dormant task behind per
       flush (dormant tasks stay registered until closed). */
    if (tv_.flusher) {
      mrb_protect_error(mrb, tv_close_body, NULL, &error);
    }
    tv_.flusher_obj = mrb_nil_value();
    tv_.flusher = NULL;
    tv_.flusher_done = FALSE;
  }

  if (!tv_.output || tv_.pending_user == 0 || mrb_nil_p(tv_.flush_proc)) return;

  now = traceviewer_hal_now_us();
  due = (tv_.used * 2 >= TV_SLOTS &&
         (now - tv_.last_flush_us) >= TV_MIN_FLUSH_GAP_US) ||
        (now - tv_.last_flush_us) >= tv_.interval_us ||
        tv_scheduler_idle_out(mrb);
  if (!due) return;

  tv_.last_flush_us = now;
  tv_.spawning = TRUE;
  tv_.flusher_done = FALSE;
  tv_.flusher_obj = mrb_protect_error(mrb, tv_spawn_body, NULL, &error);
  tv_.spawning = FALSE;
  if (error) {
    tv_.flusher_obj = mrb_nil_value();
    tv_.flusher = NULL;
  }
}

/* ---- Ruby API ---- */

static void
tv_reset_ring(void)
{
  tv_.head = 0;
  tv_.tail = 0;
  tv_.used = 0;
  tv_.synced = FALSE;
}

/* TraceViewer.start -> true */
static mrb_value
tv_m_start(mrb_state *mrb, mrb_value self)
{
  if (!tv_.enabled) {
    if (!tv_alloc_buffers()) {
      tv_release_ring();
      mrb_raise(mrb, E_RUNTIME_ERROR, "no memory for the trace buffer");
    }
    tv_.enabled = TRUE;
    tv_emit(traceviewer_hal_now_us(), TV_ID_NONE, TV_REC_MARK, TV_MARK_START, NULL, 0);
  }
  return mrb_true_value();
}

/* TraceViewer.stop -> false */
static mrb_value
tv_m_stop(mrb_state *mrb, mrb_value self)
{
  if (tv_.enabled) {
    tv_emit(traceviewer_hal_now_us(), TV_ID_NONE, TV_REC_MARK, TV_MARK_STOP, NULL, 0);
    tv_.enabled = FALSE;
    tv_.pending_user++;  /* let the stop marker reach the file */
  }
  return mrb_false_value();
}

static mrb_value
tv_m_enabled_p(mrb_state *mrb, mrb_value self)
{
  return mrb_bool_value(tv_.enabled);
}

static mrb_value
tv_m_flush_interval_ms(mrb_state *mrb, mrb_value self)
{
  return mrb_int_value(mrb, (mrb_int)(tv_.interval_us / 1000));
}

static mrb_value
tv_m_set_flush_interval_ms(mrb_state *mrb, mrb_value self)
{
  mrb_int ms;

  mrb_get_args(mrb, "i", &ms);
  if (ms < 1 || ms > 3600000) {
    mrb_raise(mrb, E_ARGUMENT_ERROR, "flush_interval_ms must be 1..3600000");
  }
  tv_.interval_us = (uint32_t)ms * 1000;
  return mrb_int_value(mrb, ms);
}

static mrb_value
tv_m_flush_priority(mrb_state *mrb, mrb_value self)
{
  return mrb_int_value(mrb, tv_.flush_priority);
}

static mrb_value
tv_m_set_flush_priority(mrb_state *mrb, mrb_value self)
{
  mrb_int prio;

  mrb_get_args(mrb, "i", &prio);
  if (prio < 0 || prio > 255) {
    mrb_raise(mrb, E_ARGUMENT_ERROR, "flush_priority must be 0-255");
  }
  tv_.flush_priority = (uint8_t)prio;
  return mrb_int_value(mrb, prio);
}

/* TraceViewer.__setup { flusher body }: the proc each flusher task runs */
static mrb_value
tv_m_setup(mrb_state *mrb, mrb_value self)
{
  mrb_value blk;

  mrb_get_args(mrb, "&!", &blk);
  if (!mrb_nil_p(tv_.flush_proc)) mrb_gc_unregister(mrb, tv_.flush_proc);
  mrb_gc_register(mrb, blk);
  tv_.flush_proc = blk;
  return mrb_nil_value();
}

/* TraceViewer.__output = bool: whether a flush destination exists */
static mrb_value
tv_m_set_output(mrb_state *mrb, mrb_value self)
{
  mrb_bool b;

  mrb_get_args(mrb, "b", &b);
  tv_.output = b;
  return mrb_bool_value(b);
}

/* TraceViewer.__begin_flush -> Integer: marks the flush point (which also
   brings out a DROP record still owed for events lost while the buffer was
   full) and returns the bytes buffered up to and including it. The flush
   writes only that much: what is recorded while it writes -- its own
   switches included -- waits for the next flush, so a flush always ends
   even when events arrive faster than the file takes them. */
static mrb_value
tv_m_begin_flush(mrb_state *mrb, mrb_value self)
{
  tv_.pending_user = 0;
  tv_.flushes++;
  if (tv_.ring && (tv_.enabled || tv_.dropped_pending)) {
    tv_emit(traceviewer_hal_now_us(), TV_ID_NONE, TV_REC_MARK, TV_MARK_FLUSH, NULL, 0);
  }
  return mrb_int_value(mrb, (mrb_int)tv_.used * TV_RECORD_SIZE);
}

/* TraceViewer.__header(continuation) -> String: file header + name table */
static mrb_value
tv_m_header(mrb_state *mrb, mrb_value self)
{
  mrb_bool continuation = FALSE;
  uint8_t h[TV_HEADER_SIZE];
  uint8_t buf[TV_RECORD_SIZE * (1 + TV_NAME_MAX / 8)];
  uint64_t now = traceviewer_hal_now_us();
  uint16_t flags;
  mrb_value str;
  int i = 0;

  mrb_get_args(mrb, "|b", &continuation);
  flags = continuation ? TV_HEADER_FLAG_CONTINUATION : 0;
  memset(h, 0, sizeof(h));
  memcpy(h, TV_MAGIC, 4);
  h[4] = TV_FORMAT_VERSION & 0xFF;          h[5] = TV_FORMAT_VERSION >> 8;
  h[6] = TV_HEADER_SIZE;                    h[7] = 0;
  h[8] = TV_RECORD_SIZE;                    h[9] = 0;
  h[10] = MRB_TICK_UNIT & 0xFF;             h[11] = (MRB_TICK_UNIT >> 8) & 0xFF;
  h[12] = (uint8_t)TV_TIMER_HZ;
  h[13] = (uint8_t)(TV_TIMER_HZ >> 8);
  h[14] = (uint8_t)(TV_TIMER_HZ >> 16);
  h[15] = (uint8_t)(TV_TIMER_HZ >> 24);
  while (i < 8) {
    h[16 + i] = (uint8_t)(now >> (8 * i));
    i++;
  }
  h[24] = MRB_TIMESLICE_TICK_COUNT & 0xFF;  h[25] = (MRB_TIMESLICE_TICK_COUNT >> 8) & 0xFF;
  h[26] = (uint8_t)flags;                   h[27] = (uint8_t)(flags >> 8);
  h[28] = (uint8_t)TRACEVIEWER_RING_SIZE;
  h[29] = (uint8_t)(TRACEVIEWER_RING_SIZE >> 8);
  h[30] = (uint8_t)(TRACEVIEWER_RING_SIZE >> 16);
  h[31] = (uint8_t)(TRACEVIEWER_RING_SIZE >> 24);
  str = mrb_str_new(mrb, (const char *)h, sizeof(h));

  /* Name every task that currently has an id: a file started after a
     rotation still knows the tasks named in the previous one. These
     NAME records carry the header's time; readers do not use it to
     extend timestamps, since the buffered records that follow are older. */
  i = 0;
  while (tv_.tasks && i < TRACEVIEWER_MAX_TASKS) {
    const tv_task_slot *s = &tv_.tasks[i];
    if (s->task && s->name_obj != TV_NAME_UNREPORTED) {
      uint32_t size = tv_build_name(buf, (uint32_t)now, s);
      mrb_str_cat(mrb, str, (const char *)buf, size);
    }
    i++;
  }
  return str;
}

/* TraceViewer.__read(max_bytes) -> String of whole records, not consumed */
static mrb_value
tv_m_read(mrb_state *mrb, mrb_value self)
{
  mrb_int max;
  uint32_t slots = 0;
  uint32_t pos = tv_.tail;
  uint32_t max_slots;
  mrb_value str;

  mrb_get_args(mrb, "i", &max);
  if (max < TV_RECORD_SIZE * (1 + TV_NAME_MAX / 8)) {
    mrb_raise(mrb, E_ARGUMENT_ERROR, "read size too small");
  }
  max_slots = (uint32_t)(max / TV_RECORD_SIZE);
  while (slots < tv_.used) {
    uint32_t n = tv_record_slots(&tv_.ring[pos * TV_RECORD_SIZE]);
    if (max_slots < slots + n) break;
    slots += n;
    pos = (pos + n) % TV_SLOTS;
  }
  str = mrb_str_new(mrb, NULL, (mrb_int)(slots * TV_RECORD_SIZE));
  if (0 < slots) {
    uint8_t *dst = (uint8_t *)RSTRING_PTR(str);
    uint32_t first = TV_SLOTS - tv_.tail;
    if (slots < first) first = slots;
    memcpy(dst, &tv_.ring[tv_.tail * TV_RECORD_SIZE], first * TV_RECORD_SIZE);
    memcpy(dst + first * TV_RECORD_SIZE, tv_.ring, (slots - first) * TV_RECORD_SIZE);
  }
  return str;
}

/* TraceViewer.__consume(bytes): drop what __read returned once written */
static mrb_value
tv_m_consume(mrb_state *mrb, mrb_value self)
{
  mrb_int bytes;
  uint32_t slots;

  mrb_get_args(mrb, "i", &bytes);
  if (bytes < 0) bytes = 0;
  slots = (uint32_t)(bytes / TV_RECORD_SIZE);
  if (tv_.used < slots) slots = tv_.used;
  tv_.tail = (tv_.tail + slots) % TV_SLOTS;
  tv_.used -= slots;
  tv_release_ring();
  return mrb_int_value(mrb, (mrb_int)slots * TV_RECORD_SIZE);
}

/* TraceViewer.__discard -> Integer: throw away everything buffered */
static mrb_value
tv_m_discard(mrb_state *mrb, mrb_value self)
{
  mrb_int bytes = (mrb_int)tv_.used * TV_RECORD_SIZE;

  tv_reset_ring();
  tv_release_ring();
  return mrb_int_value(mrb, bytes);
}

static void
tv_hash_set(mrb_state *mrb, mrb_value h, const char *key, mrb_int v)
{
  mrb_hash_set(mrb, h, mrb_symbol_value(mrb_intern_cstr(mrb, key)), mrb_int_value(mrb, v));
}

/* TraceViewer.__stats -> Hash */
static mrb_value
tv_m_stats(mrb_state *mrb, mrb_value self)
{
  mrb_value h = mrb_hash_new(mrb);
  mrb_int tasks = 0;
  int i = 0;

  while (tv_.tasks && i < TRACEVIEWER_MAX_TASKS) {
    if (tv_.tasks[i].task) tasks++;
    i++;
  }
  tv_hash_set(mrb, h, "recorded", (mrb_int)tv_.recorded);
  tv_hash_set(mrb, h, "dropped", (mrb_int)tv_.dropped_total);
  tv_hash_set(mrb, h, "buffered", (mrb_int)tv_.used * TV_RECORD_SIZE);
  tv_hash_set(mrb, h, "ring_size", TRACEVIEWER_RING_SIZE);
  tv_hash_set(mrb, h, "ring_allocated", tv_.ring ? TRACEVIEWER_RING_SIZE : 0);
  tv_hash_set(mrb, h, "tasks", tasks);
  tv_hash_set(mrb, h, "flushes", (mrb_int)tv_.flushes);
  return h;
}

void
mrb_picoruby_traceviewer_gem_init(mrb_state *mrb)
{
  struct RClass *m = mrb_define_module(mrb, "TraceViewer");

  mrb_define_module_function(mrb, m, "start", tv_m_start, MRB_ARGS_NONE());
  mrb_define_module_function(mrb, m, "stop", tv_m_stop, MRB_ARGS_NONE());
  mrb_define_module_function(mrb, m, "enabled?", tv_m_enabled_p, MRB_ARGS_NONE());
  mrb_define_module_function(mrb, m, "flush_interval_ms", tv_m_flush_interval_ms, MRB_ARGS_NONE());
  mrb_define_module_function(mrb, m, "flush_interval_ms=", tv_m_set_flush_interval_ms, MRB_ARGS_REQ(1));
  mrb_define_module_function(mrb, m, "flush_priority", tv_m_flush_priority, MRB_ARGS_NONE());
  mrb_define_module_function(mrb, m, "flush_priority=", tv_m_set_flush_priority, MRB_ARGS_REQ(1));
  mrb_define_module_function(mrb, m, "__setup", tv_m_setup, MRB_ARGS_BLOCK());
  mrb_define_module_function(mrb, m, "__output=", tv_m_set_output, MRB_ARGS_REQ(1));
  mrb_define_module_function(mrb, m, "__begin_flush", tv_m_begin_flush, MRB_ARGS_NONE());
  mrb_define_module_function(mrb, m, "__header", tv_m_header, MRB_ARGS_OPT(1));
  mrb_define_module_function(mrb, m, "__read", tv_m_read, MRB_ARGS_REQ(1));
  mrb_define_module_function(mrb, m, "__consume", tv_m_consume, MRB_ARGS_REQ(1));
  mrb_define_module_function(mrb, m, "__discard", tv_m_discard, MRB_ARGS_NONE());
  mrb_define_module_function(mrb, m, "__stats", tv_m_stats, MRB_ARGS_NONE());
#if defined(PICORB_PLATFORM_POSIX)
  /* On a host the default location would be the user's real $HOME, and
     every test binary would litter it: write only when asked to. */
  mrb_define_const(mrb, m, "AUTO_OUTPUT", mrb_false_value());
#else
  mrb_define_const(mrb, m, "AUTO_OUTPUT", mrb_true_value());
#endif
  mrb_define_const(mrb, m, "RING_SIZE", mrb_int_value(mrb, TRACEVIEWER_RING_SIZE));
  mrb_define_const(mrb, m, "MAX_TASKS", mrb_int_value(mrb, TRACEVIEWER_MAX_TASKS));

  free(tv_.tasks);
  free(tv_.ring);
  memset(&tv_, 0, sizeof(tv_));
  tv_.flusher_obj = mrb_nil_value();
  tv_.flush_proc = mrb_nil_value();
  tv_.next_id = 1;
  tv_.interval_us = 1000000;
  tv_.flush_priority = 128;
  tv_.mrb = mrb;
  tv_.last_flush_us = traceviewer_hal_now_us();

  mrb_task_set_trace_hook(mrb, tv_trace_hook, NULL);
  picorb_scheduler_service_add(mrb, tv_service, NULL);

#if TRACEVIEWER_AUTO_START
  /* Recording starts with the VM. Without the memory for it the VM still
     boots; TraceViewer.start then raises. */
  if (tv_alloc_buffers()) {
    tv_.enabled = TRUE;
    tv_emit(traceviewer_hal_now_us(), TV_ID_NONE, TV_REC_MARK, TV_MARK_START, NULL, 0);
  }
  else {
    tv_release_ring();
  }
#endif
}

void
mrb_picoruby_traceviewer_gem_final(mrb_state *mrb)
{
  if (tv_.mrb != mrb) return;
  mrb_task_set_trace_hook(mrb, NULL, NULL);
  picorb_scheduler_service_remove(mrb, tv_service, NULL);
  if (!mrb_nil_p(tv_.flush_proc)) mrb_gc_unregister(mrb, tv_.flush_proc);
  tv_.flush_proc = mrb_nil_value();
  tv_.flusher_obj = mrb_nil_value();
  tv_.enabled = FALSE;
  tv_.mrb = NULL;
  tv_reset_ring();
  tv_release_ring();
  free(tv_.tasks);
  tv_.tasks = NULL;
}
