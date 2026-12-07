#include "errlog.hpp"
#include "uhd_usrp/multiusrp.cpp"
#include "uhd_usrp/looptx_rfnoc_replay_block.cpp"
#include "uhd_usrp/uhd_rfnoc.cpp"

// 直前の setup 系の失敗の理由．次の失敗まで有効な NUL 終端の文字列．D は直ちに複製する．main スレッドだけが呼ぶ（cpp/errlog.hpp）
extern "C" char const* ezsdrLastSetupError() noexcept
{
    return ezsdr::setupErrorStorage().c_str();
}
