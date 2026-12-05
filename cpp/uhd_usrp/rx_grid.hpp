#pragma once
// 受信の late command の後，開始時刻t0からalignSizeサンプルの倍数の時刻に始め直すための時刻の計算と状態．
// MultiUSRP と UHD_RFNoC の default 受信で共有する．装置ごとに違うのは，今の時刻，刻みのレート，出力のレートの取り方だけ．
// 成功の記録はここでは行わない．D側が，同じ試行で全ストリーマーの最初のサンプルが揃ったときに1件記録する．
#include <cmath>
#include <cstdint>
#include <iostream>
#include <stdexcept>
#include <uhd/types/metadata.hpp>
#include <uhd/types/time_spec.hpp>

// D側の device.GridStart と同じ配置（extern(C++) struct）．ポインタでだけ渡す
struct GridStart
{
    int64_t actualTick;     // 最初のサンプルの刻み（hasActualが偽なら不明）
    int64_t reservedTick;
    uint64_t k;
    double t0;
    double t1;
    uint32_t attempt;
    bool hasActual;
};

namespace ezsdr
{

struct RxGrid
{
    uhd::time_spec_t origin{0.0};   // t0．時刻なしの開始では0
    uhd::time_spec_t reserved{0.0}; // 今の予約の時刻（開始ではt0，予約し直しではt1）
    bool pending = false;           // 時刻つきの開始を出して，まだ1サンプルも受け取っていない
    int restarts = 0;               // 予約し直した回数（利用者の開始で0に戻る．stopでは戻さない）
    int64_t k = 0;
    double tick = 0;                // 刻みのレート．0なら不明
    int64_t reservedTicks = 0;
    bool firstValid = false;        // 最初のサンプルを受け取り，D側がまだ読んでいない
    bool firstHasTime = false;
    int64_t firstTick = 0;

    void onStart(bool streamNow, uhd::time_spec_t t0, double tickRate)
    {
        origin = streamNow ? uhd::time_spec_t(0.0) : t0;
        reserved = origin;
        pending = !streamNow;
        restarts = 0;
        k = 0;
        firstValid = false;
        tick = tickRate;
        reservedTicks = tick > 0 ? origin.to_ticks(tick) : 0;
    }

    void onStop() { pending = false; firstValid = false; }

    // 刻みのレートと出力のレートの比が整数のときだけ，格子の間隔（刻み）を返す．整数でなければfalse
    static bool period(double tickRate, double outRate, uint64_t align, int64_t& stepTicks)
    {
        if(!(tickRate > 0) || !(outRate > 0) || align == 0) return false;
        const double r = tickRate / outRate;
        const int64_t ratio = std::llround(r);
        if(ratio <= 0 || std::fabs(r - ratio) > 1e-6 * r) return false;
        stepTicks = static_cast<int64_t>(align) * ratio;
        return true;
    }

    // t0 + k×alignSizeの時刻が，nowからmarginSec秒以上先になる最小のk．求められなければUINT64_MAX
    uint64_t nextIndex(uhd::time_spec_t now, double tickRate, double outRate, uint64_t align, double marginSec) const
    {
        int64_t st;
        if(!period(tickRate, outRate, align, st)) return UINT64_MAX;
        const int64_t earliest = (now + uhd::time_spec_t(marginSec)).to_ticks(tickRate);
        const int64_t org = origin.to_ticks(tickRate);
        return earliest <= org ? 0 : static_cast<uint64_t>((earliest - org + st - 1) / st);
    }

    // 予約する時刻を返し，状態を「開始を待っている」にする．毎回t0から計算するので，丸めは積もらない．格子の間隔が求められなければ例外
    uhd::time_spec_t onRestart(double tickRate, double outRate, uint64_t align, uint64_t kk)
    {
        int64_t st;
        if(!period(tickRate, outRate, align, st)) throw std::runtime_error("the tick rate is not an integer multiple of the sample rate");
        tick = tickRate;
        k = static_cast<int64_t>(kk);
        reservedTicks = origin.to_ticks(tickRate) + k * st;
        reserved = uhd::time_spec_t::from_ticks(reservedTicks, tickRate);
        pending = true;
        firstValid = false;
        ++restarts;
        std::cout << "[rx_grid] late command: re-arming the start at t1=" << reserved.get_real_secs()
                  << " s (t0 + " << k << " x " << align << " samples, tick " << reservedTicks << ", attempt " << restarts << ")" << std::endl;
        return reserved;
    }

    // この時刻に，今の予約に対するlateが起こりうるか．予約の時刻より前なら，前の開始の古い通知なので無視する
    bool lateIsCurrent(bool haveNow, uhd::time_spec_t now) const
    {
        if(!pending) return false;
        return !haveNow || now >= reserved;
    }

    // サンプルが届いたとき．最初のサンプルなら情報を残す（記録はD側）
    void onSamples(uhd::rx_metadata_t const& md)
    {
        if(!pending) return;
        pending = false;
        firstValid = true;
        firstHasTime = md.has_time_spec && tick > 0;
        firstTick = firstHasTime ? md.time_spec.to_ticks(tick) : 0;
        if(firstHasTime)
            std::cout << "[rx_grid] first sample at tick " << firstTick << ", reserved tick " << reservedTicks << std::endl;
    }

    bool takeFirst(GridStart& g)
    {
        if(!firstValid) return false;
        firstValid = false;
        g.actualTick = firstTick;
        g.hasActual = firstHasTime;
        g.reservedTick = reservedTicks;
        g.k = static_cast<uint64_t>(k);
        g.t0 = origin.get_real_secs();
        g.t1 = reserved.get_real_secs();
        g.attempt = static_cast<uint32_t>(restarts);
        return true;
    }
};

}
