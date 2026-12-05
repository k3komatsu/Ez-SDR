module controller;

import core.thread;
import core.lifetime;

import std.stdio;
import std.complex;
import std.datetime.systime;
import std.exception;
import std.socket;
import std.json;
import std.typecons;
import std.traits;

import device;
import utils;
import multithread;
import types;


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

    void pauseDeviceThreads();
    void resumeDeviceThreads();

    /// 各デバイススレッドが，この呼び出しより前に積まれたタスクをすべて実行し終えるのを待つ．
    /// limit に達したら待つのをやめて true を返す．一時停止中のスレッドがあれば limit まで待つ．
    bool syncDeviceThreads(Duration limit);

    void processMessage(scope const(ubyte)[] msgbuf, void delegate(scope const(ubyte)[]) responseWriter);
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

    /// このスレッドがデバイスを操作しているかどうかを返します
    bool hasDevice(shared(IDevice) d) shared;

    /// このスレッドを破棄する
    void kill() shared;

    /// このスレッドの操作を一時停止する
    /// 一時停止のタスクを積めたら true（待ち行列が満杯なら false）
    bool pause() shared;

    /// このスレッドの動作を再開する
    void resume() shared;

    /// invoke で積めたタスクの数と，実行し終えたタスクの数（syncDeviceThreads が比べる）
    ulong tasksPushed() shared @nogc;
    ulong tasksDone() shared @nogc;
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
        _killSwitch = false;
        _resumeEvent.initialize(true, true);
        _taskList = SharedTaskList!(No.locked)();
        _thread = new Thread(&this.run);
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

            this.onStart();
            _state = State.RUN;

            while(!_killSwitch) {
                if(!_taskList.empty) _taskList.processAll();
                this.onRunTick();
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


    bool hasStreamer(IStreamer s) shared @nogc
    {
        foreach(e; _streamers) {
            if(e is cast(shared)s) return true;
        }

        return false;
    }


    void kill() shared
    {
        _killSwitch = true;
    }


    bool pause() shared @nogc
    {
        (cast()_resumeEvent).reset();
        return this.invoke(function(ControllerThreadImpl _this){
            _this.onPause();
            _this._state = State.PAUSE;
            (cast()_this._resumeEvent).wait();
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


    bool invoke(this T, Callable, U...)(Callable fn, auto ref U args) shared @nogc
    {
        static void impl(ref Callable fn, ref T this_, ref U args)
        {
            auto self = cast(Unqual!T) this_;
            fn(self, args);
            atomicOp!"+="((cast(ControllerThreadImpl) self)._tasksDone, 1);   // pause のタスクは fn の中で止まるので，再開まで進まない
        }

        // 積む側は TCP スレッドだけ．syncDeviceThreads はこの数を見て，それまでのタスクの完了を待つ
        immutable pushed = _taskList.push(&impl, move(fn), cast(T) this, forward!args);
        if(pushed) atomicOp!"+="(_tasksPushed, 1);
        return pushed;
    }


  private:
    Thread _thread;
    bool _killSwitch;
    Event _resumeEvent;
    shared(SharedTaskList!(No.locked)) _taskList;
    StreamerType[] _streamers;
    shared State _state;
    shared ulong _tasksPushed;
    shared ulong _tasksDone;
}


class ControllerImpl(CtrlThread : IControllerThread) : IController
{
    import std.experimental.allocator.mallocator;
    import std.experimental.allocator;

    alias ThreadType = shared(CtrlThread);

    this() {}


    void setup(string name, IStreamer[], JSONValue[string])
    {
        _name = name;
    }


    string name() const pure nothrow @safe @nogc { return _name; }


    /// デバイススレッドへ積むタスクが満杯で，invoke が false を返したときに呼ぶ
    void reportQueueFull() const @nogc nothrow
    {
        import errlog : report, ErrType;
        report(ErrType.COMMAND_REJECTED, _name, "task queue full; command dropped");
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
    void processMessage(scope const(ubyte)[] msgbuf, void delegate(scope const(ubyte)[]) responseWriter);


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
        override void onFinish() { assert(state == State.RUN); }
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
        override void processMessage(scope const(ubyte)[] msgbuf, void delegate(scope const(ubyte)[]) responseWriter) {}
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


enum PredefinedCommandIDs : ubyte
{
    PAUSE_DEV_THREAD_WITH_OPTARGS = 0b_1000_0000,
    RESUME_DEV_THREAD_WITH_OPTARGS,
}