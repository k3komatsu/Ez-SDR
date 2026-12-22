module msgqueue;

import core.time;
import core.lifetime;

import std.typecons;
import std.traits;

import lock_free.rwqueue;
import std.experimental.allocator.mallocator;
import std.experimental.allocator;

import utils;
import multithread;


align(1) struct LWFp(alias fn)
{
    auto opCall(T...)(auto ref T args) const
    {
        return fn(forward!args);
    }
}

auto lwfp(alias fn)()
{
    static auto impl(T...)(auto ref T args)
    {
        return fn(forward!args);
    }

    LWFp!impl dst;
    return dst;
}

unittest
{
    int cnt;
    auto fp = lwfp!((ref int cnt, int a){ cnt += a; });
    fp(cnt, 1);
    fp(cnt, 2);
    assert(cnt == 3);
    assert(typeof(fp).sizeof == 1);
}


enum TaskKind
{
    RUN, READY, TERMINATE
}


/// 型を消した値・条件・関数の組を、固定長の領域（収まらなければ malloc）に置くタスク．
///
/// 制限：
/// $(UL
///   $(LI 中身は GC から見えない場所に置かれることがある．収まらない中身は malloc の領域に、
///        LockQueue に積んだタスクは malloc のバッファの中に置かれる．LockFreeSPSCQueue のバッファは GC のヒープにある．)
///   $(LI GC のメモリーへの参照（クラス、配列、ポインタ）を積むときは、その相手をほかの場所から生かしておくこと．
///        タスクの中の参照だけでは GC に生きていると見なされず、回収されることがある．)
///   $(LI 閉包を持つ delegate も同じ扱いで、閉包のフレームを別に生かしておくこと．)
/// )
struct TaskImpl(PtrType = void*, TaskType = bool function(PtrType, TaskKind) @nogc, size_t fieldSize = 64 - (void*).sizeof*2)
{
    import std.experimental.allocator.mallocator;
    import std.experimental.allocator;
    alias alloc = Mallocator.instance;


    @disable this(this);
    @disable void opAssign(TaskImpl);


    enum size_t ON_FIELD_TAG = 1;


    ~this()
    {
        if(this._ptr is null) return;

        if(cast(size_t) this._ptr == ON_FIELD_TAG) {
            this._task(this._dummy.ptr, TaskKind.TERMINATE);
        } else {
            this._task(this._ptr, TaskKind.TERMINATE);
        }

        this._ptr = null;
        _task = null;
    }


    static
    TaskImpl make(Value, Pred, Callable)(Value v, Pred ready, Callable fn)
    if(is(PtrType == void*) || (isShareable!Value && isShareable!Pred && isShareable!Callable))
    {
        static struct Payload {
            Value v;
            Pred ready;
            Callable fn;
        }
        static assert(is(PtrType == void*) || isShareable!Payload);
        enum bool placedOnField = Payload.sizeof <= fieldSize && Payload.alignof <= (void*).alignof;


        static bool taskImpl(PtrType ptr, TaskKind type) {
            auto payload = cast(Payload*)ptr;
            final switch(type) {
            case TaskKind.RUN:
                payload.fn(payload.v);
                return false;
            case TaskKind.READY:
                return payload.ready(payload.v);
            case TaskKind.TERMINATE:
                static if(placedOnField) {
                    Payload p = move(*payload);
                } else {
                    alloc.dispose(payload);
                }
                return false;
            }
        }


        static if(placedOnField) {
            TaskImpl dst;
            Payload* ptr = cast(Payload*)dst._dummy.ptr;
            // 書き込み先は未構築の _dummy なので、move ではなく moveEmplace（古い値のデストラクタを呼ばない）
            moveEmplace(v, ptr.v);
            moveEmplace(ready, ptr.ready);
            moveEmplace(fn, ptr.fn);
            dst._ptr = cast(PtrType)ON_FIELD_TAG;
            dst._task = &taskImpl;

            return dst;
        } else {
            // import std.meta;
            // pragma(msg, AliasSeq!(Value, Pred, Callable, file, line, Payload.sizeof, fieldSize));
            static void terminateImpl(PtrType ptr) {
                auto payload = cast(Payload*)ptr;
                alloc.dispose(payload);
            }

            static assert(Payload.alignof <= Mallocator.alignment, "Payload の境界が Mallocator.alignment を超えている");
            Payload* ptr = alloc.make!Payload();
            move(v, ptr.v);
            move(ready, ptr.ready);
            move(fn, ptr.fn);

            return TaskImpl(cast(PtrType)ptr, &taskImpl);
        }
    }


    static
    TaskImpl* new_(Value, Pred, Callable)(Value v, Pred ready, Callable fn)
    if(is(PtrType == void*) || (isShareable!Value && isShareable!Pred && isShareable!Callable))
    {
        TaskImpl instance = TaskImpl.make(move(v), move(ready), move(fn));
        TaskImpl* ptr = alloc.make!TaskImpl();
        move(instance, *ptr);
        return ptr;
    }


    static
    void dispose(TaskImpl* ptr)
    {
        alloc.dispose(ptr);
    }


    bool isReady()
    {
        assert(_ptr !is null);

        if(cast(size_t)_ptr == ON_FIELD_TAG) {
            return this._task(_dummy.ptr, TaskKind.READY);
        } else {
            return this._task(this._ptr, TaskKind.READY);
        }
    }


    void run()
    {
        assert(_ptr !is null);
        if(cast(size_t)_ptr == ON_FIELD_TAG) {
            this._task(_dummy.ptr, TaskKind.RUN);
        } else {
            this._task(_ptr, TaskKind.RUN);
        }
    }


  private:
    PtrType _ptr;
    TaskType _task;

  static if(is(PtrType == shared(void)*))
  {
    shared(void)[fieldSize] _dummy;
  }
  else
  {
    void[fieldSize] _dummy;
  }
}

alias Task = TaskImpl!(void*);
static assert(Task._dummy.offsetof % (void*).alignof == 0);
static assert(Task.sizeof == 64);
alias SharedNoGCTask = TaskImpl!(shared(void)*, bool function(shared(void)*, TaskKind) @nogc);
static assert(SharedNoGCTask._dummy.offsetof % (void*).alignof == 0);
static assert(SharedNoGCTask.sizeof == 64);

unittest
{
    static assert(TaskImpl!(void*, bool function(void*, TaskKind), 64 - (void*).sizeof * 2).sizeof == 64);

    bool ready = false;
    bool done = false;
    Task task = Task.make(1, (int) => ready, (int){ done = true; });

    assert(!task.isReady());
    ready = true;
    assert(task.isReady());
    task.run();
    assert(done);

    static assert(!isShareable!Task);
    static assert(isShareable!SharedNoGCTask);
}


// 未構築の書き込み先を破棄しない（move だと全部 0 の値のデストラクタが走って落ちる）
unittest
{
    static struct Guard
    {
        int magic = 42;
        @disable this(this);
        ~this() @nogc { assert(magic == 42); }
    }

    static int ran;
    Task task = Task.make(Guard(), function bool(ref Guard g) { return true; }, function(ref Guard g) { ++ran; });
    assert(task.isReady());
    task.run();
    assert(ran == 1);
}

// Payload の各メンバーが自分の境界に置かれる（大きさが 8 の倍数でない並びで、実際の番地を測る）
unittest
{
    static struct Fn
    {
        void* pad;
        static size_t thisAddr, vAddr;
        void opCall(ref ubyte v) @nogc { thisAddr = cast(size_t)&this; vAddr = cast(size_t)&v; }
    }

    Task task = Task.make(ubyte(1), lwfp!((ref ubyte _) => true), Fn.init);
    assert(cast(size_t)task._ptr == Task.ON_FIELD_TAG);
    task.run();
    assert(Fn.thisAddr % Fn.alignof == 0);
    assert(Fn.vAddr % ubyte.alignof == 0);
    assert(Fn.thisAddr % (void*).alignof == 0);
}

// 8 バイトより大きい境界は Mallocator の枝に回る（Mallocator.alignment（通常 16）を超える境界は static assert で拒む）
unittest
{
    static struct Wide
    {
        align(16) ubyte[16] x;
        @disable this(this);
        ~this() @nogc { ++disposed; }
        static int disposed;
    }

    static size_t addr;
    int disposedBefore;
    {
        Task task = Task.make(Wide(), function bool(ref Wide w) { return true; }, function(ref Wide w) { addr = cast(size_t)&w; });
        assert(cast(size_t)task._ptr != Task.ON_FIELD_TAG);
        task.run();
        assert(addr % 16 == 0);
        disposedBefore = Wide.disposed;
    }
    assert(Wide.disposed == disposedBefore + 1);
}


struct Disposer
{
    import core.thread;


    @disable this(this);
    @disable void opAssign(Disposer);


    static
    Disposer opCall()
    {
        Disposer inst;
        inst._list = new shared(LockQueue!(SharedNoGCTask))(1024);
        return inst;
    }


    ~this() shared
    {
        this.tryDisposeAll();
        if(&this !is Disposer.instance) {
            while(1) {
                SharedNoGCTask task;
                if(!_list.pop(task)) break;
                Disposer.instance._list.push(move(task));
            }
        }
    }


    void push(T)(T value) shared
    if(isShareable!T)
    {
        _list.push(SharedNoGCTask.make(move(value), lwfp!((ref _) => true), lwfp!((ref _){})));
    }


    void push(T, Pred)(T value, Pred ready) shared
    if(isShareable!T && isShareable!Pred && !isDelegate!Pred)
    {
        _list.push(SharedNoGCTask.make(move(value), move(ready), lwfp!((ref _){})));
    }


    void push(T, Pred, Callable)(T value, Pred ready, Callable finalize) shared
    if(isShareable!T && isShareable!Pred && isShareable!Callable)
    {
        _list.push(SharedNoGCTask.make(move(value), move(ready), move(finalize)));
    }


    bool tryDisposeFront() shared
    {
        SharedNoGCTask task;
        if(!_list.pop(task)) return false;

        if(task.isReady()) {
            task.run();
            return true;
        } else {
            _list.push(move(task));
            return false;
        }
    }


    size_t tryDisposeAll() shared
    {
        size_t cnt = 0;
        immutable len = _list.length;
        foreach(i; 0 .. len) {
            if(this.tryDisposeFront())
                ++cnt;
        }

        return cnt;
    }


    static
    shared(Disposer)* instance()
    {
        return &_instance;
    }


  private:
    shared(LockQueue!(SharedNoGCTask)) _list;
    shared static Disposer _instance;
}


shared static this()
{
    Disposer._instance._list = new shared(LockQueue!(SharedNoGCTask))(1024);
}


unittest
{
    static struct TestData
    {
        shared(int)* ptr;
        @disable this(this);
        ~this() @nogc { if(ptr) (*ptr) = (*ptr) + 1; }
    }

    shared(int)* p1 = new int;
    TestData data1 = TestData(p1);

    shared(Disposer) list = Disposer();
    list.push(move(data1));

    assert(*p1 == 0);
    assert(list.tryDisposeFront());
    assert(*p1 == 1);

    TestData data2 = TestData(p1);
    *p1 = 0;
    list.push(move(data2), function(ref TestData d) { return *(d.ptr) == 1; });
    assert(*p1 == 0);
    assert(!list.tryDisposeFront());
    assert(*p1 == 0);

    *p1 = 1;
    assert(*p1 == 1);
    assert(list.tryDisposeFront());
    assert(*p1 == 2);


    TestData data3 = TestData(p1);
    list.push(move(data3), function(ref TestData d) { return *(d.ptr) == 1; }, function(ref TestData d) { *(d.ptr) = 100; });
    assert(list.tryDisposeAll() == 0);
    *p1 = 1;
    assert(list.tryDisposeAll() == 1);
    assert(*p1 == 101);
}


struct SharedTaskList(Flag!"locked" locked = Yes.locked)
{
    import std.meta : allSatisfy;


    @disable this(this);
    @disable void opAssign(SharedTaskList);


    static
    SharedTaskList opCall(size_t size = 4096 / SharedNoGCTask.sizeof)
    {
        SharedTaskList inst;

        static if(locked)
            cast()inst._list = cast()new shared LockQueue!(SharedNoGCTask)(size);
        else
            cast()inst._list = new LockFreeSPSCQueue!(SharedNoGCTask)(size);

        return inst;
    }


    size_t length() shared const @nogc { return _list.length; }
    static if(!locked)
        size_t capacity() shared const @nogc { return _list.capacity; }
    bool empty() shared const @nogc { return _list.empty; }


    /// 積めたら true．固定長のキュー（No.locked）は満杯だと false．既存の呼び出し側は戻り値を無視してよい
    bool push(Callable, T...)(Callable func, T args) shared
    if(isShareable!Callable && allSatisfy!(isShareable, T))
    {
        static struct Packed { Callable func; T args; }
        static bool readyImpl(ref Packed) { return true; }
        static void runImpl(ref Packed impl) { impl.func(impl.args); }

        Packed value;
        move(func, value.func);
        static foreach(i, E; T)
            move(args[i], value.args[i]);

        return _list.push(SharedNoGCTask.make(move(value), lwfp!readyImpl, lwfp!runImpl));
    }


    bool processFront() shared
    {
        SharedNoGCTask task;
        if(!_list.pop(task)) return false;

        task.run();
        return true;
    }


    size_t processAll() shared
    {
        size_t cnt = 0;
        while(1) {
            if(!this.processFront())
                return cnt;

            ++cnt;
        }

        return cnt;
    }

  private:
  static if(locked)
    shared(LockQueue!(SharedNoGCTask)) _list;
  else
    shared(LockFreeSPSCQueue!(SharedNoGCTask)) _list;
}

unittest
{
    shared(SharedTaskList!(Yes.locked)) list = SharedTaskList!(Yes.locked)();

    shared(int)* p1 = new int;
    list.push((shared(int)* a){ *a = *a + 1; }, p1);
    assert(*p1 == 0);
    assert(list.processAll() == 1);
    assert(*p1 == 1);

    shared(int)* p2 = new int;
    *p2 = 3;
    list.push((shared(int)* a, shared(int)* b) { *a = *b; }, p1, p2);
    assert(*p1 == 1);
    assert(*p2 == 3);
    assert(list.processAll() == 1);
    assert(*p1 == 3);
    assert(*p2 == 3);
}

unittest
{
    shared list = SharedTaskList!(No.locked)();

    shared(int)* p1 = new int;
    list.push((shared(int)* a){ *a = *a + 1; }, p1);
    assert(*p1 == 0);
    assert(list.processAll() == 1);
    assert(*p1 == 1);

    shared(int)* p2 = new int;
    *p2 = 3;
    list.push((shared(int)* a, shared(int)* b) { *a = *b; }, p1, p2);
    assert(*p1 == 1);
    assert(*p2 == 3);
    assert(list.processAll() == 1);
    assert(*p1 == 3);
    assert(*p2 == 3);
}
