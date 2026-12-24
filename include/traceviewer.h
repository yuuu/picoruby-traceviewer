#ifndef PICORUBY_TRACEVIEWER_H
#define PICORUBY_TRACEVIEWER_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Trace file format (all integers little-endian)
 *
 * Header (TV_HEADER_SIZE bytes):
 *   0  char[4] magic "PRTV"
 *   4  u16     format version (TV_FORMAT_VERSION)
 *   6  u16     header size
 *   8  u16     record size (8)
 *  10  u16     MRB_TICK_UNIT (ms)
 *  12  u32     timestamp resolution in Hz (1000000: microseconds)
 *  16  u64     time the file was started (us, same clock as records)
 *  24  u16     MRB_TIMESLICE_TICK_COUNT
 *  26  u16     flags (bit0: continuation file written after a rotation)
 *  28  u32     RAM ring buffer size in bytes
 *
 * Followed by 8-byte records:
 *   0  u32     timestamp, low 32 bits of the microsecond clock
 *   4  u16     task id (0: none)
 *   6  u8      record type (TV_REC_*)
 *   7  u8      argument
 *
 * Some records carry payload slots (each 8 bytes) right after them:
 *   TV_REC_NAME: arg = name length (bits 0-5) | TV_NAME_FLAG_TRACER;
 *                ceil(length / 8) slots of name bytes, zero padded.
 *   TV_REC_DROP: one slot: u32 number of events lost, u32 reserved.
 *   TV_REC_SYNC: no payload; the task id field holds bits 32-47 of the
 *                clock, so ts | id << 32 is an absolute 48-bit time.
 *
 * Extending timestamps: start from the header time; a SYNC sets the full
 * time; any other record (except NAME, whose ts is informational) takes
 * the value with its low 32 bits that is nearest to the previous one.
 * The recorder writes a SYNC whenever 2^30 us passed since the last, so
 * two consecutive records are always less than 2^31 us apart.
 */

#define TV_MAGIC            "PRTV"
#define TV_FORMAT_VERSION   1
#define TV_HEADER_SIZE      32
#define TV_RECORD_SIZE      8
#define TV_TIMER_HZ         1000000

/* Task events; arg as noted */
#define TV_REC_CREATE       0x01  /* arg = priority */
#define TV_REC_SWITCH_IN    0x02  /* arg = priority */
#define TV_REC_SWITCH_OUT   0x03  /* arg = status | reason << 4 */
#define TV_REC_STATE        0x04  /* arg = status | reason << 4 */
#define TV_REC_FREE         0x05  /* arg = 0 */
/* Meta records */
#define TV_REC_NAME         0x10
#define TV_REC_SYNC         0x11
#define TV_REC_DROP         0x12
#define TV_REC_MARK         0x13  /* arg = TV_MARK_* */

#define TV_MARK_START       1
#define TV_MARK_STOP        2
#define TV_MARK_FLUSH       3

#define TV_NAME_FLAG_TRACER 0x80
#define TV_NAME_MAX         32

#define TV_HEADER_FLAG_CONTINUATION 0x0001

/* RAM ring buffer size in bytes (multiple of 8) */
#ifndef TRACEVIEWER_RING_SIZE
#define TRACEVIEWER_RING_SIZE 8192
#endif

/* Number of tasks that can have an id at the same time */
#ifndef TRACEVIEWER_MAX_TASKS
#define TRACEVIEWER_MAX_TASKS 32
#endif

/* 1: recording starts with the VM. 0: it starts at TraceViewer.start, and no
   buffer is allocated before that */
#ifndef TRACEVIEWER_AUTO_START
#define TRACEVIEWER_AUTO_START 1
#endif

/*
 * Port layer (ports/<platform>/traceviewer.c)
 *
 * Monotonic microsecond clock. Called from the VM thread only, possibly
 * with the scheduler IRQ excluded: must be cheap and must not block.
 */
uint64_t traceviewer_hal_now_us(void);

#ifdef __cplusplus
}
#endif

#endif /* PICORUBY_TRACEVIEWER_H */
