#include "esp_timer.h"

#include "../../include/traceviewer.h"

uint64_t
traceviewer_hal_now_us(void)
{
  /* Microseconds since boot, 64-bit, safe from any task context */
  return (uint64_t)esp_timer_get_time();
}
