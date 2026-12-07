module controller.cyclictx;

import core.lifetime;
import core.thread;
import core.sync.event;
import core.atomic;

import std.json;
import std.sumtype;
import std.exception;
import std.format;
import std.stdio;

import std.experimental.allocator;
import std.experimental.allocator.mallocator;


import controller;
import device;
import device.addinfo : enforceValidOptArgs;
import msgqueue;
import utils;
import multithread;
import types;
import errlog;



class CyclicTXControllerThread(C) : ControllerThreadImpl!(ILoopTransmitter!C)
{
    alias alloc = Mallocator.instance;


    this()
    {
        super();
    }


    override
    void onInit()
    {
        isStreaming = false;
    }


    override
    void onStart() { }


    override
    void onRunTick()
    {
        if(isStreaming) {
            foreach(StreamerType e; this.streamers)
                e.performLoopTransmit(null);
        }
    }


    override
    void onFinish()
    {
        // 一時停止中は onPause が止めている（kill で起きた場合に，もう一度止めない）
        if(isStreaming && state != State.PAUSE) {
            foreach(StreamerType e; this.streamers)
                e.stopLoopTransmit(null);
        }

        isStreaming = false;
    }


    override
    void onPause()
    {
        if(isStreaming) {
            foreach(StreamerType e; this.streamers) {
                e.stopLoopTransmit(_addinfoOnNextPause.array);
                _addinfoOnNextPause.resize(0);
            }
        }
    }


    override
    void onResume()
    {
        if(isStreaming) {
            foreach(StreamerType e; this.streamers) {
                e.startLoopTransmit(_addinfoOnNextResume.array);
                _addinfoOnNextResume.resize(0);
            }
        }
    }


  private:
    bool isStreaming = false;
    bool hasSignal = false;     // 一度でも信号が設定されたか
    UniqueArray!(ubyte) _addinfoOnNextResume;
    UniqueArray!(ubyte) _addinfoOnNextPause;
}


class CyclicTXController(C) : ControllerImpl!(CyclicTXControllerThread!C)
{
    alias dbg = debugMsg!"CyclicTXController";


    this()
    {
        super();
    }


    override
    void setup(string name, IStreamer[] streamers, JSONValue[string] settings)
    {
        super.setup(name, streamers, settings);
        foreach(i, e; streamers) {
            enforce(isSameStreamerElementType!C(e.elementType), "controller '%s': streamer '%s' (#%s) has element type %s, but this controller handles %s. Set \"type\": \"%s:%s\" on the controller.".format(name, e.name, i, e.elementType, elementTypeName!C, "CyclicTX", e.elementType));
            _streamers ~= cast(shared) enforce(cast(ILoopTransmitter!C) e, "The streamer#%s is not a ILoopTransmitter.".format(i));
        }

        if("singleThread" in settings && settings["singleThread"].get!bool)
            _singleThread = true;
    }


    override
    void spawnDeviceThreads()
    {
        if(_singleThread) {
            auto thread = new CyclicTXControllerThread!C();
            foreach(e; _streamers)
                thread.registerStreamer(cast()e);

            this.registerThread(thread);
            thread.start();
        } else {
            foreach(e; _streamers) {
                auto thread = new CyclicTXControllerThread!C();
                thread.registerStreamer(cast()e);

                this.registerThread(thread);
                thread.start();
            }
        }
    }


    override
    void processMessage(scope const(ubyte)[] msgbin, void delegate(scope const(ubyte)[]) writer)
    {
        alias alloc = Mallocator.instance;
        dbg.writefln("msgbin.length = %s [bytes]", msgbin.length);
        dbg.writefln("msgbin = %s", msgbin);

        auto reader = BinaryReader(msgbin);
        const(ubyte)[] subargs = reader.tryDeserializeArray!ubyte.enforceIsNotNull("Cannot read subargs").get;
        dbg.writefln("subargs = %s", subargs);
        enforceValidOptArgs(subargs);

        UniqueArray!ubyte query = makeUniqueArray!ubyte(subargs.length);
        query.array[] = subargs[];

        ubyte msgtype = reader.tryDeserialize!ubyte.enforceIsNotNull("Cannot read msgtype").get;
        dbg.writefln("msgtype = %s", msgtype);

        UniqueArray!T parseAndAllocArray(T)() {
            if(!reader.canRead!size_t) { dbg.writeln("Cannot read array"); return typeof(return).init; }
            immutable arrlen = reader.read!size_t;
            dbg.writefln("arrlen = %s", arrlen);

            if(!reader.canReadArray!T(arrlen)) { dbg.writefln("Cannot read array (len = %s)", arrlen); return typeof(return).init; }
            const(T)[] arr = reader.readArray!T(arrlen);
            UniqueArray!T dst = makeUniqueArray!T(arr.length);
            dst.array[] = arr[];
            return move(dst);
        }


        switch(msgtype) {
        case 0b00001000:        // Resume device thread with optArgs
            this.resumeDeviceThreads();
            break;

        case 0b00001001:        // Pause device threads with optArgs
            this.pauseDeviceThreads();
            break;

        case 0b00010000:        // 送信信号の設定
            size_t totStream = 0;
            foreach(e; _streamers) totStream += e.numChannel();

            // 本数が足りない信号は，何も積まずに断る（#15 Q8）．メッセージは外側の枠で区切られているので，
            // 例外を投げずに戻れば TCP の読み出しはずれない（投げると接続が切れる）
            {
                auto probe = reader;
                size_t got = 0;
                bool hasEmpty = false;
                while(got < totStream && probe.canRead!size_t) {
                    immutable n = probe.read!size_t;
                    if(!probe.canReadArray!C(n)) break;
                    probe.readArray!C(n);
                    if(n == 0) hasEmpty = true;
                    ++got;
                }
                if(got < totStream) {
                    reportf(ErrType.TX_SIGNAL_REJECTED, name, "expected %llu signals, got %llu", cast(ulong) totStream, cast(ulong) got);
                    break;
                }
                // 長さ 0 の信号は，ループ送信の周回の剰余が 0 での割り算になる．命令全体を断り，前の信号を残す
                if(hasEmpty) {
                    report(ErrType.TX_SIGNAL_REJECTED, name, "signal of length 0");
                    break;
                }
            }

            if(_singleThread) {
                UniqueArray!(C, 2) buffer = makeUniqueArray!(C, 2)(totStream);
                foreach(i; 0 .. totStream) buffer[i] = parseAndAllocArray!C();

                if(!this.threadList[0].invoke(function(CyclicTXControllerThread!C thread, ref UniqueArray!(C, 2) buf, ref UniqueArray!ubyte query) {
                    size_t idx;
                    foreach(thread.StreamerType e; thread.streamers) {
                        e.setLoopTransmitSignal(buf.array[idx .. idx + e.numChannel], query.array);
                        idx += e.numChannel;
                    }
                    thread.hasSignal = true;
                }, move(buffer), move(query))) this.reportQueueFull();
            } else {
                foreach(size_t i, this.ThreadType t; this.threadList) {
                    assert(t.streamers.length == 1);
                    auto e = t.streamers[0];
                    UniqueArray!(C, 2) buffer = makeUniqueArray!(C, 2)(e.numChannel);
                    foreach(j; 0 .. e.numChannel) {
                        dbg.writefln("e.numChannel: %s, j: %s, buffer.length: %s", e.numChannel, j, buffer.length);
                        buffer[j] = parseAndAllocArray!C();
                    }

                    if(!t.invoke(function(CyclicTXControllerThread!C thread, ref UniqueArray!(C, 2) buf) {
                        thread.streamers[0].setLoopTransmitSignal(buf.array, null);
                        thread.hasSignal = true;
                    }, move(buffer))) this.reportQueueFull();
                }
            }
            break;

        case 0b00010001:     // ループ送信の開始
            foreach(ThreadType t; this.threadList)
                if(!t.invoke(function(CyclicTXControllerThread!C thread, ref UniqueArray!ubyte query){
                    if(!thread.isStreaming && !thread.hasSignal) {
                        report(ErrType.TX_SIGNAL_REJECTED, thread.sourceName, "no transmit signal has been set; not starting");
                        return;
                    }
                    if(!thread.isStreaming) {
                        foreach(thread.StreamerType e; thread.streamers) e.startLoopTransmit(query.array);
                        thread.isStreaming = true;
                    }
                }, query.dup)) this.reportQueueFull();
            break;
        case 0b00010010:     // ループ送信の終了
            foreach(ThreadType t; this.threadList)
                if(!t.invoke(function(CyclicTXControllerThread!C thread, ref UniqueArray!ubyte query){
                    if(thread.isStreaming) {
                        foreach(thread.StreamerType e; thread.streamers) e.stopLoopTransmit(query.array);
                        thread.isStreaming = false;
                    }
                }, query.dup)) this.reportQueueFull();
            break;

        case 0b00010110:        // サンプルの型の取得
            enforce(query.length == 0, "Ignore subargs");
            static if(is(typeof(C.init.re) == float))
                immutable elemTypeStr = "ComplexFloat32";
            else static if(is(typeof(C.init.re) == double))
                immutable elemTypeStr = "ComplexFloat64";
            else static if(is(typeof(C.init.re) == short))
                immutable elemTypeStr = "ComplexInt16";
            else static if(is(typeof(C.init.re) == byte))
                immutable elemTypeStr = "ComplexInt8";
            else
                static assert(false, "Unsupported type");

            rawWriteValue!ulong(writer, elemTypeStr.length);
            writer(cast(ubyte[]) elemTypeStr);
            break;
        
        
        default:
            dbg.writefln("Unsupported msgtype %s", msgtype);
            reportf(ErrType.COMMAND_REJECTED, name, "Unknown msgtype %u", cast(uint) msgtype);
        }
    }


  private:
    shared(ILoopTransmitter!C)[] _streamers;
    bool _singleThread = false;


    private
    static void rawWriteValue(T)(scope void delegate(scope const(ubyte)[]) writer, T value)
    {
        T[1] arr = [value];
        writer(cast(ubyte[]) arr[]);
    }
}



// 一時停止中に kill しても，送信を止める操作は 1 回だけ（onPause の分．onFinish は止めない）（#22）
unittest
{
    import std;
    alias C = Complex!float;

    class CountTx : ILoopTransmitter!C
    {
        shared size_t nStart, nStop;
        string nameImpl() shared const @nogc { return "CountTx"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        void setLoopTransmitSignal(scope const C[][] signal, scope const(ubyte)[] q) @nogc {}
        void startLoopTransmit(scope const(ubyte)[] q) @nogc { atomicOp!"+="(nStart, 1); }
        void stopLoopTransmit(scope const(ubyte)[] q) @nogc { atomicOp!"+="(nStop, 1); }
        void performLoopTransmit(scope const(ubyte)[] q) @nogc { Thread.sleep(1.msecs); }
    }

    static void waitFor(scope bool delegate() cond)
    {
        immutable deadline = MonoTime.currTime + 20.seconds;
        while(!cond()) { assert(MonoTime.currTime < deadline); Thread.sleep(100.usecs); }
    }

    auto ctrl = new CyclicTXController!C();
    auto tx = new CountTx();
    ctrl.setup("T22TxPause", [cast(IStreamer) tx], null);
    ctrl.spawnDeviceThreads();
    ubyte[8] z;
    size_t[] len = [1];
    C[] sig = [C(1, 1)];
    ctrl.processMessage(z ~ [cast(ubyte)0b0010000] ~ cast(ubyte[]) len ~ cast(ubyte[]) sig, (scope const(ubyte)[] buf){});
    ctrl.processMessage(z ~ [cast(ubyte)0b00010001], (scope const(ubyte)[] buf){});
    waitFor(() => atomicLoad(tx.nStart) == 1);
    ctrl.pauseDeviceThreads();
    waitFor(() => atomicLoad(tx.nStop) == 1 && ctrl.threadList[0].state == IControllerThread.State.PAUSE);
    ctrl.killDeviceThreads();
    waitFor(() => ctrl.allDeviceThreadsFinished());
    assert(atomicLoad(tx.nStop) == 1);
}


unittest
{
    import std;
    alias C = Complex!float;

    class TestTransmitter : ILoopTransmitter!C
    {
        size_t _numTxStream;
        UniqueArray!(C, 2) _buffer;
        string state = "init";
        size_t cntPerf;
        shared size_t cntSet;

        this(size_t n) { _numTxStream = n; }

        string nameImpl() shared const @nogc { return "TestTransmitter"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return atomicLoad(_numTxStream); }
        void setLoopTransmitSignal(scope const C[][] signal, scope const(ubyte)[] q) {
            import core.lifetime : move;

            atomicOp!"+="(cntSet, 1);
            auto newbuf = makeUniqueArray!(C, 2)(signal.length);
            foreach(i; 0 .. signal.length) {
                auto e = makeUniqueArray!C(signal[i].length);
                e.array[] = signal[i][];
                newbuf[i] = move(e);
            }

            move(newbuf, cast()_buffer);
        }
        void startLoopTransmit(scope const(ubyte)[] q) { assert(state != "start"); atomicStore(state, "start"); }
        void stopLoopTransmit(scope const(ubyte)[] q) { assert(state != "stop"); atomicStore(state, "stop"); }
        void performLoopTransmit(scope const(ubyte)[] q) { ++cntPerf; Thread.sleep(1.msecs); }
    }

    auto ctrl = new CyclicTXController!C();
    TestTransmitter[] devs = [new TestTransmitter(2), new TestTransmitter(1), new TestTransmitter(3)];
    ctrl.setup("TestTXController", devs.map!(a => cast(IStreamer) a).array(), null);
    ctrl.spawnDeviceThreads();
    scope(exit) ctrl.killDeviceThreads();

    Thread.sleep(10.msecs);

    foreach(id, d; devs) {
        assert(devs[id].state == "init");
    }

    C[][] txsignals = [[C(0, 0)], [C(1, 1)], [C(2, 2)], [C(3, 3)], [C(4, 4)], [C(5, 5)]];
    
    ubyte[8] subargsLengthBinary = [0, 0, 0, 0, 0, 0, 0, 0];
    // ubyte[] txmsg = [cast(ubyte)0b0010000] ~ cast(ubyte[])txsignals;
    ubyte[] txmsg = subargsLengthBinary ~ [cast(ubyte)0b0010000];
    foreach(e; txsignals) {
        size_t[] len = [e.length];
        txmsg ~= cast(ubyte[])len;
        txmsg ~= cast(ubyte[])e;
    }
    assert(txmsg.length == 8 + 1 + (8 + 8) * 6);

    // 本数が足りない信号（途中で切れたもの，長さが桁あふれするものを含む）は，何も積まずに断る．
    // 例外は投げない（投げると接続が切れる）．スレッドが一本の構成と，ストリーマごとの構成の両方で確かめる
    {
        import errlog;
        auto single = new CyclicTXController!C();
        TestTransmitter[] devs1 = [new TestTransmitter(2), new TestTransmitter(1)];
        single.setup("TestTX1T", devs1.map!(a => cast(IStreamer) a).array(), ["singleThread": JSONValue(true)]);
        single.spawnDeviceThreads();
        scope(exit) single.killDeviceThreads();

        ulong pushed(CyclicTXController!C c) {
            ulong n;
            foreach(k; 0 .. c.threadList.length) n += c.threadList[k].tasksPushed;
            return n;
        }

        void rejects(CyclicTXController!C c, string nm, TestTransmitter[] ds, size_t need) {
            immutable before = pushed(c);
            ubyte[] hdr = subargsLengthBinary ~ [cast(ubyte)0b0010000];

            // 2 本だけ
            errlog.resetForTest();
            ubyte[] shortmsg = hdr.dup;
            foreach(e; [[C(0, 0)], [C(1, 1)]]) {
                size_t[] len = [e.length];
                shortmsg ~= cast(ubyte[])len;
                shortmsg ~= cast(ubyte[])e;
            }
            c.processMessage(shortmsg, (scope const(ubyte)[] buf){});
            assert(errlog.testCount(ErrType.TX_SIGNAL_REJECTED, nm, format("expected %s signals, got 2", need)) == 1);

            // 最後の配列が途中で切れている
            errlog.resetForTest();
            c.processMessage(shortmsg[0 .. $ - 3], (scope const(ubyte)[] buf){});
            assert(errlog.testCount(ErrType.TX_SIGNAL_REJECTED, nm, format("expected %s signals, got 1", need)) == 1);

            // 長さ * 8 が 2^64 を越えて 8 に戻る
            errlog.resetForTest();
            size_t[] wrap = [(size_t(1) << 61) + 1];
            c.processMessage(hdr ~ cast(ubyte[]) wrap ~ new ubyte[8], (scope const(ubyte)[] buf){});
            assert(errlog.testCount(ErrType.TX_SIGNAL_REJECTED, nm, format("expected %s signals, got 0", need)) == 1);

            Thread.sleep(20.msecs);
            assert(pushed(c) == before);     // 何も積まれていない
            foreach(d; ds) assert(atomicLoad(d.cntSet) == 0);
        }

        rejects(ctrl, "TestTXController", devs, 6);
        rejects(single, "TestTX1T", devs1, 3);

        // 長さ 0 の信号を含む設定，設定の前の開始
        void emptyAndNoSignal(bool singleThread, string nm, size_t nthreads, size_t nsig) {
            auto c = new CyclicTXController!C();
            // タスクがすべて終わるまで待つ（固定の待ちは負荷で揺れる）
            void settle() {
                immutable deadline = MonoTime.currTime + 10.seconds;
                bool done;
                do {
                    done = true;
                    foreach(k; 0 .. c.threadList.length)
                        if(c.threadList[k].tasksDone != c.threadList[k].tasksPushed) done = false;
                    if(!done) Thread.sleep(100.usecs);
                } while(!done && MonoTime.currTime < deadline);
                assert(done);
            }
            TestTransmitter[] ds = [new TestTransmitter(2), new TestTransmitter(1)];
            c.setup(nm, ds.map!(a => cast(IStreamer) a).array(), singleThread ? ["singleThread": JSONValue(true)] : null);
            c.spawnDeviceThreads();
            scope(exit) c.killDeviceThreads();

            ubyte[] msg(size_t emptyIdx) {
                ubyte[] m = subargsLengthBinary ~ [cast(ubyte)0b0010000];
                foreach(k; 0 .. nsig) {
                    C[] sig = k == emptyIdx ? [] : [C(k, k)];
                    size_t[] len = [sig.length];
                    m ~= cast(ubyte[])len;
                    m ~= cast(ubyte[])sig;
                }
                return m;
            }
            ubyte[] startMsg = subargsLengthBinary ~ [cast(ubyte)0b00010001];

            errlog.resetForTest();
            c.processMessage(msg(1), (scope const(ubyte)[] buf){});
            assert(errlog.testCount(ErrType.TX_SIGNAL_REJECTED, nm, "signal of length 0") == 1);
            settle();
            assert(pushed(c) == 0);
            foreach(d; ds) assert(atomicLoad(d.cntSet) == 0);

            // 信号が無いままの開始は断る
            errlog.resetForTest();
            c.processMessage(startMsg, (scope const(ubyte)[] buf){});
            settle();
            assert(errlog.testCount(ErrType.TX_SIGNAL_REJECTED, nm, "no transmit signal has been set; not starting") == nthreads);
            foreach(d; ds) { assert(d.state == "init"); assert(d.cntPerf == 0); }

            // その後，設定して開始すれば始まる
            c.processMessage(msg(size_t.max), (scope const(ubyte)[] buf){});
            c.processMessage(startMsg, (scope const(ubyte)[] buf){});
            settle();
            foreach(d; ds) assert(d.state == "start");

            // 正常な設定のあとに長さ 0 を含む設定を送ると，断られ，前の信号が残る
            auto setBefore = ds.map!(d => atomicLoad(d.cntSet)).array;
            errlog.resetForTest();
            c.processMessage(msg(2), (scope const(ubyte)[] buf){});
            settle();
            assert(errlog.testCount(ErrType.TX_SIGNAL_REJECTED, nm, "signal of length 0") == 1);
            assert(ds.map!(d => atomicLoad(d.cntSet)).array == setBefore);
            size_t cnt;
            foreach(d; ds) foreach(ch; 0 .. d.numChannel) {
                assert(d._buffer.array[ch].length == 1 && d._buffer.array[ch][0] == C(cnt, cnt));
                ++cnt;
            }
        }
        emptyAndNoSignal(false, "TestTXNoSig", 2, 3);
        emptyAndNoSignal(true, "TestTXNoSig1T", 1, 3);
    }

    // 信号の設定
    ctrl.processMessage(txmsg, (scope const(ubyte)[] buf){});

    // ループ送信の開始
    ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0b00010001], (scope const(ubyte)[] buf){});
    Thread.sleep(10.msecs);

    size_t cnt;
    foreach(id, d; devs) {
        assert(devs[id].state == "start");
        assert(devs[id]._buffer.array.length == d.numChannel);
        assert(atomicLoad(d.cntSet) == 1);

        foreach(istream; 0 .. d.numChannel) {
            assert(devs[id]._buffer.array[istream][0] == C(cnt, cnt));
            ++cnt;
        }
    }

    // デバイススレッドを一度止める
    ctrl.pauseDeviceThreads();
    Thread.sleep(10.msecs);

    // ループ送信は一時停止
    foreach(d; devs) assert(d.state == "stop");

    // デバイススレッドを再開する
    ctrl.resumeDeviceThreads();
    Thread.sleep(10.msecs);

    // ループ送信は再開されている
    foreach(d; devs) assert(d.state == "start");

    // ループ送信している状態でループ送信開始命令を送っても無視
    ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0b00010001], (scope const(ubyte)[] buf){});
    Thread.sleep(10.msecs);
    foreach(d; devs) assert(d.state == "start");

    // ループ送信の終了
    ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0b0010010], (scope const(ubyte)[] buf){});
    Thread.sleep(10.msecs);
    foreach(d; devs) assert(d.state == "stop");
    foreach(d; devs) assert(d.cntPerf > 0);

    // ループ送信が止まっている状態でループ送信停止命令を送っても無視
    ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0b0010010], (scope const(ubyte)[] buf){});
    Thread.sleep(10.msecs);

    // サンプル型の取得
    ubyte[] respbuf;
    ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0b00010110], (scope const(ubyte)[] buf){
        respbuf ~= buf;
    });
    writefln("respbuf = %s", respbuf);
    assert(respbuf.length == (8 + "ComplexFloat32".length));
    assert(respbuf[0] == "ComplexFloat32".length);
    foreach(i; 1 .. 8)
        assert(respbuf[i] == 0);

    assert(cast(char[])respbuf[8 .. $] == "ComplexFloat32");

    // 命令のオプションの形の検査（#28）．形の壊れた開始は，どのデバイスにも届かない
    {
        import std.exception : assertThrown;
        import device.addinfo : putOptArg, CommandTimeInfo;
        import dispatcher : MessageDispatcher;

        ubyte[] opt;
        auto app = appender(&opt);
        app.putOptArg(CommandTimeInfo(123));
        ubyte[] bad = opt[0 .. 16].dup;     // 時刻のタグで値が 4 バイト
        bad[0] = 4;
        ubyte[] msgWith(ubyte[] o, ubyte type) { ubyte[8] l = 0; l[0] = cast(ubyte) o.length; return l[] ~ o ~ [type]; }

        // 2 つ目のコントローラ．@allctrls で，最初の 1 つが断れば，どれも動かない
        auto ctrl2 = new CyclicTXController!C();
        TestTransmitter[] devs2 = [new TestTransmitter(1)];
        ctrl2.setup("TestTXController2", devs2.map!(a => cast(IStreamer) a).array(), null);
        ctrl2.spawnDeviceThreads();
        scope(exit) ctrl2.killDeviceThreads();
        Thread.sleep(10.msecs);
        auto disp = new MessageDispatcher(null, ["TestTXController": cast(IController) ctrl, "TestTXController2": cast(IController) ctrl2]);

        assertThrown!Exception(ctrl.processMessage(msgWith(bad, 0b00010001), (scope const(ubyte)[] buf){}));
        assertThrown!Exception(disp.dispatch("@allctrls", msgWith(bad, 0b00010001), (scope const(ubyte)[] buf){}));
        Thread.sleep(10.msecs);
        foreach(d; devs) assert(d.state == "stop");
        foreach(d; devs2) assert(d.state == "init");

        // 停止に付けた正しい形の時刻は，今までどおり無視される
        ctrl.processMessage(msgWith(opt, 0b0010010), (scope const(ubyte)[] buf){});
        // 正しい形の時刻つきの開始は通る
        ctrl.processMessage(msgWith(opt, 0b00010001), (scope const(ubyte)[] buf){});
        Thread.sleep(10.msecs);
        foreach(d; devs) assert(d.state == "start");
        ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0b0010010], (scope const(ubyte)[] buf){});
        Thread.sleep(10.msecs);
        foreach(d; devs) assert(d.state == "stop");
    }

    // 知らないコマンド
    {
        import errlog;
        errlog.resetForTest();
        ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0xEE], (scope const(ubyte)[] buf){});
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "TestTXController", "Unknown msgtype 238") == 1);
    }

    // デバイススレッドのタスクが満杯のとき，捨てた命令は記録簿に入る
    {
        import errlog;
        ctrl.pauseDeviceThreads();
        scope(exit) ctrl.resumeDeviceThreads();
        foreach(i; 0 .. ctrl.threadList.length) {
            auto t = ctrl.threadList[i];
            while(t.state != IControllerThread.State.PAUSE) Thread.yield();
            while(t.invoke(function(CyclicTXControllerThread!C th) @nogc {})) {}
        }
        errlog.resetForTest();
        ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0b00010001], (scope const(ubyte)[] buf){});
        // 3 本のスレッドがそれぞれ 1 回断るので，まとめられた 1 件の件数は 3
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "TestTXController", "task queue full; command dropped") == 3);
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "TestTXController") == 3);
    }
}
