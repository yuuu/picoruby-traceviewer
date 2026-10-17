#include "hardware/timer.h"

#include "../../include/traceviewer.h"

uint64_t
traceviewer_hal_now_us(void)
{
  /* The 64-bit microsecond timer (RP2040 and RP2350) */
  return time_us_64();
}
