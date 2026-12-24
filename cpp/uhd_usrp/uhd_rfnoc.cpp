// Reference: https://github.com/EttusResearch/uhd/blob/master/host/examples/rfnoc_replay_samples_from_file.cpp

#include <uhd/rfnoc/block_id.hpp>
#include <uhd/rfnoc/duc_block_control.hpp>
#include <uhd/rfnoc/ddc_block_control.hpp>
#include <uhd/rfnoc/mb_controller.hpp>
#include <uhd/rfnoc/radio_control.hpp>
#include <uhd/rfnoc/replay_block_control.hpp>
#include <uhd/rfnoc_graph.hpp>
#include <uhd/types/tune_request.hpp>
#include <uhd/types/metadata.hpp>
#include <uhd/utils/graph_utils.hpp>
#include <uhd/utils/math.hpp>
#include <string>
#include <memory>
#include <format>
#include <nlohmann/json.hpp>
#include <chrono>
#include <algorithm>
#include <sstream>
#include <map>

#include "../string.hpp"
#include "../asynctaskpool.hpp"
#include "../txasync.hpp"
#include "../spinlock.hpp"
#include "../ezsdr_enums.hpp"
#include "../errlog.hpp"
#include "rx_grid.hpp"
#include "param_value.hpp"

using namespace std::chrono_literals;

namespace uhd_rfnoc
{

using ezsdr::reportFailure;
using ezsdr::reportException;
using ezsdr::cat;


// ブロックについて，使用されているポート番号とインデックスの対応表を取得する
// たとえば，ポート0,2,3が使用されている場合，{0:0,2:1,3:2}を返す
std::map<uint32_t, uint32_t> getUsedPortToIndex(uhd::rfnoc::rfnoc_graph::sptr graph, uhd::rfnoc::block_id_t const& block_id)
{
    std::map<uint32_t, uint32_t> port_usage;
    uint32_t max_ports = 0;
    for (const auto& conn : graph->enumerate_active_connections()) {
        uhd::rfnoc::block_id_t src_block_id(conn.src_blockid);
        if(src_block_id == block_id) {
            port_usage[conn.src_port]++;
            max_ports = std::max(max_ports, static_cast<uint32_t>(conn.src_port));
        }

        uhd::rfnoc::block_id_t dst_block_id(conn.dst_blockid);
        if(dst_block_id == block_id) {
            port_usage[conn.dst_port]++;
            max_ports = std::max(max_ports, static_cast<uint32_t>(conn.dst_port));
        }
    }

    std::map<uint32_t, uint32_t> port_to_index;
    uint32_t index = 0;
    for(uint32_t port = 0; port <= max_ports; ++port) {
        if(port_usage.find(port) != port_usage.end()) {
            port_to_index[port] = index++;
        }
    }

    return port_to_index;
}


struct BlockAndPort
{
    uhd::rfnoc::block_id_t id;
    uint32_t port;
};


BlockAndPort parseBlockAndPort(std::string const& str)
{
    BlockAndPort bap;
    auto pos = str.find(':');
    if (pos == std::string::npos) {
        bap.id = uhd::rfnoc::block_id_t(str);
        bap.port = 0;
    } else {
        bap.id = uhd::rfnoc::block_id_t(str.substr(0, pos));
        bap.port = std::stoul(str.substr(pos + 1));
    }

    return bap;
}


static inline std::string trim(const std::string& s) {
    auto start = s.find_first_not_of(" \t");
    auto end   = s.find_last_not_of(" \t");
    if (start == std::string::npos) return "";
    return s.substr(start, end - start + 1);
}


std::array<BlockAndPort, 2> parseConnection(std::string const& str)
{
    auto pos = str.find("=>");
    if (pos == std::string::npos) {
        throw std::runtime_error("Invalid connection string: " + str);
    }
    std::array<BlockAndPort, 2> result;
    result[0] = parseBlockAndPort(trim(str.substr(0, pos)));
    result[1] = parseBlockAndPort(trim(str.substr(pos + 2)));
    return result;
}



std::optional<uhd::rfnoc::block_id_t> find_block(
    uhd::rfnoc::rfnoc_graph::sptr graph,
    std::string const& neighbor_block_id,
    uint32_t neighbor_block_port,
    std::string const& target_block_type
)
{
    auto edges = graph->enumerate_active_connections();
    for (auto& edge : edges) {
        if(edge.src_blockid == neighbor_block_id && edge.src_port == neighbor_block_port) {
            auto blockid = uhd::rfnoc::block_id_t(edge.dst_blockid);
            if (blockid.match(target_block_type)) {
                return blockid;
            }
        }

        if(edge.dst_blockid == neighbor_block_id && edge.dst_port == neighbor_block_port) {
            auto blockid = uhd::rfnoc::block_id_t(edge.src_blockid);
            if (blockid.match(target_block_type)) {
                return blockid;
            }
        }
    }

    return std::nullopt;
}


// Replayブロックのメモリを使用中のポート数で等分し，指定ポートの領域（先頭アドレスと大きさ）を返す
std::pair<uint64_t, uint64_t> getReplayRegion(uhd::rfnoc::rfnoc_graph::sptr graph, uhd::rfnoc::replay_block_control::sptr ctrl, BlockAndPort const& bap)
{
    auto port_to_index = getUsedPortToIndex(graph, bap.id);
    uint64_t stride = ctrl->get_mem_size() / port_to_index.size();
    return {stride * port_to_index[bap.port], stride};
}




// startから上流をたどり，RadioとDDCを探す．startがRadioやDDCそのものでもよい．DDCは最も上流のものを返し，無ければnullptr
// 見つからなければ例外
struct UpstreamRadio
{
    uhd::rfnoc::radio_control::sptr radio;
    size_t radio_chan = 0;
    uhd::rfnoc::ddc_block_control::sptr ddc;
    size_t ddc_chan = 0;
};

UpstreamRadio findUpstreamRadio(uhd::rfnoc::rfnoc_graph::sptr graph, BlockAndPort const& start)
{
    UpstreamRadio r;
    BlockAndPort cur = start;
    for(size_t hop = 0; ; ++hop) {
        if(cur.id.match("Radio")) break;
        if(cur.id.match("DDC")) {
            r.ddc = graph->get_block<uhd::rfnoc::ddc_block_control>(cur.id);
            r.ddc_chan = cur.port;
        }

        auto edges = graph->enumerate_active_connections();
        auto it = std::find_if(edges.begin(), edges.end(), [&](auto const& e){
            return uhd::rfnoc::block_id_t(e.dst_blockid) == cur.id && e.dst_port == cur.port;
        });
        if(hop > 8 || it == edges.end())
            throw std::runtime_error(std::format("No Radio is connected to {}:{}. Connect it in \"connections\".", start.id.to_string(), start.port));

        cur = BlockAndPort{uhd::rfnoc::block_id_t(it->src_blockid), static_cast<uint32_t>(it->src_port)};
    }
    r.radio = graph->get_block<uhd::rfnoc::radio_control>(cur.id);
    r.radio_chan = cur.port;
    return r;
}


// startから下流をたどり，Radio のポートを返す．分岐がある（出力が複数のブロック）か，8 段を超えるか，つながっていなければ無し．
// duc には途中の最初の DUC のポートを入れる
std::optional<BlockAndPort> findDownstreamRadio(uhd::rfnoc::rfnoc_graph::sptr graph, BlockAndPort cur, std::optional<BlockAndPort>* duc = nullptr)
{
    for(size_t hop = 0; hop <= 8; ++hop) {
        if(cur.id.match("Radio")) return cur;
        if(cur.id.match("SplitStream")) break;
        if(cur.id.match("DUC") && duc && !*duc) *duc = cur;

        auto edges = graph->enumerate_active_connections();
        auto it = std::find_if(edges.begin(), edges.end(), [&](auto const& e){
            return uhd::rfnoc::block_id_t(e.src_blockid) == cur.id && e.src_port == cur.port;
        });
        if(it == edges.end()) break;
        cur = BlockAndPort{uhd::rfnoc::block_id_t(it->dst_blockid), static_cast<uint32_t>(it->dst_port)};
    }
    return std::nullopt;
}


// チャネルのサンプルのレート（DUC の入力，無ければ Radio）．たどれなければ 0
double downstreamRate(uhd::rfnoc::rfnoc_graph::sptr graph, BlockAndPort cur)
{
    std::optional<BlockAndPort> duc;
    auto radio = findDownstreamRadio(graph, cur, &duc);
    if(duc) return graph->get_block<uhd::rfnoc::duc_block_control>(duc->id)->get_input_rate(duc->port);
    return radio ? graph->get_block<uhd::rfnoc::radio_control>(radio->id)->get_rate() : 0;
}


// setParam・getParam の対象の Radio のポート．label は設定の "for" に書かれた文字列（getParam のキー）
struct RadioTarget
{
    std::string label;
    BlockAndPort bap;
};


struct Device;


struct Streamer
{
    Device* dev = nullptr;
    // チャネルごとの SET_PARAM の対象．Radio をたどれないか，起動時にその向きに設定していないポートは無し
    std::vector<std::optional<RadioTarget>> radios;
    uhd::rfnoc::rfnoc_graph::sptr rateGraph;    // レートをたどるグラフと，チャネルごとの出発点（ストリーマーがつないだブロック）
    std::vector<BlockAndPort> ends;
    std::string name;   // "{Device}:{TX|RX}:{Index}"。エラー記録の出どころ
    virtual ~Streamer() = default;
};


struct TxReplayStreamer : Streamer
{
    int num_channels;
    ezsdr::StreamerElementType elementType;
    uhd::tx_streamer::sptr streamer;
    std::vector<uhd::rfnoc::replay_block_control::sptr> replay_ctrl;
    std::vector<uint32_t> replay_chan;

    std::vector<uint32_t> replay_buff_addr;
    std::vector<uint32_t> replay_buff_size;
    std::vector<uint64_t> replay_region_size;   // 各ポートの領域の大きさ [byte]

    uhd::time_spec_t time_spec;


    // 待ちを諦めるまでの時間．実機で確かめるまでの推測値
    static constexpr auto replayWaitTimeout = std::chrono::seconds(5);

    uint64_t setTransmitSignal(void const* const* signals, uint64_t sample_size, uint64_t num_samples)
    {
        // 断る・失敗する・例外が出るのどれでも，前の信号を送らないよう先に0にする
        std::fill(this->replay_buff_size.begin(), this->replay_buff_size.end(), 0u);
        std::vector<uint32_t> new_sizes(this->num_channels, 0);

        // 領域を超えると隣のポート（受信のReplay）の領域を壊すので断る
        for(uint32_t i = 0; i < this->num_channels; ++i) {
            if(num_samples * sample_size > this->replay_region_size[i]) {
                reportFailure(ezsdr::TX_SIGNAL_REJECTED, this->name, "[uhd_rfnoc.cpp] ",
                    cat("Replay TX signal is too large: ", num_samples * sample_size, " bytes > region ", this->replay_region_size[i], " bytes (channel ", i, ")"));
                return 0;
            }
            // 語の倍数でないとrecord()が例外を投げる．詰め物をすると繰り返しの周期が変わるので断る
            const size_t word = this->replay_ctrl[i]->get_word_size();
            if((num_samples * sample_size) % word != 0) {
                reportFailure(ezsdr::TX_SIGNAL_REJECTED, this->name, "[uhd_rfnoc.cpp] ",
                    cat("Replay TX signal length must be a multiple of the Replay word: ", num_samples * sample_size,
                        " bytes is not a multiple of ", word, " bytes (channel ", i, ")"));
                return 0;
            }
        }

        // 空にする待ちは全チャネルを通して一つの期限にする
        const auto empty_start = std::chrono::steady_clock::now();
        for(uint32_t i = 0; i < this->num_channels; ++i) {
            const size_t replay_word_size = this->replay_ctrl[i]->get_word_size(); // Size of words used by replay block

            // Calculate the number of 64-bit words and samples to replay
            size_t words_to_replay = (num_samples * sample_size) / replay_word_size;
            size_t samples_to_replay = num_samples;

            /************************************************************************
            * Configure replay block
            ***********************************************************************/
            // Configure a buffer in the on-board memory at address 0 that's equal in
            // size to the file we want to play back (rounded down to a multiple of
            // 64-bit words). Note that it is allowed to playback a different size or
            // location from what was recorded.
            uint32_t replay_buff_size = samples_to_replay * sample_size;
            this->replay_ctrl[i]->record(this->replay_buff_addr[i], replay_buff_size, this->replay_chan[i]);
            new_sizes[i] = replay_buff_size;

            // Display replay configuration
            std::cout << "Replay file size:     " << replay_buff_size << " bytes (" << words_to_replay
                << " qwords, " << samples_to_replay << " samples)" << std::endl;

            std::cout << "Record base address:  0x" << std::hex
                << this->replay_ctrl[i]->get_record_offset(this->replay_chan[i]) << std::dec << std::endl;
            std::cout << "Record buffer size:   " << this->replay_ctrl[i]->get_record_size(this->replay_chan[i])
                << " bytes" << std::endl;
            std::cout << "Record fullness:      " << this->replay_ctrl[i]->get_record_fullness(this->replay_chan[i])
                << " bytes" << std::endl
                << std::endl;

            // Restart record buffer repeatedly until no new data appears on the Replay
            // block's input. This will flush any data that was buffered on the input.
            uint32_t fullness;
            std::cout << "Emptying record buffer..." << std::endl;
            do {
                this->replay_ctrl[i]->record_restart(this->replay_chan[i]);

                // Make sure the record buffer doesn't start to fill again
                auto start_time = std::chrono::steady_clock::now();
                do {
                    fullness = this->replay_ctrl[i]->get_record_fullness(this->replay_chan[i]);
                    if (fullness != 0)
                        break;
                } while (start_time + 250ms > std::chrono::steady_clock::now());

                if (std::chrono::steady_clock::now() - empty_start > replayWaitTimeout) {
                    reportFailure(ezsdr::TX_SIGNAL_REJECTED, this->name, "ERROR: ",
                        cat("Replay record buffer did not become empty within ", replayWaitTimeout.count(), " s in total (channel ", i, ")"));
                    return 0;
                }
            } while (fullness);
            std::cout << "Record fullness:      " << this->replay_ctrl[i]->get_record_fullness(this->replay_chan[i])
                << " bytes" << std::endl
                << std::endl;
        }

        /************************************************************************
        * Send data to replay (== record the data)
        ***********************************************************************/
        std::cout << "Sending data to be recorded..." << std::endl;
        uhd::tx_metadata_t tx_md;
        tx_md.start_of_burst = true;
        tx_md.end_of_burst   = true;
        // We use a very big timeout here, any network buffering issue etc. is not
        // a problem for this application, and we want to upload all the data in one
        // send() call.
        std::vector<void const*> buffs(this->num_channels);
        for(uint32_t i = 0; i < this->num_channels; ++i)
            buffs[i] = signals[i];

        size_t num_tx_samps = this->streamer->send(buffs, num_samples, tx_md, 5);
        if (num_tx_samps != num_samples) {
            reportFailure(ezsdr::TX_SIGNAL_REJECTED, this->name, "ERROR: ",
                cat("Unable to send ", num_samples, " samples (sent ", num_tx_samps, ")"));
            return 0;
        }

        /************************************************************************
        * Wait for data to be stored in on-board memory
        ***********************************************************************/
        std::cout << "Waiting for recording to complete..." << std::endl;
        std::vector<uint64_t> last_fullness(this->num_channels);
        std::vector<std::chrono::steady_clock::time_point> last_progress(this->num_channels, std::chrono::steady_clock::now());
        for(bool done = false; !done; ) {
            done = true;
            for(uint32_t i = 0; i < this->num_channels; ++i) {
                const uint64_t f = this->replay_ctrl[i]->get_record_fullness(this->replay_chan[i]);
                if (f > last_fullness[i]) {
                    last_fullness[i] = f;
                    last_progress[i] = std::chrono::steady_clock::now();
                }
                if (f >= new_sizes[i])
                    continue;
                done = false;
                if (std::chrono::steady_clock::now() - last_progress[i] > replayWaitTimeout) {
                    reportFailure(ezsdr::TX_SIGNAL_REJECTED, this->name, "ERROR: ",
                        cat("Replay recording stalled for ", replayWaitTimeout.count(), " s (channel ", i, ", expected ",
                            new_sizes[i], " bytes, fullness ", f, " bytes)"));
                    return 0;
                }
            }
            if (!done)
                std::this_thread::sleep_for(50ms);
        }
        for(uint32_t i = 0; i < this->num_channels; ++i) {
            size_t recorded_samples = this->replay_ctrl[i]->get_record_fullness(this->replay_chan[i]) / sample_size;
            std::cout << "Channel " << i << ": Recorded " << recorded_samples << " samples."
                << std::endl;
            
            if(recorded_samples != num_samples) {
                reportFailure(ezsdr::TX_SIGNAL_REJECTED, this->name, "ERROR: ",
                    cat("Unable to record ", num_samples, " samples (recorded ", recorded_samples, ")"));
                return 0;
            }
        }
        this->replay_buff_size = new_sizes;
        return num_tx_samps;
    }


    void startTransmit(uint8_t const* optArgs, uint64_t optArgsLength)
    {
        const bool repeat = true;
        this->time_spec = uhd::time_spec_t(0.0);    // play()はtime_specが0なら無視するので，デフォルト値を0にしておく

        forEachOptArg(optArgs, optArgsLength, [&](uint32_t tag, uint8_t const* p, uint64_t plen){
            std::cout << "tagid = " << tag << std::endl;
            if(tag == CommandTimeInfo::tag && plen == sizeof(CommandTimeInfo)) {
                CommandTimeInfo info = *reinterpret_cast<CommandTimeInfo const*>(p);
                this->time_spec = uhd::time_spec_t(info.nsecs / 1000000000LL, (info.nsecs % 1000000000LL)/1e9);
                std::cout << "[uhd_rfnoc.cpp] Transmit streaming will be start at " << info.nsecs << "[nsecs]." << std::endl;
            }
        });

        for(uint32_t i = 0; i < this->num_channels; ++i) {
            if(this->replay_buff_size[i] == 0) {
                reportFailure(ezsdr::TX_SIGNAL_REJECTED, this->name, "[uhd_rfnoc.cpp] ",
                    "Replay TX has no valid signal (the last setTransmitSignal was refused or failed); not starting. Stop the transmission, set a valid signal, then start it again.");
                return;
            }
        }

        for(uint32_t i = 0; i < this->num_channels; ++i) {
            this->replay_ctrl[i]->play(this->replay_buff_addr[i], this->replay_buff_size[i], this->replay_chan[i], time_spec, repeat);
            std::cout << "Started transmit on channel " << i << std::endl;
        }
    }


    void stopTransmit()
    {
        // 1チャネルの失敗で残りのチャネルの停止を飛ばさない．ループ内の記録は例外を外に出さず，文面は全チャネルを試したあとで組み立てる
        std::vector<std::pair<uint32_t, std::string>> failed;
        for(uint32_t i = 0; i < this->num_channels; ++i) {
            try { this->replay_ctrl[i]->stop(this->replay_chan[i]); }
            catch(std::exception const& e) { try { failed.emplace_back(i, e.what()); } catch(...) {} }
            catch(...) { try { failed.emplace_back(i, "unknown exception"); } catch(...) {} }
        }
        if(failed.empty()) return;
        // 記録簿は文面の先頭を残すので，失敗したチャネルの番号を先頭にまとめる
        std::string ids, details;
        for(auto const& [ch, what]: failed) {
            ids += (ids.empty() ? "" : ", ") + std::to_string(ch);
            details += " [channel " + std::to_string(ch) + ": " + what + "]";
        }
        std::string msg = "Replay stop failed on channel(s) " + ids + " of " + std::to_string(this->num_channels) + ".";
        if(failed.size() < this->num_channels) msg += " stop was sent to the other channels.";
        throw std::runtime_error(msg + details);
    }


    void checkError()
    {
        ezsdr::UnmarkedReports const unmarked;
        for(uint32_t i = 0; i < this->num_channels; ++i){
            uhd::async_metadata_t async_md;
            bool has_md = this->replay_ctrl[i]->get_play_async_metadata(async_md, 0);

            // EVENT_CODE_OKとEVENT_CODE_BURST_ACK以外はエラーとみなす
            // EVENT_CODE_OKは4.7では未実装のため、とりあえずEVENT_CODE_BURST_ACKのみを成功とみなす
            if(has_md && !(/*async_md.event_code == uhd::async_metadata_t::event_code_t::EVENT_CODE_OK*/ false || async_md.event_code == uhd::async_metadata_t::event_code_t::EVENT_CODE_BURST_ACK)) {
                std::cout << "[uhd_rfnoc.cpp] Transmit error. uhd::async_metadata_t.event_code = " << async_md.event_code
                << ", description = ";
                // UHDは1通知に1つの値を入れ，値は互いに異なる2の冪なので，ビット検査は等値比較と同じ結果になる
                using E = uhd::async_metadata_t;
                const int ev = static_cast<int>(async_md.event_code);
                const int64_t devNs = ezsdr::asyncDevNs(async_md);
                if(ev & (E::EVENT_CODE_UNDERFLOW | E::EVENT_CODE_UNDERFLOW_IN_PACKET))
                    ezsdrReportErrorAt(ezsdr::TX_UNDERFLOW, this->name.c_str(), "underflow (an internal send buffer has emptied)", devNs);
                if(ev & (E::EVENT_CODE_SEQ_ERROR | E::EVENT_CODE_SEQ_ERROR_IN_BURST))
                    ezsdrReportErrorAt(ezsdr::TX_SEQ_ERROR, this->name.c_str(), "sequence error (packet loss between host and device)", devNs);
                if(ev & E::EVENT_CODE_TIME_ERROR)
                    ezsdrReportErrorAt(ezsdr::TX_TIME_ERROR, this->name.c_str(), "time error (a packet had a time that was late)", devNs);
                if(!(ev & (E::EVENT_CODE_UNDERFLOW | E::EVENT_CODE_UNDERFLOW_IN_PACKET | E::EVENT_CODE_SEQ_ERROR
                           | E::EVENT_CODE_SEQ_ERROR_IN_BURST | E::EVENT_CODE_TIME_ERROR)))
                    ezsdrReportErrorAt(ezsdr::DEVICE_ERROR, this->name.c_str(), "unexpected asynchronous transmit event", devNs);
                // << async_md.to_pp_string()
                // << std::endl;

                // // to_pp_stringは4.7で未実装のため，自分でエラーコードを解釈して表示する
                // if(async_md.event_code & uhd::async_metadata_t::EVENT_CODE_BURST_ACK) {
                //     std::cout << "BURST_ACK(A burst was successfully transmitted.) ";
                // }
                if(async_md.event_code & uhd::async_metadata_t::EVENT_CODE_UNDERFLOW) {
                    std::cout << "UNDERFLOW(An internal send buffer has emptied.) ";
                }
                if(async_md.event_code & uhd::async_metadata_t::EVENT_CODE_SEQ_ERROR) {
                    std::cout << "SEQ_ERROR(Packet loss between host and device.) ";
                }
                if(async_md.event_code & uhd::async_metadata_t:: EVENT_CODE_TIME_ERROR) {
                    std::cout << "TIMEOUT(Packet had time that was late.) ";
                }
                if(async_md.event_code & uhd::async_metadata_t::EVENT_CODE_UNDERFLOW_IN_PACKET) {
                    std::cout << "UNDERFLOW_IN_PACKET(Underflow occurred inside a packet.) ";
                }
                if(async_md.event_code & uhd::async_metadata_t::EVENT_CODE_SEQ_ERROR_IN_BURST) {
                    std::cout << "SEQ_ERROR_IN_BURST(Packet loss within a burst.) ";
                }
                if(async_md.event_code & uhd::async_metadata_t::EVENT_CODE_USER_PAYLOAD) {
                    std::cout << "EVENT_CODE_USER_PAYLOAD(Some kind of custom user payload: ";
                    for (size_t i = 0; i < 4; ++i) {
                        std::cout << std::hex << static_cast<int>(async_md.user_payload[i]) << std::dec << ", ";
                    }
                    std::cout << ") ";
                }

                std::cout << std::endl;
            }
        }
    }
};


struct TxDefaultStreamer : Streamer
{
    uhd::tx_streamer::sptr streamer;
    std::vector<std::complex<float> const*> buffptrs;
    int numChannel;
    ezsdr::StreamerElementType elementType;

    bool has_time_spec;
    uhd::time_spec_t time_spec;
    uhd::tx_metadata_t md;
    ezsdr::TxAsyncPoller asyncPoller;


    void beginBurstTransmit(uint8_t const* optArgs, uint64_t optArgsLength)
    {
        this->md.start_of_burst = true;
        this->md.end_of_burst = false;

        forEachOptArg(optArgs, optArgsLength, [&](uint32_t tag, uint8_t const* p, uint64_t plen){
            std::cout << "tagid = " << tag << std::endl;
            if(tag == CommandTimeInfo::tag && plen == sizeof(CommandTimeInfo)) {
                CommandTimeInfo info = *reinterpret_cast<CommandTimeInfo const*>(p);
                this->md.has_time_spec = true;
                this->md.time_spec = uhd::time_spec_t(info.nsecs / 1000000000LL, (info.nsecs % 1000000000LL)/1e9);
                std::cout << "[uhd_rfnoc.cpp] Transmit streaming will be start at " << info.nsecs << "[nsecs]." << std::endl;
            }
        });
    }


    void endBurstTransmit()
    {
        this->md.has_time_spec = false;
        this->md.start_of_burst = false;
        this->md.end_of_burst = true;
        this->streamer->send(this->buffptrs, 0, this->md);
        this->md.end_of_burst = false;
        ezsdr::drainTxAsync(*this->streamer, this->name.c_str(), this->asyncPoller, true, false);
    }


    uint64_t burstTransmit(void const* const* signals, uint64_t sample_size, uint64_t num_samples)
    {
        for(size_t i = 0; i < this->buffptrs.size(); ++i)
            this->buffptrs[i] = reinterpret_cast<std::complex<float> const*>(signals[i]);

        uint64_t num;
        if(this->md.has_time_spec) {
            // std::shared_lock<std::shared_mutex> lock(streamer->dev->timemtx);
            num = this->streamer->send(this->buffptrs, num_samples, this->md, 10.0);
        } else {
            num = this->streamer->send(this->buffptrs, num_samples, this->md, 10.0);
        }
        ezsdr::drainTxAsync(*this->streamer, this->name.c_str(), this->asyncPoller, false, false);

        if(num > 0) {
            this->md.has_time_spec = false;
            this->md.start_of_burst = false;
        } else {
            std::cout << "[uhd_rfnoc.cpp] Cannot transmit from USRP" << std::endl;
            ezsdrReportError(ezsdr::TX_SEND_FAILED, this->name.c_str(), "send() returned 0 samples (timeout or error)");
        }
        return num;
    }
};


struct RxDefaultStreamer : Streamer
{
    // Device* dev;
    uhd::rx_streamer::sptr streamer;
    std::vector<std::complex<float> const*> buffptrs;
    int numChannel;
    ezsdr::StreamerElementType elementType;

    uhd::rx_metadata_t md;

    // late commandの後に格子の時刻へ予約し直すためのもの．Radioが見つからない構成ではradioはnullptrで，予約し直しはできない
    uhd::rfnoc::rfnoc_graph::sptr graph;
    uhd::rfnoc::radio_control::sptr radio;
    uhd::rfnoc::ddc_block_control::sptr ddc;
    size_t ddc_chan = 0;
    std::vector<size_t> mboards;    // 全チャネルの Radio のマザーボード．時刻はこの中の最も進んだもの（分からなければ 0 だけ）
    ezsdr::RxGrid grid;
    ezsdr::RxPrimer primer;

    // shortcut: 全チャネルのレートは0番目と同じとみなす．刻みのレートはRadioのレート（Replay受信と同じ）
    double tickRate() { return this->radio ? this->radio->get_rate() : 0.0; }
    double outRate() { return this->ddc ? this->ddc->get_output_rate(this->ddc_chan) : this->tickRate(); }


    uhd::time_spec_t timeNow(double* skew = nullptr)
    {
        return ezsdr::latestTime(this->mboards, [this](size_t m){ return this->graph->get_mb_controller(m)->get_timekeeper(0)->get_time_now(); }, skew);
    }


    // 格子の間隔が求められる（刻みのレートが出力のレートの整数倍）ときだけtrue．D側は，同じスレッドの全ストリーマーでこれが等しいときだけ予約し直す
    bool gridPeriod(uint64_t alignSize, double* tickRateOut, int64_t* stepTicks)
    {
        if(!this->radio) return false;
        *tickRateOut = this->tickRate();
        return ezsdr::RxGrid::period(*tickRateOut, this->outRate(), alignSize, *stepTicks);
    }


    uint64_t nextGridIndex(uint64_t alignSize, double marginSec)
    {
        if(!this->radio) return UINT64_MAX;
        return this->grid.nextIndex(this->timeNow(), this->tickRate(), this->outRate(), alignSize, marginSec);
    }


    void restartOnGrid(uint64_t alignSize, uint64_t k)
    {
        uhd::stream_cmd_t cmd(uhd::stream_cmd_t::STREAM_MODE_START_CONTINUOUS);
        cmd.num_samps = 0;
        cmd.stream_now = false;
        cmd.time_spec = this->grid.onRestart(this->tickRate(), this->outRate(), alignSize, k);
        this->streamer->issue_stream_cmd(cmd);
    }


    void startContinuousReceive(uint8_t const* optArgs, uint64_t optArgsLength)
    {
        // setup streaming
        uhd::stream_cmd_t stream_cmd(uhd::stream_cmd_t::STREAM_MODE_START_CONTINUOUS);
        stream_cmd.num_samps  = 0;
        stream_cmd.stream_now = true;
        uhd::time_spec_t t0(0.0);

        forEachOptArg(optArgs, optArgsLength, [&](uint32_t tag, uint8_t const* p, uint64_t plen){
            if(tag == CommandTimeInfo::tag && plen == sizeof(CommandTimeInfo)) {
                CommandTimeInfo info = *reinterpret_cast<CommandTimeInfo const*>(p);
                stream_cmd.stream_now = false;
                stream_cmd.time_spec = uhd::time_spec_t(info.nsecs / 1000000000LL, (info.nsecs % 1000000000LL)/1e9);
                t0 = stream_cmd.time_spec;
                std::cout << "[uhd_rfnoc.cpp] Receive streaming will be start at " << info.nsecs << "[nsecs]." << std::endl;
            }
        });

        if(!stream_cmd.stream_now) {
            double skew = 0;
            this->primer.prime(*this->streamer, stream_cmd.time_spec, [&]{ return this->timeNow(&skew); }, [this]{ return this->outRate(); }, ezsdr::elementSize(this->elementType), &skew);
        }

        this->grid.onStart(stream_cmd.stream_now, t0, this->tickRate());
        this->streamer->issue_stream_cmd(stream_cmd);
    }


    // 溜まっていた旧データを捨て切れたら true（回数か時間の上限で抜けたら false）
    // bounded：捨て読みに経過時間の上限（1秒）を付ける（再予約のための STOP だけ）．付けない STOP は，本当のタイムアウトまで読む（回数の上限だけ）
    bool stopContinuousReceive(bool bounded)
    {
        this->grid.onStop();
        uhd::stream_cmd_t stream_cmd(uhd::stream_cmd_t::STREAM_MODE_STOP_CONTINUOUS);
        this->streamer->issue_stream_cmd(stream_cmd);

        // 試験（err_bench E2e）用：STOP を発行した時点の装置時刻（捨て読みの前）
        try { std::cout << "[rx_grid] stop issued at device time " << this->timeNow().get_real_secs() << " s" << std::endl; } catch(...) {}

        // バッファーに溜まっている受信データを破棄する
        // ref_vectorに入れ子のvectorを渡すとポインタとして読まれるので，1本のバイト列と各チャネルのポインタで渡す
        size_t numSamples = 128;
        const size_t elemSize = ezsdr::elementSize(this->elementType);
        std::vector<uint8_t> rembuf(this->numChannel * numSamples * elemSize);
        std::vector<void*> rembufs(this->numChannel);
        for(size_t i = 0; i < this->numChannel; ++i)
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
            num = this->streamer->recv(rembufs, numSamples, this->md, 0.1);
            this->primer.onRecv(this->md, num);
            drained += num;
            const auto ec = this->md.error_code;
            if(ec != uhd::rx_metadata_t::ERROR_CODE_NONE && ec != uhd::rx_metadata_t::ERROR_CODE_TIMEOUT) ++events;
            if(num == 0 && ec == uhd::rx_metadata_t::ERROR_CODE_TIMEOUT) { endReason = "timeout"; break; }
            if(bounded && std::chrono::steady_clock::now() - drainStart > std::chrono::seconds(1)) { endReason = "time limit"; break; }
        }
        const bool drainedAll = std::string(endReason) == "timeout";
        this->grid.onStop();
        // 利用者の STOP の失敗は記録して，コントローラに「分からない」状態にさせる（再予約の STOP の失敗は D 側が記録する）
        if(!drainedAll && !bounded)
            ezsdrReportError(ezsdr::DEVICE_ERROR, this->name.c_str(), "stop: the old data was not drained within 10000 reads; reception may still be running");

        // 試験（err_bench E2e）用：STOPが済んだ装置の時刻と，捨てたサンプル数
        try {
            std::cout << "[rx_grid] stop completed at device time " << this->timeNow().get_real_secs() << " s, drained " << drained << " samples, " << events << " events, ended by " << endReason << std::endl;
        } catch(...) { std::cout << "[rx_grid] stop completed (device time unavailable), drained " << drained << " samples, " << events << " events, ended by " << endReason << std::endl; }
        return drainedAll;
    }


    uint64_t continuousReceive(void** buffptr, uint64_t sizeofElement, uint64_t numSamples)
    {
        uhd::ref_vector<void*> buf(buffptr, this->numChannel);
        uint64_t num = this->streamer->recv(buf, numSamples, this->md, 0.1);
        if(num > 0) this->grid.onSamples(this->md);
        this->primer.onRecv(this->md, num);

        // 前の開始の古いlate通知は無視する（今の予約の時刻より前の通知，または時刻つきの開始を待っていないとき）
        bool late = this->md.error_code == uhd::rx_metadata_t::ERROR_CODE_LATE_COMMAND;
        if(late && !this->grid.pending) {   // 時刻つきの開始を待っていない（前の開始の古い通知）．時刻を照会するまでもなく無視する
            std::cout << "[uhd_rfnoc.cpp] Ignored a stale late command notification (no timed start is pending)" << std::endl;
            return num;
        }
        if(late) {
            bool current = true;    // 予約待ちの本物のlateは，時刻の照会に失敗しても消さない
            try { current = this->grid.lateIsCurrent(this->radio != nullptr, this->radio ? this->timeNow() : uhd::time_spec_t(0.0)); }
            catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] Cannot read the device time to check the late command (" << e.what() << "); treating it as current" << std::endl; }
            catch(...) { std::cout << "[uhd_rfnoc.cpp] Cannot read the device time to check the late command; treating it as current" << std::endl; }
            if(!current) {
                std::cout << "[uhd_rfnoc.cpp] Ignored a stale late command notification" << std::endl;
                return num;
            }
        }

        if(this->md.error_code != uhd::rx_metadata_t::ERROR_CODE_NONE) {
            // overflowは記録だけ．確保も出力もしない（UHDが'O'を出す）
            if(this->md.error_code != uhd::rx_metadata_t::ERROR_CODE_OVERFLOW)
                std::cout << "[uhd_rfnoc.cpp] Receive error: " << this->md.to_pp_string() << std::endl;
            // overflowは毎秒数千回起きうるので，確保しない固定の文字列で記録する．timeoutは記録しない（時刻つきの開始の待ちでも出る）
            switch(this->md.error_code) {
            case uhd::rx_metadata_t::ERROR_CODE_OVERFLOW:
                ezsdrReportError(ezsdr::RX_OVERFLOW, this->name.c_str(), "overflow (samples were dropped)"); break;
            case uhd::rx_metadata_t::ERROR_CODE_LATE_COMMAND:    // 記録しない．D側が格子の時刻に予約し直し，始まったときに1件記録する（rx_grid.hpp）
            case uhd::rx_metadata_t::ERROR_CODE_TIMEOUT:
                break;
            default:
                try { ezsdrReportError(ezsdr::RX_ERROR, this->name.c_str(), this->md.strerror().c_str()); } catch(...) {}
            }
        }

        if(late)
            return UINT64_MAX;     // D側へlate commandを知らせる約束の値

        return num;
    }
};


// Replayブロック（装置のDRAM）に録ってからホストへ読み出す受信ストリーマー
// 要求ごとに，原点からalignSizeサンプルの倍数の時刻から録る
struct RxReplayStreamer : Streamer
{
    int numChannel;
    ezsdr::StreamerElementType elementType;
    uhd::rfnoc::rfnoc_graph::sptr graph;
    uhd::rx_streamer::sptr streamer;
    std::vector<uhd::rfnoc::replay_block_control::sptr> replay_ctrl;
    std::vector<uint32_t> replay_chan;
    std::vector<uint64_t> replay_buff_addr;
    std::vector<uint64_t> replay_buff_size;
    std::vector<uhd::rfnoc::radio_control::sptr> radio_ctrl;
    std::vector<size_t> radio_chan;
    std::vector<uhd::rfnoc::ddc_block_control::sptr> ddc_ctrl;     // DDCが無ければnullptr
    std::vector<size_t> ddc_chan;

    uhd::time_spec_t origin;    // 格子の原点


    void setOrigin(uint8_t const* optArgs, uint64_t optArgsLength)
    {
        this->origin = uhd::time_spec_t(0.0);
        forEachOptArg(optArgs, optArgsLength, [&](uint32_t tag, uint8_t const* p, uint64_t plen){
            if(tag == CommandTimeInfo::tag && plen == sizeof(CommandTimeInfo)) {
                CommandTimeInfo info = *reinterpret_cast<CommandTimeInfo const*>(p);
                this->origin = uhd::time_spec_t(info.nsecs / 1000000000LL, (info.nsecs % 1000000000LL)/1e9);
            }
        });
    }


    // Replayの1語に入るサンプル数（shortcut: 全チャネル同じとみなす）
    uint64_t wordSamples()
    {
        return this->replay_ctrl[0]->get_word_size() / this->replay_ctrl[0]->get_record_item_size(this->replay_chan[0]);
    }


    // DDCはend-of-burstのたびにリセットされ，録り始めに過渡応答が出るので，DDCがあるときは格子の時刻より前から録る（出力サンプル数）
    // 読み出しの開始位置が語の境界に揃うよう，語のサンプル数の倍数にする
    uint64_t preRoll()
    {
        return this->ddc_ctrl[0] ? 512 * this->wordSamples() : 0;
    }


    // 要求できる最大のサンプル数：領域からpre-rollを引き，語の単位に切り下げる
    uint64_t maxSamples()
    {
        const uint64_t ws = this->wordSamples();
        uint64_t n = UINT64_MAX;
        for(size_t i = 0; i < this->numChannel; ++i)
            n = std::min<uint64_t>(n, this->replay_buff_size[i] / this->replay_ctrl[i]->get_record_item_size(this->replay_chan[i]));
        const uint64_t pre = this->preRoll();
        return n <= pre ? 0 : (n - pre) / ws * ws;
    }


    // 失敗したときの後始末：radioとReplayを止め，読み出しの途中の残りを捨てる
    void cleanup()
    {
        uhd::rx_metadata_t md;
        // 各段階を別々に守り，一つ失敗しても残りを続ける
        for(size_t i = 0; i < this->numChannel; ++i) {
            try { this->radio_ctrl[i]->issue_stream_cmd(uhd::stream_cmd_t(uhd::stream_cmd_t::STREAM_MODE_STOP_CONTINUOUS), this->radio_chan[i]); } catch(...) {}
            try { this->replay_ctrl[i]->stop(this->replay_chan[i]); } catch(...) {}
        }
        try {
            std::vector<std::complex<double>> rembuf(1024 * this->numChannel);     // どのホスト側の型でも足りる大きさ
            std::vector<void*> remptrs(this->numChannel);
            for(size_t i = 0; i < this->numChannel; ++i)
                remptrs[i] = rembuf.data() + i * 1024;
            // タイムアウト（または他のエラー）になるまで捨てる．shortcut: 暴走を避けるため回数に上限を置く
            for(int n = 0; n < 100000; ++n) {
                this->streamer->recv(remptrs, 1024, md, 0.1);
                if(md.error_code != uhd::rx_metadata_t::ERROR_CODE_NONE) break;
            }
        } catch(...) {}
    }


    bool capture(void** buffptr, uint64_t sizeofElement, uint64_t numSamples, uint64_t alignSize, CaptureTime* time)
    {
        if(numSamples == 0 || alignSize == 0 || numSamples > this->maxSamples()) {
            reportFailure(ezsdr::CAPTURE_FAILED, this->name, "[uhd_rfnoc.cpp] ",
                cat("Replay capture refused: numSamples = ", numSamples, ", alignSize = ", alignSize, ", max = ", this->maxSamples()));
            return false;
        }

        uhd::rx_metadata_t md;
        auto fail = [&](std::string const& msg) {
            reportFailure(ezsdr::CAPTURE_FAILED, this->name, "[uhd_rfnoc.cpp] ", "Replay capture failed: " + msg);
            this->cleanup();
            return false;
        };

        // Replayは語の単位でしか録れず読めないので，語の整数倍に切り上げて録る．余りは読み出して捨てる
        const uint64_t ws = this->wordSamples();
        const uint64_t pre = this->preRoll();
        const uint64_t readSamples = (numSamples + ws - 1) / ws * ws;      // 読み出すサンプル数
        const uint64_t recSamples = pre + readSamples;                      // 録るサンプル数

        // shortcut: 全チャネルのレートは0番目と同じとみなす．チャネルごとに違うレートを使うなら個別に計算する
        const double radio_rate = this->radio_ctrl[0]->get_rate();
        const double out_rate = this->ddc_ctrl[0] ? this->ddc_ctrl[0]->get_output_rate(this->ddc_chan[0]) : radio_rate;
        const int64_t ratio = std::llround(radio_rate / out_rate);     // DDCの間引き比
        const int64_t step = alignSize * ratio;                          // 格子の間隔（radioのサンプル数）
        const int64_t preTicks = pre * ratio;                            // pre-rollのradioのサンプル数

        for(size_t i = 0; i < this->numChannel; ++i) {
            while(this->replay_ctrl[i]->get_record_async_metadata(md, 0.0)) {}     // 前回の通知を捨てる
            this->replay_ctrl[i]->record(this->replay_buff_addr[i], recSamples * this->replay_ctrl[i]->get_record_item_size(this->replay_chan[i]), this->replay_chan[i]);
        }

        // 命令が間に合うよう0.1秒先以降（pre-rollの分だけ早い録り始めの時刻で）で，原点からstepの倍数の時刻が先頭になるようにする
        auto timekeeper = this->graph->get_mb_controller(0)->get_timekeeper(0);
        const int64_t earliest = (timekeeper->get_time_now() + uhd::time_spec_t(0.1)).to_ticks(radio_rate);
        const int64_t org = this->origin.to_ticks(radio_rate);
        const int64_t k = earliest + preTicks <= org ? 0 : (earliest + preTicks - org + step - 1) / step;
        const uhd::time_spec_t start = uhd::time_spec_t::from_ticks(org + k * step - preTicks, radio_rate);
        // 結果の時刻は，前置き（pre-roll）を除いた格子の時刻．比が整数でなければ時刻は使えない（tps = 0）
        int64_t tps = 0;
        ezsdr::RxGrid::period(radio_rate, out_rate, 1, tps);
        *time = CaptureTime{radio_rate, org, org + k * step, static_cast<uint32_t>(tps)};

        uhd::stream_cmd_t cmd(uhd::stream_cmd_t::STREAM_MODE_NUM_SAMPS_AND_DONE);
        cmd.num_samps = recSamples * ratio;
        cmd.stream_now = false;
        cmd.time_spec = start;
        for(size_t i = 0; i < this->numChannel; ++i)
            this->radio_ctrl[i]->issue_stream_cmd(cmd, this->radio_chan[i]);

        // 録り終わるのを待つ
        const auto deadline = std::chrono::steady_clock::now()
            + std::chrono::duration_cast<std::chrono::steady_clock::duration>(std::chrono::duration<double>(
                (start - timekeeper->get_time_now()).get_real_secs() + recSamples / out_rate + 1.0));
        for(size_t i = 0; i < this->numChannel; ++i) {
            const uint64_t bytes = recSamples * this->replay_ctrl[i]->get_record_item_size(this->replay_chan[i]);
            while(this->replay_ctrl[i]->get_record_fullness(this->replay_chan[i]) < bytes) {
                // Replayの録音のエラー通知はポートごとではなくブロックで1本なので，チャネルは示さない
                if(this->replay_ctrl[i]->get_record_async_metadata(md, 0.0) && md.error_code != uhd::rx_metadata_t::ERROR_CODE_NONE)
                    return fail("record error: " + md.to_pp_string());
                if(std::chrono::steady_clock::now() > deadline)
                    return fail("timeout while recording on channel " + std::to_string(i));
                std::this_thread::sleep_for(1ms);
            }
        }

        // ホストへ読み出す（UHDのreplay_capture.pyと同じく，複数チャネルを揃えるため時刻0を指定する）．先頭のpre-rollは読まない
        for(size_t i = 0; i < this->numChannel; ++i) {
            const uint64_t item = this->replay_ctrl[i]->get_record_item_size(this->replay_chan[i]);
            this->replay_ctrl[i]->config_play(this->replay_buff_addr[i] + pre * item, readSamples * item, this->replay_chan[i]);
        }

        uhd::stream_cmd_t play(uhd::stream_cmd_t::STREAM_MODE_NUM_SAMPS_AND_DONE);
        play.num_samps = readSamples;
        play.stream_now = false;
        play.time_spec = uhd::time_spec_t(0.0);
        this->streamer->issue_stream_cmd(play);

        // 先頭のnumSamplesサンプルは呼び出し側のバッファへ，切り上げの余りは捨て場へ
        const uint64_t extra = readSamples - numSamples;
        std::vector<char> scratch(this->numChannel * extra * sizeofElement);
        std::vector<void*> ptrs(this->numChannel);
        uint64_t got = 0;
        while(got < readSamples) {
            for(size_t i = 0; i < this->numChannel; ++i)
                ptrs[i] = got < numSamples ? static_cast<char*>(buffptr[i]) + got * sizeofElement
                                           : scratch.data() + (i * extra + (got - numSamples)) * sizeofElement;

            got += this->streamer->recv(ptrs, (got < numSamples ? numSamples : readSamples) - got, md, 1.0);
            if(md.error_code != uhd::rx_metadata_t::ERROR_CODE_NONE)
                return fail("readout error: " + md.to_pp_string());
        }

        return true;
    }
};


struct Device
{
    std::string name;
    nlohmann::json config;
    std::string args;
    std::vector<std::string> clockref;
    std::vector<std::string> timeref;

    uhd::rfnoc::rfnoc_graph::sptr graph;
    std::vector<Streamer*> tx_streamer_objects;
    std::vector<Streamer*> rx_streamer_objects;

    AsyncTaskPool asyncTaskPool;
    std::shared_mutex timemtx;      // set_time_unknown_pps実行中に他の動作を抑制するためのmutex

    // setupRadios が実際にその向きを設定したポート（setParam・getParam の対象）．同じポートが複数の項目にあれば後の項目
    std::map<std::pair<std::string, uint32_t>, RadioTarget> txRadios;
    std::map<std::pair<std::string, uint32_t>, RadioTarget> rxRadios;


    ~Device()
    {
        for(auto& streamer: tx_streamer_objects) {
            delete streamer;
        }
        tx_streamer_objects.clear();

        for(auto& streamer: rx_streamer_objects) {
            delete streamer;
        }
        rx_streamer_objects.clear();
    }


    void setupGraph(nlohmann::json& config)
    {
        // std::cout << "Setting up RFNoC graph for Device: " << this->name << std::endl;

        auto graph = this->graph;
        auto conns = config.value("connections", std::vector<std::string>{});
        for(auto& conn_str: conns) {
            auto bap = parseConnection(conn_str);
            uhd::rfnoc::connect_through_blocks(graph, bap[0].id, bap[0].port, bap[1].id, bap[1].port);
            // std::cout << "\tConnected " << bap[0].id << ":" << bap[0].port << " => " << bap[1].id << ":" << bap[1].port << std::endl;
        }

        for(auto& e: config["tx-streamers"]) {
            std::string type = e.value("type", "default");
            auto bap_strs = e.value("connect_to", std::vector<std::string>{});
            std::vector<BlockAndPort> baps = {};
            for(auto& bap_str: bap_strs) {
                baps.push_back(parseBlockAndPort(bap_str));
            }

            auto srvfmt = e.value<std::string_view>("srvfmt", ezsdr::StreamerElementTypeString::ComplexFloat32);
            auto devfmt = e.value<std::string_view>("devfmt", ezsdr::StreamerElementTypeString::ComplexInt16);

            std::string srvfmt_uhd = ezsdr::convertTypeStringToUHD(srvfmt);
            std::string devfmt_uhd = ezsdr::convertTypeStringToUHD(devfmt);

            if(srvfmt_uhd == "") throw std::runtime_error(std::format("srvfmt = '{}' is invalid.", srvfmt));
            if(devfmt_uhd == "") throw std::runtime_error(std::format("devfmt = '{}' is invalid.", devfmt));

            uhd::device_addr_t streamer_args;
            uhd::stream_args_t stream_args(srvfmt_uhd, devfmt_uhd);

            stream_args.args = streamer_args;

            if(type == "default")
            {
                auto tx_streamer = graph->create_tx_streamer(baps.size(), stream_args);

                auto tx_default_streamer = new TxDefaultStreamer{};
                tx_default_streamer->numChannel = baps.size();
                tx_default_streamer->streamer = tx_streamer;
                tx_default_streamer->elementType = ezsdr::convertStreamerElementType(srvfmt);
                tx_default_streamer->buffptrs.resize(baps.size());

                for(size_t i = 0; i < baps.size(); ++i) {
                    // 指定ブロックから伸びているstatic connectionをすべて接続する
                    auto edges = uhd::rfnoc::get_block_chain(graph, baps[i].id, baps[i].port, false);
                    // 静的な接続が無いと get_block_chain は空を返す（UHD 4.7〜4.11 とも）．back() の前に断る
                    if(edges.empty())
                        throw std::runtime_error(std::format("no static connection to {}:{} (UHD has no static connection there).", baps[i].id.to_string(), baps[i].port));
                    for(auto& edge: edges) {
                        // SEPブロックはスキップする
                        if(uhd::rfnoc::block_id_t(edge.src_blockid).match("SEP") || uhd::rfnoc::block_id_t(edge.dst_blockid).match("SEP"))
                            continue;

                        graph->connect(edge.src_blockid, edge.src_port, edge.dst_blockid, edge.dst_port);
                    }

                    // 末尾に接続する．ただし，末尾がSEPなら，SEPの手前に接続する
                    auto last_edge = edges.back();
                    auto last_blockid = uhd::rfnoc::block_id_t(last_edge.dst_blockid);
                    auto last_port = last_edge.dst_port;
                    if(last_blockid.match("SEP")) {
                        last_blockid = uhd::rfnoc::block_id_t(last_edge.src_blockid);
                        last_port = last_edge.src_port;
                    }

                    graph->connect(tx_streamer, i, last_blockid, last_port);
                    tx_default_streamer->ends.push_back(BlockAndPort{last_blockid, static_cast<uint32_t>(last_port)});
                }

                tx_default_streamer->rateGraph = graph;
                this->tx_streamer_objects.push_back(tx_default_streamer);
            }
            else if(type == "replay")
            {
                // Replayは流れてきた値をそのままDRAMに書くので，D側の型（fc32）と装置側の型（sc16）に限る
                if(srvfmt != ezsdr::StreamerElementTypeString::ComplexFloat32)
                    throw std::runtime_error(std::format("TX Streamer type 'replay' requires srvfmt = '{}', but '{}' is given.", ezsdr::StreamerElementTypeString::ComplexFloat32, srvfmt));
                if(devfmt != ezsdr::StreamerElementTypeString::ComplexInt16)
                    throw std::runtime_error(std::format("TX Streamer type 'replay' requires devfmt = '{}', but '{}' is given.", ezsdr::StreamerElementTypeString::ComplexInt16, devfmt));

                auto tx_streamer = graph->create_tx_streamer(baps.size(), stream_args);

                auto tx_replay_streamer = new TxReplayStreamer{};
                tx_replay_streamer->num_channels = baps.size();
                tx_replay_streamer->streamer = tx_streamer;
                tx_replay_streamer->elementType = ezsdr::convertStreamerElementType(srvfmt);
                for(size_t i = 0; i < baps.size(); ++i) {
                    graph->connect(tx_streamer, i, baps[i].id, baps[i].port);
                    std::cout << "Connected TX streamer to " << baps[i].id << ":" << baps[i].port << std::endl;

                    auto reply_ctrl = graph->get_block<uhd::rfnoc::replay_block_control>(baps[i].id);
                    tx_replay_streamer->replay_ctrl.push_back(reply_ctrl);
                    tx_replay_streamer->replay_chan.push_back(baps[i].port);

                    auto [mem_addr, mem_stride] = getReplayRegion(graph, reply_ctrl, baps[i]);
                    tx_replay_streamer->replay_buff_addr.push_back(mem_addr);
                    tx_replay_streamer->replay_buff_size.push_back(0);
                    tx_replay_streamer->replay_region_size.push_back(mem_stride);

                    std::cout << "Using Replay Block: " << baps[i].id << ", channel " << baps[i].port
                    << ", Memory Address: " << tx_replay_streamer->replay_buff_addr.back()
                    << " to " << tx_replay_streamer->replay_buff_addr.back() + mem_stride << std::endl;
                }

                tx_replay_streamer->rateGraph = graph;
                tx_replay_streamer->ends = baps;
                this->tx_streamer_objects.push_back(tx_replay_streamer);
            }
            else
            {
                throw std::runtime_error(std::format("TX Streamer type '{}' is not supported for UHD_RFNoC.", type));
            }
        }

        for(auto& e: config["rx-streamers"]) {
            std::string type = e.value("type", "default");
            auto bap_strs = e.value("connect_from", std::vector<std::string>{});
            std::vector<BlockAndPort> baps = {};
            for(auto& bap_str: bap_strs) {
                baps.push_back(parseBlockAndPort(bap_str));
            }

            auto srvfmt = e.value<std::string_view>("srvfmt", ezsdr::StreamerElementTypeString::ComplexFloat32);
            auto devfmt = e.value<std::string_view>("devfmt", ezsdr::StreamerElementTypeString::ComplexInt16);

            std::string srvfmt_uhd = ezsdr::convertTypeStringToUHD(srvfmt);
            std::string devfmt_uhd = ezsdr::convertTypeStringToUHD(devfmt);

            if(srvfmt_uhd == "") throw std::runtime_error(std::format("srvfmt = '{}' is invalid.", srvfmt));
            if(devfmt_uhd == "") throw std::runtime_error(std::format("devfmt = '{}' is invalid.", devfmt));

            uhd::device_addr_t streamer_args;
            uhd::stream_args_t stream_args(srvfmt_uhd, devfmt_uhd);

            stream_args.args = streamer_args;

            if(type == "default")
            {
                auto rx_streamer = graph->create_rx_streamer(baps.size(), stream_args);

                auto rx_default_streamer = new RxDefaultStreamer{};
                rx_default_streamer->numChannel = baps.size();
                rx_default_streamer->streamer = rx_streamer;
                rx_default_streamer->elementType = ezsdr::convertStreamerElementType(srvfmt);
                rx_default_streamer->buffptrs.resize(baps.size());

                for(size_t i = 0; i < baps.size(); ++i) {
                    // 指定ブロックから伸びているstatic connectionをすべて接続する
                    auto edges = uhd::rfnoc::get_block_chain(graph, baps[i].id, baps[i].port, true);
                    // 静的な接続が無いと get_block_chain は空を返す（UHD 4.7〜4.11 とも）．back() の前に断る
                    if(edges.empty())
                        throw std::runtime_error(std::format("no static connection from {}:{} (UHD has no static connection there).", baps[i].id.to_string(), baps[i].port));
                    for(auto& edge: edges) {
                        // SEPブロックはスキップする
                        if(uhd::rfnoc::block_id_t(edge.src_blockid).match("SEP") || uhd::rfnoc::block_id_t(edge.dst_blockid).match("SEP"))
                            continue;

                        graph->connect(edge.src_blockid, edge.src_port, edge.dst_blockid, edge.dst_port);
                    }

                    // 末尾に接続する．ただし，末尾がSEPなら，SEPの手前に接続する
                    auto last_edge = edges.back();
                    auto last_blockid = uhd::rfnoc::block_id_t(last_edge.dst_blockid);
                    auto last_port = last_edge.dst_port;
                    if(last_blockid.match("SEP")) {
                        last_blockid = uhd::rfnoc::block_id_t(last_edge.src_blockid);
                        last_port = last_edge.src_port;
                    }

                    graph->connect(last_blockid, last_port, rx_streamer, i);

                    // 先頭のチャネルについて，late commandの後の予約し直しに使うRadioとDDCを探す．見つからなくても起動は失敗させない
                    rx_default_streamer->ends.push_back(BlockAndPort{last_blockid, static_cast<uint32_t>(last_port)});
                    if(i == 0) {
                        rx_default_streamer->graph = graph;
                        try {
                            auto up = findUpstreamRadio(graph, BlockAndPort{last_blockid, static_cast<uint32_t>(last_port)});
                            rx_default_streamer->radio = up.radio;
                            rx_default_streamer->ddc = up.ddc;
                            rx_default_streamer->ddc_chan = up.ddc_chan;
                        } catch(std::exception const& e) {
                            std::cout << "[uhd_rfnoc.cpp] RX streamer " << "#" << this->rx_streamer_objects.size() << ": cannot find the Radio (" << e.what() << "). A late command will not be recovered." << std::endl;
                        }
                    }
                }

                rx_default_streamer->rateGraph = graph;
                for(auto const& end : rx_default_streamer->ends) {      // ブロックの装置番号がマザーボードの番号
                    try {
                        const size_t m = findUpstreamRadio(graph, end).radio->get_block_id().get_device_no();
                        auto& mb = rx_default_streamer->mboards;
                        if(std::find(mb.begin(), mb.end(), m) == mb.end()) mb.push_back(m);
                    } catch(std::exception const&) {}    // Radio が無いチャネルは数えない（上で表示した）
                }
                if(rx_default_streamer->mboards.empty()) rx_default_streamer->mboards.push_back(0);
                this->rx_streamer_objects.push_back(rx_default_streamer);
            }
            else if(type == "replay")
            {
                // Replayは無線が出す値をそのまま録るので，装置側の型はsc16に限る
                if(devfmt != ezsdr::StreamerElementTypeString::ComplexInt16)
                    throw std::runtime_error(std::format("RX Streamer type 'replay' requires devfmt = '{}', but '{}' is given.", ezsdr::StreamerElementTypeString::ComplexInt16, devfmt));
                if(srvfmt != ezsdr::StreamerElementTypeString::ComplexFloat32)
                    throw std::runtime_error(std::format("RX Streamer type 'replay' requires srvfmt = '{}', but '{}' is given.", ezsdr::StreamerElementTypeString::ComplexFloat32, srvfmt));

                auto rx_streamer = graph->create_rx_streamer(baps.size(), stream_args);

                auto s = new RxReplayStreamer{};
                s->numChannel = baps.size();
                s->elementType = ezsdr::convertStreamerElementType(srvfmt);
                s->graph = graph;
                s->streamer = rx_streamer;
                for(size_t i = 0; i < baps.size(); ++i) {
                    // "connections"で張ったReplayの入力から上流をたどり，RadioとDDCを探す
                    auto up = findUpstreamRadio(graph, baps[i]);
                    s->ddc_ctrl.push_back(up.ddc);
                    s->ddc_chan.push_back(up.ddc_chan);
                    s->radio_ctrl.push_back(up.radio);
                    s->radio_chan.push_back(up.radio_chan);

                    auto replay_ctrl = graph->get_block<uhd::rfnoc::replay_block_control>(baps[i].id);
                    auto [mem_addr, mem_stride] = getReplayRegion(graph, replay_ctrl, baps[i]);
                    s->replay_ctrl.push_back(replay_ctrl);
                    s->replay_chan.push_back(baps[i].port);
                    s->replay_buff_addr.push_back(mem_addr);
                    s->replay_buff_size.push_back(mem_stride);

                    graph->connect(baps[i].id, baps[i].port, rx_streamer, i);
                    std::cout << "Recording " << up.radio->get_block_id() << ":" << up.radio_chan << " into " << baps[i].id << ":" << baps[i].port
                        << ", Memory Address: " << mem_addr << " to " << mem_addr + mem_stride << std::endl;
                }

                s->rateGraph = graph;
                s->ends = baps;
                this->rx_streamer_objects.push_back(s);
            }
            else
            {
                throw std::runtime_error(std::format("RX Streamer type '{}' is not supported for UHD_RFNoC.", type));
            }
        }


        std::cout << "RFNoC graph setup completed for '" << this->name << "' (args=" << config["args"] << ")" << " as follows." << std::endl;
        auto edges = graph->enumerate_active_connections();
        for (auto& edge : edges) {
            std::cout << "\t* " << edge.src_blockid << ":" << edge.src_port << " => "
                      << edge.dst_blockid << ":" << edge.dst_port << std::endl;
        }
        std::cout << std::endl;
    }


    void setupRadios(nlohmann::json& config)
    {
        // Apply any radio arguments provided
        for(auto& radio_config: config["radios"]) {
            auto radio_block_id_port_list = radio_config.value("for", std::vector<std::string>{});
            auto tx_args = radio_config.value("tx-args", std::string{""});
            auto tx_freq = radio_config.value("tx-freq", double{-1});
            auto tx_rate = radio_config.value("tx-rate", double{-1});
            auto tx_gain = radio_config.value("tx-gain", double{-1});
            auto tx_ant = radio_config.value("tx-ant", std::string{""});
            auto tx_bw = radio_config.value("tx-bw", double{-1});
            auto rx_args = radio_config.value("rx-args", std::string{""});
            auto rx_freq = radio_config.value("rx-freq", double{-1});
            auto rx_rate = radio_config.value("rx-rate", double{-1});
            auto rx_gain = radio_config.value("rx-gain", double{-1});
            auto rx_ant = radio_config.value("rx-ant", std::string{""});
            auto rx_bw = radio_config.value("rx-bw", double{-1});

            // auto radio_ctrl = this->graph->get_block<uhd::rfnoc::radio_control>(radio_block_id);

            for(auto& radio_block_id_port: radio_block_id_port_list) {
                std::cout << "Configuring " << radio_block_id_port << " of '" << this->name << "' (args=" << config["args"] << ")" << std::endl;
                auto bap = parseBlockAndPort(radio_block_id_port);
                auto radio_ctrl = this->graph->get_block<uhd::rfnoc::radio_control>(bap.id);
                if (!radio_ctrl) {
                    std::cerr << "Radio block " << bap.id << " not found in the RFNoC graph." << std::endl;
                    return;
                }

                if(tx_freq < 0 && rx_freq < 0) {
                    std::cerr << "Please specify the center frequency for " << bap.id << ":" << bap.port << std::endl;
                    return;
                }

                if(tx_freq >= 0) {
                    this->txRadios[{bap.id.to_string(), bap.port}] = RadioTarget{radio_block_id_port, bap};
                    if(tx_args.size() > 0){
                        radio_ctrl->set_tx_tune_args(tx_args, bap.port);
                        std::cout << "\t* TX Tune Args: " << tx_args << std::endl;
                    }

                    // 中心周波数の設定
                    std::cout << std::fixed;
                    radio_ctrl->set_tx_frequency(tx_freq, bap.port);
                    std::cout << "\t* TX Freq: " << (radio_ctrl->get_tx_frequency(bap.port) / 1e6) << " MHz"
                            << " (Requested: " << (tx_freq / 1e6) << " MHz)"
                            << std::endl;
                    std::cout << std::resetiosflags(std::ios::fixed);

                    // サンプルレートの設定
                    if(tx_rate >= 0) {
                        auto duc_id = find_block(this->graph, bap.id, bap.port, "DUC");
                        uhd::rfnoc::duc_block_control::sptr duc_ctrl;
                        double actual_rate;

                        if(duc_id) {
                            duc_ctrl = this->graph->get_block<uhd::rfnoc::duc_block_control>(*duc_id);
                            duc_ctrl->set_input_rate(tx_rate, bap.port);
                            actual_rate = duc_ctrl->get_input_rate(bap.port);
                        } else {
                            actual_rate = radio_ctrl->set_rate(tx_rate);
                        }

                        std::cout << std::fixed;
                        std::cout << "\t* TX Rate: ";
                        std::cout << (actual_rate / 1e6) << " Msps"
                                << " (Requested: " << (tx_rate / 1e6) << " Msps)"
                                << std::endl;

                        if(duc_id) {
                            std::cout << "\t* DUC Interp: " << duc_ctrl->get_property<int>("interp", bap.port) << std::endl;
                        }

                        std::cout << std::resetiosflags(std::ios::fixed);
                    }

                    // Set the RF gain
                    if (tx_gain >= 0) {
                        radio_ctrl->set_tx_gain(tx_gain, bap.port);

                        std::cout << std::fixed;
                        std::cout << "\t* TX Gain: "
                                << radio_ctrl->get_tx_gain(bap.port) << " dB"
                                << " (Requested: " << tx_gain << " dB)"
                                << std::endl;
                        std::cout << std::resetiosflags(std::ios::fixed);
                    }

                    // Set the analog front-end filter bandwidth
                    if (tx_bw >= 0) {
                        radio_ctrl->set_tx_bandwidth(tx_bw, bap.port);

                        std::cout << std::fixed;
                        std::cout << "\t* TX Bandwidth: "
                                    << (radio_ctrl->get_tx_bandwidth(bap.port) / 1e6) << " MHz"
                                    << " (Requested: " << (tx_bw / 1e6) << " MHz)"
                                    << std::endl;
                        std::cout << std::resetiosflags(std::ios::fixed);
                    }

                    // Set the antenna
                    if (tx_ant.size() > 0) {
                        radio_ctrl->set_tx_antenna(tx_ant, bap.port);

                        std::cout << "\t* TX Antenna: "
                                << radio_ctrl->get_tx_antenna(bap.port)
                                << " (Requested: " << tx_ant << ")"
                                << std::endl;
                    }
                }


                if(rx_freq >= 0) {
                    this->rxRadios[{bap.id.to_string(), bap.port}] = RadioTarget{radio_block_id_port, bap};
                    if(rx_args.size() > 0){
                        radio_ctrl->set_rx_tune_args(rx_args, bap.port);
                        std::cout << "\t* RX Tune Args: " << rx_args << std::endl;
                    }

                    // 中心周波数の設定
                    std::cout << std::fixed;
                    radio_ctrl->set_rx_frequency(rx_freq, bap.port);
                    std::cout << "\t* RX Freq: " << (radio_ctrl->get_rx_frequency(bap.port) / 1e6) << " MHz"
                            << " (Requested: " << (rx_freq / 1e6) << " MHz)"
                            << std::endl;
                    std::cout << std::resetiosflags(std::ios::fixed);

                    // サンプルレートの設定
                    if(rx_rate >= 0) {
                        auto ddc_id = find_block(this->graph, bap.id, bap.port, "DDC");
                        uhd::rfnoc::ddc_block_control::sptr ddc_ctrl;
                        double actual_rate;

                        if(ddc_id) {
                            ddc_ctrl = this->graph->get_block<uhd::rfnoc::ddc_block_control>(*ddc_id);
                            ddc_ctrl->set_output_rate(rx_rate, bap.port);
                            actual_rate = ddc_ctrl->get_output_rate(bap.port);
                        } else {
                            actual_rate = radio_ctrl->set_rate(rx_rate);
                        }

                        std::cout << std::fixed;
                        std::cout << "\t* RX Rate: ";
                        std::cout << (actual_rate / 1e6) << " Msps"
                                << " (Requested: " << (rx_rate / 1e6) << " Msps)"
                                << std::endl;

                        if(ddc_id) {
                            std::cout << "\t* DDC Decim: " << ddc_ctrl->get_property<int>("decim", bap.port) << std::endl;
                        }

                        std::cout << std::resetiosflags(std::ios::fixed);
                    }

                    // Set the RF gain
                    if (rx_gain >= 0) {
                        radio_ctrl->set_rx_gain(rx_gain, bap.port);

                        std::cout << std::fixed;
                        std::cout << "\t* RX Gain: "
                                << radio_ctrl->get_rx_gain(bap.port) << " dB"
                                << " (Requested: " << rx_gain << " dB)"
                                << std::endl;
                        std::cout << std::resetiosflags(std::ios::fixed);
                    }

                    // Set the analog front-end filter bandwidth
                    if (rx_bw >= 0) {
                        radio_ctrl->set_rx_bandwidth(rx_bw, bap.port);

                        std::cout << std::fixed;
                        std::cout << "\t* RX Bandwidth: "
                                    << (radio_ctrl->get_rx_bandwidth(bap.port) / 1e6) << " MHz"
                                    << " (Requested: " << (rx_bw / 1e6) << " MHz)"
                                    << std::endl;
                        std::cout << std::resetiosflags(std::ios::fixed);
                    }

                    // Set the antenna
                    if (rx_ant.size() > 0) {
                        radio_ctrl->set_rx_antenna(rx_ant, bap.port);

                        std::cout << "\t* RX Antenna: "
                                << radio_ctrl->get_rx_antenna(bap.port)
                                << " (Requested: " << rx_ant << ")"
                                << std::endl;
                    }
                }

                std::cout << std::endl;
            }
        }
    }
};


struct DeviceHandler
{
    Device* dev;
};


struct TxReplayStreamerHandler
{
    TxReplayStreamer* streamer;
};


struct TxDefaultStreamerHandler
{
    TxDefaultStreamer* streamer;
};


struct RxDefaultStreamerHandler
{
    RxDefaultStreamer* streamer;
};


struct RxReplayStreamerHandler
{
    RxReplayStreamer* streamer;
};


static DeviceHandler setupDeviceImpl(
    char const* name,
    char const* configJSON
)
{
    nlohmann::json config = nlohmann::json::parse(configJSON);

    std::string args = config.value("args", "");
    std::vector<std::string> clockref = config.value("clockref", std::vector<std::string>{});
    std::vector<std::string> timeref = config.value("timeref", std::vector<std::string>{});

    std::unique_ptr<Device> devHolder(new Device);   // 途中で例外が出ても解放する
    Device* dev = devHolder.get();
    dev->name = name;
    dev->config = config;
    dev->args = args;
    dev->clockref = clockref;
    dev->timeref = timeref;

    std::cout << "Creating the RFNoC graph with args: " << args << "..." << std::endl;
    auto graph = uhd::rfnoc::rfnoc_graph::make(args);
    dev->graph = graph;
    dev->setupGraph(config);
    dev->graph->commit();

    /************************************************************************
     * Set up radio
     ***********************************************************************/
    // Set clock reference
    for(size_t i = 0; i < clockref.size(); ++i) {
        graph->get_mb_controller(i)->set_clock_source(clockref[i]);
    }

    for(size_t i = 0; i < timeref.size(); ++i) {   // 空文字列は「このマザーボードは指定しない」
        if(timeref[i].size() != 0)
            graph->get_mb_controller(i)->set_time_source(timeref[i]);
    }

    dev->setupRadios(config);

    DeviceHandler handler = {devHolder.release()};
    return handler;
}


// 失敗のとき null のハンドラを返し，理由は ezsdr::setSetupError に置く（D が ConfigError にする）
DeviceHandler setupDevice(char const* name, char const* configJSON)
{
    try { return setupDeviceImpl(name, configJSON); }
    catch(...) { ezsdr::setSetupErrorFromCurrent(); }
    return DeviceHandler{nullptr};
}


// マザーボード m の time source を buf に書いて 1．m が無ければ 0．読めなければ記録して -1
int getTimeSource(DeviceHandler handler, uint64_t m, char* buf, uint64_t len)
{
    try {
        if(m >= handler.dev->graph->get_num_mboards()) return 0;
        std::snprintf(buf, len, "%s", handler.dev->graph->get_mb_controller(m)->get_time_source().c_str());
        return 1;
    }
    catch(std::exception const& e) { reportException(handler.dev->name, "get_time_source", e.what()); }
    catch(...) { reportException(handler.dev->name, "get_time_source", "unknown exception"); }
    return -1;
}


// 全マザーボードの今の時刻の最小と最大 [s]
bool getTimeRange(DeviceHandler handler, double* minSec, double* maxSec)
{
    try {
        auto graph = handler.dev->graph;
        std::shared_lock<std::shared_mutex> lock(handler.dev->timemtx);
        for(size_t m = 0; m < graph->get_num_mboards(); ++m) {
            const double t = graph->get_mb_controller(m)->get_timekeeper(0)->get_time_now().get_real_secs();
            if(m == 0 || t < *minSec) *minSec = t;
            if(m == 0 || t > *maxSec) *maxSec = t;
        }
        return true;
    }
    catch(std::exception const& e) { reportException(handler.dev->name, "get_time_now", e.what()); }
    catch(...) { reportException(handler.dev->name, "get_time_now", "unknown exception"); }
    return false;
}


// マザーボード 0 の今の時刻．刻みのレートはマザーボード 0 の最初の Radio のレート（受信の格子と同じ）
bool getTimeNow(DeviceHandler handler, int64_t* tick, double* tickRate)
{
    try {
        auto graph = handler.dev->graph;
        auto radios = graph->find_blocks<uhd::rfnoc::radio_control>("");
        // ブロックの装置番号がマザーボードの番号
        const auto radio = std::find_if(radios.begin(), radios.end(), [](uhd::rfnoc::block_id_t const& b){ return b.get_device_no() == 0; });
        if(radio == radios.end()) throw std::runtime_error("no Radio block on mboard 0");
        std::shared_lock<std::shared_mutex> lock(handler.dev->timemtx);
        *tickRate = graph->get_block<uhd::rfnoc::radio_control>(*radio)->get_rate();
        *tick = graph->get_mb_controller(0)->get_timekeeper(0)->get_time_now().to_ticks(*tickRate);
        return true;
    }
    catch(std::exception const& e) { reportException(handler.dev->name, "DEV_TIME_GET", e.what()); }
    catch(...) { reportException(handler.dev->name, "DEV_TIME_GET", "unknown exception"); }
    return false;
}


static double txChannelRate(Streamer const& s, uint64_t ch)
{
    try { return downstreamRate(s.rateGraph, s.ends.at(ch)); }
    catch(...) { return 0; }
}


static double rxChannelRate(Streamer const& s, uint64_t ch)
{
    try {
        auto up = findUpstreamRadio(s.rateGraph, s.ends.at(ch));
        return up.ddc ? up.ddc->get_output_rate(up.ddc_chan) : up.radio->get_rate();
    }
    catch(...) { return 0; }
}


double getChannelRate(TxReplayStreamerHandler handler, uint64_t ch) { return txChannelRate(*handler.streamer, ch); }
double getChannelRate(TxDefaultStreamerHandler handler, uint64_t ch) { return txChannelRate(*handler.streamer, ch); }
double getChannelRate(RxDefaultStreamerHandler handler, uint64_t ch) { return rxChannelRate(*handler.streamer, ch); }
double getChannelRate(RxReplayStreamerHandler handler, uint64_t ch) { return rxChannelRate(*handler.streamer, ch); }


// 周波数は起動時と同じく Radio の周波数だけを合わせる（DDC・DUC は触らない）
static void applyParam(uhd::rfnoc::radio_control& radio, uint32_t port, ezsdr::ParamKey k, double value)
{
    if(k.freq) { if(k.tx) radio.set_tx_frequency(value, port); else radio.set_rx_frequency(value, port); }
    else       { if(k.tx) radio.set_tx_gain(value, port);      else radio.set_rx_gain(value, port); }
}


static double readParam(uhd::rfnoc::radio_control& radio, uint32_t port, ezsdr::ParamKey k)
{
    return k.freq ? (k.tx ? radio.get_tx_frequency(port) : radio.get_rx_frequency(port))
                  : (k.tx ? radio.get_tx_gain(port) : radio.get_rx_gain(port));
}


// チャネルごとの SET_PARAM の対象を，送信は下流へ，受信は上流へグラフをたどって引く．引けなくても起動は止めない
static void resolveRadios(Device& dev, Streamer& s, bool tx)
{
    s.dev = &dev;
    s.radios.assign(s.ends.size(), std::nullopt);
    auto const& configured = tx ? dev.txRadios : dev.rxRadios;
    for(size_t i = 0; i < s.ends.size(); ++i) {
        try {
            std::optional<BlockAndPort> bap;
            if(tx) bap = findDownstreamRadio(s.rateGraph, s.ends[i]);
            else {
                auto up = findUpstreamRadio(s.rateGraph, s.ends[i]);
                bap = BlockAndPort{up.radio->get_block_id(), static_cast<uint32_t>(up.radio_chan)};
            }
            if(!bap) continue;
            auto it = configured.find({bap->id.to_string(), bap->port});
            if(it != configured.end()) s.radios[i] = it->second;
        }
        catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] channel " << i << " has no settable Radio: " << e.what() << std::endl; }
    }
}


// SET_PARAM（value がある）と GET_PARAM（value が null）の 1 チャネル分．actual は Radio から読んだ値
static bool channelParamImpl(Streamer const& s, uint64_t ch, ezsdr::ParamKey k, double const* value, double* actual)
{
    Device& dev = *s.dev;
    char const* verb = value ? "setParam" : "getParam";
    try {
        auto const& t = s.radios.at(ch).value();     // hasChannelParam を確かめてから呼ばれる
        auto key = std::string(k.tx ? "tx-" : "rx-") + (k.freq ? "freq" : "gain");

        std::shared_lock<std::shared_mutex> lock(dev.timemtx);
        auto radio = dev.graph->get_block<uhd::rfnoc::radio_control>(t.bap.id);
        auto port = t.bap.port;
        if(value) {
            if(k.freq) ezsdr::checkParamRange(key, *value, k.tx ? radio->get_tx_frequency_range(port) : radio->get_rx_frequency_range(port), t.label);
            else       ezsdr::checkParamRange(key, *value, k.tx ? radio->get_tx_gain_range(port) : radio->get_rx_gain_range(port), t.label);
            std::cout << "[uhd_rfnoc.cpp] SET_PARAM " << key << " = " << *value << " for " << t.label << std::endl;
            applyParam(*radio, port, k, *value);
        }
        *actual = readParam(*radio, port, k);
        return true;
    }
    catch(ezsdr::ParamReject const& e) { reportFailure(ezsdr::COMMAND_REJECTED, dev.name, "[uhd_rfnoc.cpp] ", e.what()); }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] " << verb << " failed: " << e.what() << std::endl; reportException(dev.name, verb, e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] " << verb << " failed: unknown exception" << std::endl; reportException(dev.name, verb, "unknown exception"); }
    return false;
}


static bool hasParam(Streamer const& s, uint64_t ch) { return ch < s.radios.size() && s.radios[ch].has_value(); }

bool hasChannelParam(TxReplayStreamerHandler handler, uint64_t ch) { return hasParam(*handler.streamer, ch); }
bool channelParam(TxReplayStreamerHandler handler, uint64_t ch, bool freq, double const* value, double* actual) { return channelParamImpl(*handler.streamer, ch, ezsdr::ParamKey{true, freq}, value, actual); }
bool hasChannelParam(TxDefaultStreamerHandler handler, uint64_t ch) { return hasParam(*handler.streamer, ch); }
bool channelParam(TxDefaultStreamerHandler handler, uint64_t ch, bool freq, double const* value, double* actual) { return channelParamImpl(*handler.streamer, ch, ezsdr::ParamKey{true, freq}, value, actual); }
bool hasChannelParam(RxDefaultStreamerHandler handler, uint64_t ch) { return hasParam(*handler.streamer, ch); }
bool channelParam(RxDefaultStreamerHandler handler, uint64_t ch, bool freq, double const* value, double* actual) { return channelParamImpl(*handler.streamer, ch, ezsdr::ParamKey{false, freq}, value, actual); }
bool hasChannelParam(RxReplayStreamerHandler handler, uint64_t ch) { return hasParam(*handler.streamer, ch); }
bool channelParam(RxReplayStreamerHandler handler, uint64_t ch, bool freq, double const* value, double* actual) { return channelParamImpl(*handler.streamer, ch, ezsdr::ParamKey{false, freq}, value, actual); }


// streamers[index] を T として返す．範囲外と種類の違いは例外にする（getXxxStreamer が止める）
template<class T, class V>
static T* pickStreamer(V& v, uint32_t index, char const* name, char const* kind)
{
    if(index >= v.size())
        throw std::runtime_error(std::format("streamer index {} is out of range ({} {} streamers are configured).", index, v.size(), kind));
    T* s = dynamic_cast<T*>(v[index]);
    if(!s)
        throw std::runtime_error(std::format("{} streamer #{} does not have the requested type (check \"type\" in the config).", kind, index));
    s->name = name;
    return s;
}



TxReplayStreamerHandler getTxReplayStreamer(char const* name, DeviceHandler handler, uint32_t index)
{
    // 失敗のとき null のハンドラを返し，理由は ezsdr::setSetupError に置く（D が ConfigError にする）
    try {
        TxReplayStreamerHandler h;
        h.streamer = pickStreamer<TxReplayStreamer>(handler.dev->tx_streamer_objects, index, name, "tx");
        resolveRadios(*handler.dev, *h.streamer, true);
        return h;
    }
    catch(...) { ezsdr::setSetupErrorFromCurrent(); }
    return TxReplayStreamerHandler{nullptr};
}


TxDefaultStreamerHandler getTxDefaultStreamer(char const* name, DeviceHandler handler, uint32_t index)
{
    // 失敗のとき null のハンドラを返し，理由は ezsdr::setSetupError に置く（D が ConfigError にする）
    try {
        TxDefaultStreamerHandler h;
        h.streamer = pickStreamer<TxDefaultStreamer>(handler.dev->tx_streamer_objects, index, name, "tx");
        resolveRadios(*handler.dev, *h.streamer, true);
        return h;
    }
    catch(...) { ezsdr::setSetupErrorFromCurrent(); }
    return TxDefaultStreamerHandler{nullptr};
}


RxDefaultStreamerHandler getRxDefaultStreamer(char const* name, DeviceHandler handler, uint32_t index)
{
    // 失敗のとき null のハンドラを返し，理由は ezsdr::setSetupError に置く（D が ConfigError にする）
    try {
        RxDefaultStreamerHandler h;
        h.streamer = pickStreamer<RxDefaultStreamer>(handler.dev->rx_streamer_objects, index, name, "rx");
        resolveRadios(*handler.dev, *h.streamer, false);
        return h;
    }
    catch(...) { ezsdr::setSetupErrorFromCurrent(); }
    return RxDefaultStreamerHandler{nullptr};
}


RxReplayStreamerHandler getRxReplayStreamer(char const* name, DeviceHandler handler, uint32_t index)
{
    // 失敗のとき null のハンドラを返し，理由は ezsdr::setSetupError に置く（D が ConfigError にする）
    try {
        RxReplayStreamerHandler h;
        h.streamer = pickStreamer<RxReplayStreamer>(handler.dev->rx_streamer_objects, index, name, "rx");
        resolveRadios(*handler.dev, *h.streamer, false);
        return h;
    }
    catch(...) { ezsdr::setSetupErrorFromCurrent(); }
    return RxReplayStreamerHandler{nullptr};
}


void destroyDevice(DeviceHandler& handler)
{
    Device* dev = handler.dev;

    // 時刻合わせのタスクがロックを持ったまま dev を壊さないように待つ
    dev->asyncTaskPool.waitAll();

    for(auto& streamer: dev->tx_streamer_objects) {
        // TxReplayStreamerだったらstopTransmitを呼ぶ
        auto tx_replay_streamer = dynamic_cast<TxReplayStreamer*>(streamer);
        if(tx_replay_streamer) {
            // 失敗しても残りのストリーマーの停止とdeleteまで進む（例外が出るとstd::terminateになる）
            try { tx_replay_streamer->stopTransmit(); }
            catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] destroyDevice: Replay stopTransmit failed: " << e.what() << std::endl; reportException(tx_replay_streamer->name, "destroyDevice Replay stopTransmit", e.what()); }
            catch(...) { std::cout << "[uhd_rfnoc.cpp] destroyDevice: Replay stopTransmit failed: unknown exception" << std::endl; reportException(tx_replay_streamer->name, "destroyDevice Replay stopTransmit", "unknown exception"); }
        }
    }

    delete dev;
    handler.dev = nullptr;
}


// setParam の "for" の要素．"<ブロック>:<ポート>"．ポートは全桁が数字で uint32_t に収まること（起動時の parseBlockAndPort は
// 先頭の数字だけを読む・桁あふれで丸めるので，ここだけ厳しくする）．省略すると 0
static BlockAndPort parseRadioPortStrict(std::string const& str)
{
    // block_id_t は NUL より後ろを見ないので，NUL を含む名前（JSON の \u0000）は断る
    if(str.find('\0') != std::string::npos) throw std::runtime_error("the name contains a NUL byte");
    auto pos = str.find(':');
    if(pos == std::string::npos) return BlockAndPort{uhd::rfnoc::block_id_t(str), 0};

    std::string digits = str.substr(pos + 1);
    if(digits.empty() || digits.size() > 10 || digits.find_first_not_of("0123456789") != std::string::npos)
        throw std::runtime_error("the port must be a number");
    unsigned long long port = std::stoull(digits);
    if(port > UINT32_MAX) throw std::runtime_error("the port is too large");
    return BlockAndPort{uhd::rfnoc::block_id_t(str.substr(0, pos)), static_cast<uint32_t>(port)};
}


static std::vector<RadioTarget> pickRadios(Device const& dev, ezsdr::ParamKey k, ezsdr::ParamValue const* pv, std::string_view key, char const* verb)
{
    char const* dir = k.tx ? "TX" : "RX";
    std::vector<RadioTarget> all;
    for(auto const& [id, t]: k.tx ? dev.txRadios : dev.rxRadios) all.push_back(t);
    if(all.empty()) throw ezsdr::ParamReject(std::format("{} {}: this device has no {} channels", verb, key, dir));
    if(!(pv && pv->hasTargets)) return all;

    std::vector<RadioTarget> targets;
    for(auto const& name: pv->names) {
        BlockAndPort bap;
        try { bap = parseRadioPortStrict(name); }
        catch(std::exception const& e) { throw ezsdr::ParamReject(std::format("setParam {}: invalid value: '{}' is not a Radio port ({})", key, name, e.what())); }

        auto it = std::find_if(all.begin(), all.end(), [&](RadioTarget const& t){ return t.bap.id == bap.id && t.bap.port == bap.port; });
        if(it == all.end()) throw ezsdr::ParamReject(std::format("{} {}: {} is not configured for {}", verb, key, name, dir));
        targets.push_back(*it);
    }
    return targets;
}


void setParam(DeviceHandler handler, char const* key_, uint64_t keylen, char const* value, uint64_t valuelen, uint8_t const* info, uint64_t infolen)
{
    // D側はnothrowなので，例外は必ずここで止める
    try {
        Device* dev = handler.dev;
        std::string_view key(key_, keylen);
        std::string_view jsonstr(value, valuelen);

        if(key == "set_time_unknown_pps_to_zero") {
            ezsdr::requireJson(key, jsonstr);
            std::cout << "[uhd_rfnoc.cpp] set_time_unknown_pps_to_zero" << std::endl;
            dev->asyncTaskPool.removeDone();
            dev->asyncTaskPool.enqueue([dev, mark = ezsdr::currentReportMark()](){
                // std::asyncのfutureに入った例外は誰も読まないので，ここで記録する．命令（TIME_SYNC・SYNC）の印を付ける．
                // 命令は wait_set_time_unknown_pps でこの作業を待ってから印を手放す
                ezsdr::ReportMarkScope scope(mark);
                try {
                    std::cout << "[uhd_rfnoc.cpp] start set_time_unknown_pps_to_zero" << std::endl;
                    std::lock_guard<std::shared_mutex> lock(dev->timemtx);
                    // UHD の multi_usrp::set_time_unknown_pps（multi_usrp_rfnoc.cpp）と同じ手順．ただし最後に比べるのは Radio ではなく timekeeper の時刻
                    auto& graph = *dev->graph;
                    size_t const nmb = graph.get_num_mboards();
                    auto tk0 = graph.get_mb_controller(0)->get_timekeeper(0);

                    // 1. PPS の縁（mboard 0 の timekeeper 0 の last_pps が変わる）を最大 1.1 秒待つ
                    auto const deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(1100);
                    auto const last_pps = tk0->get_time_last_pps();
                    while(tk0->get_time_last_pps() == last_pps) {
                        if(std::chrono::steady_clock::now() > deadline)
                            throw std::runtime_error("no PPS edge on mboard 0 within 1.1 s (check \"timeref\" and the PPS input); the device time was not changed");
                        std::this_thread::sleep_for(std::chrono::milliseconds(1));
                    }

                    // 2. 全 mboard の全 timekeeper に，次の縁で 0 になるよう書く
                    for(size_t m = 0; m < nmb; ++m) {
                        auto mbc = graph.get_mb_controller(m);
                        for(size_t k = 0; k < mbc->get_num_timekeepers(); ++k)
                            mbc->get_timekeeper(k)->set_time_next_pps(uhd::time_spec_t(0, 0.0));
                    }

                    // 3. 次の縁を越えるまで待つ
                    std::this_thread::sleep_for(std::chrono::seconds(1));

                    // 4. mboard 間の時刻を比べる．直さず記録だけ．外の PPS でそろえられない（time source が internal などの）
                    // マザーボードがあれば，0〜1秒ずれるので比べない（D の isPpsTimeSource と同じ判定）
                    bool pps = true;
                    try {
                        for(size_t m = 0; m < nmb; ++m) {
                            const std::string src = graph.get_mb_controller(m)->get_time_source();
                            pps = pps && (src == "external" || src == "gpsdo" || src == "_external_");
                        }
                    } catch(std::exception const&) { pps = false; }    // 読めなければ local（起動時に記録してある）
                    for(size_t m = 0; pps && m < nmb; ++m) {
                        auto mbc = graph.get_mb_controller(m);
                        for(size_t k = 0; k < mbc->get_num_timekeepers(); ++k) {
                            // UHD と同じく，比べるたびに基準を読み直す（読み出しの時間を差に入れない）
                            uhd::time_spec_t const t0 = tk0->get_time_now();
                            uhd::time_spec_t const t = mbc->get_timekeeper(k)->get_time_now();
                            if(t < t0 || (t - t0) > uhd::time_spec_t(0.01))
                                reportFailure(ezsdr::DEVICE_ERROR, dev->name, "[uhd_rfnoc.cpp] ",
                                    std::format("set_time_unknown_pps_to_zero: time of mboard {} timekeeper {} is {} s, mboard 0 is {} s", m, k, t.get_real_secs(), t0.get_real_secs()));
                        }
                    }
                    std::cout << "[uhd_rfnoc.cpp] end set_time_unknown_pps_to_zero" << std::endl;
                }
                catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] set_time_unknown_pps_to_zero failed: " << e.what() << std::endl; reportException(dev->name, "set_time_unknown_pps_to_zero", e.what()); }
                catch(...) { std::cout << "[uhd_rfnoc.cpp] set_time_unknown_pps_to_zero failed: unknown exception" << std::endl; reportException(dev->name, "set_time_unknown_pps_to_zero", "unknown exception"); }
            });
        }
        else if(key == "wait_set_time_unknown_pps") {
            ezsdr::requireJson(key, jsonstr);
            std::cout << "[uhd_rfnoc.cpp] wait_set_time_unknown_pps" << std::endl;
            // タスクは timemtx を排他で取るので，ロックを持たずに待つ
            dev->asyncTaskPool.waitAll();
            std::cout << "[uhd_rfnoc.cpp] end wait_set_time_unknown_pps" << std::endl;
        }
        else {
            // 周波数と利得．UHD を呼ぶ前に，全対象の範囲を調べる（UHD は範囲外を黙って丸める）．1 つでも外なら何も変えない
            auto k = ezsdr::parseParamKey(key);
            if(!k) throw ezsdr::ParamReject(std::format("setParam: unknown key '{}'", key));
            auto pv = ezsdr::parseParamValue(key, jsonstr, "for");
            auto targets = pickRadios(*dev, *k, &pv, key, "setParam");

            // 時刻合わせの最中は待つ．これで，設定を変える文脈は一度に 1 つになる
            std::shared_lock<std::shared_mutex> lock(dev->timemtx);

            std::vector<uhd::rfnoc::radio_control::sptr> radios;
            for(auto& t: targets) {
                auto radio = dev->graph->get_block<uhd::rfnoc::radio_control>(t.bap.id);
                if(k->freq) ezsdr::checkParamRange(key, pv.value, k->tx ? radio->get_tx_frequency_range(t.bap.port) : radio->get_rx_frequency_range(t.bap.port), t.label);
                else        ezsdr::checkParamRange(key, pv.value, k->tx ? radio->get_tx_gain_range(t.bap.port) : radio->get_rx_gain_range(t.bap.port), t.label);
                radios.push_back(radio);
            }

            for(size_t i = 0; i < targets.size(); ++i) {
                auto& radio = radios[i];
                auto port = targets[i].bap.port;
                std::cout << "[uhd_rfnoc.cpp] setParam " << key << " = " << pv.value << " for " << targets[i].label << std::endl;
                applyParam(*radio, port, *k, pv.value);
            }
        }
    }
    catch(ezsdr::ParamReject const& e) { reportFailure(ezsdr::COMMAND_REJECTED, handler.dev->name, "[uhd_rfnoc.cpp] ", e.what()); }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] setParam failed: " << e.what() << std::endl; reportException(handler.dev->name, "setParam", e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] setParam failed: unknown exception" << std::endl; reportException(handler.dev->name, "setParam", "unknown exception"); }
}


ezsdr::String getParam(DeviceHandler handler, char const* key_, ulong keylen, uint8_t const* info, ulong infolen)
{
    try {
        Device* dev = handler.dev;
        std::string_view key(key_, keylen);
        nlohmann::json value;

        if(key == "wait_set_time_unknown_pps") {
            std::cout << "[uhd_rfnoc.cpp] wait_set_time_unknown_pps" << std::endl;
            // タスクは timemtx を排他で取るので，ロックを持たずに待つ
            dev->asyncTaskPool.waitAll();
            std::cout << "[uhd_rfnoc.cpp] end wait_set_time_unknown_pps" << std::endl;
        }
        else if(key != "set_time_unknown_pps_to_zero") {
            auto k = ezsdr::parseParamKey(key);
            if(!k) throw ezsdr::ParamReject(std::format("getParam: unknown key '{}'", key));
            auto targets = pickRadios(*dev, *k, nullptr, key, "getParam");

            std::shared_lock<std::shared_mutex> lock(dev->timemtx);
            value = nlohmann::json::object();
            for(auto& t: targets) {
                auto radio = dev->graph->get_block<uhd::rfnoc::radio_control>(t.bap.id);
                value[t.label] = readParam(*radio, t.bap.port, *k);
            }
        }

        return ezsdr::createString(value.dump());
    }
    catch(ezsdr::ParamReject const& e) { reportFailure(ezsdr::COMMAND_REJECTED, handler.dev->name, "[uhd_rfnoc.cpp] ", e.what()); }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] getParam failed: " << e.what() << std::endl; reportException(handler.dev->name, "getParam", e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] getParam failed: unknown exception" << std::endl; reportException(handler.dev->name, "getParam", "unknown exception"); }
    // 失敗の経路でも例外を出さない．空のStringはD側もC++側も空文字列として扱う
    try { return ezsdr::createString("null"); } catch(...) { return ezsdr::String{}; }
}


void setTimeNextPPS(DeviceHandler handler, int64_t fullsecs, double fracsecs)
{
    try {
        Device* dev = handler.dev;

        for (size_t i = 0; i < dev->graph->get_num_mboards(); ++i) {
            dev->graph->get_mb_controller(i)->get_timekeeper(0)->set_time_next_pps(uhd::time_spec_t(fullsecs, fracsecs));
        }
    }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] setTimeNextPPS failed: " << e.what() << std::endl; reportException(handler.dev->name, "setTimeNextPPS", e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] setTimeNextPPS failed: unknown exception" << std::endl; reportException(handler.dev->name, "setTimeNextPPS", "unknown exception"); }
}


void getTimeLastPPS(DeviceHandler handler, int64_t& fullsecs, double& fracsecs)
{
    try {
        Device* dev = handler.dev;
        uhd::time_spec_t time = dev->graph->get_mb_controller(0)->get_timekeeper(0)->get_time_last_pps();

        fullsecs = time.get_full_secs();
        fracsecs = time.get_frac_secs();
        return;
    }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] getTimeLastPPS failed: " << e.what() << std::endl; reportException(handler.dev->name, "getTimeLastPPS", e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] getTimeLastPPS failed: unknown exception" << std::endl; reportException(handler.dev->name, "getTimeLastPPS", "unknown exception"); }
    fullsecs = 0;
    fracsecs = 0;
}


uint64_t setTransmitSignal(TxReplayStreamerHandler handler, void const* const* signals, uint64_t sample_size, uint64_t num_samples)
{
    try {
        return handler.streamer->setTransmitSignal(signals, sample_size, num_samples);
    }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] Replay setTransmitSignal failed: " << e.what() << std::endl; reportException(handler.streamer->name, "Replay setTransmitSignal", e.what(), ezsdr::TX_SIGNAL_REJECTED); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] Replay setTransmitSignal failed: unknown exception" << std::endl; reportException(handler.streamer->name, "Replay setTransmitSignal", "unknown exception", ezsdr::TX_SIGNAL_REJECTED); }
    return 0;
}


void startTransmit(TxReplayStreamerHandler handler, uint8_t const* optArgs, uint64_t optArgsLength)
{
    try {
        handler.streamer->startTransmit(optArgs, optArgsLength);
    }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] Replay startTransmit failed: " << e.what() << std::endl; reportException(handler.streamer->name, "Replay startTransmit", e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] Replay startTransmit failed: unknown exception" << std::endl; reportException(handler.streamer->name, "Replay startTransmit", "unknown exception"); }
}

// 停止が全チャネルで成功したら true．例外を受けたら false（Dは再生が残っているかもしれないとみなす）
bool stopTransmit(TxReplayStreamerHandler handler)
{
    try {
        handler.streamer->stopTransmit();
        return true;
    }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] Replay stopTransmit failed: " << e.what() << std::endl; reportException(handler.streamer->name, "Replay stopTransmit", e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] Replay stopTransmit failed: unknown exception" << std::endl; reportException(handler.streamer->name, "Replay stopTransmit", "unknown exception"); }
    return false;
}


void checkTransmitError(TxReplayStreamerHandler handler)
{
    try {
        handler.streamer->checkError();
    }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] Replay checkTransmitError failed: " << e.what() << std::endl; reportException(handler.streamer->name, "Replay checkTransmitError", e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] Replay checkTransmitError failed: unknown exception" << std::endl; reportException(handler.streamer->name, "Replay checkTransmitError", "unknown exception"); }
}


uint getNumChannels(TxReplayStreamerHandler handler)
{
    return handler.streamer->num_channels;
}


void beginBurstTransmit(TxDefaultStreamerHandler handler, uint8_t const* optArgs, uint64_t optArgsLength)
{
    try {
        handler.streamer->beginBurstTransmit(optArgs, optArgsLength);
    }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] beginBurstTransmit failed: " << e.what() << std::endl; reportException(handler.streamer->name, "beginBurstTransmit", e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] beginBurstTransmit failed: unknown exception" << std::endl; reportException(handler.streamer->name, "beginBurstTransmit", "unknown exception"); }
}


void endBurstTransmit(TxDefaultStreamerHandler handler)
{
    try {
        handler.streamer->endBurstTransmit();
    }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] endBurstTransmit failed: " << e.what() << std::endl; reportException(handler.streamer->name, "endBurstTransmit", e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] endBurstTransmit failed: unknown exception" << std::endl; reportException(handler.streamer->name, "endBurstTransmit", "unknown exception"); }
}


uint64_t burstTransmit(TxDefaultStreamerHandler handler, void const* const* signals, uint64_t sample_size, uint64_t num_samples)
{
    try {
        return handler.streamer->burstTransmit(signals, sample_size, num_samples);
    }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] burstTransmit failed: " << e.what() << std::endl; reportException(handler.streamer->name, "burstTransmit", e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] burstTransmit failed: unknown exception" << std::endl; reportException(handler.streamer->name, "burstTransmit", "unknown exception"); }
    // D側のループは即座に再試行するので，例外が続いてもログとCPUを食い潰さないよう待つ
    std::this_thread::sleep_for(100ms);
    return 0;
}


uint getNumChannels(TxDefaultStreamerHandler handler)
{
    return handler.streamer->numChannel;
}


ezsdr::StreamerElementType getTxStreamerElementType(TxDefaultStreamerHandler handler)
{
    return handler.streamer->elementType;
}


void startContinuousReceive(RxDefaultStreamerHandler handler, uint8_t const* optArgs, uint64_t optArgsLength)
{
    try {
        handler.streamer->startContinuousReceive(optArgs, optArgsLength);
    }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] startContinuousReceive failed: " << e.what() << " (the controller still considers reception started; stop and start it again before requesting results, with a time for multi-channel streamers)" << std::endl; reportException(handler.streamer->name, "startContinuousReceive", e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] startContinuousReceive failed: unknown exception (the controller still considers reception started; stop and start it again before requesting results, with a time for multi-channel streamers)" << std::endl; reportException(handler.streamer->name, "startContinuousReceive", "unknown exception"); }
}


bool stopContinuousReceive(RxDefaultStreamerHandler handler, bool bounded)
{
    try {
        return handler.streamer->stopContinuousReceive(bounded);
    }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] stopContinuousReceive failed: " << e.what() << std::endl; reportException(handler.streamer->name, "stopContinuousReceive", e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] stopContinuousReceive failed: unknown exception" << std::endl; reportException(handler.streamer->name, "stopContinuousReceive", "unknown exception"); }
    return false;
}


uint64_t continuousReceive(RxDefaultStreamerHandler handler, void** buffptr, uint64_t sizeofElement, uint64_t numSamples)
{
    try {
        return handler.streamer->continuousReceive(buffptr, sizeofElement, numSamples);
    }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] continuousReceive failed: " << e.what() << std::endl; reportException(handler.streamer->name, "continuousReceive", e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] continuousReceive failed: unknown exception" << std::endl; reportException(handler.streamer->name, "continuousReceive", "unknown exception"); }
    // D側のループは即座に再試行するので，例外が続いてもログとCPUを食い潰さないよう待つ
    std::this_thread::sleep_for(100ms);
    return 0;
}


bool gridPeriod(RxDefaultStreamerHandler handler, uint64_t alignSize, double* tickRate, int64_t* stepTicks)
{
    try {
        return handler.streamer->gridPeriod(alignSize, tickRate, stepTicks);
    }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] gridPeriod failed: " << e.what() << std::endl; reportException(handler.streamer->name, "gridPeriod", e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] gridPeriod failed: unknown exception" << std::endl; reportException(handler.streamer->name, "gridPeriod", "unknown exception"); }
    return false;
}


// 直前の continuousReceive で受け取った先頭のサンプルの刻み．時刻が無ければ false（サンプルを受け取った読みの直後に呼ぶ）
bool lastRxTick(RxDefaultStreamerHandler handler, double tickRate, int64_t* tick)
{
    auto const& md = handler.streamer->md;
    if(!md.has_time_spec) return false;
    *tick = md.time_spec.to_ticks(tickRate);
    return true;
}


bool takeFirstSample(RxDefaultStreamerHandler handler, GridStart* info)
{
    return handler.streamer->grid.takeFirst(*info);
}


uint64_t nextGridIndex(RxDefaultStreamerHandler handler, uint64_t alignSize, double marginSec)
{
    try {
        return handler.streamer->nextGridIndex(alignSize, marginSec);
    }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] nextGridIndex failed: " << e.what() << std::endl; reportException(handler.streamer->name, "nextGridIndex", e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] nextGridIndex failed: unknown exception" << std::endl; reportException(handler.streamer->name, "nextGridIndex", "unknown exception"); }
    return UINT64_MAX;
}


bool restartOnGrid(RxDefaultStreamerHandler handler, uint64_t alignSize, uint64_t k)
{
    try {
        handler.streamer->restartOnGrid(alignSize, k);
        return true;
    }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] restartOnGrid failed: " << e.what() << std::endl; reportException(handler.streamer->name, "restartOnGrid", e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] restartOnGrid failed: unknown exception" << std::endl; reportException(handler.streamer->name, "restartOnGrid", "unknown exception"); }
    return false;
}


uint getNumChannels(RxDefaultStreamerHandler handler)
{
    return handler.streamer->numChannel;
}


ezsdr::StreamerElementType getRxStreamerElementType(RxDefaultStreamerHandler handler)
{
    return handler.streamer->elementType;
}


void setCaptureOrigin(RxReplayStreamerHandler handler, uint8_t const* optArgs, uint64_t optArgsLength)
{
    // D側はnothrowなので，例外は必ずここで止める．setOriginは先に原点を0にするので，失敗したときの原点は0（前の値ではない）
    try {
        handler.streamer->setOrigin(optArgs, optArgsLength);
    }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] setCaptureOrigin failed: " << e.what() << std::endl; reportException(handler.streamer->name, "setCaptureOrigin", e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] setCaptureOrigin failed: unknown exception" << std::endl; reportException(handler.streamer->name, "setCaptureOrigin", "unknown exception"); }
}


uint64_t alignedCapture(RxReplayStreamerHandler handler, void** buffptr, uint64_t sizeofElement, uint64_t numSamples, uint64_t alignSize, CaptureTime* time)
{
    // D側はnothrowなので，例外は必ずここで止める
    try {
        return handler.streamer->capture(buffptr, sizeofElement, numSamples, alignSize, time) ? numSamples : 0;
    }
    catch(std::exception const& e) {
        std::cout << "[uhd_rfnoc.cpp] Replay capture failed: " << e.what() << std::endl;
        reportException(handler.streamer->name, "Replay capture", e.what(), ezsdr::CAPTURE_FAILED);
    }
    catch(...) {
        std::cout << "[uhd_rfnoc.cpp] Replay capture failed: unknown exception" << std::endl;
        reportException(handler.streamer->name, "Replay capture", "unknown exception", ezsdr::CAPTURE_FAILED);
    }
    try { handler.streamer->cleanup(); } catch(...) {}
    return 0;
}


uint64_t getMaxCaptureSamples(RxReplayStreamerHandler handler)
{
    // D側はnothrowなので，例外は必ずここで止める．0を返すと，どの要求も「大きすぎる」として断られる
    try {
        return handler.streamer->maxSamples();
    }
    catch(std::exception const& e) { std::cout << "[uhd_rfnoc.cpp] getMaxCaptureSamples failed: " << e.what() << std::endl; reportException(handler.streamer->name, "getMaxCaptureSamples", e.what()); }
    catch(...) { std::cout << "[uhd_rfnoc.cpp] getMaxCaptureSamples failed: unknown exception" << std::endl; reportException(handler.streamer->name, "getMaxCaptureSamples", "unknown exception"); }
    return 0;
}


uint getNumChannels(RxReplayStreamerHandler handler)
{
    return handler.streamer->numChannel;
}


}