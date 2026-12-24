module device.bladerf;

// bladeRF 2.0 micro（cpp/bladerf/bladerf.cpp）．uhd_usrp.d と同じ薄いラッパー．
// 受信（<名前>:RX:0），送信（<名前>:TX:0．ループ送信）と setParam・getParam．

import std.complex;
import std.exception;
import std.json;
import std.string;

import device;
import cpp.string;
import utils : UniqueArray;
import types;


extern(C++, "bladerf_dev") nothrow @nogc
{
    struct DeviceHandler
    {
        void* _payload;
    }


    struct RxStreamerHandler
    {
        void* _payload;
    }


    struct TxStreamerHandler
    {
        void* _payload;
    }


    DeviceHandler setupDevice(const(char)* name, const(char)* configJSON);
    void destroyDevice(ref DeviceHandler handler);
    void setParam(DeviceHandler handler, const(char)* key_, ulong keylen, const(char)* jsonvalue_, ulong jsonvaluelen, const(ubyte)* info, ulong infolen);
    String getParam(DeviceHandler handler, const(char)* key_, ulong keylen, const(ubyte)* info, ulong infolen);
    RxStreamerHandler getRxStreamer(const(char)*, DeviceHandler, uint index);
    TxStreamerHandler getTxStreamer(const(char)*, DeviceHandler, uint index);
    bool hasChannelParam(TxStreamerHandler handler, ulong ch);
    bool hasChannelParam(RxStreamerHandler handler, ulong ch);
    bool channelParam(TxStreamerHandler handler, ulong ch, bool freq, const(double)* value, double* actual);
    bool channelParam(RxStreamerHandler handler, ulong ch, bool freq, const(double)* value, double* actual);
    void beginBurstTransmitImpl(TxStreamerHandler, scope const(ubyte)* optArgs, ulong optArgsLength);
    void endBurstTransmitImpl(TxStreamerHandler);
    ulong burstTransmitImpl(TxStreamerHandler, const(void**) signals, ulong sample_size, ulong num_samples);
    void startContinuousReceiveImpl(RxStreamerHandler, scope const(ubyte)* optArgs, ulong optArgsLength);
    bool stopContinuousReceiveImpl(RxStreamerHandler, bool bounded);
    bool getTimeNow(DeviceHandler handler, long* tick, double* tickRate);
    double getSampleRate(DeviceHandler handler);
    bool gridPeriodImpl(RxStreamerHandler, ulong alignSize, double* tickRate, long* stepTicks);
    bool takeFirstSampleImpl(RxStreamerHandler, GridStart* info);
    bool lastRxTickImpl(RxStreamerHandler, double tickRate, long* tick);
    ulong continuousReceiveImpl(RxStreamerHandler, void** buffptr, ulong sizeofElement, ulong numSamples);
    ulong nextGridIndexImpl(RxStreamerHandler, ulong alignSize, double marginSec);
    bool restartOnGridImpl(RxStreamerHandler, ulong alignSize, ulong k);
}


class BladeRF : IDevice, IClockDevice
{
    this(){}

    void construct(){}
    void destruct()
    {
        destroyDevice(this.handler);
    }


    void setup(string name, JSONValue[string] configJSON)
    {
        this._name = name;
        // サーバ側の型．settingfile.d が ComplexFloat32 と ComplexInt16 だけに絞っている（C++ も同じ設定から読む）
        this._f32 = !("srvfmt" in configJSON) || configJSON["srvfmt"].str != "ComplexInt16";
        this.handler = setupDevice(name.toStringz(), JSONValue(configJSON).toString().toStringz());
        if(this.handler._payload is null) throw setupError(name);
    }


    string nameImpl() shared @nogc const
    {
        return this._name;
    }


    TimeBase timeBase() shared @nogc { return TimeBase.local; }


    bool timeNow(out long tick, out double tickRate) shared @nogc
    {
        return .getTimeNow(cast()this.handler, &tick, &tickRate);
    }


    bool timeRange(out double minSec, out double maxSec) shared @nogc
    {
        long tick;
        double rate;
        if(!this.timeNow(tick, rate)) return false;
        minSec = maxSec = tick / rate;
        return true;
    }

    void setParam(const(char)[] key, const(char)[] value, scope const(ubyte)[] q) shared
    {
        .setParam(cast()this.handler, key.ptr, key.length, value.ptr, value.length, q.ptr, q.length);
    }


    UniqueArray!char getParam(const(char)[] key, scope const(ubyte)[] q) shared {
        String dst;
        scope(exit) destroyString(dst);

        dst = .getParam(cast()this.handler, key.ptr, key.length, q.ptr, q.length);
        return typeof(return)(dst.toSlice());
    }


    void query(scope const(ubyte)[] q, scope void delegate(scope const(ubyte)[]) writer) shared
    {
        // 応答は書かない。dispatcherは問い合わせ文をすでに読み終えているので、TCPの流れはずれない
        import errlog : report, ErrType;
        report(ErrType.COMMAND_REJECTED, this._name, "query is not supported by this device");
    }


    IStreamer makeStreamer(string[] args) shared
    {
        import std.conv;

        // DeviceName:{TX|RX}:<Index>形式かどうかを判定する。番号は0だけ（ライブラリの同期ストリームが向きごとに一つ）
        immutable bool isValidFmt
            = args.length == 2
            && (args[0] == "TX" || args[0] == "RX");

        immutable int index = ifThrown(args[1].to!int, -1);
        enforce(isValidFmt && index >= 0, "Invalid streamer argument format. Please use {DeviceName}:{TX|RX}:{Index}.");

        immutable string streamerName = format!"%s:%s:%s"(this._name, args[0], args[1]);

        if(args[0] == "TX") {
            auto thndlr = getTxStreamer(streamerName.toStringz(), cast() handler, index);
            if(thndlr._payload is null) throw setupError(this._name);
            if(this._f32)
                return new TxStreamerImpl!(Complex!float)(streamerName, cast(shared) this, thndlr);
            return new TxStreamerImpl!(ComplexInt!short)(streamerName, cast(shared) this, thndlr);
        }

        auto shndlr = getRxStreamer(streamerName.toStringz(), cast() handler, index);
        if(shndlr._payload is null) throw setupError(this._name);
        if(this._f32)
            return new RxStreamerImpl!(Complex!float)(streamerName, cast(shared) this, shndlr);
        return new RxStreamerImpl!(ComplexInt!short)(streamerName, cast(shared) this, shndlr);
    }


  private:
    string _name;
    bool _f32 = true;
    DeviceHandler handler;


    // C++ が置いた理由を場所つきのエラーにする．理由が ".<キー>: <理由>" なら "devices.<名前>.<キー>: <理由>"，そうでなければ "devices.<名前>: <理由>"
    static auto setupError(string name)
    {
        auto reason = fromStringz(ezsdrLastSetupError());
        if(reason.length > 1 && reason[0] == '.') {
            immutable i = reason.indexOf(": ");
            if(i > 0) return setupFailure("devices." ~ name ~ reason[0 .. i], reason[i + 2 .. $]);
        }
        return setupFailure("devices." ~ name, reason);
    }


    static class TxStreamerImpl(C) : IStreamer, IBurstTransmitter!C, ILoopTransmitter!C, IChannelRate, IParamChannel
    {
        mixin ParamByHandler;

        double channelRate(size_t channel) { return .getSampleRate(cast() _dev.handler); }

        this(string name, shared(BladeRF) dev, TxStreamerHandler handler)
        {
            _name = name;
            _dev = dev;
            _handler = handler;
        }

        string nameImpl() shared @nogc const { return _name; }
        shared(IDevice) device() shared @nogc { return _dev; }
        size_t numChannelImpl() shared @nogc const { return 1; }


        StreamerElementType elementTypeImpl() shared @nogc const
        {
            static if(is(typeof(C.init.re) == float))
                return StreamerElementType.ComplexFloat32;
            else static if(is(typeof(C.init.re) == short))
                return StreamerElementType.ComplexInt16;
            else
                static assert(0, "Unsupported type");
        }


        void beginBurstTransmit(scope const(ubyte)[] q) @nogc
        {
            .beginBurstTransmitImpl(_handler, q.ptr, q.length);
        }

        void endBurstTransmit(scope const(ubyte)[] q) @nogc
        {
            // 検査を通った時刻のオプションは無視する（docs/v3.md の CommandTimeInfo の注．HackRF と同じ）
            .endBurstTransmitImpl(_handler);
        }

        void burstTransmit(scope const C[][] signals, scope const(ubyte)[] q, scope size_t[] txsamples) @nogc
        in(signals.length == 1 && signals[0].length > 0)
        in(signals.length == txsamples.length)
        do {
            assert(q.length == 0, "additional arguments is not supported");
            const(C)* p = signals[0].ptr;
            txsamples[0] = .burstTransmitImpl(_handler, cast(const(void**))&p, C.sizeof, signals[0].length);
        }

        mixin LoopByBurst!C _lbb;

        // 信号の設定に付いた時刻のオプション（singleThread のコントローラは命令のオプションをそのまま渡す）は無視する
        void setLoopTransmitSignal(scope const C[][] signals, scope const(ubyte)[] optArgs) @nogc
        {
            _lbb.setLoopTransmitSignal(signals, null);
        }

      private:
        string _name;
        shared(BladeRF) _dev;
        TxStreamerHandler _handler;
    }


    static class RxStreamerImpl(C) : IStreamer, IGridRestartReceiver!C, IRxTiming, IChannelRate, IParamChannel
    {
        mixin ParamByHandler;

        double channelRate(size_t channel) { return .getSampleRate(cast() _dev.handler); }

        this(string name, shared(BladeRF) dev, RxStreamerHandler handler)
        {
            _name = name;
            _dev = dev;
            _handler = handler;
        }

        string nameImpl() shared @nogc const { return _name; }
        shared(IDevice) device() shared @nogc { return _dev; }
        size_t numChannelImpl() shared @nogc const { return 1; }


        StreamerElementType elementTypeImpl() shared @nogc const
        {
            static if(is(typeof(C.init.re) == float))
                return StreamerElementType.ComplexFloat32;
            else static if(is(typeof(C.init.re) == short))
                return StreamerElementType.ComplexInt16;
            else
                static assert(0, "Unsupported type");
        }


        void startContinuousReceive(scope const(ubyte)[] optArgs) @nogc
        {
            _late = false;
            .startContinuousReceiveImpl(_handler, optArgs.ptr, optArgs.length);
        }

        void stopContinuousReceive(scope const(ubyte)[] optArgs) @nogc
        {
            // 検査を通った時刻のオプションは無視する（docs/v3.md の CommandTimeInfo の注）
            _late = false;
            .stopContinuousReceiveImpl(_handler, false);
        }

        bool stopForRegrid() @nogc
        {
            _late = false;
            return .stopContinuousReceiveImpl(_handler, true);
        }

        bool gridPeriod(size_t alignSize, out double tickRate, out long stepTicks) @nogc
        {
            return .gridPeriodImpl(_handler, alignSize, &tickRate, &stepTicks);
        }

        bool takeFirstSample(out GridStart info) @nogc
        {
            return .takeFirstSampleImpl(_handler, &info);
        }

        bool lastRxTick(double tickRate, out long tick) @nogc
        {
            return .lastRxTickImpl(_handler, tickRate, &tick);
        }

        bool takeLate() @nogc
        {
            immutable r = _late;
            _late = false;
            return r;
        }

        ulong nextGridIndex(size_t alignSize, double marginSec) @nogc
        {
            return .nextGridIndexImpl(_handler, alignSize, marginSec);
        }

        bool restartOnGrid(size_t alignSize, ulong k) @nogc
        {
            return .restartOnGridImpl(_handler, alignSize, k);
        }

        void singleReceive(scope C[][] buffers, scope const(ubyte)[] optArgs, scope size_t[] rxsamples) @nogc
        in(buffers.length == 1)
        in(buffers[0].length > 0, "each buffer must have at least one sample")
        in(buffers.length == rxsamples.length)
        do {
            assert(optArgs.length == 0, "additional arguments is not supported");
            C* p = buffers[0].ptr;

            size_t num = .continuousReceiveImpl(_handler, cast(void**)&p, C.sizeof, buffers[0].length);
            if(num == ulong.max) {  // late command（C++ 側の約束）
                _late = true;
                num = 0;
            }
            rxsamples[] = num;
        }

      private:
        string _name;
        shared(BladeRF) _dev;
        RxStreamerHandler _handler;
        bool _late;
    }
}


// ---- unittest：libbladeRF に触れない計算（cpp/bladerf/bladerf_calc.hpp）----

extern(C) nothrow @nogc
{
    short ezsdrBladeF32ToQ11(float x);
    float ezsdrBladeQ11ToF32(short q);
    short ezsdrBladeI16ToQ11(short x);
    short ezsdrBladeQ11ToI16(short q);
    ulong ezsdrBladeNsToTicks(ulong ns, uint rate);
    uint ezsdrBladeBufferSamples(uint rate);
    ulong ezsdrBladeNextGridIndex(long now, long t0, ulong align_, long margin);
    int ezsdrBladeCheckGain(double v, long rmin, long rmax, double scale, int* lo, int* hi);
    bool ezsdrBladeTimedStartIsPast(ulong target, ulong now);
    ulong ezsdrBladeTxStartTick(bool timed, ulong requested, ulong now, ulong libTick, ulong margin, ulong ahead, bool* late);
    ulong ezsdrBladeLibTickAfterFailure(ulong libTick, ulong swTick, ulong n);
    ulong ezsdrBladeDrainTarget(ulong sw, ulong skew, ulong hwNow, ulong bufTotal, ulong fifo);
    bool ezsdrBladeUnderrunCheck(BladeUnderrun* u, ulong hw, ulong sw);
    void ezsdrBladeUnderrunReset(BladeUnderrun* u);
    ulong ezsdrBladeOriginDecide(BladeOrigin* o, ulong nowTick);
    void ezsdrBladeOriginReset(BladeOrigin* o);
}

private struct BladeOrigin { bool decided; ulong tick; }    // C++ の TimeOrigin と同じ配置
private struct BladeUnderrun { ulong skew; }                // C++ の UnderrunDetector と同じ配置


unittest    // newDevice("BladeRF") は例外なく作れる（construct と setup は呼ばない）
{
    import device : newDevice;
    assert(cast(BladeRF) newDevice("BladeRF") !is null);
}


unittest    // サンプルの変換
{
    // ComplexFloat32 → Q11：±1.0 は ±2047．丸め，飽和，NaN
    assert(ezsdrBladeF32ToQ11(0) == 0);
    assert(ezsdrBladeF32ToQ11(1.0f) == 2047 && ezsdrBladeF32ToQ11(-1.0f) == -2047);
    assert(ezsdrBladeF32ToQ11(0.5f) == 1024 && ezsdrBladeF32ToQ11(-0.5f) == -1024);    // 1023.5 は遠いほうへ丸める
    assert(ezsdrBladeF32ToQ11(1e-4f) == 0 && ezsdrBladeF32ToQ11(3e-4f) == 1);           // 0.2047，0.6141
    assert(ezsdrBladeF32ToQ11(1.5f) == 2047 && ezsdrBladeF32ToQ11(-1.5f) == -2048);
    assert(ezsdrBladeF32ToQ11(float.infinity) == 2047 && ezsdrBladeF32ToQ11(-float.infinity) == -2048);
    assert(ezsdrBladeF32ToQ11(float.nan) == 0);

    // Q11 → ComplexFloat32
    assert(ezsdrBladeQ11ToF32(2047) == 2047.0f / 2048.0f);
    assert(ezsdrBladeQ11ToF32(-2048) == -1.0f && ezsdrBladeQ11ToF32(0) == 0);

    // ComplexInt16（満尺 32767）→ Q11
    assert(ezsdrBladeI16ToQ11(32767) == 2047 && ezsdrBladeI16ToQ11(-32768) == -2048);
    assert(ezsdrBladeI16ToQ11(16) == 1 && ezsdrBladeI16ToQ11(15) == 0 && ezsdrBladeI16ToQ11(-1) == -1);

    // Q11 → ComplexInt16：4 bit 左へ．余りの上位 bit は無視する
    assert(ezsdrBladeQ11ToI16(2047) == 32752 && ezsdrBladeQ11ToI16(-2048) == -32768);
    assert(ezsdrBladeQ11ToI16(1) == 16 && ezsdrBladeQ11ToI16(-1) == -16);
    assert(ezsdrBladeQ11ToI16(cast(short) 0x1000 | 5) == 80);

    // 往復：Q11 の値は ComplexInt16 を経て元に戻る
    foreach(q; [-2048, -1000, -1, 0, 1, 1000, 2047])
        assert(ezsdrBladeI16ToQ11(ezsdrBladeQ11ToI16(cast(short) q)) == q);
}


unittest    // ナノ秒 → 刻み，バッファーの大きさ
{
    assert(ezsdrBladeNsToTicks(200_000_000, 10_000_000) == 2_000_000);       // onTime(0.2)
    assert(ezsdrBladeNsToTicks(1, 30_720_000) == 0);                         // 0.03072 刻み
    assert(ezsdrBladeNsToTicks(17, 30_720_000) == 1);                        // 0.522 刻みは最も近い 1 へ
    assert(ezsdrBladeNsToTicks(16, 30_720_000) == 0);                        // 0.4915
    assert(ezsdrBladeNsToTicks(1_000_000_000, 30_720_000) == 30_720_000);
    // 2^63 ns 付近でも桁あふれしない（128 bit で計算）
    assert(ezsdrBladeNsToTicks(1UL << 63, 61_440_000) == 566683977944357426);
    assert(ezsdrBladeNsToTicks(ulong.max, 61_440_000) == 1133367955888714851);

    assert(ezsdrBladeBufferSamples(520_834) == 4096);       // 2084 以上の最小は 4096（下限）
    assert(ezsdrBladeBufferSamples(1_024_000) == 4096);     // 4096 ちょうど
    assert(ezsdrBladeBufferSamples(1_024_001) == 8192);     // 4097 → 8192
    assert(ezsdrBladeBufferSamples(10_000_000) == 65536);   // 40000 以上の最小の 2 のべき乗
    assert(ezsdrBladeBufferSamples(61_440_000) == 65536);   // 上限
}


unittest    // 格子：t0 + k×align が 今 + 余裕 以上になる最小の k
{
    enum A = 4096;
    assert(ezsdrBladeNextGridIndex(0, 1000, A, 0) == 0);        // 今 ≤ t0
    assert(ezsdrBladeNextGridIndex(1000, 1000, A, 0) == 0);     // t0 ちょうど
    assert(ezsdrBladeNextGridIndex(1001, 1000, A, 0) == 1);     // 1 刻み過ぎ
    assert(ezsdrBladeNextGridIndex(1000 + A, 1000, A, 0) == 1); // 境界ちょうど
    assert(ezsdrBladeNextGridIndex(1000 + A + 1, 1000, A, 0) == 2);
    assert(ezsdrBladeNextGridIndex(1000 + A - 1, 1000, A, 0) == 1);
    assert(ezsdrBladeNextGridIndex(1000, 1000, A, 1) == 1);     // 余裕つき：t0 では足りない
    assert(ezsdrBladeNextGridIndex(0, 1000, A, 1000) == 0);     // 今 + 余裕 = t0
    assert(ezsdrBladeNextGridIndex(0, 1000, A, 1001) == 1);
    assert(ezsdrBladeNextGridIndex(5000, 0, A, 1_000_000) == 246);   // 1005000 / 4096 = 245.4 を切り上げ
    assert(ezsdrBladeNextGridIndex(100, 0, 0, 0) == ulong.max);      // alignSize = 0 は不可
}


unittest    // 時刻の原点の状態機械
{
    BladeOrigin o;
    assert(!o.decided);                                         // 起動直後は未定
    assert(ezsdrBladeOriginDecide(&o, 1000) == 1000 && o.decided);   // 最初の時刻つきの開始で決まる
    assert(ezsdrBladeOriginDecide(&o, 5000) == 1000);           // 二度目は動かない
    ezsdrBladeOriginReset(&o);                                  // set_time_unknown_pps_to_zero
    assert(!o.decided);
    // 時刻なしの開始は decide を呼ばないので，未定のまま
    assert(!o.decided);
    assert(ezsdrBladeOriginDecide(&o, 9000) == 9000);           // 新しい原点
}


unittest    // 利得の範囲：整数で指せる範囲と，受ける・断るの判定
{
    int lo, hi;
    // 送信：−23750〜66000（×0.001 = −23.75〜66 dB）
    assert(ezsdrBladeCheckGain(-24, -23750, 66000, 0.001, &lo, &hi) == 2 && lo == -23 && hi == 66);
    assert(ezsdrBladeCheckGain(-23, -23750, 66000, 0.001, &lo, &hi) == 0);
    assert(ezsdrBladeCheckGain(66, -23750, 66000, 0.001, &lo, &hi) == 0);
    assert(ezsdrBladeCheckGain(67, -23750, 66000, 0.001, &lo, &hi) == 2);
    assert(ezsdrBladeCheckGain(30.5, -23750, 66000, 0.001, &lo, &hi) == 1);     // 整数でない
    assert(ezsdrBladeCheckGain(30, -23750, 66000, 0.001, &lo, &hi) == 0);
    // 受信（〜1.3 GHz）：−16〜60
    assert(ezsdrBladeCheckGain(-16, -16, 60, 1.0, &lo, &hi) == 0 && lo == -16 && hi == 60);
    assert(ezsdrBladeCheckGain(-17, -16, 60, 1.0, &lo, &hi) == 2);
    assert(ezsdrBladeCheckGain(61, -16, 60, 1.0, &lo, &hi) == 2);
    assert(ezsdrBladeCheckGain(double.nan, -16, 60, 1.0, &lo, &hi) == 1);
}


unittest    // 時刻つきの開始が過去か：等しいときは過去としない
{
    assert(ezsdrBladeTimedStartIsPast(999, 1000));
    assert(!ezsdrBladeTimedStartIsPast(1000, 1000));
    assert(!ezsdrBladeTimedStartIsPast(1001, 1000));
    assert(!ezsdrBladeTimedStartIsPast(0, 0));      // 最初の命令の onTime(0)
}


unittest    // 送信の開始の刻み：時刻つきは原点 + 頼まれた刻み．過ぎていたら今から（遅れ）．時刻なしは今 + 50 ms
{
    enum margin = 50_000, ahead = 500_000;      // 10 MSPS の 5 ms，50 ms
    bool late;
    // 時刻つき：十分先ならそのまま
    assert(ezsdrBladeTxStartTick(true, 2_000_000, 1_000_000, 0, margin, ahead, &late) == 2_000_000 && !late);
    // 境界：今 + margin ちょうどは遅れではない．1 刻み手前は遅れで，今 + ahead から
    assert(ezsdrBladeTxStartTick(true, 1_050_000, 1_000_000, 0, margin, ahead, &late) == 1_050_000 && !late);
    assert(ezsdrBladeTxStartTick(true, 1_049_999, 1_000_000, 0, margin, ahead, &late) == 1_500_000 && late);
    // 過去（onTime(0) の原点より後）
    assert(ezsdrBladeTxStartTick(true, 0, 1_000_000, 0, margin, ahead, &late) == 1_500_000 && late);
    // 上流の内部の時刻より前は，上流が TIME_PAST で断るので遅れとして扱う（今 + ahead より後なら libTick から）
    assert(ezsdrBladeTxStartTick(true, 3_000_000, 1_000_000, 3_000_001, margin, ahead, &late) == 3_000_001 && late);
    assert(ezsdrBladeTxStartTick(true, 3_000_000, 1_000_000, 3_000_000, margin, ahead, &late) == 3_000_000 && !late);
    // 時刻なし：今 + ahead（requested は読まれない）．遅れではない
    assert(ezsdrBladeTxStartTick(false, 0, 1_000_000, 0, margin, ahead, &late) == 1_500_000 && !late);
    assert(ezsdrBladeTxStartTick(false, 0, 1_000_000, 9_000_000, margin, ahead, &late) == 9_000_000 && !late);
}


unittest    // underrun の判定：装置の刻みが書いた位置に達したら 1 回だけ真
{
    BladeUnderrun u;
    assert(!ezsdrBladeUnderrunCheck(&u, 999, 1000));            // hw < sw：偽
    assert(ezsdrBladeUnderrunCheck(&u, 1000, 1000));            // hw >= sw：真
    assert(!ezsdrBladeUnderrunCheck(&u, 1000, 1000));           // 同じ値では二度目は偽（基準がずれた）
    assert(!ezsdrBladeUnderrunCheck(&u, 1000, 1000 + 50));      // ずれた後に追いついて書いた分では偽
    assert(!ezsdrBladeUnderrunCheck(&u, 1049, 1000 + 50));      // hw が書いた位置（ずれ込み）に届くまでは偽
    assert(ezsdrBladeUnderrunCheck(&u, 1051, 1000 + 50));       // さらに遅れたら真
    ezsdrBladeUnderrunReset(&u);                                // 次のバースト
    assert(!ezsdrBladeUnderrunCheck(&u, 5, 6) && ezsdrBladeUnderrunCheck(&u, 6, 6));
    // hw が sw を大きく追い越していても真（docker pause の後）
    BladeUnderrun v;
    assert(ezsdrBladeUnderrunCheck(&v, 10_000_000, 1000));
    assert(!ezsdrBladeUnderrunCheck(&v, 10_000_000, 1000));
}


unittest    // 送信の原点：準備に時間がかかっても，原点は命令を処理し始めた時点．準備の後に開始時刻が近すぎれば遅れ
{
    enum margin = 50_000, ahead = 500_000;      // 10 MSPS の 5 ms，50 ms
    bool late;
    BladeOrigin o;
    immutable origin = ezsdrBladeOriginDecide(&o, 1_000_000);       // 命令を処理し始めた時点
    immutable requested = origin + 500_000;                         // onTime(0.05)
    // 準備に 50 ms（500_000 刻み）かかった：今は origin + 500_000．頼まれた時刻に達しているので遅れ（原点を準備の後にしていた旧実装は，ここで 0.05 秒先に取っていた）
    assert(ezsdrBladeTxStartTick(true, requested, origin + 500_000, 0, margin, ahead, &late) == origin + 1_000_000 && late);
    // 準備が 10 ms で済めば，そのまま
    assert(ezsdrBladeTxStartTick(true, requested, origin + 100_000, 0, margin, ahead, &late) == requested && !late);
    assert(ezsdrBladeOriginDecide(&o, 9_999_999) == origin);        // RX と共有する原点は二度目の命令で動かない
}


unittest    // sync_tx の失敗：次の開始の下限は，失敗した呼び出しが進めえた最大の位置
{
    assert(ezsdrBladeLibTickAfterFailure(100, 1000, 65536) == 66536);
    assert(ezsdrBladeLibTickAfterFailure(900_000, 1000, 65536) == 900_000);     // 下限は戻らない
}


unittest    // underrun のあとの停止：装置の刻みが，最後の位置 + バッファー + FIFO を過ぎるまで待つ
{
    enum buf = 32 * 65536, fifo = 8192 + 22528;     // FIFO + FX3 の DMA バッファー
    // underrun 後（hw が sw を追い越した）：今から buf + fifo
    assert(ezsdrBladeDrainTarget(1000, 51, 5000, buf, fifo) == 5000 + buf + fifo);
    // ずれ込み後の位置が hw より先なら，そこから
    assert(ezsdrBladeDrainTarget(10_000, 500, 5000, buf, fifo) == 10_500 + buf + fifo);
}


unittest    // BladeRF の送信ストリーマー：検査を通った時刻のオプションが付いた信号の設定で，assert が発火しない（singleThread 経路）
{
    auto tx = new BladeRF.TxStreamerImpl!(Complex!float)("B:TX:0", null, TxStreamerHandler(null));
    immutable(Complex!float)[] sig = [Complex!float(1, 0)];
    ubyte[20] onTimeArgs;       // 中身は読まれない
    tx.setLoopTransmitSignal([sig], onTimeArgs[]);
    // コントローラは interface 越しに呼ぶ
    (cast(ILoopTransmitter!(Complex!float)) tx).setLoopTransmitSignal([sig], onTimeArgs[]);
}
