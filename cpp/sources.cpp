#include <cstdio>
#include "errlog.hpp"
#include "uhd_usrp/param_value.hpp"
#include "uhd_usrp/multiusrp.cpp"
#include "uhd_usrp/uhd_rfnoc.cpp"

// 直前の setup 系の失敗の理由．次の失敗まで有効な NUL 終端の文字列．D は直ちに複製する．main スレッドだけが呼ぶ（cpp/errlog.hpp）
extern "C" char const* ezsdrLastSetupError() noexcept
{
    return ezsdr::setupErrorStorage().c_str();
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
