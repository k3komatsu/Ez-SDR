#pragma once
#include <chrono>
#include <cstdio>
#include <string>
#include <uhd/stream.hpp>
#include <uhd/types/metadata.hpp>
#include "errlog.hpp"

namespace ezsdr {

// default 送信の非同期の通知の event code から記録の種類と文面を決める（UHD 4.7〜4.11 の値）．
// 返り値は ErrType．0 は記録しないもの（BURST_ACK と EVENT_CODE_OK = 0．OK は 4.7 には名前が無い）
// 文面は固定．記録簿は同じ文面を件数にまとめる．送信 Replay（uhd_rfnoc.cpp の checkError）と同じ文面
inline uint32_t classifyTxAsyncEvent(int ev, char const*& msg) noexcept
{
    using E = uhd::async_metadata_t;
    if(ev == 0 || ev == E::EVENT_CODE_BURST_ACK) { msg = ""; return 0; }
    if(ev & (E::EVENT_CODE_UNDERFLOW | E::EVENT_CODE_UNDERFLOW_IN_PACKET)) {
        msg = "underflow (an internal send buffer has emptied)"; return TX_UNDERFLOW;
    }
    if(ev & (E::EVENT_CODE_SEQ_ERROR | E::EVENT_CODE_SEQ_ERROR_IN_BURST)) {
        msg = "sequence error (packet loss between host and device)"; return TX_SEQ_ERROR;
    }
    if(ev & E::EVENT_CODE_TIME_ERROR) {
        msg = "time error (a packet had a time that was late)"; return TX_TIME_ERROR;
    }
    msg = "unexpected asynchronous transmit event"; return DEVICE_ERROR;
}

// 通知の装置の時刻 [ns]．無ければ INT64_MIN
inline int64_t asyncDevNs(uhd::async_metadata_t const& md)
{
    return md.has_time_spec ? md.time_spec.to_ticks(1e9) : INT64_MIN;
}

// 通知を読む間隔の管理．ストリーマーごとに 1 つ持つ
struct TxAsyncPoller {
    std::chrono::steady_clock::time_point last{};
};

// 文面に MultiUSRP のチャネル番号を足す．buf は呼び出し側の配列（確保しない）
inline void formatTxAsyncMessage(char* buf, size_t n, char const* msg, size_t channel) noexcept
{
    std::snprintf(buf, n, "%s (channel %zu)", msg, channel);
}

// send と同じスレッドから，send のあとに呼ぶ．待たずに（timeout 0），溜まった通知を読む．
// 前に読んでから 10 ms たっていなければ読まない（force なら必ず読む．burst の終わり）．
// B2xx（MultiUSRP）は空のキューでも mutex と condition_variable を使うので，送信のたびには呼ばない．
// 確保もログの出力もしない（記録簿への書き込みだけ）．UHD が標準エラーに出す U などはそのまま．
// perDevice: 通知の待ち行列を装置の全 TX ストリーマーが共有する装置（B2xx など RFNoC でない MultiUSRP）．
//   source は装置単位の名前にして，md.channel（装置の物理チャネル）を文面に入れる．
//   RFNoC（RFNoC の default ストリーマーと，RFNoC の装置の MultiUSRP）は，ストリーマーごとの待ち行列で
//   md.channel はストリーマーの中の番号なので，source はストリーマー名のままで，チャネル番号は付けない
// shortcut: 1 回に読むのは 1024 件まで，残りと最後に読んだあとの通知は次の読み取りまで記録されない
inline void drainTxAsync(uhd::tx_streamer& s, char const* source, TxAsyncPoller& poller,
                         bool force, bool perDevice) noexcept
{
    auto const now = std::chrono::steady_clock::now();
    if(!force && now - poller.last < std::chrono::milliseconds(10)) return;
    poller.last = now;
    UnmarkedReports const unmarked;    // 読み取りの例外の記録も，命令に数えない
    try {
        uhd::async_metadata_t md;
        for(int n = 0; n < 1024 && s.recv_async_msg(md, 0.0); ++n) {
            char const* msg;
            uint32_t type = classifyTxAsyncEvent(static_cast<int>(md.event_code), msg);
            if(!type) continue;
            if(perDevice) {
                char buf[128];
                formatTxAsyncMessage(buf, sizeof buf, msg, md.channel);
                ezsdrReportErrorAt(type, source, buf, asyncDevNs(md));
            } else {
                ezsdrReportErrorAt(type, source, msg, asyncDevNs(md));
            }
        }
    } catch(std::exception const& e) {
        reportException(source, "recv_async_msg", e.what());   // 例外の経路なので確保してよい
    } catch(...) {
        reportException(source, "recv_async_msg", "unknown exception");
    }
}

}

// D の unittest から種類と文面の対応を確かめるための入口（sources.cpp 1 つの翻訳単位に入るので定義は 1 つ）
extern "C" uint32_t ezsdrClassifyTxAsyncEvent(int ev, char const** msg) noexcept
{
    return ezsdr::classifyTxAsyncEvent(ev, *msg);
}

// 印を外している間の記録を D の unittest から確かめるための入口
extern "C" void ezsdrTestReportUnmarked(uint32_t type, char const* source, char const* msg) noexcept
{
    ezsdr::UnmarkedReports const unmarked;
    ezsdrReportError(type, source, msg);
}

extern "C" void ezsdrFormatTxAsyncMessage(char* buf, size_t n, char const* msg, size_t channel) noexcept
{
    ezsdr::formatTxAsyncMessage(buf, n, msg, channel);
}
