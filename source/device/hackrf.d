module device.hackrf;

import std.json;
import std.stdio;
import std.string;

import libhackrf;
import device;
import types;
import utils : UniqueArray;
import multithread;
import core.atomic : atomicLoad, atomicStore, atomicOp;
import core.stdc.stdio : snprintf;
import core.stdc.math : floor;
import errlog : report, reportf, ErrType;
import core.time : MonoTime, Duration, msecs, seconds;
import core.thread : Thread;


shared bool HACKRF_IS_INITIALIZED = false;

// libhackrf-d 0.0.3の束縛に無い（hackrf.hには無いが、hackrf.cで公開されている）。値はHACKRF_TRANSCEIVER_MODE_OFF = 0
extern(C) int hackrf_set_transceiver_mode(hackrf_device* device, int value) @nogc nothrow;
// 同じく束縛に無い。値はhackrf.hのenum clkin_ctrl_signal（P1 = 0，P22 = 1）。USB API 0x0109以上
extern(C) int hackrf_set_clkin_ctrl(hackrf_device* device, int signal) @nogc nothrow;

// 一度失敗した停止を呼び直すと，libhackrfは転送が組まれていないとしてOFFを送らずにERROR_OTHERを返す（hackrf.c の cancel_transfers）．
// そのときはOFFを直接送って，装置に届くようにする
private int stopOrOff(Stop)(Stop stop, hackrf_device* device) @nogc
{
    const r = stop(device);
    return r == hackrf_error.HACKRF_ERROR_OTHER ? hackrf_set_transceiver_mode(device, 0 /* HACKRF_TRANSCEIVER_MODE_OFF */) : r;
}


shared static ~this()
{
    if(HACKRF_IS_INITIALIZED) {
        hackrf_exit();
    }
}


void initHackRF()
{
    synchronized {
        if(!HACKRF_IS_INITIALIZED) {
            auto ret = hackrf_init();
            enforceHackRFError(ret, "hackrf_init failed.");
            HACKRF_IS_INITIALIZED = true;
        }
    }
}


private
void enforceHackRFError(int flag, string msg, string file = __FILE__, int line = __LINE__)
{
    if(flag != hackrf_error.HACKRF_SUCCESS) {
        import std.conv : to;
        auto errorName = hackrf_error_name(cast(hackrf_error) flag).fromStringz().to!string;
        throw new Exception(msg ~ "\n HackRF error name: " ~ errorName, file, line);
    }
}


// エラー記録簿への記録。コールバックはlibusbのスレッドで動くので、@nogc nothrowの経路だけを使う。
// 高い頻度で起きるもの（overflow、underflow）は固定の文面にして、記録簿でまとめられるようにする。
private:

void reportHackRFCallFailure(const(char)[] source, const(char)* func, int ret) @nogc nothrow
{
    // hackrf_error_name(LIBUSB)はプロセスで共有するlast_libusb_errorを読むので、別の装置の原因が混ざる。固定の名前にする
    const(char)* name = ret == hackrf_error.HACKRF_ERROR_LIBUSB ? "HACKRF_ERROR_LIBUSB" : hackrf_error_name(cast(hackrf_error) ret);
    reportf(ErrType.DEVICE_ERROR, source, "%s failed: %s (%d)", func, name, ret);
}

// hackrf_is_streamingがHACKRF_TRUE以外を返した（libhackrfは転送が1回失敗すると、コールバックを止めてstreamingを偽にする）
void reportHackRFStreamStopped(const(char)[] source, int ret) @nogc nothrow
{
    reportf(ErrType.DEVICE_ERROR, source, "hackrf_is_streaming: the transfer stopped (USB error); stop and start the transmit again (%s)",
            ret == hackrf_error.HACKRF_ERROR_LIBUSB ? "HACKRF_ERROR_LIBUSB" : hackrf_error_name(cast(hackrf_error) ret));
}

void reportHackRFRxOverflow(const(char)[] source) @nogc nothrow
{
    report(ErrType.RX_OVERFLOW, source, "RX queue full; samples dropped");
}

void reportHackRFTxUnderflow(const(char)[] source) @nogc nothrow
{
    report(ErrType.TX_UNDERFLOW, source, "no samples to transmit; zeros sent");
}

public:

enum ubyte BOARD_ID_PRALINE = 5;   // HackRF Pro。libhackrf-d 0.0.3のenumに無い


class HackRF : IDevice
{
    this(){}


    // hackrf_initはsetupで呼ぶ（失敗に装置の名前の場所を付けるため）
    void construct(){}


    // appの終了の後片付けで呼ばれる（ストリーマーのスレッドが止まったあと。keepDevicesの装置は呼ばれない）。後の装置のsetupが失敗したときも呼ばれる
    void destruct()
    {
        if(_device !is null) { hackrf_close(_device); _device = null; }
    }


    string nameImpl() shared @nogc const { return _name; }


    void setup(string name, JSONValue[string] configJSON)
    {
        _name = name;
        _mode = parseMode(name, configJSON["mode"].get!string);

        writefln("HackRF device setup: %s", _name);

        // setupの中のlibhackrfの失敗は、場所つきのConfigErrorにする（#44。keyが空なら devices.<名前>）
        const loc = "devices." ~ name;
        void check(int ret, string call, string key = "")
        {
            if(ret == hackrf_error.HACKRF_SUCCESS) return;
            throw setupFailure(key.length ? loc ~ "." ~ key : loc,
                format("%s failed: %s", call, hackrf_error_name(cast(hackrf_error) ret).fromStringz()));
        }
        // 失敗したHackRFはappの後片付けの対象にならない（devsに入る前）ので、ここで閉じる
        void closeOnFailure() { destruct(); }
        try initHackRF();
        catch(Exception e) throw setupFailure(loc, "hackrf_init failed: " ~ e.msg.splitLines()[$ - 1].strip().chompPrefix("HackRF error name: "));

        // デバイスのオープン
        writefln("Try to open HackRF device by serial: %s ...", configJSON["serial"].get!string);
        check(hackrf_open_by_serial(configJSON["serial"].get!string.toStringz(), &_device),
              format("hackrf_open_by_serial (serial %s)", configJSON["serial"].get!string));
        scope(failure) closeOnFailure();
        writefln("HackRF device %s is opened as %s mode...", configJSON["serial"].get!string, _mode == HackRFMode.TX ? "TX" : "RX");

        // 装置の種類（HackRF One・Proは同じVID/PIDなので、開いたあとにboard idで見分ける）
        check(hackrf_board_id_read(_device, &_boardId), "hackrf_board_id_read");
        const boardName = hackrf_board_id_name(cast(hackrf_board_id) _boardId).fromStringz().idup;
        char[256] ver = 0;
        const verRet = hackrf_version_string_read(_device, ver.ptr, 255);
        writefln("\tboard: %s (board id %s), firmware: %s", boardName, _boardId, verRet == hackrf_error.HACKRF_SUCCESS ? fromStringz(ver.ptr).idup : "unknown");

        // 装置を呼ぶ前の検査。ファームウェアv2026.01.xは、範囲外の周波数を起動時に断らず、送受信が黙って動かなくなる
        {
            double lo, hi;
            freqRange(_boardId, lo, hi);
            const f = configJSON["freq"].get!double;
            if(!(f >= lo && f < hi + 1))
                throw setupFailure("devices." ~ name ~ ".freq", format("%.0f is out of range [%.0f, %.0f] for %s.", f, lo, hi, boardName));
            if(_boardId == BOARD_ID_PRALINE)
                if(auto p = "HW_sync" in configJSON)
                    if(p.get!bool)
                        throw setupFailure("devices." ~ name ~ ".HW_sync", "not supported on HackRF Pro in this version (the trigger needs P1/P2 routing); remove it or set it to false.");
        }
        foreach(w; compatWarnings(_boardId, name, _mode == HackRFMode.TX, configJSON))
            writeln(w);

        // デバイスのサンプリングレートの設定
        check(hackrf_set_sample_rate(_device, configJSON["rate"].get!double), "hackrf_set_sample_rate", "rate");
        _rate = configJSON["rate"].get!double;
        writefln("\tsample rate set: %s", configJSON["rate"].get!double);

        // baseband_filter_bandwidthの設定
        if(auto p = "bw" in configJSON) {
            check(hackrf_set_baseband_filter_bandwidth(_device, cast(uint) p.get!double), "hackrf_set_baseband_filter_bandwidth", "bw");
            if(_boardId == BOARD_ID_PRALINE)
                writefln("\tbaseband filter bandwidth requested: %s (ignored on HackRF Pro)", p.get!double);
            else
                writefln("\tbaseband filter bandwidth set: %s", p.get!double);
        }

        // ハードウェア同期モードの設定
        if(auto p = "HW_sync" in configJSON) {
            check(hackrf_set_hw_sync_mode(_device, p.get!bool ? 1 : 0), "hackrf_set_hw_sync_mode", "HW_sync");
            writefln("\thardware sync mode set: %s", p.get!bool);
        }

        // 周波数の設定
        check(hackrf_set_freq(_device, cast(ulong) configJSON["freq"].get!double), "hackrf_set_freq", "freq");
        writefln("\tfrequency set: %s", cast(ulong) configJSON["freq"].get!double);
        atomicStore(_freq, cast(ulong) configJSON["freq"].get!double);

        // RF段のアンプを使うかどうかの設定(bool)
        if(auto p = "useRFAmp" in configJSON) {
            check(hackrf_set_amp_enable(_device, p.get!bool), "hackrf_set_amp_enable", "useRFAmp");
            writefln("\tRF amplifier set: %s", p.get!bool);
        }

        if(auto p = "useANTPwr" in configJSON) {
            check(hackrf_set_antenna_enable(_device, p.get!bool), "hackrf_set_antenna_enable", "useANTPwr");
            _antPwrSet = true;
            _antPwr = p.get!bool;
            writefln("\tantenna power set: %s", p.get!bool);
        }

        if(auto p = "gain" in configJSON) {
            if(_mode == HackRFMode.TX) {
                check(hackrf_set_txvga_gain(_device, p.get!uint), "hackrf_set_txvga_gain", "gain");
                writefln("\tTX VGA gain set: %s", p.get!uint);
                atomicStore(_gain, cast(long) p.get!uint);
            } else {
                check(hackrf_set_lna_gain(_device, p.get!uint), "hackrf_set_lna_gain", "gain");
                writefln("\tRX LNA gain set: %s", p.get!uint);
                atomicStore(_gain, cast(long) (p.get!uint & ~7u));   // libhackrfと同じく8の倍数に切り下げる
            }
        }

        // clkoutの設定
        if(auto p = "clkout" in configJSON) {
            check(hackrf_set_clkout_enable(_device, p.get!bool ? 1 : 0), "hackrf_set_clkout_enable", "clkout");
            writefln("\tclkout set: %s", p.get!bool);
        }

        if(auto p = "bufferSize" in configJSON) {
            _bufferSize = cast(size_t) p.get!ulong;
            writefln("\tbuffer size set: %s", _bufferSize);
            if(_mode == HackRFMode.TX && _bufferSize < 1024)
                writefln("\tTX buffer size is raised to 1024");
        } else {
            writefln("\tdefault buffer size: %s", _bufferSize);
        }

        // ProのCLKINをP1にする（#36）。ファームウェアv2026.01.3は起動時にP22（内部ヘッダ）を選ぶ（hackrf_core.c:1157。上流PR #1702で修正，未リリース）。
        // 初期化の受信（最初のモード切り替えでactivate_best_clock_sourceが動く）より前に行う。修正後のファームウェアでは既定を設定し直すだけ
        if(_boardId == BOARD_ID_PRALINE) {
            check(hackrf_set_clkin_ctrl(_device, 0 /* CLKIN_SIGNAL_P1 */), "hackrf_set_clkin_ctrl");
            writefln("\tHackRF Pro: CLKIN set to P1 (firmware v2026.01.3 boots with P22; upstream PR #1702)");
        }

        // Proの同調の状態の初期化（#36）。Proの設定をすべて終えたあと、最後に行う。失敗したら起動しない
        if(needsWarmUp(_boardId)) {
            const target = cast(ulong) configJSON["freq"].get!double;
            bool rxStarted;
            const err = warmUp(target, rxStarted);
            if(err !is null) throw setupFailure(loc, err);
            writefln("\tHackRF Pro: warmed up the tuning state (RX at %s Hz, then back to %s Hz)", detourFreq(target), target);
        }
    }


    IStreamer makeStreamer(string[] args) shared
    {
        if(_mode == HackRFMode.TX) {
            return new HackRFTxStreamerImpl!(ComplexInt!byte)(_name, this, _bufferSize);
        } else {
            return new HackRFRxStreamerImpl!(ComplexInt!byte)(_name, this, _bufferSize);
        }
    }


    // 周波数（"tx-freq"，"rx-freq"，Hz）と利得（"tx-gain"，"rx-gain"。TXはTX VGA、RXはLNA）。向きは"mode"と同じものだけ。
    // 時刻合わせの2つのキーは、@alldevsへのsync()の一斉送信のために黙って無視する
    void setParam(const(char)[] key, const(char)[] value, scope const(ubyte)[] optArgs) shared @nogc
    {
        if(isTimeSyncKey(key)) return;

        bool tx, freq;
        if(!parseParamKey(key, tx, freq)) {
            reportf(ErrType.COMMAND_REJECTED, nameImpl, "setParam: unknown key '%.*s'", cast(int) (key.length < 256 ? key.length : 256), key.ptr);
            return;
        }
        if(!directionMatches(key, tx, "setParam")) return;

        double v;
        const(char)* why = null;
        if(!parseNumber(value, v)) why = "HackRF accepts only a finite number";
        if(why) {
            reportf(ErrType.COMMAND_REJECTED, nameImpl, "setParam %.*s: invalid value: %s", cast(int) key.length, key.ptr, why);
            return;
        }

        applyParam(tx, freq, v);
    }


    // 検査を通った数値を設定する（"setParam"とSET_PARAMで共有）。向きは確かめてある。断る・失敗するときは記録してfalse
    private bool applyParam(bool tx, bool freq, double v) shared @nogc
    {
        const(char)[] key = tx ? (freq ? "tx-freq" : "tx-gain") : (freq ? "rx-freq" : "rx-gain");
        if(!freq && v != floor(v)) {
            reportf(ErrType.COMMAND_REJECTED, nameImpl, "setParam %.*s: invalid value: 'value' must be a whole number", cast(int) key.length, key.ptr);
            return false;
        }

        // 範囲外は、libhackrfを呼ぶ前に断る（libhackrfは周波数を検査せず、32ビットの欄に収まらない値を丸めて送り、
        // ファームウェアは範囲外のとき無線部を一時的にstandbyにする）。
        // 周波数：freqRange（下限は仕様、上限はファームウェアが受ける値）
        // 利得：TX VGAは0〜47、LNAは0〜40（8の倍数への切り下げは範囲の中の刻み）
        double lo = 0, hi = tx ? 47 : 40;
        if(freq) freqRange(_boardId, lo, hi);
        if(!(v >= lo && v < hi + 1)) {
            reportf(ErrType.COMMAND_REJECTED, nameImpl, "setParam %.*s: %.0f is out of range [%.0f, %.0f] for channel 0", cast(int) key.length, key.ptr, v, lo, hi);
            return false;
        }

        bool ok;
        synchronized(this) {
            auto h = (cast() this)._handler();
            if(freq) {
                const ret = hackrf_set_freq(h, cast(ulong) v);
                ok = ret == hackrf_error.HACKRF_SUCCESS;
                if(ok) {
                    atomicStore(_freq, cast(ulong) v);
                    // 初期化のあと、最初の開始の前に、周波数を経由の周波数と同じにすると、止まっているので値を覚えるだけで、
                    // 開始のときにapplied_freqと一致して同調が省かれる（受信の表のまま送信される）。新しい値で初期化をやり直す。
                    // 開始（synchronized(_dev)。_devはこのHackRF）と同じ監視の中なので、開始と同時には走らない。
                    // 一度開始したあとは、デバイスのモードが変わらないので、この問題は起きない（_warmPendingは下りている）。
                    // 失敗はDEVICE_ERRORに記録する。やり直しの中で、デバイスの周波数をgetParamの値（v）に送り直し、
                    // 受信を始めたあとの失敗なら経由の周波数を更新する（_warmPendingは上げたまま）。失敗が続くときは、止めて起動し直す
                    // やり直しはこのスレッド（TCPの命令の処理）で動くので、その間、ほかの命令の処理は待たされる
                    if(shouldRedoWarmUp(atomicLoad(_warmPending), cast(ulong) v, atomicLoad(_warmDetour))) {
                        auto redo = assumeNoGC(&(cast() this).redoWarmUp);
                        if(auto msg = redo(cast(ulong) v)) {
                            reportf(ErrType.DEVICE_ERROR, nameImpl, "%s", msg);
                            ok = false;
                        }
                    }
                } else reportHackRFCallFailure(nameImpl, "hackrf_set_freq", ret);
            } else if(tx) {
                const ret = hackrf_set_txvga_gain(h, cast(uint) v);
                ok = ret == hackrf_error.HACKRF_SUCCESS;
                if(ok) atomicStore(_gain, cast(long) cast(uint) v);
                else reportHackRFCallFailure(nameImpl, "hackrf_set_txvga_gain", ret);
            } else {
                const ret = hackrf_set_lna_gain(h, cast(uint) v);
                ok = ret == hackrf_error.HACKRF_SUCCESS;
                if(ok) atomicStore(_gain, cast(long) (cast(uint) v & ~7u));
                else reportHackRFCallFailure(nameImpl, "hackrf_set_lna_gain", ret);
            }
        }
        return ok;
    }


    // SET_PARAM・GET_PARAM（チャネルは0だけ）。読み返しは最後に設定した値（libhackrfには読む関数が無い）
    bool setChannel(bool tx, bool freq, double v, out double actual) shared @nogc
    {
        return applyParam(tx, freq, v) && getChannel(tx, freq, actual);
    }


    bool getChannel(bool tx, bool freq, out double value) shared @nogc
    {
        if(freq) { value = atomicLoad(_freq); return true; }
        const g = atomicLoad(_gain);
        if(g < 0) {
            report(ErrType.COMMAND_REJECTED, nameImpl, "getParam gain: the gain has not been set since startup");
            return false;
        }
        value = g;
        return true;
    }


    // 最後に設定した値（libhackrfには読む関数が無い）。{"0": 2450000000.0}。起動時に利得を設定していなければ{"0": null}
    UniqueArray!char getParam(const(char)[] key, scope const(ubyte)[] optArgs) shared @nogc
    {
        if(isTimeSyncKey(key)) return typeof(return).init;

        bool tx, freq;
        if(!parseParamKey(key, tx, freq)) {
            reportf(ErrType.COMMAND_REJECTED, nameImpl, "getParam: unknown key '%.*s'", cast(int) (key.length < 256 ? key.length : 256), key.ptr);
            return text("null");
        }
        if(!directionMatches(key, tx, "getParam")) return text("null");

        char[48] b = void;
        int n;
        if(freq) {
            n = snprintf(b.ptr, b.length, `{"0": %llu.0}`, cast(ulong) atomicLoad(_freq));
        } else {
            const g = atomicLoad(_gain);
            n = g < 0 ? snprintf(b.ptr, b.length, `{"0": null}`) : snprintf(b.ptr, b.length, `{"0": %lld.0}`, cast(long) g);
        }
        return text(b[0 .. n]);
    }
    void query(scope const(ubyte)[] optArgs, scope void delegate(scope const(ubyte)[]) writer) shared @nogc {}


    // Proの同調の状態の初期化（#36）。
    // ファームウェアv2026.01.3のradio_set_frequency（radio.c）は、止まっている間は値を覚えるだけで、動いている間は、
    // 前回適用した周波数（applied_freq。リセットでしか消えない）と同じなら同調し直さない。Proは受信と送信で同調表が違うので、
    // 前のセッションが同じ周波数で受信していると、送信の同調表が適用されない（実測：2.4 GHzで10 MHz低い）。
    // そこで、起動時に別の周波数で一度受信を始めて止め、applied_freqを目的と違う値にしておく。
    // 止めたあとで目的の周波数を設定する（止まっているので値を覚えるだけ）ので、利用者が始めたときは、必ず今のモードの表で同調される。
    // 送信はしない。Oneは受信と送信で同じ同調なので何もしない
    enum warmUpTimeout = 1.seconds;
    enum warmUpInterval = 5.msecs;
    enum M0_MODE_IDLE = 0, M0_MODE_RX = 2;

    static bool needsWarmUp(ubyte boardId) @nogc nothrow pure { return boardId == BOARD_ID_PRALINE; }

    // 経由する周波数。目的 + 1 MHz。Proの上限（7250 MHz）を超えるなら - 1 MHz
    static ulong detourFreq(ulong f) @nogc nothrow pure
    {
        return f + 1_000_000 <= 7_250_000_000UL ? f + 1_000_000 : f - 1_000_000;
    }

    extern(C) static int discardCallback(hackrf_transfer* transfer) @nogc nothrow { return 0; }

    // M0の要求が、modeになって済む（request_flagが0）のを待つ。成功ならnull、失敗なら文面。
    // 判定にrequested_modeを使う理由（firmware/hackrf_usb/usb_api_transceiver.c:360-368,347-352、common/m0_state.c:26-39）：
    // 開始はradio_switch_mode（同調）のあとにm0_set_mode(RX)が要求を書き、M0が消すまで待つ。
    // 停止はradio_switch_mode(OFF)のあとにm0_set_mode(IDLE)。つまり「requested_mode == mode && request_flag == 0」は、
    // 同調（または停止の処理）が終わったあとのm0_set_modeが戻ったことを示す。
    // active_modeは、M0がエラーでIDLEに落ちたときにも0になる（エラーとの区別がつかない）ので使わない
    static string waitM0(string what, ushort mode, scope int delegate(ref hackrf_m0_state) read,
                         scope void delegate(Duration) wait, scope MonoTime delegate() now, bool fixedName = false)
    {
        const deadline = now() + warmUpTimeout;
        for(;;) {
            hackrf_m0_state st;
            const r = read(st);
            if(r != hackrf_error.HACKRF_SUCCESS)
                return format("warm-up (%s): hackrf_get_m0_state failed: %s", what,
                              fixedName && r == hackrf_error.HACKRF_ERROR_LIBUSB ? "HACKRF_ERROR_LIBUSB" : hackrf_error_name(cast(hackrf_error) r).fromStringz().idup);
            if(st.requested_mode == mode && st.request_flag == 0) return null;
            if(now() >= deadline)
                return format("warm-up (%s): timed out after %s s (requested_mode %s, request_flag %s, active_mode %s)",
                              what, warmUpTimeout.total!"seconds", st.requested_mode, st.request_flag, st.active_mode);
            wait(warmUpInterval);
        }
    }

    // 成功ならnull、失敗なら起動のエラーの文面（どの段か入る）。受信を始めたあとの失敗は、止めてから返す。
    // 最初にOFFを要求してIDLEを待つ理由：前の利用者が異常終了してRXのままだと、requested_modeが前回のRXのままで、
    // 今回のRXの完了と取り違える。先にIDLEにしておけば、そのあとに見えるRXは今回の要求のものになる。
    // （hackrf_stop_rxは、転送を組んでいないとOFFを送らずにHACKRF_ERROR_OTHERを返す（hackrf.c:230-265）ので、OFFを直接送る）
    // rxStartedは、hackrf_start_rxが成功したか（これ以降は、ファームウェアのapplied_freqが経由の周波数になりうる）。
    // fixedNameは、実行中（setParam）の経路で、LIBUSBの名前を固定にする（hackrf_error_nameは共有のlast_libusb_errorを読み、別の装置の原因が混ざる）
    static string warmUpTuning(ulong target, scope int delegate(ulong) setFreq, scope int delegate() off, scope int delegate() startRx,
                               scope int delegate() stopRx, scope int delegate(ref hackrf_m0_state) read,
                               scope void delegate(Duration) wait, scope MonoTime delegate() now,
                               out bool rxStarted, bool fixedName = false)
    {
        rxStarted = false;
        string nm(int r) { return fixedName && r == hackrf_error.HACKRF_ERROR_LIBUSB ? "HACKRF_ERROR_LIBUSB" : hackrf_error_name(cast(hackrf_error) r).fromStringz().idup; }
        string fail(string what, int r) { return format("warm-up: %s failed: %s", what, nm(r)); }
        int r = off();
        if(r != hackrf_error.HACKRF_SUCCESS) return fail("hackrf_set_transceiver_mode (OFF)", r);
        if(auto e = waitM0("waiting for initial IDLE", M0_MODE_IDLE, read, wait, now, fixedName)) return e;
        r = setFreq(detourFreq(target));
        if(r != hackrf_error.HACKRF_SUCCESS) return fail("hackrf_set_freq (detour)", r);
        r = startRx();
        if(r != hackrf_error.HACKRF_SUCCESS) return fail("hackrf_start_rx", r);
        rxStarted = true;
        if(auto e = waitM0("waiting for RX", M0_MODE_RX, read, wait, now, fixedName)) {
            // 開始の途中の後片付けの残りは、setupのscope(failure)のhackrf_close（OFFを送る）に任せる
            const r2 = stopRx();
            if(r2 != hackrf_error.HACKRF_SUCCESS) e ~= format("; hackrf_stop_rx also failed: %s", nm(r2));
            return e;
        }
        r = stopRx();
        if(r != hackrf_error.HACKRF_SUCCESS) return fail("hackrf_stop_rx", r);
        if(auto e = waitM0("waiting for IDLE", M0_MODE_IDLE, read, wait, now, fixedName)) return e;
        r = setFreq(target);
        if(r != hackrf_error.HACKRF_SUCCESS) return fail("hackrf_set_freq (target)", r);
        return null;
    }

    // 初期化の結果に応じた、経由の周波数と_warmPendingの更新。
    // 成功：経由の周波数を覚え、開始まで待つ。失敗：受信を始めたあとなら、applied_freqが新しい経由の周波数になりうるので、
    // 経由の周波数を新しくする（_warmPendingは変えない。やり直し中なら上がったまま）。受信を始める前なら、どちらも変えない
    static void warmStateAfter(string err, bool rxStarted, ulong target, ref ulong detour, ref bool pending)
    {
        if(err is null) { detour = detourFreq(target); pending = true; }
        else if(rxStarted) detour = detourFreq(target);
    }

    // 実際の装置でwarmUpTuningを行い、状態を更新する。呼ぶ側がsynchronized(this)の中で呼ぶ（setupは開始前の一人、setParamはsynchronized(this)の中）
    private string warmUp(ulong target, out bool rxStarted, bool fixedName = false)
    {
        const err = warmUpTuning(target,
            (ulong f) { return hackrf_set_freq(_device, f); },
            { return hackrf_set_transceiver_mode(_device, 0 /* HACKRF_TRANSCEIVER_MODE_OFF */); },
            { return hackrf_start_rx(_device, &discardCallback, null); },
            { return hackrf_stop_rx(_device); },
            (ref hackrf_m0_state st) { return hackrf_get_m0_state(_device, &st); },
            (Duration d) { Thread.sleep(d); },
            { return MonoTime.currTime; }, rxStarted, fixedName);
        ulong det = atomicLoad(_warmDetour); bool pend = atomicLoad(_warmPending);
        warmStateAfter(err, rxStarted, target, det, pend);
        atomicStore(_warmDetour, det); atomicStore(_warmPending, pend);
        return err;
    }

    // 初期化が失敗したあとの、ベストエフォートの後片付け（失敗は文面に足す）。
    // 受信を始めていたらRXのまま残りうるので、OFFを送る（setupの経路ではhackrf_closeがする）。
    // そのあと、デバイスが覚えている周波数を、getParamの値（新しい目的の値）に合わせて送り直す
    static string redoCleanup(string err, bool rxStarted, ulong v, scope int delegate() off, scope int delegate(ulong) setFreq)
    {
        if(rxStarted) off();
        const r = setFreq(v);
        if(r != hackrf_error.HACKRF_SUCCESS)
            err ~= format("; hackrf_set_freq (resend) also failed: %s", r == hackrf_error.HACKRF_ERROR_LIBUSB ? "HACKRF_ERROR_LIBUSB" : hackrf_error_name(cast(hackrf_error) r).fromStringz().idup);
        return err;
    }

    static bool shouldRedoWarmUp(bool pending, ulong newFreq, ulong detour) @nogc nothrow pure { return pending && newFreq == detour; }

    private static auto assumeNoGC(T)(T t) @nogc nothrow
    {
        import std.traits : FunctionAttribute, SetFunctionAttributes, functionAttributes, functionLinkage;
        return cast(SetFunctionAttributes!(T, functionLinkage!T, functionAttributes!T | FunctionAttribute.nogc)) t;
    }

    // setParamから、GCを使う初期化のやり直しを呼ぶための、@nogcへの付け替え（失敗の文面はC文字列で返す）
    private const(char)* redoWarmUp(ulong v)
    {
        bool rx;
        auto err = warmUp(v, rx, true);
        if(err is null) {
            writefln("HackRF Pro: warmed up the tuning state again (RX at %s Hz, then back to %s Hz) because the new frequency equals the previous detour", detourFreq(v), v);
            return null;
        }
        err = redoCleanup(err, rx, v, { return hackrf_set_transceiver_mode(_device, 0); }, (ulong f) { return hackrf_set_freq(_device, f); });
        return err.toStringz();
    }

    // 利用者の開始が成功したら呼ぶ。開始のあとはモード（TXかRX）が変わらないので、同調の表も変わらず、再初期化は要らない
    void startSucceeded() shared @nogc nothrow { atomicStore(_warmPending, false); }


    // 周波数の範囲。下限は仕様、上限はファームウェア（firmware/common/tuning.c）が受ける値。
    // Pro以外は今までどおりOneの範囲（One：freq_mhz <= 7250なので7250999999 Hzまで。Pro：freq > 7250e6を断る）
    static void freqRange(ubyte boardId, out double lo, out double hi) @nogc nothrow pure
    {
        if(boardId == BOARD_ID_PRALINE) { lo = 1e5; hi = 7250000000.0; }
        else { lo = 1e6; hi = 7250999999.0; }
    }


    // HackRF Pro（MAX2831）で、One用の設定の効かない値への警告。起動は止めない。
    // "bw"は無視される（フィルタ幅はレートから決まる）。TX VGAは値が(gain<<1)|1で6ビットに頭打ち（31以上が同じ）。
    // LNAはlibhackrfが8の倍数に切り下げた値で、0と8、16と24、32と40が同じ段になる（firmware/common/max2831.c）
    static string[] compatWarnings(ubyte boardId, string name, bool tx, JSONValue[string] cfg)
    {
        string[] w;
        if(boardId != BOARD_ID_PRALINE) return w;
        const loc = "[EzSDR] WARNING: devices." ~ name ~ ".";
        if("bw" in cfg)
            w ~= loc ~ "bw: ignored on HackRF Pro (the filter width follows the sample rate); remove it.";
        if(auto p = "gain" in cfg) {
            const g = p.get!uint;
            // 受け付ける範囲（送信0〜47、受信0〜40）の値にだけ出す。範囲外はこのあとlibhackrfが断る
            if(tx && g >= 32 && g <= 47)
                w ~= loc ~ format("gain: %s has the same effect as 31 on HackRF Pro (the TX gain stops rising at 31).", g);
            else if(!tx && g <= 40) {
                const a = g & ~7u;
                if(a == 8 || a == 24 || a == 40)
                    w ~= loc ~ format("gain: %s has the same effect as %s on HackRF Pro (the LNA has 3 steps: 0 and 8, 16 and 24, 32 and 40 are the same).", g, a - 8);
            }
        }
        return w;
    }


    private hackrf_device* _handler() @nogc
    {
        return _device;
    }


    // ファームウェアはOFF（停止）でアンテナ給電を切るので、"useANTPwr"がある設定では開始の直前に毎回設定し直す。
    // 設定に無ければ何もしない。呼ぶ側がsynchronized(_dev)の中で呼ぶ
    private int restoreAntennaPower() @nogc
    {
        return _antPwrSet ? hackrf_set_antenna_enable(_device, _antPwr) : cast(int) hackrf_error.HACKRF_SUCCESS;
    }


  private:
    hackrf_device* _device;
    bool _antPwrSet;            // "useANTPwr"が設定にあるか（setupで決まり、あとは読むだけ）
    bool _antPwr;
    ubyte _boardId;             // hackrf_board_id_readの値。0（未読）は、Oneの範囲で扱う
    string _name;
    HackRFMode _mode;
    size_t _bufferSize = 128*1024;
    double _rate = 0;           // 設定のサンプルのレート（DESCRIBE）
    shared ulong _freq;         // 最後に設定した周波数（Hz）
    shared bool _warmPending;   // Pro：初期化のあと、利用者の開始がまだ一度も成功していない
    shared ulong _warmDetour;   // Pro：初期化で経由した周波数（applied_freqに残っている値）
    shared long _gain = -1;     // 最後に設定した利得（"mode"の向き）。-1は未設定

    enum HackRFMode
    {
        TX, RX
    }


    static UniqueArray!char text(const(char)[] s) @nogc
    {
        auto r = UniqueArray!char(s.length);
        r.array[] = s[];
        return r;
    }


    static bool isTimeSyncKey(const(char)[] key) @nogc nothrow
    {
        return key == "set_time_unknown_pps_to_zero" || key == "wait_set_time_unknown_pps";
    }


    static bool parseParamKey(const(char)[] key, out bool tx, out bool freq) @nogc nothrow
    {
        if(key == "tx-freq") { tx = true;  freq = true;  return true; }
        if(key == "rx-freq") { tx = false; freq = true;  return true; }
        if(key == "tx-gain") { tx = true;  freq = false; return true; }
        if(key == "rx-gain") { tx = false; freq = false; return true; }
        return false;
    }


    // "mode"と違う向きのキーは断る（HackRFのチャネルは1つで、向きは"mode"で決まる）
    private bool directionMatches(const(char)[] key, bool tx, const(char)* verb) shared @nogc
    {
        if(tx == (_mode == HackRFMode.TX)) return true;
        reportf(ErrType.COMMAND_REJECTED, nameImpl, "%s %.*s: this device has no %s channels", verb, cast(int) key.length, key.ptr, tx ? "TX".ptr : "RX".ptr);
        return false;
    }


    // JSONの数値だけを読む（{"value": ...}は受けない）。GCを使わない
    static bool parseNumber(const(char)[] s, out double v) @nogc nothrow
    {
        import core.stdc.stdlib : strtod;
        import core.stdc.math : isfinite;

        static bool ws(char c) { return c == ' ' || c == '\t' || c == '\n' || c == '\r'; }
        static bool digit(char c) { return c >= '0' && c <= '9'; }
        while(s.length && ws(s[0])) s = s[1 .. $];
        while(s.length && ws(s[$ - 1])) s = s[0 .. $ - 1];
        if(s.length == 0 || s.length >= 64) return false;

        // JSONの数値の文法：-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?
        size_t i = 0;
        if(s[i] == '-') ++i;
        if(i >= s.length || !digit(s[i])) return false;
        if(s[i] == '0') ++i;
        else while(i < s.length && digit(s[i])) ++i;
        if(i < s.length && s[i] == '.') {
            ++i;
            if(i >= s.length || !digit(s[i])) return false;
            while(i < s.length && digit(s[i])) ++i;
        }
        if(i < s.length && (s[i] == 'e' || s[i] == 'E')) {
            ++i;
            if(i < s.length && (s[i] == '+' || s[i] == '-')) ++i;
            if(i >= s.length || !digit(s[i])) return false;
            while(i < s.length && digit(s[i])) ++i;
        }
        if(i != s.length) return false;

        char[64] buf = void;
        buf[0 .. s.length] = s[];
        buf[s.length] = 0;
        char* end;
        v = strtod(buf.ptr, &end);
        return end == buf.ptr + s.length && isfinite(v);
    }


    // "TX"と"RX"以外は断る。"tx"がRXとして動いて、意図しない装置が送信しないようにするため
    static HackRFMode parseMode(string name, string mode)
    {
        if(mode == "TX") return HackRFMode.TX;
        if(mode == "RX") return HackRFMode.RX;
        throw new Exception(format("HackRF device '%s': \"mode\" must be \"TX\" or \"RX\", got \"%s\"", name, mode));
    }



    static class HackRFTxStreamerImpl(C) : IStreamer, IBurstTransmitter!C, ILoopTransmitter!C, IChannelRate, IParamChannel
    {
        bool hasParams(size_t channel) { return _dev !is null && channel == 0; }
        bool setChannelParam(size_t channel, bool freq, double value, out double actual) { return _dev.setChannel(true, freq, value, actual); }
        bool getChannelParam(size_t channel, bool freq, out double value) { return _dev.getChannel(true, freq, value); }

        double channelRate(size_t channel) { return _dev is null ? 0 : (cast() _dev)._rate; }

        this(string name, shared(HackRF) dev, size_t bufferSize = 32*1024)
        {
            _name = name;
            _dev = dev;
            // 開始時の4回のコールバックへ256サンプル以上ずつ配るため、下限は1024
            _queue = new LockFreeSPSCQueue!C(bufferSize < 1024 ? 1024 : bufferSize);
        }


        shared(IDevice) device() shared @nogc { return _dev; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        string nameImpl() shared @nogc const { return _name; }


        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexInt8; }


        void beginBurstTransmit(scope const(ubyte)[] q) @nogc
        {
            // 停止に失敗して残っていれば，先に止める（_started を消すと，次の STOP が装置に届かない）
            if(atomicLoad(_started)) {
                this.endBurstTransmit(null);
                if(atomicLoad(_started)) return;    // endBurstTransmit が記録した
            }

            // 時刻つきの開始には対応しない。sync()が全送信に付けるので、記録せずに無視してすぐ開始する
            _firstTransmit = true;
            atomicStore(_started, false);
            atomicStore(_prefill, 0);
            _streamStopReported = false;
            _nextStreamCheck = MonoTime.init;

            // キューに溜まっているすべてのデータを消す
            // まだ送信していない状態なので，cast()で型を変換してunsharedな関数を呼び出しても良い
            (cast() _queue).clear();
        }


        void endBurstTransmit(scope const(ubyte)[] q) @nogc
        {
            // 開始前（転送が組まれていない）のhackrf_stop_txはERROR_OTHERを返すので呼ばない
            if(atomicLoad(_started)) {
                synchronized(_dev) {
                    auto ret  = stopOrOff(&hackrf_stop_tx, (cast() _dev)._handler());
                    if(ret != hackrf_error.HACKRF_SUCCESS) {
                        printf("hackrf_stop_tx failed\n");
                        reportHackRFCallFailure(_name, "hackrf_stop_tx", ret);
                        return;     // _started を残して，次の STOP をもう一度装置に送る
                    }
                }
            }

            // enforceHackRFError(ret, "hackrf_stop_tx failed.");
            atomicStore(_started, false);
            _firstTransmit = false;
        }


        void burstTransmit(scope const C[][] signal, scope const(ubyte)[] q, scope size_t[] txsamples) @nogc
        in(signal.length == 1, "signal must be a single channel signal")
        in(q.length == 0, "additional arguments is not supported")
        in(txsamples.length == 1, "txsamples must be a single element array")
        {
            txsamples[] = _queue.push(signal[0]);
            if(txsamples[0] == 0) {
                import core.thread;
                Thread.yield();
                checkStreaming();
            }

            // {
            //     foreach(i; 0 .. txsamples[0]) {
            //         printf("HackRF-TX: Sample %d, Re: %d, Im: %d\n", 
            //             cast(int) i, cast(int) signal[0][i].re, cast(int) signal[0][i].im);
            //     }
            // }

            // 最初の送信時にコールバックを登録
            // 待ち行列が満ちてから開始する（開始時の4回のコールバックは呼び出したスレッドで走り、その間は誰も積めない）
            if(_firstTransmit && _queue.filled) {
                synchronized(_dev) {
                    // 開始時の4回は待ち行列の1/4ずつ（256の倍数）を取る
                    atomicStore(_initChunk, (_queue.length / 4) & ~cast(size_t) 255);
                    // libhackrf v2022.09.1以降のhackrf_start_txは、転送を投入する前に、呼び出したスレッドでコールバックをTRANSFER_COUNT(4)回呼ぶ。
                    // その4回を数えて先行充填と見分ける（_startedは戻った後に立つので、投入後の最初の完了コールバックと区別できない）
                    atomicStore(_prefill, 4);
                    // アンテナ給電は停止で切れるので、開始のたびに設定し直す（失敗したら開始しない）
                    auto ret = (cast() _dev).restoreAntennaPower();
                    const(char)* call = "hackrf_set_antenna_enable";
                    if(ret == hackrf_error.HACKRF_SUCCESS) {
                        call = "hackrf_start_tx";
                        ret = hackrf_start_tx((cast() _dev)._handler(), &HackRFTxStreamerImpl.burstTransmitCallback, cast(void*) this);
                        printf("HackRF-TX: Start burst transmit...\n");
                    }
                    // enforceHackRFError(ret, "hackrf_start_tx failed.");
                    if(ret != hackrf_error.HACKRF_SUCCESS) {
                        printf("%s failed\n", call);
                        reportHackRFCallFailure(_name, call, ret);
                        // 自動ではやり直さない（LoopByBurstの位置が進んでおり、信号の途中から送ってしまう）。停止→開始で初期化される。
                        // 既知の制限：libhackrfは投入の途中で失敗するとtransfers_setupが偽のまま残り、hackrf_stop_txでも投入済みの転送を取り消せない
                        atomicStore(_prefill, 0);
                        _firstTransmit = false;
                    } else {
                        _firstTransmit = false;
                        atomicStore(_started, true);   // endBurstTransmitがhackrf_stop_txを呼ぶかどうかの判断にだけ使う
                        _dev.startSucceeded();
                    }
                }
            }


            import core.stdc.stdio : fflush, stdout;
            fflush(stdout);
        }


        mixin LoopByBurst!C;


      private:
        // 待ち行列が満杯のとき、間隔を空けて転送が生きているかを見る。止まっていたら、開始ごとに一度だけ記録する
        void checkStreaming() @nogc
        {
            if(!atomicLoad(_started) || _streamStopReported) return;
            const now = MonoTime.currTime;
            if(now < _nextStreamCheck) return;
            _nextStreamCheck = now + 100.msecs;
            int ret;
            // ロックは取らない：状態を読むだけで、開始・停止はこのスレッドの上で直列に走る。setParamが制御転送の間ずっと持つロックで、送信が待たされるのを避ける
            ret = hackrf_is_streaming((cast() _dev)._handler());
            if(ret != hackrf_error.HACKRF_TRUE) {
                _streamStopReported = true;
                reportHackRFStreamStopped(_name, ret);
            }
        }

        string _name;
        shared(HackRF) _dev;
        shared(LockFreeSPSCQueue!C) _queue;
        bool _isRunning = false;
        bool _firstTransmit = false;
        bool _streamStopReported = false;   // 転送の停止を記録済みか（開始で戻す）
        MonoTime _nextStreamCheck;          // 次にhackrf_is_streamingを呼んでよい時刻
        shared bool _started = false;   // hackrf_start_txが成功して戻った後（停止でhackrf_stop_txを呼ぶ判断にだけ使う）
        shared size_t _initChunk;       // 先行充填のコールバックが取る量の上限（サンプル数）
        shared size_t _prefill;         // 先行充填の残り回数（開始の直前に4。1以上なら先行充填で、underflowを記録しない）


        extern(C) static int burstTransmitCallback(hackrf_transfer* transfer)
        {
            shared(HackRFTxStreamerImpl) self = cast(shared(HackRFTxStreamerImpl)) transfer.tx_ctx;


            // 256サンプル（512バイト）の倍数だけ取る。半端はlibhackrfがゼロで埋めてしまうので、待ち行列に残して次の回に続ける
            immutable bufSamples = transfer.buffer_length / C.sizeof;
            immutable prefilling = atomicLoad(self._prefill) > 0;
            if(prefilling) atomicOp!"-="(self._prefill, 1);
            immutable cap = !prefilling ? bufSamples : (atomicLoad(self._initChunk) < bufSamples ? atomicLoad(self._initChunk) : bufSamples);
            size_t tryCount = 0;
            size_t numSamples = 0;
            while(numSamples == 0 && tryCount < 1000) {
                immutable avail = self._queue.lengthAcquire;
                immutable n = (avail < cap ? avail : cap) & ~cast(size_t) 255;
                if(n > 0) {
                    numSamples = self._queue.pop(cast(C[])transfer.buffer[0 .. n * C.sizeof]);
                    transfer.valid_length = cast(int) (numSamples * C.sizeof);
                } else {
                    import core.thread;
                    Thread.yield();
                }

                ++tryCount;
            }

            // printf("HackRF-TX: Transmitting %d samples...\n", cast(int) numSamples);
            // printf("HackRF-TX: %d buffer is valid.\n", cast(int) transfer.valid_length);
            if(numSamples == 0) {
                printf("HackRF-TX: No samples to transmit...\n");
                if(!prefilling)
                    reportHackRFTxUnderflow(cast(const(char)[]) self._name);
                printf("HackRF-TX: Fill zeros to the buffer.\n");
                // 送信するサンプルがない場合は，バッファをゼロで埋める
                // これをしないと，HackRFが今後一切callbackを呼ばなくなるみたい
                transfer.buffer[0 .. transfer.buffer_length] = 0;
                transfer.valid_length = transfer.buffer_length;
            }

            // if(numSamples > 8) {
            //     foreach(i; 0 .. 8) {
            //         printf("Re: %d, Im: %d\n", 
            //             cast(int) transfer.buffer[i * 2], cast(int) transfer.buffer[i * 2 + 1]);
            //     }
            // }

            import core.stdc.stdio : fflush, stdout;
            fflush(stdout);
            return 0;
        }
    }


    static class HackRFRxStreamerImpl(C) : IStreamer, IContinuousReceiver!C, IRxDropCounter, IChannelRate, IParamChannel
    {
        bool hasParams(size_t channel) { return _dev !is null && channel == 0; }
        bool setChannelParam(size_t channel, bool freq, double value, out double actual) { return _dev.setChannel(false, freq, value, actual); }
        bool getChannelParam(size_t channel, bool freq, out double value) { return _dev.getChannel(false, freq, value); }

        double channelRate(size_t channel) { return _dev is null ? 0 : (cast() _dev)._rate; }

        this(string name, shared(HackRF) dev, size_t bufferSize)
        {
            _name = name;
            _dev = dev;
            _queue = new LockFreeSPSCQueue!C(bufferSize);
            _drops = new LockFreeSPSCQueue!Drop(1024);
        }


        shared(IDevice) device() shared @nogc { return _dev; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        string nameImpl() shared @nogc const { return _name; }


        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexInt8; }


        void startContinuousReceive(scope const(ubyte)[] optArgs) @nogc
        {
            // バッファに溜まっているすべてのデータを消す
            // まだ受信していない状態なので，cast()で型を変換してunsharedな関数を呼び出しても良い
            (cast() _queue).clear();
            this._resetDrops();

            printf("HackRF-RX: Start continuous receive...\n");

            // 受信開始
            immutable wasStarted = atomicLoad(_started);    // 停止に失敗して残っていれば，開始の失敗の後の停止を装置に送る
            atomicStore(_started, false);
            synchronized(_dev) {
                // アンテナ給電は停止で切れるので、開始のたびに設定し直す（失敗したら開始しない）
                auto ret = (cast() _dev).restoreAntennaPower();
                const(char)* call = "hackrf_set_antenna_enable";
                if(ret == hackrf_error.HACKRF_SUCCESS) {
                    call = "hackrf_start_rx";
                    ret = hackrf_start_rx((cast() _dev)._handler(), &HackRFRxStreamerImpl.continuousReceiveCallback, cast(void*) this);
                }
                // enforceHackRFError(ret, "hackrf_start_rx failed.");
                if(ret != hackrf_error.HACKRF_SUCCESS) {
                    printf("%s failed\n", call);
                    reportHackRFCallFailure(_name, call, ret);
                    atomicStore(_started, wasStarted);
                } else {
                    atomicStore(_started, true);
                    _dev.startSucceeded();
                }
            }
        }


        void stopContinuousReceive(scope const(ubyte)[] optArgs) @nogc
        {
            // 開始が失敗したあと（転送が組まれていない）のhackrf_stop_rxは呼ばない
            if(atomicLoad(_started)) {
                synchronized(_dev) {
                    auto ret = stopOrOff(&hackrf_stop_rx, (cast() _dev)._handler());
                    // enforceHackRFError(ret, "hackrf_stop_rx failed.");
                    if(ret != hackrf_error.HACKRF_SUCCESS) {
                        printf("hackrf_stop_rx failed\n");
                        reportHackRFCallFailure(_name, "hackrf_stop_rx", ret);
                        return;     // _started を残して，次の STOP をもう一度装置に送る
                    }
                }
            }
            atomicStore(_started, false);
        }


        void singleReceive(scope C[][] buffers, scope const(ubyte)[] optArgs, scope size_t[] rxsamples) @nogc
        in(buffers.length == 1, "buffers must be a single channel buffer")
        in(rxsamples.length == 1, "rxsamples must be a single element array")
        {
            import std.algorithm : min;

            // 見える長さを先に読み，あとで捨てた位置の控えを読む（この長さに入る，捨てた後のサンプルの控えは，必ず見える）
            size_t n = _queue.lengthAcquire;
            for(;;) {
                if(!_haveDrop) _haveDrop = _drops.pop(_drop);
                if(!_haveDrop || _drop.at > _popped) break;
                _dropped += _drop.count;
                _lost |= _drop.lost;
                _haveDrop = false;
            }
            if(_haveDrop) n = min(n, _drop.at - _popped);   // 次の捨てた位置の手前まで
            rxsamples[] = _queue.pop(buffers[0][0 .. min(n, buffers[0].length)]);
            _popped += rxsamples[0];
        }


        double dropRate() @nogc { return _dev is null ? 0 : (cast() _dev)._rate; }


        ulong takeDropped(out bool unknown) @nogc
        {
            unknown = _lost;
            _lost = false;
            immutable r = _dropped;
            _dropped = 0;
            return r;
        }


      private:
        string _name;
        shared(HackRF) _dev;
        shared(LockFreeSPSCQueue!C) _queue;
        shared bool _started = false;   // hackrf_start_rxが成功して戻った後（停止でhackrf_stop_rxを呼ぶ判断にだけ使う）

        // 捨てた位置の控え：待ち行列に積んだ累計が at の所で count サンプル捨てた．lost は控えの待ち行列が溢れた所（結果に GAPS_UNKNOWN）
        static struct Drop { size_t at, count; bool lost; }
        shared(LockFreeSPSCQueue!Drop) _drops;
        size_t _pushed;             // 積んだ累計（コールバックだけが触る．次も同じ）
        size_t _heldDrop;           // 控えが満杯で積めていない，_pushed の位置で捨てた数．積めるまで後のサンプルも捨てて数に足す（位置がずれない）
        size_t _popped;             // 取り出した累計（受信のスレッドだけが触る．以下4つも同じ）
        Drop _drop;
        bool _haveDrop;
        ulong _dropped;
        bool _lost;

        // 開始の前（コールバックが動いていない）に呼ぶ
        void _resetDrops() @nogc
        {
            (cast() _drops).clear();
            _pushed = _popped = _heldDrop = 0;
            _haveDrop = _lost = false;
            _dropped = 0;
        }

        extern(C) static int continuousReceiveCallback(hackrf_transfer* transfer)
        {
            shared(HackRFRxStreamerImpl) self = cast(shared(HackRFRxStreamerImpl)) transfer.rx_ctx;
            
            C[] samplebuffer;
            samplebuffer = cast(C[]) transfer.buffer[0 .. transfer.valid_length];
            
            auto pushed = cast(size_t*) &self._pushed;
            auto held = cast(size_t*) &self._heldDrop;
            if(*held != 0 && self._drops.push(Drop(*pushed, *held, true))) *held = 0;

            size_t numRx = 0;
            size_t tryCount = 0;
            while(*held == 0 && samplebuffer.length && tryCount < 1000) {
                size_t num = self._queue.push(samplebuffer);
                samplebuffer = samplebuffer[num .. $];
                numRx += num;

                if(samplebuffer.length > 0) {
                    import core.thread;
                    Thread.yield();
                    ++tryCount;
                }
            }

            *pushed += numRx;
            if(samplebuffer.length != 0) {
                if(*held != 0 || !self._drops.push(Drop(*pushed, samplebuffer.length))) *held += samplebuffer.length;
                printf("HackRF-RX: Received %d samples, but only %d samples are stored in the queue.\n", 
                    cast(int) (transfer.valid_length / C.sizeof), cast(int) numRx);
                reportHackRFRxOverflow(cast(const(char)[]) self._name);
            }

            return 0;
        }
    }
}


// 記録の文面と、コールバックの記録の経路。ハードウェアは使わない（待ちは1000回のyieldで終わる）
unittest
{
    import errlog : resetForTest, testCount;
    import std.string : fromStringz;

    resetForTest();
    reportHackRFCallFailure("hrf", "hackrf_start_rx", hackrf_error.HACKRF_ERROR_BUSY);
    assert(testCount(ErrType.DEVICE_ERROR, "hrf", "hackrf_start_rx failed: ") == 1);
    assert(testCount(ErrType.DEVICE_ERROR, "hrf", "hackrf_start_rx failed: " ~ hackrf_error_name(hackrf_error.HACKRF_ERROR_BUSY).fromStringz) == 1);
    // LIBUSBは固定の名前（hackrf_error_nameを呼ばない）
    reportHackRFCallFailure("hrf2", "hackrf_stop_rx", hackrf_error.HACKRF_ERROR_LIBUSB);
    assert(testCount(ErrType.DEVICE_ERROR, "hrf2", "hackrf_stop_rx failed: HACKRF_ERROR_LIBUSB (") == 1);
    // 同じ失敗は1件にまとまる
    reportHackRFCallFailure("hrf", "hackrf_start_rx", hackrf_error.HACKRF_ERROR_BUSY);
    assert(testCount(ErrType.DEVICE_ERROR, "hrf", "hackrf_start_rx failed: ") == 2);
}

unittest // RX: 待ち行列が満杯のとき RX_OVERFLOW が固定の文面で1件にまとまる
{
    import errlog : resetForTest, testCount;
    alias C = ComplexInt!byte;
    alias Rx = HackRF.HackRFRxStreamerImpl!C;

    resetForTest();
    auto rx = cast(shared) new Rx("hrf", null, 4);   // キューは4サンプル
    ubyte[16] raw;
    hackrf_transfer t;
    t.buffer = raw.ptr;
    t.buffer_length = 16;
    t.valid_length = 8;   // 4サンプルで満杯になる
    t.rx_ctx = cast(void*) rx;

    assert(Rx.continuousReceiveCallback(&t) == 0);
    assert(testCount(ErrType.RX_OVERFLOW, "hrf") == 0);
    assert(Rx.continuousReceiveCallback(&t) == 0);
    assert(Rx.continuousReceiveCallback(&t) == 0);
    assert(testCount(ErrType.RX_OVERFLOW, "hrf", "RX queue full; samples dropped") == 2);
}

unittest // RX: 捨てた位置をまたぐ読みは分け，捨てた数はその後の読みで答える（1 回の読みに抜けが 2 つ入る長さでも）
{
    import errlog : resetForTest;
    alias C = ComplexInt!byte;
    alias Rx = HackRF.HackRFRxStreamerImpl!C;

    resetForTest();
    auto rx = cast(shared) new Rx("hrf", null, 8);    // キューは8サンプル
    ubyte[32] raw;
    hackrf_transfer t;
    t.buffer = raw.ptr;
    t.buffer_length = 32;
    t.rx_ctx = cast(void*) rx;
    void put(size_t n) { t.valid_length = cast(int)(n * C.sizeof); assert(Rx.continuousReceiveCallback(&t) == 0); }
    C[32] buf;
    size_t[1] got;
    bool lost;
    size_t take(size_t len) { C[][1] b = [buf[0 .. len]]; (cast() rx).singleReceive(b[], null, got[]); return got[0]; }

    put(8);
    put(2);                                             // 満杯：8 の位置で 2 捨てる
    assert(take(4) == 4 && (cast() rx).takeDropped(lost) == 0);
    put(6);                                             // 4 入り，12 の位置で 2 捨てる
    assert(take(32) == 4 && (cast() rx).takeDropped(lost) == 0);     // 捨てた位置の手前まで
    assert(take(32) == 4 && (cast() rx).takeDropped(lost) == 2);
    assert(take(32) == 0);
    put(2);
    assert(take(32) == 2 && (cast() rx).takeDropped(lost) == 2 && !lost);
}

unittest // RX: 控えの待ち行列が溢れても数は合い，溢れた位置に unknown が付く
{
    import errlog : resetForTest;
    alias C = ComplexInt!byte;
    alias Rx = HackRF.HackRFRxStreamerImpl!C;

    resetForTest();
    auto rx = new Rx("hrf", null, 8);
    ubyte[32] raw;
    hackrf_transfer t;
    t.buffer = raw.ptr;
    t.buffer_length = 32;
    t.rx_ctx = cast(void*) rx;
    void put(size_t n) { t.valid_length = cast(int)(n * C.sizeof); assert(Rx.continuousReceiveCallback(&t) == 0); }
    C[32] buf;
    size_t[1] got;
    bool lost;
    size_t take() { C[][1] b = [buf[]]; rx.singleReceive(b[], null, got[]); return got[0]; }

    put(8);
    size_t dropped;
    while(atomicLoad(rx._heldDrop) == 0) { put(1); ++dropped; }     // 待ち行列は満杯のまま．控えが満杯になるまで捨てる
    put(1); ++dropped;
    assert(take() == 8 && rx.takeDropped(lost) == 0 && !lost);
    assert(take() == 0);
    put(2);     // 抱えていた控えを先に積んでから，サンプルを積む
    assert(take() == 2 && rx.takeDropped(lost) == dropped && lost);
    put(2);
    assert(take() == 2 && rx.takeDropped(lost) == 0 && !lost);
}

unittest // TX: 送るサンプルが無いとき TX_UNDERFLOW が記録され、バッファはゼロで埋まる
{
    import errlog : resetForTest, testCount;
    alias C = ComplexInt!byte;
    alias Tx = HackRF.HackRFTxStreamerImpl!C;

    resetForTest();
    auto tx = cast(shared) new Tx("hrf", null);
    ubyte[16] raw = 0xff;
    hackrf_transfer t;
    t.buffer = raw.ptr;
    t.buffer_length = 16;
    t.tx_ctx = cast(void*) tx;

    // hackrf_start_txの先行充填（4回）では記録しない
    atomicStore(tx._prefill, 4);
    foreach(k; 0 .. 4) {
        assert(Tx.burstTransmitCallback(&t) == 0);
        assert(t.valid_length == 16);
        foreach(bb; raw) assert(bb == 0);
        raw[] = 0xff;
    }
    assert(testCount(ErrType.TX_UNDERFLOW, "hrf") == 0);

    // 5回目以降（投入後の完了コールバック。_startedが立つ前でも）は記録する
    assert(Tx.burstTransmitCallback(&t) == 0);
    assert(Tx.burstTransmitCallback(&t) == 0);
    assert(testCount(ErrType.TX_UNDERFLOW, "hrf", "no samples to transmit; zeros sent") == 2);
}


unittest // TX: 256サンプルの倍数だけ取り、半端は待ち行列に残して続きを出す
{
    import errlog : resetForTest, testCount;
    alias C = ComplexInt!byte;
    alias Tx = HackRF.HackRFTxStreamerImpl!C;

    resetForTest();
    auto tx = cast(shared) new Tx("hrf", null, 4096);
    auto buf = new ubyte[2 * 2048];
    hackrf_transfer t;
    t.buffer = buf.ptr;
    t.buffer_length = cast(int) buf.length;
    t.tx_ctx = cast(void*) tx;

    C[] sig = new C[1337];
    foreach(i, ref c; sig) { c.re = cast(byte) (i % 100 + 1); c.im = cast(byte) (i / 100 + 1); }
    assert(tx._queue.push(sig) == 1337);

    assert(Tx.burstTransmitCallback(&t) == 0);
    assert(t.valid_length == 1280 * 2);
    assert(cast(C[]) buf[0 .. 1280 * 2] == sig[0 .. 1280]);
    assert(tx._queue.length == 57);

    assert(tx._queue.push(sig[0 .. 199]) == 199);
    assert(Tx.burstTransmitCallback(&t) == 0);
    assert(t.valid_length == 256 * 2);
    assert(cast(C[]) buf[0 .. 57 * 2] == sig[1280 .. 1337]);   // 続きにゼロが入らない
    assert(cast(C[]) buf[57 * 2 .. 256 * 2] == sig[0 .. 199]);
    assert(testCount(ErrType.TX_UNDERFLOW, "hrf") == 0);
}

unittest // TX: 256サンプルに満たなければunderflow。バッファより多くても、バッファの分だけ取る
{
    import errlog : resetForTest, testCount;
    alias C = ComplexInt!byte;
    alias Tx = HackRF.HackRFTxStreamerImpl!C;

    resetForTest();
    auto tx = cast(shared) new Tx("hrf", null, 4096);
    auto buf = new ubyte[1024];
    buf[] = 0xff;
    hackrf_transfer t;
    t.buffer = buf.ptr;
    t.buffer_length = cast(int) buf.length;
    t.tx_ctx = cast(void*) tx;

    assert(tx._queue.push(new C[255]) == 255);
    assert(Tx.burstTransmitCallback(&t) == 0);
    assert(t.valid_length == 1024);
    foreach(b; buf) assert(b == 0);
    assert(testCount(ErrType.TX_UNDERFLOW, "hrf", "no samples to transmit; zeros sent") == 1);
    assert(tx._queue.length == 255);

    assert(tx._queue.push(new C[2048]) == 2048);
    assert(Tx.burstTransmitCallback(&t) == 0);
    assert(t.valid_length == 512 * 2);
    assert(tx._queue.length == 255 + 2048 - 512);
}

unittest // TX: 開始時は待ち行列の1/4ずつ取り、underflowを記録しない。bufferSizeが効く
{
    import errlog : resetForTest, testCount;
    alias C = ComplexInt!byte;
    alias Tx = HackRF.HackRFTxStreamerImpl!C;

    resetForTest();
    auto tx = cast(shared) new Tx("hrf", null, 1024);
    auto sig = new C[1024];
    foreach(i, ref c; sig) { c.re = cast(byte) (i % 100 + 1); c.im = 1; }
    assert(tx._queue.push(sig) == 1024 && tx._queue.filled);
    atomicStore(tx._initChunk, (tx._queue.length / 4) & ~cast(size_t) 255);
    assert(tx._initChunk == 256);
    atomicStore(tx._prefill, 4);

    auto buf = new ubyte[2 * 4096];
    hackrf_transfer t;
    t.buffer = buf.ptr;
    t.buffer_length = cast(int) buf.length;
    t.tx_ctx = cast(void*) tx;
    foreach(k; 0 .. 4) {
        assert(Tx.burstTransmitCallback(&t) == 0);
        assert(t.valid_length == 512);
        assert(cast(C[]) buf[0 .. 512] == sig[k * 256 .. (k + 1) * 256]);
    }
    assert(testCount(ErrType.TX_UNDERFLOW, "hrf") == 0);
    // 先行充填が終われば、空のコールバックは記録する
    assert(Tx.burstTransmitCallback(&t) == 0);
    assert(testCount(ErrType.TX_UNDERFLOW, "hrf") == 1);

    assert((cast(shared) new Tx("hrf", null, 4096))._queue.push(new C[5000]) == 4096);
    assert((cast(shared) new Tx("hrf", null, 10))._queue.push(new C[5000]) == 1024);
}

unittest // TX: onTime相当の引数でも開始しない（待ち行列が満ちるまで）。落ちない
{
    alias C = ComplexInt!byte;
    alias Tx = HackRF.HackRFTxStreamerImpl!C;

    auto tx = new Tx("hrf", null, 1024);
    ubyte[20] onTimeArgs;
    tx.beginBurstTransmit(onTimeArgs);
    auto sig = new C[1000];
    const(C)[][1] chs = [sig];
    size_t[1] n;
    tx.burstTransmit(chs[], null, n[]);   // 1000 < 1024: hackrf_start_txへ進めば_devがnullで落ちる
    assert(n[0] == 1000);
}

unittest // 装置を開けないとき、setupは場所つきのConfigErrorを投げる（#44）。hackrf_initとhackrf_open_by_serialのどちらで失敗しても通る
{
    import settingfile : ConfigError;
    auto dev = new HackRF;
    JSONValue[string] cfg = ["mode": JSONValue("RX"), "serial": JSONValue("ffffffffffffffffffffffffffffffff"),
                             "rate": JSONValue(10e6), "freq": JSONValue(2.4e9)];
    bool thrown;
    try dev.setup("H", cfg);
    catch(ConfigError e) {
        thrown = true;
        assert(e.msg.startsWith("devices.H: hackrf_"), e.msg);
    }
    assert(thrown);
    assert(dev._device is null);
}

unittest // "mode"は"TX"か"RX"だけ
{
    alias M = HackRF.HackRFMode;
    assert(HackRF.parseMode("h", "TX") == M.TX);
    assert(HackRF.parseMode("h", "RX") == M.RX);
    foreach(bad; ["tx", "Rx", "", "TRX"]) {
        string msg;
        try HackRF.parseMode("HackRF_0", bad); catch(Exception e) msg = e.msg;
        assert(msg.length && msg.indexOf("HackRF_0") >= 0 && msg.indexOf("\"" ~ bad ~ "\"") >= 0);
    }
}

// setParam・getParamの断る経路と、最後に設定した値の読み出し。装置は開かない（libhackrfを呼ぶ経路は確かめられない）
unittest
{
    import errlog : resetForTest, testCount;

    auto h = new HackRF;
    h._name = "hrf";
    h._mode = HackRF.HackRFMode.TX;
    auto dev = cast(shared) h;

    // 時刻合わせの2つは、値が何でも黙って無視する。getParamは空の応答
    resetForTest();
    dev.setParam("set_time_unknown_pps_to_zero", "not json", null);
    dev.setParam("wait_set_time_unknown_pps", "{}", null);
    assert(dev.getParam("set_time_unknown_pps_to_zero", null).length == 0);
    assert(dev.getParam("wait_set_time_unknown_pps", null).length == 0);
    assert(testCount(ErrType.COMMAND_REJECTED, "hrf") == 0);

    // 知らないキー
    dev.setParam("ant", "1", null);
    assert(testCount(ErrType.COMMAND_REJECTED, "hrf", "setParam: unknown key 'ant'") == 1);
    assert(dev.getParam("ant", null).array == "null");
    assert(testCount(ErrType.COMMAND_REJECTED, "hrf", "getParam: unknown key 'ant'") == 1);

    // "mode"と違う向き。libhackrfへは進まない（_deviceがnullで、進めば落ちる）
    dev.setParam("rx-freq", "2.4e9", null);
    dev.setParam("rx-gain", "16", null);
    assert(testCount(ErrType.COMMAND_REJECTED, "hrf", "setParam rx-freq: this device has no RX channels") == 1);
    assert(testCount(ErrType.COMMAND_REJECTED, "hrf", "setParam rx-gain: this device has no RX channels") == 1);
    assert(dev.getParam("rx-freq", null).array == "null");
    assert(testCount(ErrType.COMMAND_REJECTED, "hrf", "getParam rx-freq: this device has no RX channels") == 1);

    // 値が数値でない、JSONの数値の文法に合わない（+20、020、.5、5.、1e、生のNUL）、有限でない、利得が整数でない
    foreach(bad; ["", "abc", "{\"value\": 1e9}", "\"2.4e9\"", "[1]", "null", "true", "0x10", "nan", "1e999", "1,5", "1 2",
                  "+20", "020", ".5", "5.", "1e", "2.4e9\0abc"])
        dev.setParam("tx-freq", bad, null);
    assert(testCount(ErrType.COMMAND_REJECTED, "hrf", "setParam tx-freq: invalid value: HackRF accepts only a finite number") == 18);
    dev.setParam("tx-gain", "10.5", null);
    assert(testCount(ErrType.COMMAND_REJECTED, "hrf", "setParam tx-gain: invalid value: 'value' must be a whole number") == 1);

    // 範囲外は、libhackrfを呼ぶ前に断る（周波数は1 MHz〜7250999999 Hz、TX VGAは0〜47）
    foreach(bad; ["-1", "0", "999999", "7251e6", "1e30", "2e19", "4294969696000000"])
        dev.setParam("tx-freq", bad, null);
    assert(testCount(ErrType.COMMAND_REJECTED, "hrf", "setParam tx-freq: ") == 18 + 7);
    assert(testCount(ErrType.COMMAND_REJECTED, "hrf", "setParam tx-freq: 4294969696000000 is out of range [1000000, 7250999999] for channel 0") == 1);
    foreach(bad; ["48", "-1", "5e9"])
        dev.setParam("tx-gain", bad, null);
    assert(testCount(ErrType.COMMAND_REJECTED, "hrf", "setParam tx-gain: 48 is out of range [0, 47] for channel 0") == 1);
    assert(testCount(ErrType.COMMAND_REJECTED, "hrf", "setParam tx-gain: -1 is out of range [0, 47] for channel 0") == 1);
    assert(testCount(ErrType.DEVICE_ERROR, "hrf") == 0);   // どれもlibhackrfへ進まない（_deviceがnullで、進めば落ちる）

    // RX：LNAは0〜40
    auto hr = new HackRF;
    hr._name = "hrr";
    hr._mode = HackRF.HackRFMode.RX;
    (cast(shared) hr).setParam("rx-gain", "41", null);
    (cast(shared) hr).setParam("rx-gain", "47", null);
    assert(testCount(ErrType.COMMAND_REJECTED, "hrr", "setParam rx-gain: ") == 2);
    assert(testCount(ErrType.COMMAND_REJECTED, "hrr", "setParam rx-gain: 41 is out of range [0, 40] for channel 0") == 1);

    // 最後に設定した値。利得を設定していなければnull
    atomicStore(h._freq, 2450000000UL);
    assert(dev.getParam("tx-freq", null).array == `{"0": 2450000000.0}`);
    assert(dev.getParam("tx-gain", null).array == `{"0": null}`);
    atomicStore(h._gain, 20L);
    assert(dev.getParam("tx-gain", null).array == `{"0": 20.0}`);
    assert(testCount(ErrType.DEVICE_ERROR, "hrf") == 0);

    // 数値の読み取り
    double v;
    assert(HackRF.parseNumber(" 2.45e9\n", v) && v == 2.45e9);
    assert(HackRF.parseNumber("20", v) && v == 20);
    assert(!HackRF.parseNumber("2.45e9x", v) && !HackRF.parseNumber("   ", v));
    foreach(ok; ["0", "-0", "0.5", "1E+3", "10", "2.4e9"]) assert(HackRF.parseNumber(ok, v), ok);
    foreach(bad; ["+20", "020", "00", ".5", "5.", "1e", "1e+", "-", "--1", "1.2.3", "0x1"]) assert(!HackRF.parseNumber(bad, v), bad);
}


// 周波数の範囲は、board idがProのときだけ変わる。ほかは今までどおりOneの範囲
unittest
{
    double lo, hi;
    ubyte[] others = [2, 4, 0, 0xFE, 1, 3];
    foreach(id; others) {
        HackRF.freqRange(id, lo, hi);
        assert(lo == 1e6 && hi == 7250999999.0);
    }
    HackRF.freqRange(BOARD_ID_PRALINE, lo, hi);
    assert(lo == 1e5 && hi == 7250000000.0);
}

// HackRF Pro：setParamの範囲は装置で変わる。libhackrfへは進まない。利得の範囲はOneと同じ
unittest
{
    import errlog : resetForTest, testCount;

    resetForTest();
    auto h = new HackRF;
    h._name = "pro";
    h._mode = HackRF.HackRFMode.TX;
    h._boardId = BOARD_ID_PRALINE;
    auto dev = cast(shared) h;

    foreach(bad; ["99999", "7250000001", "7250999999", "0"])
        dev.setParam("tx-freq", bad, null);
    assert(testCount(ErrType.COMMAND_REJECTED, "pro", "setParam tx-freq: ") == 4);
    assert(testCount(ErrType.COMMAND_REJECTED, "pro", "setParam tx-freq: 7250000001 is out of range [100000, 7250000000] for channel 0") == 1);
    assert(testCount(ErrType.COMMAND_REJECTED, "pro", "setParam tx-freq: 99999 is out of range [100000, 7250000000] for channel 0") == 1);
    dev.setParam("tx-gain", "48", null);
    assert(testCount(ErrType.COMMAND_REJECTED, "pro", "setParam tx-gain: 48 is out of range [0, 47] for channel 0") == 1);
    assert(testCount(ErrType.DEVICE_ERROR, "pro") == 0);   // _deviceがnullで、libhackrfへ進めば落ちる
}

// HackRF Proでの、One用の設定への警告（どの値で出るか）。Oneでは出ない
unittest
{
    import std.algorithm : startsWith;
    import std.conv : to;
    JSONValue[string] cfg(string json) { return parseJSON(json).object; }
    const w = "[EzSDR] WARNING: devices.H.";

    // One（2、4）と未読（0）は、何を書いても出ない
    ubyte[] ones = [0, 2, 4];
    foreach(id; ones)
        assert(HackRF.compatWarnings(id, "H", true, cfg(`{"bw": 20e6, "gain": 47}`)).length == 0);

    // Pro：書かなければ出ない。"bw"は書いてあれば出る
    assert(HackRF.compatWarnings(BOARD_ID_PRALINE, "H", true, cfg(`{"rate": 20e6}`)).length == 0);
    auto bw = HackRF.compatWarnings(BOARD_ID_PRALINE, "H", false, cfg(`{"bw": 20e6}`));
    assert(bw.length == 1 && bw[0].startsWith(w ~ "bw: ignored on HackRF Pro"), bw.to!string);

    // 送信の利得は31まで出ない。32以上は31と同じ
    foreach(g; [0, 16, 31]) assert(HackRF.compatWarnings(BOARD_ID_PRALINE, "H", true, cfg(`{"gain": ` ~ g.to!string ~ `}`)).length == 0);
    foreach(g; [48, 100]) assert(HackRF.compatWarnings(BOARD_ID_PRALINE, "H", true, cfg(`{"gain": ` ~ g.to!string ~ `}`)).length == 0);   // 範囲外は警告しない
    foreach(g; [41, 47]) assert(HackRF.compatWarnings(BOARD_ID_PRALINE, "H", false, cfg(`{"gain": ` ~ g.to!string ~ `}`)).length == 0);
    foreach(g; [32, 47]) {
        auto r = HackRF.compatWarnings(BOARD_ID_PRALINE, "H", true, cfg(`{"gain": ` ~ g.to!string ~ `}`));
        assert(r.length == 1 && r[0].startsWith(w ~ "gain: " ~ g.to!string ~ " has the same effect as 31 on HackRF Pro"), r.to!string);
    }

    // 受信の利得：8の倍数に切り下げた値が8、24、40のとき、0、16、32と同じ。ほかは出ない
    foreach(g; [0, 7, 16, 20, 32, 36]) assert(HackRF.compatWarnings(BOARD_ID_PRALINE, "H", false, cfg(`{"gain": ` ~ g.to!string ~ `}`)).length == 0, g.to!string);
    foreach(t; [[8, 0], [15, 0], [24, 16], [40, 32]]) {
        auto r = HackRF.compatWarnings(BOARD_ID_PRALINE, "H", false, cfg(`{"gain": ` ~ t[0].to!string ~ `}`));
        assert(r.length == 1 && r[0].startsWith(w ~ "gain: " ~ t[0].to!string ~ " has the same effect as " ~ t[1].to!string ~ " on HackRF Pro"), r.to!string);
    }
}

unittest // 記録の文面：転送の停止（USBのエラー）
{
    import errlog : resetForTest, testCount;
    import std.string : fromStringz;

    resetForTest();
    reportHackRFStreamStopped("hrf", hackrf_error.HACKRF_ERROR_STREAMING_STOPPED);
    assert(testCount(ErrType.DEVICE_ERROR, "hrf", "hackrf_is_streaming: the transfer stopped (USB error); stop and start the transmit again (" ~ hackrf_error_name(hackrf_error.HACKRF_ERROR_STREAMING_STOPPED).fromStringz ~ ")") == 1);
}

unittest // RX: 開始していなければ（開始が失敗したあとも）、停止はlibhackrfを呼ばない（_devがnullで、進めば落ちる）
{
    import errlog : resetForTest, testCount;
    alias Rx = HackRF.HackRFRxStreamerImpl!(ComplexInt!byte);

    resetForTest();
    auto rx = new Rx("hrf", null, 4);
    rx.stopContinuousReceive(null);
    assert(!atomicLoad(rx._started));
    assert(testCount(ErrType.DEVICE_ERROR, "hrf") == 0);
}

unittest // "useANTPwr"が設定に無ければ、開始前の設定し直しは何もしない（_deviceがnullで、呼べば落ちる）
{
    auto h = new HackRF;
    assert(h.restoreAntennaPower() == hackrf_error.HACKRF_SUCCESS);
}

version(unittest) {
    import std.conv : to;
    import std.algorithm : canFind;

    // warmUpTuningの試験の道具：呼び出しの順序を記録し、時刻はwaitで進める。M0の状態はscriptの順に返す
    struct WarmFake
    {
        string[] log;
        MonoTime t;
        hackrf_m0_state[] script;   // 読むたびに先頭から。尽きたら最後を返し続ける
        int readFailsAt = -1, reads;
        int setFreqFail = -1, nSet, offRet, startRet, stopRet;
        string run(ulong target)
        {
            t = MonoTime.zero;
            return HackRF.warmUpTuning(target,
                (ulong f) { log ~= "freq:" ~ f.to!string; return nSet++ == setFreqFail ? cast(int) hackrf_error.HACKRF_ERROR_LIBUSB : 0; },
                { log ~= "off"; return offRet; },
                { log ~= "start"; return startRet; },
                { log ~= "stop"; return stopRet; },
                (ref hackrf_m0_state st) { log ~= "read"; if(reads++ == readFailsAt) return cast(int) hackrf_error.HACKRF_ERROR_LIBUSB;
                                           st = script[reads - 1 < script.length ? reads - 1 : $ - 1]; return 0; },
                (Duration d) { t += d; },
                { return t; }, rx, fixedName);
        }
        bool rx, fixedName;
    }
    hackrf_m0_state m0(ushort req, ushort flag, uint active) { hackrf_m0_state s; s.requested_mode = req; s.request_flag = flag; s.active_mode = active; return s; }
}

unittest // Proだけが同調の初期化をする。経由の周波数は目的と違い、Proの範囲の中で、上限の近くでは - 1 MHz
{
    foreach(id; [0, 1, 2, 3, 4, 6, 0xFE]) assert(!HackRF.needsWarmUp(cast(ubyte) id));
    assert(HackRF.needsWarmUp(BOARD_ID_PRALINE));
    assert(HackRF.detourFreq(2_400_000_000UL) == 2_401_000_000UL);
    assert(HackRF.detourFreq(7_249_000_000UL) == 7_250_000_000UL);
    assert(HackRF.detourFreq(7_249_000_001UL) == 7_248_000_001UL);
    foreach(f; [100_000UL, 2_400_000_000UL, 7_250_000_000UL]) {
        const d = HackRF.detourFreq(f);
        assert(d != f && d >= 100_000 && d <= 7_250_000_000UL);
    }
}

unittest // 順序：OFF→IDLEを待つ→経由の周波数→受信開始→RXを待つ→停止→IDLEを待つ→目的の周波数
{
    WarmFake f;
    f.script = [m0(0, 0, 0), m0(2, 1, 0), m0(2, 0, 2), m0(0, 1, 2), m0(0, 0, 0)];
    assert(f.run(2_400_000_000UL) is null);
    // 最初のIDLE（1回）→RX：要求中（flag 1）の次で済む（2回）→停止→IDLE：要求中の次で済む（2回）
    assert(f.log == ["off", "read", "freq:2401000000", "start", "read", "read", "stop", "read", "read", "freq:2400000000"], f.log.to!string);
}

unittest // 前の利用者がRXのまま：最初のOFFのあと、requested_modeが0になるまで進まない（古いRXをRXの完了と取り違えない）
{
    WarmFake f;
    f.script = [m0(2, 0, 2), m0(2, 0, 2), m0(0, 0, 0), m0(2, 0, 2), m0(0, 0, 0)];
    assert(f.run(2_400_000_000UL) is null);
    assert(f.log == ["off", "read", "read", "read", "freq:2401000000", "start", "read", "stop", "read", "freq:2400000000"], f.log.to!string);
    // 最初のIDLEが来ないまま：経由の周波数の設定にも進まない
    WarmFake g; g.script = [m0(2, 0, 2)];
    const e = g.run(2_400_000_000UL);
    assert(e.startsWith("warm-up (waiting for initial IDLE): timed out after 1 s") && g.log[0] == "off" && g.log.length > 2 && g.log[1] == "read", e);
    assert(!g.log.canFind("freq:2401000000"));
}

unittest // IDLEの待ち：requested_modeが0でなければ抜けない。M0がエラーでactiveだけ0になっても抜けない
{
    WarmFake f;
    f.script = [m0(0, 0, 0), m0(2, 0, 2), m0(2, 0, 0)];   // 停止の要求が来ず、activeだけ0（エラー）のまま
    const e = f.run(2_400_000_000UL);
    assert(e.startsWith("warm-up (waiting for IDLE): timed out after 1 s (requested_mode 2, request_flag 0, active_mode 0)"), e);
    assert(f.log[$ - 1] == "read" && f.t - MonoTime.zero >= 1.seconds);
}

unittest // RXの待ちの期限切れ：止めてから、段を入れた文面で返す。目的の周波数は設定しない
{
    WarmFake f;
    f.script = [m0(0, 0, 0), m0(0, 1, 0)];
    const e = f.run(2_400_000_000UL);
    assert(e.startsWith("warm-up (waiting for RX): timed out after 1 s"), e);
    assert(f.log[$ - 1] == "stop" && f.log[0] == "off");
}

unittest // RXの待ちの失敗で止めるのも失敗したら、最初のエラーの文面に足す
{
    WarmFake f;
    f.script = [m0(0, 0, 0), m0(0, 1, 0)]; f.stopRet = hackrf_error.HACKRF_ERROR_LIBUSB;
    const e = f.run(2_400_000_000UL);
    assert(e.startsWith("warm-up (waiting for RX): timed out after 1 s") && e.endsWith("; hackrf_stop_rx also failed: " ~ hackrf_error_name(hackrf_error.HACKRF_ERROR_LIBUSB).fromStringz), e);
}

unittest // 状態の読み取りの失敗（古いファームウェアなど）：最初のIDLEの待ちなら何も始めない、RXの待ちなら止めてから、IDLEの待ちならそのまま、起動のエラー
{
    WarmFake e0; e0.readFailsAt = 0; e0.script = [m0(0, 0, 0)];
    auto e = e0.run(2_400_000_000UL);
    assert(e.startsWith("warm-up (waiting for initial IDLE): hackrf_get_m0_state failed: ") && e0.log == ["off", "read"], e);
    WarmFake f; f.readFailsAt = 1; f.script = [m0(0, 0, 0), m0(2, 0, 2)];
    e = f.run(2_400_000_000UL);
    assert(e.startsWith("warm-up (waiting for RX): hackrf_get_m0_state failed: ") && f.log[$ - 1] == "stop", e);
    WarmFake g; g.readFailsAt = 2; g.script = [m0(0, 0, 0), m0(2, 0, 2)];
    e = g.run(2_400_000_000UL);
    assert(e.startsWith("warm-up (waiting for IDLE): hackrf_get_m0_state failed: ") && g.log[$ - 1] == "read", e);
}

unittest // 呼び出しの失敗：どの段か文面に入る。受信が始まらなければ止めない
{
    WarmFake o; o.offRet = hackrf_error.HACKRF_ERROR_LIBUSB;
    assert(o.run(2_400_000_000UL).startsWith("warm-up: hackrf_set_transceiver_mode (OFF) failed: ") && o.log == ["off"]);
    WarmFake f; f.setFreqFail = 0; f.script = [m0(0, 0, 0)];
    assert(f.run(2_400_000_000UL).startsWith("warm-up: hackrf_set_freq (detour) failed: ") && f.log == ["off", "read", "freq:2401000000"]);
    WarmFake g; g.startRet = hackrf_error.HACKRF_ERROR_BUSY; g.script = [m0(0, 0, 0)];
    assert(g.run(2_400_000_000UL).startsWith("warm-up: hackrf_start_rx failed: ") && g.log == ["off", "read", "freq:2401000000", "start"]);
    WarmFake h; h.script = [m0(0, 0, 0), m0(2, 0, 2), m0(0, 0, 0)]; h.setFreqFail = 1;
    assert(h.run(2_400_000_000UL).startsWith("warm-up: hackrf_set_freq (target) failed: "));
    WarmFake k; k.script = [m0(0, 0, 0), m0(2, 0, 2)]; k.stopRet = hackrf_error.HACKRF_ERROR_LIBUSB;
    assert(k.run(2_400_000_000UL).startsWith("warm-up: hackrf_stop_rx failed: "));
}

unittest // setParamの周波数が経由の周波数と同じになったら、開始の前に限り、新しい値で初期化をやり直す（#36）
{
    assert(HackRF.shouldRedoWarmUp(true, 2_401_000_000UL, 2_401_000_000UL));
    assert(!HackRF.shouldRedoWarmUp(true, 2_402_000_000UL, 2_401_000_000UL));   // 衝突しない値ではやり直さない
    assert(!HackRF.shouldRedoWarmUp(false, 2_401_000_000UL, 2_401_000_000UL));  // 開始のあとはやり直さない
}

unittest // 受信を始めたか：始める前の失敗はfalse、始めたあとの失敗はtrue
{
    WarmFake f; f.setFreqFail = 0; f.script = [m0(0, 0, 0)];
    f.run(2_400_000_000UL); assert(!f.rx);
    WarmFake g; g.startRet = hackrf_error.HACKRF_ERROR_BUSY; g.script = [m0(0, 0, 0)];
    g.run(2_400_000_000UL); assert(!g.rx);
    WarmFake h; h.script = [m0(0, 0, 0), m0(0, 1, 0)];   // RXの待ちの期限切れ
    h.run(2_400_000_000UL); assert(h.rx);
}

unittest // 失敗後の状態：始める前なら経由の周波数もpendingも変えない。始めたあとなら経由の周波数だけ新しくし、pendingは上げたまま。成功なら両方
{
    ulong det = 2_401_000_000UL; bool pend = true;
    HackRF.warmStateAfter("e", false, 2_500_000_000UL, det, pend);
    assert(det == 2_401_000_000UL && pend);
    HackRF.warmStateAfter("e", true, 2_401_000_000UL, det, pend);
    assert(det == 2_402_000_000UL && pend);
    pend = false;
    HackRF.warmStateAfter("e", true, 2_402_000_000UL, det, pend);
    assert(det == 2_403_000_000UL && !pend);   // やり直しは_warmPendingが立っているときだけ行うので、ここは通常起きない
    HackRF.warmStateAfter(null, false, 2_600_000_000UL, det, pend);
    assert(det == 2_601_000_000UL && pend);
}

unittest // やり直しの失敗の後片付け：受信を始めていればOFFを送り、新しい目的の値を送り直す。再送の失敗は文面に足す
{
    string[] log;
    auto e = HackRF.redoCleanup("warm-up: x", true, 2_402_000_000UL, { log ~= "off"; return 0; }, (ulong f) { log ~= "freq:" ~ f.to!string; return 0; });
    assert(e == "warm-up: x" && log == ["off", "freq:2402000000"], log.to!string);
    log = [];
    e = HackRF.redoCleanup("warm-up: x", false, 2_402_000_000UL, { log ~= "off"; return 0; },
                           (ulong f) { log ~= "freq:" ~ f.to!string; return cast(int) hackrf_error.HACKRF_ERROR_LIBUSB; });
    assert(log == ["freq:2402000000"] && e == "warm-up: x; hackrf_set_freq (resend) also failed: HACKRF_ERROR_LIBUSB", e);
}

unittest // 実行中の経路では、LIBUSBの名前を固定にする
{
    WarmFake f; f.fixedName = true; f.setFreqFail = 0; f.script = [m0(0, 0, 0)];
    assert(f.run(2_400_000_000UL) == "warm-up: hackrf_set_freq (detour) failed: HACKRF_ERROR_LIBUSB");
    WarmFake g; g.fixedName = true; g.readFailsAt = 0; g.script = [m0(0, 0, 0)];
    assert(g.run(2_400_000_000UL) == "warm-up (waiting for initial IDLE): hackrf_get_m0_state failed: HACKRF_ERROR_LIBUSB");
}


unittest // SET_PARAM・GET_PARAM：利得を設定していなければ読めない．断るものは装置を呼ばない
{
    import errlog;
    errlog.resetForTest();
    auto dev = cast(shared) new HackRF();
    auto tx = new HackRF.HackRFTxStreamerImpl!(ComplexInt!byte)("h", dev);
    double v;
    assert(tx.hasParams(0) && !tx.hasParams(1));
    assert(!tx.getChannelParam(0, false, v));
    assert(tx.getChannelParam(0, true, v) && v == 0);
    assert(!tx.setChannelParam(0, false, 1.5, v));
    assert(!tx.setChannelParam(0, false, 48, v));
    assert(!tx.setChannelParam(0, true, 1, v));
    atomicStore(dev._gain, 20L);
    assert(tx.getChannelParam(0, false, v) && v == 20);
}
