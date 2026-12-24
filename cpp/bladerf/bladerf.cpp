// bladeRF 2.0 micro（libbladeRF 2.6.0）のブリッジ．D（source/device/bladerf.d）から呼ばれる．multiusrp.cpp と同じく，D へ例外を出さない
// 起動・setParam・getParam・受信（段階 B1）と送信（段階 B2）．受信側は開いている間ずっと有効．送信側は最初の開始で有効にし，装置を閉じるまで無効にしない（停止は利得を下限にする）
#include <libbladeRF.h>
#include <nlohmann/json.hpp>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <format>
#include <iostream>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>
#include "addinfo.hpp"
#include "../string.hpp"
#include "../ezsdr_enums.hpp"
#include "../errlog.hpp"
#include "../uhd_usrp/param_value.hpp"
#include "../uhd_usrp/rx_grid.hpp"      // GridStart（D の device.GridStart と同じ配置）だけを使う
#include "bladerf_calc.hpp"


namespace bladerf_dev
{

using ezsdr::reportException;
using ezsdr::reportFailure;
namespace calc = ezsdr::bladerf;

constexpr bladerf_channel RX0 = BLADERF_CHANNEL_RX(0);
constexpr bladerf_channel TX0 = BLADERF_CHANNEL_TX(0);

// 同期ストリームの固定の決まり（設計 §5.3。数字は実機で見直す）
constexpr unsigned NUM_BUFFERS = 32;
constexpr unsigned NUM_TRANSFERS = 16;
constexpr unsigned STREAM_TIMEOUT_MS = 1000;
constexpr double RATE_MIN = 520834, RATE_MAX = 61440000;    // 通常の動作で通るレート（bladerf_get_sample_rate_range は oversample まで返すので使わない）
constexpr double BW_MIN = 200000, BW_MAX = 56000000;
// FPGA の TX サンプル FIFO の深さ（サンプル）．hdl/fpga/platforms/bladerf-micro/vhdl/bladerf_p.vhd:171（TX_FIFO_LENGTH．v0.16.0 のソース）．
// underrun のあとの停止は，古い波形がここに残りうるので，この分も再生し終わるまで待つ
constexpr uint64_t TX_FIFO_SAMPLES = 8192;
// FX3 の DMA バッファー（8 KiB × 11 個 = 90112 バイト = 22528 サンプル．fx3_firmware/src/rf.c:262,293-294）．ホストから来たデータはここも通る（推測を含む保守的な値）
constexpr uint64_t FX3_DMA_SAMPLES = 22528;
constexpr double RATE_WARN = 40e6;                          // 受信を常時有効にするので，これを超えるレートは保証しない

// libbladeRF の呼び出しの失敗．setup では起動の失敗，実行時には DEVICE_ERROR になる
struct DeviceCallError : std::runtime_error { using std::runtime_error::runtime_error; };

static std::string callError(char const* fn, int rc)
{
    return std::format("{} failed: {} ({})", fn, bladerf_strerror(rc), rc);
}

static void check(int rc, char const* fn)
{
    if(rc != 0) throw DeviceCallError(callError(fn, rc));
}

enum class Phase { idle, first, running };

struct Device;

// 送信．sync_tx は向きごとの同期のロック（上流の sync.c の s->lock）だけを取り，装置のロック（dev->lock）も ioMtx も取らない．
// 開始・停止・時刻の取得（制御系）は ioMtx の下．送信のスレッドは一つ（ストリーマーごとに一つのコントローラ）
struct TxStreamer
{
    std::string name;
    Device* dev = nullptr;
    std::vector<int16_t> work;      // 装置の形（I，Q の int16）の 1 バッファー分

    bool active = false;            // 開始（sync_config と enable_module と開始の刻みの決定）が成功している
    bool timed = false;             // 今の開始が時刻つき
    bool broken = false;            // sync_tx が失敗した．上流の部分成功と in_burst の状態が分からないので，停止して開始し直すまで送らない
    bool startPending = false;      // 次の sync_tx に BURST_START と開始の刻みを付ける
    bool inBurst = false;
    bool underran = false;          // この送信の間に underrun を検出した（停止で古い波形を排出する）
    uint64_t startTick = 0;
    uint64_t swTick = 0;            // 次に書くサンプルの刻み（上流の curr_timestamp と同じ）
    uint64_t libTick = 0;           // 上流の curr_timestamp の上限．上流は sync_config をやり直しても戻さず，これより小さい時刻の BURST_START を TIME_PAST で断る
    calc::UnderrunDetector underrun;
    std::chrono::steady_clock::time_point lastCheck;
};

struct RxStreamer
{
    std::string name;
    Device* dev = nullptr;
    std::vector<int16_t> work;      // 装置の形（I，Q の int16）の 1 バッファー分

    Phase phase = Phase::idle;
    bool timed = false;             // 今の開始が時刻つき
    uint64_t target = 0;            // 最初の読みの目標（装置の刻み）
    int64_t t0 = 0;                 // 開始の時刻（原点からの刻み）．時刻なしは 0
    int64_t reserved = 0;           // 今の予約（原点からの刻み）
    bool pending = false;           // 時刻つきの開始を出して，まだ最初のサンプルを受け取っていない
    int restarts = 0;
    int64_t k = 0;
    bool firstValid = false;
    int64_t firstTick = 0;
    bool latePending = false;       // 時刻つきの開始が，命令を処理した時点の装置の時刻より過去だった（最初の読みで late にする）
    bool haveLast = false;          // 前の読みの刻みと数が分かっている
    uint64_t lastTs = 0, lastCount = 0;
    bool hasTime = false;           // 開始の時点で原点が決まっていた（受信結果に時刻が付く）
    uint64_t originTick = 0;
    int64_t readTick = 0;           // 直前の読みの先頭の刻み（原点から）
};

struct Device
{
    std::string name;
    nlohmann::json config;
    bladerf* dev = nullptr;
    uint32_t rate = 0;
    bool hasTx = false, hasRx = false;  // 設定に tx-freq，rx-freq がある．受信側は，無くても内部で常に有効にする
    bool f32 = true;                    // srvfmt が ComplexFloat32（偽なら ComplexInt16）
    unsigned bufSamples = 0;
    bool rxEnabled = false;
    std::mutex ioMtx;                   // 装置への制御の呼び出し（時刻・周波数・利得・範囲の照会と設定）を直列化する．FPGA 調停では同じ USB の要求と応答を共有するため．送信の開始・停止（sync_config，enable_module，利得）もここ．sync_rx・sync_tx は取らない（上流が向きごとの同期のロックで排他する）
    std::mutex mtx;                     // 時刻の原点を守る（setParam は TCP のスレッド，開始と受信はコントローラのスレッド）
    calc::TimeOrigin origin;
    bool txEnabled = false;             // TX を一度でも有効にした（停止では無効にしない．送信中かどうかは TxStreamer::active）
    bladerf_gain txGain = 0;            // 利用者が指定した tx-gain（停止中の装置の利得は下限なので，こちらが正）．ioMtx で守る
    bool txLive = false;                // 装置の TX の利得が txGain になっている（開始の成功から停止まで）．ioMtx で守る
    std::unique_ptr<RxStreamer> rx;
    std::unique_ptr<TxStreamer> tx;

    Device() = default;
    Device(Device const&) = delete;
    ~Device()
    {
        if(!dev) return;
        if(txEnabled) bladerf_enable_module(dev, TX0, false);
        if(rxEnabled) bladerf_enable_module(dev, RX0, false);
        bladerf_close(dev);
    }
};

struct DeviceHandler { Device* dev; };
struct RxStreamerHandler { RxStreamer* streamer; };
struct TxStreamerHandler { TxStreamer* streamer; };


// 装置の刻み．RX と TX は別のカウンタ（同じクロックで動くので一致するはず．設計 §3.2）．時刻の原点は RX のカウンタで決める
static uint64_t deviceTick(Device& d, bladerf_direction dir = BLADERF_RX)
{
    std::lock_guard<std::mutex> io(d.ioMtx);
    bladerf_timestamp t = 0;
    check(bladerf_get_timestamp(d.dev, dir, &t), dir == BLADERF_RX ? "bladerf_get_timestamp(RX)" : "bladerf_get_timestamp(TX)");
    return t;
}

// 刻みを読む（失敗しても投げない．underrun の検査と停止の待ちに使う）
static bool tryTick(Device& d, bladerf_direction dir, uint64_t& t)
{
    std::lock_guard<std::mutex> io(d.ioMtx);
    bladerf_timestamp v = 0;
    if(bladerf_get_timestamp(d.dev, dir, &v) != 0) return false;
    t = v;
    return true;
}

static int64_t msTicks(Device const& d, uint64_t ms) { return static_cast<int64_t>(calc::nsToTicks(ms * 1000000ull, d.rate)); }


// 設定のキーの誤りは ".<キー>: <理由>" で投げる（D が "devices.<名前>" の後ろにつなぐ）
static std::runtime_error keyError(std::string const& key, std::string const& why)
{
    return std::runtime_error(std::format(".{}: {}", key, why));
}

static double numberOf(nlohmann::json const& c, char const* key)
{
    auto const& v = c.at(key);
    if(!v.is_number()) throw keyError(key, "must be a number");
    return v.get<double>();
}

static std::string serialList()
{
    std::string s;
    bladerf_devinfo* list = nullptr;
    int n = bladerf_get_device_list(&list);
    for(int i = 0; i < n; ++i) s += (i ? ", " : "") + std::string(list[i].serial);
    if(n > 0) bladerf_free_device_list(list);
    return s.empty() ? "none" : s;
}

// serial（空なら全部）に前方一致する装置の数．libbladeRF は双方向の前方一致で，最初に開けたものを選ぶ
static int matchCount(std::string const& serial)
{
    bladerf_devinfo* list = nullptr;
    int n = bladerf_get_device_list(&list);
    int m = 0;
    for(int i = 0; i < n; ++i) {
        std::string_view s(list[i].serial);
        if(serial.empty() || s.starts_with(serial) || std::string_view(serial).starts_with(s)) ++m;
    }
    if(n > 0) bladerf_free_device_list(list);
    return m;
}

// 範囲の検査（周波数・帯域幅・レート）．外なら起動を断る
static void checkRange(std::string const& key, double v, double lo, double hi)
{
    if(!(v >= lo && v <= hi)) throw keyError(key, std::format("{} is out of range [{}, {}].", v, lo, hi));
}

// 向きごとの周波数・帯域幅・利得の設定（呼び出し側が ioMtx を持つ）．利得の範囲は周波数で決まるので，周波数の後に調べる．lowestGain なら利得は範囲の下限
static void configureChannel(Device& d, bool tx, double freq, double bw, double gain, bool lowestGain)
{
    bladerf_channel ch = tx ? TX0 : RX0;
    char const* dir = tx ? "TX" : "RX";
    std::string gkey = tx ? "tx-gain" : "rx-gain";
    auto fn = [&](char const* f) { return std::string(f) + "(" + dir + ")"; };

    check(bladerf_set_frequency(d.dev, ch, static_cast<bladerf_frequency>(std::llround(freq))), fn("bladerf_set_frequency").c_str());
    bladerf_bandwidth actual = 0;
    check(bladerf_set_bandwidth(d.dev, ch, static_cast<bladerf_bandwidth>(std::llround(bw)), &actual), fn("bladerf_set_bandwidth").c_str());

    bladerf_range const* r = nullptr;
    check(bladerf_get_gain_range(d.dev, ch, &r), fn("bladerf_get_gain_range").c_str());
    int lo, hi;
    if(lowestGain) {
        calc::checkGain(0, r->min, r->max, r->scale, lo, hi);
        gain = lo;
    } else {
        switch(calc::checkGain(gain, r->min, r->max, r->scale, lo, hi)) {
        case calc::GainCheck::ok: break;
        case calc::GainCheck::notWhole: throw keyError(gkey, std::format("{} must be a whole number.", gain));
        case calc::GainCheck::outOfRange: throw keyError(gkey, std::format("{} is out of range [{}, {}].", gain, lo, hi));
        }
    }
    if(!tx) check(bladerf_set_gain_mode(d.dev, ch, BLADERF_GAIN_MGC), "bladerf_set_gain_mode(RX)");
    check(bladerf_set_gain(d.dev, ch, static_cast<bladerf_gain>(gain)), fn("bladerf_set_gain").c_str());
}

// 停止中の送信の利得を下限にする（呼び出し側が ioMtx を持つ）．TX を無効にすると開き直すまで送れなくなるので，代わりにこうする
static void muteTx(Device& d)
{
    d.txLive = false;
    bladerf_range const* r = nullptr;
    check(bladerf_get_gain_range(d.dev, TX0, &r), "bladerf_get_gain_range(TX)");
    int lo, hi;
    calc::checkGain(0, r->min, r->max, r->scale, lo, hi);
    check(bladerf_set_gain(d.dev, TX0, lo), "bladerf_set_gain(TX)");
}

static DeviceHandler setupDeviceImpl(char const* name, char const* configJSON)
{
    nlohmann::json cfg = nlohmann::json::parse(configJSON);
    auto d = std::make_unique<Device>();    // 途中で例外が出たら，開いた装置も閉じる
    d->name = name;
    d->config = cfg;
    d->hasTx = cfg.contains("tx-freq");
    d->hasRx = cfg.contains("rx-freq");
    d->f32 = cfg.value("srvfmt", std::string(ezsdr::StreamerElementTypeString::ComplexFloat32)) != ezsdr::StreamerElementTypeString::ComplexInt16;

    // (1)(2) 装置を開く．serial が無いとき，二台以上つながっていたら断る（意図しない装置を使わない）
    std::string serial = cfg.value("serial", "");
    if(int m = matchCount(serial); m >= 2)
        throw std::runtime_error(serial.empty()
            ? std::format("{} bladeRF devices are connected; set \"serial\". Found: {}", m, serialList())
            : std::format("serial '{}' matches {} bladeRF devices; give a longer \"serial\". Found: {}", serial, m, serialList()));
    std::string ident = serial.empty() ? "" : "*:serial=" + serial;
    int rc = bladerf_open(&d->dev, ident.c_str());
    if(rc != 0) {
        d->dev = nullptr;
        throw std::runtime_error(std::format("cannot open bladeRF{}: {} ({}). Found: {}",
            serial.empty() ? "" : " (serial '" + serial + "')", bladerf_strerror(rc), rc, serialList()));
    }

    // (3)(4) bladeRF 2.0 micro だけ．FPGA が未設定なら断る（libbladeRF は FPGA が無くても open に成功する）
    std::string board = bladerf_get_board_name(d->dev);
    if(board != "bladerf2")
        throw std::runtime_error(std::format("board '{}' is not supported (bladeRF 2.0 micro only).", board));
    if(bladerf_is_fpga_configured(d->dev) != 1) {
        bladerf_fpga_size sz = BLADERF_FPGA_UNKNOWN;
        bladerf_get_fpga_size(d->dev, &sz);
        char const* file = sz == BLADERF_FPGA_A5 ? "hostedxA5.rbf" : sz == BLADERF_FPGA_A9 ? "hostedxA9.rbf" : "hostedxA4.rbf";
        throw std::runtime_error(std::format("the FPGA is not loaded. Put {} in the directory named by BLADERF_SEARCH_DIR (see docs/v3/bladerf.md), or flash it to the device.", file));
    }

    // (5) 素性の 1 行
    {
        bladerf_serial sn{};
        bladerf_get_serial_struct(d->dev, &sn);
        struct bladerf_version fw{}, fpga{}, lib{};
        bladerf_fw_version(d->dev, &fw);
        bladerf_fpga_version(d->dev, &fpga);
        bladerf_version(&lib);
        bladerf_fpga_size sz = BLADERF_FPGA_UNKNOWN;
        bladerf_get_fpga_size(d->dev, &sz);
        bladerf_fpga_source src = BLADERF_FPGA_SOURCE_UNKNOWN;
        bladerf_get_fpga_source(d->dev, &src);
        bool usb3 = bladerf_device_speed(d->dev) == BLADERF_DEVICE_SPEED_SUPER;
        std::cout << std::format("[bladerf] {}: serial {}, board {}, FPGA {} v{}.{}.{} (loaded from {}), firmware v{}.{}.{}, libbladeRF {}.{}.{}, USB {}",
            d->name, sn.serial, board,
            sz == BLADERF_FPGA_A4 ? "xA4" : sz == BLADERF_FPGA_A5 ? "xA5" : sz == BLADERF_FPGA_A9 ? "xA9" : "unknown",
            fpga.major, fpga.minor, fpga.patch, src == BLADERF_FPGA_SOURCE_HOST ? "host" : src == BLADERF_FPGA_SOURCE_FLASH ? "flash" : "unknown",
            fw.major, fw.minor, fw.patch, lib.major, lib.minor, lib.patch, usb3 ? "3" : "2") << std::endl;
        if(!usb3) std::cout << "[bladerf] WARNING: " << d->name << " is connected at USB 2.0; the sample rate is limited." << std::endl;
    }

    std::lock_guard<std::mutex> io(d->ioMtx);   // これ以降の装置への呼び出しは，受信スレッドが無い間もロックの下で行う

    // (6) 範囲の検査．何も設定する前に，一つでも外なら断る（利得だけは範囲が周波数で決まるので，周波数の設定の後）
    double rate = numberOf(cfg, "rate");
    checkRange("rate", rate, RATE_MIN, RATE_MAX);
    if(rate != std::floor(rate)) throw keyError("rate", "must be a whole number.");
    d->rate = static_cast<uint32_t>(rate);
    d->bufSamples = calc::bufferSamples(d->rate);
    if(rate > RATE_WARN)
        std::cout << "[bladerf] WARNING: " << d->name << ": rates above 40 MSPS are not guaranteed (the receive side always streams)." << std::endl;

    struct Dir { bool on; bool tx; char const* fkey; char const* gkey; char const* bkey; };
    for(Dir const& x: {Dir{d->hasTx, true, "tx-freq", "tx-gain", "tx-bw"}, Dir{d->hasRx, false, "rx-freq", "rx-gain", "rx-bw"}}) {
        if(!x.on) continue;
        bladerf_range const* r = nullptr;
        check(bladerf_get_frequency_range(d->dev, x.tx ? TX0 : RX0, &r), x.tx ? "bladerf_get_frequency_range(TX)" : "bladerf_get_frequency_range(RX)");
        checkRange(x.fkey, numberOf(cfg, x.fkey), static_cast<double>(r->min), static_cast<double>(r->max));
        if(!cfg.contains(x.gkey)) throw keyError(x.gkey, "required key is missing.");
        numberOf(cfg, x.gkey);
        if(cfg.contains(x.bkey)) checkRange(x.bkey, numberOf(cfg, x.bkey), BW_MIN, BW_MAX);
    }

    // (7) レート．返った値が頼んだ値と違えば断る（送受信で共通なので RX の 0 番に一度）
    bladerf_sample_rate actualRate = 0;
    check(bladerf_set_sample_rate(d->dev, RX0, d->rate, &actualRate), "bladerf_set_sample_rate");
    if(actualRate != d->rate) throw keyError("rate", std::format("asked for {}, the device set {}.", d->rate, actualRate));

    // (8) 向きごと．受信は，rx-freq が無くても常に有効にする（tx-freq，無ければ 70 MHz で，利得は最小．データは捨てる）
    double defBw = std::min<double>(d->rate, BW_MAX);
    if(d->hasTx) {
        configureChannel(*d, true, numberOf(cfg, "tx-freq"), cfg.contains("tx-bw") ? numberOf(cfg, "tx-bw") : defBw, numberOf(cfg, "tx-gain"), false);
        d->txGain = static_cast<bladerf_gain>(numberOf(cfg, "tx-gain"));
    }
    if(d->hasRx)
        configureChannel(*d, false, numberOf(cfg, "rx-freq"), cfg.contains("rx-bw") ? numberOf(cfg, "rx-bw") : defBw, numberOf(cfg, "rx-gain"), false);
    else
        configureChannel(*d, false, std::max(numberOf(cfg, "tx-freq"), 70e6), defBw, 0, true);

    // (9) 受信側を開いている間ずっと有効にする（時刻のカウンタを止めないため．設計 §2.4）．働き手を走らせるために 1 バッファー捨て読みする
    check(bladerf_sync_config(d->dev, BLADERF_RX_X1, BLADERF_FORMAT_SC16_Q11_META, NUM_BUFFERS, d->bufSamples, NUM_TRANSFERS, STREAM_TIMEOUT_MS), "bladerf_sync_config(RX)");
    check(bladerf_enable_module(d->dev, RX0, true), "bladerf_enable_module(RX)");
    d->rxEnabled = true;
    {
        std::vector<int16_t> scratch(2 * static_cast<size_t>(d->bufSamples));
        bladerf_metadata meta{};
        meta.flags = BLADERF_META_FLAG_RX_NOW;
        check(bladerf_sync_rx(d->dev, scratch.data(), d->bufSamples, &meta, STREAM_TIMEOUT_MS), "bladerf_sync_rx(warm-up)");
    }

    // (10) 時刻の原点は未定（最初の時刻つきの開始で決める）
    return DeviceHandler{d.release()};
}


// 失敗のとき null のハンドラを返し，理由は ezsdr::setSetupError に置く（D が ConfigError にする）
DeviceHandler setupDevice(char const* name, char const* configJSON)
{
    try { return setupDeviceImpl(name, configJSON); }
    catch(...) { ezsdr::setSetupErrorFromCurrent(); }
    return DeviceHandler{nullptr};
}


void destroyDevice(DeviceHandler& handler)
{
    try { delete handler.dev; } catch(...) {}
    handler.dev = nullptr;
}


static RxStreamerHandler getRxStreamerImpl(char const* name, DeviceHandler handler, unsigned index)
{
    Device& d = *handler.dev;
    if(index != 0) throw std::runtime_error(std::format("'{}': a BladeRF device has only the streamer index 0.", name));
    if(!d.hasRx) throw std::runtime_error(std::format("'{}': this device has no \"rx-freq\", so it has no RX streamer.", name));
    if(!d.rx) {
        d.rx = std::make_unique<RxStreamer>();
        d.rx->name = name;
        d.rx->dev = &d;
        d.rx->work.resize(2 * static_cast<size_t>(d.bufSamples));
    }
    return RxStreamerHandler{d.rx.get()};
}

RxStreamerHandler getRxStreamer(char const* name, DeviceHandler handler, unsigned index)
{
    try { return getRxStreamerImpl(name, handler, index); }
    catch(...) { ezsdr::setSetupErrorFromCurrent(); }
    return RxStreamerHandler{nullptr};
}


static TxStreamerHandler getTxStreamerImpl(char const* name, DeviceHandler handler, unsigned index)
{
    Device& d = *handler.dev;
    if(index != 0) throw std::runtime_error(std::format("'{}': a BladeRF device has only the streamer index 0.", name));
    if(!d.hasTx) throw std::runtime_error(std::format("'{}': this device has no \"tx-freq\", so it has no TX streamer.", name));
    if(!d.tx) {
        d.tx = std::make_unique<TxStreamer>();
        d.tx->name = name;
        d.tx->dev = &d;
        d.tx->work.resize(2 * static_cast<size_t>(d.bufSamples));
    }
    return TxStreamerHandler{d.tx.get()};
}

TxStreamerHandler getTxStreamer(char const* name, DeviceHandler handler, unsigned index)
{
    try { return getTxStreamerImpl(name, handler, index); }
    catch(...) { ezsdr::setSetupErrorFromCurrent(); }
    return TxStreamerHandler{nullptr};
}


// setParam・getParam の対象は，設定にある向きのチャネル 0 だけ
static void pickChannel0(Device const& dev, ezsdr::ParamKey k, ezsdr::ParamValue const* pv, std::string_view key, char const* verb)
{
    char const* dir = k.tx ? "TX" : "RX";
    if(!(k.tx ? dev.hasTx : dev.hasRx)) throw ezsdr::ParamReject(std::format("{} {}: this device has no {} channels", verb, key, dir));
    if(pv && pv->hasTargets)
        for(auto c: pv->channels)
            if(c != 0) throw ezsdr::ParamReject(std::format("{} {}: channel {} is not configured for {}", verb, key, c, dir));
}

// チャネル 0 の設定と読み出し．呼び出し側が ioMtx を持つ
static void writeChannel(Device& d, ezsdr::ParamKey k, double value, std::string_view key)
{
    bladerf_channel ch = k.tx ? TX0 : RX0;
    std::string who = "channel 0";

    // 装置を呼ぶ前に範囲を調べる（libbladeRF は利得を黙って範囲に丸める）
    bladerf_range const* r = nullptr;
    if(k.freq) {
        check(bladerf_get_frequency_range(d.dev, ch, &r), "bladerf_get_frequency_range");
        if(!(value >= r->min && value <= r->max))
            throw ezsdr::ParamReject(std::format("setParam {}: {} is out of range [{}, {}] for {}", key, value, r->min, r->max, who));
    } else {
        check(bladerf_get_gain_range(d.dev, ch, &r), "bladerf_get_gain_range");
        int lo, hi;
        switch(calc::checkGain(value, r->min, r->max, r->scale, lo, hi)) {
        case calc::GainCheck::ok: break;
        case calc::GainCheck::notWhole: throw ezsdr::ParamReject(std::format("setParam {}: invalid value: 'value' must be a whole number", key));
        case calc::GainCheck::outOfRange: throw ezsdr::ParamReject(std::format("setParam {}: {} is out of range [{}, {}] for {}", key, value, lo, hi, who));
        }
    }

    std::cout << "[bladerf.cpp] setParam " << key << " = " << value << " for the channel #0" << std::endl;
    if(k.freq) check(bladerf_set_frequency(d.dev, ch, static_cast<bladerf_frequency>(std::llround(value))), k.tx ? "bladerf_set_frequency(TX)" : "bladerf_set_frequency(RX)");
    else {
        // 停止中の tx-gain は覚えるだけ（次の開始で装置に書く）
        if(!k.tx || d.txLive) check(bladerf_set_gain(d.dev, ch, static_cast<bladerf_gain>(value)), k.tx ? "bladerf_set_gain(TX)" : "bladerf_set_gain(RX)");
        if(k.tx) d.txGain = static_cast<bladerf_gain>(value);
    }
}

// 停止中の装置の TX の利得は下限なので，tx-gain は指定した値を返す．ほかは装置から読む
static double readChannel(Device& d, ezsdr::ParamKey k)
{
    bladerf_channel ch = k.tx ? TX0 : RX0;
    if(k.freq) {
        bladerf_frequency f = 0;
        check(bladerf_get_frequency(d.dev, ch, &f), k.tx ? "bladerf_get_frequency(TX)" : "bladerf_get_frequency(RX)");
        return static_cast<double>(f);
    }
    bladerf_gain g = d.txGain;
    if(!k.tx || d.txLive) check(bladerf_get_gain(d.dev, ch, &g), k.tx ? "bladerf_get_gain(TX)" : "bladerf_get_gain(RX)");
    return static_cast<double>(g);
}

static void setParamImpl(Device* dev, std::string_view key, std::string_view jsonstr)
{
    if(key == "set_time_unknown_pps_to_zero") {
        // 原点を未定に戻す．次の時刻つきの開始が新しい原点を決める
        ezsdr::requireJson(key, jsonstr);
        std::cout << "[bladerf.cpp] set_time_unknown_pps_to_zero" << std::endl;
        std::lock_guard<std::mutex> lock(dev->mtx);
        dev->origin.reset();
    }
    else if(key == "wait_set_time_unknown_pps") {
        ezsdr::requireJson(key, jsonstr);    // 待つものが無い
    }
    else {
        auto k = ezsdr::parseParamKey(key);
        if(!k) throw ezsdr::ParamReject(std::format("setParam: unknown key '{}'", key));
        auto pv = ezsdr::parseParamValue(key, jsonstr, "for-channels");
        pickChannel0(*dev, *k, &pv, key, "setParam");
        std::lock_guard<std::mutex> io(dev->ioMtx);     // 範囲の照会から設定まで，受信スレッドの時刻の取得と直列にする
        writeChannel(*dev, *k, pv.value, key);
    }
}

void setParam(DeviceHandler handler, char const* key_, uint64_t keylen, char const* jsonvalue_, uint64_t jsonvaluelen, uint8_t const* info, uint64_t infolen)
{
    // D側はnothrowなので，例外は必ずここで止める
    Device* dev = handler.dev;
    try { setParamImpl(dev, std::string_view(key_, keylen), std::string_view(jsonvalue_, jsonvaluelen)); }
    catch(ezsdr::ParamReject const& e) { reportFailure(ezsdr::COMMAND_REJECTED, dev->name, "[bladerf.cpp] ", e.what()); }
    catch(DeviceCallError const& e) { reportFailure(ezsdr::DEVICE_ERROR, dev->name, "[bladerf.cpp] ", e.what()); }
    catch(std::exception const& e) { std::cout << "[bladerf.cpp] setParam failed: " << e.what() << std::endl; reportException(dev->name, "setParam", e.what()); }
    catch(...) { std::cout << "[bladerf.cpp] setParam failed: unknown exception" << std::endl; reportException(dev->name, "setParam", "unknown exception"); }
}


static nlohmann::json getParamImpl(Device* dev, std::string_view key)
{
    nlohmann::json value;   // null
    if(key == "wait_set_time_unknown_pps" || key == "set_time_unknown_pps_to_zero") return value;
    auto k = ezsdr::parseParamKey(key);
    if(!k) throw ezsdr::ParamReject(std::format("getParam: unknown key '{}'", key));
    pickChannel0(*dev, *k, nullptr, key, "getParam");
    std::lock_guard<std::mutex> io(dev->ioMtx);
    value = nlohmann::json::object();
    value["0"] = readChannel(*dev, *k);
    return value;
}

ezsdr::String getParam(DeviceHandler handler, char const* key_, ulong keylen, uint8_t const* info, ulong infolen)
{
    Device* dev = handler.dev;
    try { return ezsdr::createString(getParamImpl(dev, std::string_view(key_, keylen)).dump()); }
    catch(ezsdr::ParamReject const& e) { reportFailure(ezsdr::COMMAND_REJECTED, dev->name, "[bladerf.cpp] ", e.what()); }
    catch(DeviceCallError const& e) { reportFailure(ezsdr::DEVICE_ERROR, dev->name, "[bladerf.cpp] ", e.what()); }
    catch(std::exception const& e) { std::cout << "[bladerf.cpp] getParam failed: " << e.what() << std::endl; reportException(dev->name, "getParam", e.what()); }
    catch(...) { std::cout << "[bladerf.cpp] getParam failed: unknown exception" << std::endl; reportException(dev->name, "getParam", "unknown exception"); }
    // 失敗の経路でも例外を出さない．空のStringはD側もC++側も空文字列として扱う
    try { return ezsdr::createString("null"); } catch(...) { return ezsdr::String{}; }
}


// ---- 受信 ----

// SET_PARAM（value がある）と GET_PARAM（value が null）．ストリーマーのチャネルは装置のチャネル 0 だけ
static bool channelParamImpl(Device& d, ezsdr::ParamKey k, double const* value, double* actual)
{
    char const* verb = value ? "setParam" : "getParam";
    try {
        auto key = std::string(k.tx ? "tx-" : "rx-") + (k.freq ? "freq" : "gain");
        pickChannel0(d, k, nullptr, key, verb);
        std::lock_guard<std::mutex> io(d.ioMtx);
        if(value) writeChannel(d, k, *value, key);
        *actual = readChannel(d, k);
        return true;
    }
    catch(ezsdr::ParamReject const& e) { reportFailure(ezsdr::COMMAND_REJECTED, d.name, "[bladerf.cpp] ", e.what()); }
    catch(DeviceCallError const& e) { reportFailure(ezsdr::DEVICE_ERROR, d.name, "[bladerf.cpp] ", e.what()); }
    catch(std::exception const& e) { std::cout << "[bladerf.cpp] " << verb << " failed: " << e.what() << std::endl; reportException(d.name, verb, e.what()); }
    catch(...) { std::cout << "[bladerf.cpp] " << verb << " failed: unknown exception" << std::endl; reportException(d.name, verb, "unknown exception"); }
    return false;
}

bool hasChannelParam(TxStreamerHandler handler, uint64_t ch) { return ch == 0 && handler.streamer->dev->hasTx; }
bool hasChannelParam(RxStreamerHandler handler, uint64_t ch) { return ch == 0 && handler.streamer->dev->hasRx; }

bool channelParam(TxStreamerHandler handler, uint64_t, bool freq, double const* value, double* actual)
{
    return channelParamImpl(*handler.streamer->dev, ezsdr::ParamKey{true, freq}, value, actual);
}

bool channelParam(RxStreamerHandler handler, uint64_t, bool freq, double const* value, double* actual)
{
    return channelParamImpl(*handler.streamer->dev, ezsdr::ParamKey{false, freq}, value, actual);
}


static void startContinuousReceiveImplUnsafe(RxStreamerHandler handler, uint8_t const* optArgs, uint64_t optArgsLength)
{
    RxStreamer& s = *handler.streamer;
    Device& d = *s.dev;
    bool timed = false;
    uint64_t ns = 0;
    forEachOptArg(optArgs, optArgsLength, [&](uint32_t tag, uint8_t const* p, uint64_t plen){
        if(tag == CommandTimeInfo::tag && plen == sizeof(CommandTimeInfo)) {
            ns = reinterpret_cast<CommandTimeInfo const*>(p)->nsecs;
            timed = true;
            std::cout << "[bladerf.cpp] Receive streaming will be start at " << ns << "[nsecs]." << std::endl;
        }
    });

    const uint64_t now = deviceTick(d);
    s.timed = timed;
    s.pending = timed;
    s.restarts = 0;
    s.k = 0;
    s.firstValid = false;
    s.haveLast = false;
    s.latePending = false;
    if(timed) {
        std::lock_guard<std::mutex> lock(d.mtx);
        const uint64_t origin = d.origin.decide(now);       // 原点は最初の時刻つきの開始の時点
        s.t0 = static_cast<int64_t>(calc::nsToTicks(ns, d.rate));
        s.target = origin + s.t0;
        s.latePending = calc::timedStartIsPast(s.target, now);   // 未読のバッファーに残っていても読まない
    } else {
        s.t0 = 0;                                           // 時刻なしは原点を動かさない．今から 10 ms 先を目標にして，溜まっている古いサンプルを捨てる
        s.target = now + msTicks(d, 10);
    }
    s.reserved = s.t0;
    {   // 受信の途中で送信が原点を決めても，始め直すまでは時刻なしのまま
        std::lock_guard<std::mutex> lock(d.mtx);
        s.hasTime = d.origin.decided;
        s.originTick = d.origin.tick;
    }
    s.phase = Phase::first;
}

// 受信の停止は読むのをやめるだけ（受信側は無効にしない．ライブラリの働き手は誰も読まなくても USB から読み続ける）
static bool stopContinuousReceiveImplUnsafe(RxStreamerHandler handler, bool)
{
    RxStreamer& s = *handler.streamer;
    s.phase = Phase::idle;
    s.pending = false;
    s.latePending = false;
    s.firstValid = false;
    return true;
}

static uint64_t continuousReceiveImplUnsafe(RxStreamerHandler handler, void** buffptr, uint64_t sizeofElement, uint64_t numSamples)
{
    RxStreamer& s = *handler.streamer;
    Device& d = *s.dev;
    auto sleepMs = [](int ms) { std::this_thread::sleep_for(std::chrono::milliseconds(ms)); };
    if(sizeofElement != (d.f32 ? 8u : 4u)) throw std::runtime_error("unexpected sample size");
    const unsigned n = static_cast<unsigned>(std::min<uint64_t>(numSamples, d.bufSamples));
    if(n == 0) return 0;
    if(s.phase == Phase::idle) { sleepMs(50); return 0; }

    bladerf_metadata meta{};
    if(s.phase == Phase::first && s.latePending) {
        std::cout << "[bladerf.cpp] Receive error: the timed start is in the past (late command)" << std::endl;
        s.latePending = false;
        s.phase = Phase::idle;
        return UINT64_MAX;      // late command（D側との約束）．コントローラが格子の時刻に予約し直す
    }
    if(s.phase == Phase::first) {
        // 目標が 0.1 秒より先なら，停止の命令に応えられるよう眠って 0 を返す（MultiUSRP の 0.1 秒の待ちに当たる）
        if(s.target > deviceTick(d) + msTicks(d, 100)) { sleepMs(50); return 0; }
        meta.timestamp = s.target;
    } else {
        meta.flags = BLADERF_META_FLAG_RX_NOW;
    }

    int rc = bladerf_sync_rx(d.dev, s.work.data(), n, &meta, STREAM_TIMEOUT_MS);
    if(rc == BLADERF_ERR_TIME_PAST) {
        if(s.timed) {
            std::cout << "[bladerf.cpp] Receive error: the timed start is in the past (late command)" << std::endl;
            s.phase = Phase::idle;      // コントローラが止めて始め直す．何もしなければ止まったまま
            return UINT64_MAX;          // late command（D側との約束）
        }
        s.target = deviceTick(d) + msTicks(d, 10);
        sleepMs(1);
        return 0;
    }
    if(rc != 0) {
        // 前の読みの刻みは残す（欠落は次の読みとの差で分かる）
        try { ezsdrReportError(ezsdr::RX_ERROR, s.name.c_str(), callError("bladerf_sync_rx", rc).c_str()); } catch(...) {}
        sleepMs(100);
        return 0;
    }

    bool overflow = (meta.status & BLADERF_META_STATUS_OVERRUN) != 0;
    uint64_t ts = meta.timestamp;
    if(s.phase == Phase::first) {
        s.phase = Phase::running;
        if(s.pending) {
            s.pending = false;
            s.firstValid = true;
            std::lock_guard<std::mutex> lock(d.mtx);
            s.firstTick = static_cast<int64_t>(ts - d.origin.tick);
        }
    } else if(s.haveLast && ts != s.lastTs + s.lastCount) {
        overflow = true;    // 呼び出しの間で刻みが飛んだ（ライブラリは OVERRUN を立てない）
    }
    const uint64_t count = std::min<uint64_t>(meta.actual_count, n);
    s.lastTs = ts;
    s.lastCount = count;
    s.readTick = static_cast<int64_t>(ts - s.originTick);
    s.haveLast = true;
    // 次の読みは欠落の後から始まるので，OVERRUN で報告した欠落を次回の刻みの差でもう一度数えない
    if(meta.status & BLADERF_META_STATUS_OVERRUN) s.haveLast = false;
    // overflow は頻繁に起きうるので，確保しない固定の文字列で記録する
    if(overflow) ezsdrReportError(ezsdr::RX_OVERFLOW, s.name.c_str(), "samples dropped (timestamp discontinuity)");

    const size_t m = 2 * static_cast<size_t>(count);
    if(d.f32) { auto* o = static_cast<float*>(buffptr[0]); for(size_t i = 0; i < m; ++i) o[i] = calc::q11ToF32(s.work[i]); }
    else      { auto* o = static_cast<int16_t*>(buffptr[0]); for(size_t i = 0; i < m; ++i) o[i] = calc::q11ToI16(s.work[i]); }
    return count;
}

static bool gridPeriodImplUnsafe(RxStreamerHandler handler, uint64_t alignSize, double* tickRate, int64_t* stepTicks)
{
    if(alignSize == 0 || alignSize > static_cast<uint64_t>(INT64_MAX)) return false;
    *tickRate = handler.streamer->dev->rate;
    *stepTicks = static_cast<int64_t>(alignSize);
    return true;
}

static uint64_t nextGridIndexImplUnsafe(RxStreamerHandler handler, uint64_t alignSize, double marginSec)
{
    RxStreamer& s = *handler.streamer;
    Device& d = *s.dev;
    const uint64_t now = deviceTick(d);
    std::lock_guard<std::mutex> lock(d.mtx);
    if(!d.origin.decided) return UINT64_MAX;
    return calc::nextGridIndex(static_cast<int64_t>(now - d.origin.tick), s.t0, alignSize,
                               static_cast<int64_t>(std::llround(marginSec * d.rate)));
}

static bool restartOnGridImplUnsafe(RxStreamerHandler handler, uint64_t alignSize, uint64_t k)
{
    RxStreamer& s = *handler.streamer;
    Device& d = *s.dev;
    std::lock_guard<std::mutex> lock(d.mtx);
    if(!d.origin.decided || alignSize == 0) return false;
    s.k = static_cast<int64_t>(k);
    s.reserved = s.t0 + s.k * static_cast<int64_t>(alignSize);   // 毎回 t0 から計算するので，丸めは積もらない
    s.target = d.origin.tick + s.reserved;
    s.timed = true;
    s.pending = true;
    s.firstValid = false;
    s.haveLast = false;
    s.latePending = false;
    ++s.restarts;
    s.phase = Phase::first;
    std::cout << "[rx_grid] late command: re-arming the start at t1=" << static_cast<double>(s.reserved) / d.rate
              << " s (t0 + " << k << " x " << alignSize << " samples, tick " << s.reserved << ", attempt " << s.restarts << ")" << std::endl;
    return true;
}

// 直前の continuousReceiveImpl で受け取った先頭のサンプルの刻み．原点が無いまま始めた受信は false
bool lastRxTickImpl(RxStreamerHandler handler, double, int64_t* tick)
{
    RxStreamer const& s = *handler.streamer;
    if(!s.hasTime) return false;
    *tick = s.readTick;
    return true;
}

bool takeFirstSampleImpl(RxStreamerHandler handler, GridStart* info)
{
    RxStreamer& s = *handler.streamer;
    if(!s.firstValid) return false;
    s.firstValid = false;
    const double rate = s.dev->rate;
    info->actualTick = s.firstTick;
    info->hasActual = true;
    info->reservedTick = s.reserved;
    info->k = static_cast<uint64_t>(s.k);
    info->t0 = static_cast<double>(s.t0) / rate;
    info->t1 = static_cast<double>(s.reserved) / rate;
    info->attempt = static_cast<uint32_t>(s.restarts);
    return true;
}


// ---- 送信 ----

// 装置の刻み（TX のカウンタ）の原点からの時刻 [ns]．原点が無ければ INT64_MIN．通知の記録に付ける（検出した時点の時刻）
static int64_t devNsAt(Device& d, uint64_t tick)
{
    std::lock_guard<std::mutex> lock(d.mtx);
    if(!d.origin.decided) return INT64_MIN;
    return std::llround(static_cast<double>(static_cast<int64_t>(tick - d.origin.tick)) * 1e9 / d.rate);
}

// 送信を止める．書いたサンプルが装置で再生されるまで待ってから利得を下限にする（TX は有効のまま）．
// underrun を検出した，または送信が失敗した（排出を確かめられない）送信では，FPGA の FIFO に古い波形が残りうる（過去の時刻のメッセージは，
// 次の開始の予約より先に出る）ので，ホストのバッファーと FIFO の深さの分まで待つ
static void endTxStream(TxStreamer& s)
{
    Device& d = *s.dev;
    auto sleepMs = [](int ms) { std::this_thread::sleep_for(std::chrono::milliseconds(ms)); };
    bool unverified = s.underran || s.broken;
    if(s.active && !s.broken && s.inBurst) {
        // ゼロ 4 サンプルと BURST_END（上流は残りのメッセージをゼロで埋める）．次の開始は，上流の内部の時刻（最大でメッセージ 1 つ分進む）より後にする
        std::fill_n(s.work.begin(), 8, int16_t{0});
        bladerf_metadata meta{};
        meta.flags = BLADERF_META_FLAG_TX_BURST_END;
        int rc = bladerf_sync_tx(d.dev, s.work.data(), 4, &meta, STREAM_TIMEOUT_MS);
        s.swTick += 4;
        s.libTick = s.swTick + d.bufSamples;
        if(rc != 0) {
            unverified = true;
            try { ezsdrReportError(ezsdr::TX_SEND_FAILED, s.name.c_str(), callError("bladerf_sync_tx", rc).c_str()); } catch(...) {}
        } else {
            // 装置の刻みが書いた位置を過ぎるまで（溜まりの時間 + 0.2 秒を上限に）待つ
            const auto limit = std::chrono::steady_clock::now() + std::chrono::milliseconds(200 + 1000ull * NUM_BUFFERS * d.bufSamples / d.rate);
            uint64_t hw = 0;
            while(tryTick(d, BLADERF_TX, hw) && hw < s.swTick && std::chrono::steady_clock::now() < limit) sleepMs(5);
        }
    }
    if(s.active && unverified && d.txEnabled) {
        uint64_t hw = 0;
        if(tryTick(d, BLADERF_TX, hw)) {
            const uint64_t bufTotal = static_cast<uint64_t>(NUM_BUFFERS) * d.bufSamples;
            const uint64_t target = calc::drainTarget(s.swTick, s.underrun.skew, hw, bufTotal, TX_FIFO_SAMPLES + FX3_DMA_SAMPLES);
            const auto limit = std::chrono::steady_clock::now() + std::chrono::milliseconds(200 + 1000ull * (target - hw) / d.rate);
            while(hw < target && std::chrono::steady_clock::now() < limit && tryTick(d, BLADERF_TX, hw)) sleepMs(5);
            if(hw < target) {
                try { ezsdrReportError(ezsdr::DEVICE_ERROR, s.name.c_str(), "transmit stop: could not confirm that the device's transmit queue was drained; a stale waveform may play at the next start"); } catch(...) {}
            }
        } else {
            try { ezsdrReportError(ezsdr::DEVICE_ERROR, s.name.c_str(), "transmit stop: could not confirm that the device's transmit queue was drained; a stale waveform may play at the next start"); } catch(...) {}
        }
    }
    s.inBurst = false;
    s.startPending = false;
    s.active = false;
    if(d.txEnabled) {
        std::lock_guard<std::mutex> io(d.ioMtx);
        muteTx(d);
    }
}

static void beginBurstTransmitImplUnsafe(TxStreamerHandler handler, uint8_t const* optArgs, uint64_t optArgsLength)
{
    TxStreamer& s = *handler.streamer;
    Device& d = *s.dev;
    bool timed = false;
    uint64_t ns = 0;
    forEachOptArg(optArgs, optArgsLength, [&](uint32_t tag, uint8_t const* p, uint64_t plen){
        if(tag == CommandTimeInfo::tag && plen == sizeof(CommandTimeInfo)) {
            ns = reinterpret_cast<CommandTimeInfo const*>(p)->nsecs;
            timed = true;
            std::cout << "[bladerf.cpp] Transmit streaming will be start at " << ns << "[nsecs]." << std::endl;
        }
    });

    // 原点は，開始の命令を処理し始めた時点の刻みで決める（準備に時間がかかっても，頼まれた時刻が遅れない．文書と Q4 のとおり．RX と同じ原点を共有する）
    uint64_t requested = 0;
    if(timed) {
        const uint64_t nowRx = deviceTick(d);
        std::lock_guard<std::mutex> lock(d.mtx);
        requested = d.origin.decide(nowRx) + calc::nsToTicks(ns, d.rate);
    }

    if(s.active) endTxStream(s);     // 停止なしの二重の開始
    s.broken = false;
    s.underran = false;
    s.timed = timed;
    uint64_t now = 0;
    try {
        {
            std::lock_guard<std::mutex> io(d.ioMtx);
            // 前の送信の同期の仕組みは使い回さず，開始のたびに sync_config からやり直す（有効な TX にもう一度 enable するのは問題ない）
            check(bladerf_sync_config(d.dev, BLADERF_TX_X1, BLADERF_FORMAT_SC16_Q11_META, NUM_BUFFERS, d.bufSamples, NUM_TRANSFERS, STREAM_TIMEOUT_MS), "bladerf_sync_config(TX)");
            d.txEnabled = true;     // 失敗しても，閉じるときに無効にする
            check(bladerf_enable_module(d.dev, TX0, true), "bladerf_enable_module(TX)");
            check(bladerf_set_gain(d.dev, TX0, d.txGain), "bladerf_set_gain(TX)");
            d.txLive = true;
        }
        // 準備（周波数の校正を含む）のあとの刻みで，遅れを判定する（過ぎていたら TX_TIME_ERROR で取り直す）
        now = deviceTick(d, BLADERF_TX);
    } catch(...) {
        // 開始に失敗した送信は，停止を待たずに利得を下限にする（ここの失敗も記録して，元の失敗を投げ直す）
        std::lock_guard<std::mutex> io(d.ioMtx);
        try { muteTx(d); }
        catch(...) {
            try { ezsdrReportError(ezsdr::DEVICE_ERROR, s.name.c_str(), "transmit start failed: could not lower the idle transmit gain"); } catch(...) {}
        }
        throw;
    }

    auto r = calc::txStartTick(timed, requested, now, s.libTick, msTicks(d, 5), msTicks(d, 50));
    if(r.late) {
        std::cout << "[bladerf.cpp] Transmit error: the timed start is in the past; started immediately" << std::endl;
        try { ezsdrReportErrorAt(ezsdr::TX_TIME_ERROR, s.name.c_str(), "timed start is in the past; started immediately", devNsAt(d, now)); } catch(...) {}
        s.timed = false;        // 最初の送信で同じ記録を重ねない
    }
    s.startTick = s.swTick = r.tick;
    s.startPending = true;
    s.inBurst = false;
    s.underrun.reset();
    s.lastCheck = std::chrono::steady_clock::now();
    s.active = true;
}

static uint64_t burstTransmitImplUnsafe(TxStreamerHandler handler, void const* const* signals, uint64_t sizeofElement, uint64_t numSamples)
{
    TxStreamer& s = *handler.streamer;
    Device& d = *s.dev;
    auto sleepMs = [](int ms) { std::this_thread::sleep_for(std::chrono::milliseconds(ms)); };
    if(sizeofElement != (d.f32 ? 8u : 4u)) throw std::runtime_error("unexpected sample size");
    if(!s.active || s.broken) { sleepMs(100); return 0; }      // 開始に失敗した，または送信に失敗した（停止して開始し直す）
    const unsigned n = static_cast<unsigned>(std::min<uint64_t>(numSamples, d.bufSamples));
    if(n == 0) return 0;

    bladerf_metadata meta{};
    if(s.startPending) {
        const uint64_t hw = deviceTick(d, BLADERF_TX);
        // 開始の刻みが 0.1 秒より先なら，眠って 0 を返す（溜まりを満たして sync_tx が待たないように．停止の命令にも応えられるように）
        if(s.startTick > hw + msTicks(d, 100)) { sleepMs(50); return 0; }
        // 開始の刻みが過ぎかけている（開始の命令から最初の送信までに時間がかかった）なら，時刻は合わないので，今から始める
        if(s.startTick < hw + msTicks(d, 5)) {
            s.startTick = s.swTick = std::max(hw + msTicks(d, 50), s.libTick);
            if(s.timed) try { ezsdrReportErrorAt(ezsdr::TX_TIME_ERROR, s.name.c_str(), "timed start is in the past; started immediately", devNsAt(d, hw)); } catch(...) {}
        }
        meta.flags = BLADERF_META_FLAG_TX_BURST_START;
        meta.timestamp = s.startTick;
    }

    const size_t m = 2 * static_cast<size_t>(n);
    if(d.f32) { auto* in = static_cast<float const*>(signals[0]);   for(size_t i = 0; i < m; ++i) s.work[i] = calc::f32ToQ11(in[i]); }
    else      { auto* in = static_cast<int16_t const*>(signals[0]); for(size_t i = 0; i < m; ++i) s.work[i] = calc::i16ToQ11(in[i]); }

    int rc = bladerf_sync_tx(d.dev, s.work.data(), n, &meta, STREAM_TIMEOUT_MS);
    if(rc != 0) {
        // 上流は部分成功（コピー済みのサンプルと内部の時刻の前進）を知らせないので，このバーストの再送をやめ（停止して開始し直すまで 0 を返す），
        // 次の開始の下限には，この呼び出しが進めえた最大の位置を足す
        s.broken = true;
        s.libTick = calc::libTickAfterFailure(s.libTick, s.swTick, n);
        try { ezsdrReportError(ezsdr::TX_SEND_FAILED, s.name.c_str(), callError("bladerf_sync_tx", rc).c_str()); } catch(...) {}
        sleepMs(100);
        return 0;
    }
    s.startPending = false;
    s.inBurst = true;
    s.swTick += n;

    // underrun の検査（設計 §2.9）：0.1 秒に一度，装置の刻みが書いた位置に達していないかを見る
    const auto t = std::chrono::steady_clock::now();
    if(t - s.lastCheck >= std::chrono::milliseconds(100)) {
        s.lastCheck = t;
        uint64_t hw = 0;
        if(tryTick(d, BLADERF_TX, hw) && s.underrun.check(hw, s.swTick))
        {
            s.underran = true;
            ezsdrReportErrorAt(ezsdr::TX_UNDERFLOW, s.name.c_str(), "host fell behind the device; the signal slipped in time", devNsAt(d, hw));
        }
    }
    return n;
}


// ここから下が，D側から呼ばれる実行時の入口．D側はnothrowなので，例外は必ずここで止める

#define BLADERF_GUARD(NAME, SRC, CALL) \
    try { CALL; } \
    catch(DeviceCallError const& e) { std::cout << "[bladerf.cpp] " NAME " failed: " << e.what() << std::endl; reportFailure(ezsdr::DEVICE_ERROR, SRC, "[bladerf.cpp] ", e.what()); } \
    catch(std::exception const& e) { std::cout << "[bladerf.cpp] " NAME " failed: " << e.what() << std::endl; reportException(SRC, NAME, e.what()); } \
    catch(...) { std::cout << "[bladerf.cpp] " NAME " failed: unknown exception" << std::endl; reportException(SRC, NAME, "unknown exception"); }

void startContinuousReceiveImpl(RxStreamerHandler handler, uint8_t const* optArgs, uint64_t optArgsLength)
{
    BLADERF_GUARD("startContinuousReceive", handler.streamer->name, startContinuousReceiveImplUnsafe(handler, optArgs, optArgsLength));
}

bool stopContinuousReceiveImpl(RxStreamerHandler handler, bool bounded)
{
    BLADERF_GUARD("stopContinuousReceive", handler.streamer->name, return stopContinuousReceiveImplUnsafe(handler, bounded));
    return false;
}

bool gridPeriodImpl(RxStreamerHandler handler, uint64_t alignSize, double* tickRate, int64_t* stepTicks)
{
    BLADERF_GUARD("gridPeriod", handler.streamer->name, return gridPeriodImplUnsafe(handler, alignSize, tickRate, stepTicks));
    return false;
}

uint64_t continuousReceiveImpl(RxStreamerHandler handler, void** buffptr, uint64_t sizeofElement, uint64_t numSamples)
{
    BLADERF_GUARD("continuousReceive", handler.streamer->name, return continuousReceiveImplUnsafe(handler, buffptr, sizeofElement, numSamples));
    // D側のループは即座に再試行するので，例外が続いてもログとCPUを食い潰さないよう待つ
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
    return 0;
}

uint64_t nextGridIndexImpl(RxStreamerHandler handler, uint64_t alignSize, double marginSec)
{
    BLADERF_GUARD("nextGridIndex", handler.streamer->name, return nextGridIndexImplUnsafe(handler, alignSize, marginSec));
    return UINT64_MAX;
}

bool restartOnGridImpl(RxStreamerHandler handler, uint64_t alignSize, uint64_t k)
{
    BLADERF_GUARD("restartOnGrid", handler.streamer->name, return restartOnGridImplUnsafe(handler, alignSize, k));
    return false;
}

static bool getTimeNowImplUnsafe(DeviceHandler handler, int64_t* tick, double* tickRate)
{
    Device& d = *handler.dev;
    uint64_t origin;
    {
        // 原点を先に読む（刻みを先に読むと，間に原点が決まって負になりうる）
        std::lock_guard<std::mutex> lock(d.mtx);
        if(!d.origin.decided) return false;     // 原点（最初の時刻つきの開始）が決まるまでは読めない
        origin = d.origin.tick;
    }
    *tick = static_cast<int64_t>(deviceTick(d) - origin);
    *tickRate = d.rate;
    return true;
}

// 原点から数えた今の時刻
bool getTimeNow(DeviceHandler handler, int64_t* tick, double* tickRate)
{
    BLADERF_GUARD("DEV_TIME_GET", handler.dev->name, return getTimeNowImplUnsafe(handler, tick, tickRate));
    return false;
}

// サンプルのレート（起動時に，装置がこの値に設定できたことを確かめている）
double getSampleRate(DeviceHandler handler)
{
    return handler.dev->rate;
}

void beginBurstTransmitImpl(TxStreamerHandler handler, uint8_t const* optArgs, uint64_t optArgsLength)
{
    BLADERF_GUARD("beginBurstTransmit", handler.streamer->name, beginBurstTransmitImplUnsafe(handler, optArgs, optArgsLength));
}

void endBurstTransmitImpl(TxStreamerHandler handler)
{
    BLADERF_GUARD("endBurstTransmit", handler.streamer->name, endTxStream(*handler.streamer));
}

uint64_t burstTransmitImpl(TxStreamerHandler handler, void const* const* signals, uint64_t sizeofElement, uint64_t numSamples)
{
    BLADERF_GUARD("burstTransmit", handler.streamer->name, return burstTransmitImplUnsafe(handler, signals, sizeofElement, numSamples));
    std::this_thread::sleep_for(std::chrono::milliseconds(100));    // D側のループは即座に再試行するので，例外が続いても待つ
    return 0;
}

#undef BLADERF_GUARD

}
