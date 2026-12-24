#include <cstdio>
#include <atomic>
#include <thread>
#include <chrono>
#include "errlog.hpp"
#include "asynctaskpool.hpp"
#include "uhd_usrp/param_value.hpp"
#include "uhd_usrp/multiusrp.cpp"
#include "uhd_usrp/uhd_rfnoc.cpp"
#include "bladerf/bladerf.cpp"

// 直前の setup 系の失敗の理由．次の失敗まで有効な NUL 終端の文字列．D は直ちに複製する．main スレッドだけが呼ぶ（cpp/errlog.hpp）
extern "C" char const* ezsdrLastSetupError() noexcept
{
    return ezsdr::setupErrorStorage().c_str();
}

// D の unittest が AsyncTaskPool::waitAll（asynctaskpool.hpp）を確かめるための入口．UHD には触れない．
// 50 ms 寝てから旗を立てるタスクを登録し，waitAll の直後に旗が立っていて，監視リストが空なら 1
extern "C" int ezsdrTestAsyncTaskPoolWaitAll() noexcept
{
    try {
        AsyncTaskPool pool;
        std::atomic<bool> flag{false};
        pool.enqueue([&flag](){ std::this_thread::sleep_for(std::chrono::milliseconds(50)); flag = true; });
        pool.waitAll();
        return (flag && pool.size() == 0) ? 1 : 0;
    }
    catch(...) { return 0; }
}

// D の unittest が，std::async の作業の記録に命令の印が付くこと（時刻合わせの作業と同じ形）を確かめるための入口．成功なら 1
extern "C" int ezsdrTestAsyncReportMark() noexcept
{
    try {
        AsyncTaskPool pool;
        pool.enqueue([mark = ezsdr::currentReportMark()](){
            ezsdr::ReportMarkScope scope(mark);
            ezsdrReportError(ezsdr::DEVICE_EXCEPTION, "test", "from std::async");
        });
        pool.waitAll();
        return 1;
    }
    catch(...) { return 0; }
}

// D の unittest が，マザーボードの時刻がずれた装置の受信の予約し直し（rx_grid.hpp の latestTime と RxGrid）を確かめるための入口．装置には触れない．
// マザーボード m の今の時刻は times[m] [s]．t0=1 s の受信を最大の時刻で予約し直し，格子の番号を返す（失敗は UINT64_MAX）．
// t1 は予約の時刻，skew は最大と最小の差．lateCurrent は，予約から lateAt 秒後に届いた late の通知が今の予約のものとみなされるか
extern "C" uint64_t ezsdrTestLatestTimeRearm(double const* times, uint64_t n, double margin, double* t1, double* skew,
                                             double lateAt, bool* lateCurrent) noexcept
{
    try {
        std::vector<size_t> mboards(n);
        for(size_t i = 0; i < n; ++i) mboards[i] = i;
        ezsdr::RxGrid grid;
        grid.onStart(false, uhd::time_spec_t(1.0), 200e6);
        auto latest = ezsdr::latestTime(mboards, [&](size_t m){ return uhd::time_spec_t(times[m]); }, skew);
        const uint64_t k = grid.nextIndex(latest, 200e6, 10e6, 1000, margin);
        *t1 = grid.onRestart(200e6, 10e6, 1000, k).get_real_secs();
        // マザーボードの時刻が lateAt 秒進んだあとに届いた late の通知が，今の予約のものとみなされるか
        *lateCurrent = grid.lateIsCurrent(true, ezsdr::latestTime(mboards, [&](size_t m){ return uhd::time_spec_t(times[m] + lateAt); }));
        return k;
    }
    catch(...) { return UINT64_MAX; }
}

// D の unittest が setParam の値の読み取り（param_value.hpp）を確かめるための入口．UHD には触れない．
// 成功なら 0（value と対象の数。対象の指定が無ければ 0）．断るなら 1 で，理由を err に NUL 終端で入れる．例外は出さない
extern "C" int ezsdrParseParamValue(char const* key, char const* json, uint64_t jsonLen, char const* targetField,
                                    double* value, uint64_t* ntargets, char* err, uint64_t errCap) noexcept
{
    try {
        auto pv = ezsdr::parseParamValue(key, std::string_view(json, jsonLen), targetField);
        *value = pv.value;
        *ntargets = pv.channels.size() + pv.names.size();
        return 0;
    }
    catch(std::exception const& e) {
        if(errCap > 0) std::snprintf(err, errCap, "%s", e.what());
    }
    catch(...) {
        if(errCap > 0) std::snprintf(err, errCap, "unknown exception");
    }
    return 1;
}

// D の unittest が bladeRF の純粋な計算（bladerf/bladerf_calc.hpp）を確かめるための入口．libbladeRF にも UHD にも触れない
extern "C" int16_t ezsdrBladeF32ToQ11(float x) noexcept { return ezsdr::bladerf::f32ToQ11(x); }
extern "C" float ezsdrBladeQ11ToF32(int16_t q) noexcept { return ezsdr::bladerf::q11ToF32(q); }
extern "C" int16_t ezsdrBladeI16ToQ11(int16_t x) noexcept { return ezsdr::bladerf::i16ToQ11(x); }
extern "C" int16_t ezsdrBladeQ11ToI16(int16_t q) noexcept { return ezsdr::bladerf::q11ToI16(q); }
extern "C" uint64_t ezsdrBladeNsToTicks(uint64_t ns, uint32_t rate) noexcept { return ezsdr::bladerf::nsToTicks(ns, rate); }
extern "C" uint32_t ezsdrBladeBufferSamples(uint32_t rate) noexcept { return ezsdr::bladerf::bufferSamples(rate); }
extern "C" uint64_t ezsdrBladeNextGridIndex(int64_t now, int64_t t0, uint64_t align, int64_t margin) noexcept { return ezsdr::bladerf::nextGridIndex(now, t0, align, margin); }
// 0：受ける，1：整数でない，2：範囲外．lo，hi は整数で指せる範囲
extern "C" int ezsdrBladeCheckGain(double v, int64_t rmin, int64_t rmax, double scale, int* lo, int* hi) noexcept
{
    return static_cast<int>(ezsdr::bladerf::checkGain(v, rmin, rmax, scale, *lo, *hi));
}
// 原点の状態（D 側は同じ配置の struct）
extern "C" uint64_t ezsdrBladeOriginDecide(ezsdr::bladerf::TimeOrigin* o, uint64_t nowTick) noexcept { return o->decide(nowTick); }
extern "C" void ezsdrBladeOriginReset(ezsdr::bladerf::TimeOrigin* o) noexcept { o->reset(); }
extern "C" bool ezsdrBladeTimedStartIsPast(uint64_t target, uint64_t now) noexcept { return ezsdr::bladerf::timedStartIsPast(target, now); }
extern "C" uint64_t ezsdrBladeTxStartTick(bool timed, uint64_t requested, uint64_t now, uint64_t libTick, uint64_t margin, uint64_t ahead, bool* late) noexcept
{
    auto r = ezsdr::bladerf::txStartTick(timed, requested, now, libTick, margin, ahead);
    *late = r.late;
    return r.tick;
}
extern "C" uint64_t ezsdrBladeLibTickAfterFailure(uint64_t libTick, uint64_t swTick, uint64_t n) noexcept { return ezsdr::bladerf::libTickAfterFailure(libTick, swTick, n); }
extern "C" uint64_t ezsdrBladeDrainTarget(uint64_t sw, uint64_t skew, uint64_t hwNow, uint64_t bufTotal, uint64_t fifo) noexcept { return ezsdr::bladerf::drainTarget(sw, skew, hwNow, bufTotal, fifo); }
extern "C" bool ezsdrBladeUnderrunCheck(ezsdr::bladerf::UnderrunDetector* u, uint64_t hw, uint64_t sw) noexcept { return u->check(hw, sw); }
extern "C" void ezsdrBladeUnderrunReset(ezsdr::bladerf::UnderrunDetector* u) noexcept { u->reset(); }
