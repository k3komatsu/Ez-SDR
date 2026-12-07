// bladeRF 2.0 micro（libbladeRF 2.6.0）のブリッジ．D（source/device/bladerf.d）から呼ばれる．multiusrp.cpp と同じく，D へ例外を出さない
// 段階 B1：起動・setParam・getParam・受信．送信は未実装（設定の "tx-freq" は受け付け，装置には設定するが，送信側は有効にしない）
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
    std::mutex ioMtx;                   // 装置への制御の呼び出し（時刻・周波数・利得・範囲の照会と設定）を直列化する．FPGA 調停では同じ USB の要求と応答を共有するため．sync_rx は取らない
    std::mutex mtx;                     // 時刻の原点を守る（setParam は TCP のスレッド，開始と受信はコントローラのスレッド）
    calc::TimeOrigin origin;
    std::unique_ptr<RxStreamer> rx;

    Device() = default;
    Device(Device const&) = delete;
    ~Device()
    {
        if(!dev) return;
        if(rxEnabled) bladerf_enable_module(dev, RX0, false);
        bladerf_close(dev);
    }
};

struct DeviceHandler { Device* dev; };
struct RxStreamerHandler { RxStreamer* streamer; };


static uint64_t deviceTick(Device& d)
{
    std::lock_guard<std::mutex> io(d.ioMtx);
    bladerf_timestamp t = 0;
    check(bladerf_get_timestamp(d.dev, BLADERF_RX, &t), "bladerf_get_timestamp(RX)");
    return t;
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
    if(d->hasTx)
        configureChannel(*d, true, numberOf(cfg, "tx-freq"), cfg.contains("tx-bw") ? numberOf(cfg, "tx-bw") : defBw, numberOf(cfg, "tx-gain"), false);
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


// setParam・getParam の対象は，設定にある向きのチャネル 0 だけ
static void pickChannel0(Device const& dev, ezsdr::ParamKey k, ezsdr::ParamValue const* pv, std::string_view key, char const* verb)
{
    char const* dir = k.tx ? "TX" : "RX";
    if(!(k.tx ? dev.hasTx : dev.hasRx)) throw ezsdr::ParamReject(std::format("{} {}: this device has no {} channels", verb, key, dir));
    if(pv && pv->hasTargets)
        for(auto c: pv->channels)
            if(c != 0) throw ezsdr::ParamReject(std::format("{} {}: channel {} is not configured for {}", verb, key, c, dir));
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
        bladerf_channel ch = k->tx ? TX0 : RX0;
        std::string who = "channel 0";

        // 装置を呼ぶ前に範囲を調べる（libbladeRF は利得を黙って範囲に丸める）
        bladerf_range const* r = nullptr;
        if(k->freq) {
            check(bladerf_get_frequency_range(dev->dev, ch, &r), "bladerf_get_frequency_range");
            if(!(pv.value >= r->min && pv.value <= r->max))
                throw ezsdr::ParamReject(std::format("setParam {}: {} is out of range [{}, {}] for {}", key, pv.value, r->min, r->max, who));
        } else {
            check(bladerf_get_gain_range(dev->dev, ch, &r), "bladerf_get_gain_range");
            int lo, hi;
            switch(calc::checkGain(pv.value, r->min, r->max, r->scale, lo, hi)) {
            case calc::GainCheck::ok: break;
            case calc::GainCheck::notWhole: throw ezsdr::ParamReject(std::format("setParam {}: invalid value: 'value' must be a whole number", key));
            case calc::GainCheck::outOfRange: throw ezsdr::ParamReject(std::format("setParam {}: {} is out of range [{}, {}] for {}", key, pv.value, lo, hi, who));
            }
        }

        std::cout << "[bladerf.cpp] setParam " << key << " = " << pv.value << " for the channel #0" << std::endl;
        if(k->freq) check(bladerf_set_frequency(dev->dev, ch, static_cast<bladerf_frequency>(std::llround(pv.value))), k->tx ? "bladerf_set_frequency(TX)" : "bladerf_set_frequency(RX)");
        else        check(bladerf_set_gain(dev->dev, ch, static_cast<bladerf_gain>(pv.value)), k->tx ? "bladerf_set_gain(TX)" : "bladerf_set_gain(RX)");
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
    bladerf_channel ch = k->tx ? TX0 : RX0;
    value = nlohmann::json::object();
    if(k->freq) {
        bladerf_frequency f = 0;
        check(bladerf_get_frequency(dev->dev, ch, &f), k->tx ? "bladerf_get_frequency(TX)" : "bladerf_get_frequency(RX)");
        value["0"] = static_cast<double>(f);
    } else {
        bladerf_gain g = 0;
        check(bladerf_get_gain(dev->dev, ch, &g), k->tx ? "bladerf_get_gain(TX)" : "bladerf_get_gain(RX)");
        value["0"] = static_cast<double>(g);
    }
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
        s.haveLast = false;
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

#undef BLADERF_GUARD

}
