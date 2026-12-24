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
import msgqueue;
import utils;
import multithread;
import types;
import errlog;
import errlog : currentMark;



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
        immutable n = this.streamers.length;
        _state = alloc.makeArray!RunState(n);
        _hasSignal = alloc.makeArray!bool(n);
        _startedBy = alloc.makeArray!ulong(n);
    }


    override
    void onStart() { }


    override
    void onRunTick()
    {
        foreach(size_t i, StreamerType e; this.streamers)
            if(_state[i] == RunState.running)
                e.performLoopTransmit(null);
    }


    override
    void onFinish()
    {
        // 一時停止中は onPause が止めている（kill で起きた場合に，もう一度止めない）
        if(state != State.PAUSE) {
            foreach(size_t i, StreamerType e; this.streamers)
                if(_state[i] != RunState.stopped)
                    e.stopLoopTransmit(null);
        }

        alloc.dispose(_state);
        _state = null;
        alloc.dispose(_hasSignal);
        _hasSignal = null;
        alloc.dispose(_startedBy);
        _startedBy = null;
    }


    override
    void onPause()
    {
        foreach(size_t i, StreamerType e; this.streamers)
            if(_state[i] == RunState.running) {
                e.stopLoopTransmit(_addinfoOnNextPause.array);
                _addinfoOnNextPause.resize(0);
            } else if(_state[i] == RunState.unknown)
                stopStreamer(_state[i], { e.stopLoopTransmit(null); });
    }


    override
    void onResume()
    {
        foreach(size_t i, StreamerType e; this.streamers)
            if(_state[i] == RunState.running) {
                // 開始の失敗は「動いている」にしない
                if(reportsFailure({ e.startLoopTransmit(_addinfoOnNextResume.array); }))
                    _state[i] = reportsFailure({ e.stopLoopTransmit(null); }) ? RunState.unknown : RunState.stopped;
                _addinfoOnNextResume.resize(0);
            }
    }


  private:
    RunState[] _state;          // ストリーマごと
    bool[] _hasSignal;          // ストリーマごと：最後の信号の設定が成功した
    ulong[] _startedBy;         // ストリーマごと：最後に装置の開始を試みた接続の番号（0 は無し）

    // TCP スレッド（SYNC・TIME_SYNC）も読む．onInit の前は止まっていて信号なし
    public RunState runState(size_t i) shared @nogc { return i < _state.length ? atomicLoad(_state[i]) : RunState.stopped; }
    public bool signalReady(size_t i) shared @nogc { return i < _hasSignal.length && atomicLoad(_hasSignal[i]); }
    // 装置の開始を呼ぶ所で呼ぶ（何もしない開始と，始め直しの停止の失敗では呼ばれないので，持ち主は変わらない）
    void noteStarter(size_t i) @nogc
    {
        if(auto m = currentMark()) _startedBy[i] = m.conn;
    }

    size_t _firstSlot;          // このスレッドの最初のストリーマの，コントローラの中の番号（START・STOP の応答の欄の位置）
    UniqueArray!(ubyte) _addinfoOnNextResume;
    UniqueArray!(ubyte) _addinfoOnNextPause;
}


/// 信号の設定のあとに，送れる信号があるか．失敗しても前の信号を残す装置は，自分で答える
private bool hasSignalAfter(S)(S streamer, bool failed) @nogc
{
    auto keeps = cast(IKeepsSignal) streamer;
    return keeps is null ? !failed : keeps.hasValidSignal;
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
            foreach(i, e; _streamers) {
                auto thread = new CyclicTXControllerThread!C();
                thread.registerStreamer(cast()e);
                thread._firstSlot = i;

                this.registerThread(thread);
                thread.start();
            }
        }
    }


    override
    void processMessage(uint cmd, scope const(ubyte)[] payload, scope void delegate(scope const(ubyte)[]) writer)
    {
        dbg.writefln("cmd = %s, payload.length = %s [bytes]", cmd, payload.length);

        auto reader = BinaryReader(payload);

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


        switch(cmd) {
        case Cmd.SET_PARAM, Cmd.GET_PARAM:
            this.paramCommand(cmd, payload, writer);
            break;

        case Cmd.TX_SET_SIGNAL:        // 送信信号の設定
            size_t totStream = 0;
            foreach(e; _streamers) totStream += e.numChannel();

            immutable nSignals = reader.tryDeserialize!ulong.enforceIsNotNull("Cannot read the number of signals").get;

            // 本数がチャネル数と違う信号は，何も積まずに断る（#15 Q8）
            if(nSignals != totStream) {
                reportf(ErrType.TX_SIGNAL_REJECTED, name, "TX_SET_SIGNAL: expected %llu signal(s) for %llu channel(s), got %llu",
                        cast(ulong) totStream, cast(ulong) totStream, cast(ulong) nSignals);
                break;
            }
            {
                auto probe = reader;
                size_t got = 0;
                bool hasEmpty = false;
                while(got < nSignals && probe.canRead!size_t) {
                    immutable n = probe.read!size_t;
                    if(!probe.canReadArray!C(n)) break;
                    probe.readArray!C(n);
                    if(n == 0) hasEmpty = true;
                    ++got;
                }
                // 途中で切れた本体と，余りのある本体は断る
                if(got < nSignals || probe.length != 0) {
                    reportf(ErrType.TX_SIGNAL_REJECTED, name, "malformed payload: %llu signals declared, %llu complete, %llu trailing bytes",
                            cast(ulong) nSignals, cast(ulong) got, cast(ulong) (got < nSignals ? 0 : probe.length));
                    break;
                }
                // 長さ 0 の信号は，ループ送信の周回の剰余が 0 での割り算になる．命令全体を断り，前の信号を残す
                if(hasEmpty) {
                    report(ErrType.TX_SIGNAL_REJECTED, name, "signal of length 0");
                    break;
                }
            }

            if(!this.roomForCommand()) break;

            if(_singleThread) {
                UniqueArray!(C, 2) buffer = makeUniqueArray!(C, 2)(totStream);
                foreach(i; 0 .. totStream) buffer[i] = parseAndAllocArray!C();

                if(!this.threadList[0].invoke(function(CyclicTXControllerThread!C thread, ref UniqueArray!(C, 2) buf) {
                    size_t idx;
                    foreach(size_t i, thread.StreamerType e; thread.streamers) {
                        immutable failed = reportsFailure({ e.setLoopTransmitSignal(buf.array[idx .. idx + e.numChannel], null); });
                        thread._hasSignal[i] = hasSignalAfter(e, failed);
                        idx += e.numChannel;
                    }
                }, move(buffer))) this.reportQueueFull();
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
                        immutable failed = reportsFailure({ thread.streamers[0].setLoopTransmitSignal(buf.array, null); });
                        thread._hasSignal[0] = hasSignalAfter(thread.streamers[0], failed);
                    }, move(buffer))) this.reportQueueFull();
                }
            }
            break;

        case Cmd.START:     // ループ送信の開始
            auto query = parseStartArgs(payload);
            ulong atNs = startAtNs(payload);     // 作業の列へ移すので，immutable にしない
            if(!this.roomForCommand()) break;
            auto entries = newResponse(_streamers.length, StartEntry(RunState.unknown, 3));
            foreach(ThreadType t; this.threadList)
                if(!t.invoke(function(CyclicTXControllerThread!C thread, ref UniqueArray!ubyte query, ulong atNs, shared(StartEntry)* entries){
                    immutable timed = query.array.length != 0;
                    foreach(size_t i, thread.StreamerType e; thread.streamers) {
                        auto r = startStreamer(thread._state[i], timed, timed ? timeUseOf(e, atNs) : 0, thread._hasSignal[i], thread.sourceName,
                            { thread.noteStarter(i); e.startLoopTransmit(query.array); }, { e.stopLoopTransmit(null); });
                        if(entries !is null) (cast(StartEntry*) entries)[thread._firstSlot + i] = r;
                    }
                }, query.dup, atNs, cast(shared(StartEntry)*) entries.ptr)) this.reportQueueFull();
            break;
        case Cmd.STOP:     // ループ送信の終了
            enforce(payload.length == 0, "STOP takes no payload");
            if(!this.roomForCommand()) break;
            auto stopped = newResponse(_streamers.length, StopEntry(RunState.unknown, RunState.unknown));
            foreach(ThreadType t; this.threadList)
                if(!t.invoke(function(CyclicTXControllerThread!C thread, shared(StopEntry)* entries){
                    foreach(size_t i, thread.StreamerType e; thread.streamers) {
                        auto r = stopStreamer(thread._state[i], { e.stopLoopTransmit(null); });
                        if(entries !is null) (cast(StopEntry*) entries)[thread._firstSlot + i] = r;
                    }
                }, cast(shared(StopEntry)*) stopped.ptr)) this.reportQueueFull();
            break;

        default:
            dbg.writefln("Unsupported command %s", cmd);
            reportf(ErrType.COMMAND_REJECTED, name, "Unknown command 0x%02X", cmd);
        }
    }


    override Direction direction() { return Direction.tx; }
    override bool sharesThread() { return _singleThread; }


    override
    RunState streamerState(size_t i)
    {
        return _singleThread ? this.threadList[0].runState(i) : this.threadList[i].runState(0);
    }


    override
    bool hasSignal(size_t i)
    {
        return _singleThread ? this.threadList[0].signalReady(i) : this.threadList[i].signalReady(0);
    }


    override
    void queueSyncStart(scope const(SyncStart)[] starts)
    {
        size_t first;
        foreach(ThreadType t; this.threadList) {
            auto mine = makeUniqueArray!SyncStart(t.streamers.length);
            mine.array[] = starts[first .. first + mine.length];
            first += mine.length;
            if(!t.invoke(function(CyclicTXControllerThread!C thread, ref UniqueArray!SyncStart starts){
                foreach(size_t i, thread.StreamerType e; thread.streamers) {
                    immutable s = starts.array[i];
                    auto query = startQuery(s);
                    startStreamer(thread._state[i], s.timed, s.timed ? timeUseOf(e, s.atNs) : 0, thread._hasSignal[i], thread.sourceName,
                        { thread.noteStarter(i); e.startLoopTransmit(query.get); }, { e.stopLoopTransmit(null); });
                }
            }, move(mine))) this.reportQueueFull();
        }
    }


    override
    void abortStart()
    {
        foreach(ThreadType t; this.threadList)
            if(!t.invoke(function(CyclicTXControllerThread!C thread){
                auto m = currentMark();
                foreach(size_t i, thread.StreamerType e; thread.streamers) {
                    stopStreamer(thread._state[i], { e.stopLoopTransmit(null); });
                    if(m !is null && m.response !is null)
                        with((cast(StartEntry*) (m.response + 2 * ulong.sizeof))[thread._firstSlot + i]) { action = 3; timeUse = 0; }
                }
            })) this.reportQueueFull();
    }


    override
    void queueStopStartedBy(ulong conn)
    {
        foreach(ThreadType t; this.threadList) {
            // この接続が何も積んでいないスレッドに始めた送信は無い．終わったスレッドは実行しない
            if(t.pushedBy != conn || t.finished) continue;
            if(!t.invoke(function(CyclicTXControllerThread!C thread, ulong conn){
                import core.stdc.stdio : printf, fflush, cstdout = stdout;
                foreach(size_t i, thread.StreamerType e; thread.streamers) {
                    if(thread._startedBy[i] != conn) continue;
                    immutable r = stopStreamer(thread._state[i], { e.stopLoopTransmit(null); });
                    if(r.wasRunning == RunState.stopped || r.state != RunState.stopped) continue;
                    report(ErrType.TX_STOPPED_ON_DISCONNECT, thread.sourceName, "stopped the transmission because the connection that started it closed");
                    printf("[EzSDR] %.*s: stopped the transmission on disconnect\n", cast(int) thread.sourceName.length, thread.sourceName.ptr);
                    fflush(cstdout);
                }
            }, conn)) this.reportQueueFull();
        }
    }


    override
    JSONValue describe()
    {
        IStreamer[] list;
        foreach(e; _streamers) list ~= cast(IStreamer) cast() e;
        return JSONValue([
            "direction": JSONValue("tx"),
            "sampleType": JSONValue(elementTypeName!C),
            "streamers": describeStreamers(list),
            "commands": commandList(Cmd.START, Cmd.STOP, Cmd.SET_PARAM, Cmd.GET_PARAM, Cmd.TX_SET_SIGNAL),
        ]);
    }


  private:
    shared(ILoopTransmitter!C)[] _streamers;
    bool _singleThread = false;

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
    ulong[2] head = [1, 1];     // 信号の本数と，1 本目の長さ
    ulong[2] now = [0, 0];
    C[] sig = [C(1, 1)];
    ctrl.processMessage(Cmd.TX_SET_SIGNAL, cast(ubyte[]) head[] ~ cast(ubyte[]) sig, (scope const(ubyte)[] buf){});
    ctrl.processMessage(Cmd.START, cast(ubyte[]) now[], (scope const(ubyte)[] buf){});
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

    static ubyte[] u64s(ulong[] v...) { return (cast(ubyte[]) v).dup; }
    immutable ubyte[] startMsg = cast(immutable) u64s(0, 0);
    void delegate(scope const(ubyte)[]) none = (scope const(ubyte)[] buf){};

    ubyte[] txmsg = u64s(txsignals.length);
    foreach(e; txsignals)
        txmsg ~= u64s(e.length) ~ cast(ubyte[])e;
    assert(txmsg.length == 8 + (8 + 8) * 6);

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
            ubyte[] hdr = u64s(need);

            // 2 本だけ
            errlog.resetForTest();
            ubyte[] shortmsg = hdr.dup;
            foreach(e; [[C(0, 0)], [C(1, 1)]]) {
                size_t[] len = [e.length];
                shortmsg ~= cast(ubyte[])len;
                shortmsg ~= cast(ubyte[])e;
            }
            c.processMessage(Cmd.TX_SET_SIGNAL, shortmsg, none);
            assert(errlog.testCount(ErrType.TX_SIGNAL_REJECTED, nm, "malformed payload") == 1);

            // 最後の配列が途中で切れている
            errlog.resetForTest();
            c.processMessage(Cmd.TX_SET_SIGNAL, shortmsg[0 .. $ - 3], none);
            assert(errlog.testCount(ErrType.TX_SIGNAL_REJECTED, nm, "malformed payload") == 1);

            // 長さ * 8 が 2^64 を越えて 8 に戻る
            errlog.resetForTest();
            size_t[] wrap = [(size_t(1) << 61) + 1];
            c.processMessage(Cmd.TX_SET_SIGNAL, hdr ~ cast(ubyte[]) wrap ~ new ubyte[8], none);
            assert(errlog.testCount(ErrType.TX_SIGNAL_REJECTED, nm, "malformed payload") == 1);

            // 本数は足りるが，宣言した本数より少ない・余りがある
            ubyte[] full = u64s(need);
            C[] one = [C(1, 1)];
            foreach(k; 0 .. need) full ~= u64s(1) ~ cast(ubyte[]) one;
            // 本数がチャネル数と違えば，本数を入れた文面で断る
            foreach(n; [need - 1, need + 1]) {
                errlog.resetForTest();
                c.processMessage(Cmd.TX_SET_SIGNAL, u64s(n) ~ full[8 .. $], none);
                assert(errlog.testCount(ErrType.TX_SIGNAL_REJECTED, nm, format("TX_SET_SIGNAL: expected %s signal(s) for %s channel(s), got %s", need, need, n)) == 1);
            }
            foreach(bad; [full ~ cast(ubyte[]) [1, 2, 3]]) {
                errlog.resetForTest();
                c.processMessage(Cmd.TX_SET_SIGNAL, bad, none);
                assert(errlog.testCount(ErrType.TX_SIGNAL_REJECTED, nm, "malformed payload") == 1);
            }

            Thread.sleep(20.msecs);
            assert(pushed(c) == before);     // 何も積まれていない
            foreach(d; ds) assert(atomicLoad(d.cntSet) == 0);
        }

        rejects(ctrl, "TestTXController", devs, 6);
        rejects(single, "TestTX1T", devs1, 3);

        // 長さ 0 の信号を含む設定，設定の前の開始
        void emptyAndNoSignal(bool singleThread, string nm, size_t nsig) {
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
                ubyte[] m = u64s(nsig);
                foreach(k; 0 .. nsig) {
                    C[] sig = k == emptyIdx ? [] : [C(k, k)];
                    size_t[] len = [sig.length];
                    m ~= cast(ubyte[])len;
                    m ~= cast(ubyte[])sig;
                }
                return m;
            }
            errlog.resetForTest();
            c.processMessage(Cmd.TX_SET_SIGNAL, msg(1), none);
            assert(errlog.testCount(ErrType.TX_SIGNAL_REJECTED, nm, "signal of length 0") == 1);
            settle();
            assert(pushed(c) == 0);
            foreach(d; ds) assert(atomicLoad(d.cntSet) == 0);

            // 信号が無いままの開始は断る
            errlog.resetForTest();
            c.processMessage(Cmd.START, startMsg, none);
            settle();
            assert(errlog.testCount(ErrType.TX_SIGNAL_REJECTED, nm, "no transmit signal has been set; not starting") == ds.length);
            foreach(d; ds) { assert(d.state == "init"); assert(d.cntPerf == 0); }

            // その後，設定して開始すれば始まる
            c.processMessage(Cmd.TX_SET_SIGNAL, msg(size_t.max), none);
            c.processMessage(Cmd.START, startMsg, none);
            settle();
            foreach(d; ds) assert(d.state == "start");

            // 正常な設定のあとに長さ 0 を含む設定を送ると，断られ，前の信号が残る
            auto setBefore = ds.map!(d => atomicLoad(d.cntSet)).array;
            errlog.resetForTest();
            c.processMessage(Cmd.TX_SET_SIGNAL, msg(2), none);
            settle();
            assert(errlog.testCount(ErrType.TX_SIGNAL_REJECTED, nm, "signal of length 0") == 1);
            assert(ds.map!(d => atomicLoad(d.cntSet)).array == setBefore);
            size_t cnt;
            foreach(d; ds) foreach(ch; 0 .. d.numChannel) {
                assert(d._buffer.array[ch].length == 1 && d._buffer.array[ch][0] == C(cnt, cnt));
                ++cnt;
            }
        }
        emptyAndNoSignal(false, "TestTXNoSig", 3);
        emptyAndNoSignal(true, "TestTXNoSig1T", 3);
    }

    // 信号の設定
    ctrl.processMessage(Cmd.TX_SET_SIGNAL, txmsg, none);

    // ループ送信の開始
    ctrl.processMessage(Cmd.START, startMsg, none);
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
    ctrl.processMessage(Cmd.START, startMsg, none);
    Thread.sleep(10.msecs);
    foreach(d; devs) assert(d.state == "start");

    // ループ送信の終了
    ctrl.processMessage(Cmd.STOP, null, none);
    Thread.sleep(10.msecs);
    foreach(d; devs) assert(d.state == "stop");
    foreach(d; devs) assert(d.cntPerf > 0);

    // ループ送信が止まっている状態でループ送信停止命令を送っても無視
    ctrl.processMessage(Cmd.STOP, null, none);
    Thread.sleep(10.msecs);

    // 知らないコマンド
    {
        import errlog;
        errlog.resetForTest();
        ctrl.processMessage(0xEE, null, none);
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "TestTXController", "Unknown command 0xEE") == 1);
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
        ctrl.processMessage(Cmd.START, startMsg, none);
        // 積むのは全部か無しかなので，断るのは命令ごとに 1 回
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "TestTXController", "task queue full; command dropped") == 1);
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "TestTXController") == 1);
    }
}
