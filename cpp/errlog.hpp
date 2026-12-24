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
// 装置の時刻 [ns] を付ける記録（送信の通知）．devNs が INT64_MIN なら時刻なし
extern "C" void ezsdrReportErrorAt(uint32_t type, char const* source, char const* msg, int64_t devNs) noexcept;
// このスレッドの命令の印を入れ替えて前の印を返す（source/errlog.d）
extern "C" void* ezsdrSetReportMark(void* mark) noexcept;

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
    TX_STOPPED_ON_DISCONNECT = 13,
};

// 送信の通知を読む間は，命令の印を外す（通知の記録は，命令の応答に載せない）
struct UnmarkedReports {
    void* prev = ezsdrSetReportMark(nullptr);
    UnmarkedReports() = default;
    UnmarkedReports(UnmarkedReports const&) = delete;
    ~UnmarkedReports() { ezsdrSetReportMark(prev); }
};

// このスレッドの今の命令の印．std::async の作業へ渡して，作業の中の記録にも同じ印を付ける
inline void* currentReportMark() noexcept
{
    void* m = ezsdrSetReportMark(nullptr);
    ezsdrSetReportMark(m);
    return m;
}

// 生きている間，このスレッドの記録に mark を付ける
struct ReportMarkScope {
    void* prev;
    explicit ReportMarkScope(void* mark) : prev(ezsdrSetReportMark(mark)) {}
    ReportMarkScope(ReportMarkScope const&) = delete;
    ~ReportMarkScope() { ezsdrSetReportMark(prev); }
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

// 装置を開く・ストリーマーを作る関数（setupDevice，getTxStreamer など）の失敗の理由．
// それらの関数は失敗のとき null のハンドラを返し，理由はここに置く．D は ezsdrLastSetupError（sources.cpp）で読む．
// 設定の処理は main スレッドだけで走る（source/app.d の mainImpl）ので，ロックしない．
inline std::string& setupErrorStorage() { static std::string s; return s; }

// 例外を止めた入口から呼ぶ．どれも例外を出さない
inline void setSetupError(char const* msg) noexcept
{
    try { setupErrorStorage() = msg; } catch(...) {}
}

// 例外を止める入口で使う: try { return impl(...); } catch(...) { ezsdr::setSetupErrorFromCurrent(); } return {nullptr};
inline void setSetupErrorFromCurrent() noexcept
{
    try { throw; }
    catch(std::exception const& e) { setSetupError(e.what()); }
    catch(...) { setSetupError("unknown C++ exception"); }
}

template<class... A> std::string cat(A const&... a)
{
    std::ostringstream os;
    (os << ... << a);
    return os.str();
}
}
