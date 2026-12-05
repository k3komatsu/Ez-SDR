module controller.cyclicrx;

import core.atomic;
import core.sync.event;
import core.lifetime;
import core.time : Duration, MonoTime, msecs, seconds;

import std.algorithm : min;
import std.exception;
import std.experimental.allocator;
import std.format;
import std.json;

import controller;
import device;
import multithread;
import utils;
import types;
import errlog;
import stopflag : stop_signal_called;
import settingfile : ConfigError;


// 完了の待ち行列の長さ．受信結果の取得の最小数はこれを超えられない
enum size_t maxResultQueueLength = 1024;

// alignSize の上限．Replay の受信の格子の計算（alignSize × 間引き比）が桁あふれしないための値（#21）
enum ulong maxAlignSize = 1UL << 32;

// singleReceive 1 回に渡す長さの上限（サンプル）．枠が長くても 1 回の呼び出しを短くして，_progress が進むようにする（#16）
// shortcut: USRP の最低レート（約 60 kS/s）でも 1 回の呼び出しは 20 秒未満．これより低いレートの装置を足すときは見直す
enum size_t maxReceiveChunk = 1 << 20;

// 受け付けて，まだ取り出されていない受信要求のバッファーの合計（プロセス全体）の上限．設定 JSON の "maxReceiveBytes" で変える
__gshared size_t rxMemoryLimit;

// 受信結果の取得が，結果の足りないデバイススレッドにサンプルが 1 つも届かないまま待つ上限（#16）．固定の 60 秒で，unittest だけが縮める
__gshared Duration rxStallLimit = 60.seconds;

// 上の合計．TCP スレッドだけが触る
private __gshared size_t rxPendingBytes_;

// 捨てた要求の手放し（dropOwed）を，型によらず呼ぶための口（#16）
private interface IRxDropper
{
    void dropOwed();
}

// 動いている CyclicRX のコントローラ．spawnDeviceThreads で入れ，killDeviceThreads で外す（どちらも起動と終了のときで，TCP スレッドとは重ならない）．
// 上限は全コントローラで共有なので，上限の検査の前に，ほかのコントローラの捨てた分も手放す．
private __gshared IRxDropper[] rxControllers_;

shared static this()
{
    rxMemoryLimit = defaultRxMemoryLimit();
}


// 物理メモリーの半分．コンテナの cgroup の制限は見ない．読めなければ 4 GiB
size_t defaultRxMemoryLimit()
{
    import core.sys.posix.unistd : sysconf, _SC_PHYS_PAGES, _SC_PAGESIZE;
    immutable pages = sysconf(_SC_PHYS_PAGES);
    immutable pageSize = sysconf(_SC_PAGESIZE);
    if(pages <= 0 || pageSize <= 0) return 4UL << 30;
    return cast(size_t)(cast(ulong) pages * cast(ulong) pageSize / 2);
}


// 設定 JSON のトップレベルの "maxReceiveBytes"（バイト）を読む．省略したときは既定値
size_t parseMaxReceiveBytes(JSONValue[string] settings)
{
    enum msg = "maxReceiveBytes: must be a positive integer number of bytes (for example 8589934592 or 8e9)";
    auto p = "maxReceiveBytes" in settings;
    if(p is null) return defaultRxMemoryLimit();

    switch(p.type) {
    case JSONType.integer:
        enforce!ConfigError(p.integer > 0, msg);
        return cast(size_t) p.integer;
    case JSONType.uinteger:
        return cast(size_t) p.uinteger;
    case JSONType.float_:
        import std.math : floor;
        immutable v = p.floating;
        enforce!ConfigError(v > 0 && v == floor(v) && v < 18446744073709551616.0, msg);   // NaN，無限大，小数，size_t を超える値を断る
        return cast(size_t) v;
    default:
        throw new ConfigError(msg);
    }
}


class CyclicRXControllerThread(C) : ControllerThreadImpl!(IContinuousReceiver!C)
{
    import std.experimental.allocator.mallocator;
    alias alloc = Mallocator.instance;
    alias dbg = debugMsg!"CyclicRXControllerThread";


    this(size_t alignSize, bool initStreaming = true)
    {
        super();
        _alignSize = alignSize;
        _wantAlign = alignSize;
        _isStreaming = initStreaming;
        _requestWaitQueue = new LockFreeSPSCQueue!(ReceiveRequest)(maxResultQueueLength);
        _requestDoneQueue = new LockFreeSPSCQueue!(ReceiveRequest)(maxResultQueueLength);
    }


    override
    void onInit()
    {
        // 装置に録る受信器は枠を使わない（確保すると alignSize が大きいとき無駄に大きい）．onRunTick は _capture があれば枠に触れず戻る
        if(_capture is null)
            _receiveBuffers = alloc.makeMultidimensionalArray!C((cast(shared) this)._numTotalStream, _alignSize);
        _receiveDoneSamples = alloc.makeArray!size_t((cast(shared) this)._numTotalStream);
        _receiveDoneSamples[] = 0;
    }


    override
    void onFinish()
    {
        // onStart の前に kill された場合は，受信を始めていないので止めない
        // 一時停止中は onPause が止めている（kill で起きた場合に，もう一度止めない）
        if(_isStreaming && _started && state != State.PAUSE) {
            foreach(StreamerType d; this.streamers)
                d.stopContinuousReceive(null);
        }

        alloc.disposeMultidimensionalArray(_receiveBuffers);
        _receiveBuffers = null;
        alloc.dispose(_receiveDoneSamples);
        _receiveDoneSamples = null;
    }


    override
    void onStart()
    {
        this._startWithQuery(null);
    }


    // 枠の切れ目か開始の時だけ呼ぶ．位置は受信開始からのサンプル数で数え，新しい格子の点（t0 + k×a）まで捨て読みする
    private void _switchAlign(size_t a) @nogc
    {
        alloc.disposeMultidimensionalArray(_receiveBuffers);
        _receiveBuffers = alloc.makeMultidimensionalArray!C((cast(shared) this)._numTotalStream, a);
        _alignSize = a;
        immutable r = cast(size_t)(_blockPos % a);
        _receiveDoneSamples[] = r;
        _blockPos -= r;
        _filler = r != 0;
    }


    private void _startWithQuery(scope const(ubyte)[] query) @nogc
    {
        _started = true;
        _blockPos = 0;
        _justStarted = true;    // 格子の切り替えは，最初の読みの前に onRunTick で行う
        _filler = false;
        _receiveDoneSamples[] = 0; // 受信完了サンプル数を初期化
        if(_isStreaming) {
            foreach(StreamerType d; this.streamers) {
                d.startContinuousReceive(query);
            }
        }
    }


    override
    void onRunTick()
    {
        // dbg.writefln("isStreaming=%s, alignSize=%s, _receiveBuffers.ptr=%s, _request.hasRequest=%s", _isStreaming, _alignSize, _receiveBuffers.ptr, _request.hasRequest);

        // TCP スレッドが捨てた要求は，中身を入れずに完了キューへ移す（#16）
        if(_completed < atomicLoad(_failUpTo)) {
            this._failCurrent();
            return;
        }

        if(_capture !is null) {
            if(_isStreaming) this._captureTick();
            return;
        }

        if(_isStreaming) {
            // 開始か再開の後の最初の読みの前に，alignSize を揃える．この時点で，それより前のタスクは済み，要求はすべて待機列に入っている．
            // 処理中の要求があればその値，なければ待機列の先頭の要求の値，それも無ければ最後の変更の値（_blockPos = 0 なので捨て読みは入らない）
            if(_justStarted) {
                _justStarted = false;
                this._loadRequest();
                immutable a = _requestNow.hasRequest ? _requestNow.alignSize : _wantAlign;
                if(a != _alignSize) this._switchAlign(a);
            }

            size_t idx;
            foreach(StreamerType s; this.streamers){
                C[][32] _tmpbuffers;
                size_t[32] dones;
                assert(s.numChannel <= dones.length, "Too many channels in a single streamer.");
                // 枠が埋まったストリーマーには読みに行かない（空のバッファーは受信器が受け付けない）．他のストリーマーを待つ間，枠を保つ
                bool full = false;
                foreach(i; 0 .. s.numChannel) {
                    auto rest = _receiveBuffers[idx + i][_receiveDoneSamples[idx + i] .. $];
                    _tmpbuffers[i] = rest[0 .. min(rest.length, maxReceiveChunk)];
                    if(_tmpbuffers[i].length == 0) full = true;
                }

                if(!full) {
                    s.singleReceive(_tmpbuffers[0 .. s.numChannel], null, dones[0 .. s.numChannel]);
                    _receiveDoneSamples[idx .. idx + s.numChannel] += dones[0 .. s.numChannel];
                    foreach(d; dones[0 .. s.numChannel]) if(d != 0) { atomicOp!"+="(_progress, 1); break; }
                }

                // 次のスレッドへ
                idx += s.numChannel;
            }

            // 全バッファーがすべて受信完了したかどうかを確認
            bool allDone = true;
            foreach(i, e; _receiveDoneSamples) {
                if(e < _receiveBuffers[i].length) {
                    allDone = false;
                    break;
                }
            }

            // 全バッファーがすべて受信完了していたら受信サンプル数を初期化
            if(allDone) {
                _receiveDoneSamples[] = 0;
                _blockPos += _alignSize;
                if(_filler) { _filler = false; allDone = false; }   // 捨て読みの枠は要求に渡さない
            }

            // 現在処理中のリクエストがなく，待機列にはあるならば，待機列からリクエストを取り出す
            this._loadRequest();

            // 受信要求があり、かつすべてのバッファーが受信完了している場合は、受信したデータを要求されたバッファーに書き込む
            if(_requestNow.hasRequest && allDone) {
                import std.algorithm : min;
                if(_requestNow.alignSize != _alignSize) { this._switchAlign(_requestNow.alignSize); return; }
                size_t num = min(_requestNow.remain, _alignSize);
                // dbg.writefln("remain=%s, alignSize=%s, num=%s", _requestNow.remain, _alignSize, num);

                foreach(i, e; _receiveBuffers)
                    _requestNow.buffer[i][$ - _requestNow.remain .. $ - _requestNow.remain + num] = e[0 .. num];
                
                _requestNow.remain -= num;

                // リクエストが完了したら，完了キューに追加
                if(_requestNow.remain == 0) {
                    ReceiveRequest doneReq;
                    doneReq.buffer = cast(shared) _requestNow.buffer;
                    if(_requestDoneQueue.push(doneReq)) {
                        ++_completed;
                        _requestNow.hasRequest = false;
                        _requestNow.buffer = null;
                    }
                }
            }
        }
    }


    private void _loadRequest() @nogc
    {
        if(!_requestNow.hasRequest && !_requestWaitQueue.empty) {
            ReceiveRequest req;
            if(_requestWaitQueue.pop(req)) {
                _requestNow.buffer = cast(shared(C)[][]) req.buffer;
                _requestNow.remain = req.buffer[0].length;
                _requestNow.alignSize = req.alignSize;
                _requestNow.hasRequest = true;
            }
        }
    }


    // 捨てられた要求（番号が _failUpTo 以下で，まだ完了していない先頭の 1 件）を，失敗として完了キューへ移す（#16）
    private void _failCurrent() @nogc
    {
        import core.thread : Thread;
        import core.time : msecs;

        if(_requestDoneQueue.filled) {
            Thread.sleep(1.msecs);
            return;
        }

        ReceiveRequest req;
        if(_requestNow.hasRequest) {
            req.alignSize = _requestNow.alignSize;
            req.buffer = cast(shared) _requestNow.buffer;
            _requestNow.hasRequest = false;
            _requestNow.buffer = null;
        } else if(!_requestWaitQueue.pop(req)) {
            return;
        }

        req.failed = true;
        immutable pushed = _requestDoneQueue.push(req);   // 完了キューへ積むのはこのスレッドだけで，空きは上で確かめた
        assert(pushed);
        ++_completed;
    }


    // 装置に録る受信器では，要求ごとに格子に揃えて録る
    private void _captureTick() @nogc
    {
        import core.thread : Thread;
        import core.time : msecs;

        ReceiveRequest req;
        if(_requestDoneQueue.filled || !_requestWaitQueue.pop(req)) {
            Thread.sleep(1.msecs);
            return;
        }

        _alignSize = req.alignSize;
        atomicStore(_capturing, true);
        req.failed = !_capture.alignedCapture(cast(C[][]) req.buffer, _alignSize);
        atomicOp!"+="(_progress, 1);
        atomicStore(_capturing, false);
        // 失敗の記録は，理由を知っているデバイスが alignedCapture の中で行う（ここでは重ねて記録しない）．
        // デバイスはこのスレッドで記録し，結果を積むのはその後なので，結果を読んだ直後の確認にその記録が必ず入る
        immutable pushed = _requestDoneQueue.push(req);   // 完了キューへ積むのはこのスレッドだけで，空きは上で確かめた
        assert(pushed);
        ++_completed;
    }


    override
    void onPause()
    {
        if(_isStreaming) {
            foreach(StreamerType s; this.streamers)
                s.stopContinuousReceive(null);
        }
    }


    override
    void onResume()
    {
        this._startWithQuery(null);
    }


  private:
    bool _started;                  // onStart を通った（onFinish が受信を止めるかの判定）
    shared bool _isStreaming;       // TCP スレッドも読む（受信が動いていないかの判定）
    ulong _completed;               // 完了キューへ積んだ数（このスレッドだけが書く）
    shared ulong _failUpTo;         // TCP スレッドが書く．この番号までの要求は捨てられた
    shared ulong _progress;         // サンプルが届いた回数と，録音が戻った回数．TCP スレッドが「進んでいるか」を見る
    shared bool _capturing;         // 装置が録音している間
    size_t _alignSize;
    size_t _wantAlign;      // 最後の変更の命令の値．次の開始で使う
    ulong _blockPos;        // 今の枠の先頭の位置（受信開始からのサンプル数）
    bool _justStarted;      // 開始か再開の後，まだ一度も読んでいない（一時停止の中の変更を最初の読みの前に反映するため）
    bool _filler;           // 今の枠は格子に合わせるための捨て読み
    IAlignedCaptureReceiver!C _capture;     // 装置に録る受信器のときだけ非null
    C[][] _receiveBuffers;
    size_t[] _receiveDoneSamples;
    // ReceiveRequest _request;

    size_t _numTotalStream() shared {
        size_t dst;
        foreach(shared(StreamerType) s; this.streamers)
            dst += s.numChannel;
        
        return dst;
    }

    static struct ReceiveRequest {
        // shared(NotifiedLazy!bool)* pdone;
        size_t alignSize;   // 受け付けた時点の alignSize
        shared(C[][]) buffer;
        bool failed;
        // size_t remain;
        // bool hasRequest = false;
    }

    shared LockFreeSPSCQueue!(ReceiveRequest) _requestWaitQueue;
    shared LockFreeSPSCQueue!(ReceiveRequest) _requestDoneQueue;

    static struct ReceiveRequestNowProcessing {
        size_t alignSize;
        shared(C)[][] buffer = null;
        size_t remain = 0;
        bool hasRequest = false;
    }
    ReceiveRequestNowProcessing _requestNow;
}


class CyclicRXController(C) : ControllerImpl!(CyclicRXControllerThread!C), IRxDropper
{
    import std.experimental.allocator.mallocator;
    alias alloc = Mallocator.instance;
    alias dbg = debugMsg!"CyclicRXController";


    this()
    {
        super();
    }


    override
    void setup(string name, IStreamer[] rxs, JSONValue[string] settings)
    {
        super.setup(name, rxs, settings);
        foreach(i, e; rxs) {
            assert(e.numChannel > 0);
            _totalChannels += e.numChannel;
            enforce(isSameStreamerElementType!C(e.elementType), "controller '%s': streamer '%s' (#%s) has element type %s, but this controller handles %s. Set \"type\": \"%s:%s\" on the controller.".format(name, e.name, i, e.elementType, elementTypeName!C, "CyclicRX", e.elementType));
            _streamers_tmp ~= enforce(cast(IContinuousReceiver!C) e, "The streamer#%s is not a IContinuousReceiver.".format(i));

            if(auto cap = cast(IAlignedCaptureReceiver!C) e) {
                enforce(rxs.length == 1, "The streamer#%s records on the device, so it must be the only streamer of the controller.".format(i));
                _maxCaptureSamples = cap.maxCaptureSamples;
                _recordsOnDevice = true;
            }
        }

        if("singleThread" in settings && settings["singleThread"].get!bool)
            _singleThread = true;

        if("alignSize" in settings && settings["alignSize"].get!size_t) {
            _alignSize = settings["alignSize"].get!size_t;
        } else {
            _alignSize = 4096;
        }
        ulong alignLimit;
        enforce!ConfigError(this.alignSizeAllowed(_alignSize, alignLimit), "controllers.%s.alignSize: %s exceeds the limit %s".format(name, _alignSize, alignLimit));

        if("initStreaming" in settings) {
            _initStreaming = settings["initStreaming"].get!bool;
        }
    }


    override
    void spawnDeviceThreads()
    {
        if(_singleThread) {
            auto thread = new CyclicRXControllerThread!C(this._alignSize, this._initStreaming);
            foreach(ref d; _streamers_tmp)
                thread.registerStreamer(d);
            if(_streamers_tmp.length == 1) thread._capture = cast(IAlignedCaptureReceiver!C) _streamers_tmp[0];

            this.registerThread(thread);
            thread.start();
        } else {
            foreach(d; _streamers_tmp) {
                auto thread = new CyclicRXControllerThread!C(this._alignSize, this._initStreaming);
                thread.registerStreamer(d);
                thread._capture = cast(IAlignedCaptureReceiver!C) d;

                this.registerThread(thread);
                thread.start();
            }
        }

        _streamers_tmp = null;
        _owed = new size_t[this.threadList.length];
        _stallProgress = new ulong[this.threadList.length];
        _stallSince = new MonoTime[this.threadList.length];
        rxControllers_ ~= this;
    }


    override
    void killDeviceThreads(Duration wait = 0.msecs)
    {
        import std.algorithm : remove;
        rxControllers_ = rxControllers_.remove!(a => a is this);
        super.killDeviceThreads(wait);
    }


    override
    void processMessage(scope const(ubyte)[] msgbin, void delegate(scope const(ubyte)[]) writer)
    {
        dbg.writefln("msgbin.length = %s [bytes]", msgbin.length);
        dbg.writefln("msgbin = %s", msgbin);

        auto reader = BinaryReader(msgbin);
        const(ubyte)[] subargs = reader.tryDeserializeArray!ubyte.enforceIsNotNull("Cannot read subargs").get;
        dbg.writefln("subargs = %s", subargs);
        UniqueArray!ubyte query = makeUniqueArray!ubyte(subargs.length);
        query.array[] = subargs[];

        ubyte msgtype = reader.tryDeserialize!ubyte.enforceIsNotNull("Cannot read msgtype").get;
        dbg.writefln("msgtype = 0x%X", msgtype);

        switch(msgtype) {
        // case 0b00010000:
        //     break;
        
        case 0b00010001:        // ループ受信の開始
            foreach(size_t i, ThreadType t; this.threadList) {
                if(!t.invoke(function(CyclicRXControllerThread!C thread, ref UniqueArray!ubyte query){
                    if(!atomicLoad(thread._isStreaming)) {
                        atomicStore(thread._isStreaming, true);
                        thread._startWithQuery(query.array);
                    }
                }, query.dup)) this.reportQueueFull();
            }
            break;

        case 0b00010010:        // ループ受信の終了
            foreach(size_t i, ThreadType t; this.threadList) {
                if(!t.invoke(function(CyclicRXControllerThread!C thread, ref UniqueArray!ubyte query){
                    if(atomicLoad(thread._isStreaming)) {
                        atomicStore(thread._isStreaming, false);
                        foreach(thread.StreamerType s; thread.streamers)
                            s.stopContinuousReceive(query.array);
                    }
                }, query.dup)) this.reportQueueFull();
            }
            break;

        case 0b00010011:         // alignSizeの変更
            enforce(query.length == 0, "Ignore subargs");
            ulong newAlignSize = reader.tryDeserialize!ulong.enforceIsNotNull("Cannot read align size").get;
            if(newAlignSize == 0) {
                reportf(ErrType.COMMAND_REJECTED, name, "alignSize of 0; alignSize not changed");
                break;
            }
            ulong alignLimit;
            if(!this.alignSizeAllowed(newAlignSize, alignLimit)) {
                reportf(ErrType.COMMAND_REJECTED, name, "alignSize of %llu exceeds the limit %llu; alignSize not changed", newAlignSize, alignLimit);
                break;
            }
            this._alignSize = newAlignSize;

            foreach(size_t i, ThreadType t; this.threadList) {
                if(!t.invoke(function(CyclicRXControllerThread!C thread, ulong newAlignSize){
                    thread._wantAlign = newAlignSize;
                }, newAlignSize)) this.reportQueueFull();
            }
            break;

        case 0b00010100:        // 受信要求
            enforce(query.length == 0, "Ignore subargs");
            size_t numRecvSamples = reader.tryDeserialize!ulong.enforceIsNotNull("Cannot read number of samples").get;
            dbg.writefln("numRecvSamples = %s", numRecvSamples);

            // 受信要求を各スレッドにプッシュする
            this.pushReceiveRequest(numRecvSamples, writer);
            break;

        case 0b00010101:        // 受信結果の取得
            enforce(query.length == 0, "Ignore subargs");
            size_t maxResult = reader.tryDeserialize!ulong.enforceIsNotNull("Cannot read max result").get;
            size_t minResult = reader.tryDeserialize!ulong.enforceIsNotNull("Cannot read min result").get;
            dbg.writefln("maxResult = %s, minResult = %s", maxResult, minResult);

            // 各スレッドから受信結果をポップする
            this.popReceiveResult(maxResult, minResult, writer);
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
            dbg.writefln("Unsupported msgtype %X", msgbin[0]);
            reportf(ErrType.COMMAND_REJECTED, name, "Unknown msgtype %u", cast(uint) msgtype);
            break;
        }
    }


    ThreadType.ReceiveRequest makeReceiveRequest(size_t numStream, size_t numRecvSamples)
    {
        // 受信要求を作成する
        auto buffer = cast(shared) alloc.makeMultidimensionalArray!C(numStream, numRecvSamples);
        rxPendingBytes_ += bytesOf(buffer);
        auto req = ThreadType.ReceiveRequest(_alignSize, buffer);
        return req;
    }


    void disposeReceiveRequest(ref ThreadType.ReceiveRequest req)
    {
        // 受信要求を破棄する
        if(req.buffer !is null) {
            rxPendingBytes_ -= bytesOf(req.buffer);
            alloc.disposeMultidimensionalArray(cast(C[][]) req.buffer);
            req.buffer = null;
        }
    }


    // 受信要求のバッファーの合計バイト数．確保に失敗して短い内側の配列は，あるだけ数える（足すときと引くときで同じ値になる）
    static size_t bytesOf(shared(C[][]) buffer)
    {
        size_t n;
        foreach(e; cast(C[][]) buffer) n += e.length;
        return n * C.sizeof;
    }


    void pushReceiveRequest(size_t numRecvSamples, scope void delegate(scope const(ubyte)[]) writer)
    {
        // 装置の録音領域を超える要求は断る
        if(numRecvSamples > _maxCaptureSamples) {
            writer(cast(ubyte[1])['F']);
            dbg.writefln("Cannot push receive request: %s samples exceed the device's capture size %s.", numRecvSamples, _maxCaptureSamples);
            reportf(ErrType.COMMAND_REJECTED, name, "Capture area exceeded: %llu samples requested, device capacity %llu", cast(ulong) numRecvSamples, cast(ulong) _maxCaptureSamples);
            return;
        }

        if(numRecvSamples == 0) {
            writer(cast(ubyte[1])['F']);
            reportf(ErrType.COMMAND_REJECTED, name, "Receive request of 0 samples");
            return;
        }

        this.dropOwed();   // 捨てた要求のバッファーを先に手放す（合計から引かれる）

        // 取り出されていない要求の合計がメモリーの上限を超える要求は断る（桁あふれしない形で比べる）
        immutable ulong channels = this._numTotalStreamAllThread;
        immutable perSample = channels * C.sizeof;
        bool exceeds() { return perSample != 0 && numRecvSamples > (rxMemoryLimit - min(rxPendingBytes_, rxMemoryLimit)) / perSample; }
        if(exceeds()) foreach(r; rxControllers_) r.dropOwed();    // 完了キューを読むのは TCP スレッドだけなので，ほかのコントローラの分も SPSC の決まりを守る
        if(exceeds()) {
            writer(cast(ubyte[1])['F']);
            if(numRecvSamples <= ulong.max / perSample)
                reportf(ErrType.COMMAND_REJECTED, name, "Receive request too large: %llu samples x %llu channels needs %llu bytes, %llu bytes are pending, limit %llu bytes",
                        cast(ulong) numRecvSamples, channels, cast(ulong) numRecvSamples * perSample, cast(ulong) rxPendingBytes_, cast(ulong) rxMemoryLimit);
            else
                reportf(ErrType.COMMAND_REJECTED, name, "Receive request too large: %llu samples x %llu channels needs more than the limit, %llu bytes are pending, limit %llu bytes",
                        cast(ulong) numRecvSamples, channels, cast(ulong) rxPendingBytes_, cast(ulong) rxMemoryLimit);
            return;
        }

        // まずは全てのスレッドのキューに空きがあるかを確認する
        bool allNotFilled = true;
        foreach(size_t i, ThreadType t; this.threadList) {
            if(t._requestWaitQueue.filled) {
                allNotFilled = false;
                break;
            }
        }

        // 空きがなかったらクライアントに"F"を返す
        if(!allNotFilled) {
            writer(cast(ubyte[1])['F']);    // Failure
            dbg.writefln("Cannot push receive request: all queues are filled.");
            reportf(ErrType.COMMAND_REJECTED, name, "Receive request queue full");
            return;
        }

        // 全スレッドの分を先に確保し，どれか失敗したら何も積まずに断る
        auto reqs = alloc.makeArray!(ThreadType.ReceiveRequest)(this.threadList.length);
        scope(exit) alloc.dispose(reqs);
        if(reqs.length != this.threadList.length) {
            writer(cast(ubyte[1])['F']);
            reportf(ErrType.COMMAND_REJECTED, name, "Cannot allocate a receive request of %llu samples", cast(ulong) numRecvSamples);
            return;
        }
        bool allocated = true;
        foreach(size_t i, ThreadType t; this.threadList) {
            reqs[i] = this.makeReceiveRequest(t._numTotalStream, numRecvSamples);
            auto b = cast(C[][]) reqs[i].buffer;
            if(b.length != t._numTotalStream) allocated = false;
            foreach(e; b) if(e.length != numRecvSamples) allocated = false;
        }
        if(!allocated) {
            foreach(ref r; reqs) this.disposeReceiveRequest(r);
            writer(cast(ubyte[1])['F']);
            reportf(ErrType.COMMAND_REJECTED, name, "Cannot allocate a receive request of %llu samples", cast(ulong) numRecvSamples);
            return;
        }

        foreach(size_t i, ThreadType t; this.threadList)
            enforce(t._requestWaitQueue.push(reqs[i]));

        // すべてのスレッドに受信要求を送ったら成功を返す
        ++_accepted;
        writer(cast(ubyte[1])['S']);
    }


    // 捨てた要求（_owed）の分を，各スレッドの完了キューの先頭から取り除いて手放す．TCP スレッドだけが呼ぶ（#16）
    void dropOwed()
    {
        foreach(size_t i, ThreadType t; this.threadList) {
            while(_owed[i] > 0 && !t._requestDoneQueue.empty) {
                ThreadType.ReceiveRequest r;
                enforce(t._requestDoneQueue.pop(r));
                this.disposeReceiveRequest(r);
                --_owed[i];
            }
        }
    }


    void popReceiveResult(size_t maxResult, size_t minResult, scope void delegate(scope const(ubyte)[]) writer)
    {
        // 満たせない数を待つと TCP スレッドが止まるので，断って結果の数 0 を返す．結果は取り出さない
        if(maxResult < minResult || minResult > maxResultQueueLength) {
            reportf(ErrType.COMMAND_REJECTED, name, "Invalid result count: max %llu, min %llu (max must be >= min, and min must be <= %llu); no result returned",
                    cast(ulong) maxResult, cast(ulong) minResult, cast(ulong) maxResultQueueLength);
            rawWriteValue!ulong(writer, 0);
            return;
        }

        // 受け付けた要求の数を超える結果は，待っても来ない．断って結果の数 0 を返す（#16）
        immutable ulong outstanding = _consumed <= _accepted ? _accepted - _consumed : 0;
        if(minResult > outstanding) {
            reportf(ErrType.COMMAND_REJECTED, name, "Result count exceeds outstanding requests: min %llu, outstanding %llu; no result returned",
                    cast(ulong) minResult, outstanding);
            rawWriteValue!ulong(writer, 0);
            return;
        }

        import core.thread : Thread;
        foreach(size_t i, ThreadType t; this.threadList) {
            _stallProgress[i] = atomicLoad(t._progress);
            _stallSince[i] = MonoTime.currTime;
        }

        // 取り除いてから，すべてのスレッドから取り出せる結果の数を計算する
        size_t countReady()
        {
            this.dropOwed();
            size_t num = maxResult; // 初期値は最大数
            foreach(size_t i, ThreadType t; this.threadList) {
                size_t n = _owed[i] > 0 ? 0 : t._requestDoneQueue.length;   // 捨てた要求が残っているスレッドは，まだ使える結果が無い
                num = min(num, n);
            }
            return num;
        }

        // 永久に待たないよう，二つの場合は待つのをやめる（#16）
        size_t numResult;
        bool notRunning, stalled, shuttingDown;
        while(1) {
            numResult = countReady();

            // 最小数以上の結果が得られたらループを抜ける
            if(numResult >= minResult)
                break;

            // 終了の合図が来たら諦める．待ち続けると docker stop の期限までに終われない
            if(atomicLoad(stop_signal_called)) {
                shuttingDown = true;
                numResult = countReady();
                break;
            }

            // 結果の足りないスレッドが，受信が動いておらず，開始のタスクも残っていない：待っても来ない．
            // タスクの数を先に比べ，あとで受信中かを読む（数が等しければ，それを書き換えるタスクは残っていない）
            // 進みの数が 1 回も変わらないまま上限を超えた：装置が応答しない，late command，一時停止，スレッドの終了など
            immutable now = MonoTime.currTime;
            foreach(size_t i, ThreadType t; this.threadList) {
                if(_owed[i] == 0 && t._requestDoneQueue.length >= minResult) continue;
                if(t.tasksDone == t.tasksPushed && !atomicLoad(t._isStreaming)) notRunning = true;
                immutable p = atomicLoad(t._progress);
                if(p != _stallProgress[i] || atomicLoad(t._capturing)) {    // 録音中は進んでいると数える
                    _stallProgress[i] = p;
                    _stallSince[i] = now;
                } else if(now - _stallSince[i] >= rxStallLimit) {
                    stalled = true;
                }
            }
            if(notRunning || stalled) {
                // 判定のあいだに結果が積まれていたら（停止の直前に完成したものなど），諦めず普通に返す
                numResult = countReady();
                break;
            }

            Thread.yield(); // まだ結果が得られない場合は、スレッドを一時停止して待機する
        }

        immutable ulong missing = numResult < minResult ? minResult - numResult : 0;

        // 1 件分を全スレッドから先に取り出す．書き出しが途中で失敗しても（送信の時間切れなど），
        // スレッドごとの完了キューの数がずれないようにする（#25）
        void writeOne(ThreadType.ReceiveRequest[] reqs)
        {
            rawWriteValue!ulong(writer, this._numTotalStreamAllThread);
            foreach(ref req; reqs) {
                foreach(k, C[] e; cast(C[][]) req.buffer) {
                    immutable len = req.failed ? 0 : e.length;     // 失敗した受信は長さ0で返す
                    rawWriteValue!ulong(writer, len);
                    writer(cast(ubyte[])e[0 .. len]);
                }
            }
        }

        // スレッドが無いときは結果を作れないので，消費に数えない
        immutable ulong nthreads = this.threadList.length;

        if(missing == 0) {
            // numResultをクライアントに返す
            rawWriteValue!ulong(writer, numResult);

            foreach(i; 0 .. numResult) {
                auto reqs = new ThreadType.ReceiveRequest[this.threadList.length];
                size_t popped;
                scope(exit) foreach(ref r; reqs[0 .. popped]) this.disposeReceiveRequest(r);
                foreach(size_t j, ThreadType t; this.threadList) {
                    enforce(t._requestDoneQueue.pop(reqs[j]));
                    ++popped;
                }
                if(nthreads != 0) ++_consumed;   // 取り出した時点で消費したことにする（書き出しの失敗に関わらない）

                writeOne(reqs);
            }
            return;
        }

        // 諦める．そろっている numResult 件は先に全部取り出し，捨てる要求の状態を，書き出しの前にすべて確定する．
        // 書き出しが失敗しても，捨てた要求は戻らない．デバイススレッドが完了の列へ移し，TCP スレッドが取り除く
        auto reqs = new ThreadType.ReceiveRequest[numResult * this.threadList.length];
        size_t popped;
        scope(exit) foreach(ref r; reqs[0 .. popped]) this.disposeReceiveRequest(r);
        foreach(i; 0 .. numResult) {
            foreach(size_t j, ThreadType t; this.threadList) {
                enforce(t._requestDoneQueue.pop(reqs[i * this.threadList.length + j]));
                ++popped;
            }
        }
        _consumed += numResult + missing;
        foreach(size_t i, ThreadType t; this.threadList) {
            _owed[i] += missing;
            atomicStore(t._failUpTo, _consumed);
        }
        if(shuttingDown)
            reportf(ErrType.COMMAND_REJECTED, name, "server is shutting down; %llu request(s) abandoned and returned with zero length", missing);
        else if(notRunning)
            reportf(ErrType.COMMAND_REJECTED, name, "Receive loop is not running; %llu request(s) abandoned and returned with zero length", missing);
        else
            reportf(ErrType.RX_ERROR, name, "No samples for %llu s while waiting for a receive result; %llu request(s) abandoned and returned with zero length",
                    cast(ulong) rxStallLimit.total!"seconds", missing);

        // 足りない分を長さ 0 で返して，結果の数を最小数にそろえる
        rawWriteValue!ulong(writer, numResult + missing);
        foreach(i; 0 .. numResult)
            writeOne(reqs[i * this.threadList.length .. (i + 1) * this.threadList.length]);
        foreach(_; 0 .. missing) {
            rawWriteValue!ulong(writer, this._numTotalStreamAllThread);
            foreach(_2; 0 .. this._numTotalStreamAllThread) rawWriteValue!ulong(writer, 0);
        }
    }


  private:
    bool _singleThread = false;
    size_t _alignSize = 4096;
    bool _initStreaming = true;
    size_t _maxCaptureSamples = size_t.max;
    size_t _totalChannels;          // setup で数える，全ストリーマーのチャネル数の合計
    bool _recordsOnDevice;          // 装置に録る受信器．PC 側に枠のバッファーを持たない
    IContinuousReceiver!C[] _streamers_tmp;

    // 受信結果の取得（#16）．どれも TCP スレッドだけが触る
    ulong _accepted;                // 受け付けた受信要求の数
    ulong _consumed;                // 取得で返した結果の数（長さ 0 で返したものを含む）
    size_t[] _owed;                 // スレッドごとの，完了キューからこれから取り除く捨てた要求の数
    ulong[] _stallProgress;         // 取得の待ちの間の，スレッドごとの最後に見た進みの数と，その時刻
    MonoTime[] _stallSince;


    // alignSize の上限の検査．limit には効いた上限（サンプル数）を返す．通常の受信では枠のバッファーも rxMemoryLimit 以下にする
    bool alignSizeAllowed(ulong a, out ulong limit)
    {
        limit = maxAlignSize;
        immutable perSample = _totalChannels * C.sizeof;
        if(!_recordsOnDevice && perSample != 0) limit = min(limit, cast(ulong) (rxMemoryLimit / perSample));
        return a <= limit;
    }


    size_t _numTotalStreamAllThread()
    {
        size_t dst;
        foreach(ThreadType t; this.threadList) {
            dst += t._numTotalStream;
        }

        return dst;
    }


    private
    static void rawWriteValue(T)(scope void delegate(scope const(ubyte)[]) writer, T value)
    {
        T[1] arr = [value];
        writer(cast(ubyte[]) arr[]);
    }
}


unittest
{
    import std;
    import core.thread;
    alias C = Complex!float;

    class TestReceiver : IContinuousReceiver!C
    {
        size_t _numRxStream;
        C[][] buffer;
        string state = "init";
        size_t index;

        this(size_t n, C[][] buf) { _numRxStream = n; buffer = buf; assert(buffer.length == _numRxStream); }

        string nameImpl() shared const @nogc { return "TestReceiver"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return _numRxStream; }
        void singleReceive(scope C[][] signal, scope const(ubyte)[] q, scope size_t[] rxsamples) @nogc {
            foreach(i, e; signal) {
                foreach(j; 0 .. e.length) {
                    e[j] = cast()buffer[i][(index + j) % $];
                }
                rxsamples[i] = e.length;
            }

            index += signal[0].length;
        }
        void startContinuousReceive(scope const(ubyte)[] q) @nogc { assert(state != "start"); atomicStore(state, "start"); }
        void stopContinuousReceive(scope const(ubyte)[] q) @nogc { assert(state != "stop"); atomicStore(state, "stop"); }
    }

    auto ctrl = new CyclicRXController!C();
    
    // すべてのテストデバイスは，10の約数の周期の信号を生成している
    TestReceiver[] devs = [
        new TestReceiver(2, [[C(1, 1), C(2, 2)], [C(3, 3), C(4, 4)]]),            // 周期2
        new TestReceiver(1, [[C(5, 5), C(6, 6), C(7, 7), C(8, 8), C(9, 9)]]),     // 周期5
        new TestReceiver(3, [[C(10, 10)], [C(11, 11)], [C(12, 12)]])];            // 周期1

    // alignSize=10にすれば，かならず受信信号の先頭は上でデバイスに設定した配列の先頭になるため，先頭要素はランダムにならない
    import std.algorithm : map;
    ctrl.setup("TestRXController", devs.map!(a => cast(IStreamer) a).array(), ["alignSize": JSONValue(10)]);
    ctrl.spawnDeviceThreads();
    scope(exit) ctrl.killDeviceThreads();

    Thread.sleep(10.msecs);
    foreach(d; devs) assert(d.state == "start");

    ubyte[8] subargsLengthBinary = [0, 0, 0, 0, 0, 0, 0, 0];
    foreach(_; 0 .. 10) {
        // ループ受信の開始
        immutable(ubyte)[] responseBinary;
        ulong[1] numRecv = [73];

        // 受信要求
        ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0b00010100] ~ cast(ubyte[])numRecv[], (const(ubyte)[] buf){
            responseBinary ~= buf;
        });

        ulong[2] minmaxRecv = [1, 1];

        // 受信結果の取得
        ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0b00010101] ~ cast(ubyte[])minmaxRecv[], (const(ubyte)[] buf){
            responseBinary ~= buf;
        });

        auto reader = BinaryReader(responseBinary);
        assert(reader.read!ubyte == 'S'); // 成功
        assert(reader.read!ulong == 1); // 受信結果の数
        assert(reader.read!ulong == ctrl._numTotalStreamAllThread);     // 受信ストリームの数
        foreach(i; 0 .. ctrl._numTotalStreamAllThread) {
            assert(reader.read!ulong == 73);    // 受信サンプル数
            auto recv = reader.readArray!C(73);
            foreach(j, e; recv) {
                ulong x;
                if(i == 0 || i == 1) x = i*2 + j%2 + 1;
                if(i == 2) x = j%5 + 5;
                if(i == 3 || i == 4 || i == 5) x = i + 7;
                // writefln("%s == %s -> %s", e, C(x, x), e == C(x, x));
                assert(e == C(x, x));
            }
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
}


// alignSize の変更（#20）．サンプルの値は開始からの通し番号なので，結果の先頭と連続性から格子の位置が読める
unittest
{
    import std;
    import core.thread;
    import core.time;
    import errlog;
    alias C = Complex!float;

    class CountReceiver : IContinuousReceiver!C
    {
        size_t _numCh, _chunk;
        ulong index;
        shared ulong budget = ulong.max / 2;    // あと何サンプル出してよいか（処理中の要求を作るため）

        this(size_t n, size_t chunk) { _numCh = n; _chunk = chunk; }

        string nameImpl() shared const @nogc { return "CountReceiver"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return _numCh; }
        void singleReceive(scope C[][] signal, scope const(ubyte)[] q, scope size_t[] rxsamples) @nogc {
            assert(signal[0].length > 0);   // 空のバッファーは受け付けない（UHD の受信器と同じ）
            ulong b, n;
            do { b = atomicLoad(budget); n = min(signal[0].length, _chunk, b); } while(!cas(&budget, b, b - n));
            foreach(i, e; signal) {
                foreach(j; 0 .. n) e[j] = C(index + j, 0);
                rxsamples[i] = n;
            }
            index += n;
        }
        void startContinuousReceive(scope const(ubyte)[] q) @nogc { index = 0; }
        void stopContinuousReceive(scope const(ubyte)[] q) @nogc {}
    }

    ubyte[8] subargsLengthBinary = 0;

    foreach(singleThread; [false, true]) {
        auto ctrl = new CyclicRXController!C();
        immutable nm = singleThread ? "TestAlign1T" : "TestAlign";
        auto devs = [new CountReceiver(2, 3), new CountReceiver(1, 4)];
        ctrl.setup(nm, devs.map!(a => cast(IStreamer) a).array(), ["alignSize": JSONValue(10), "singleThread": JSONValue(singleThread)]);
        ctrl.spawnDeviceThreads();
        scope(exit) ctrl.killDeviceThreads();

        // タスクがすべて終わるまで待つ（固定の待ちは負荷で揺れる）
        void settle() {
            immutable deadline = MonoTime.currTime + 10.seconds;
            bool done;
            do {
                done = true;
                foreach(k; 0 .. ctrl.threadList.length)
                    if(ctrl.threadList[k].tasksDone != ctrl.threadList[k].tasksPushed) done = false;
                if(!done) Thread.sleep(100.usecs);
            } while(!done && MonoTime.currTime < deadline);
            assert(done);
        }
        // 条件が成り立つまで待つ（期限つき）
        void waitFor(bool delegate() cond) {
            immutable deadline = MonoTime.currTime + 10.seconds;
            while(!cond()) { assert(MonoTime.currTime < deadline); Thread.yield(); }
        }
        void send(ubyte type, ulong[] args = []) {
            ctrl.processMessage(subargsLengthBinary ~ [type] ~ cast(ubyte[]) args, (scope const(ubyte)[] buf){});
        }
        void changeAlign(ulong a) { send(0b00010011, [a]); }
        void request(ulong n) {
            immutable(ubyte)[] resp;
            ulong[1] num = [n];
            ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0b00010100] ~ cast(ubyte[]) num[], (const(ubyte)[] buf){ resp ~= buf; });
            assert(resp == [cast(ubyte)'S']);
        }
        // 結果を一つ取り出し，最初のストリームの先頭の番号を返す．各ストリームの先頭が al の倍数で，番号が連続していて NaN が無いことを確かめる
        // （スレッドの間では，開始からの位置は揃わない．各ストリームを自分の位置で見る）
        ulong fetch(ulong n, ulong al) {
            waitFor(() => ctrl.threadList.all!(t => t._requestDoneQueue.length >= 1));
            immutable(ubyte)[] resp;
            ulong[2] minmax = [1, 1];
            ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0b00010101] ~ cast(ubyte[]) minmax[], (const(ubyte)[] buf){ resp ~= buf; });
            auto reader = BinaryReader(resp);
            assert(reader.read!ulong == 1);
            assert(reader.read!ulong == ctrl._numTotalStreamAllThread);
            ulong first;
            foreach(i; 0 .. ctrl._numTotalStreamAllThread) {
                assert(reader.read!ulong == n);
                auto recv = reader.readArray!C(n);
                immutable f = cast(ulong) recv[0].re;
                if(i == 0) first = f;
                assert(f % al == 0);
                foreach(j, e; recv) assert(e == C(f + j, 0));
            }
            return first;
        }

        // 0 は断り，前の値が残る
        errlog.resetForTest();
        changeAlign(0);
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, nm, "alignSize of 0; alignSize not changed") == 1);
        request(25);
        ulong end = fetch(25, 10) + 25;
        assert(end >= 25);

        // 受信中に，待たずに変え続ける
        foreach(a; [7UL, 16, 3, 10, 1]) {
            changeAlign(a);
            request(50);
            immutable first = fetch(50, a);
            assert(first >= end);
            end = first + 50;
        }

        // 処理中の要求は古い alignSize で最後まで受け，変更より後の要求は新しい値の格子から始まる
        changeAlign(10);
        request(1);
        fetch(1, 10);       // 枠を 10 に揃えてから絞る
        foreach(d; devs) atomicStore(d.budget, 0);      // 流れを止める
        request(25);
        waitFor(() => ctrl.threadList.all!(t => t._requestWaitQueue.empty));    // 取り出された
        // 15 サンプルしか流さない．25 に届かないので，1 件目は処理中のまま残る．枠が 10 なので，1 枠は写される
        foreach(d; devs) atomicStore(d.budget, 15);
        waitFor(() => ctrl.threadList.all!(t => t._requestNow.hasRequest && t._requestNow.remain < 25));
        changeAlign(4);
        request(8);
        settle();
        foreach(d; devs) atomicStore(d.budget, ulong.max / 2);
        immutable first1 = fetch(25, 10);
        immutable first2 = fetch(8, 4);
        assert(first2 >= first1 + 25);

        // 止めて変える：停止 → 変更 → 要求 → 開始．最初の枠から新しい alignSize
        send(0b00010010);
        changeAlign(16);
        settle();
        request(40);
        send(0b00010001);
        assert(fetch(40, 16) == 0);

        // 受信中に変えてから止めて始める（変更 → 停止 → 要求 → 開始）
        changeAlign(6);
        send(0b00010010);
        settle();
        request(40);
        send(0b00010001);
        assert(fetch(40, 6) == 0);

        // 枠を埋めたストリーマーに空のバッファーを渡さない（捨て読みで，返すサンプル数の違うストリーマーが先に埋まる）
        foreach(_; 0 .. 6) {
            changeAlign(5);
            request(1);
            fetch(1, 5);
            changeAlign(9);
            request(1);
            fetch(1, 9);
        }

        // 一時停止の中の変更は，再開の最初の読みの前に効く
        changeAlign(10);
        request(1);
        fetch(1, 10);
        ctrl.pauseDeviceThreads();
        waitFor(() => ctrl.threadList.all!(t => t.state == IControllerThread.State.PAUSE));
        changeAlign(16);
        request(1);
        ctrl.resumeDeviceThreads();
        assert(fetch(1, 16) == 0);

        // 開始の前に積んだ要求は，その後の変更に関わらず，開始時刻 t0 から古い alignSize で受ける
        changeAlign(10);
        send(0b00010010);
        settle();
        request(10);
        send(0b00010001);
        changeAlign(16);
        assert(fetch(10, 10) == 0);

        changeAlign(10);
        send(0b00010010);
        settle();
        ctrl.pauseDeviceThreads();
        waitFor(() => ctrl.threadList.all!(t => t.state == IControllerThread.State.PAUSE));
        request(10);
        send(0b00010001);
        changeAlign(16);
        ctrl.resumeDeviceThreads();
        assert(fetch(10, 10) == 0);

        // 変更を続けても，それまでと同じように受けられる
        changeAlign(9);
        request(30);
        fetch(30, 9);
    }
}


// 装置に録る受信器（IAlignedCaptureReceiver）を使うとき
unittest
{
    import std;
    alias C = Complex!float;

    class TestCapture : IAlignedCaptureReceiver!C
    {
        size_t lastAlignSize;

        string nameImpl() shared const @nogc { return "TestCapture"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        void singleReceive(scope C[][], scope const(ubyte)[], scope size_t[]) @nogc { assert(0); }
        void startContinuousReceive(scope const(ubyte)[]) @nogc {}
        void stopContinuousReceive(scope const(ubyte)[]) @nogc {}
        size_t maxCaptureSamples() @nogc { return 100; }

        bool alignedCapture(scope C[][] buffers, size_t alignSize) @nogc {
            lastAlignSize = alignSize;
            if(buffers[0].length == 50) {   // 50サンプルの要求は失敗させる．実際のデバイスと同じく，理由を自分で記録する
                import errlog : report, ErrType;
                report(ErrType.CAPTURE_FAILED, "TestCapture", "Capture failed: test reason");
                return false;
            }
            foreach(j, ref e; buffers[0]) e = C(j, 0);
            return true;
        }
    }

    auto dev = new TestCapture;
    auto ctrl = new CyclicRXController!C();
    ctrl.setup("TestCaptureController", [cast(IStreamer) dev], ["alignSize": JSONValue(16)]);
    ctrl.spawnDeviceThreads();
    scope(exit) ctrl.killDeviceThreads();

    // 受信要求を出し，受け付けられたら結果を1つ取り出す
    ubyte[8] subargsLengthBinary = 0;
    immutable(ubyte)[] request(ulong n) {
        immutable(ubyte)[] resp;
        ulong[1] num = [n];
        ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0b00010100] ~ cast(ubyte[])num[], (const(ubyte)[] buf){ resp ~= buf; });
        if(resp == [cast(ubyte)'S']) {
            ulong[2] minmax = [1, 1];
            ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0b00010101] ~ cast(ubyte[])minmax[], (const(ubyte)[] buf){ resp ~= buf; });
        }
        return resp;
    }

    // 録れた分が返り，alignSizeが受信器に渡る
    auto reader = BinaryReader(request(30));
    assert(reader.read!ubyte == 'S');
    assert(reader.read!ulong == 1);     // 受信結果の数
    assert(reader.read!ulong == 1);     // 受信ストリームの数
    assert(reader.read!ulong == 30);    // 受信サンプル数
    assert(reader.readArray!C(30).equal(iota(30).map!(j => C(j, 0))));
    assert(dev.lastAlignSize == 16);
    assert(ctrl.threadList[0]._receiveBuffers.length == 0);     // 録る受信器は枠を確保しない

    // 変更の後の要求は新しい alignSize で録る．0 は断られ，前の値が残る
    ulong[1] newAlign = [32];
    ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0b00010011] ~ cast(ubyte[]) newAlign[], (const(ubyte)[] buf){});
    request(30);
    assert(dev.lastAlignSize == 32);
    newAlign[0] = 0;
    ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0b00010011] ~ cast(ubyte[]) newAlign[], (const(ubyte)[] buf){});
    request(30);
    assert(dev.lastAlignSize == 32);

    // 失敗した受信は長さ0で返る．記録は，その長さ0の結果が見えるより前に入っている
    import errlog;
    import core.thread : Thread;
    errlog.resetForTest();
    {
        ulong[1] num = [50];
        immutable(ubyte)[] resp;
        ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0b00010100] ~ cast(ubyte[])num[], (const(ubyte)[] buf){ resp ~= buf; });
        assert(resp == [cast(ubyte)'S']);
        while(ctrl.threadList[0]._requestDoneQueue.length == 0) Thread.yield();    // 結果が見えた
        assert(errlog.testCount(ErrType.CAPTURE_FAILED, "TestCapture", "Capture failed: test reason") == 1);
        ulong[2] minmax = [1, 1];
        ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0b00010101] ~ cast(ubyte[])minmax[], (const(ubyte)[] buf){ resp ~= buf; });
        reader = BinaryReader(resp);
        assert(reader.read!ubyte == 'S');
        assert(reader.read!ulong == 1);
        assert(reader.read!ulong == 1);
        assert(reader.read!ulong == 0);
    }
    // ちょうど1件：コントローラが重ねて記録していない（出どころがコントローラ名の記録は無い）
    assert(errlog.testCount(ErrType.CAPTURE_FAILED, "TestCapture") == 1);
    assert(errlog.testCount(ErrType.CAPTURE_FAILED, "TestCaptureController") == 0);

    // 録音領域を超える要求は断る
    errlog.resetForTest();   // 同じ種類と出どころは件数にまとめられ，メッセージは最初のものが残る
    assert(request(101) == [cast(ubyte)'F']);
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, "TestCaptureController", "Capture area exceeded") == 1);
    assert(errlog.testCount(ErrType.CAPTURE_FAILED, "TestCaptureController") == 0);    // 録音は始まっていない

    // 知らないコマンド
    errlog.resetForTest();
    ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0xEE], (const(ubyte)[] buf){});
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, "TestCaptureController", "Unknown msgtype 238") == 1);

    // 待ち行列が満杯のとき（デバイススレッドを止めて，要求を積み続ける）
    ctrl.pauseDeviceThreads();
    scope(exit) ctrl.resumeDeviceThreads();    // killDeviceThreads より先に動く
    while(ctrl.threadList[0].state != IControllerThread.State.PAUSE) Thread.yield();
    errlog.resetForTest();
    size_t accepted;
    ubyte[] r1;
    foreach(i; 0 .. 5000) {
        ulong[1] num = [1];
        r1 = null;
        ctrl.processMessage(subargsLengthBinary ~ [cast(ubyte)0b00010100] ~ cast(ubyte[])num[], (const(ubyte)[] buf){ r1 ~= buf; });
        if(r1 == [cast(ubyte)'F']) break;
        ++accepted;
    }
    assert(r1 == [cast(ubyte)'F'] && accepted >= 1000);
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, "TestCaptureController", "Receive request queue full") == 1);
}


// 結果の書き出しが途中で失敗しても，全スレッドから 1 件分が取り除かれ，次の取得が次の要求の結果になる（#25）
unittest
{
    import std;
    import core.thread;
    import core.time;
    alias C = Complex!float;

    class CountReceiver : IContinuousReceiver!C
    {
        size_t _numCh;
        ulong index;
        this(size_t n) { _numCh = n; }
        string nameImpl() shared const @nogc { return "CountReceiver"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return _numCh; }
        void singleReceive(scope C[][] signal, scope const(ubyte)[] q, scope size_t[] rxsamples) @nogc {
            foreach(i, e; signal) {
                foreach(j; 0 .. e.length) e[j] = C(index + j, 0);
                rxsamples[i] = e.length;
            }
            index += signal[0].length;
        }
        void startContinuousReceive(scope const(ubyte)[] q) @nogc { index = 0; }
        void stopContinuousReceive(scope const(ubyte)[] q) @nogc {}
    }

    auto ctrl = new CyclicRXController!C();
    auto devs = [new CountReceiver(1), new CountReceiver(1)];
    ctrl.setup("TestPopFail", devs.map!(a => cast(IStreamer) a).array(), ["alignSize": JSONValue(10)]);
    ctrl.spawnDeviceThreads();
    scope(exit) ctrl.killDeviceThreads();
    assert(ctrl.threadList.length == 2);

    ubyte[8] sub = 0;
    foreach(_; 0 .. 2) {
        ulong[1] num = [25];
        ctrl.processMessage(sub ~ [cast(ubyte)0b00010100] ~ cast(ubyte[]) num[], (scope const(ubyte)[] buf){});
    }
    immutable deadline = MonoTime.currTime + 10.seconds;
    while(!ctrl.threadList.all!(t => t._requestDoneQueue.length >= 2)) {
        assert(MonoTime.currTime < deadline);
        Thread.sleep(1.msecs);
    }

    // 1 件目の第 1 スレッドのデータの途中で失敗させる
    ulong[2] minmax = [1, 1];
    size_t calls;
    bool thrown;
    try {
        ctrl.processMessage(sub ~ [cast(ubyte)0b00010101] ~ cast(ubyte[]) minmax[], (scope const(ubyte)[] buf){
            if(++calls == 4) throw new Exception("send failed");
        });
    } catch(Exception e) { thrown = true; }
    assert(thrown);

    // どのスレッドにも 2 件目だけが残っている
    foreach(k; 0 .. ctrl.threadList.length) assert(ctrl.threadList[k]._requestDoneQueue.length == 1);
    ubyte[] resp;
    ctrl.processMessage(sub ~ [cast(ubyte)0b00010101] ~ cast(ubyte[]) minmax[], (scope const(ubyte)[] buf){ resp ~= buf; });
    auto reader = BinaryReader(resp);
    assert(reader.read!ulong == 1);
    assert(reader.read!ulong == 2);
    foreach(i; 0 .. 2) {
        assert(reader.read!ulong == 25);
        auto recv = reader.readArray!C(25);
        immutable f = cast(ulong) recv[0].re;
        assert(f >= 25 && f % 10 == 0);     // 2 件目は 1 件目より後の格子から
        foreach(j, e; recv) assert(e == C(f + j, 0));
    }
}


// "maxReceiveBytes" の読み出し（#21）
unittest
{
    import std.exception : assertThrown;
    assert(parseMaxReceiveBytes(null) == defaultRxMemoryLimit());
    assert(defaultRxMemoryLimit() > 0);
    assert(parseMaxReceiveBytes(["maxReceiveBytes": JSONValue(1000)]) == 1000);
    assert(parseMaxReceiveBytes(["maxReceiveBytes": JSONValue(16e9)]) == 16_000_000_000UL);
    assert(parseMaxReceiveBytes(["maxReceiveBytes": parseJSON("16000000000")]) == 16_000_000_000UL);
    assertThrown(parseMaxReceiveBytes(["maxReceiveBytes": JSONValue(0)]));
    assertThrown(parseMaxReceiveBytes(["maxReceiveBytes": JSONValue(-5)]));
    assertThrown(parseMaxReceiveBytes(["maxReceiveBytes": JSONValue(0.0)]));
    assertThrown(parseMaxReceiveBytes(["maxReceiveBytes": JSONValue(1.5)]));
    assertThrown(parseMaxReceiveBytes(["maxReceiveBytes": JSONValue(1e30)]));
    assertThrown(parseMaxReceiveBytes(["maxReceiveBytes": JSONValue("8e9")]));
}


// 受信の命令の値の検査（#21）：取得の最大数と最小数，受信要求の大きさ，alignSize の上限
unittest
{
    import std;
    import core.thread;
    import core.time;
    import errlog;
    alias C = Complex!float;

    class ZeroReceiver : IContinuousReceiver!C
    {
        size_t _numCh;
        this(size_t n) { _numCh = n; }
        string nameImpl() shared const @nogc { return "ZeroReceiver"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return _numCh; }
        void singleReceive(scope C[][] signal, scope const(ubyte)[] q, scope size_t[] rxsamples) @nogc {
            foreach(i, e; signal) { e[] = C(0, 0); rxsamples[i] = e.length; }
        }
        void startContinuousReceive(scope const(ubyte)[] q) @nogc {}
        void stopContinuousReceive(scope const(ubyte)[] q) @nogc {}
    }

    immutable oldLimit = rxMemoryLimit;
    scope(exit) rxMemoryLimit = oldLimit;

    // 2 スレッド，合計 3 チャネル
    auto ctrl = new CyclicRXController!C();
    immutable nm = "TestLimit";
    auto devs = [new ZeroReceiver(2), new ZeroReceiver(1)];
    ctrl.setup(nm, devs.map!(a => cast(IStreamer) a).array(), ["alignSize": JSONValue(10)]);
    ctrl.spawnDeviceThreads();
    scope(exit) ctrl.killDeviceThreads();
    assert(ctrl.threadList.length == 2);
    immutable perSample = 3 * C.sizeof;

    ubyte[8] sub = 0;
    immutable(ubyte)[] send(ubyte type, ulong[] args = []) {
        immutable(ubyte)[] resp;
        ctrl.processMessage(sub ~ [type] ~ cast(ubyte[]) args, (scope const(ubyte)[] buf){ resp ~= buf; });
        return resp;
    }
    immutable(ubyte)[] request(ulong n) { return send(0b00010100, [n]); }
    immutable(ubyte)[] fetch(ulong maxN, ulong minN) { return send(0b00010101, [maxN, minN]); }
    void waitFor(bool delegate() cond) {
        immutable deadline = MonoTime.currTime + 10.seconds;
        while(!cond()) { assert(MonoTime.currTime < deadline); Thread.yield(); }
    }
    void waitDone(size_t n) { waitFor(() => ctrl.threadList.all!(t => t._requestDoneQueue.length >= n)); }
    immutable ubyte[8] zero8 = 0;
    immutable F = [cast(ubyte)'F'];
    immutable S = [cast(ubyte)'S'];
    immutable base = rxPendingBytes_;

    // 1，2：取得の値の誤りは数 0 だけを返し，結果は取り出さない
    rxMemoryLimit = base + 100 * perSample;
    assert(request(5) == S);
    waitDone(1);
    errlog.resetForTest();
    assert(fetch(1, 2) == zero8);
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, nm, "Invalid result count: max 1, min 2") == 1);
    errlog.resetForTest();
    assert(fetch(2000, 1025) == zero8);
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, nm, "Invalid result count: max 2000, min 1025") == 1);
    foreach(k; 0 .. ctrl.threadList.length) assert(ctrl.threadList[k]._requestDoneQueue.length == 1);
    errlog.resetForTest();
    assert(fetch(0, 0) == zero8);       // 今までどおり
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, nm) == 0);
    assert(fetch(1, 1).length == 8 + 8 + 3 * (8 + 5 * C.sizeof));   // 先に完了していた結果は残っている
    assert(rxPendingBytes_ == base);

    // 3：長さ 0
    errlog.resetForTest();
    assert(request(0) == F);
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, nm, "Receive request of 0 samples") == 1);

    // 4：上限ちょうどは通り，1 サンプル超えると断られる．取り出すと合計が戻る
    assert(request(100) == S);
    errlog.resetForTest();
    assert(request(1) == F);
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, nm, "Receive request too large") == 1);
    waitDone(1);
    assert(fetch(1, 1).length > 8);
    assert(rxPendingBytes_ == base);
    assert(request(100) == S);
    waitDone(1);
    fetch(1, 1);
    assert(rxPendingBytes_ == base);

    // 5：デバイススレッドを止めて積む．件数が 1024 に届く前に合計で断られる
    ctrl.pauseDeviceThreads();
    waitFor(() => ctrl.threadList.all!(t => t.state == IControllerThread.State.PAUSE));
    rxMemoryLimit = base + 50 * perSample;
    size_t accepted;
    while(request(10) == S) { ++accepted; assert(accepted < 1024); }
    assert(accepted == 5);

    // 6，7：巨大な要求は落ちずに断られ，どのスレッドの待ち行列にも積まれない
    foreach(k; 0 .. ctrl.threadList.length) assert(ctrl.threadList[k]._requestWaitQueue.length == 5);
    errlog.resetForTest();
    assert(request(ulong.max) == F);
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, nm, "Receive request too large: 18446744073709551615 samples x 3 channels needs more than the limit") == 1);
    foreach(k; 0 .. ctrl.threadList.length) assert(ctrl.threadList[k]._requestWaitQueue.length == 5);
    assert(rxPendingBytes_ == base + 50 * perSample);
    ctrl.resumeDeviceThreads();
    waitDone(5);
    fetch(5, 5);
    assert(rxPendingBytes_ == base);

    // 8：alignSize の上限．断られると前の値が残る
    rxMemoryLimit = 1000 * perSample;
    errlog.resetForTest();
    send(0b00010011, [1001]);
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, nm, "alignSize of 1001 exceeds the limit 1000; alignSize not changed") == 1);
    assert(ctrl._alignSize == 10);
    send(0b00010011, [1000]);
    assert(ctrl._alignSize == 1000);
    rxMemoryLimit = size_t.max / 2;
    errlog.resetForTest();
    send(0b00010011, [(1UL << 32) + 1]);
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, nm, "alignSize of 4294967297 exceeds the limit 4294967296") == 1);
    assert(ctrl._alignSize == 1000);

    // 10：設定 JSON の alignSize が上限を超えると setup が例外を投げる
    auto streamers() { return [cast(IStreamer) new ZeroReceiver(1)]; }
    assertThrown(new CyclicRXController!C().setup("TestSetupBig", streamers(), ["alignSize": JSONValue(1UL << 33)]));
    rxMemoryLimit = 10 * C.sizeof;
    assertThrown(new CyclicRXController!C().setup("TestSetupBig", streamers(), ["alignSize": JSONValue(11)]));
    new CyclicRXController!C().setup("TestSetupOk", streamers(), ["alignSize": JSONValue(10)]);
}


// 装置に録る受信器：alignSize の枠の検査は掛からず，2^32 の検査は掛かる（#21）
unittest
{
    import std;
    import errlog;
    alias C = Complex!float;

    class Cap : IAlignedCaptureReceiver!C
    {
        string nameImpl() shared const @nogc { return "Cap"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        void singleReceive(scope C[][], scope const(ubyte)[], scope size_t[]) @nogc { assert(0); }
        void startContinuousReceive(scope const(ubyte)[]) @nogc {}
        void stopContinuousReceive(scope const(ubyte)[]) @nogc {}
        size_t maxCaptureSamples() @nogc { return 100; }
        bool alignedCapture(scope C[][] buffers, size_t alignSize) @nogc { return true; }
    }

    immutable oldLimit = rxMemoryLimit;
    scope(exit) rxMemoryLimit = oldLimit;
    rxMemoryLimit = C.sizeof;       // 通常の受信なら alignSize 1 しか通らない

    auto ctrl = new CyclicRXController!C();
    ctrl.setup("TestCapLimit", [cast(IStreamer) new Cap], ["alignSize": JSONValue(16)]);
    ctrl.spawnDeviceThreads();
    scope(exit) ctrl.killDeviceThreads();

    ubyte[8] sub = 0;
    void changeAlign(ulong a) {
        ulong[1] arg = [a];
        ctrl.processMessage(sub ~ [cast(ubyte)0b00010011] ~ cast(ubyte[]) arg[], (scope const(ubyte)[] buf){});
    }
    errlog.resetForTest();
    changeAlign(1000);
    assert(ctrl._alignSize == 1000);
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, "TestCapLimit") == 0);
    changeAlign((1UL << 32) + 1);
    assert(ctrl._alignSize == 1000);
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, "TestCapLimit", "alignSize of 4294967297 exceeds the limit 4294967296") == 1);
}


// 受信が流れてこないときに永久に待たない（#16）．期限は rxStallLimit を縮めて試す
version(unittest)
{
    import std.complex : Complex;
    private alias RC = Complex!float;

    // flow が false の間は 0 サンプルを返す．delayUs は 1 回の読みの待ち，chunk は 1 回に返す上限
    private final class FlowReceiver : IContinuousReceiver!RC
    {
        size_t _numCh;
        ulong index;
        shared bool flow = true;
        shared long delayUs;
        shared ulong chunk = ulong.max;
        shared ulong maxSeen;       // singleReceive に渡された長さの最大

        this(size_t n) { _numCh = n; }
        string nameImpl() shared const @nogc { return "FlowReceiver"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return _numCh; }
        void singleReceive(scope RC[][] signal, scope const(ubyte)[] q, scope size_t[] rxsamples) @nogc {
            import core.thread : Thread;
            import core.time : usecs;
            {
                ulong m;
                do { m = atomicLoad(maxSeen); } while(signal[0].length > m && !cas(&maxSeen, m, cast(ulong) signal[0].length));
            }
            if(!atomicLoad(flow)) {
                foreach(i; 0 .. signal.length) rxsamples[i] = 0;
                Thread.sleep(200.usecs);
                return;
            }
            immutable d = atomicLoad(delayUs);
            if(d > 0) Thread.sleep(d.usecs);
            immutable n = min(signal[0].length, atomicLoad(chunk));
            foreach(i, e; signal) {
                foreach(j; 0 .. n) e[j] = RC(index + j, 0);
                rxsamples[i] = n;
            }
            index += n;
        }
        void startContinuousReceive(scope const(ubyte)[] q) @nogc { index = 0; }
        shared size_t nStop;
        void stopContinuousReceive(scope const(ubyte)[] q) @nogc { atomicOp!"+="(nStop, 1); }
    }

    // 録るのに captureMs かかる，装置に録る受信器
    private final class SlowCapture : IAlignedCaptureReceiver!RC
    {
        long captureMs;
        this(long ms) { captureMs = ms; }
        string nameImpl() shared const @nogc { return "SlowCapture"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        void singleReceive(scope RC[][], scope const(ubyte)[], scope size_t[]) @nogc { assert(0); }
        void startContinuousReceive(scope const(ubyte)[]) @nogc {}
        void stopContinuousReceive(scope const(ubyte)[]) @nogc {}
        size_t maxCaptureSamples() @nogc { return 100; }
        bool alignedCapture(scope RC[][] buffers, size_t alignSize) @nogc {
            import core.thread : Thread;
            import core.time : msecs;
            Thread.sleep(captureMs.msecs);
            foreach(j, ref e; buffers[0]) e = RC(j, 0);
            return true;
        }
    }

    private alias RxCtrl = CyclicRXController!RC;

    private immutable(ubyte)[] rxSend(RxCtrl ctrl, ubyte type, ulong[] args = [])
    {
        immutable(ubyte)[] resp;
        ubyte[8] sub = 0;
        ctrl.processMessage(sub ~ [type] ~ cast(ubyte[]) args, (scope const(ubyte)[] buf){ resp ~= buf; });
        return resp;
    }

    // 結果 [何件目][何本目][サンプル]．応答の最後まで読み切る
    private RC[][][] rxParse(immutable(ubyte)[] resp, size_t nstreams)
    {
        auto r = BinaryReader(resp);
        immutable cnt = r.read!ulong;
        RC[][][] ret;
        foreach(k; 0 .. cnt) {
            assert(r.read!ulong == nstreams);
            RC[][] one;
            foreach(i; 0 .. nstreams) {
                immutable n = r.read!ulong;
                one ~= r.readArray!RC(n).dup;
            }
            ret ~= one;
        }
        return ret;
    }

    private void rxSettle(RxCtrl ctrl)
    {
        import core.thread : Thread;
        import core.time : seconds, usecs;
        immutable deadline = MonoTime.currTime + 10.seconds;
        bool done;
        do {
            done = true;
            foreach(k; 0 .. ctrl.threadList.length)
                if(ctrl.threadList[k].tasksDone != ctrl.threadList[k].tasksPushed) done = false;
            if(!done) Thread.sleep(100.usecs);
        } while(!done && MonoTime.currTime < deadline);
        assert(done);
    }

    private void rxWaitFor(bool delegate() cond)
    {
        import core.thread : Thread;
        import core.time : seconds;
        immutable deadline = MonoTime.currTime + 10.seconds;
        while(!cond()) { assert(MonoTime.currTime < deadline); Thread.yield(); }
    }

    // 各ストリームが n サンプルで，値が連続していること
    private void rxCheckContent(RC[][] one, size_t n)
    {
        foreach(e; one) {
            assert(e.length == n);
            foreach(j, x; e) assert(x == RC(cast(ulong) e[0].re + j, 0));
        }
    }

    private void rxCheckZero(RC[][] one)
    {
        foreach(e; one) assert(e.length == 0);
    }
}

unittest
{
    import std.algorithm : all, map;
    import std.array : array;
    import core.thread : Thread;
    import core.time : msecs, seconds;
    import errlog;

    immutable oldStall = rxStallLimit;
    immutable oldLimit = rxMemoryLimit;
    scope(exit) { rxStallLimit = oldStall; rxMemoryLimit = oldLimit; }
    rxStallLimit = 300.msecs;
    immutable limit = rxStallLimit;
    enum ubyte start = 0b00010001, stop = 0b00010010, req = 0b00010100, fetchCmd = 0b00010101;
    immutable ubyte[8] zero8 = 0;

    // 2 スレッド（2 チャネルと 1 チャネル）の組．initStreaming を選べる
    static RxCtrl make(string nm, FlowReceiver[] devs, bool streaming = true, ulong alignSize = 10)
    {
        auto ctrl = new RxCtrl();
        ctrl.setup(nm, devs.map!(a => cast(IStreamer) a).array(), ["alignSize": JSONValue(alignSize), "initStreaming": JSONValue(streaming)]);
        ctrl.spawnDeviceThreads();
        return ctrl;
    }
    immutable base = rxPendingBytes_;

    // U1 / 出口 1：要求なしで取得．すぐ数 0．そのあと要求 → 取得は普通に通る
    {
        auto devs = [new FlowReceiver(2), new FlowReceiver(1)];
        auto ctrl = make("T16U1", devs);
        scope(exit) ctrl.killDeviceThreads();
        errlog.resetForTest();
        immutable t0 = MonoTime.currTime;
        assert(rxSend(ctrl, fetchCmd, [1, 1]) == zero8);
        assert(MonoTime.currTime - t0 < limit);
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "T16U1", "Result count exceeds outstanding requests: min 1, outstanding 0") == 1);
        assert(rxSend(ctrl, req, [20]) == [cast(ubyte)'S']);
        auto r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 3);
        assert(r.length == 1);
        rxCheckContent(r[0], 20);
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "T16U1") == 1);
        assert(rxPendingBytes_ == base);
    }

    // U2 / 出口 2：受信が止まっている．すぐ長さ 0．要求は捨てられ，あとで開始しても結果はずれない
    {
        auto devs = [new FlowReceiver(2), new FlowReceiver(1)];
        auto ctrl = make("T16U2", devs, false);
        scope(exit) ctrl.killDeviceThreads();
        errlog.resetForTest();
        assert(rxSend(ctrl, req, [30]) == [cast(ubyte)'S']);
        immutable t0 = MonoTime.currTime;
        auto r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 3);
        assert(MonoTime.currTime - t0 < limit);
        assert(r.length == 1);
        rxCheckZero(r[0]);
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "T16U2", "Receive loop is not running; 1 request(s) abandoned and returned with zero length") == 1);
        assert(errlog.testCount(ErrType.RX_ERROR, "T16U2") == 0);
        assert(rxSend(ctrl, fetchCmd, [1, 1]) == zero8);    // 捨てた要求は数えない：もう待っている要求は無い
        rxSend(ctrl, start);
        assert(rxSend(ctrl, req, [40]) == [cast(ubyte)'S']);
        r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 3);
        assert(r.length == 1);
        rxCheckContent(r[0], 40);
        assert(rxPendingBytes_ == base);
    }

    // U3：開始の命令の直後の取得は，出口 2 に当たらない
    {
        auto devs = [new FlowReceiver(2), new FlowReceiver(1)];
        auto ctrl = make("T16U3", devs, false);
        scope(exit) ctrl.killDeviceThreads();
        errlog.resetForTest();
        foreach(_; 0 .. 20) {
            rxSend(ctrl, start);
            assert(rxSend(ctrl, req, [10]) == [cast(ubyte)'S']);
            auto r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 3);
            assert(r.length == 1);
            rxCheckContent(r[0], 10);
            rxSend(ctrl, stop);
        }
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "T16U3") == 0);
        assert(errlog.testCount(ErrType.RX_ERROR, "T16U3") == 0);
    }

    // U4 / 出口 3：受信中だが 0 サンプルしか来ない．期限のあとに長さ 0．流れを戻せば次は正しい長さ
    {
        auto devs = [new FlowReceiver(2), new FlowReceiver(1)];
        auto ctrl = make("T16U4", devs);
        scope(exit) ctrl.killDeviceThreads();
        foreach(d; devs) atomicStore(d.flow, false);
        errlog.resetForTest();
        assert(rxSend(ctrl, req, [30]) == [cast(ubyte)'S']);
        immutable t0 = MonoTime.currTime;
        auto r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 3);
        immutable el = MonoTime.currTime - t0;
        assert(el >= limit && el < limit * 20);
        assert(r.length == 1);
        rxCheckZero(r[0]);
        assert(errlog.testCount(ErrType.RX_ERROR, "T16U4", "No samples for ") == 1);
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "T16U4") == 0);
        foreach(d; devs) atomicStore(d.flow, true);
        assert(rxSend(ctrl, req, [25]) == [cast(ubyte)'S']);
        r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 3);
        assert(r.length == 1);
        rxCheckContent(r[0], 25);
        assert(rxPendingBytes_ == base);
    }

    // U5：少しずつ届く．全体は期限の 3 倍かかっても，進んでいるかぎり待つ
    {
        auto devs = [new FlowReceiver(2), new FlowReceiver(1)];
        foreach(d; devs) { atomicStore(d.chunk, 5); atomicStore(d.delayUs, 10_000); }
        auto ctrl = make("T16U5", devs);
        scope(exit) ctrl.killDeviceThreads();
        errlog.resetForTest();
        assert(rxSend(ctrl, req, [450]) == [cast(ubyte)'S']);    // 10 ms ごとに 5 サンプル：約 900 ms
        immutable t0 = MonoTime.currTime;
        auto r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 3);
        assert(MonoTime.currTime - t0 > limit);
        assert(r.length == 1);
        rxCheckContent(r[0], 450);
        assert(errlog.testCount(ErrType.RX_ERROR, "T16U5") == 0);
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "T16U5") == 0);
    }

    // U6：期限より短く黙ってから流れる（時刻つきの開始の代わり）
    {
        auto devs = [new FlowReceiver(2), new FlowReceiver(1)];
        auto ctrl = make("T16U6", devs);
        scope(exit) ctrl.killDeviceThreads();
        foreach(d; devs) atomicStore(d.flow, false);
        errlog.resetForTest();
        assert(rxSend(ctrl, req, [30]) == [cast(ubyte)'S']);
        shared bool started;
        auto t = new Thread({
            atomicStore(started, true);
            Thread.sleep(100.msecs);
            foreach(d; devs) atomicStore(d.flow, true);
        });
        t.start();
        rxWaitFor(() => atomicLoad(started));   // 補助スレッドが動き出してから計時を始める
        auto r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 3);
        t.join();
        assert(r.length == 1);
        rxCheckContent(r[0], 30);
        assert(errlog.testCount(ErrType.RX_ERROR, "T16U6") == 0);
    }

    // U7：2 スレッドの片方だけが止まる．全チャネル長さ 0 で，流れている側の結果も取り除かれる．次の要求は両方でそろう
    {
        auto devs = [new FlowReceiver(2), new FlowReceiver(1)];
        auto ctrl = make("T16U7", devs);
        scope(exit) ctrl.killDeviceThreads();
        atomicStore(devs[0].flow, false);
        errlog.resetForTest();
        assert(rxSend(ctrl, req, [30]) == [cast(ubyte)'S']);
        auto r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 3);
        assert(r.length == 1);
        rxCheckZero(r[0]);
        assert(errlog.testCount(ErrType.RX_ERROR, "T16U7") == 1);
        atomicStore(devs[0].flow, true);
        assert(rxSend(ctrl, req, [25]) == [cast(ubyte)'S']);
        r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 3);
        assert(r.length == 1);
        rxCheckContent(r[0], 25);
        assert(rxPendingBytes_ == base);
    }

    // U8：最小数 2 で，1 件だけそろっている．1 件目は中身，2 件目は長さ 0
    {
        auto devs = [new FlowReceiver(2), new FlowReceiver(1)];
        auto ctrl = make("T16U8", devs);
        scope(exit) ctrl.killDeviceThreads();
        assert(rxSend(ctrl, req, [30]) == [cast(ubyte)'S']);
        rxWaitFor(() => ctrl.threadList.all!(t => t._requestDoneQueue.length >= 1));
        foreach(d; devs) atomicStore(d.flow, false);
        assert(rxSend(ctrl, req, [20]) == [cast(ubyte)'S']);
        errlog.resetForTest();
        auto r = rxParse(rxSend(ctrl, fetchCmd, [2, 2]), 3);
        assert(r.length == 2);
        rxCheckContent(r[0], 30);
        rxCheckZero(r[1]);
        assert(errlog.testCount(ErrType.RX_ERROR, "T16U8", "No samples for ") == 1);
        foreach(d; devs) atomicStore(d.flow, true);
        assert(rxSend(ctrl, req, [10]) == [cast(ubyte)'S']);
        r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 3);
        assert(r.length == 1);
        rxCheckContent(r[0], 10);
        assert(rxPendingBytes_ == base);
    }

    // U9：装置に録る受信器．録音が期限の 3 倍かかっても待つ．止めた状態での取得は，すぐ長さ 0
    {
        auto ctrl = new RxCtrl();
        ctrl.setup("T16U9", [cast(IStreamer) new SlowCapture(900)], ["alignSize": JSONValue(16)]);
        ctrl.spawnDeviceThreads();
        scope(exit) ctrl.killDeviceThreads();
        errlog.resetForTest();
        assert(rxSend(ctrl, req, [30]) == [cast(ubyte)'S']);
        immutable t0 = MonoTime.currTime;
        auto r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 1);
        assert(MonoTime.currTime - t0 > limit);
        assert(r.length == 1 && r[0][0].length == 30);
        assert(errlog.testCount(ErrType.RX_ERROR, "T16U9") == 0);

        rxSend(ctrl, stop);
        rxSettle(ctrl);
        assert(rxSend(ctrl, req, [30]) == [cast(ubyte)'S']);
        immutable t1 = MonoTime.currTime;
        r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 1);
        assert(MonoTime.currTime - t1 < limit);
        assert(r.length == 1 && r[0][0].length == 0);
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "T16U9", "Receive loop is not running") == 1);
        rxWaitFor(() => ctrl.threadList[0]._requestDoneQueue.length >= 1);     // 捨てた要求は，デバイススレッドが移し，次の命令で手放される
        assert(rxSend(ctrl, fetchCmd, [0, 0]) == zero8);
        assert(rxPendingBytes_ == base);
    }

    // U10：一時停止の中は開始のタスクが残っているので，出口 2 でなく出口 3．再開すれば通り，合計は戻る
    {
        auto devs = [new FlowReceiver(2), new FlowReceiver(1)];
        auto ctrl = make("T16U10", devs);
        scope(exit) ctrl.killDeviceThreads();
        ctrl.pauseDeviceThreads();
        rxWaitFor(() => ctrl.threadList.all!(t => t.state == IControllerThread.State.PAUSE));
        errlog.resetForTest();
        assert(rxSend(ctrl, req, [30]) == [cast(ubyte)'S']);
        immutable t0 = MonoTime.currTime;
        auto r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 3);
        assert(MonoTime.currTime - t0 >= limit);
        assert(r.length == 1);
        rxCheckZero(r[0]);
        assert(errlog.testCount(ErrType.RX_ERROR, "T16U10", "No samples for ") == 1);
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "T16U10") == 0);
        ctrl.resumeDeviceThreads();
        assert(rxSend(ctrl, req, [25]) == [cast(ubyte)'S']);
        r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 3);
        assert(r.length == 1);
        rxCheckContent(r[0], 25);
        assert(rxPendingBytes_ == base);
    }
}


// 取得の見直し（#16 のレビュー）
unittest
{
    import std.algorithm : all, map;
    import std.array : array;
    import core.thread : Thread;
    import core.time : msecs, seconds;
    import errlog;

    immutable oldStall = rxStallLimit;
    immutable oldLimit = rxMemoryLimit;
    scope(exit) { rxStallLimit = oldStall; rxMemoryLimit = oldLimit; }
    rxStallLimit = 300.msecs;
    enum ubyte start = 0b00010001, stop = 0b00010010, req = 0b00010100, fetchCmd = 0b00010101;
    immutable ubyte[8] zero8 = 0;
    immutable S = [cast(ubyte)'S'];
    immutable F = [cast(ubyte)'F'];
    immutable base = rxPendingBytes_;

    static RxCtrl make(string nm, FlowReceiver[] devs, bool streaming, ulong alignSize = 10)
    {
        auto ctrl = new RxCtrl();
        ctrl.setup(nm, devs.map!(a => cast(IStreamer) a).array(), ["alignSize": JSONValue(alignSize), "initStreaming": JSONValue(streaming)]);
        ctrl.spawnDeviceThreads();
        return ctrl;
    }

    // 長い枠でも，singleReceive に渡す長さは maxReceiveChunk 以下．枠の境界と中身は変わらない
    {
        enum ulong a = 3 * maxReceiveChunk + 5;
        auto devs = [new FlowReceiver(1)];
        auto ctrl = make("T16Chunk", devs, true, a);
        scope(exit) ctrl.killDeviceThreads();
        assert(rxSend(ctrl, req, [a]) == S);
        auto r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 1);
        assert(r.length == 1);
        rxCheckContent(r[0], a);
        assert(atomicLoad(devs[0].maxSeen) <= maxReceiveChunk);
        assert(atomicLoad(devs[0].maxSeen) > 0);
        assert(rxPendingBytes_ == base);
    }

    // 開始のタスクが，一時停止の後ろで未完了のうちに取得しても，出口 2 に当たらない
    {
        auto devs = [new FlowReceiver(2), new FlowReceiver(1)];
        auto ctrl = make("T16Gate", devs, false);
        scope(exit) ctrl.killDeviceThreads();
        ctrl.pauseDeviceThreads();
        rxWaitFor(() => ctrl.threadList.all!(t => t.state == IControllerThread.State.PAUSE));
        rxSend(ctrl, start);      // 一時停止のタスクの後ろ．再開まで未完了で，受信中でもない
        assert(rxSend(ctrl, req, [10]) == S);
        errlog.resetForTest();
        shared bool started;
        auto t = new Thread({
            atomicStore(started, true);
            Thread.sleep(100.msecs);
            ctrl.resumeDeviceThreads();
        });
        t.start();
        rxWaitFor(() => atomicLoad(started));
        auto r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 3);
        t.join();
        assert(r.length == 1);
        rxCheckContent(r[0], 10);
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "T16Gate") == 0);
        assert(errlog.testCount(ErrType.RX_ERROR, "T16Gate") == 0);
    }

    // 諦める取得の応答の書き出しが先に失敗しても，捨てた要求は戻らない
    {
        auto devs = [new FlowReceiver(2), new FlowReceiver(1)];
        auto ctrl = make("T16Throw", devs, false);
        scope(exit) ctrl.killDeviceThreads();
        assert(rxSend(ctrl, req, [30]) == S);
        bool thrown;
        try {
            ubyte[8] sub = 0;
            ulong[2] mm = [1, 1];
            ctrl.processMessage(sub ~ [fetchCmd] ~ cast(ubyte[]) mm[], (scope const(ubyte)[] buf){ throw new Exception("send failed"); });
        } catch(Exception e) { thrown = true; }
        assert(thrown);
        rxSend(ctrl, start);
        assert(rxSend(ctrl, req, [40]) == S);
        auto r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 3);
        assert(r.length == 1);
        rxCheckContent(r[0], 40);      // 古い 30 サンプルの要求の結果ではない
        assert(rxPendingBytes_ == base);
    }

    // 一時停止中に kill しても，受信を止める操作は 1 回だけ（onPause の分．onFinish は止めない）
    {
        auto devs = [new FlowReceiver(1)];
        auto ctrl = make("T22Pause", devs, true);
        rxWaitFor(() => ctrl.threadList[0]._started);
        ctrl.pauseDeviceThreads();
        rxWaitFor(() => atomicLoad(devs[0].nStop) == 1 && ctrl.threadList[0].state == IControllerThread.State.PAUSE);
        ctrl.killDeviceThreads();
        rxWaitFor(() => ctrl.allDeviceThreadsFinished());
        assert(atomicLoad(devs[0].nStop) == 1);
    }

    // 取得の待ちの最中に終了の合図が立つと，待ちを切り上げて長さ 0 を返し，rxPendingBytes_ は釣り合う（#22）
    {
        auto devs = [new FlowReceiver(1)];
        auto ctrl = make("T22Stop", devs, true);
        scope(exit) { atomicStore(stop_signal_called, false); ctrl.killDeviceThreads(); }
        atomicStore(devs[0].flow, false);       // サンプルが来ない．60 秒の諦めには遠い
        rxStallLimit = 60.seconds;
        assert(rxSend(ctrl, req, [10]) == S);
        errlog.resetForTest();
        auto t = new Thread({
            Thread.sleep(300.msecs);
            atomicStore(stop_signal_called, true);
        });
        t.start();
        immutable t0 = MonoTime.currTime;
        auto r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 1);
        immutable took = MonoTime.currTime - t0;
        t.join();
        assert(took < 20.seconds);
        assert(r.length == 1 && r[0][0].length == 0);
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "T22Stop", "server is shutting down; 1 request(s) abandoned") == 1);
        rxStallLimit = 300.msecs;
        atomicStore(stop_signal_called, false);
        atomicStore(devs[0].flow, true);
        rxWaitFor(() => ctrl.threadList[0]._requestDoneQueue.length >= 1);
        ctrl.processMessage(zero8[] ~ [stop], (scope const(ubyte)[] buf){});
        ctrl.dropOwed();
        assert(rxPendingBytes_ == base);
    }

    // 捨てた要求が，別のコントローラの要求を上限で塞がない
    {
        auto devsA = [new FlowReceiver(1)];
        auto devsB = [new FlowReceiver(1)];
        auto a = make("T16A", devsA, false);
        scope(exit) a.killDeviceThreads();
        auto b = make("T16B", devsB, true);
        scope(exit) b.killDeviceThreads();
        rxMemoryLimit = rxPendingBytes_ + 100 * RC.sizeof;
        assert(rxSend(a, req, [100]) == S);
        assert(rxSend(b, req, [1]) == F);      // 上限いっぱい
        auto r = rxParse(rxSend(a, fetchCmd, [1, 1]), 1);
        assert(r.length == 1 && r[0][0].length == 0);
        rxWaitFor(() => a.threadList[0]._requestDoneQueue.length >= 1);     // デバイススレッドが移した
        assert(rxSend(b, req, [1]) == S);      // A の分を手放して通る
        r = rxParse(rxSend(b, fetchCmd, [1, 1]), 1);
        assert(r.length == 1 && r[0][0].length == 1);
        assert(rxPendingBytes_ == base);
    }

    // streamers が空：結果を作れない取得は消費に数えず，未返却の数はアンダーフローしない
    {
        auto ctrl = new RxCtrl();
        ctrl.setup("T16Empty", [], ["alignSize": JSONValue(10)]);
        ctrl.spawnDeviceThreads();
        scope(exit) ctrl.killDeviceThreads();
        rxSend(ctrl, fetchCmd, [1, 0]);
        assert(rxSend(ctrl, fetchCmd, [1, 1]) == zero8);
    }
}
