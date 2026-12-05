module device.uhd_loop_tx_dram;

import core.thread;
import std.complex;
import std.json;
import std.string;
import std.exception;
import std.conv;
import std.format : format;

import device;
import errlog;
import utils;
import types;

extern(C++, "looptx_rfnoc_replay_block") nothrow @nogc
{
    struct DeviceHandler
    {
        void* _payload;
    }

    struct TxStreamerHandler
    {
        void* _payload;
    }

    DeviceHandler setupDevice(const(char)* name, const(char)* configJSON);
    void destroyDevice(ref DeviceHandler handler);
    TxStreamerHandler getTxStreamer(const(char)* name, DeviceHandler handler, uint index);
    // C++側は失敗のとき0を返し，理由は記録簿に自分で記録する（cpp/uhd_usrp/looptx_rfnoc_replay_block.cpp）
    ulong setTransmitSignal(TxStreamerHandler handler, const void** signals, ulong sample_size, ulong num_samples);
    void startTransmit(TxStreamerHandler handler);
    void stopTransmit(TxStreamerHandler handler);
    void setParam(DeviceHandler handler, const(char)* key, const(char)* jsonvalue);
    void setTimeNextPPS(DeviceHandler handler, long fullsecs, double fracsecs);
    void getTimeLastPPS(DeviceHandler handler, ref long fullsecs, ref double fracsecs);
    uint getNumChannels(TxStreamerHandler handler);
    // void setNextCommandTime(DeviceHandler handler, long fullsecs, double fracsecs);
}



class UHDLoopTransmitterFromDRAM : IDevice
{
    import std.experimental.allocator;
    import std.experimental.allocator.mallocator;
    alias alloc = Mallocator.instance;

    this() {}


    void construct() {}
    void destruct()
    {
        destroyDevice(this.handler);
    }


    void setup(string name, JSONValue[string] configJSON)
    {
        this._name = name;
        this.handler = .setupDevice(name.toStringz(), JSONValue(configJSON).toString().toStringz());
    }


    string nameImpl() shared @nogc const
    {
        return this._name;
    }


    synchronized
    void setParam(const(char)[] key, const(char)[] value, scope const(ubyte)[] q) @nogc
    {
        assert(q.length == 0, "additional arguments is not supported");

        auto keybuf = makeUniqueArray!char(key.length + 1),
             valuebuf = makeUniqueArray!char(value.length + 1);

        keybuf.array[0 .. key.length] = key[];
        keybuf.array[$-1] = 0;
        valuebuf.array[0 .. value.length] = value[];
        valuebuf.array[$-1] = 0;
        .setParam(cast()this.handler, keybuf.array.ptr, valuebuf.array.ptr);
    }


    synchronized
    UniqueArray!char getParam(const(char)[] key, scope const(ubyte)[] q) @nogc
    {
        import errlog : reportf, ErrType;
        // 知らないキーには、UHD_RFNoCやMultiUSRPと同じく"null"を返す
        reportf(ErrType.COMMAND_REJECTED, this._name, "getParam is not supported by this device: key %.*s", cast(int) key.length, key.ptr);
        auto ret = makeUniqueArray!char(4);
        ret.array[] = "null";
        return ret;
    }


    synchronized
    void query(scope const(ubyte)[] q, scope void delegate(scope const(ubyte)[]) writer)
    {
        // 応答は書かない。dispatcherは問い合わせ文をすでに読み終えているので、TCPの流れはずれない
        import errlog : report, ErrType;
        report(ErrType.COMMAND_REJECTED, this._name, "query is not supported by this device");
    }


    IStreamer makeStreamer(string[] args) shared
    in(args.length == 0)
    {
        immutable int index = ifThrown(args[0].to!int, -1);
        enforce(index >= 0, "Invalid streamer argument format. Please use {DeviceName}:{Index}.");

        return new StreamerImpl(this._name, this, index);
    }


  private:
    string _name;
    DeviceHandler handler;


    static class StreamerImpl : ILoopTransmitter!(Complex!float)
    {
        this(string name, shared(UHDLoopTransmitterFromDRAM) dev, int index)
        {
            _name = name;
            _dev = dev;
            _streamerName = format!"%s:TX:%d"(name, index);
            _streamer = getTxStreamer(_streamerName.toStringz(), cast()_dev.handler, index);
        }


        shared(IDevice) device() shared { return _dev; }


        string nameImpl() shared @nogc const { return _name; }


        size_t numChannelImpl() shared @nogc const
        {
            return .getNumChannels(cast()_streamer);
        }


        StreamerElementType elementTypeImpl() shared @nogc const
        {
            return StreamerElementType.ComplexFloat32;
        }


        void setLoopTransmitSignal(scope const Complex!float[][] signals, scope const(ubyte)[] q)
        {
            assert(q.length == 0, "additional arguments is not supported");

            immutable bad = firstMismatchedChannel(signals);
            if(bad != size_t.max) {
                reportf(ErrType.TX_SIGNAL_REJECTED, _streamerName, "Replay TX signals must have the same length on all channels: channel 0 has %llu samples, channel %llu has %llu", cast(ulong) signals[0].length, cast(ulong) bad, cast(ulong) signals[bad].length);
                return;
            }

            // const(void*)[1] arr = [signals[0].ptr];
            const(void)*[32] arr;
            foreach(i; 0 .. signals.length)
                arr[i] = signals[i].ptr;

            setTransmitSignal(_streamer, arr.ptr, 4, signals[0].length);
        }


        void startLoopTransmit(scope const(ubyte)[] q)
        {
            assert(q.length == 0, "additional arguments is not supported");

            .startTransmit(_streamer);
        }


        void stopLoopTransmit(scope const(ubyte)[] q)
        {
            assert(q.length == 0, "additional arguments is not supported");

            .stopTransmit(_streamer);
        }


        void performLoopTransmit(scope const(ubyte)[] q)
        {
            assert(q.length == 0, "additional arguments is not supported");

            Thread.sleep(10.msecs);
        }


      private:
        string _name;
        string _streamerName;   // <デバイス>:TX:<番号>．エラーの記録の出どころ
        shared(UHDLoopTransmitterFromDRAM) _dev;
        TxStreamerHandler _streamer;
    }
}


// query と getParam はC++を呼ばないので、ハードウェアなしで確かめられる
unittest
{
    import errlog : resetForTest, testCount, ErrType;

    resetForTest();
    auto dev0 = new UHDLoopTransmitterFromDRAM;
    dev0._name = "USRP0";
    auto dev = cast(shared) dev0;

    bool wrote = false;
    dev.query(null, (scope const(ubyte)[]) { wrote = true; });
    assert(!wrote);   // 応答は書かない
    assert(testCount(ErrType.COMMAND_REJECTED, "USRP0", "query is not supported") == 1);

    auto r = dev.getParam("foo", null);
    assert(r.array == "null");
    assert(testCount(ErrType.COMMAND_REJECTED, "USRP0", "getParam is not supported by this device: key foo") == 1);
}
