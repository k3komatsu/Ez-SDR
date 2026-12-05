#pragma once
#include <cstdint>
#include <iostream>
#include <sstream>
#include <string>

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

// Helpers for the C++ device code. None of them throws except cat().
// エラー記録簿（source/errlog.d）への記録．どれも例外を出さない
// 同じ文をログにも出す．記録のメッセージにはログの接頭辞を含めない
inline void reportFailure(uint32_t type, std::string const& source, char const* prefix, std::string const& msg) noexcept
{
    try { std::cout << prefix << msg << std::endl; } catch(...) {}
    ezsdrReportError(type, source.c_str(), msg.c_str());
}

// 例外を止めた入口から呼ぶ（ログは呼び出し側が出す）
inline void reportException(std::string const& source, char const* what, char const* detail, uint32_t type = ezsdr::DEVICE_EXCEPTION) noexcept
{
    try {
        std::string msg = std::string(what) + " failed: " + detail;
        ezsdrReportError(type, source.c_str(), msg.c_str());
    } catch(...) {}
}

template<class... A> std::string cat(A const&... a)
{
    std::ostringstream os;
    (os << ... << a);
    return os.str();
}
}
