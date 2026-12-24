#pragma once
// 受信の late command の後，開始時刻t0からalignSizeサンプルの倍数の時刻に始め直すための時刻の計算と状態．
// MultiUSRP と UHD_RFNoC の default 受信で共有する．装置ごとに違うのは，今の時刻，刻みのレート，出力のレートの取り方だけ．
// 成功の記録はここでは行わない．D側が，同じ試行で全ストリーマーの最初のサンプルが揃ったときに1件記録する．
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <iostream>
#include <stdexcept>
#include <vector>
#include <uhd/stream.hpp>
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

// D側の device.CaptureTime と同じ配置．装置に録った結果の時刻（刻み）．tps（1サンプルあたりの刻み）が0なら時刻は使えない
struct CaptureTime
{
    double tickRate;
    int64_t originTick;
    int64_t firstTick;
    uint32_t tps;
};

// 名目の位置との差 d（刻み）を抜けのサンプル数にする．±半サンプル以内は0（間引き後の格子に乗らない再開の分）．負は時刻が後ろへ飛んだ．tps は1以上
extern "C" int64_t ezsdrGapSamples(int64_t d, int64_t tps) noexcept
{
    // 符号なしで計算する（d が INT64_MIN や INT64_MAX でも溢れない）
    const uint64_t a = d < 0 ? 0 - static_cast<uint64_t>(d) : static_cast<uint64_t>(d), t = static_cast<uint64_t>(tps);
    const uint64_t n = a / t + (a % t > t / 2);
    return static_cast<int64_t>(d < 0 ? 0 - n : n);
}

// ezsdrGapSamples の自己試験（D の unittest が呼ぶ）．成功なら1
extern "C" int ezsdrTestGapSamples() noexcept
{
    for(int64_t tps = 1; tps <= 21; ++tps) {
        for(int64_t d = -5 * tps; d <= 5 * tps; ++d) {
            const int64_t n = ezsdrGapSamples(d, tps);
            if(2 * std::llabs(d - n * tps) > tps) return 0;            // 残りは半サンプル以内
            if(2 * std::llabs(d) <= tps && n != 0) return 0;           // 半サンプル以内の差は抜けにしない
            if(n != -ezsdrGapSamples(-d, tps)) return 0;
        }
    }
    if(ezsdrGapSamples(INT64_MAX, 20) != INT64_MAX / 20) return 0;
    if(ezsdrGapSamples(INT64_MIN, 1) != INT64_MIN) return 0;
    return ezsdrGapSamples(20'000'000'000LL, 20) == 1'000'000'000LL;
}

namespace ezsdr
{

// ストリーマのマザーボードの今の時刻の最大．skewがあれば，最大と最小の差を入れる．
// time source が internal のマザーボードどうしは時刻が0〜1秒ずれるので，遅刻の判定と予約は，最も進んだ時刻で行う．mboardsは空でないこと
template<class MBoards, class TimeNow>
uhd::time_spec_t latestTime(MBoards const& mboards, TimeNow timeNow, double* skew = nullptr)
{
    uhd::time_spec_t lo = timeNow(mboards.front()), hi = lo;
    for(size_t i = 1; i < mboards.size(); ++i) {
        const uhd::time_spec_t t = timeNow(mboards[i]);
        if(t > hi) hi = t;
        if(t < lo) lo = t;
    }
    if(skew) *skew = (hi - lo).get_real_secs();
    return hi;
}

// UHDの複数チャネルの受信ストリーマーは，前に受け取ったパケットの時刻を停止と開始をまたいで覚えている．
// 装置の時刻が戻った後（時刻合わせ）は，開始後の最初のパケットが捨てられ，受信が格子からずれる（#46）．
// そのときだけ，時刻つきの開始の前に短い有限長の受信をして読み捨て，覚えている時刻を新しい時刻にしておく
struct RxPrimer
{
    uhd::time_spec_t last{0.0};     // 最後に受け取ったサンプル列の時刻と長さ
    size_t lastSamps = 0;

    void onRecv(uhd::rx_metadata_t const& md, size_t num)
    {
        if(num > 0 && md.has_time_spec) { last = md.time_spec; lastSamps = num; }
    }

    // t0は利用者の開始時刻．timeNowとoutRateは装置への照会．失敗しても開始は失敗させない
    template<class TimeNow, class OutRate>
    void prime(uhd::rx_streamer& streamer, uhd::time_spec_t t0, TimeNow timeNow, OutRate outRate, size_t elemSize, double const* skew = nullptr)
    {
        // 読み捨ての命令の時刻までの余裕，受け取りの余裕，打ち切りにかける上限，本番の命令を出す余裕（秒）
        constexpr double lead = 0.03, slack = 0.02, abortLimit = 0.02, margin = 0.01;
        // recvの時間切れはパケットを待つごとに適用されるので，短く区切って期限を超えにくくする
        constexpr double slice = 0.01;
        using clock = std::chrono::steady_clock;

        const size_t channels = streamer.get_num_channels();
        if(channels < 2 || lastSamps == 0) return;

        bool issued = false, ended = false;
        std::vector<uint8_t> buf;
        std::vector<void*> ptrs(channels);
        uhd::rx_metadata_t md;
        size_t spp = 0;
        try {
            const double rate = outRate();
            spp = streamer.get_max_num_samps();
            if(!(rate > 0) || spp == 0) return;
            buf.resize(channels * spp * elemSize);
            for(size_t i = 0; i < channels; ++i)
                ptrs[i] = buf.data() + i * spp * elemSize;

            const uhd::time_spec_t now = timeNow();     // マザーボードをまたぐときは最も進んだ時刻．*skewは遅れたマザーボードとの差
            // UHDが捨てるのは，前のパケットの時刻が開始時刻より後のときだけ
            if(!(last + uhd::time_spec_t(lastSamps / rate) > t0)) return;

            uhd::stream_cmd_t cmd(uhd::stream_cmd_t::STREAM_MODE_NUM_SAMPS_AND_DONE);
            cmd.num_samps = (channels + 1) * spp;   // 整列でチャネルごとに1パケットまで捨てられるので，チャネル数より多く
            cmd.stream_now = false;
            cmd.time_spec = now + uhd::time_spec_t(lead);
            const double wait = lead + (skew ? *skew : 0.0) + cmd.num_samps / rate + slack;
            const double need = wait + slice + abortLimit + slice + margin;
            if((t0 - now).get_real_secs() < need) {     // 読み捨てで開始を遅刻させない
                std::cout << "[rx_grid] priming read skipped: the start time is less than " << need << " s ahead (the first packet may be dropped)" << std::endl;
                return;
            }

            const auto deadline = clock::now() + std::chrono::duration<double>(wait);
            issued = true;
            streamer.issue_stream_cmd(cmd);
            for(double left = wait; left > 0; left = std::chrono::duration<double>(deadline - clock::now()).count()) {
                onRecv(md, streamer.recv(ptrs, spp, md, std::min(left, slice), true));
                if(md.error_code == uhd::rx_metadata_t::ERROR_CODE_TIMEOUT) continue;
                if(md.error_code != uhd::rx_metadata_t::ERROR_CODE_NONE) break;
                if(md.end_of_burst && !md.more_fragments) { ended = true; break; }
            }
            std::cout << "[rx_grid] priming read before the timed start (device time went backwards), "
                      << (ended ? "ended by end of burst" : "aborted: ") << (ended ? "" : md.strerror().c_str()) << std::endl;
        } catch(std::exception const& e) { std::cout << "[rx_grid] priming read failed: " << e.what() << std::endl; }
        catch(...) { std::cout << "[rx_grid] priming read failed: unknown exception" << std::endl; }

        if(!issued || ended) return;
        // 残りが本番の受信に混ざらないように，止めて捨てる
        try {
            streamer.issue_stream_cmd(uhd::stream_cmd_t(uhd::stream_cmd_t::STREAM_MODE_STOP_CONTINUOUS));
            const auto deadline = clock::now() + std::chrono::duration<double>(abortLimit);
            do {
                streamer.recv(ptrs, spp, md, slice, true);
            } while(md.error_code != uhd::rx_metadata_t::ERROR_CODE_TIMEOUT && clock::now() < deadline);
        } catch(std::exception const& e) { std::cout << "[rx_grid] cannot stop the priming read: " << e.what() << std::endl; }
        catch(...) { std::cout << "[rx_grid] cannot stop the priming read: unknown exception" << std::endl; }
    }
};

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
