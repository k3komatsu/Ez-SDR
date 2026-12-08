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
import core.time : MonoTime, msecs;


shared bool HACKRF_IS_INITIALIZED = false;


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
            reportf(ErrType.COMMAND_REJECTED, nameImpl, "setParam: unknown key '%.*s'", cast(int) key.length, key.ptr);
            return;
        }
        if(!directionMatches(key, tx, "setParam")) return;

        double v;
        const(char)* why = null;
        if(!parseNumber(value, v)) why = "HackRF accepts only a finite number";
        else if(!freq && v != floor(v)) why = "'value' must be a whole number";
        if(why) {
            reportf(ErrType.COMMAND_REJECTED, nameImpl, "setParam %.*s: invalid value: %s", cast(int) key.length, key.ptr, why);
            return;
        }

        // 範囲外は、libhackrfを呼ぶ前に断る（libhackrfは周波数を検査せず、32ビットの欄に収まらない値を丸めて送り、
        // ファームウェアは範囲外のとき無線部を一時的にstandbyにする）。
        // 周波数：freqRange（下限は仕様、上限はファームウェアが受ける値）
        // 利得：TX VGAは0〜47、LNAは0〜40（8の倍数への切り下げは範囲の中の刻み）
        double lo = 0, hi = tx ? 47 : 40;
        if(freq) freqRange(_boardId, lo, hi);
        if(!(v >= lo && v < hi + 1)) {
            reportf(ErrType.COMMAND_REJECTED, nameImpl, "setParam %.*s: %.0f is out of range [%.0f, %.0f] for channel 0", cast(int) key.length, key.ptr, v, lo, hi);
            return;
        }

        synchronized(this) {
            auto h = (cast() this)._handler();
            if(freq) {
                const ret = hackrf_set_freq(h, cast(ulong) v);
                if(ret == hackrf_error.HACKRF_SUCCESS) atomicStore(_freq, cast(ulong) v);
                else reportHackRFCallFailure(nameImpl, "hackrf_set_freq", ret);
            } else if(tx) {
                const ret = hackrf_set_txvga_gain(h, cast(uint) v);
                if(ret == hackrf_error.HACKRF_SUCCESS) atomicStore(_gain, cast(long) cast(uint) v);
                else reportHackRFCallFailure(nameImpl, "hackrf_set_txvga_gain", ret);
            } else {
                const ret = hackrf_set_lna_gain(h, cast(uint) v);
                if(ret == hackrf_error.HACKRF_SUCCESS) atomicStore(_gain, cast(long) (cast(uint) v & ~7u));
                else reportHackRFCallFailure(nameImpl, "hackrf_set_lna_gain", ret);
            }
        }
    }


    // 最後に設定した値（libhackrfには読む関数が無い）。{"0": 2450000000.0}。起動時に利得を設定していなければ{"0": null}
    UniqueArray!char getParam(const(char)[] key, scope const(ubyte)[] optArgs) shared @nogc
    {
        if(isTimeSyncKey(key)) return typeof(return).init;

        bool tx, freq;
        if(!parseParamKey(key, tx, freq)) {
            reportf(ErrType.COMMAND_REJECTED, nameImpl, "getParam: unknown key '%.*s'", cast(int) key.length, key.ptr);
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
    shared ulong _freq;         // 最後に設定した周波数（Hz）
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



    static class HackRFTxStreamerImpl(C) : IStreamer, IBurstTransmitter!C, ILoopTransmitter!C
    {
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
                    auto ret  = hackrf_stop_tx((cast() _dev)._handler());
                    if(ret != hackrf_error.HACKRF_SUCCESS) {
                        printf("hackrf_stop_tx failed\n");
                        reportHackRFCallFailure(_name, "hackrf_stop_tx", ret);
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


    static class HackRFRxStreamerImpl(C) : IStreamer, IContinuousReceiver!C
    {
        this(string name, shared(HackRF) dev, size_t bufferSize)
        {
            _name = name;
            _dev = dev;
            _queue = new LockFreeSPSCQueue!C(bufferSize);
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

            printf("HackRF-RX: Start continuous receive...\n");

            // 受信開始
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
                } else {
                    atomicStore(_started, true);
                }
            }
        }


        void stopContinuousReceive(scope const(ubyte)[] optArgs) @nogc
        {
            // 開始が失敗したあと（転送が組まれていない）のhackrf_stop_rxは呼ばない
            if(atomicLoad(_started)) {
                synchronized(_dev) {
                    auto ret = hackrf_stop_rx((cast() _dev)._handler());
                    // enforceHackRFError(ret, "hackrf_stop_rx failed.");
                    if(ret != hackrf_error.HACKRF_SUCCESS) {
                        printf("hackrf_stop_rx failed\n");
                        reportHackRFCallFailure(_name, "hackrf_stop_rx", ret);
                    }
                }
            }
            atomicStore(_started, false);
        }


        void singleReceive(scope C[][] buffers, scope const(ubyte)[] optArgs, scope size_t[] rxsamples) @nogc
        in(buffers.length == 1, "buffers must be a single channel buffer")
        in(rxsamples.length == 1, "rxsamples must be a single element array")
        {
            rxsamples[] = _queue.pop(buffers[0]);
        }


      private:
        string _name;
        shared(HackRF) _dev;
        shared(LockFreeSPSCQueue!C) _queue;
        shared bool _started = false;   // hackrf_start_rxが成功して戻った後（停止でhackrf_stop_rxを呼ぶ判断にだけ使う）

        extern(C) static int continuousReceiveCallback(hackrf_transfer* transfer)
        {
            shared(HackRFRxStreamerImpl) self = cast(shared(HackRFRxStreamerImpl)) transfer.rx_ctx;
            
            C[] samplebuffer;
            samplebuffer = cast(C[]) transfer.buffer[0 .. transfer.valid_length];
            
            size_t numRx = 0;
            size_t tryCount = 0;
            while(samplebuffer.length && tryCount < 1000) {
                size_t num = self._queue.push(samplebuffer);
                samplebuffer = samplebuffer[num .. $];
                numRx += num;

                if(samplebuffer.length > 0) {
                    import core.thread;
                    Thread.yield();
                    ++tryCount;
                }
            }

            if(samplebuffer.length != 0) {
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
