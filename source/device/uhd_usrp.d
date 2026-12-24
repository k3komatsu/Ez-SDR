module device.uhd_usrp;

import std.algorithm : min, max;
import std.complex;
import std.exception;
import std.json;
import std.string;

import device;
import cpp.string;
import utils : UniqueArray;
import types;


extern(C++, "uhd_usrp_multiusrp") nothrow @nogc
{
    struct DeviceHandler
    {
        void* _payload;
    }


    struct TxStreamerHandler
    {
        void* _payload;
    }


    struct RxStreamerHandler
    {
        void* _payload;
    }


    DeviceHandler setupDevice(const(char)* name, const(char)* configJSON);
    void destroyDevice(ref DeviceHandler handler);
    void setParam(DeviceHandler handler, const(char)* key_, ulong keylen, const(char)* jsonvalue_, ulong jsonvaluelen, const(ubyte)* info, ulong infolen);
    String getParam(DeviceHandler handler, const(char)* key_, ulong keylen, const(ubyte)* info, ulong infolen);
    bool hasChannelParam(TxStreamerHandler handler, ulong ch);
    bool hasChannelParam(RxStreamerHandler handler, ulong ch);
    bool channelParam(TxStreamerHandler handler, ulong ch, bool freq, const(double)* value, double* actual);
    bool channelParam(RxStreamerHandler handler, ulong ch, bool freq, const(double)* value, double* actual);
    void beginBurstTransmitImpl(TxStreamerHandler handler, scope const(ubyte)* optArgs, ulong optArgsLength);
    void endBurstTransmitImpl(TxStreamerHandler handler);
    ulong burstTransmitImpl(TxStreamerHandler handler, const(void**) signals, ulong sample_size, ulong num_samples);
    void startContinuousReceiveImpl(RxStreamerHandler, scope const(ubyte)* optArgs, ulong optArgsLength);
    bool stopContinuousReceiveImpl(RxStreamerHandler, bool bounded);
    bool gridPeriodImpl(RxStreamerHandler, ulong alignSize, double* tickRate, long* stepTicks);
    bool takeFirstSampleImpl(RxStreamerHandler, GridStart* info);
    bool lastRxTickImpl(RxStreamerHandler, double tickRate, long* tick);
    ulong continuousReceiveImpl(RxStreamerHandler, void** buffptr, ulong sizeofElement, ulong numSamples);
    ulong nextGridIndexImpl(RxStreamerHandler, ulong alignSize, double marginSec);
    bool restartOnGridImpl(RxStreamerHandler, ulong alignSize, ulong k);

    TxStreamerHandler getTxStreamer(const(char)*, DeviceHandler, uint index);
    RxStreamerHandler getRxStreamer(const(char)*, DeviceHandler, uint index);
    int getTimeSource(DeviceHandler handler, ulong mboard, char* buf, ulong len);
    bool getTimeNow(DeviceHandler handler, long* tick, double* tickRate);
    bool getTimeRange(DeviceHandler handler, double* minSec, double* maxSec);
    double getTxChannelRate(TxStreamerHandler handler, ulong channel);
    double getRxChannelRate(RxStreamerHandler handler, ulong channel);
    ulong numTxStream(TxStreamerHandler handler);
    ulong numRxStream(RxStreamerHandler handler);
    StreamerElementType getTxStreamerElementType(TxStreamerHandler handler);
    StreamerElementType getRxStreamerElementType(RxStreamerHandler handler);
    // void waitDoneSyncPPS(DeviceHandler handler);
}


class UHDMultiUSRP : IDevice, IClockDevice
{
    import multithread : SpinLock;

    this(){}

    void construct(){}
    void destruct()
    {
        destroyDevice(this.handler);
    }


    void setup(string name, JSONValue[string] configJSON)
    {
        this._name = name;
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

        // DeviceName:{TX|RX}:<Index>形式かどうかを判定する
        immutable bool isValidFmt
            = args.length == 2
            && (args[0] == "TX" || args[0] == "RX");

        immutable int index = ifThrown(args[1].to!int, -1);
        enforce(isValidFmt && index >= 0, "Invalid streamer argument format. Please use {DeviceName}:{TX|RX}:{Index}.");

        immutable string streamerName = format!"%s:%s:%s"(this._name, args[0], args[1]);
        spinLock.lock();
        scope(exit) spinLock.unlock();

        if(args[0] == "TX") {
            auto shndlr = getTxStreamer(streamerName.toStringz(), cast() handler, index);
            if(shndlr._payload is null) throw lastSetupFailure(format!"devices.%s.tx-streamers[%s]"(this._name, index));
            if(getTxStreamerElementType(shndlr) == StreamerElementType.ComplexFloat32)
                return new TxStreamerImpl!(Complex!float)(streamerName, cast(shared) this, shndlr);
            else if(getTxStreamerElementType(shndlr) == StreamerElementType.ComplexFloat64)
                return new TxStreamerImpl!(Complex!double)(streamerName, cast(shared) this, shndlr);
            else if(getTxStreamerElementType(shndlr) == StreamerElementType.ComplexInt16)
                return new TxStreamerImpl!(ComplexInt!short)(streamerName, cast(shared) this, shndlr);
            else if(getTxStreamerElementType(shndlr) == StreamerElementType.ComplexInt8)
                return new TxStreamerImpl!(ComplexInt!byte)(streamerName, cast(shared) this, shndlr);
            else {
                enforce(0, "Unsupported type for TX streamer '%s', whose element type is '%s'.".format(streamerName, getTxStreamerElementType(shndlr)));
                assert(0, "Unsupported type");
            }
        } else {
            auto shndlr = getRxStreamer(streamerName.toStringz(), cast() handler, index);
            if(shndlr._payload is null) throw lastSetupFailure(format!"devices.%s.rx-streamers[%s]"(this._name, index));
            if(getRxStreamerElementType(shndlr) == StreamerElementType.ComplexFloat32)
                return new RxStreamerImpl!(Complex!float)(streamerName, cast(shared) this, shndlr);
            else if(getRxStreamerElementType(shndlr) == StreamerElementType.ComplexFloat64)
                return new RxStreamerImpl!(Complex!double)(streamerName, cast(shared) this, shndlr);
            else if(getRxStreamerElementType(shndlr) == StreamerElementType.ComplexInt16)
                return new RxStreamerImpl!(ComplexInt!short)(streamerName, cast(shared) this, shndlr);
            else if(getRxStreamerElementType(shndlr) == StreamerElementType.ComplexInt8)
                return new RxStreamerImpl!(ComplexInt!byte)(streamerName, cast(shared) this, shndlr);
            else {
                enforce(0, "Unsupported type for RX streamer '%s', whose element type is '%s'.".format(streamerName, getRxStreamerElementType(shndlr)));
                assert(0, "Unsupported type");
            }
        }
    }


  private:
    string _name;
    TimeBase _timeBase;
    DeviceHandler handler;
    shared(SpinLock) spinLock;


    static class TxStreamerImpl(C) : IStreamer, IBurstTransmitter!C, ILoopTransmitter!C, IChannelRate, IParamChannel
    {
        mixin ParamByHandler;

        double channelRate(size_t channel) { return .getTxChannelRate(_handler, channel); }

        this(string name, shared(UHDMultiUSRP) dev, TxStreamerHandler handler)
        {
            _name = name;
            _dev = dev;
            _handler = handler;
            _numCh = .numTxStream(_handler);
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
            .beginBurstTransmitImpl(_handler, q.ptr, q.length);
        }


        void endBurstTransmit(scope const(ubyte)[] q)
        {
            // 検査を通った時刻のオプションは無視する（docs/v3.md の CommandTimeInfo の注）
            .endBurstTransmitImpl(_handler);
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

            size_t num = .burstTransmitImpl(_handler, cast(const(void**))_tmp.ptr, C.sizeof, remain);
            txsamples[] = num;
        }


        mixin LoopByBurst!C;

      private:
        string _name;
        shared(UHDMultiUSRP) _dev;
        TxStreamerHandler _handler;
        size_t _numCh;
    }


    static class RxStreamerImpl(C) : IStreamer, IGridRestartReceiver!C, IRxTiming, IChannelRate, IParamChannel
    {
        mixin ParamByHandler;

        double channelRate(size_t channel) { return .getRxChannelRate(_handler, channel); }

        this(string name, shared(UHDMultiUSRP) dev, RxStreamerHandler handler)
        {
            _name = name;
            _dev = dev;
            _handler = handler;
            _numCh = .numRxStream(_handler);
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
            .startContinuousReceiveImpl(_handler, optArgs.ptr, optArgs.length);
        }

        void stopContinuousReceive(scope const(ubyte)[] optArgs) @nogc
        {
            // 検査を通った時刻のオプションは無視する（docs/v3.md の CommandTimeInfo の注）
            _late = false;
            .stopContinuousReceiveImpl(_handler, false);      // 利用者の STOP は，本当のタイムアウトまで読む
        }

        bool stopForRegrid() @nogc
        {
            _late = false;
            return .stopContinuousReceiveImpl(_handler, true);  // 再予約のための STOP は，捨て読みに時間の上限を付ける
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

            size_t num = .continuousReceiveImpl(_handler, cast(void**)_tmp.ptr, C.sizeof, remain);
            if(num == ulong.max) {  // late command（C++ 側の約束）
                _late = true;
                num = 0;
            }
            rxsamples[] = num;
        }

      private:
        string _name;
        shared(UHDMultiUSRP) _dev;
        RxStreamerHandler _handler;
        size_t _numCh;
        bool _late;
    }
}

unittest
{
    UHDMultiUSRP a;
}