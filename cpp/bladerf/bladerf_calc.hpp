#pragma once
// bladeRF 2.0 micro の型（bladerf.cpp）の純粋な計算．libbladeRF にも UHD にも触れない（D の unittest が sources.cpp の extern "C" の入口から確かめる）
#include <algorithm>
#include <cmath>
#include <cstdint>

namespace ezsdr::bladerf {

// 装置の形式 SC16_Q11 は，I と Q を 12 bit の符号つき整数（−2048〜2047）で int16 に入れる

// ComplexFloat32 → Q11．±1.0 は ±2047．最も近い整数に丸め，範囲に飽和する．NaN は 0
inline int16_t f32ToQ11(float x)
{
    float v = x * 2047.0f;
    if(std::isnan(v)) return 0;
    if(v >= 2047.0f) return 2047;
    if(v <= -2048.0f) return -2048;
    return static_cast<int16_t>(std::lround(v));
}

inline float q11ToF32(int16_t q) { return static_cast<float>(q) / 2048.0f; }

// ComplexInt16（満尺 32767）→ Q11．下位 4 bit を捨てる（算術右シフト）
inline int16_t i16ToQ11(int16_t x) { return static_cast<int16_t>(x >> 4); }

// Q11 → ComplexInt16．下位 12 bit だけを符号つきで読んで 4 bit 左へ（上位の余りの bit は無視する）
inline int16_t q11ToI16(int16_t q) { return static_cast<int16_t>(static_cast<uint16_t>(q) << 4); }

// ナノ秒 → 刻み（サンプル）．最も近い刻みに丸める．128 bit で計算するので 2^64 ns でも桁あふれしない
inline uint64_t nsToTicks(uint64_t ns, uint32_t rate)
{
    return static_cast<uint64_t>((static_cast<unsigned __int128>(ns) * rate + 500000000u) / 1000000000u);
}

// 同期バッファー 1 つのサンプル数：rate × 4 ms 以上の最小の 2 のべき乗を 4096〜65536 に収める．
// 4096 以上の 2 のべき乗は，旧い形（4096 バイトの倍数）にも新しい形（8192 バイトの倍数）にも合う
inline unsigned bufferSamples(uint32_t rate)
{
    const uint64_t need = (static_cast<uint64_t>(rate) * 4 + 999) / 1000;
    unsigned n = 4096;
    while(n < need && n < 65536) n <<= 1;
    return n;
}

// 時刻の原点．起動後，または set_time_unknown_pps_to_zero の後に，最初に届いた時刻つきの開始の時点の装置の刻みにする
struct TimeOrigin
{
    bool decided = false;
    uint64_t tick = 0;

    uint64_t decide(uint64_t nowTick)   // 時刻つきの開始から呼ぶ．時刻なしの開始は呼ばない
    {
        if(!decided) { decided = true; tick = nowTick; }
        return tick;
    }
    void reset() { decided = false; }
};

// 格子 t0 + k×align の，今 + 余裕 以上になる最小の k．刻みはどれも原点からの数．align が 0 なら求められず UINT64_MAX
inline uint64_t nextGridIndex(int64_t now, int64_t t0, uint64_t align, int64_t margin)
{
    if(align == 0) return UINT64_MAX;
    const int64_t earliest = now + margin;
    if(earliest <= t0) return 0;
    return (static_cast<uint64_t>(earliest - t0) + align - 1) / align;
}

enum class GainCheck { ok, notWhole, outOfRange };

// 利得（整数 [dB]）の範囲．libbladeRF の bladerf_range（最小・最大と倍率。bladeRF 2.0 の送信は −23750〜66000 に 0.001）から，
// 整数で指せる範囲 [lo, hi] を求めて，値を判定する．lo，hi は範囲の文面に使う
inline GainCheck checkGain(double v, int64_t rmin, int64_t rmax, double scale, int& lo, int& hi)
{
    lo = static_cast<int>(std::ceil(static_cast<double>(rmin) * scale - 1e-6));
    hi = static_cast<int>(std::floor(static_cast<double>(rmax) * scale + 1e-6));
    if(!std::isfinite(v) || v != std::floor(v)) return GainCheck::notWhole;
    return (v < lo || v > hi) ? GainCheck::outOfRange : GainCheck::ok;
}

// 時刻つきの受信の開始が，開始命令を処理した時点の装置の時刻より過去か（等しいときは過去としない：最初の命令の onTime(0) が原点と同じ刻みになるため）．
// 過去なら，未読のバッファーにその刻みが残っていても読まず，late command として扱う
inline bool timedStartIsPast(uint64_t target, uint64_t now) { return target < now; }

}
