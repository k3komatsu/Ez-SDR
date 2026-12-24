#include <uhd/usrp/multi_usrp.hpp>
#include <nlohmann/json.hpp>
#include <uhd/types/ref_vector.hpp>
#include <memory>
#include <string>
#include <chrono>
#include <format>
#include <type_traits>
#include <shared_mutex>
#include <thread>
#include <map>
#include <climits>
#include "addinfo.hpp"
#include "../string.hpp"
#include "../asynctaskpool.hpp"
#include "../txasync.hpp"
#include "../spinlock.hpp"
#include "../ezsdr_enums.hpp"
#include "../errlog.hpp"
#include "rx_grid.hpp"
#include "param_value.hpp"


namespace uhd_usrp_multiusrp
{

using ezsdr::reportException;
using ezsdr::reportFailure;


enum class Mode
{
    TX, RX, TRX
};


struct Device
{
    std::string name;
    nlohmann::json config;
    uhd::usrp::multi_usrp::sptr usrp;
    Mode mode;
    AsyncTaskPool asyncTaskPool;
    std::shared_mutex timemtx;      // set_time_unknown_pps実行中に他の動作を抑制するためのmutex

    // std::set<size_t> tx_channels;
    // std::set<size_t> rx_channels;

    // std::vector<TxStreamer*> txstreamers;
    // std::vector<RxStreamer*> rxstreamers;
};


struct TxStreamer
{
    std::string name;
    Device* dev;
    uhd::tx_streamer::sptr streamer;
    std::vector<std::complex<float> const*> buffptrs;
    int numChannel;
    ezsdr::StreamerElementType elementType;
    std::vector<size_t> channels;

    bool has_time_spec;
    uhd::time_spec_t time_spec;
    uhd::tx_metadata_t md;
    std::string asyncSource;   // 通知の出どころ．待ち行列が装置で共有なら装置単位（例：USRP0:TX），RFNoC の装置ならストリーマー名
    bool asyncShared = true;   // 通知の待ち行列を装置の全 TX ストリーマーが共有する（RFNoC でない装置）
    ezsdr::TxAsyncPoller asyncPoller;
};


struct RxStreamer
{
    std::string name;
    Device* dev;
    uhd::rx_streamer::sptr streamer;
    std::vector<std::complex<float> const*> buffptrs;
    int numChannel;
    ezsdr::StreamerElementType elementType;
    std::vector<size_t> channels;

    bool has_time_spec;
    uhd::time_spec_t time_spec;
    uhd::rx_metadata_t md;

    size_t firstChannel = 0;    // 刻みと出力のレートを読むチャネル（shortcut: 全チャネルのレートは先頭と同じとみなす）
    size_t mboard = 0;          // そのチャネルのマザーボード．刻みのレートはこのマザーボードのものを使う
    std::vector<size_t> mboards;    // 全チャネルのマザーボード．時刻はこの中の最も進んだもの（ezsdr::latestTime）
    ezsdr::RxGrid grid;
    ezsdr::RxPrimer primer;
    bool rfnocBased = false;    // primerが要るのはRFNoCの装置だけ
};


struct TxStreamerHandler
{
    TxStreamer* streamer;
};


struct RxStreamerHandler
{
    RxStreamer* streamer;
};


struct DeviceHandler
{
    Device* dev;
};


void setupTxChannels(Device& dev, nlohmann::json& config)
{
    std::vector<int> channels = config["for-channels"].get<std::vector<int>>();

    // check used channels
    for(auto& chan: channels)
        if (chan < 0 || chan >= dev.usrp->get_tx_num_channels())
            throw std::runtime_error("Invalid channel(s) specified.");

    // set the tx sample rate
    {
        double rate = config.value("rate", -1.0);
        if(rate < 0) {
            throw std::runtime_error("Please specify the sampling rate with 'rate'");
        }

        for(auto& e: channels) {
            std::cout << std::format("Setting TX Rate: {} Msps for the channel #{}...", rate / 1e6, e) << std::endl;
            dev.usrp->set_tx_rate(rate, e);
            std::cout << std::format("Actual TX Rate: {} Msps for the channel #{}...", dev.usrp->get_tx_rate() / 1e6, e) << std::endl << std::endl;
        }
    }

    // set the center frequency
    {
        double freq = config.value("freq", -1.0);
        bool has_int_n = config.contains("int_n");
        double lo_offset = config.value("lo_offset", 0.0);

        if(freq < 0) {
            throw std::runtime_error("Please specify the center frequency with 'freq'");
        }

        std::cout << "Requesting TX Freq: " << freq / 1e6 << " MHz..." << std::endl;
        std::cout << "Requesting TX LO Offset: " << lo_offset / 1e6 << " MHz..." << std::endl;

        for(auto& e: channels) {
            uhd::tune_request_t tune_request;
            tune_request = uhd::tune_request_t(freq, lo_offset);

            if (has_int_n)
                tune_request.args = uhd::device_addr_t("mode_n=integer");

            dev.usrp->set_tx_freq(tune_request, e);
            std::cout << "Actual TX Freq: " << (dev.usrp->get_tx_freq(e) / 1e6)
                << " MHz for the channel #" << e << "..." << std::endl
                << std::endl;
        }
    }

    // set the gain
    {
        double gain = config.value("gain", 0.0);

        std::cout << "Requesting TX Gain: " << gain << " dB ..." << std::endl;
        for(auto& e: channels) {
            std::cout << "Requesting TX Gain: " << gain << " dB for the channel #" << e << "..." << std::endl;
            dev.usrp->set_tx_gain(gain, e);

            std::cout << "Actual TX Gain: " << (dev.usrp->get_tx_gain(e)) << " for the channel #" << e << "..."
                    << std::endl
                    << std::endl;
        }
    }

    // set the analog frontend filter bandwidth
    {
        double bw = config.value("bw", -1.0);

        if(bw > 0) {
            std::cout << "Requesting TX Bandwidth: " << (bw / 1e6) << " MHz..." << std::endl;

            for(auto& e: channels) {
                dev.usrp->set_tx_bandwidth(bw, e);
                std::cout << "Actual TX Bandwidth: "
                        << dev.usrp->get_tx_bandwidth(e) / 1e6 << " MHz for the channel #" << e << "..."
                        << std::endl
                        << std::endl;
            }
        } else {
            for(auto& e: channels) {
                std::cout << "TX Bandwidth: " << dev.usrp->get_tx_bandwidth(e) / 1e6 << " MHz for the channel #" << e << "..."
                        << std::endl
                        << std::endl;
            }
        }
    }

    // set the antenna port
    if(config.contains("ant")) {
        std::string antenna = config["ant"].get<std::string>();
        std::cout << "Requesting TX Antenna Port: " << antenna << "..." << std::endl;

        for(auto& e: channels) {
            dev.usrp->set_tx_antenna(antenna, e);
            std::cout << "Actual TX Antenna Port: " << dev.usrp->get_tx_antenna(e) << " for the channel #" << e << "..."
                    << std::endl
                    << std::endl;
        }
    } else {
        for(auto& e: channels) {
            std::cout << "Antenna port: " << dev.usrp->get_tx_antenna(e) << " for the channel #" << e << "..."
                    << std::endl
                    << std::endl;
        }
    }
}


void setupRxChannels(Device& dev, nlohmann::json& config)
{
    std::vector<int> channels = config["for-channels"].get<std::vector<int>>();

    // check used channels
    for(auto& chan: channels)
        if (chan < 0 || chan >= dev.usrp->get_rx_num_channels())
            throw std::runtime_error("Invalid channel(s) specified.");

    // set the tx sample rate
    {
        double rate = config.value("rate", -1.0);
        if(rate < 0) {
            throw std::runtime_error("Please specify the sampling rate with 'rate'");
        }

        for(auto& e: channels) {
            std::cout << std::format("Setting RX Rate: {} Msps for the channel #{}...", rate / 1e6, e) << std::endl;
            dev.usrp->set_rx_rate(rate, e);
            std::cout << std::format("Actual RX Rate: {} Msps for the channel #{}...", dev.usrp->get_rx_rate() / 1e6, e) << std::endl << std::endl;
        }
    }

    // set the center frequency
    {
        double freq = config.value("freq", -1.0);
        bool has_int_n = config.contains("int_n");
        double lo_offset = config.value("lo_offset", 0.0);

        if (freq < 0) {
            throw std::runtime_error("Please specify the center frequency with 'freq'");
        }

        std::cout << "Requesting RX Freq: " << freq / 1e6 << " MHz..." << std::endl;
        std::cout << "Requesting RX LO Offset: " << lo_offset / 1e6 << " MHz..." << std::endl;

       for (auto& e: channels) {
            uhd::tune_request_t tune_request;
            tune_request = uhd::tune_request_t(freq, lo_offset);

            if (has_int_n)
                tune_request.args = uhd::device_addr_t("mode_n=integer");

            dev.usrp->set_rx_freq(tune_request, e);
            std::cout << "Actual RX Freq: " << (dev.usrp->get_rx_freq(e) / 1e6)
                << " MHz for the channel #" << e << "..." << std::endl
                << std::endl;
        }
    }

    // set gains
    {
        double gain = config.value("gain", 0.0);

        for(auto& e: channels) {
            std::cout << "Requesting RX Gain: " << gain << " dB for the channel #" << e << "..." << std::endl;
            dev.usrp->set_rx_gain(gain, e);

            std::cout << "Actual RX Gain: " << (dev.usrp->get_rx_gain(e)) << " for the channel #" << e << "..."
                    << std::endl
                    << std::endl;
        }
    }

    // set the analog frontend filter bandwidth
    {
        double bw = config.value("bw", -1.0);

        if(bw > 0) {
            std::cout << "Requesting RX Bandwidth: " << (bw / 1e6) << " MHz..." << std::endl;

            for(auto& e: channels) {
                dev.usrp->set_rx_bandwidth(bw, e);
                std::cout << "Actual RX Bandwidth: "
                        << dev.usrp->get_rx_bandwidth(e) / 1e6 << " MHz for the channel #" << e << "..."
                        << std::endl
                        << std::endl;
            }
        } else {
            for(auto& e: channels) {
                std::cout << "RX Bandwidth: " << dev.usrp->get_rx_bandwidth(e) / 1e6 << " MHz for the channel #" << e << "..."
                        << std::endl
                        << std::endl;
            }
        }
    }

    // set the antenna port
    if(config.contains("ant")) {
        std::string antenna = config["ant"].get<std::string>();
        std::cout << "Requesting RX Antenna Port: " << antenna << "..." << std::endl;

        for(auto& e: channels) {
            dev.usrp->set_rx_antenna(antenna, e);
            std::cout << "Actual RX Antenna Port: " << dev.usrp->get_rx_antenna(e) << " for the channel #" << e << "..."
                    << std::endl
                    << std::endl;
        }
    } else {
        for(auto& e: channels) {
            std::cout << "Antenna port: " << dev.usrp->get_rx_antenna(e) << " for the channel #" << e << "..."
                    << std::endl
                    << std::endl;
        }
    }
}


static DeviceHandler setupDeviceImpl(char const* name, char const* configJSON)
{
    nlohmann::json config = nlohmann::json::parse(configJSON);

    std::string args = config.value("args", "");

    std::unique_ptr<Device> devHolder(new Device);   // 途中で例外が出ても解放する
    Device* dev = devHolder.get();
    dev->name = name;
    dev->config = config;

    uhd::usrp::multi_usrp::sptr usrp = uhd::usrp::multi_usrp::make(args);
    dev->usrp = usrp;

    std::cout << "Using Device: " << dev->usrp->get_pp_string() << std::endl;

    // Get mode
    if(config.value("mode", "") == "TX") {
        dev->mode = Mode::TX;
    } else if(config.value("mode", "") == "RX") {
        dev->mode = Mode::RX;
    } else {
        dev->mode = Mode::TRX;
    }

    // Lock mboard clocks
    if(config.contains("clockref")) {
        auto clockrefs = config["clockref"].get<std::vector<std::string>>();
        for(size_t i = 0; i < clockrefs.size(); ++i) {   // i 番目の値をマザーボード i に設定する
            if(clockrefs[i].size() != 0)
                usrp->set_clock_source(clockrefs[i], i);
        }
    }

    // Set time source
    if(config.contains("timeref")) {
        auto timerefs = config["timeref"].get<std::vector<std::string>>();
        for(size_t i = 0; i < timerefs.size(); ++i) {   // i 番目の値をマザーボード i に設定する
            if(timerefs[i].size() != 0)
                usrp->set_time_source(timerefs[i], i);
        }
    }

    if(dev->mode == Mode::TX || dev->mode == Mode::TRX) {
        if(config.contains("tx-subdev")) {
            auto subdevs = config["tx-subdev"].get<std::vector<std::string>>();
            for(size_t i = 0; i < subdevs.size(); ++i) {   // i 番目の値をマザーボード i に設定する
                if(subdevs[i].size() != 0)
                    usrp->set_tx_subdev_spec(subdevs[i], i);
            }
        }

        if(!config.contains("tx-channels"))
            throw std::runtime_error("Cannot find 'tx-channels'");

        for(auto& e: config["tx-channels"]) {
            setupTxChannels(*dev, e);
        }
    }

    if(dev->mode == Mode::RX || dev->mode == Mode::TRX) {
        if(config.contains("rx-subdev")) {
            auto subdevs = config["rx-subdev"].get<std::vector<std::string>>();
            for(size_t i = 0; i < subdevs.size(); ++i) {   // i 番目の値をマザーボード i に設定する
                if(subdevs[i].size() != 0)
                    usrp->set_rx_subdev_spec(subdevs[i], i);
            }
        }

        if(!config.contains("rx-channels"))
            throw std::runtime_error("Cannot find 'rx-channels'");

        for(auto& e: config["rx-channels"]) {
            setupRxChannels(*dev, e);
        }
    }
    
    return DeviceHandler{devHolder.release()};
}


// 失敗のとき null のハンドラを返し，理由は ezsdr::setSetupError に置く（D が ConfigError にする）
DeviceHandler setupDevice(char const* name, char const* configJSON)
{
    try { return setupDeviceImpl(name, configJSON); }
    catch(...) { ezsdr::setSetupErrorFromCurrent(); }
    return DeviceHandler{nullptr};
}


static TxStreamerHandler getTxStreamerImpl(char const* name, DeviceHandler handler, uint index)
{
    auto dev = handler.dev;
    auto streamer_settings = dev->config["tx-streamers"][index];
    if(!streamer_settings.is_object()) {
        throw std::runtime_error(std::format("tx-streamers[{}] is not an object.", index));
    }

    std::unique_ptr<TxStreamer> txHolder(new TxStreamer);
    TxStreamer* txstreamer = txHolder.get();
    txstreamer->dev = dev;
    txstreamer->name = name;
    // RFNoC の装置（X3xx など）は rfnoc_graph の property tree に /blocks がある．UHD 4.7〜4.11 の multi_usrp_rfnoc は
    // ストリーマーごとに待ち行列を持つ．判定できなければ，共有する前提（装置単位）に倒す．
    try { txstreamer->asyncShared = !dev->usrp->get_tree()->exists("/blocks"); } catch(...) {}
    txstreamer->asyncSource = txstreamer->asyncShared
        ? std::string(txstreamer->name, 0, txstreamer->name.find(':')) + ":TX" : txstreamer->name;

    std::vector<size_t> channels = streamer_settings["channels"].get<std::vector<size_t>>();

    auto srvfmt = streamer_settings.value<std::string_view>("srvfmt", ezsdr::StreamerElementTypeString::ComplexFloat32);
    auto devfmt = streamer_settings.value<std::string_view>("devfmt", ezsdr::StreamerElementTypeString::ComplexInt16);

    std::string srvfmt_uhd = ezsdr::convertTypeStringToUHD(srvfmt);
    std::string devfmt_uhd = ezsdr::convertTypeStringToUHD(devfmt);

    if(srvfmt_uhd == "") throw std::runtime_error(std::format("srvfmt = '{}' is invalid.", srvfmt));
    if(devfmt_uhd == "") throw std::runtime_error(std::format("devfmt = '{}' is invalid.", devfmt));

    uhd::stream_args_t stream_args(srvfmt_uhd, devfmt_uhd);
    stream_args.channels             = channels;
    uhd::tx_streamer::sptr tx_stream = dev->usrp->get_tx_stream(stream_args);
    txstreamer->streamer = tx_stream;
    txstreamer->buffptrs.resize(channels.size());
    txstreamer->numChannel = channels.size();
    txstreamer->channels = channels;
    txstreamer->elementType = ezsdr::convertStreamerElementType(srvfmt);

    uhd::tx_metadata_t md;
    md.has_time_spec = false;
    txstreamer->md = md;

    TxStreamerHandler dst(txHolder.release());
    return dst;
}


TxStreamerHandler getTxStreamer(char const* name, DeviceHandler handler, uint index)
{
    try { return getTxStreamerImpl(name, handler, index); }
    catch(...) { ezsdr::setSetupErrorFromCurrent(); }
    return TxStreamerHandler{nullptr};
}


static RxStreamerHandler getRxStreamerImpl(char const* name, DeviceHandler handler, uint index)
{
    auto dev = handler.dev;
    auto streamer_settings = dev->config["rx-streamers"][index];
    std::unique_ptr<RxStreamer> rxHolder(new RxStreamer);
    RxStreamer* rxstreamer = rxHolder.get();
    rxstreamer->dev = dev;
    rxstreamer->name = name;

    std::vector<size_t> channels = streamer_settings["channels"].get<std::vector<size_t>>();

    auto srvfmt = streamer_settings.value<std::string_view>("srvfmt", ezsdr::StreamerElementTypeString::ComplexFloat32);
    auto devfmt = streamer_settings.value<std::string_view>("devfmt", ezsdr::StreamerElementTypeString::ComplexInt16);

    std::string srvfmt_uhd = ezsdr::convertTypeStringToUHD(srvfmt);
    std::string devfmt_uhd = ezsdr::convertTypeStringToUHD(devfmt);

    if(srvfmt_uhd == "") throw std::runtime_error(std::format("srvfmt = '{}' is invalid.", srvfmt));
    if(devfmt_uhd == "") throw std::runtime_error(std::format("devfmt = '{}' is invalid.", devfmt));

    uhd::stream_args_t stream_args(srvfmt_uhd, devfmt_uhd); // complex floats
    stream_args.channels             = channels;
    uhd::rx_streamer::sptr rx_stream = dev->usrp->get_rx_stream(stream_args);
    rxstreamer->streamer = rx_stream;
    rxstreamer->buffptrs.resize(channels.size());
    rxstreamer->numChannel = channels.size();
    rxstreamer->channels = channels;
    rxstreamer->firstChannel = channels.at(0);
    for(size_t ch : channels) {   // チャネル番号 → マザーボード（各マザーボードのサブデバイス指定の数を順に数える）
        size_t base = 0;
        for(size_t m = 0; m < dev->usrp->get_num_mboards(); ++m) {
            const size_t n = dev->usrp->get_rx_subdev_spec(m).size();
            if(ch < base + n) {
                if(ch == rxstreamer->firstChannel) rxstreamer->mboard = m;
                if(std::find(rxstreamer->mboards.begin(), rxstreamer->mboards.end(), m) == rxstreamer->mboards.end()) rxstreamer->mboards.push_back(m);
                break;
            }
            base += n;
        }
    }
    if(rxstreamer->mboards.empty()) rxstreamer->mboards.push_back(0);
    rxstreamer->elementType = ezsdr::convertStreamerElementType(srvfmt);
    // RFNoCでない装置（B2xx，N2xxなど）では，UHDが例外を投げる
    try { dev->usrp->get_mb_controller(rxstreamer->mboard); rxstreamer->rfnocBased = true; }
    catch(uhd::not_implemented_error const&) {}

    uhd::rx_metadata_t md;
    md.has_time_spec = false;
    rxstreamer->md = md;

    RxStreamerHandler dst(rxHolder.release());
    return dst;
}


RxStreamerHandler getRxStreamer(char const* name, DeviceHandler handler, uint index)
{
    try { return getRxStreamerImpl(name, handler, index); }
    catch(...) { ezsdr::setSetupErrorFromCurrent(); }
    return RxStreamerHandler{nullptr};
}


void destroyDevice(DeviceHandler& handler)
{
    Device* dev = handler.dev;
    // 時刻合わせのタスクがロックを持ったまま dev を壊さないように待つ
    dev->asyncTaskPool.waitAll();
    delete dev;
    handler.dev = nullptr;
}


// マザーボード m の time source を buf に書いて 1．m が無ければ 0．読めなければ記録して -1
int getTimeSource(DeviceHandler handler, uint64_t m, char* buf, uint64_t len)
{
    try {
        if(m >= handler.dev->usrp->get_num_mboards()) return 0;
        std::snprintf(buf, len, "%s", handler.dev->usrp->get_time_source(m).c_str());
        return 1;
    }
    catch(std::exception const& e) { reportException(handler.dev->name, "get_time_source", e.what()); }
    catch(...) { reportException(handler.dev->name, "get_time_source", "unknown exception"); }
    return -1;
}


// マザーボード 0 の今の時刻
bool getTimeNow(DeviceHandler handler, int64_t* tick, double* tickRate)
{
    try {
        std::shared_lock<std::shared_mutex> lock(handler.dev->timemtx);
        *tickRate = handler.dev->usrp->get_master_clock_rate(0);
        *tick = handler.dev->usrp->get_time_now(0).to_ticks(*tickRate);
        return true;
    }
    catch(std::exception const& e) { reportException(handler.dev->name, "DEV_TIME_GET", e.what()); }
    catch(...) { reportException(handler.dev->name, "DEV_TIME_GET", "unknown exception"); }
    return false;
}


// 全マザーボードの今の時刻の最小と最大 [s]
bool getTimeRange(DeviceHandler handler, double* minSec, double* maxSec)
{
    try {
        std::shared_lock<std::shared_mutex> lock(handler.dev->timemtx);
        for(size_t m = 0; m < handler.dev->usrp->get_num_mboards(); ++m) {
            const double t = handler.dev->usrp->get_time_now(m).get_real_secs();
            if(m == 0 || t < *minSec) *minSec = t;
            if(m == 0 || t > *maxSec) *maxSec = t;
        }
        return true;
    }
    catch(std::exception const& e) { reportException(handler.dev->name, "get_time_now", e.what()); }
    catch(...) { reportException(handler.dev->name, "get_time_now", "unknown exception"); }
    return false;
}


// 分からなければ 0
double getTxChannelRate(TxStreamerHandler handler, uint64_t ch)
{
    try { return handler.streamer->dev->usrp->get_tx_rate(handler.streamer->channels.at(ch)); }
    catch(...) { return 0; }
}


double getRxChannelRate(RxStreamerHandler handler, uint64_t ch)
{
    try { return handler.streamer->dev->usrp->get_rx_rate(handler.streamer->channels.at(ch)); }
    catch(...) { return 0; }
}


uint64_t numTxStream(TxStreamerHandler handler)
{
    return handler.streamer->numChannel;
}


uint64_t numRxStream(RxStreamerHandler handler)
{
    return handler.streamer->numChannel;
}


ezsdr::StreamerElementType getTxStreamerElementType(TxStreamerHandler handler)
{
    return handler.streamer->elementType;
}


ezsdr::StreamerElementType getRxStreamerElementType(RxStreamerHandler handler)
{
    return handler.streamer->elementType;
}


// 起動時の設定で，その向きに設定したチャネルと，それを含む設定の項目．同じチャネルが複数の項目にあれば，起動時と同じく後の項目
static std::map<int, nlohmann::json const*> configuredChannels(Device const& dev, bool tx)
{
    std::map<int, nlohmann::json const*> m;
    char const* key = tx ? "tx-channels" : "rx-channels";
    bool dirOk = dev.mode == Mode::TRX || dev.mode == (tx ? Mode::TX : Mode::RX);
    if(dirOk && dev.config.contains(key))
        for(auto const& e: dev.config[key])
            for(int c: e["for-channels"].get<std::vector<int>>()) m[c] = &e;
    return m;
}


// setParam・getParam の対象（チャネルと，そのチャネルを含む設定の項目）．対象の指定が無ければ，その向きに設定した全チャネル
static std::vector<std::pair<int, nlohmann::json const*>> pickChannels(Device const& dev, ezsdr::ParamKey k, ezsdr::ParamValue const* pv, std::string_view key, char const* verb)
{
    char const* dir = k.tx ? "TX" : "RX";
    auto all = configuredChannels(dev, k.tx);
    if(all.empty()) throw ezsdr::ParamReject(std::format("{} {}: this device has no {} channels", verb, key, dir));

    std::vector<std::pair<int, nlohmann::json const*>> targets;
    if(pv && pv->hasTargets) {
        for(auto c: pv->channels) {
            auto it = c <= INT_MAX ? all.find(static_cast<int>(c)) : all.end();
            if(it == all.end()) throw ezsdr::ParamReject(std::format("{} {}: channel {} is not configured for {}", verb, key, c, dir));
            targets.emplace_back(it->first, it->second);
        }
    } else {
        targets.assign(all.begin(), all.end());
    }
    return targets;
}


// 範囲を調べたあとの 1 チャネルの設定．周波数は，起動時と同じく，そのチャネルの設定の "lo_offset" と "int_n" で合わせ直す
static void applyParam(uhd::usrp::multi_usrp& u, int ch, nlohmann::json const& cfg, ezsdr::ParamKey k, double value)
{
    if(k.freq) {
        uhd::tune_request_t tr(value, cfg.value("lo_offset", 0.0));
        if(cfg.contains("int_n")) tr.args = uhd::device_addr_t("mode_n=integer");
        if(k.tx) u.set_tx_freq(tr, ch); else u.set_rx_freq(tr, ch);
    } else {
        if(k.tx) u.set_tx_gain(value, ch); else u.set_rx_gain(value, ch);
    }
}


static double readParam(uhd::usrp::multi_usrp& u, int ch, ezsdr::ParamKey k)
{
    return k.freq ? (k.tx ? u.get_tx_freq(ch) : u.get_rx_freq(ch))
                  : (k.tx ? u.get_tx_gain(ch) : u.get_rx_gain(ch));
}


// SET_PARAM（value がある）と GET_PARAM（value が null）の 1 チャネル分．ch は装置のチャネル番号．actual は装置から読んだ値
static bool channelParamImpl(Device& dev, size_t ch, ezsdr::ParamKey k, double const* value, double* actual)
{
    char const* verb = value ? "setParam" : "getParam";
    try {
        auto key = std::string(k.tx ? "tx-" : "rx-") + (k.freq ? "freq" : "gain");
        auto all = configuredChannels(dev, k.tx);
        auto it = ch <= INT_MAX ? all.find(static_cast<int>(ch)) : all.end();
        if(it == all.end()) throw ezsdr::ParamReject(std::format("{} {}: channel {} is not configured for {}", verb, key, ch, k.tx ? "TX" : "RX"));

        std::shared_lock<std::shared_mutex> lock(dev.timemtx);
        auto& u = *dev.usrp;
        if(value) {
            auto who = "channel " + std::to_string(ch);
            if(k.freq) ezsdr::checkParamRange(key, *value, k.tx ? u.get_tx_freq_range(ch) : u.get_rx_freq_range(ch), who);
            else       ezsdr::checkParamRange(key, *value, k.tx ? u.get_tx_gain_range(ch) : u.get_rx_gain_range(ch), who);
            std::cout << "[multiusrp.cpp] SET_PARAM " << key << " = " << *value << " for the channel #" << ch << std::endl;
            applyParam(u, it->first, *it->second, k, *value);
        }
        *actual = readParam(u, it->first, k);
        return true;
    }
    catch(ezsdr::ParamReject const& e) { reportFailure(ezsdr::COMMAND_REJECTED, dev.name, "[multiusrp.cpp] ", e.what()); }
    catch(std::exception const& e) { std::cout << "[multiusrp.cpp] " << verb << " failed: " << e.what() << std::endl; reportException(dev.name, verb, e.what()); }
    catch(...) { std::cout << "[multiusrp.cpp] " << verb << " failed: unknown exception" << std::endl; reportException(dev.name, verb, "unknown exception"); }
    return false;
}


// このチャネル（ストリーマーの中の番号）に SET_PARAM できるか（DESCRIBE）
static bool hasParamImpl(Device const& dev, std::vector<size_t> const& channels, uint64_t ch, bool tx)
{
    try { return ch < channels.size() && configuredChannels(dev, tx).count(static_cast<int>(channels[ch])) != 0; }
    catch(...) { return false; }
}


bool hasChannelParam(TxStreamerHandler handler, uint64_t ch) { return hasParamImpl(*handler.streamer->dev, handler.streamer->channels, ch, true); }
bool hasChannelParam(RxStreamerHandler handler, uint64_t ch) { return hasParamImpl(*handler.streamer->dev, handler.streamer->channels, ch, false); }


bool channelParam(TxStreamerHandler handler, uint64_t ch, bool freq, double const* value, double* actual)
{
    auto& s = *handler.streamer;
    return channelParamImpl(*s.dev, s.channels[ch], ezsdr::ParamKey{true, freq}, value, actual);
}


bool channelParam(RxStreamerHandler handler, uint64_t ch, bool freq, double const* value, double* actual)
{
    auto& s = *handler.streamer;
    return channelParamImpl(*s.dev, s.channels[ch], ezsdr::ParamKey{false, freq}, value, actual);
}


void setParam(DeviceHandler handler, char const* key_, uint64_t keylen, char const* jsonvalue_, uint64_t jsonvaluelen, uint8_t const* info, uint64_t infolen)
{
    // D側はnothrowなので，例外は必ずここで止める
    try {
    Device* dev = handler.dev;
    std::string_view key(key_, keylen);
    std::string_view jsonstr(jsonvalue_, jsonvaluelen);

    if(key == "set_time_unknown_pps_to_zero") {
        ezsdr::requireJson(key, jsonstr);
        std::cout << "[multiusrp.cpp] set_time_unknown_pps_to_zero" << std::endl;
        dev->asyncTaskPool.removeDone();
        dev->asyncTaskPool.enqueue([dev, mark = ezsdr::currentReportMark()](){
            // std::asyncのfutureに入った例外は誰も読まないので，ここで記録する．命令（TIME_SYNC・SYNC）の印を付ける．
            // 命令は wait_set_time_unknown_pps でこの作業を待ってから印を手放す
            ezsdr::ReportMarkScope scope(mark);
            try {
                std::cout << "[multiusrp.cpp] start set_time_unknown_pps_to_zero" << std::endl;
                std::lock_guard<std::shared_mutex> lock(dev->timemtx);
                dev->usrp->set_time_unknown_pps(uhd::time_spec_t(double(0)));
                std::cout << "[multiusrp.cpp] end set_time_unknown_pps_to_zero" << std::endl;
            }
            catch(std::exception const& e) { std::cout << "[multiusrp.cpp] set_time_unknown_pps_to_zero failed: " << e.what() << std::endl; reportException(dev->name, "set_time_unknown_pps_to_zero", e.what()); }
            catch(...) { std::cout << "[multiusrp.cpp] set_time_unknown_pps_to_zero failed: unknown exception" << std::endl; reportException(dev->name, "set_time_unknown_pps_to_zero", "unknown exception"); }
        });
    }
    else if(key == "wait_set_time_unknown_pps") {
        ezsdr::requireJson(key, jsonstr);
        std::cout << "[multiusrp.cpp] wait_set_time_unknown_pps" << std::endl;
        // タスクは timemtx を排他で取るので，ロックを持たずに待つ
        dev->asyncTaskPool.waitAll();
        std::cout << "[multiusrp.cpp] end wait_set_time_unknown_pps" << std::endl;
    }
    else {
        // 周波数と利得．UHD を呼ぶ前に，全対象の範囲を調べる（UHD は範囲外を黙って丸める）．1 つでも外なら何も変えない
        auto k = ezsdr::parseParamKey(key);
        if(!k) throw ezsdr::ParamReject(std::format("setParam: unknown key '{}'", key));
        auto pv = ezsdr::parseParamValue(key, jsonstr, "for-channels");
        auto targets = pickChannels(*dev, *k, &pv, key, "setParam");

        // 時刻合わせの最中は待つ．これで，設定を変える文脈は一度に 1 つになる
        std::shared_lock<std::shared_mutex> lock(dev->timemtx);
        auto& u = *dev->usrp;

        for(auto& [ch, cfg]: targets) {
            auto who = "channel " + std::to_string(ch);
            if(k->freq) ezsdr::checkParamRange(key, pv.value, k->tx ? u.get_tx_freq_range(ch) : u.get_rx_freq_range(ch), who);
            else        ezsdr::checkParamRange(key, pv.value, k->tx ? u.get_tx_gain_range(ch) : u.get_rx_gain_range(ch), who);
        }

        for(auto& [ch, cfg]: targets) {
            std::cout << "[multiusrp.cpp] setParam " << key << " = " << pv.value << " for the channel #" << ch << std::endl;
            applyParam(u, ch, *cfg, *k, pv.value);
        }
    }
    }
    catch(ezsdr::ParamReject const& e) { reportFailure(ezsdr::COMMAND_REJECTED, handler.dev->name, "[multiusrp.cpp] ", e.what()); }
    catch(std::exception const& e) { std::cout << "[multiusrp.cpp] setParam failed: " << e.what() << std::endl; reportException(handler.dev->name, "setParam", e.what()); }
    catch(...) { std::cout << "[multiusrp.cpp] setParam failed: unknown exception" << std::endl; reportException(handler.dev->name, "setParam", "unknown exception"); }
}


ezsdr::String getParam(DeviceHandler handler, char const* key_, ulong keylen, uint8_t const* info, ulong infolen)
{
    try {
        Device* dev = handler.dev;
        std::string_view key(key_, keylen);
        nlohmann::json value;

        if(key == "wait_set_time_unknown_pps") {
            std::cout << "[multiusrp.cpp] wait_set_time_unknown_pps" << std::endl;
            // タスクは timemtx を排他で取るので，ロックを持たずに待つ
            dev->asyncTaskPool.waitAll();
            std::cout << "[multiusrp.cpp] end wait_set_time_unknown_pps" << std::endl;
        }
        else if(key != "set_time_unknown_pps_to_zero") {
            auto k = ezsdr::parseParamKey(key);
            if(!k) throw ezsdr::ParamReject(std::format("getParam: unknown key '{}'", key));
            auto targets = pickChannels(*dev, *k, nullptr, key, "getParam");

            std::shared_lock<std::shared_mutex> lock(dev->timemtx);
            auto& u = *dev->usrp;
            value = nlohmann::json::object();
            for(auto& [ch, cfg]: targets)
                value[std::to_string(ch)] = readParam(u, ch, *k);
        }

        return ezsdr::createString(value.dump());
    }
    catch(ezsdr::ParamReject const& e) { reportFailure(ezsdr::COMMAND_REJECTED, handler.dev->name, "[multiusrp.cpp] ", e.what()); }
    catch(std::exception const& e) { std::cout << "[multiusrp.cpp] getParam failed: " << e.what() << std::endl; reportException(handler.dev->name, "getParam", e.what()); }
    catch(...) { std::cout << "[multiusrp.cpp] getParam failed: unknown exception" << std::endl; reportException(handler.dev->name, "getParam", "unknown exception"); }
    // 失敗の経路でも例外を出さない．空のStringはD側もC++側も空文字列として扱う
    try { return ezsdr::createString("null"); } catch(...) { return ezsdr::String{}; }
}


void beginBurstTransmitImplUnsafe(TxStreamerHandler handler, uint8_t const* optArgs, uint64_t optArgsLength)
{
    auto streamer = handler.streamer;

    streamer->md.start_of_burst = true;
    streamer->md.end_of_burst = false;

    // std::cout << "optArgsLength = " << optArgsLength << std::endl;

    forEachOptArg(optArgs, optArgsLength, [&](uint32_t tag, uint8_t const* p, uint64_t plen){
        std::cout << "tagid = " << tag << std::endl;
        if(tag == CommandTimeInfo::tag && plen == sizeof(CommandTimeInfo)) {
            CommandTimeInfo info = *reinterpret_cast<CommandTimeInfo const*>(p);
            streamer->md.has_time_spec = true;
            streamer->md.time_spec = uhd::time_spec_t(info.nsecs / 1000000000LL, (info.nsecs % 1000000000LL)/1e9);
            std::cout << "[multiusrp.cpp] Transmit streaming will be start at " << info.nsecs << "[nsecs]." << std::endl;
        }
    });
}


void endBurstTransmitImplUnsafe(TxStreamerHandler handler)
{
    auto streamer = handler.streamer;

    streamer->md.has_time_spec = false;
    streamer->md.start_of_burst = false;
    streamer->md.end_of_burst = true;
    streamer->streamer->send(streamer->buffptrs, 0, streamer->md);
    streamer->md.end_of_burst = false;
    ezsdr::drainTxAsync(*streamer->streamer, streamer->asyncSource.c_str(), streamer->asyncPoller, true, streamer->asyncShared);
}


uint64_t burstTransmitImplUnsafe(TxStreamerHandler handler, void const* const* signals, uint64_t sample_size, uint64_t num_samples)
{
    auto streamer = handler.streamer;

    for(size_t i = 0; i < streamer->buffptrs.size(); ++i)
        streamer->buffptrs[i] = reinterpret_cast<std::complex<float> const*>(signals[i]);

    uint64_t num;
    if(streamer->md.has_time_spec) {
        // std::shared_lock<std::shared_mutex> lock(streamer->dev->timemtx);
        num = streamer->streamer->send(streamer->buffptrs, num_samples, streamer->md, 10.0);
    } else {
        num = streamer->streamer->send(streamer->buffptrs, num_samples, streamer->md, 10.0);
    }
    ezsdr::drainTxAsync(*streamer->streamer, streamer->asyncSource.c_str(), streamer->asyncPoller, false, streamer->asyncShared);

    if(num > 0) {
        streamer->md.has_time_spec = false;
        streamer->md.start_of_burst = false;
    } else {
        std::cout << "[tx_burst.cpp] Cannot transmit from USRP" << std::endl;
        ezsdrReportError(ezsdr::TX_SEND_FAILED, streamer->name.c_str(), "send() returned 0 samples (timeout or error)");
    }
    return num;
}


void startContinuousReceiveImplUnsafe(RxStreamerHandler handler, uint8_t const* optArgs, uint64_t optArgsLength)
{
    // setup streaming
    uhd::stream_cmd_t stream_cmd(uhd::stream_cmd_t::STREAM_MODE_START_CONTINUOUS);
    stream_cmd.num_samps  = 0;
    stream_cmd.stream_now = true;
    uhd::time_spec_t t0(0.0);

    // std::cout << "optArgsLength = " << optArgsLength << std::endl;

    forEachOptArg(optArgs, optArgsLength, [&](uint32_t tag, uint8_t const* p, uint64_t plen){
        if(tag == CommandTimeInfo::tag && plen == sizeof(CommandTimeInfo)) {
            CommandTimeInfo info = *reinterpret_cast<CommandTimeInfo const*>(p);
            stream_cmd.stream_now = false;
            stream_cmd.time_spec = uhd::time_spec_t(info.nsecs / 1000000000LL, (info.nsecs % 1000000000LL)/1e9);
            t0 = stream_cmd.time_spec;
            std::cout << "[multiusrp.cpp] Receive streaming will be start at " << info.nsecs << "[nsecs]." << std::endl;
        }
    });

    auto& usrp = handler.streamer->dev->usrp;
    if(!stream_cmd.stream_now && handler.streamer->rfnocBased) {
        auto s = handler.streamer;
        double skew = 0;
        s->primer.prime(*s->streamer, stream_cmd.time_spec, [&]{ return ezsdr::latestTime(s->mboards, [&](size_t m){ return usrp->get_time_now(m); }, &skew); }, [&]{ return usrp->get_rx_rate(s->firstChannel); }, ezsdr::elementSize(s->elementType), &skew);
    }
    handler.streamer->grid.onStart(stream_cmd.stream_now, t0, usrp->get_master_clock_rate(handler.streamer->mboard));

    if(stream_cmd.stream_now) {
        handler.streamer->streamer->issue_stream_cmd(stream_cmd);
    } else {
        // std::shared_lock<std::shared_mutex> lock(handler.streamer->dev->timemtx);
        handler.streamer->streamer->issue_stream_cmd(stream_cmd);
    }
}


bool stopContinuousReceiveImplUnsafe(RxStreamerHandler handler, bool bounded)
{
    handler.streamer->grid.onStop();
    uhd::stream_cmd_t stream_cmd(uhd::stream_cmd_t::STREAM_MODE_STOP_CONTINUOUS);
    handler.streamer->streamer->issue_stream_cmd(stream_cmd);

    // 試験（err_bench E2e）用：STOP を発行した時点の装置時刻（捨て読みの前）
    try { std::cout << "[rx_grid] stop issued at device time " << handler.streamer->dev->usrp->get_time_now(handler.streamer->mboard).get_real_secs() << " s" << std::endl; } catch(...) {}

    // バッファーに溜まっている受信データを破棄する
    // ref_vectorに入れ子のvectorを渡すとポインタとして読まれるので，1本のバイト列と各チャネルのポインタで渡す（#17）
    size_t numSamples = 128;
    const size_t elemSize = ezsdr::elementSize(handler.streamer->elementType);
    std::vector<uint8_t> rembuf(handler.streamer->numChannel * numSamples * elemSize);
    std::vector<void*> rembufs(handler.streamer->numChannel);
    for(size_t i = 0; i < handler.streamer->numChannel; ++i)
        rembufs[i] = rembuf.data() + i * numSamples * elemSize;

    // 溜まっていたlateの通知も，ここで読んで消す（0サンプルでも，lateなら続けて本当のタイムアウトまで読む）
    size_t num = 0;
    uint64_t drained = 0;
    uint64_t events = 0;       // タイムアウト以外の通知（overflow，late など）の数
    // overflow などの通知があっても，本当のタイムアウト（0サンプル）まで読み続ける．
    // 読み続けて終わらないのを防ぐため，回数（10000回）と，bounded のときは経過時間（1秒）に上限を付ける．上限で抜けたら，旧データが残っているので false を返す
    const char* endReason = "count limit";
    const auto drainStart = std::chrono::steady_clock::now();
    for(int i = 0; i < 10000; ++i) {
        num = handler.streamer->streamer->recv(rembufs, numSamples, handler.streamer->md, 0.1);
        handler.streamer->primer.onRecv(handler.streamer->md, num);
        drained += num;
        const auto ec = handler.streamer->md.error_code;
        if(ec != uhd::rx_metadata_t::ERROR_CODE_NONE && ec != uhd::rx_metadata_t::ERROR_CODE_TIMEOUT) ++events;
        if(num == 0 && ec == uhd::rx_metadata_t::ERROR_CODE_TIMEOUT) { endReason = "timeout"; break; }
        if(bounded && std::chrono::steady_clock::now() - drainStart > std::chrono::seconds(1)) { endReason = "time limit"; break; }
    }
    const bool drainedAll = std::string(endReason) == "timeout";
    handler.streamer->grid.onStop();
    // 利用者の STOP の失敗は記録して，コントローラに「分からない」状態にさせる（再予約の STOP の失敗は D 側が記録する）
    if(!drainedAll && !bounded)
        ezsdrReportError(ezsdr::DEVICE_ERROR, handler.streamer->name.c_str(), "stop: the old data was not drained within 10000 reads; reception may still be running");

    // 試験（err_bench E2e）用：STOPが済んだ装置の時刻と，捨てたサンプル数
    try {
        std::cout << "[rx_grid] stop completed at device time " << handler.streamer->dev->usrp->get_time_now(handler.streamer->mboard).get_real_secs() << " s, drained " << drained << " samples, " << events << " events, ended by " << endReason << std::endl;
    } catch(...) { std::cout << "[rx_grid] stop completed (device time unavailable), drained " << drained << " samples, " << events << " events, ended by " << endReason << std::endl; }
    return drainedAll;
}


uint64_t continuousReceiveImplUnsafe(RxStreamerHandler handler, void** buffptr, uint64_t sizeofElement, uint64_t numSamples)
{
    uhd::ref_vector<void*> buf(buffptr, handler.streamer->numChannel);
    auto streamer = handler.streamer;
    // 時刻つきの開始を待つ間は0.1秒．UHDは待ち時間が切れてからlate commandを返すので，10秒だと検出が10秒遅れる
    uint64_t num = streamer->streamer->recv(buf, numSamples, streamer->md, streamer->grid.pending ? 0.1 : 10.0);
    if(num > 0) streamer->grid.onSamples(streamer->md);
    streamer->primer.onRecv(streamer->md, num);

    // 前の開始の古いlate通知は無視する（今の予約の時刻より前の通知，または時刻つきの開始を待っていないとき）
    if(streamer->md.error_code == uhd::rx_metadata_t::ERROR_CODE_LATE_COMMAND && !streamer->grid.pending) {
        std::cout << "[multiusrp.cpp] Ignored a stale late command notification (no timed start is pending)" << std::endl;
        return num;     // 時刻つきの開始を待っていない（前の開始の古い通知）．時刻を照会するまでもなく無視する
    }
    if(streamer->md.error_code == uhd::rx_metadata_t::ERROR_CODE_LATE_COMMAND) {
        bool current = true;    // 予約待ちの本物のlateは，時刻の照会に失敗しても消さない
        try { current = streamer->grid.lateIsCurrent(true, ezsdr::latestTime(streamer->mboards, [&](size_t m){ return streamer->dev->usrp->get_time_now(m); })); }
        catch(std::exception const& e) { std::cout << "[multiusrp.cpp] Cannot read the device time to check the late command (" << e.what() << "); treating it as current" << std::endl; }
        catch(...) { std::cout << "[multiusrp.cpp] Cannot read the device time to check the late command; treating it as current" << std::endl; }
        if(!current) {
            std::cout << "[multiusrp.cpp] Ignored a stale late command notification" << std::endl;
            return num;
        }
    }

    // overflowは毎秒数千回起きうるので，確保しない固定の文字列で記録する．timeoutは記録しない
    // late commandは記録しない．D側が格子の時刻に予約し直し，始まったときに1件記録する（rx_grid.hpp）
    switch(streamer->md.error_code) {
    case uhd::rx_metadata_t::ERROR_CODE_NONE:
    case uhd::rx_metadata_t::ERROR_CODE_TIMEOUT:
        break;
    case uhd::rx_metadata_t::ERROR_CODE_OVERFLOW:
        // 記録だけ．確保も出力もしない（UHDが'O'を出す）
        ezsdrReportError(ezsdr::RX_OVERFLOW, streamer->name.c_str(), "overflow (samples were dropped)"); break;
    case uhd::rx_metadata_t::ERROR_CODE_LATE_COMMAND:
        std::cout << "[multiusrp.cpp] Receive error: " << streamer->md.to_pp_string() << std::endl;
        return UINT64_MAX;
    default:
        std::cout << "[multiusrp.cpp] Receive error: " << streamer->md.to_pp_string() << std::endl;
        try { ezsdrReportError(ezsdr::RX_ERROR, streamer->name.c_str(), streamer->md.strerror().c_str()); } catch(...) {}
    }
    return num;
}


bool gridPeriodImplUnsafe(RxStreamerHandler handler, uint64_t alignSize, double* tickRate, int64_t* stepTicks)
{
    auto s = handler.streamer;
    auto& usrp = s->dev->usrp;
    *tickRate = usrp->get_master_clock_rate(s->mboard);
    return ezsdr::RxGrid::period(*tickRate, usrp->get_rx_rate(s->firstChannel), alignSize, *stepTicks);
}


uint64_t nextGridIndexImplUnsafe(RxStreamerHandler handler, uint64_t alignSize, double marginSec)
{
    auto s = handler.streamer;
    auto& usrp = s->dev->usrp;
    return s->grid.nextIndex(ezsdr::latestTime(s->mboards, [&](size_t m){ return usrp->get_time_now(m); }), usrp->get_master_clock_rate(s->mboard), usrp->get_rx_rate(s->firstChannel), alignSize, marginSec);
}


void restartOnGridImplUnsafe(RxStreamerHandler handler, uint64_t alignSize, uint64_t k)
{
    auto s = handler.streamer;
    auto& usrp = s->dev->usrp;
    uhd::stream_cmd_t cmd(uhd::stream_cmd_t::STREAM_MODE_START_CONTINUOUS);
    cmd.num_samps = 0;
    cmd.stream_now = false;
    cmd.time_spec = s->grid.onRestart(usrp->get_master_clock_rate(s->mboard), usrp->get_rx_rate(s->firstChannel), alignSize, k);
    s->streamer->issue_stream_cmd(cmd);
}


// ここから下が，D側から呼ばれる実行時の入口．D側はnothrowなので，例外は必ずここで止める

#define EZSDR_GUARD(NAME, SRC, CALL) \
    try { CALL; } \
    catch(std::exception const& e) { std::cout << "[multiusrp.cpp] " NAME " failed: " << e.what() << std::endl; reportException(SRC, NAME, e.what()); } \
    catch(...) { std::cout << "[multiusrp.cpp] " NAME " failed: unknown exception" << std::endl; reportException(SRC, NAME, "unknown exception"); }

void beginBurstTransmitImpl(TxStreamerHandler handler, uint8_t const* optArgs, uint64_t optArgsLength)
{
    EZSDR_GUARD("beginBurstTransmit", handler.streamer->name, beginBurstTransmitImplUnsafe(handler, optArgs, optArgsLength));
}

void endBurstTransmitImpl(TxStreamerHandler handler)
{
    EZSDR_GUARD("endBurstTransmit", handler.streamer->name, endBurstTransmitImplUnsafe(handler));
}

uint64_t burstTransmitImpl(TxStreamerHandler handler, void const* const* signals, uint64_t sample_size, uint64_t num_samples)
{
    EZSDR_GUARD("burstTransmit", handler.streamer->name, return burstTransmitImplUnsafe(handler, signals, sample_size, num_samples));
    // D側のループは即座に再試行するので，例外が続いてもログとCPUを食い潰さないよう待つ
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
    return 0;
}

void startContinuousReceiveImpl(RxStreamerHandler handler, uint8_t const* optArgs, uint64_t optArgsLength)
{
    EZSDR_GUARD("startContinuousReceive", handler.streamer->name, startContinuousReceiveImplUnsafe(handler, optArgs, optArgsLength));
}

bool stopContinuousReceiveImpl(RxStreamerHandler handler, bool bounded)
{
    EZSDR_GUARD("stopContinuousReceive", handler.streamer->name, return stopContinuousReceiveImplUnsafe(handler, bounded));
    return false;
}

bool gridPeriodImpl(RxStreamerHandler handler, uint64_t alignSize, double* tickRate, int64_t* stepTicks)
{
    EZSDR_GUARD("gridPeriod", handler.streamer->name, return gridPeriodImplUnsafe(handler, alignSize, tickRate, stepTicks));
    return false;
}

// 直前の continuousReceiveImpl で受け取った先頭のサンプルの刻み．時刻が無ければ false（サンプルを受け取った読みの直後に呼ぶ）
bool lastRxTickImpl(RxStreamerHandler handler, double tickRate, int64_t* tick)
{
    auto const& md = handler.streamer->md;
    if(!md.has_time_spec) return false;
    *tick = md.time_spec.to_ticks(tickRate);
    return true;
}

bool takeFirstSampleImpl(RxStreamerHandler handler, GridStart* info)
{
    return handler.streamer->grid.takeFirst(*info);
}

uint64_t continuousReceiveImpl(RxStreamerHandler handler, void** buffptr, uint64_t sizeofElement, uint64_t numSamples)
{
    EZSDR_GUARD("continuousReceive", handler.streamer->name, return continuousReceiveImplUnsafe(handler, buffptr, sizeofElement, numSamples));
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
    return 0;
}

uint64_t nextGridIndexImpl(RxStreamerHandler handler, uint64_t alignSize, double marginSec)
{
    EZSDR_GUARD("nextGridIndex", handler.streamer->name, return nextGridIndexImplUnsafe(handler, alignSize, marginSec));
    return UINT64_MAX;
}

bool restartOnGridImpl(RxStreamerHandler handler, uint64_t alignSize, uint64_t k)
{
    EZSDR_GUARD("restartOnGrid", handler.streamer->name, restartOnGridImplUnsafe(handler, alignSize, k); return true);
    return false;
}

#undef EZSDR_GUARD


}
