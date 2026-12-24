module controller;

import core.thread;
import core.atomic : atomicStore;
import core.lifetime;

import std.stdio;
import std.complex;
import std.datetime.systime;
import std.exception;
import std.socket;
import std.json;
import std.typecons;
import std.traits;
import std.algorithm : canFind, min;
import std.math : isFinite;

import device;
import utils;
import multithread;
import types;
import stopflag : stop_signal_called;
import errlog : CommandMark, currentMark, setMark, retain, release, reportsFailure, report, reportf, ErrType;


/++
streamersのすべての要素が同じStreamerElementTypeを持つ場合はその型を返す
そうでない場合はnullを返す
+/
private Nullable!StreamerElementType checkStreamerElementType(IStreamer[] streamers)
{
    if(streamers.length == 0) return typeof(return).init;

    auto type = streamers[0].elementType();
    foreach(s; streamers) {
        if(s.elementType() != type)
            return typeof(return).init;
    }

    return typeof(return)(type);
}


interface IController
{
    void setup(string name, IStreamer[], JSONValue[string]);

    string name() const pure nothrow @safe @nogc;
    void spawnDeviceThreads();
    void killDeviceThreads(Duration wait = 0.msecs);

    /// すべてのデバイススレッドが FINISH になっているか
    bool allDeviceThreadsFinished();

    /// FINISH になっていないスレッドが使っている装置（重複なし）．終了の処理で，破棄してはいけない装置を決めるのに使う
    shared(IDevice)[] devicesOfUnfinishedThreads();

    void pauseDeviceThreads();
    void resumeDeviceThreads();

    /// 各デバイススレッドが，この呼び出しより前に積まれたタスクをすべて実行し終えるのを待つ．
    /// limit に達したら待つのをやめて true を返す．一時停止中のスレッドがあれば limit まで待つ．
    bool syncDeviceThreads(Duration limit);

    /// FINISH になった，または死んだデバイススレッドがあるか
    bool anyDeviceThreadFinished();

    /// 生きているデバイススレッドに，実行し終えていない作業があるか
    bool liveThreadsPending();

    /// 全デバイススレッドが起動の処理（onInit・onStart）を終えたか
    bool threadsReady();

    /// processMessage の中で待つ処理が打ち切りに使う終了の合図と，相手のソケット（無ければ -1）
    void setStopFlag(shared(bool)* stop, int peerFd = -1);

    /// stopOnDisconnect の切断：接続 conn が始めた送信のうち，止まっていないものの停止を積む（完了は待たない）
    void queueStopStartedBy(ulong conn);

    /// 接続 conn が作業を積んだスレッドに，実行し終えていない作業があるか
    bool pendingFrom(ulong conn);

    /// コントローラ宛ての命令（0x20 以上）の「積む」段．作業はデバイススレッドに積み，完了は待たない．
    /// 応答の本体があれば，先頭に本体の長さ（u64）を付けて responseWriter に書く．呼び出し側は最初の書き込みの前に完了を待つ．
    /// 本体の形の誤りは Exception を投げる
    void processMessage(uint cmd, scope const(ubyte)[] payload, scope void delegate(scope const(ubyte)[]) responseWriter);

    /// 始め直しの中の停止が失敗した START の後始末：全スレッドに停止を積む（今の印はその START のもの）．
    /// SYNC の停止の段と，失敗の後始末でも使う（SYNC の開始で持っていた受信要求は，頭から録り直すものに戻す）
    void abortStart();

    // 以下は SYNC・TIME_SYNC（v3.1 の設計 §1.2）のためのもの．TCP スレッドが呼ぶ

    Direction direction();

    /// ストリーマ（設定の並び）．状態と応答はこの順
    IStreamer[] syncStreamers();

    /// 全ストリーマが一つのスレッドで動くか（singleThread）
    bool sharesThread();

    /// ストリーマ i の状態と，送れる信号があるか（受信は常に true）．実行されていない作業が無いときに読む
    RunState streamerState(size_t i);
    bool hasSignal(size_t i);

    /// SYNC の開始：ストリーマごとの時刻で，全スレッドに開始を積む．受信は，この開始のあとに録り終えた要求を releaseSyncHold まで持つ
    void queueSyncStart(scope const(SyncStart)[] starts);

    /// SYNC の成功が確定した．持っていた受信要求を結果の列へ移してよい
    void releaseSyncHold();

    /// DESCRIBE の 1 件分（名前と型は呼び出し側が足す）．起動時に 1 回だけ呼ぶ
    JSONValue describe();
}


/// コントローラの向き（SYNC の一覧）
enum Direction { other, tx, rx }


/// SYNC の開始でストリーマ一本に渡す時刻．timed が偽なら時刻なし
struct SyncStart { bool timed; ulong atNs; }


/// ストリーマの状態（v3.1 の設計 §1.5，§2.4）．unknown は停止が失敗した
enum RunState : uint { stopped = 0, running = 1, unknown = 2 }


/// START の応答のストリーマごとの欄．action：0 何もしない，1 始めた，2 始め直した，3 失敗した．
/// timeUse：0 頼まれていない（か予約していない），1 pps，2 local，3 時刻を使わなかった
struct StartEntry { uint wasRunning, action, timeUse, reserved; }

/// STOP の応答のストリーマごとの欄．state は命令のあとの状態
struct StopEntry { uint wasRunning, state; }


/// 今の命令の応答の本体（u64 長さ，u64 n，欄[n]）を作り，欄を返す．欄はデバイススレッドが埋める（埋まる前の値は init）．
/// 命令の外（unittest）や確保の失敗では null
T[] newResponse(T)(size_t n, T init) @nogc
{
    import core.stdc.stdlib : malloc;
    auto mark = currentMark();
    if(mark is null) return null;
    immutable len = 2 * ulong.sizeof + n * T.sizeof;
    auto p = cast(ubyte*) malloc(len);
    if(p is null) return null;
    (cast(ulong*) p)[0] = len - ulong.sizeof;
    (cast(ulong*) p)[1] = n;
    auto entries = (cast(T*) (p + 2 * ulong.sizeof))[0 .. n];
    entries[] = init;
    mark.response = p;
    mark.responseLen = len;
    return entries;
}


/// ストリーマー一つを開始する（§1.5 の表）．state を更新し，応答の欄を返す．
/// timeUse は呼び出し側が渡す「予約できたときの値」．canStart が偽（送信信号が無い）なら何もしないで断る
StartEntry startStreamer(ref RunState state, bool timed, uint timeUse, bool canStart, const(char)[] source,
                         scope void delegate() @nogc start, scope void delegate() @nogc stop) @nogc
{
    StartEntry r = StartEntry(state, 0, 0, 0);
    if(state == RunState.running && !timed) return r;       // 何もしない
    if(!canStart) {
        report(ErrType.TX_SIGNAL_REJECTED, source, "no transmit signal has been set; not starting");
        r.action = 3;
        return r;
    }
    // 時刻つきは，動いているか分からなければ，先に止める
    immutable restart = state != RunState.stopped && timed;
    if(restart) {
        if(reportsFailure(stop)) {
            state = RunState.unknown;
            if(auto m = currentMark()) atomicStore(m.restartFailed, 1u);
            r.action = 3;
            return r;
        }
        state = RunState.stopped;
    }
    if(reportsFailure(start)) {
        state = reportsFailure(stop) ? RunState.unknown : RunState.stopped;
        r.action = 3;
        return r;
    }
    state = RunState.running;
    r.action = restart ? 2 : 1;
    r.timeUse = timeUse;
    return r;
}


/// ストリーマー一つを停止する．分からない状態には，もう一度停止を送る
StopEntry stopStreamer(ref RunState state, scope void delegate() @nogc stop) @nogc
{
    immutable was = state;
    if(state != RunState.stopped)
        state = reportsFailure(stop) ? RunState.unknown : RunState.stopped;
    return StopEntry(was, state);
}


/// 時刻つきの開始で時刻がどう使われるか（StartEntry.timeUse の値）．atNs は Replay 送信の「時刻 0」の判定だけに使う
uint timeUseOf(IStreamer s, ulong atNs) @nogc
{
    auto clock = cast(IClockDevice) cast() (cast(shared) s).device;
    if(clock is null) return 3;
    immutable base = (cast(shared) clock).timeBase;
    if(base == TimeBase.none || (atNs == 0 && cast(IZeroTimeIgnored) s !is null)) return 3;
    return base;
}


/// START の本体の時刻（時刻なしは 0）
ulong startAtNs(scope const(ubyte)[] payload) @nogc
{
    return payload.length == 16 ? *cast(const(ulong)*) (payload.ptr + 8) : 0;
}


/// 命令の一覧（DESCRIBE）
JSONValue commandList(Cmd[] cmds...)
{
    import std.conv : to;
    JSONValue[] r;
    foreach(c; cmds)
        r ~= JSONValue(["code": JSONValue(cast(uint) c), "name": JSONValue(c.to!string),
                        "nowait": JSONValue(noWaitApplies(c))]);
    return JSONValue(r);
}


/// NOWAIT が効く命令
bool noWaitApplies(uint cmd) @nogc nothrow pure
{
    return cmd == Cmd.START || cmd == Cmd.STOP || cmd == Cmd.TX_SET_SIGNAL || cmd == Cmd.RX_SET_ALIGN;
}


/// DESCRIBE のストリーマの一覧．params は SET_PARAM で使えるキー
JSONValue describeStreamers(IStreamer[] streamers)
{
    JSONValue[] r;
    foreach(s; streamers) {
        auto rate = cast(IChannelRate) s;
        JSONValue[] channels;
        foreach(ch; 0 .. s.numChannel) {
            immutable v = rate is null ? 0 : rate.channelRate(ch);
            auto p = cast(IParamChannel) s;
            JSONValue[] params;
            if(p !is null && p.hasParams(ch)) params = [JSONValue("freq"), JSONValue("gain")];
            channels ~= JSONValue(["rate": v > 0 ? JSONValue(v) : JSONValue(null), "params": JSONValue(params)]);
        }
        r ~= JSONValue(["name": JSONValue(s.name), "channels": JSONValue(channels)]);
    }
    return JSONValue(r);
}


/// 命令の番号（v3.1 の設計 §2.4）
enum Cmd : uint
{
    LOG_READ = 0x02,
    WAIT = 0x05,
    DESCRIBE = 0x01,
    TIME_SYNC = 0x03,
    SYNC = 0x04,
    DEV_TIME_GET = 0x10,
    START = 0x20,
    STOP = 0x21,
    SET_PARAM = 0x22,
    GET_PARAM = 0x23,
    TX_SET_SIGNAL = 0x30,
    RX_REQUEST = 0x40,
    RX_FETCH = 0x41,
    RX_SET_ALIGN = 0x42,
}


/// 作業の列のうち，後始末の停止のために空けておく数
enum size_t cleanupSlots = 2;


/// START の本体（u64 flags（bit0 ＝ 時刻つき），u64 atNs）を，デバイスへ渡すオプションの形にする．時刻なしは空
UniqueArray!ubyte parseStartArgs(scope const(ubyte)[] payload)
{
    enforce(payload.length == 16, "START: the payload must be u64 flags and u64 atNs");
    auto reader = BinaryReader(payload);
    immutable flags = reader.read!ulong;
    immutable atNs = reader.read!ulong;
    enforce(flags <= 1, "START: unknown flags");
    if(flags == 0) return typeof(return).init;

    auto q = startQuery(SyncStart(true, atNs));
    auto dst = makeUniqueArray!ubyte(q.len);
    dst.array[] = q.get;
    return move(dst);
}


/// 開始の時刻をデバイスへ渡すオプションの形．時刻なしは空
struct StartQuery
{
    ubyte[20] buf;
    size_t len;
    void put(scope const(ubyte)[] b) @nogc { buf[len .. len + b.length] = b[]; len += b.length; }
    const(ubyte)[] get() const return @nogc { return buf[0 .. len]; }
}


StartQuery startQuery(SyncStart s) @nogc
{
    import device.addinfo : putOptArg, CommandTimeInfo;

    StartQuery q;
    if(s.timed) q.putOptArg(CommandTimeInfo(s.atNs));
    return q;
}



IController newController(string type)
{
    import controller.cyclictx;
    import controller.cyclicrx;

    switch(type) {
        case "CyclicTX:ComplexFloat32":
            return new CyclicTXController!(Complex!float)();
        case "CyclicTX:ComplexFloat64":
            return new CyclicTXController!(Complex!double)();
        case "CyclicTX:ComplexInt8":
            return new CyclicTXController!(ComplexInt!byte)();
        case "CyclicTX:ComplexInt16":
            return new CyclicTXController!(ComplexInt!short)();
        case "CyclicTX":
            return new CyclicTXController!(Complex!float)();
        case "CyclicRX:ComplexFloat32":
            return new CyclicRXController!(Complex!float)();
        case "CyclicRX:ComplexFloat64":
            return new CyclicRXController!(Complex!double)();
        case "CyclicRX:ComplexInt8":
            return new CyclicRXController!(ComplexInt!byte)();
        case "CyclicRX:ComplexInt16":
            return new CyclicRXController!(ComplexInt!short)();
        case "CyclicRX":
            return new CyclicRXController!(Complex!float)();
        default:
            enforce(0, "Cannot find controller '" ~ type ~ "'.");
            return null;
    }

    // return null;
}



interface IControllerThread
{
    /// スレッドの動作状態
    enum State { RUN, PAUSE, FINISH }

    /// スレッドを返します
    Thread getThread();

    /// スレッドを実行します
    void start(bool defaultRun = true);

    /// このスレッドの動作状態を返します
    State state() shared;

    /// 終わったか．FINISH になった，または例外などでスレッドが死んだ（その場合 FINISH は書かれない）
    bool finished() shared;

    /// 起動の処理（onInit・onStart）を終えたか
    bool ready() shared;

    /// このスレッドがデバイスを操作しているかどうかを返します
    bool hasDevice(shared(IDevice) d) shared;

    /// このスレッドの streamer が属する装置（重複あり）
    shared(IDevice)[] devices() shared;

    /// このスレッドを破棄する
    void kill() shared;

    /// このスレッドの操作を一時停止する
    /// 一時停止のタスクを積めたら true（待ち行列が満杯なら false）
    bool pause() shared;

    /// このスレッドの動作を再開する
    void resume() shared;

    /// 普通の命令の作業を積めるか（後始末用の空き cleanupSlots は使わない）
    bool hasRoomForCommand() shared @nogc;

    /// invoke で積めたタスクの数と，実行し終えたタスクの数（syncDeviceThreads が比べる）
    ulong tasksPushed() shared @nogc;
    ulong tasksDone() shared @nogc;

    /// 最後に命令の作業を積んだ接続の番号（0 は無し）．接続は一つずつなので，今の接続が積んだかが分かる
    ulong pushedBy() shared @nogc;
}



/**
このクラスのsynchronizedメソッドは，runメソッドを実行しているスレッドからしか呼び出せません．
synchronizedではないsharedメソッドは他のスレッドから呼び出される可能性があります．
*/
class ControllerThreadImpl(StreamerType_ : IStreamer) : IControllerThread
{
    alias StreamerType = StreamerType_;

    import std.sumtype;
    import msgqueue;
    import core.sync.event;
    import core.atomic;


    this()
    {
        atomicStore(_killSwitch, false);
        _resumeEvent.initialize(true, true);
        _taskList = SharedTaskList!(No.locked)();
        _thread = new Thread(&this.run);
        // 終わりを待つのは app.d の期限つきの待ちだけ．daemon にしないと，終わらないスレッドを druntime が待ち続ける
        _thread.isDaemon = true;
    }


    Thread getThread() { return _thread; }


    void start(bool defaultRun = true)
    {
        if(defaultRun)
            _resumeEvent.setIfInitialized();
        else
            _resumeEvent.reset();

        _thread.start();
    }


    /// 所属するコントローラの名前（ControllerImpl.registerThread が start の前に入れる）．記録の出どころに使う
    string ctrlName;

    /// 記録の出どころ．名前が入っていなければ汎用の文字列
    const(char)[] sourceName() @nogc { return ctrlName.length ? ctrlName : "device thread"; }


    void run()
    {
        Thread.getThis.priority = Thread.PRIORITY_MAX;

        // 例外でスレッドが終わっても誰も join しないので，ここで記録簿に残してから投げ直す
        try {
          () @nogc {
            this.onInit();
            _state = State.PAUSE;

            (cast()_resumeEvent).wait();

            // kill が起こした場合は，送受信を一瞬も始めずに終わる
            if(!atomicLoad(_killSwitch)) {
                this.onStart();
                _state = State.RUN;
                atomicStore(_ready, true);

                while(!atomicLoad(_killSwitch)) {
                    if(!_taskList.empty) _taskList.processAll();
                    if(atomicLoad(_killSwitch)) break;    // 一時停止中の kill のあとで，止めた送受信を動かさない
                    this.onRunTick();
                }
            }
            this.onFinish();
            _state = State.FINISH;
          }();
        } catch(Throwable e) {   // Error も記録してから投げ直す（report は nothrow @nogc）
            import errlog : report, ErrType;
            report(ErrType.DEVICE_EXCEPTION, this.sourceName, e.msg);
            throw e;
        }
    }


    bool finished() shared { return atomicLoad(_state) == State.FINISH || !(cast()_thread).isRunning; }

    bool ready() shared { return atomicLoad(_ready); }

    State state() shared @nogc { return atomicLoad(_state); }
    State state() @nogc { return atomicLoad(_state); }


    abstract void onInit() @nogc;
    abstract void onRunTick() @nogc;
    abstract void onStart() @nogc;
    abstract void onFinish() @nogc;
    abstract void onPause() @nogc;
    abstract void onResume() @nogc;


    ReadOnlyArray!(StreamerType) streamers() @nogc { return _streamers.readOnlyArray; }
    ReadOnlyArray!(shared(StreamerType)) streamers() shared @nogc { return _streamers.readOnlyArray; }


    void registerStreamer(StreamerType s)
    {
        _streamers ~= s;
    }


    bool hasDevice(shared(IDevice) d) shared @nogc
    {
        foreach(e; _streamers) {
            assert(e !is null);
            if(e.device is d) return true;
        }

        return false;
    }


    shared(IDevice)[] devices() shared
    {
        shared(IDevice)[] r;
        foreach(e; _streamers) r ~= e.device;
        return r;
    }


    bool hasStreamer(IStreamer s) shared @nogc
    {
        foreach(e; _streamers) {
            if(e is cast(shared)s) return true;
        }

        return false;
    }


    void kill() shared
    {
        atomicStore(_killSwitch, true);
        // 起動時の待ちと pause() の待ちを起こす．起きたあとは _killSwitch を見て抜ける
        (cast()_resumeEvent).setIfInitialized();
    }


    bool pause() shared @nogc
    {
        (cast()_resumeEvent).reset();
        return this.invoke(function(ControllerThreadImpl _this){
            _this.onPause();
            _this._state = State.PAUSE;
            (cast()_this._resumeEvent).wait();
            if(atomicLoad(_this._killSwitch)) return;   // kill に起こされた．再開せず，run のループが終わらせる
            _this.onResume();
            _this._state = State.RUN;
        });
    }


    void resume() shared @nogc
    {
        (cast()_resumeEvent).setIfInitialized();
    }


    ulong tasksPushed() shared @nogc { return atomicLoad(_tasksPushed); }
    ulong tasksDone() shared @nogc { return atomicLoad(_tasksDone); }
    ulong pushedBy() shared @nogc { return atomicLoad(_pushedBy); }


    bool hasRoomForCommand() shared @nogc { return _taskList.capacity - _taskList.length > cleanupSlots; }


    bool invoke(this T, Callable, U...)(Callable fn, auto ref U args) shared @nogc
    {
        static void impl(ref Callable fn, ref T this_, ref shared(CommandMark*) smark, ref U args)
        {
            auto self = cast(Unqual!T) this_;
            auto base = cast(ControllerThreadImpl) self;
            // 作業の中の記録には，積んだ命令の印を付ける
            auto mark = cast(CommandMark*) smark;
            auto prev = setMark(mark);
            // kill のあとのタスク（開始など）は実行しない．数だけ進めて，syncDeviceThreads が止まらないようにする
            if(!atomicLoad(base._killSwitch)) fn(self, args);
            setMark(prev);
            // fn が投げたときは手放さない（スレッドが死ぬ．待つ側は anyDeviceThreadFinished で気づく）
            // 数を先に進める．印が手放されて応答が出たときには，tasksDone == tasksPushed が見える
            atomicOp!"+="(base._tasksDone, 1);   // pause のタスクは fn の中で止まるので，再開まで進まない
            release(mark);
        }

        // 積む側は TCP スレッドだけ．syncDeviceThreads はこの数を見て，それまでのタスクの完了を待つ
        auto mark = currentMark();
        retain(mark);
        immutable pushed = _taskList.push(&impl, move(fn), cast(T) this, cast(shared) mark, forward!args);
        if(pushed) {
            atomicOp!"+="(_tasksPushed, 1);
            if(mark !is null) { ++mark.pushed; atomicStore(_pushedBy, mark.conn); }
        }
        else release(mark);
        return pushed;
    }


  private:
    Thread _thread;
    shared bool _killSwitch;
    Event _resumeEvent;
    shared(SharedTaskList!(No.locked)) _taskList;
    StreamerType[] _streamers;
    shared State _state;
    shared bool _ready;
    shared ulong _tasksPushed;
    shared ulong _tasksDone;
    shared ulong _pushedBy;
}


/// FINISH になっていないスレッドの streamer が属する装置を，重複なしで集める
shared(IDevice)[] unfinishedDevices(T)(T[] threads)
{
    shared(IDevice)[] devs;
    foreach(t; threads) {
        if(t.finished) continue;
        foreach(d; t.devices()) {
            bool dup = false;
            foreach(e; devs) if(e is d) dup = true;
            if(!dup) devs ~= d;
        }
    }
    return devs;
}


/// すべてのコントローラの，FINISH になっていないスレッドが使っている装置（重複なし）
shared(IDevice)[] collectUnfinishedDevices(IController[] ctrls)
{
    shared(IDevice)[] devs;
    foreach(c; ctrls)
        foreach(d; c.devicesOfUnfinishedThreads())
            if(!devs.canFind!(e => e is d)) devs ~= d;
    return devs;
}


/// 終了の処理．すべてのコントローラを先に kill し，一つの期限までまとめて FINISH を待つ．
/// 期限までに終わらなかったスレッドが使っている装置（破棄してはいけないもの）を返す
shared(IDevice)[] shutdownControllers(IController[] ctrls, Duration limit)
{
    foreach(c; ctrls) c.killDeviceThreads(0.msecs);

    immutable deadline = MonoTime.currTime + limit;
    while(MonoTime.currTime < deadline) {
        bool all = true;
        foreach(c; ctrls) if(!c.allDeviceThreadsFinished()) all = false;
        if(all) break;
        Thread.sleep(10.msecs);
    }
    return collectUnfinishedDevices(ctrls);
}


class ControllerImpl(CtrlThread : IControllerThread) : IController
{
    protected shared(bool)* _stopFlag = &stop_signal_called;
    protected int _peerFd = -1;

    import std.experimental.allocator.mallocator;
    import std.experimental.allocator;

    alias ThreadType = shared(CtrlThread);

    this() {}


    void setup(string name, IStreamer[] streamers, JSONValue[string])
    {
        _name = name;
        _paramStreamers = streamers.dup;
    }


    /// SET_PARAM（u64 channel, 文字列 key, f64 value → f64 actual）と GET_PARAM（u64 channel, 文字列 key → f64 value）（§1.3）．
    /// 作業の列は通さず，このスレッドから呼ぶ（積んだ作業は呼び出し側が先に待つ）．channel はストリーマーの順の通し番号
    protected void paramCommand(uint cmd, scope const(ubyte)[] payload, scope void delegate(scope const(ubyte)[]) writer)
    {
        immutable set = cmd == Cmd.SET_PARAM;
        auto reader = BinaryReader(payload);
        immutable channel = reader.tryDeserialize!ulong;
        auto key = reader.tryDeserializeArray!char;
        enforce(!channel.isNull && !key.isNull && reader.length == (set ? double.sizeof : 0), "Malformed payload");
        immutable value = set ? reader.read!double : 0;
        const(char)* verb = set ? "SET_PARAM" : "GET_PARAM";

        immutable freq = key.get == "freq";
        if(!freq && key.get != "gain") {
            reportf(ErrType.COMMAND_REJECTED, _name, "%s: unknown key '%.*s' (\"freq\" or \"gain\")", verb, cast(int) min(key.get.length, 256), key.get.ptr);
            return;
        }
        if(!isFinite(value)) {
            reportf(ErrType.COMMAND_REJECTED, _name, "SET_PARAM: the value must be a finite number");
            return;
        }

        size_t local = channel.get;
        foreach(s; _paramStreamers) {
            if(local >= s.numChannel) { local -= s.numChannel; continue; }

            auto p = cast(IParamChannel) s;
            if(p is null || !p.hasParams(local)) {
                reportf(ErrType.COMMAND_REJECTED, _name, "%s: channel %llu has no settable parameters", verb, cast(ulong) channel.get);
                return;
            }
            double actual;
            if(set ? p.setChannelParam(local, freq, value, actual) : p.getChannelParam(local, freq, actual)) {
                ulong[2] r = [double.sizeof, *cast(ulong*) &actual];
                writer(cast(ubyte[]) r[]);
            }
            return;
        }
        reportf(ErrType.COMMAND_REJECTED, _name, "%s: channel %llu is out of range", verb, cast(ulong) channel.get);
    }


    string name() const pure nothrow @safe @nogc { return _name; }


    /// デバイススレッドへ積むタスクが満杯で，invoke が false を返したときに呼ぶ
    void reportQueueFull() const @nogc nothrow
    {
        import errlog : report, ErrType;
        report(ErrType.COMMAND_REJECTED, _name, "task queue full; command dropped");
    }


    /// 全スレッドの列に普通の命令を積めるか．積むのは全部か無しかなので，積む前に確かめる
    /// （積む側は TCP スレッドだけなので，確かめてから積むまでに空きは減らない）
    bool roomForCommand()
    {
        foreach(t; _threads)
            if(!t.hasRoomForCommand) {
                this.reportQueueFull();
                return false;
            }
        return true;
    }


    void setStopFlag(shared(bool)* stop, int peerFd = -1) { _stopFlag = stop; _peerFd = peerFd; }
    void queueStopStartedBy(ulong conn) {}


    bool pendingFrom(ulong conn)
    {
        foreach(t; _threads)
            if(t.pushedBy == conn && !t.finished && t.tasksDone != t.tasksPushed) return true;
        return false;
    }


    void abortStart() {}


    Direction direction() { return Direction.other; }
    IStreamer[] syncStreamers() { return _paramStreamers; }
    bool sharesThread() { return false; }
    RunState streamerState(size_t i) { return RunState.stopped; }
    bool hasSignal(size_t i) { return true; }
    void queueSyncStart(scope const(SyncStart)[] starts) {}
    void releaseSyncHold() {}


    JSONValue describe() { return JSONValue(["commands": JSONValue(cast(JSONValue[]) [])]); }


    bool anyDeviceThreadFinished()
    {
        foreach(t; _threads)
            if(t.finished) return true;
        return false;
    }


    bool liveThreadsPending()
    {
        foreach(t; _threads)
            if(!t.finished && t.tasksDone != t.tasksPushed) return true;
        return false;
    }


    bool threadsReady()
    {
        foreach(t; _threads)
            if(!t.ready) return false;
        return true;
    }


    void registerThread(CtrlThread thread)
    {
        static if(is(typeof(thread.ctrlName = _name)))
            thread.ctrlName = _name;
        _threads ~= cast(shared)thread;
    }


    ReadOnlyArray!(shared(CtrlThread)) threadList()
    {
        return _threads.readOnlyArray();
    }


    abstract
    void spawnDeviceThreads();


    void killDeviceThreads(Duration wait = 0.msecs)
    {
        foreach(t; _threads) t.kill();
        if(wait != 0.msecs) {
            foreach(i, t; _threads) {
                auto startTime = Clock.currTime;
                writef("[%s] Waiting for device thread %s to finish...", _name, i);

                size_t cnt = 0;
                while(t.state != IControllerThread.State.FINISH && Clock.currTime < startTime + wait) {
                    Thread.sleep(10.msecs);
                    ++cnt;
                    if(cnt % 100 == 0)
                        writef(".");
                }

                writefln(" done.");
            }
        }
    }


    bool allDeviceThreadsFinished()
    {
        foreach(t; _threads)
            if(!t.finished) return false;
        return true;
    }


    shared(IDevice)[] devicesOfUnfinishedThreads()
    {
        return unfinishedDevices(_threads);
    }


    void pauseDeviceThreads()
    {
        foreach(t; _threads)
            if(!t.pause()) this.reportQueueFull();
    }


    void resumeDeviceThreads()
    {
        foreach(t; _threads) t.resume();
    }


    abstract
    void processMessage(uint cmd, scope const(ubyte)[] payload, scope void delegate(scope const(ubyte)[]) responseWriter);


    bool syncDeviceThreads(Duration limit)
    {
        immutable n = _threads.length;
        if(n == 0) return false;

        immutable deadline = MonoTime.currTime + limit;

        // 前提：積む側は TCP スレッドだけで，この関数は TCP スレッドの中で呼ばれる．待っている間は
        // 誰も積まないので tasksPushed は動かず，tasksDone == tasksPushed なら，この呼び出しより前のタスクはすべて終わっている．
        // 不等号ではなく等号で比べるので，カウンタが一周しても正しい．割り当ては無い．
        // 終了したスレッドに積まれたまま実行されないタスクがあれば，いつまでも等しくならず，上限で戻る
        bool allDone()
        {
            foreach(t; _threads)
                if(t.tasksDone != t.tasksPushed) return false;
            return true;
        }

        while(!allDone()) {
            // 期限の判定の直後に全部終わっていたら成功
            if(MonoTime.currTime >= deadline) return !allDone();
            Thread.sleep(500.usecs);
        }
        return false;
    }


    void applyToDeviceSync(shared(IDevice) dev, scope void delegate() dg)
    {
        alias alloc = Mallocator.instance;
        bool[] stopList = alloc.makeArray!bool(_threads.length);
        scope(exit) alloc.dispose(stopList);

        // 関連するすべてのDeviceThreadを一度止める
        foreach(i; 0 .. _threads.length) {
            // 止めたスレッドをマーキングする
            stopList[i] = _threads[i].hasDevice(dev);
            if(stopList[i])
                _threads[i].pause();
        }
        scope(exit) {
            // 止めたスレッドを実行し直す
            foreach(i; 0 .. _threads.length) {
                if(stopList[i])
                    _threads[i].resume();
            }
        }

        // すべてのスレッドが停止するまで待つ
        foreach(i, t; _threads)
            if(stopList[i])
                while(t.state != IControllerThread.State.PAUSE) { Thread.yield(); }

        // 処理を呼び出す
        dg();
    }


  private:
    string _name;
    IStreamer[] _paramStreamers;
    shared(CtrlThread)[] _threads;
}

unittest
{
    import std.stdio;
    import std.algorithm : map;
    import std.array : array;

    class TestDevice : IDevice {
        void construct() {}
        void destruct() {}
        void setup(string, JSONValue[string]){}
        string nameImpl() shared const @nogc { return "TestDevice"; }
        IStreamer makeStreamer(string[] args) shared { return null; }
        void setParam(const(char)[] key, const(char)[] value, scope const(ubyte)[] optArgs) shared @nogc {}
        UniqueArray!char getParam(const(char)[] key, scope const(ubyte)[] optArgs) shared @nogc { return typeof(return).init; }
        void query(scope const(ubyte)[] optArgs, scope void delegate(scope const(ubyte)[]) writer) shared @nogc {}
    }

    class TestStreamer : IStreamer
    {
        this(shared(TestDevice) d, string s = "init") { dev = d; state = s; }

        shared(TestDevice) dev;
        string state;

        string nameImpl() shared @nogc const { return "TestStreamer"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        shared(IDevice) device() shared @nogc { return dev; }
    }

    class TestThread : ControllerThreadImpl!IStreamer
    {
        size_t count;
        this() { super(); }
        override void onInit() {}
        override void onRunTick() { count = count + 1; }
        override void onStart() { assert(state == State.PAUSE); }
        override void onFinish() { assert(state != State.FINISH); }
        override void onPause() { assert(state == State.RUN); }
        override void onResume() { assert(state == State.PAUSE); }

        size_t countCallSync;
        void callSync() @nogc { countCallSync = countCallSync + 1; }
    }

    class TestController : ControllerImpl!TestThread
    {
        IStreamer[] streamers;

        this() { super(); }
        override void setup(string name, IStreamer[] streamers, JSONValue[string] config) { super.setup(name, streamers, config); this.streamers = streamers; }
        override void spawnDeviceThreads() {
            foreach(s; streamers) {
                auto thread = new TestThread();
                thread.registerStreamer(s);
                this.registerThread(thread);
                thread.start(s !is null ? true : false);
            }
        }
        override void processMessage(uint cmd, scope const(ubyte)[] payload, scope void delegate(scope const(ubyte)[]) responseWriter) {}
    }

    // 別スレッドの処理を待つ．固定の 1 ms では，負荷が高いと間に合わずに落ちることがあった
    static bool waitUntil(scope bool delegate() cond)
    {
        immutable deadline = MonoTime.currTime + 10.seconds;
        while(!cond()) {
            if(MonoTime.currTime > deadline) return false;
            Thread.sleep(100.usecs);
        }
        return true;
    }

    shared dev = cast(shared) new TestDevice();
    auto ctrl = new TestController();
    auto testStreamer = new TestStreamer(dev);
    ctrl.setup("TestController", [testStreamer, new TestStreamer(null)], null);
    ctrl.spawnDeviceThreads();
    scope(exit) ctrl.killDeviceThreads();

    assert(ctrl.threadList.length == 2);
    assert(ctrl.threadList[0].hasDevice(dev));
    assert(!ctrl.threadList[1].hasDevice(dev));
    assert(waitUntil(() => ctrl.threadList[0].state == IControllerThread.State.RUN && ctrl.threadList[1].state == IControllerThread.State.RUN));
    ctrl.pauseDeviceThreads();
    assert(waitUntil(() => ctrl.threadList[0].state == IControllerThread.State.PAUSE && ctrl.threadList[1].state == IControllerThread.State.PAUSE));
    ctrl.resumeDeviceThreads();
    assert(waitUntil(() => ctrl.threadList[0].state == IControllerThread.State.RUN && ctrl.threadList[1].state == IControllerThread.State.RUN));

    bool executed = false;
    ctrl.applyToDeviceSync(dev, (){
        assert(ctrl.threadList[0].state == IControllerThread.State.PAUSE);
        assert(ctrl.threadList[1].state == IControllerThread.State.RUN);
        executed = true;
    });
    assert(executed);
    assert(waitUntil(() => ctrl.threadList[0].state == IControllerThread.State.RUN));

    executed = false;
    auto thread0 = ctrl.threadList[0];
    thread0.invoke(cast(shared)delegate(TestThread thread0){
        assert(thread0.state == IControllerThread.State.RUN);
        executed = true;
    });
    assert(waitUntil(() => executed));

    assert(thread0.countCallSync == 0);
    thread0.invoke(function(TestThread t) @nogc {
        // callSyncはsharedメソッドではないため，
        // 他のスレッドから呼び出せないのでinvokeの中で呼び出す
        t.callSync();
    });
    assert(waitUntil(() => thread0.countCallSync == 1));

    thread0.invoke(function(TestThread t, size_t num) @nogc {
        foreach(i; 0 .. num)
            t.callSync();
    }, 10);
    assert(waitUntil(() => thread0.countCallSync == 11));

    // syncDeviceThreads: 遅いタスクの完了を待つ／上限で戻る／一時停止中でも上限で戻る
    {
        assert(!ctrl.syncDeviceThreads(2.seconds));
        thread0.invoke(function(TestThread t) @nogc { Thread.sleep(300.msecs); });
        auto t0 = MonoTime.currTime;
        assert(!ctrl.syncDeviceThreads(5.seconds));
        assert(MonoTime.currTime - t0 >= 250.msecs);

        thread0.invoke(function(TestThread t) @nogc { Thread.sleep(300.msecs); });
        assert(ctrl.syncDeviceThreads(50.msecs));          // 時間切れ．遅いタスクはまだ実行中
        assert(!ctrl.syncDeviceThreads(5.seconds));        // 次の同期は，その遅いタスクの完了を待って成功する

        ctrl.pauseDeviceThreads();
        {
            scope(exit) ctrl.resumeDeviceThreads();
            t0 = MonoTime.currTime;
            assert(ctrl.syncDeviceThreads(100.msecs));
            assert(MonoTime.currTime - t0 >= 100.msecs);
            assert(MonoTime.currTime - t0 < 2.seconds);
        }
        assert(!ctrl.syncDeviceThreads(5.seconds));        // 再開すれば，止まっていた分も終わる

        // 同期はキューを使わない：一時停止中に何度同期しても長さは変わらず，積める数は同期なしと同じ（cap 個）．
        // 再開後は，積めた分がすべて実行される．
        {
            import msgqueue : SharedNoGCTask;
            import core.atomic : atomicOp, atomicLoad;
            enum cap = 4096 / SharedNoGCTask.sizeof;
            shared size_t counter;
            auto inc = function(TestThread t, shared(size_t)* c) @nogc { atomicOp!"+="(*c, 1); };

            ctrl.pauseDeviceThreads();
            scope(exit) ctrl.resumeDeviceThreads();    // 失敗しても止めたままにしない
            while(thread0.state != IControllerThread.State.PAUSE) Thread.yield();
            assert(thread0._taskList.length == 0);
            foreach(i; 0 .. 3) assert(ctrl.syncDeviceThreads(10.msecs));
            assert(thread0._taskList.length == 0);

            size_t fitted = 0;
            while(thread0.invoke(inc, &counter)) {
                ++fitted;
                if(fitted % 16 == 0) assert(ctrl.syncDeviceThreads(1.msecs));   // 積む途中の同期も枠を取らない
                assert(fitted <= cap);
            }
            assert(fitted == cap);
            assert(thread0._taskList.length == cap);
            assert(ctrl.syncDeviceThreads(10.msecs));
            assert(thread0._taskList.length == cap);
            assert(!thread0.invoke(inc, &counter));

            ctrl.resumeDeviceThreads();
            assert(!ctrl.syncDeviceThreads(5.seconds));         // 積めた分がすべて実行された
            assert(atomicLoad(counter) == cap);
        }
    }

    ctrl.killDeviceThreads();
    assert(waitUntil(() => ctrl.threadList[0].state == IControllerThread.State.FINISH && ctrl.threadList[1].state == IControllerThread.State.FINISH));

    // 終了したスレッドに積んだタスクは実行されない：同期は止まらず，上限で戻る（reached）
    {
        assert(thread0.invoke(function(TestThread t) @nogc {}));
        auto t0 = MonoTime.currTime;
        assert(ctrl.syncDeviceThreads(100.msecs));
        assert(MonoTime.currTime - t0 >= 100.msecs);
        assert(MonoTime.currTime - t0 < 2.seconds);
    }
}


// kill：一時停止中・起動前の kill のあとは，onStart・onResume・onRunTick・後ろのタスクのどれも動かない．
// 終了の処理は先にすべて kill してから待つ．終わらないスレッドの装置を集める（#22）
unittest
{
    import core.atomic;
    import core.sync.event;

    class KDevice : IDevice {
        void construct() {}
        void destruct() {}
        void setup(string, JSONValue[string]){}
        string nameImpl() shared const @nogc { return "KDevice"; }
        IStreamer makeStreamer(string[] args) shared { return null; }
        void setParam(const(char)[] key, const(char)[] value, scope const(ubyte)[] optArgs) shared @nogc {}
        UniqueArray!char getParam(const(char)[] key, scope const(ubyte)[] optArgs) shared @nogc { return typeof(return).init; }
        void query(scope const(ubyte)[] optArgs, scope void delegate(scope const(ubyte)[]) writer) shared @nogc {}
    }

    class KStreamer : IStreamer {
        shared(KDevice) dev;
        this(shared(KDevice) d) { dev = d; }
        string nameImpl() shared @nogc const { return "KStreamer"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        shared(IDevice) device() shared @nogc { return dev; }
    }

    // mode 0: 普通．1: onRunTick に入ったら hold が false になるまで戻らない．3: onRunTick で例外を投げて死ぬ．2: onFinish が，全員の onFinish が始まるまで戻らない
    class KThread : ControllerThreadImpl!IStreamer {
        shared size_t nStart, nResume, nFinish, nTick, nTask;
        shared bool hold, inTick;
        int mode;
        shared(size_t)* finishing;      // mode 2：onFinish に入った数（全コントローラで共有）
        size_t finishTarget;
        override void onInit() {}
        override void onRunTick() {
            atomicOp!"+="(nTick, 1);
            if(mode == 3) throw new Exception("boom in tick");
            if(mode == 1) {
                atomicStore(inTick, true);
                while(atomicLoad(hold)) Thread.sleep(1.msecs);
            }
        }
        override void onStart() { atomicOp!"+="(nStart, 1); }
        override void onFinish() {
            atomicOp!"+="(nFinish, 1);
            if(mode == 2) {
                atomicOp!"+="(*finishing, 1);
                // 順番に kill して待つ実装なら，ここで止まったまま期限（試験側の limit）に当たる
                immutable deadline = MonoTime.currTime + 20.seconds;
                while(atomicLoad(*finishing) < finishTarget && MonoTime.currTime < deadline) Thread.sleep(1.msecs);
            }
        }
        override void onPause() {}
        override void onResume() { atomicOp!"+="(nResume, 1); }
    }

    class KController : ControllerImpl!KThread {
        IStreamer[] streamers;
        int mode;
        shared(size_t)* finishing;
        size_t finishTarget;
        override void setup(string name, IStreamer[] s, JSONValue[string] config) { super.setup(name, s, config); streamers = s; }
        override void spawnDeviceThreads() {
            foreach(i, s; streamers) {
                auto t = new KThread();
                t.registerStreamer(s);
                t.mode = ((mode == 1 || mode == 3) && i != 0) ? 0 : mode;
                if(t.mode == 1) atomicStore(t.hold, true);
                t.finishing = finishing;
                t.finishTarget = finishTarget;
                this.registerThread(t);
                t.start(true);
            }
        }
        override void processMessage(uint cmd, scope const(ubyte)[] payload, scope void delegate(scope const(ubyte)[]) responseWriter) {}
    }

    static bool waitUntil(scope bool delegate() cond)
    {
        immutable deadline = MonoTime.currTime + 20.seconds;
        while(!cond()) {
            if(MonoTime.currTime > deadline) return false;
            Thread.sleep(100.usecs);
        }
        return true;
    }

    shared devA = cast(shared) new KDevice();
    shared devB = cast(shared) new KDevice();

    // 一時停止中に，後ろに開始のタスクを積んで kill：onResume・onRunTick・後ろのタスクは動かない
    {
        auto ctrl = new KController();
        ctrl.setup("K1", [new KStreamer(devA)], null);
        ctrl.spawnDeviceThreads();
        auto t = ctrl.threadList[0];
        assert(waitUntil(() => atomicLoad(t.nStart) == 1 && atomicLoad(t.nTick) > 0));   // state の初期値は RUN なので，onStart を通ったかで見る
        ctrl.pauseDeviceThreads();
        assert(waitUntil(() => t.state == IControllerThread.State.PAUSE));
        immutable ticks = atomicLoad(t.nTick);
        assert(t.invoke(function(KThread k) @nogc { atomicOp!"+="(k.nTask, 1); }));
        ctrl.killDeviceThreads();
        assert(waitUntil(() => ctrl.allDeviceThreadsFinished()));
        assert(atomicLoad(t.nResume) == 0);
        assert(atomicLoad(t.nTask) == 0);
        assert(atomicLoad(t.nTick) == ticks);
        assert(atomicLoad(t.nFinish) == 1);
        assert(t.tasksDone == t.tasksPushed);
    }

    // 起動時に止めた状態（start(false)）で，後ろにタスクを積んで kill：onStart・onRunTick・タスクは動かない
    {
        auto t = new KThread();
        t.registerStreamer(new KStreamer(devA));
        t.start(false);
        assert(waitUntil(() => t.state == IControllerThread.State.PAUSE));
        assert((cast(shared) t).invoke(function(KThread k) @nogc { atomicOp!"+="(k.nTask, 1); }));
        (cast(shared) t).kill();
        assert(waitUntil(() => t.state == IControllerThread.State.FINISH));
        assert(atomicLoad(t.nStart) == 0 && atomicLoad(t.nTick) == 0 && atomicLoad(t.nTask) == 0);
        assert(atomicLoad(t.nFinish) == 1);
    }

    // shutdownControllers は先にすべて kill する：各スレッドの onFinish は，全員の onFinish が始まるまで戻らない
    {
        shared size_t finishing;
        auto c1 = new KController(), c2 = new KController();
        foreach(c; [c1, c2]) { c.mode = 2; c.finishing = &finishing; c.finishTarget = 2; }
        c1.setup("K2a", [new KStreamer(devA)], null);
        c2.setup("K2b", [new KStreamer(devB)], null);
        c1.spawnDeviceThreads(); c2.spawnDeviceThreads();
        assert(waitUntil(() => atomicLoad(c1.threadList[0].nTick) > 0 && atomicLoad(c2.threadList[0].nTick) > 0));
        auto left = shutdownControllers([cast(IController) c1, c2], 15.seconds);
        assert(left.length == 0);
        assert(atomicLoad(finishing) == 2);
    }

    // 例外で死んだスレッド（FINISH は書かれない）は終わったものとして扱い，待ち切らず，その装置も残さない
    {
        auto ctrl = new KController();
        ctrl.mode = 3;
        ctrl.setup("K4", [new KStreamer(devA), new KStreamer(devB)], null);
        ctrl.spawnDeviceThreads();
        assert(waitUntil(() => !(cast() ctrl.threadList[0]).getThread.isRunning));
        assert(ctrl.threadList[0].state != IControllerThread.State.FINISH);
        auto left = shutdownControllers([cast(IController) ctrl], 20.seconds);   // 死んだスレッドを待つなら，ここで 20 秒かかる
        assert(left.length == 0);
    }

    // 終わらないスレッドの装置だけを集める（装置は重複しない）
    {
        auto ctrl = new KController();
        ctrl.mode = 1;          // 先頭のスレッドは onRunTick から戻らない
        ctrl.setup("K3", [new KStreamer(devA), new KStreamer(devB), new KStreamer(devA)], null);
        ctrl.spawnDeviceThreads();
        assert(waitUntil(() => atomicLoad(ctrl.threadList[0].inTick) && atomicLoad(ctrl.threadList[2].nTick) > 0));
        auto left = shutdownControllers([cast(IController) ctrl], 3.seconds);    // 先頭は戻らないので，期限まで待つ
        assert(left.length == 1 && left[0] is devA);     // devB のスレッドは，期限の間に終わっている
        assert(waitUntil(() => ctrl.threadList[1].state == IControllerThread.State.FINISH && ctrl.threadList[2].state == IControllerThread.State.FINISH));
        assert(!ctrl.allDeviceThreadsFinished());
        atomicStore(ctrl.threadList[0].hold, false);
        assert(waitUntil(() => ctrl.allDeviceThreadsFinished()));
        assert(collectUnfinishedDevices([cast(IController) ctrl]).length == 0);
    }
}


unittest // 例外でデバイススレッドが終わるとき，記録簿に DEVICE_EXCEPTION が入り，例外は投げ直される（#15）
{
    import errlog;
    static __gshared Exception boom;
    boom = new Exception("boom in tick");

    class DyingThread : ControllerThreadImpl!IStreamer
    {
        override void onInit() @nogc {}
        override void onRunTick() @nogc { throw boom; }
        override void onStart() @nogc {}
        override void onFinish() @nogc {}
        override void onPause() @nogc {}
        override void onResume() @nogc {}
    }

    errlog.resetForTest();
    auto t = new DyingThread();
    t.ctrlName = "DyingCtrl";
    t.start(true);
    auto thrown = t.getThread.join(false);
    assert(thrown is boom);
    assert(errlog.testCount(ErrType.DEVICE_EXCEPTION, "DyingCtrl", "boom in tick") == 1);

    // Error（Exception でないもの）も記録して投げ直す
    static __gshared Throwable boomErr;
    boomErr = new Error("error in tick");
    class DyingErrThread : DyingThread
    {
        override void onRunTick() @nogc { throw boomErr; }
    }
    errlog.resetForTest();
    auto t2 = new DyingErrThread();
    t2.ctrlName = "DyingErrCtrl";
    t2.start(true);
    assert(t2.getThread.join(false) is boomErr);
    assert(errlog.testCount(ErrType.DEVICE_EXCEPTION, "DyingErrCtrl", "error in tick") == 1);
}
