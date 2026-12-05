#pragma once
#include <cstdint>

// Implemented in source/errlog.d. Never throws.
// May be called from any thread, including threads not created by D, but NOT from a signal handler
// (it takes a spinlock and could deadlock). A non-null pointer must point to a NUL-terminated string
// valid for the duration of the call.
extern "C" void ezsdrReportError(uint32_t type, char const* source, char const* msg) noexcept;

namespace ezsdr {
enum ErrType : uint32_t {
    COMMAND_REJECTED   = 1,
    DEVICE_EXCEPTION   = 2,
    TX_SIGNAL_REJECTED = 3,
    TX_SEND_FAILED     = 4,
    TX_UNDERFLOW       = 5,
    TX_SEQ_ERROR       = 6,
    TX_TIME_ERROR      = 7,
    RX_OVERFLOW        = 8,
    RX_LATE_COMMAND    = 9,
    RX_ERROR           = 10,
    CAPTURE_FAILED     = 11,
    DEVICE_ERROR       = 12,
};
}
