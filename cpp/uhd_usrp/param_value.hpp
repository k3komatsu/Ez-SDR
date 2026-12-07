#pragma once
// setParam の値（JSON）の読み取りと、断る理由の型。UHD には触れない（MultiUSRP と UHD_RFNoC で共有する）
#include <nlohmann/json.hpp>
#include <cmath>
#include <cstdint>
#include <format>
#include <optional>
#include <stdexcept>
#include <string>
#include <string_view>
#include <vector>

namespace ezsdr {

// 命令を断る理由。setParam・getParam の入口が COMMAND_REJECTED として記録する（理由の文は what()）
struct ParamReject : std::runtime_error { using std::runtime_error::runtime_error; };

// "tx-freq"，"rx-freq"，"tx-gain"，"rx-gain"
struct ParamKey { bool tx; bool freq; };

inline std::optional<ParamKey> parseParamKey(std::string_view key)
{
    if(key == "tx-freq") return ParamKey{true, true};
    if(key == "rx-freq") return ParamKey{false, true};
    if(key == "tx-gain") return ParamKey{true, false};
    if(key == "rx-gain") return ParamKey{false, false};
    return std::nullopt;
}

// 値が JSON であることだけを確かめる（時刻合わせの 2 つのキーの値。中身は見ない）
inline void requireJson(std::string_view key, std::string_view jsonstr)
{
    if(jsonstr.find('\0') != std::string_view::npos)
        throw ParamReject(std::format("setParam {}: invalid value: the value contains a NUL byte", key));
    if(nlohmann::json::parse(jsonstr, nullptr, false).is_discarded())
        throw ParamReject(std::format("setParam {}: invalid value: not valid JSON", key));
}

struct ParamValue
{
    double value = 0;
    bool hasTargets = false;            // 対象の指定がある
    std::vector<int64_t> channels;      // "for-channels"（targetField がこれのとき）
    std::vector<std::string> names;     // "for"（targetField がこれのとき）
};

// 数値だけ，または {"value": 数値, <targetField>: [...]}．targetField は "for-channels"，"for"，nullptr（対象を受けない）．
// 知らない項目（"time" など）は断る．断るときの理由は ParamReject（"setParam <key>: invalid value: <理由>"）
inline ParamValue parseParamValue(std::string_view key, std::string_view jsonstr, char const* targetField)
{
    auto bad = [&](std::string const& why) {
        return ParamReject(std::format("setParam {}: invalid value: {}", key, why));
    };

    // 値の長さは D から別に渡る．NUL 以降を黙って捨てる読み取りを避けるため，生の NUL は読む前に断る
    if(jsonstr.find('\0') != std::string_view::npos) throw bad("the value contains a NUL byte");
    nlohmann::json j = nlohmann::json::parse(jsonstr, nullptr, false);
    if(j.is_discarded()) throw bad("not valid JSON");

    ParamValue pv;
    auto readNumber = [&](nlohmann::json const& n) {
        // nlohmann は NaN と Infinity を JSON として読まないが，1e999 は無限大になるので有限かも調べる
        if(!n.is_number() || !std::isfinite(n.get<double>())) throw bad("'value' must be a finite number");
        pv.value = n.get<double>();
    };

    if(j.is_number()) { readNumber(j); return pv; }
    if(!j.is_object()) throw bad("must be a number or an object with 'value'");

    for(auto it = j.begin(); it != j.end(); ++it)
        if(it.key() != "value" && !(targetField && it.key() == targetField))
            throw bad("unknown field '" + it.key() + "'");

    if(!j.contains("value")) throw bad("missing 'value'");
    readNumber(j["value"]);

    if(targetField && j.contains(targetField)) {
        auto const& t = j[targetField];
        bool byName = std::string_view(targetField) == "for";
        if(!t.is_array() || t.empty())
            throw bad(byName ? "'for' must be a non-empty array of strings"
                             : std::format("'{}' must be a non-empty array of channel numbers", targetField));
        for(auto const& e: t) {
            if(byName) {
                if(!e.is_string()) throw bad("'for' must be a non-empty array of strings");
                pv.names.push_back(e.get<std::string>());
            } else {
                if(!e.is_number_integer() || e.get<int64_t>() < 0)
                    throw bad(std::format("'{}' must be a non-empty array of channel numbers", targetField));
                pv.channels.push_back(e.get<int64_t>());
            }
        }
        pv.hasTargets = true;
    }
    return pv;
}

// 範囲の検査．UHD の meta_range_t の部分範囲のどれかに入っていればよい（両端を含む．範囲の間の値は断る．刻みの丸めは許す）．
// 外なら断る．who は "channel 0"，"0/Radio#0:0" など
template<class Range>
inline void checkParamRange(std::string_view key, double v, Range const& r, std::string const& who)
{
    if(r.empty()) throw ParamReject(std::format("setParam {}: no supported range for {}", key, who));
    for(auto const& sub: r)
        if(v >= sub.start() && v <= sub.stop()) return;
    throw ParamReject(std::format("setParam {}: {} is out of range [{}, {}] for {}", key, v, r.start(), r.stop(), who));
}

}
