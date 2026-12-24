module device.uhd_rfnoc;

import std.stdio;

import core.thread;
import std.algorithm : min, max;
import std.complex;
import std.conv;
import std.exception;
import std.json;
import std.string;

import device;
import errlog;
import cpp.string;
import utils : UniqueArray;
import types;

extern(C++, "uhd_rfnoc") nothrow @nogc
{
    struct DeviceHandler { void* _payload; }
    struct TxReplayStreamerHandler { void* _payload; }
    struct TxDefaultStreamerHandler { void* _payload; }
    struct RxDefaultStreamerHandler { void* _payload; }
    struct RxReplayStreamerHandler { void* _payload; }

    DeviceHandler setupDevice(const(char)* name, const(char)* json);
    int getTimeSource(DeviceHandler handler, ulong mboard, char* buf, ulong len);
    bool getTimeNow(DeviceHandler handler, long* tick, double* tickRate);
    bool getTimeRange(DeviceHandler handler, double* minSec, double* maxSec);
    double getChannelRate(TxReplayStreamerHandler handler, ulong channel);
    double getChannelRate(TxDefaultStreamerHandler handler, ulong channel);
    double getChannelRate(RxDefaultStreamerHandler handler, ulong channel);
    double getChannelRate(RxReplayStreamerHandler handler, ulong channel);
    bool hasChannelParam(TxReplayStreamerHandler handler, ulong ch);
    bool channelParam(TxReplayStreamerHandler handler, ulong ch, bool freq, const(double)* value, double* actual);
    bool hasChannelParam(TxDefaultStreamerHandler handler, ulong ch);
    bool channelParam(TxDefaultStreamerHandler handler, ulong ch, bool freq, const(double)* value, double* actual);
    bool hasChannelParam(RxDefaultStreamerHandler handler, ulong ch);
    bool channelParam(RxDefaultStreamerHandler handler, ulong ch, bool freq, const(double)* value, double* actual);
    bool hasChannelParam(RxReplayStreamerHandler handler, ulong ch);
    bool channelParam(RxReplayStreamerHandler handler, ulong ch, bool freq, const(double)* value, double* actual);
    // TxDefaultStreamerHandler getTxDefaultStreamer(const(char)* name, DeviceHandler handler, uint index);
    // RxDefaultStreamerHandler getRxDefaultStreamer(const(char)* name, DeviceHandler handler, uint index);
    
    void destroyDevice(ref DeviceHandler handler);
    void setParam(DeviceHandler handler, const(char)* key, ulong keyLength, const(char)* value, ulong valueLength, const(ubyte)* q, ulong qLength);
    String getParam(DeviceHandler handler, const(char)* key, ulong keyLength, const(ubyte)* info, ulong infolen);
    void setTimeNextPPS(DeviceHandler handler, long fullsecs, double fracsecs);
    void getTimeLastPPS(DeviceHandler handler, ref long fullsecs, ref double fracsecs);

    TxReplayStreamerHandler getTxReplayStreamer(const(char)* name, DeviceHandler handler, uint index);
    ulong setTransmitSignal(TxReplayStreamerHandler handler, const(void**) signals, ulong sample_size, ulong num_samples);
    void startTransmit(TxReplayStreamerHandler handler, const(ubyte)* optArgs, ulong optArgsLength);
    bool stopTransmit(TxReplayStreamerHandler handler);
    uint getNumChannels(TxReplayStreamerHandler handler);
    void checkTransmitError(TxReplayStreamerHandler handler);

    TxDefaultStreamerHandler getTxDefaultStreamer(const(char)* name, DeviceHandler handler, uint index);
    void beginBurstTransmit(TxDefaultStreamerHandler handler, const(ubyte)* optArgs, ulong optArgsLength);
    void endBurstTransmit(TxDefaultStreamerHandler handler);
    ulong burstTransmit(TxDefaultStreamerHandler handler, const(void** ) signals, ulong sample_size, ulong num_samples);
    uint getNumChannels(TxDefaultStreamerHandler handler);
    StreamerElementType getTxStreamerElementType(TxDefaultStreamerHandler handler);

    RxDefaultStreamerHandler getRxDefaultStreamer(const(char)* name, DeviceHandler handler, uint index);
    void startContinuousReceive(RxDefaultStreamerHandler handler, const(ubyte)* optArgs, ulong optArgsLength);
    bool stopContinuousReceive(RxDefaultStreamerHandler handler, bool bounded);
    bool gridPeriod(RxDefaultStreamerHandler handler, ulong alignSize, double* tickRate, long* stepTicks);
    bool takeFirstSample(RxDefaultStreamerHandler handler, GridStart* info);
    bool lastRxTick(RxDefaultStreamerHandler handler, double tickRate, long* tick);
    ulong continuousReceive(RxDefaultStreamerHandler handler, void** signals, ulong sample_size, ulong num_samples);
    ulong nextGridIndex(RxDefaultStreamerHandler handler, ulong alignSize, double marginSec);
    bool restartOnGrid(RxDefaultStreamerHandler handler, ulong alignSize, ulong k);
    uint getNumChannels(RxDefaultStreamerHandler handler);
    StreamerElementType getRxStreamerElementType(RxDefaultStreamerHandler handler);

    RxReplayStreamerHandler getRxReplayStreamer(const(char)* name, DeviceHandler handler, uint index);
    void setCaptureOrigin(RxReplayStreamerHandler handler, const(ubyte)* optArgs, ulong optArgsLength);
    ulong alignedCapture(RxReplayStreamerHandler handler, void** signals, ulong sample_size, ulong num_samples, ulong align_size, CaptureTime* time);
    ulong getMaxCaptureSamples(RxReplayStreamerHandler handler);
    uint getNumChannels(RxReplayStreamerHandler handler);
}


class UHDRFNoC : IDevice, IClockDevice
{
    import multithread : SpinLock;

    this(){}

    void construct() {}
    void destruct() {
        destroyDevice(this.handler);
    }

    
    void setup(string name, JSONValue[string] configJSON)
    {
        this._name = name;
        this.configJSON = configJSON;
        this.handler = setupDevice(name.toStringz(), JSONValue(configJSON).toString().toStringz());
        if(this.handler._payload is null) throw lastSetupFailure("devices." ~ name);
        // 時刻の基準は，設定の文字列ではなく，UHD が実際に使っている time source で決める（v3.1 の設計 §1.7）
        this._timeBase = readTimeBase((size_t m, char* buf, size_t len) => .getTimeSource(this.handler, m, buf, len));
    }


    TimeBase timeBase() shared @nogc { return _timeBase; }


    bool timeNow(out long tick, out double tickRate) shared @nogc
    {
        return .getTimeNow(cast()this.handler, &tick, &tickRate);
    }


    string nameImpl() shared @nogc const
    {
        return this._name;
    }


    bool timeRange(out double minSec, out double maxSec) shared @nogc
    {
        return .getTimeRange(cast()this.handler, &minSec, &maxSec);
    }

    void setParam(const(char)[] key, const(char)[] value, scope const(ubyte)[] q) shared
    {
        .setParam(cast()this.handler, key.ptr, key.length, value.ptr, value.length, q.ptr, q.length);
    }


    UniqueArray!char getParam(const(char)[] key, scope const(ubyte)[] q) shared
    {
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
        spinLock.lock();
        scope(exit) spinLock.unlock();

        immutable bool isValidFmt
            = args.length == 2
            && (args[0] == "TX" || args[0] == "RX");

        immutable int index = ifThrown(args[1].to!int, -1);
        enforce(isValidFmt && index >= 0, "Invalid streamer argument format. Please use {DeviceName}:{TX|RX}:{Index}.");

        immutable string streamerName = format!"%s:%s:%s"(this._name, args[0], args[1]);

        JSONValue[string] streamerConfig;
        if(args[0] == "TX")
            streamerConfig = (cast(JSONValue[string])this.configJSON)["tx-streamers"][index].object;
        else if(args[0] == "RX")
            streamerConfig = (cast(JSONValue[string])this.configJSON)["rx-streamers"][index].object;

        // C++ と同じく，"type" を省いたら "default"
        immutable string streamerType = ("type" in streamerConfig) ? streamerConfig["type"].str : "default";

        if(args[0] == "TX") {
            if(streamerType == "replay") {
                auto shndlr = getTxReplayStreamer(streamerName.toStringz(), cast() handler, index);
                if(shndlr._payload is null) throw lastSetupFailure(format!"devices.%s.tx-streamers[%s]"(this._name, index));
                return new TxReplayStreamerImpl!(Complex!float)(streamerName, cast(shared) this, shndlr);
            } else if(streamerType == "default") {
                auto shndlr = getTxDefaultStreamer(streamerName.toStringz(), cast() handler, index);
                if(shndlr._payload is null) throw lastSetupFailure(format!"devices.%s.tx-streamers[%s]"(this._name, index));
                auto et = getTxStreamerElementType(shndlr);
                if(et == StreamerElementType.ComplexFloat32)
                    return new TxDefaultStreamerImpl!(Complex!float)(streamerName, cast(shared) this, shndlr);
                else if(et == StreamerElementType.ComplexFloat64)
                    return new TxDefaultStreamerImpl!(Complex!double)(streamerName, cast(shared) this, shndlr);
                else if(et == StreamerElementType.ComplexInt16)
                    return new TxDefaultStreamerImpl!(ComplexInt!short)(streamerName, cast(shared) this, shndlr);
                else if(et == StreamerElementType.ComplexInt8)
                    return new TxDefaultStreamerImpl!(ComplexInt!byte)(streamerName, cast(shared) this, shndlr);
                else {
                    enforce(0, "Unsupported type for Tx streamer '%s', whose element type is '%s'.".format(streamerName, et));
                    assert(0, "Unsupported type");
                }
            } else {
                enforce(0, "Unsupported TX streamer type: '" ~ streamerType ~ "' for streamer " ~ streamerName ~ ". Acceptable types are ['replay', 'default'].");
                return null;
            }
        } else {
            if(streamerType == "default") {
                auto shndlr = getRxDefaultStreamer(streamerName.toStringz(), cast() handler, index);
                if(shndlr._payload is null) throw lastSetupFailure(format!"devices.%s.rx-streamers[%s]"(this._name, index));
                auto et = getRxStreamerElementType(shndlr);
                if(et == StreamerElementType.ComplexFloat32)
                    return new RxDefaultStreamerImpl!(Complex!float)(streamerName, cast(shared) this, shndlr);
                else if(et == StreamerElementType.ComplexFloat64)
                    return new RxDefaultStreamerImpl!(Complex!double)(streamerName, cast(shared) this, shndlr);
                else if(et == StreamerElementType.ComplexInt16)
                    return new RxDefaultStreamerImpl!(ComplexInt!short)(streamerName, cast(shared) this, shndlr);
                else if(et == StreamerElementType.ComplexInt8)
                    return new RxDefaultStreamerImpl!(ComplexInt!byte)(streamerName, cast(shared) this, shndlr);
                else {
                    enforce(0, "Unsupported type for Rx streamer '%s', whose element type is '%s'.".format(streamerName, et));
                    assert(0, "Unsupported type");
                }
            } else if(streamerType == "replay") {
                auto shndlr = getRxReplayStreamer(streamerName.toStringz(), cast() handler, index);
                if(shndlr._payload is null) throw lastSetupFailure(format!"devices.%s.rx-streamers[%s]"(this._name, index));
                return new RxReplayStreamerImpl!(Complex!float)(streamerName, cast(shared) this, shndlr);
            } else {
                enforce(0, "Unsupported RX streamer type: '" ~ streamerType ~ "' for streamer " ~ streamerName ~ ". Acceptable types are ['default', 'replay'].");
                return null;
            }
        }
    }


  private:
    string _name;
    DeviceHandler handler;
    TimeBase _timeBase;
    shared(SpinLock) spinLock;
    JSONValue[string] configJSON;


    static class TxReplayStreamerImpl(C) : IStreamer, ILoopTransmitter!C, IChannelRate, IZeroTimeIgnored, IKeepsSignal, IParamChannel
    {
        mixin ParamByHandler;

        // D 側で断った設定（長さの不一致）は前の信号を残す．C++ まで届いて失敗した設定は _validLen が 0 になる
        bool hasValidSignal() @nogc { return _validLen != 0; }

        double channelRate(size_t channel) { return .getChannelRate(_handler, channel); }

        this(string name, shared(UHDRFNoC) dev, TxReplayStreamerHandler handler)
        {
            _name = name;
            _dev = dev;
            _handler = handler;
            _numCh = .getNumChannels(_handler);
        }


        string nameImpl() shared @nogc const { return _name; }
        shared(IDevice) device() shared @nogc { return _dev; }
        size_t numChannelImpl() shared @nogc const { return _numCh; }


        StreamerElementType elementTypeImpl() shared @nogc const
        {
            static if(is(typeof(C.init.re) == float))
                return StreamerElementType.ComplexFloat32;
            else static if(is(typeof(C.init.re) == double))
                return StreamerElementType.ComplexFloat64;
            else static if(is(typeof(C.init.re) == short))
                return StreamerElementType.ComplexInt16;
            else static if(is(typeof(C.init.re) == byte))
                return StreamerElementType.ComplexInt8;
            else
                static assert(0, "Unsupported type");
        }


        void setLoopTransmitSignal(scope const Complex!float[][] signals, scope const(ubyte)[] q)
        {
            // 検査を通った時刻のオプションは無視する（docs/v3.md の CommandTimeInfo の注）

            immutable bad = firstMismatchedChannel(signals);
            if(bad != size_t.max) {
                reportf(ErrType.TX_SIGNAL_REJECTED, _name, "Replay TX signals must have the same length on all channels: channel 0 has %llu samples, channel %llu has %llu", cast(ulong) signals[0].length, cast(ulong) bad, cast(ulong) signals[bad].length);
                return;
            }

            // 再生中の信号と長さが違うと，UHD の record() は再生側（先頭と大きさ）に触れないので，新旧が混ざって送られる（#34）
            if(replayLengthChangeRejected(_playLen, signals[0].length)) {
                reportf(ErrType.TX_SIGNAL_REJECTED, _name, "cannot change the signal length while transmitting (playing %llu samples, got %llu); stop the transmission, set the signal, then start it again", cast(ulong) _playLen, cast(ulong) signals[0].length);
                return;
            }

            // const(void*)[1] arr = [signals[0].ptr];
            const(void)*[32] arr;
            foreach(i; 0 .. signals.length)
                arr[i] = signals[i].ptr;

            // C++ は成功なら信号の長さ，断る・失敗するなら 0 を返し，前の信号を無効にする（開始も断られる）
            _validLen = this._handler.setTransmitSignal(arr.ptr, 4, signals[0].length);
        }


        void startLoopTransmit(scope const(ubyte)[] q)
        {
            // 有効な信号が無いと C++ が開始を断る．開始が途中で失敗した場合は，再生中とみなす側に倒す（止めれば戻る）
            _playLen = playLenAfterStart(_playLen, _validLen);
            this._handler.startTransmit(q.ptr, q.length);
        }


        void stopLoopTransmit(scope const(ubyte)[] q)
        {
            // 検査を通った時刻のオプションは無視する（docs/v3.md の CommandTimeInfo の注）

            // 停止が失敗したら，再生が残っているかもしれないので印を残す（長さの違う設定を断り続ける）
            _playLen = playLenAfterStop(_playLen, this._handler.stopTransmit());
        }


        void performLoopTransmit(scope const(ubyte)[] q)
        {
            assert(q.length == 0, "additional arguments is not supported");
            .checkTransmitError(_handler);
            Thread.sleep(10.msecs);
        }


      private:
        string _name;
        shared(UHDRFNoC) _dev;
        TxReplayStreamerHandler _handler;
        size_t _numCh;
        size_t _validLen;   // 最後の設定が成功した信号の長さ．無い・失敗したら 0
        size_t _playLen;    // 再生中の信号の長さ．止まっているなら 0（#34）
    }


    static class TxDefaultStreamerImpl(C) : IStreamer, IBurstTransmitter!C, ILoopTransmitter!C, IChannelRate, IParamChannel
    {
        mixin ParamByHandler;

        double channelRate(size_t channel) { return .getChannelRate(_handler, channel); }

        this(string name, shared(UHDRFNoC) dev, TxDefaultStreamerHandler handler)
        {
            _name = name;
            _dev = dev;
            _handler = handler;
            _numCh = getNumChannels(_handler);
        }


        string nameImpl() shared @nogc const { return _name; }
        shared(IDevice) device() shared @nogc { return _dev; }
        size_t numChannelImpl() shared @nogc const { return _numCh; }


        StreamerElementType elementTypeImpl() shared @nogc const
        {
            static if(is(typeof(C.init.re) == float))
                return StreamerElementType.ComplexFloat32;
            else static if(is(typeof(C.init.re) == double))
                return StreamerElementType.ComplexFloat64;
            else static if(is(typeof(C.init.re) == short))
                return StreamerElementType.ComplexInt16;
            else static if(is(typeof(C.init.re) == byte))
                return StreamerElementType.ComplexInt8;
            else
                static assert(0, "Unsupported type");
        }


        void beginBurstTransmit(scope const(ubyte)[] q)
        {
            // .waitDoneSyncPPS(cast() _dev.handler);
            .beginBurstTransmit(_handler, q.ptr, q.length);
        }


        void endBurstTransmit(scope const(ubyte)[] q)
        {
            // 検査を通った時刻のオプションは無視する（docs/v3.md の CommandTimeInfo の注）
            .endBurstTransmit(_handler);
        }


        void burstTransmit(scope const C[][] signals, scope const(ubyte)[] q, scope size_t[] txsamples)
        in(signals.length > 0 && signals[0].length > 0)
        in(signals.length == txsamples.length)
        in(signals.length <= 128)
        do {
            assert(q.length == 0, "additional arguments is not supported");
            const(C)*[128] _tmp;

            size_t remain = size_t.max;
            foreach(i; 0 .. signals.length) {
                _tmp[i] = signals[i].ptr;
                remain = min(remain, signals[i].length);
            }

            size_t num = .burstTransmit(_handler, cast(const(void**))_tmp.ptr, C.sizeof, remain);
            txsamples[] = num;
        }


        mixin LoopByBurst!C;

      private:
        string _name;
        shared(UHDRFNoC) _dev;
        TxDefaultStreamerHandler _handler;
        size_t _numCh;
    }


    static class RxDefaultStreamerImpl(C) : IStreamer, IGridRestartReceiver!C, IRxTiming, IChannelRate, IParamChannel
    {
        mixin ParamByHandler;

        double channelRate(size_t channel) { return .getChannelRate(_handler, channel); }

        this(string name, shared(UHDRFNoC) dev, RxDefaultStreamerHandler handler)
        {
            _name = name;
            _dev = dev;
            _handler = handler;
            _numCh = getNumChannels(_handler);
        }

        string nameImpl() shared @nogc const { return _name; }
        shared(IDevice) device() shared @nogc { return _dev; }
        size_t numChannelImpl() shared @nogc const { return _numCh; }


        StreamerElementType elementTypeImpl() shared @nogc const
        {
            static if(is(typeof(C.init.re) == float))
                return StreamerElementType.ComplexFloat32;
            else static if(is(typeof(C.init.re) == double))
                return StreamerElementType.ComplexFloat64;
            else static if(is(typeof(C.init.re) == short))
                return StreamerElementType.ComplexInt16;
            else static if(is(typeof(C.init.re) == byte))
                return StreamerElementType.ComplexInt8;
            else
                static assert(0, "Unsupported type");
        }


        void startContinuousReceive(scope const(ubyte)[] optArgs) @nogc
        {
            // .waitDoneSyncPPS(cast() _dev.handler);
            _late = false;
            .startContinuousReceive(_handler, optArgs.ptr, optArgs.length);
        }

        void stopContinuousReceive(scope const(ubyte)[] optArgs) @nogc
        {
            // 検査を通った時刻のオプションは無視する（docs/v3.md の CommandTimeInfo の注）
            _late = false;
            .stopContinuousReceive(_handler, false);      // 利用者の STOP は，本当のタイムアウトまで読む
        }

        bool stopForRegrid() @nogc
        {
            _late = false;
            return .stopContinuousReceive(_handler, true);  // 再予約のための STOP は，捨て読みに時間の上限を付ける
        }

        bool gridPeriod(size_t alignSize, out double tickRate, out long stepTicks) @nogc
        {
            return .gridPeriod(_handler, alignSize, &tickRate, &stepTicks);
        }

        bool takeFirstSample(out GridStart info) @nogc
        {
            return .takeFirstSample(_handler, &info);
        }

        bool lastRxTick(double tickRate, out long tick) @nogc
        {
            return .lastRxTick(_handler, tickRate, &tick);
        }

        bool takeLate() @nogc
        {
            immutable r = _late;
            _late = false;
            return r;
        }

        ulong nextGridIndex(size_t alignSize, double marginSec) @nogc
        {
            return .nextGridIndex(_handler, alignSize, marginSec);
        }

        bool restartOnGrid(size_t alignSize, ulong k) @nogc
        {
            return .restartOnGrid(_handler, alignSize, k);
        }

        void singleReceive(scope C[][] buffers, scope const(ubyte)[] optArgs, scope size_t[] rxsamples) @nogc
        in(buffers.length > 0)
        in{
            foreach(e; buffers)
                assert(e.length > 0, "each buffer must have at least one sample");
        }
        in(buffers.length == rxsamples.length)
        in(buffers.length <= 128)
        do {
            assert(optArgs.length == 0, "additional arguments is not supported");
            const(C)*[128] _tmp;

            size_t remain = size_t.max;
            foreach(i; 0 .. buffers.length) {
                _tmp[i] = buffers[i].ptr;
                remain = min(remain, buffers[i].length);
            }

            if(remain == 0) {
                import core.stdc.stdio : printf;
                printf("Warning: No samples to receive. Some buffers are empty.\n");
            }

            size_t num = .continuousReceive(_handler, cast(void**)_tmp.ptr, C.sizeof, remain);
            if(num == ulong.max) {  // late command（C++ 側の約束）
                _late = true;
                num = 0;
            }
            rxsamples[] = num;
        }

      private:
        string _name;
        shared(UHDRFNoC) _dev;
        RxDefaultStreamerHandler _handler;
        size_t _numCh;
        bool _late;
    }


    static class RxReplayStreamerImpl(C) : IStreamer, IAlignedCaptureReceiver!C, IChannelRate, IParamChannel
    {
        mixin ParamByHandler;

        double channelRate(size_t channel) { return .getChannelRate(_handler, channel); }

        this(string name, shared(UHDRFNoC) dev, RxReplayStreamerHandler handler)
        {
            _name = name;
            _dev = dev;
            _handler = handler;
            _numCh = getNumChannels(_handler);
        }

        string nameImpl() shared @nogc const { return _name; }
        shared(IDevice) device() shared @nogc { return _dev; }
        size_t numChannelImpl() shared @nogc const { return _numCh; }


        StreamerElementType elementTypeImpl() shared @nogc const
        {
            static if(is(typeof(C.init.re) == float))
                return StreamerElementType.ComplexFloat32;
            else static if(is(typeof(C.init.re) == double))
                return StreamerElementType.ComplexFloat64;
            else static if(is(typeof(C.init.re) == short))
                return StreamerElementType.ComplexInt16;
            else static if(is(typeof(C.init.re) == byte))
                return StreamerElementType.ComplexInt8;
            else
                static assert(0, "Unsupported type");
        }


        // 受信開始の時刻を格子の原点にする
        void startContinuousReceive(scope const(ubyte)[] optArgs) @nogc
        {
            .setCaptureOrigin(_handler, optArgs.ptr, optArgs.length);
        }

        void stopContinuousReceive(scope const(ubyte)[] optArgs) @nogc {}

        void singleReceive(scope C[][] buffers, scope const(ubyte)[] optArgs, scope size_t[] rxsamples) @nogc
        {
            assert(0, "A replay RX streamer receives only through alignedCapture().");
        }

        size_t maxCaptureSamples() @nogc
        {
            return .getMaxCaptureSamples(_handler);
        }

        bool alignedCapture(scope C[][] buffers, size_t alignSize, out CaptureTime time) @nogc
        in(buffers.length == _numCh && buffers.length <= 128)
        do {
            void*[128] _tmp;
            foreach(i, e; buffers) {
                assert(e.length == buffers[0].length);
                _tmp[i] = e.ptr;
            }

            return .alignedCapture(_handler, _tmp.ptr, C.sizeof, buffers[0].length, alignSize, &time) == buffers[0].length;
        }

      private:
        string _name;
        shared(UHDRFNoC) _dev;
        RxReplayStreamerHandler _handler;
        size_t _numCh;
    }
}