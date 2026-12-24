module controller.cyclicrx;

import core.atomic;
import core.sync.event;
import core.stdc.stdlib : free, realloc;
import core.lifetime;
import core.time : Duration, MonoTime, msecs, seconds;

import std.algorithm : min, max, map;
import std.array : array;
import std.exception;
import std.experimental.allocator;
import std.format;
import std.json;

import controller;
import stopflag : peerClosed;
import errlog : currentMark, reportsFailure;
import device;
import multithread;
import utils;
import types;
import errlog;
import settingfile : ConfigError;
version(unittest) import stopflag : stop_signal_called;


// 完了の待ち行列の長さ．受信結果の取得の最小数はこれを超えられない
enum size_t maxResultQueueLength = 1024;

// alignSize の上限．Replay の受信の格子の計算（alignSize × 間引き比）が桁あふれしないための値（#21）
enum ulong maxAlignSize = 1UL << 32;

// singleReceive 1 回に渡す長さの上限（サンプル）．枠が長くても 1 回の呼び出しを短くして，_progress が進むようにする（#16）
// shortcut: USRP の最低レート（約 60 kS/s）でも 1 回の呼び出しは 20 秒未満．これより低いレートの装置を足すときは見直す
enum size_t maxReceiveChunk = 1 << 20;

// 受け付けて，まだ取り出されていない受信要求のバッファーの合計（プロセス全体）の上限．設定 JSON の "maxReceiveBytes" で変える
__gshared size_t rxMemoryLimit;

// 受信結果の Part の flags（v3.1 の設計 §2.5）
enum PartFlag : uint { hasTime = 1, lateStart = 2, gapsTruncated = 4, timeBroken = 8, gapsUnknown = 16 }

// 抜けの一覧の上限（結果一つ・ストリーマ一つにつき）
enum size_t maxGaps = 256;

// 0 で埋める抜けの上限 [s]．超える抜けは埋めずに TIME_BROKEN
enum double maxFillSec = 10;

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
        _firstOk = alloc.makeArray!bool(this.streamers.length);
        _firstInfo = alloc.makeArray!GridStart(this.streamers.length);
        _track = alloc.makeArray!Track(this.streamers.length);
        _stash = alloc.makeArray!(C[])((cast(shared) this)._numTotalStream);
        _state = alloc.makeArray!RunState(this.streamers.length);
        _own = alloc.makeArray!ReceiveRequest(2 * maxResultQueueLength + 1);
    }


    override
    void onFinish()
    {
        // onStart の前に kill された場合は，受信を始めていないので止めない
        // 一時停止中は onPause が止めている（kill で起きた場合に，もう一度止めない）
        if(_started && state != State.PAUSE) {
            foreach(size_t i, StreamerType d; this.streamers)
                if(_isStreaming || _state[i] != RunState.stopped)
                    d.stopContinuousReceive(null);
        }

        alloc.disposeMultidimensionalArray(_receiveBuffers);
        _receiveBuffers = null;
        alloc.dispose(_receiveDoneSamples);
        _receiveDoneSamples = null;
        alloc.dispose(_firstOk);
        alloc.dispose(_firstInfo);
        foreach(ref t; _track) free(t.spans);
        alloc.dispose(_track);
        _track = null;
        foreach(e; _stash) alloc.dispose(e);
        alloc.dispose(_stash);
        _stash = null;
        _firstOk = null;
        _firstInfo = null;
        alloc.dispose(_state);
        _state = null;
        alloc.dispose(_own);
        _own = null;
        _nOwn = _nDone = _nBefore = 0;
    }


    override
    void onStart()
    {
        if(atomicLoad(_isStreaming)) this._startAll(null);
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


    // 起動時と再開の開始．失敗したストリーマは「動いている」にしない
    private void _startAll(scope const(ubyte)[] query) @nogc
    {
        this._resetForStart();
        bool all = true;
        foreach(size_t i, StreamerType d; this.streamers) {
            if(reportsFailure({ d.startContinuousReceive(query); }))
                _state[i] = reportsFailure({ d.stopContinuousReceive(null); }) ? RunState.unknown : RunState.stopped;
            else
                _state[i] = RunState.running;
            all &= _state[i] == RunState.running;
        }
        if(!all) this._stopRunning();
        atomicStore(_isStreaming, all);
    }


    // このスレッドの一つでも開始に失敗したら，残りも止める（要求が録れず，読まないまま流れ続けるため）
    private void _stopRunning() @nogc
    {
        foreach(size_t i, StreamerType d; this.streamers)
            if(_state[i] == RunState.running) this._stopOne(i, d);
    }


    // TCP スレッド（SYNC・TIME_SYNC）も読む．onInit の前は止まっている
    public RunState runState(size_t i) shared @nogc { return i < _state.length ? atomicLoad(_state[i]) : RunState.stopped; }


    // 開始の命令．ストリーマごとに §1.5 の表に従う．一つでも開始するなら，録りかけの要求は頭から録り直す．
    // each（SYNC）があれば，時刻は query と atNs ではなく，ストリーマごとの each[i] を使う
    private void _startCommand(scope const(ubyte)[] query, ulong atNs, StartEntry* entries, scope const(SyncStart)[] each = null) @nogc
    {
        bool needed = query.length != 0;
        foreach(s; each) needed |= s.timed;
        foreach(st; _state) needed |= st != RunState.running;
        if(needed) {
            this._resetForStart();
            if(auto m = currentMark()) _startSeq = m.cmdSeq;
        }
        bool all = true;
        foreach(size_t i, StreamerType d; this.streamers) {
            immutable own = each.length ? startQuery(each[i]) : StartQuery.init;
            const(ubyte)[] q = each.length ? own.get : query;
            immutable timed = q.length != 0;
            auto r = startStreamer(_state[i], timed, timed ? timeUseOf(d, each.length ? each[i].atNs : atNs) : 0, true, this.sourceName,
                { d.startContinuousReceive(q); }, { d.stopContinuousReceive(null); });
            if(entries !is null) entries[_firstSlot + i] = r;
            all &= _state[i] == RunState.running;
        }
        if(!all) {
            this._stopRunning();
            if(entries !is null)
                foreach(i; 0 .. _state.length) entries[_firstSlot + i].action = 3, entries[_firstSlot + i].timeUse = 0;
        }
        atomicStore(_isStreaming, all);     // 一つでも動いていなければ，要求は録れないので，止まっていると数える
    }


    private StopEntry _stopOne(size_t i, StreamerType d) @nogc
    {
        return stopStreamer(_state[i], { d.stopContinuousReceive(null); });
    }


    private void _resetForStart() @nogc
    {
        _started = true;
        _blockPos = 0;
        _justStarted = true;    // 格子の切り替えは，最初の読みの前に onRunTick で行う
        _filler = false;
        _receiveDoneSamples[] = 0; // 受信完了サンプル数を初期化
        _lateRestarts = 0;          // 利用者の start と pause からの再開は，late の回数と「諦めた」状態を消す
        _lateGaveUp = false;
        _lateRecorded = false;
        _firstOk[] = false;
        this._resetTracks();
        // 録りかけは頭から録り直す（§1.5 の 4）．録り終えて完了キューの空きを待つものは録り直さない
        if(_requestNow.hasRequest && _requestNow.remain > 0) _requestNow.remain = _requestNow.buffer[0].length;
    }


    override
    void onRunTick()
    {
        // dbg.writefln("isStreaming=%s, alignSize=%s, _receiveBuffers.ptr=%s, _request.hasRequest=%s", _isStreaming, _alignSize, _receiveBuffers.ptr, _request.hasRequest);

        atomicOp!"+="(_ticks, 1);       // 止まっているときの取得が，失敗にする要求が残っていないかを確かめるのに使う

        // SYNC の成功が確定するまで持っていた要求を，録った順に完了キューへ移す
        while(_nDone != 0 && !atomicLoad(_holdDone) && !_requestDoneQueue.filled) {
            auto req = this._ownRemove(0);
            --_nDone;
            immutable pushed = _requestDoneQueue.push(req);
            assert(pushed);
            ++_completed;
        }

        // TCP スレッドが捨てた要求は，中身を入れずに完了キューへ移す（#16）
        if(_completed < atomicLoad(_failUpTo)) {
            this._failCurrent();
            return;
        }

        // 録り終えて完了キューの空きを待つ要求は，受信の状態や枠の切れ目によらず先に積む
        // （止まっている受信で未完了と数えられ，次の開始の要求が一枠遅れるため）．長さ 0 の要求は下の経路で積む
        if(_requestNow.hasRequest && _requestNow.remain == 0 && _requestNow.buffer[0].length != 0 && this._pushDone()) {
            if(_failPending > 0) --_failPending;
        }

        if(_capture !is null) {
            if(_isStreaming && !atomicLoad(_holdDone)) this._captureTick();
            return;
        }

        // 失敗が確定した要求は，データを待たずに失敗として完了キューへ移す（結果を待つ TCP のスレッドを塞がないため）．
        // 失敗が確定するのは，(a) どれかのスレッドが諦めて，その要求の group に印を付けたとき，(b) このスレッドが諦めて，
        // 諦めた時点で積まれていた要求（_failPending 個）のとき，(c) 諦めた状態で受信中のとき．
        // 受信が止まっているとき，または諦めた後に限り，tick の先頭で要求を取り出す（通常の受信では，要求を取り出す時刻を従来のままにする）
        // SYNC の成功が確定するまでは失敗にしない（失敗した SYNC のあとは，次の開始で録り直す）
        immutable failing = !atomicLoad(_holdDone) && (_failPending > 0 || (_isStreaming && _lateGaveUp));
        if(!_isStreaming || failing) {
            this._loadRequest();
            if(_requestNow.hasRequest && (failing || this._groupFailed())) {
                this._failCurrent();
                return;
            }
        }

        if(_isStreaming) {
            if(_lateGaveUp) {
                import core.thread : Thread;
                import core.time : msecs;
                Thread.sleep(1.msecs);
                return;
            }

            // 開始か再開の後の最初の読みの前に，alignSize を揃える．この時点で，それより前のタスクは済み，要求はすべて待機列に入っている．
            // 処理中の要求があればその値，なければ待機列の先頭の要求の値，それも無ければ最後の変更の値（_blockPos = 0 なので捨て読みは入らない）
            if(_justStarted) {
                _justStarted = false;
                this._loadRequest();
                immutable a = _requestNow.hasRequest ? _requestNow.alignSize : _wantAlign;
                if(a != _alignSize) this._switchAlign(a);
            }

            // 録る要求が無ければ，残りの 0 だけの枠は書かずに進める（長い抜けを書く間，装置を読まないため）
            if(!_filler && this._unrecorded() == 0) this._skipZeros();

            size_t idx;
            size_t si;
            bool late = false;
            foreach(StreamerType s; this.streamers){
                C[][32] _tmpbuffers;
                size_t[32] dones;
                assert(s.numChannel <= dones.length, "Too many channels in a single streamer.");
                // 抜けの0と置き場のサンプルが残る間は，装置から読まない
                immutable filling = _track[si].zeros != 0 || _track[si].held != 0;
                if(filling) this._fill(si, idx, s.numChannel);
                // 枠が埋まったストリーマーには読みに行かない（空のバッファーは受信器が受け付けない）．他のストリーマーを待つ間，枠を保つ
                bool full = false;
                foreach(i; 0 .. s.numChannel) {
                    auto rest = _receiveBuffers[idx + i][_receiveDoneSamples[idx + i] .. $];
                    _tmpbuffers[i] = rest[0 .. min(rest.length, maxReceiveChunk)];
                    if(_tmpbuffers[i].length == 0) full = true;
                }

                if(!filling && !full) {
                    s.singleReceive(_tmpbuffers[0 .. s.numChannel], null, dones[0 .. s.numChannel]);

                    immutable got = dones[0];
                    foreach(d; dones[0 .. s.numChannel]) if(d != 0) { atomicOp!"+="(_progress, 1); break; }

                    // サンプルが来ている間は late の印を読まない
                    if(got == 0 && _grid[si] !is null && _grid[si].takeLate()) {
                        late = true;
                        break;      // 残りのストリーマーは読まず，すぐ予約し直す
                    }

                    // 時刻つきの開始（予約し直しを含む）の後の最初のサンプル．予約した刻みは結果の startTick にする．
                    // 予約し直した後は，全ストリーマーで揃うまで情報を保っておく
                    if(got > 0 && !_lateRecorded && _grid[si] !is null && !_firstOk[si])
                        _firstOk[si] = _grid[si].takeFirstSample(_firstInfo[si]);

                    if(got == 0 || !this._accept(si, idx, s.numChannel, got))
                        _receiveDoneSamples[idx .. idx + s.numChannel] += dones[0 .. s.numChannel];
                }

                // 次のスレッドへ
                idx += s.numChannel;
                ++si;
            }

            // late command：このスレッドの全ストリーマを同じ格子の時刻に予約し直す
            if(late) {
                this._regrid();
                return;
            }

            if(_lateRestarts > 0 && !_lateRecorded) this._recordLateStart();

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

            // 取り出した（または処理中の）要求が，ほかのスレッドの諦めで失敗になっていたら，受信データを捨てて失敗として積む
            if(_requestNow.hasRequest && this._groupFailed()) {
                this._failCurrent();
                return;
            }

            // 受信要求があり、かつすべてのバッファーが受信完了している場合は、受信したデータを要求されたバッファーに書き込む
            if(_requestNow.hasRequest && allDone) {
                import std.algorithm : min;
                if(_requestNow.alignSize != _alignSize) { this._switchAlign(_requestNow.alignSize); return; }
                size_t num = min(_requestNow.remain, _alignSize);
                // dbg.writefln("remain=%s, alignSize=%s, num=%s", _requestNow.remain, _alignSize, num);

                if(num != 0) this._stampFrame(_requestNow.stamps, _requestNow.buffer[0].length - _requestNow.remain, num);

                foreach(i, e; _receiveBuffers)
                    _requestNow.buffer[i][$ - _requestNow.remain .. $ - _requestNow.remain + num] = e[0 .. num];
                
                _requestNow.remain -= num;

                // リクエストが完了したら，完了キューに追加
                if(_requestNow.remain == 0 && this._pushDone() && _failPending > 0) --_failPending;    // 保持中に録れた，失敗にする予定だった要求
            }
        }
    }


    // 録り終えた現在の要求を完了キューへ移す．空きが無ければ false．
    // SYNC の成功が確定するまでは _own に持ち，次の要求を続きの枠から録る（持っているものがあれば，順を保つためその後ろに並べる）
    private bool _pushDone() @nogc
    {
        if(atomicLoad(_holdDone) || _nDone != 0) {
            if(_nOwn + 1 >= _own.length) return false;     // 失敗したときに録りかけを戻す分を残す
            this._ownInsert(_nDone, this._takeCurrent());
            ++_nDone;
            return true;    // _completed は完了キューへ移すときに数える
        }
        if(_requestDoneQueue.filled) return false;
        immutable pushed = _requestDoneQueue.push(this._takeCurrent());
        assert(pushed);
        ++_completed;
        return true;
    }


    private ReceiveRequest _takeCurrent() @nogc
    {
        ReceiveRequest r;
        r.alignSize = _requestNow.alignSize;
        r.buffer = cast(shared) _requestNow.buffer;
        r.group = _requestNow.group;
        r.stamps = cast(shared) _requestNow.stamps;
        _requestNow.hasRequest = false;
        _requestNow.buffer = null;
        _requestNow.group = null;
        _requestNow.stamps = null;
        return r;
    }


    private void _ownInsert(size_t at, ReceiveRequest r) @nogc
    {
        foreach_reverse(i; at .. _nOwn) _own[i + 1] = _own[i];
        _own[at] = r;
        ++_nOwn;
    }


    private ReceiveRequest _ownRemove(size_t at) @nogc
    {
        auto r = _own[at];
        foreach(i; at + 1 .. _nOwn) _own[i - 1] = _own[i];
        --_nOwn;
        return r;
    }


    // まだ録り終えていない要求の数
    private size_t _unrecorded() @nogc
    {
        return (_requestNow.hasRequest ? 1 : 0) + (_nOwn - _nDone) + _requestWaitQueue.lengthAcquire;
    }


    // late command の後，このスレッドの全ストリーマを止めて，共通の k で t0 + k×alignSize サンプルに予約し直す
    private void _regrid() @nogc
    {
        _firstOk[] = false;
        _lateRecorded = false;
        this._resetTracks();    // 予約し直した開始の値は，最初のサンプルで入れ直す

        if(_lateRestarts >= maxLateRestarts) {
            this._giveUp("gave up after 5 restarts", this._stopAll());
            return;
        }

        // 始め直せないストリーマー（HackRF など）が同じスレッドにあると，共通の時刻に揃えられない
        foreach(g; _grid) {
            if(g is null) {
                this._giveUp("cannot re-arm because this controller thread has a streamer that cannot restart on the grid", this._stopAll());
                return;
            }
        }

        if(!this._stopAll()) {    // 止めて残りを捨てる．一部だけ late のときも，全員を同じ時刻に揃えるため
            this._giveUp("could not stop the receiver cleanly to re-arm it (an exception, or the old data was not drained within 1 second or 10000 reads; see the server log)", false);
            return;
        }

        // 同じ k で同じ t1 になるのは，刻みのレートと，k に対する刻みの間隔が全ストリーマーで等しいときだけ
        double tick0;
        long step0;
        foreach(i, g; _grid) {
            double t;
            long st;
            if(!g.gridPeriod(_alignSize, t, st) || (i > 0 && (t != tick0 || st != step0))) {
                this._giveUp("cannot re-arm because the streamers do not share the same tick rate and sample period", true);
                return;
            }
            tick0 = t;
            step0 = st;
        }

        immutable double margin = 0.1 * (1 << _lateRestarts);
        ulong k = 0;
        foreach(g; _grid)
            k = max(k, g.nextGridIndex(_alignSize, margin));

        bool ok = k != ulong.max;
        if(ok) {
            foreach(g; _grid)
                ok &= g.restartOnGrid(_alignSize, k);
        }
        if(!ok) {
            this._giveUp("could not re-arm the start", this._stopAll());
            return;
        }

        // 格子の原点に数え直す（処理中の受信要求は，late のストリーマが 1 サンプルも出していないので進んでいない）
        _receiveDoneSamples[] = 0;
        _blockPos = k * _alignSize;     // 予約し直した開始は t0 + k×alignSize．alignSize の変更が新しい格子を t0 から数えるために要る（#20）
        _filler = false;
        ++_lateRestarts;
    }


    // このスレッドの全ストリーマーを止める（始め直せないものは普通の stop）．全部止められたらtrue
    private bool _stopAll() @nogc
    {
        bool ok = true;
        size_t si;
        _stopUnknown = false;
        foreach(StreamerType s; this.streamers) {
            if(_grid[si] !is null) ok &= _grid[si].stopForRegrid();
            else { ok &= !reportsFailure({ s.stopContinuousReceive(null); }); _stopUnknown = true; }   // HackRF など：stop は記録でしか失敗が分からない
            ++si;
        }
        return ok;
    }


    // 予約し直した試行で，全ストリーマーの最初のサンプルが揃ったら，記録を1件入れる（結果を積む前に呼ぶ）．
    // 最初のサンプルが予約の刻みより遅いときは，その分を抜けとして0で埋める（_accept）
    private void _recordLateStart() @nogc
    {
        foreach(i, g; _grid)
            if(g is null || !_firstOk[i]) return;

        _lateRecorded = true;
        size_t bad = size_t.max;
        foreach(i, ref f; _firstInfo)
            if(f.hasActual && f.actualTick != f.reservedTick) { bad = i; break; }

        auto f = _firstInfo[0];
        if(bad == size_t.max) {
            reportf(ErrType.RX_LATE_COMMAND, this.sourceName,
                "late command: could not start at t0=%.9f s; started at t1=%.9f s (t0 + %llu x %llu samples, attempt %u)",
                f.t0, f.t1, f.k, cast(ulong) _alignSize, f.attempt);
        } else {
            reportf(ErrType.RX_LATE_COMMAND, this.sourceName,
                "late command: could not start at t0=%.9f s; started at t1=%.9f s (t0 + %llu x %llu samples, attempt %u); the first sample was at tick %lld, not the reserved tick %lld",
                f.t0, f.t1, f.k, cast(ulong) _alignSize, f.attempt, _firstInfo[bad].actualTick, _firstInfo[bad].reservedTick);
        }
    }


    private void _resetTracks() @nogc
    {
        foreach(ref t; _track) {
            auto spans = t.spans;
            immutable cap = t.capSpans;
            t = Track.init;
            t.spans = spans;
            t.capSpans = cap;
        }
    }


    // この開始の最初のサンプルで，時刻の基準を決める．pos はその受信の位置．時刻が分からなければ tps は0のまま
    private void _beginTrack(size_t si, ulong pos) @nogc
    {
        auto t = &_track[si];
        t.seen = true;
        double rate;
        long step, tick;
        if(_timing[si] is null || _grid[si] is null || !_grid[si].gridPeriod(_alignSize, rate, step) || step <= 0 || step % _alignSize != 0) return;
        immutable long tps = step / cast(long) _alignSize;
        if(_firstOk[si]) t.startTick = _firstInfo[si].reservedTick;       // 時刻つきの開始（予約し直しを含む）
        else if(_timing[si].lastRxTick(rate, tick)) t.startTick = tick;   // 時刻なしの開始
        else return;
        t.tps = cast(uint) tps;
        t.tickRate = rate;
        t.anchor = t.originTick = t.startTick - cast(long) pos * tps;
    }


    // 枠の done の位置に読んだ n サンプルの前の抜けを調べる．抜けがあれば，サンプルを置き場に移して先に0を書き，true を返す
    private bool _accept(size_t si, size_t idx, size_t nch, size_t n) @nogc
    {
        auto t = &_track[si];
        immutable done = _receiveDoneSamples[idx];
        immutable ulong pos = _blockPos + done;
        if(!t.seen) this._beginTrack(si, pos);

        long gap;
        if(t.tps != 0) {
            long tick;
            if(_timing[si].lastRxTick(t.tickRate, tick)) {
                // 埋める数は名目の位置から求める（再開の時刻が格子に乗らない分の誤差を積まない）
                immutable d = tick - (t.anchor + cast(long) pos * t.tps);
                if(d != 0) gap = ezsdrGapSamples(d, t.tps);
                t.resume = tick;
                if(gap < 0) {
                    reportf(ErrType.RX_ERROR, this.sourceName, "the device time went backwards by %lld samples; the times of this result are not reliable", -gap);
                    this._mark(t.brokenAt, pos);
                    t.anchor = tick - cast(long) pos * t.tps;
                    gap = 0;
                }
            } else {
                this._mark(t.unknownAt, pos);
                t.lost = true;      // 数えられなかった抜けは，次の時刻のある読みで 0 になる
                return false;
            }
        } else if(_drops[si] !is null) {
            bool lost;
            gap = _drops[si].takeDropped(lost);
            if(lost) { this._mark(t.unknownAt, pos); t.lost = true; }
        }
        if(gap > 0) {
            immutable rate = t.tps != 0 ? t.tickRate / t.tps : _drops[si].dropRate();
            if(rate > 0 && gap > rate * maxFillSec) {       // 後ろへの飛びと同じ扱い：今の時刻から数え直す
                reportf(ErrType.RX_ERROR, this.sourceName, "a gap of %lld samples (%.3f s, longer than %.0f s) was not zero-filled; the times of this result are not reliable", gap, gap / rate, maxFillSec);
                this._mark(t.brokenAt, pos);
                if(t.tps != 0) t.anchor = t.resume - cast(long) pos * t.tps;
                gap = 0;
            }
        }
        if(gap <= 0) { t.lost = false; return false; }

        foreach(i; idx .. idx + nch) {
            if(_stash[i].length < n) {
                alloc.dispose(_stash[i]);
                _stash[i] = alloc.makeArray!C(n);      // 抜けのときだけ．大きくするときにだけ確保し直す
                if(_stash[i].length != n) { this._mark(t.unknownAt, pos); t.lost = true; return false; }
            }
            _stash[i][0 .. n] = _receiveBuffers[i][done .. done + n];
        }
        t.zeros = gap;
        t.zerosLost = t.lost;
        t.lost = false;
        t.held = n;
        t.heldAt = 0;
        this._fill(si, idx, nch);
        return true;
    }


    // このスレッドの全ストリーマが 1 枠以上の 0 を残し，枠が空のとき，丸ごと 0 の枠を O(1) で飛ばす（位置は書いたときと同じ）．
    // 読んでいるストリーマが一つでもあれば飛ばさない（singleThread で複数本のとき）
    private void _skipZeros() @nogc
    {
        ulong n = ulong.max;
        foreach(ref t; _track) n = min(n, t.zeros / _alignSize);
        if(n == 0 || n == ulong.max) return;
        foreach(d; _receiveDoneSamples) if(d != 0) return;
        n *= _alignSize;
        foreach(ref t; _track) t.zeros -= n;
        _blockPos += n;
        atomicOp!"+="(_progress, 1);
    }


    // 抜けの0と，置き場に移したサンプルを，枠に書けるだけ書く
    private void _fill(size_t si, size_t idx, size_t nch) @nogc
    {
        auto t = &_track[si];
        size_t done = _receiveDoneSamples[idx];
        immutable len = _receiveBuffers[idx].length;
        immutable before = done;
        if(t.zeros != 0 && done < len) {
            immutable n = cast(size_t) min(t.zeros, len - done);
            foreach(i; idx .. idx + nch) _receiveBuffers[i][done .. done + n] = C(0, 0);
            this._addSpan(t, _blockPos + done, n);
            t.zeros -= n;
            done += n;
        }
        if(t.zeros == 0 && t.held != 0 && done < len) {
            immutable n = min(t.held, len - done);
            foreach(i; idx .. idx + nch) _receiveBuffers[i][done .. done + n] = _stash[i][t.heldAt .. t.heldAt + n];
            t.held -= n;
            t.heldAt += n;
            done += n;
        }
        if(done == before) return;
        _receiveDoneSamples[idx .. idx + nch] = done;
        atomicOp!"+="(_progress, 1);
    }


    private void _addSpan(Track* t, ulong pos, ulong count) @nogc
    {
        // 前の枠より前に終わったものは要らない
        if(t.nSpans != 0 && t.spans[t.nSpans - 1].pos + t.spans[t.nSpans - 1].count <= _blockPos) t.nSpans = 0;
        if(t.nSpans == t.capSpans) {
            immutable cap = t.capSpans != 0 ? t.capSpans * 2 : 16;
            auto p = cast(Span*) realloc(t.spans, cap * Span.sizeof);
            if(p is null) { this._mark(t.unknownAt, pos); return; }
            t.spans = p;
            t.capSpans = cap;
        }
        t.spans[t.nSpans++] = Span(pos, count, t.resume, t.zerosLost);
    }


    // 今の枠で最初の位置を残す（要求が枠の途中で終わるとき，後の位置では付け損なう）
    private void _mark(ref ulong at, ulong pos) @nogc
    {
        if(at == ulong.max || at < _blockPos) at = pos;
    }


    // Part の開始の欄を書き，抜けの欄を空にする．pos は結果の先頭の受信の位置
    private void _stampStart(ref Stamp e, size_t si, ulong pos) @nogc
    {
        auto t = &_track[si];
        immutable timed = t.tps != 0;
        e.flags = (timed ? PartFlag.hasTime : 0) | (_lateRestarts > 0 ? PartFlag.lateStart : 0);
        e.ticksPerSample = t.tps;
        e.tickRate = timed ? t.tickRate : 0;
        e.startSeq = _startSeq;
        e.startTick = timed ? t.startTick : 0;
        e.firstTick = timed ? t.anchor + cast(long) pos * t.tps : 0;
        e.originTick = timed ? t.originTick : 0;
        e.droppedTotal = 0;
        e.nGaps = 0;
    }


    // 今の枠の先頭 num サンプルを結果の at の位置に写すときに，時刻と抜けを書く．
    // 結果の先頭で開始の欄を書くので，録り直し（開始）で書き換わる
    private void _stampFrame(Stamp[] stamps, size_t at, size_t num) @nogc
    {
        immutable ulong begin = _blockPos - _alignSize;
        foreach(si, ref e; stamps) {
            auto t = &_track[si];
            if(at == 0) this._stampStart(e, si, begin);
            foreach(ref s; t.spans[0 .. t.nSpans]) {
                immutable lo = max(s.pos, begin), hi = min(s.pos + s.count, begin + num);
                if(lo >= hi) continue;
                immutable ulong offset = at + (lo - begin);
                e.droppedTotal += hi - lo;
                if(s.lost) e.flags |= PartFlag.gapsUnknown;
                auto last = e.nGaps != 0 ? &e.gaps[e.nGaps - 1] : null;
                if(last !is null && last.offset + last.count == offset && last.resumeTick == s.resume)
                    last.count += hi - lo;      // 枠をまたいだ抜け
                else if(e.nGaps < maxGaps)
                    e.gaps[e.nGaps++] = Gap(offset, hi - lo, s.resume);
                else
                    e.flags |= PartFlag.gapsTruncated;
            }
            if(t.brokenAt >= begin && t.brokenAt < begin + num) e.flags |= PartFlag.timeBroken;
            if(t.unknownAt >= begin && t.unknownAt < begin + num) e.flags |= PartFlag.gapsUnknown;
        }
    }


    // 諦める．この時点で処理中だった要求と待機列にあった要求を失敗にする（後の start をまたいでも，長さ0で返す）．
    // 失敗にした要求には group の印を付け，ほかのスレッドも同じ要求を失敗として返す
    private void _giveUp(const(char)[] reason, bool stopped) @nogc
    {
        _lateGaveUp = true;
        _state[] = stopped ? RunState.stopped : RunState.unknown;    // 開始の判定では止まっている扱い（停止が失敗したら分からない）
        _failPending = this._unrecorded();
        reportf(ErrType.RX_LATE_COMMAND, this.sourceName, "late command: %.*s; %s. Stop and start the receive loop again",
            cast(int) reason.length, reason.ptr,
            !stopped ? "the stop failed, so reception may still be running".ptr
                     : _stopUnknown ? "stop requested (result unknown for streamers without grid restart, such as HackRF)".ptr : "reception is stopped".ptr);
    }


    private void _loadRequest() @nogc
    {
        if(_requestNow.hasRequest) return;
        ReceiveRequest req;
        // 失敗した SYNC で録り直す要求は，待機列より先
        immutable redo = _nOwn > _nDone;
        if(redo) req = this._ownRemove(_nDone);
        if(redo || _requestWaitQueue.pop(req)) {
            _requestNow.buffer = cast(shared(C)[][]) req.buffer;
            _requestNow.remain = req.buffer[0].length;
            _requestNow.alignSize = req.alignSize;
            _requestNow.group = req.group;
            _requestNow.stamps = cast(Stamp[]) req.stamps;
            _requestNow.hasRequest = true;
        }
    }


    private bool _groupFailed() @nogc
    {
        return _requestNow.group !is null && atomicLoad(_requestNow.group.failed);
    }


    // 現在の要求（なければ待機列の先頭）を，長さ0の失敗として完了キューへ移す．group に印を付け，同じ要求を持つ他のスレッドにも知らせる．
    // TCP スレッドが捨てた要求（番号が _failUpTo 以下で，まだ完了していない先頭の 1 件。#16）も，これで移す
    private bool _failCurrent() @nogc
    {
        import core.thread : Thread;
        import core.time : msecs;

        if(_requestDoneQueue.filled || _nDone != 0) {      // 持っている要求より先には積まない
            Thread.sleep(1.msecs);
            return false;
        }

        this._loadRequest();    // 捨てられた要求は，まだ待機列にあることがある
        if(!_requestNow.hasRequest) return false;

        ReceiveRequest req;
        req.alignSize = _requestNow.alignSize;
        req.buffer = cast(shared) _requestNow.buffer;
        req.group = _requestNow.group;
        foreach(si, ref e; _requestNow.stamps) {
            this._stampStart(e, si, 0);
            e.firstTick = 0;
        }
        req.stamps = cast(shared) _requestNow.stamps;
        req.failed = true;
        if(req.group !is null) atomicStore(req.group.failed, true);
        _requestNow.hasRequest = false;
        _requestNow.buffer = null;
        _requestNow.group = null;
        _requestNow.stamps = null;
        if(_failPending > 0) --_failPending;

        immutable pushed = _requestDoneQueue.push(req);   // 空きは上で確かめた
        assert(pushed);
        ++_completed;
        return true;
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
        CaptureTime time;
        req.failed = !_capture.alignedCapture(cast(C[][]) req.buffer, _alignSize, time);
        foreach(ref e; cast(Stamp[]) req.stamps) {     // 装置に録る受信器のストリーマは一つ．抜けは無い（録音の失敗は結果の失敗）
            e.startSeq = _startSeq;
            if(req.failed || time.tps == 0) continue;
            e.flags = PartFlag.hasTime;
            e.ticksPerSample = time.tps;
            e.tickRate = time.tickRate;
            e.startTick = e.originTick = time.originTick;
            e.firstTick = time.firstTick;
        }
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
        foreach(size_t i, StreamerType s; this.streamers) {
            if(_isStreaming) s.stopContinuousReceive(null);
            else if(_state[i] == RunState.unknown) this._stopOne(i, s);
        }
    }


    override
    void onResume()
    {
        if(atomicLoad(_isStreaming)) this._startAll(null);
    }


  private:
    bool _started;                  // onStart を通った（onFinish が受信を止めるかの判定）
    shared bool _isStreaming;       // TCP スレッドも読む（受信が動いていないかの判定）
    shared bool _holdDone;          // SYNC の開始のあと，成功が確定するまで，録り終えた要求を完了キューへ移さない（開始の作業が立てる）
    ReceiveRequest[] _own;          // [0, _nDone) は録り終えて完了キューへ移していないもの，[_nDone, _nOwn) は録り直すもの
    size_t _nDone, _nOwn;
    size_t _nBefore;                // _own の先頭のうち，SYNC の開始より前に録り終えていた数（失敗しても録り直さない）
    size_t _failBefore;             // SYNC の開始の前の _failPending
    ulong _completed;               // 完了キューへ積んだ数（このスレッドだけが書く）
    shared ulong _ticks;            // onRunTick の回数（このスレッドだけが書く）
    RunState[] _state;              // ストリーマごと．_isStreaming は全部が running のときだけ真（諦めた後は _lateGaveUp が別に持つ）
    size_t _firstSlot;              // このスレッドの最初のストリーマの，コントローラの中の番号
    ulong _startSeq;                // 今の受信を始めた START の cmdSeq．起動時の開始は 0
    Track[] _track;                 // ストリーマごとの時刻と抜け
    C[][] _stash;                   // チャネルごと：抜けの後ろのサンプルの置き場
    IRxTiming[] _timing;            // streamers と同じ並び．時刻を答えない受信器は null
    IRxDropCounter[] _drops;        // 同じく，捨てた数を答えない受信器は null
    shared ulong _failUpTo;         // TCP スレッドが書く．この番号までの要求は捨てられた
    shared ulong _progress;         // サンプルが届いた回数と，録音が戻った回数．TCP スレッドが「進んでいるか」を見る
    shared bool _capturing;         // 装置が録音している間
    size_t _alignSize;
    size_t _wantAlign;      // 最後の変更の命令の値．次の開始で使う
    ulong _blockPos;        // 今の枠の先頭の位置（受信開始からのサンプル数）
    bool _justStarted;      // 開始か再開の後，まだ一度も読んでいない（一時停止の中の変更を最初の読みの前に反映するため）
    bool _filler;           // 今の枠は格子に合わせるための捨て読み
    IAlignedCaptureReceiver!C _capture;     // 装置に録る受信器のときだけ非null
    IGridRestartReceiver!C[] _grid;         // streamers と同じ並び．始め直せない受信器は null
    uint _lateRestarts;
    bool _lateGaveUp;
    bool _stopUnknown;                      // 直前の _stopAll に，結果の分からない stop（始め直せないストリーマー）があった
    size_t _failPending;                    // 諦めた時点で積まれていて，まだ失敗として返していない要求の数
    bool _lateRecorded;                     // 今の試行の成功を記録した
    bool[] _firstOk;                        // 今の試行で最初のサンプルが届いた（_grid と同じ並び）
    GridStart[] _firstInfo;
    enum maxLateRestarts = 5;
    C[][] _receiveBuffers;
    size_t[] _receiveDoneSamples;
    // ReceiveRequest _request;

    size_t _numTotalStream() shared {
        size_t dst;
        foreach(shared(StreamerType) s; this.streamers)
            dst += s.numChannel;
        
        return dst;
    }

    // 1回の受信要求（全スレッドに同じものを積む）の共有の印．どれかのスレッドが失敗にしたら立てる．Mallocator で確保し，全スレッドの分を手放したときに解放する
    static struct ReqGroup {
        bool failed;
        size_t refs;    // まだ手放していないスレッドの分の数．TCP スレッドだけが触る
    }

    static struct ReceiveRequest {
        // shared(NotifiedLazy!bool)* pdone;
        size_t alignSize;   // 受け付けた時点の alignSize
        shared(C[][]) buffer;
        bool failed;
        shared(ReqGroup)* group;
        shared(Stamp)[] stamps;     // ストリーマごと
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
        shared(ReqGroup)* group;
        Stamp[] stamps;
    }

    static struct Gap { ulong offset, count; long resumeTick; }

    // 先頭の 64 バイトは，ワイヤの Part の nGaps までと同じ並び（v3.1 の設計 §2.5）
    static struct Stamp {
        uint flags, ticksPerSample;
        double tickRate = 0;
        ulong startSeq;
        long startTick, firstTick, originTick;
        ulong droppedTotal, nGaps;
        Gap[maxGaps] gaps;
    }
    enum stampHead = Stamp.gaps.offsetof;
    static assert(stampHead == 8 * ulong.sizeof && Gap.sizeof == 3 * ulong.sizeof);

    static struct Span { ulong pos, count; long resume; bool lost; }       // 0 で埋めた所（pos は受信の位置）．lost は数えられなかった抜けを含む

    static struct Track {
        bool seen;              // この開始の最初のサンプルを見た
        uint tps;               // 1 サンプルあたりの刻み．0 なら時刻なし
        double tickRate = 0;
        long anchor;            // 受信の位置 0 の名目の刻み
        long startTick, originTick;
        ulong zeros;            // これから書く 0 の数
        long resume;            // 抜けのあとの最初のサンプルの刻み
        size_t held, heldAt;    // 置き場に残る数と，その先頭
        ulong brokenAt = ulong.max, unknownAt = ulong.max;      // 時刻が後ろへ飛んだ位置と，抜けを数えられなかった位置
        bool lost, zerosLost;   // まだ 0 にしていない数えられなかった抜けがある．今書いている 0 がそれを含む
        Span* spans;            // 今の枠に掛かる 0（malloc）
        size_t nSpans, capSpans;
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
            _list ~= e;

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
            foreach(ref d; _streamers_tmp) {
                thread.registerStreamer(d);
                thread._grid ~= cast(IGridRestartReceiver!C) d;
                thread._timing ~= cast(IRxTiming) d;
                thread._drops ~= cast(IRxDropCounter) d;
            }
            if(_streamers_tmp.length == 1) thread._capture = cast(IAlignedCaptureReceiver!C) _streamers_tmp[0];

            this.registerThread(thread);
            thread.start();
        } else {
            foreach(i, d; _streamers_tmp) {
                auto thread = new CyclicRXControllerThread!C(this._alignSize, this._initStreaming);
                thread.registerStreamer(d);
                thread._firstSlot = i;
                thread._grid ~= cast(IGridRestartReceiver!C) d;
                thread._timing ~= cast(IRxTiming) d;
                thread._drops ~= cast(IRxDropCounter) d;
                thread._capture = cast(IAlignedCaptureReceiver!C) d;

                this.registerThread(thread);
                thread.start();
            }
        }

        _streamers_tmp = null;
        _idleSeen = new ulong[this.threadList.length];
        _idleReady = new size_t[this.threadList.length];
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
    void processMessage(uint cmd, scope const(ubyte)[] payload, scope void delegate(scope const(ubyte)[]) writer)
    {
        dbg.writefln("cmd = %s, payload.length = %s [bytes]", cmd, payload.length);

        auto reader = BinaryReader(payload);
        // 本体が u64 の並びの命令は，長さがちょうどでなければ断る
        ulong arg(size_t i, size_t n)
        {
            enforce(payload.length == n * ulong.sizeof, "Malformed payload");
            auto r = BinaryReader(payload[i * ulong.sizeof .. $]);
            return r.read!ulong;
        }

        switch(cmd) {
        case Cmd.SET_PARAM, Cmd.GET_PARAM:
            this.paramCommand(cmd, payload, writer);
            break;

        case Cmd.START:        // ループ受信の開始
            auto query = parseStartArgs(payload);
            ulong atNs = startAtNs(payload);     // 作業の列へ移すので，immutable にしない
            if(!this.roomForCommand()) break;
            auto entries = newResponse(_list.length, StartEntry(RunState.unknown, 3));
            foreach(size_t i, ThreadType t; this.threadList) {
                if(!t.invoke(function(CyclicRXControllerThread!C thread, ref UniqueArray!ubyte query, ulong atNs, shared(StartEntry)* entries){
                    thread._startCommand(query.array, atNs, cast(StartEntry*) entries);
                }, query.dup, atNs, cast(shared(StartEntry)*) entries.ptr)) this.reportQueueFull();
            }
            break;

        case Cmd.STOP:        // ループ受信の終了
            enforce(payload.length == 0, "STOP takes no payload");
            if(!this.roomForCommand()) break;
            auto stopped = newResponse(_list.length, StopEntry(RunState.unknown, RunState.unknown));
            foreach(size_t i, ThreadType t; this.threadList) {
                if(!t.invoke(function(CyclicRXControllerThread!C thread, shared(StopEntry)* entries){
                    atomicStore(thread._isStreaming, false);
                    foreach(size_t si, thread.StreamerType s; thread.streamers) {
                        auto r = thread._stopOne(si, s);
                        if(entries !is null) (cast(StopEntry*) entries)[thread._firstSlot + si] = r;
                    }
                    // 諦めた後に受け付けた要求も，STOP の後の tick で失敗として返す（この時点で待っている分まで）
                    if(thread._lateGaveUp)
                        thread._failPending = thread._unrecorded();
                }, cast(shared(StopEntry)*) stopped.ptr)) this.reportQueueFull();
            }
            break;

        case Cmd.RX_SET_ALIGN:         // alignSizeの変更
            ulong newAlignSize = arg(0, 1);      // 作業の列へ移すので，immutable にしない
            if(newAlignSize == 0) {
                reportf(ErrType.COMMAND_REJECTED, name, "alignSize of 0; alignSize not changed");
                break;
            }
            ulong alignLimit;
            if(!this.alignSizeAllowed(newAlignSize, alignLimit)) {
                reportf(ErrType.COMMAND_REJECTED, name, "alignSize of %llu exceeds the limit %llu; alignSize not changed", newAlignSize, alignLimit);
                break;
            }
            if(!this.roomForCommand()) break;   // 積めないときは，受け付ける値も変えない
            this._alignSize = newAlignSize;

            foreach(size_t i, ThreadType t; this.threadList) {
                if(!t.invoke(function(CyclicRXControllerThread!C thread, ulong newAlignSize){
                    thread._wantAlign = newAlignSize;
                }, newAlignSize)) this.reportQueueFull();
            }
            break;

        case Cmd.RX_REQUEST:        // 受信要求
            immutable size_t numRecvSamples = arg(0, 1);
            dbg.writefln("numRecvSamples = %s", numRecvSamples);

            // 受信要求を各スレッドにプッシュする
            this.pushReceiveRequest(numRecvSamples);
            break;

        case Cmd.RX_FETCH:        // 受信結果の取得
            immutable size_t minResult = arg(0, 2);
            immutable size_t maxResult = arg(1, 2);
            dbg.writefln("maxResult = %s, minResult = %s", maxResult, minResult);

            // 各スレッドから受信結果をポップする
            this.popReceiveResult(maxResult, minResult, writer);
            break;

        default:
            dbg.writefln("Unsupported command %s", cmd);
            reportf(ErrType.COMMAND_REJECTED, name, "Unknown command 0x%02X", cmd);
            break;
        }
    }


    override
    void abortStart()
    {
        foreach(ThreadType t; this.threadList)
            if(!t.invoke(function(CyclicRXControllerThread!C thread){
                auto m = currentMark();
                atomicStore(thread._isStreaming, false);
                foreach(size_t si, thread.StreamerType s; thread.streamers) {
                    thread._stopOne(si, s);
                    if(m !is null && m.response !is null)
                        with((cast(StartEntry*) (m.response + 2 * ulong.sizeof))[thread._firstSlot + si]) { action = 3; timeUse = 0; }
                }
                // SYNC の失敗：開始のあとに録り終えて持っていた要求と録りかけは，次の開始で頭から録り直す
                if(atomicLoad(thread._holdDone)) {
                    if(thread._requestNow.hasRequest) thread._ownInsert(thread._nDone, thread._takeCurrent());
                    thread._nDone = thread._nBefore;
                    // この開始の中の遅刻の諦めは取り消す（あとの STOP で，残した要求を失敗にしない）
                    thread._failPending = thread._failBefore;
                    thread._lateGaveUp = false;
                    atomicStore(thread._holdDone, false);
                }
            })) this.reportQueueFull();
    }


    override Direction direction() { return Direction.rx; }
    override bool sharesThread() { return _singleThread; }


    override
    RunState streamerState(size_t i)
    {
        return _singleThread ? this.threadList[0].runState(i) : this.threadList[i].runState(0);
    }


    override
    void queueSyncStart(scope const(SyncStart)[] starts)
    {
        size_t first;
        foreach(ThreadType t; this.threadList) {
            auto mine = makeUniqueArray!SyncStart(t.streamers.length);
            mine.array[] = starts[first .. first + mine.length];
            first += mine.length;
            if(!t.invoke(function(CyclicRXControllerThread!C thread, ref UniqueArray!SyncStart starts){
                // 開始より前に録り終えて完了キューの空きを待つ要求は，失敗しても録り直さない
                if(thread._requestNow.hasRequest && thread._requestNow.remain == 0 && thread._requestNow.buffer[0].length != 0
                   && thread._nOwn + 1 < thread._own.length) {
                    thread._ownInsert(thread._nDone, thread._takeCurrent());
                    ++thread._nDone;
                    if(thread._failPending > 0) --thread._failPending;
                }
                thread._nBefore = thread._nDone;
                thread._failBefore = thread._failPending;
                atomicStore(thread._holdDone, true);
                thread._startCommand(null, 0, null, starts.array);
            }, move(mine))) this.reportQueueFull();
        }
    }


    override
    void releaseSyncHold()
    {
        foreach(ThreadType t; this.threadList) atomicStore(t._holdDone, false);
    }


    override
    JSONValue describe()
    {
        return JSONValue([
            "direction": JSONValue("rx"),
            "sampleType": JSONValue(elementTypeName!C),
            "alignSize": JSONValue(_alignSize),
            "streamers": describeStreamers(_list),
            "commands": commandList(Cmd.START, Cmd.STOP, Cmd.SET_PARAM, Cmd.GET_PARAM, Cmd.RX_REQUEST, Cmd.RX_FETCH, Cmd.RX_SET_ALIGN),
        ]);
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
        // 受信要求を破棄する．group は最後のスレッドの分を手放したときに解放する
        if(req.group !is null) {
            auto g = cast(ThreadType.ReqGroup*) req.group;
            if(--g.refs == 0) alloc.dispose(g);
            req.group = null;
        }
        if(req.stamps !is null) {
            alloc.dispose(cast(ThreadType.Stamp[]) req.stamps);
            req.stamps = null;
        }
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


    /// 積めたら true．断った理由は記録簿に入れる
    bool pushReceiveRequest(size_t numRecvSamples)
    {
        // 装置の録音領域を超える要求は断る
        if(numRecvSamples > _maxCaptureSamples) {
            dbg.writefln("Cannot push receive request: %s samples exceed the device's capture size %s.", numRecvSamples, _maxCaptureSamples);
            reportf(ErrType.COMMAND_REJECTED, name, "Capture area exceeded: %llu samples requested, device capacity %llu", cast(ulong) numRecvSamples, cast(ulong) _maxCaptureSamples);
            return false;
        }

        if(numRecvSamples == 0) {
            reportf(ErrType.COMMAND_REJECTED, name, "Receive request of 0 samples");
            return false;
        }

        this.dropOwed();   // 捨てた要求のバッファーを先に手放す（合計から引かれる）

        // 取り出されていない要求の合計がメモリーの上限を超える要求は断る（桁あふれしない形で比べる）
        immutable ulong channels = this._numTotalStreamAllThread;
        immutable perSample = channels * C.sizeof;
        bool exceeds() { return perSample != 0 && numRecvSamples > (rxMemoryLimit - min(rxPendingBytes_, rxMemoryLimit)) / perSample; }
        if(exceeds()) foreach(r; rxControllers_) r.dropOwed();    // 完了キューを読むのは TCP スレッドだけなので，ほかのコントローラの分も SPSC の決まりを守る
        if(exceeds()) {
            if(numRecvSamples <= ulong.max / perSample)
                reportf(ErrType.COMMAND_REJECTED, name, "Receive request too large: %llu samples x %llu channels needs %llu bytes, %llu bytes are pending, limit %llu bytes",
                        cast(ulong) numRecvSamples, channels, cast(ulong) numRecvSamples * perSample, cast(ulong) rxPendingBytes_, cast(ulong) rxMemoryLimit);
            else
                reportf(ErrType.COMMAND_REJECTED, name, "Receive request too large: %llu samples x %llu channels needs more than the limit, %llu bytes are pending, limit %llu bytes",
                        cast(ulong) numRecvSamples, channels, cast(ulong) rxPendingBytes_, cast(ulong) rxMemoryLimit);
            return false;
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
            dbg.writefln("Cannot push receive request: all queues are filled.");
            reportf(ErrType.COMMAND_REJECTED, name, "Receive request queue full");
            return false;
        }

        // 全スレッドの分を先に確保し，どれか失敗したら何も積まずに断る
        if(this.threadList.length == 0) {
            reportf(ErrType.COMMAND_REJECTED, name, "No receive thread to take the request");
            return false;
        }
        auto reqs = alloc.makeArray!(ThreadType.ReceiveRequest)(this.threadList.length);
        scope(exit) alloc.dispose(reqs);
        if(reqs.length != this.threadList.length) {
            reportf(ErrType.COMMAND_REJECTED, name, "Cannot allocate a receive request of %llu samples", cast(ulong) numRecvSamples);
            return false;
        }
        bool allocated = true;
        foreach(size_t i, ThreadType t; this.threadList) {
            reqs[i] = this.makeReceiveRequest(t._numTotalStream, numRecvSamples);
            reqs[i].stamps = cast(shared) alloc.makeArray!(ThreadType.Stamp)(t.streamers.length);
            if(reqs[i].stamps.length != t.streamers.length) allocated = false;
            auto b = cast(C[][]) reqs[i].buffer;
            if(b.length != t._numTotalStream) allocated = false;
            foreach(e; b) if(e.length != numRecvSamples) allocated = false;
        }
        if(!allocated) {
            foreach(ref r; reqs) this.disposeReceiveRequest(r);
            reportf(ErrType.COMMAND_REJECTED, name, "Cannot allocate a receive request of %llu samples", cast(ulong) numRecvSamples);
            return false;
        }

        // 全スレッド共通の印．失敗した要求をスレッドの間で知らせる．各スレッドの分を手放すたびに数を減らし，0 で解放する（disposeReceiveRequest）
        auto group = cast(shared(ThreadType.ReqGroup)*) alloc.make!(ThreadType.ReqGroup)();
        if(group is null) {
            foreach(ref r; reqs) this.disposeReceiveRequest(r);
            reportf(ErrType.COMMAND_REJECTED, name, "Cannot allocate a receive request");
            return false;
        }
        (cast(ThreadType.ReqGroup*) group).refs = this.threadList.length;
        auto mark = currentMark();
        _requestSeqs[_accepted % $] = mark is null ? 0 : mark.cmdSeq;
        foreach(ref r; reqs) r.group = group;

        foreach(size_t i, ThreadType t; this.threadList)
            enforce(t._requestWaitQueue.push(reqs[i]));

        // すべてのスレッドに受信要求を送ったら成功を返す
        ++_accepted;
        return true;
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


    /// 本体は，先頭に本体の長さ（u64）を付けて書く（v3.1 の設計 §2.5）
    void popReceiveResult(size_t maxResult, size_t minResult, scope void delegate(scope const(ubyte)[]) writer)
    {
        void writeNoResult()
        {
            ulong[2] head = [ulong.sizeof, 0];
            writer(cast(ubyte[]) head[]);
        }

        // 満たせない数を待つと TCP スレッドが止まるので，断って結果の数 0 を返す．結果は取り出さない
        if(maxResult < minResult || minResult > maxResultQueueLength) {
            reportf(ErrType.COMMAND_REJECTED, name, "Invalid result count: max %llu, min %llu (max must be >= min, and min must be <= %llu); no result returned",
                    cast(ulong) maxResult, cast(ulong) minResult, cast(ulong) maxResultQueueLength);
            writeNoResult();
            return;
        }

        // 受け付けた要求の数を超える結果は，待っても来ない．断って結果の数 0 を返す（#16）
        immutable ulong outstanding = _consumed <= _accepted ? _accepted - _consumed : 0;
        if(minResult > outstanding) {
            reportf(ErrType.COMMAND_REJECTED, name, "Result count exceeds outstanding requests: min %llu, outstanding %llu; no result returned",
                    cast(ulong) minResult, outstanding);
            writeNoResult();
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

        // 永久に待たないよう，次の場合は待つのをやめる（#16，v3.1 の設計 §1.6）
        size_t numResult;
        bool stalled, shuttingDown, threadDead;
        _idleSeen[] = ulong.max;
        _idleReady[] = 0;
        immutable began = MonoTime.currTime;
        MonoTime peerChecked = began;
        while(1) {
            numResult = countReady();

            // 最小数以上の結果が得られたらループを抜ける
            if(numResult >= minResult)
                break;

            // 終了の合図が来たら諦める．待ち続けると docker stop の期限までに終われない
            if(atomicLoad(*_stopFlag)) {
                shuttingDown = true;
                numResult = countReady();
                break;
            }

            // 相手が接続を閉じたら，待つのをやめる．何も消費しない（要求も結果も次の接続に残る）
            if(_peerFd >= 0 && MonoTime.currTime - peerChecked >= 10.msecs) {
                peerChecked = MonoTime.currTime;
                if(peerClosed(_peerFd)) {
                    report(ErrType.COMMAND_REJECTED, name, "RX_FETCH: the client closed the connection while waiting; no result consumed");
                    if(auto m = currentMark()) m.peerGone = true;      // 閉じたソケットには何も書かない
                    return;
                }
            }

            // 終わったデバイススレッドがあれば，結果は揃わない
            if(this.anyDeviceThreadFinished) {
                threadDead = true;
                numResult = countReady();
                break;
            }

            // 実行されていない作業が残る間は，止まっているとも進まないとも数えない．
            // タスクの数を先に比べ，あとで受信中かを読む（数が等しければ，それを書き換えるタスクは残っていない）
            immutable now = MonoTime.currTime;
            bool pendingTasks, stopped;
            foreach(size_t i, ThreadType t; this.threadList)
                if(t.tasksDone != t.tasksPushed) pendingTasks = true;
            if(pendingTasks) {
                _stallSince[] = now;
                _idleSeen[] = ulong.max;
                if(now - began >= rxStallLimit) {
                    reportf(ErrType.COMMAND_REJECTED, name, "RX_FETCH: a command of this controller has not finished; no result consumed");
                    if(auto m = currentMark()) atomicStore(m.timedOut, true);
                    writeNoResult();
                    return;
                }
                Thread.yield();
                continue;
            }
            foreach(size_t i, ThreadType t; this.threadList) {
                if(_owed[i] == 0 && t._requestDoneQueue.length >= minResult) continue;
                if(!atomicLoad(t._isStreaming)) {
                    // 止まったあとの tick が 1 回まるごと済むまで待つ（諦めた要求は，その tick が失敗にして完了の列へ移す）
                    immutable ticks = atomicLoad(t._ticks);
                    immutable ready = t._requestDoneQueue.length;
                    if(_idleSeen[i] == ulong.max || ready != _idleReady[i]) { _idleSeen[i] = ticks; _idleReady[i] = ready; }
                    else if(ticks >= _idleSeen[i] + 2) stopped = true;
                    continue;
                }
                _idleSeen[i] = ulong.max;
                // 進みの数が 1 回も変わらないまま上限を超えた：装置が応答しない，late command，一時停止，スレッドの終了など
                immutable p = atomicLoad(t._progress);
                if(p != _stallProgress[i] || atomicLoad(t._capturing)) {    // 録音中は進んでいると数える
                    _stallProgress[i] = p;
                    _stallSince[i] = now;
                } else if(now - _stallSince[i] >= rxStallLimit) {
                    stalled = true;
                }
            }
            if(stopped) {
                // 判定のあいだに結果が積まれていたら（停止の直前に完成したものなど），普通に返す
                numResult = countReady();
                if(numResult >= minResult) break;
                // 何も消費しない（要求も結果も残る）
                reportf(ErrType.COMMAND_REJECTED, name, "RX_FETCH: the receiver is stopped (%llu request(s) waiting, %llu result(s) ready); start it and fetch again",
                        cast(ulong) (outstanding - numResult), cast(ulong) numResult);
                writeNoResult();
                return;
            }
            if(stalled) {
                numResult = countReady();
                break;
            }

            Thread.yield(); // まだ結果が得られない場合は，スレッドを一時停止して待機する
        }

        immutable ulong missing = numResult < minResult ? minResult - numResult : 0;
        immutable size_t nthreads = this.threadList.length;

        // そろっている numResult 件は先に全部取り出し，捨てる要求の状態を，書き出しの前にすべて確定する．
        // 書き出しが途中で失敗しても（送信の時間切れなど），スレッドごとの完了キューの数がずれず（#25），捨てた要求は戻らない．
        // 捨てた要求は，デバイススレッドが完了の列へ移し，TCP スレッドが取り除く
        // サーバは GC.disable() しているので，取得ごとの配列は GC で作らない
        auto reqs = alloc.makeArray!(ThreadType.ReceiveRequest)(numResult * nthreads);
        scope(exit) alloc.dispose(reqs);
        auto failed = alloc.makeArray!bool(numResult);
        scope(exit) alloc.dispose(failed);
        if(reqs.length != numResult * nthreads || failed.length != numResult) {
            reportf(ErrType.COMMAND_REJECTED, name, "Cannot allocate a receive result; no result returned");
            writeNoResult();
            return;
        }
        size_t popped;
        scope(exit) foreach(ref r; reqs[0 .. popped]) this.disposeReceiveRequest(r);
        foreach(i; 0 .. numResult) {
            foreach(size_t j, ThreadType t; this.threadList) {
                enforce(t._requestDoneQueue.pop(reqs[i * nthreads + j]));
                ++popped;
            }
        }
        immutable firstIndex = _consumed;     // この応答の最初の結果の，要求の通し番号
        if(nthreads != 0) _consumed += numResult + missing;   // スレッドが無いときは結果を作れないので，消費に数えない

        if(missing != 0) {
            foreach(size_t i, ThreadType t; this.threadList) {
                _owed[i] += missing;
                atomicStore(t._failUpTo, _consumed);
            }
            if(shuttingDown) {
                reportf(ErrType.COMMAND_REJECTED, name, "server is shutting down; %llu request(s) abandoned and returned with zero length", missing);
                if(auto m = currentMark()) atomicStore(m.timedOut, true);
            }
            else if(threadDead)
                reportf(ErrType.COMMAND_REJECTED, name, "A device thread of this controller has finished; %llu request(s) abandoned and returned with zero length", missing);
            else
                reportf(ErrType.RX_ERROR, name, "No samples for %llu s while waiting for a receive result; %llu request(s) abandoned and returned with zero length",
                        cast(ulong) rxStallLimit.total!"seconds", missing);
        }

        // 失敗は結果の単位で決める：どれかのスレッドが失敗した要求は，全スレッドの全チャネルを長さ0で返す
        // （長さの違うチャネルが混ざると，クライアントが配列にできない）．取り出した後でも，
        // どれかのスレッドが group に失敗の印を立てていれば同じである
        static bool isFailed(scope ThreadType.ReceiveRequest[] one)
        {
            foreach(ref req; one)
                if(req.failed || (req.group !is null && atomicLoad(req.group.failed))) return true;
            return false;
        }

        // 結果の間で group の印が変わると本体の長さがずれるので，先に一度だけ決める
        foreach(i; 0 .. numResult) failed[i] = isFailed(reqs[i * nthreads .. (i + 1) * nthreads]);

        // 失敗の結果を含む応答は ERROR にする（§1.6）．状態は最初の書き込みの前に決まるので，ここで記録する．
        // 捨てた要求（missing）があれば，上で記録している
        if(missing == 0) {
            ulong nFailed;
            foreach(f; failed) nFailed += f;
            if(nFailed != 0)
                reportf(ErrType.RX_ERROR, name, "RX_FETCH: the response contains %llu failed result(s)", nFailed);
        }

        ulong nStreamers, nChannels;
        foreach(ThreadType t; this.threadList) {
            nStreamers += t.streamers.length;
            nChannels += t._numTotalStream;
        }

        // Result = 見出し（u64 3 個）+ Part（u64 9 個 + 抜け 1 件につき u64 3 個）x nStreamers + チャネルごとの (u64 長さ + サンプル)
        ulong bodyLen = ulong.sizeof + (numResult + missing) * (3 * ulong.sizeof + nStreamers * 9 * ulong.sizeof + nChannels * ulong.sizeof);
        foreach(i; 0 .. numResult) {
            if(failed[i]) continue;
            foreach(ref req; reqs[i * nthreads .. (i + 1) * nthreads]) {
                foreach(C[] e; cast(C[][]) req.buffer) bodyLen += e.length * C.sizeof;
                foreach(ref e; cast(ThreadType.Stamp[]) req.stamps) bodyLen += e.nGaps * ThreadType.Gap.sizeof;
            }
        }

        ulong[2] head = [bodyLen, numResult + missing];
        writer(cast(ubyte[]) head[]);

        // one が null の結果は，諦めて取り出せなかったもの
        void writeOne(ThreadType.ReceiveRequest[] one, bool fail, ulong index)
        {
            ulong[3] result = [fail ? 1 : 0, _requestSeqs[index % $], nStreamers];   // status，requestCmdSeq，nStreamers
            writer(cast(ubyte[]) result[]);

            foreach(size_t j, ThreadType t; this.threadList) {
                size_t ch;
                foreach(si; 0 .. t.streamers.length) {
                    immutable numChannel = t.streamers[si].numChannel;
                    ulong[8] head = 0;
                    const(ThreadType.Gap)[] gaps;
                    if(one !is null) {
                        auto stamp = &(cast(ThreadType.Stamp[]) one[j].stamps)[si];
                        head[] = (cast(ulong*) stamp)[0 .. head.length];
                        if(fail) {      // 長さ 0 の結果には，サンプルに付く欄（firstTick，抜け，その印）を書かない
                            head[0] &= ~cast(ulong) (PartFlag.gapsTruncated | PartFlag.timeBroken | PartFlag.gapsUnknown);
                            head[4] = 0;
                            head[6 .. 8] = 0;
                        }
                        else gaps = stamp.gaps[0 .. cast(size_t) stamp.nGaps];
                    }
                    writer(cast(ubyte[]) head[]);
                    writer(cast(const(ubyte)[]) gaps);
                    rawWriteValue!ulong(writer, numChannel);
                    foreach(_; 0 .. numChannel) {
                        C[] e = fail ? null : (cast(C[][]) one[j].buffer)[ch];
                        rawWriteValue!ulong(writer, e.length);
                        writer(cast(ubyte[]) e);
                        ++ch;
                    }
                }
            }
        }

        foreach(i; 0 .. numResult)
            writeOne(reqs[i * nthreads .. (i + 1) * nthreads], failed[i], firstIndex + i);
        foreach(i; 0 .. missing)
            writeOne(null, true, firstIndex + numResult + i);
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
    ulong[] _idleSeen;              // 取得の待ちの間に，止まっていると見たときの _ticks
    size_t[] _idleReady;            // そのときの完了の列の長さ
    ulong[4 * maxResultQueueLength] _requestSeqs;   // 要求の通し番号 → RX_REQUEST の cmdSeq（捨てた要求の結果にも入れる）
    IStreamer[] _list;              // 設定の順のストリーマー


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


// unittest の命令の書き方：[u64 0][u8 種類][引数]．命令の番号と本体に直して processMessage に渡し，
// 応答は短い形に直す（要求は 'S'/'F'，取得は [u64 件数]{[u64 本数]{[u64 長さ][サンプル]}}）
version(unittest) private void rxMsg(Ctrl)(Ctrl ctrl, scope const(ubyte)[] msg, scope void delegate(scope const(ubyte)[]) writer)
{
    immutable type = msg[8];
    auto args = msg[9 .. $];
    static ubyte[] u64(ulong v) { return (cast(ubyte*) &v)[0 .. 8].dup; }

    switch(type) {
        case 0b00010001: ctrl.processMessage(Cmd.START, new ubyte[16], writer); break;
        case 0b00010010: ctrl.processMessage(Cmd.STOP, null, writer); break;
        case 0b00010011: ctrl.processMessage(Cmd.RX_SET_ALIGN, args, writer); break;
        case 0b00010100:
            auto r = BinaryReader(args);
            writer(cast(const(ubyte)[]) (ctrl.pushReceiveRequest(r.read!ulong) ? "S" : "F"));
            break;
        case 0b00010101:    // 引数は max, min の順
            ubyte[] resp;
            ctrl.processMessage(Cmd.RX_FETCH, args[8 .. 16] ~ args[0 .. 8], (scope const(ubyte)[] b){ resp ~= b; });
            auto r = BinaryReader(resp);
            immutable bodyLen = r.read!ulong;
            assert(bodyLen == r.length);
            immutable n = r.read!ulong;
            ubyte[] dst = u64(n);
            foreach(_; 0 .. n) {
                r.read!ulong; r.read!ulong;     // status，requestCmdSeq
                ulong nch;
                ubyte[] chs;
                foreach(__; 0 .. r.read!ulong) {
                    foreach(w; 0 .. 8) { immutable v = r.read!ulong; assert(w >= 1 && w <= 3 || v == 0 || (w == 0 && v == PartFlag.lateStart)); }    // 1〜3 は tickRate，startSeq，startTick
                    foreach(____; 0 .. r.read!ulong) {
                        immutable len = r.read!ulong;
                        chs ~= u64(len) ~ cast(ubyte[]) r.readArray!(Complex!float)(cast(size_t) len);
                        ++nch;
                    }
                }
                dst ~= u64(nch) ~ chs;
            }
            assert(r.length == 0);
            writer(dst);
            break;
        default: ctrl.processMessage(type, args, writer);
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
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    Thread.sleep(10.msecs);
    foreach(d; devs) assert(d.state == "start");

    ubyte[8] subargsLengthBinary = [0, 0, 0, 0, 0, 0, 0, 0];

    // 形の誤った開始は，どのデバイスにも届かない
    {
        import std.exception : assertThrown;
        static ubyte[] u64s(ulong[] v...) { return (cast(ubyte[]) v).dup; }
        ctrl.processMessage(Cmd.STOP, null, (scope const(ubyte)[] buf){});
        Thread.sleep(10.msecs);
        foreach(d; devs) assert(d.state == "stop");
        foreach(bad; [u64s(1), u64s(2, 0), u64s(0, 0, 0)])
            assertThrown!Exception(ctrl.processMessage(Cmd.START, bad, (scope const(ubyte)[] buf){}));
        Thread.sleep(10.msecs);
        foreach(d; devs) assert(d.state == "stop");
        ctrl.processMessage(Cmd.START, u64s(1, 123), (scope const(ubyte)[] buf){});
        Thread.sleep(10.msecs);
        foreach(d; devs) assert(d.state == "start");
    }
    foreach(_; 0 .. 10) {
        // ループ受信の開始
        immutable(ubyte)[] responseBinary;
        ulong[1] numRecv = [73];

        // 受信要求
        rxMsg(ctrl, subargsLengthBinary ~ [cast(ubyte)0b00010100] ~ cast(ubyte[])numRecv[], (const(ubyte)[] buf){
            responseBinary ~= buf;
        });

        ulong[2] minmaxRecv = [1, 1];

        // 受信結果の取得
        rxMsg(ctrl, subargsLengthBinary ~ [cast(ubyte)0b00010101] ~ cast(ubyte[])minmaxRecv[], (const(ubyte)[] buf){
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
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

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
            rxMsg(ctrl, subargsLengthBinary ~ [type] ~ cast(ubyte[]) args, (scope const(ubyte)[] buf){});
        }
        void changeAlign(ulong a) { send(0b00010011, [a]); }
        void request(ulong n) {
            immutable(ubyte)[] resp;
            ulong[1] num = [n];
            rxMsg(ctrl, subargsLengthBinary ~ [cast(ubyte)0b00010100] ~ cast(ubyte[]) num[], (const(ubyte)[] buf){ resp ~= buf; });
            assert(resp == [cast(ubyte)'S']);
        }
        // 結果を一つ取り出し，最初のストリームの先頭の番号を返す．各ストリームの先頭が al の倍数で，番号が連続していて NaN が無いことを確かめる
        // （スレッドの間では，開始からの位置は揃わない．各ストリームを自分の位置で見る）
        ulong fetch(ulong n, ulong al) {
            waitFor(() => ctrl.threadList.all!(t => t._requestDoneQueue.length >= 1));
            immutable(ubyte)[] resp;
            ulong[2] minmax = [1, 1];
            rxMsg(ctrl, subargsLengthBinary ~ [cast(ubyte)0b00010101] ~ cast(ubyte[]) minmax[], (const(ubyte)[] buf){ resp ~= buf; });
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

        bool alignedCapture(scope C[][] buffers, size_t alignSize, out CaptureTime) @nogc {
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
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    // 受信要求を出し，受け付けられたら結果を1つ取り出す
    ubyte[8] subargsLengthBinary = 0;
    immutable(ubyte)[] request(ulong n) {
        immutable(ubyte)[] resp;
        ulong[1] num = [n];
        rxMsg(ctrl, subargsLengthBinary ~ [cast(ubyte)0b00010100] ~ cast(ubyte[])num[], (const(ubyte)[] buf){ resp ~= buf; });
        if(resp == [cast(ubyte)'S']) {
            ulong[2] minmax = [1, 1];
            rxMsg(ctrl, subargsLengthBinary ~ [cast(ubyte)0b00010101] ~ cast(ubyte[])minmax[], (const(ubyte)[] buf){ resp ~= buf; });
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
    rxMsg(ctrl, subargsLengthBinary ~ [cast(ubyte)0b00010011] ~ cast(ubyte[]) newAlign[], (const(ubyte)[] buf){});
    request(30);
    assert(dev.lastAlignSize == 32);
    newAlign[0] = 0;
    rxMsg(ctrl, subargsLengthBinary ~ [cast(ubyte)0b00010011] ~ cast(ubyte[]) newAlign[], (const(ubyte)[] buf){});
    request(30);
    assert(dev.lastAlignSize == 32);

    // 失敗した受信は長さ0で返る．記録は，その長さ0の結果が見えるより前に入っている
    import errlog;
    import core.thread : Thread;
    errlog.resetForTest();
    {
        ulong[1] num = [50];
        immutable(ubyte)[] resp;
        rxMsg(ctrl, subargsLengthBinary ~ [cast(ubyte)0b00010100] ~ cast(ubyte[])num[], (const(ubyte)[] buf){ resp ~= buf; });
        assert(resp == [cast(ubyte)'S']);
        while(ctrl.threadList[0]._requestDoneQueue.length == 0) Thread.yield();    // 結果が見えた
        assert(errlog.testCount(ErrType.CAPTURE_FAILED, "TestCapture", "Capture failed: test reason") == 1);
        ulong[2] minmax = [1, 1];
        rxMsg(ctrl, subargsLengthBinary ~ [cast(ubyte)0b00010101] ~ cast(ubyte[])minmax[], (const(ubyte)[] buf){ resp ~= buf; });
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
    errlog.resetForTest();   // 同じ種類・出どころ・メッセージは件数にまとめられる
    assert(request(101) == [cast(ubyte)'F']);
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, "TestCaptureController", "Capture area exceeded") == 1);
    assert(errlog.testCount(ErrType.CAPTURE_FAILED, "TestCaptureController") == 0);    // 録音は始まっていない

    // 知らないコマンド
    errlog.resetForTest();
    rxMsg(ctrl, subargsLengthBinary ~ [cast(ubyte)0xEE], (const(ubyte)[] buf){});
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, "TestCaptureController", "Unknown command 0xEE") == 1);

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
        rxMsg(ctrl, subargsLengthBinary ~ [cast(ubyte)0b00010100] ~ cast(ubyte[])num[], (const(ubyte)[] buf){ r1 ~= buf; });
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
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
    assert(ctrl.threadList.length == 2);

    ubyte[8] sub = 0;
    foreach(_; 0 .. 2) {
        ulong[1] num = [25];
        rxMsg(ctrl, sub ~ [cast(ubyte)0b00010100] ~ cast(ubyte[]) num[], (scope const(ubyte)[] buf){});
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
        // 本体の書き出しは，長さと件数，結果の見出し，Part，チャネルの長さ，サンプルの順
        ulong[2] args = [1, 1];
        ctrl.processMessage(Cmd.RX_FETCH, cast(ubyte[]) args[], (scope const(ubyte)[] buf){
            if(++calls == 5) throw new Exception("send failed");
        });
    } catch(Exception e) { thrown = true; }
    assert(thrown);

    // どのスレッドにも 2 件目だけが残っている
    foreach(k; 0 .. ctrl.threadList.length) assert(ctrl.threadList[k]._requestDoneQueue.length == 1);
    ubyte[] resp;
    rxMsg(ctrl, sub ~ [cast(ubyte)0b00010101] ~ cast(ubyte[]) minmax[], (scope const(ubyte)[] buf){ resp ~= buf; });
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
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
    assert(ctrl.threadList.length == 2);
    immutable perSample = 3 * C.sizeof;

    ubyte[8] sub = 0;
    immutable(ubyte)[] send(ubyte type, ulong[] args = []) {
        immutable(ubyte)[] resp;
        rxMsg(ctrl, sub ~ [type] ~ cast(ubyte[]) args, (scope const(ubyte)[] buf){ resp ~= buf; });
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
        bool alignedCapture(scope C[][] buffers, size_t alignSize, out CaptureTime) @nogc { return true; }
    }

    immutable oldLimit = rxMemoryLimit;
    scope(exit) rxMemoryLimit = oldLimit;
    rxMemoryLimit = C.sizeof;       // 通常の受信なら alignSize 1 しか通らない

    auto ctrl = new CyclicRXController!C();
    ctrl.setup("TestCapLimit", [cast(IStreamer) new Cap], ["alignSize": JSONValue(16)]);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    ubyte[8] sub = 0;
    void changeAlign(ulong a) {
        ulong[1] arg = [a];
        rxMsg(ctrl, sub ~ [cast(ubyte)0b00010011] ~ cast(ubyte[]) arg[], (scope const(ubyte)[] buf){});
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
        bool alignedCapture(scope RC[][] buffers, size_t alignSize, out CaptureTime) @nogc {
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
        rxMsg(ctrl, sub ~ [type] ~ cast(ubyte[]) args, (scope const(ubyte)[] buf){ resp ~= buf; });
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
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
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

    // U2 / 出口 2：受信が止まっている．要求は捨てずに ERROR で結果 0 件を返し，開始のあとの取得で最初の枠から録れる
    {
        auto devs = [new FlowReceiver(2), new FlowReceiver(1)];
        auto ctrl = make("T16U2", devs, false);
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
        errlog.resetForTest();
        assert(rxSend(ctrl, req, [30]) == [cast(ubyte)'S']);
        immutable t0 = MonoTime.currTime;
        assert(rxSend(ctrl, fetchCmd, [1, 1]) == zero8);
        assert(rxSend(ctrl, fetchCmd, [1, 1]) == zero8);    // 何も消費していない
        assert(MonoTime.currTime - t0 < limit);
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "T16U2", "RX_FETCH: the receiver is stopped (1 request(s) waiting, 0 result(s) ready); start it and fetch again") == 2);
        assert(errlog.testCount(ErrType.RX_ERROR, "T16U2") == 0);
        rxSend(ctrl, start);
        auto r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 3);
        assert(r.length == 1);
        rxCheckContent(r[0], 30);
        foreach(e; r[0]) assert(e[0] == RC(0, 0));      // 開始の後の最初の枠から
        assert(rxPendingBytes_ == base);
    }

    // U3：開始の命令の直後の取得は，出口 2 に当たらない
    {
        auto devs = [new FlowReceiver(2), new FlowReceiver(1)];
        auto ctrl = make("T16U3", devs, false);
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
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
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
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
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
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
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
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
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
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
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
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
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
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
        assert(rxSend(ctrl, fetchCmd, [1, 1]) == zero8);
        assert(MonoTime.currTime - t1 < limit);
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "T16U9", "RX_FETCH: the receiver is stopped") == 1);
        rxSend(ctrl, start);
        r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 1);
        assert(r.length == 1 && r[0][0].length == 30);
        assert(rxPendingBytes_ == base);
    }

    // U10：一時停止の中は開始のタスクが残っている．要求を捨てずに，期限のあと TIMEOUT．再開すれば同じ要求が録れる
    {
        auto devs = [new FlowReceiver(2), new FlowReceiver(1)];
        auto ctrl = make("T16U10", devs);
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
        ctrl.pauseDeviceThreads();
        rxWaitFor(() => ctrl.threadList.all!(t => t.state == IControllerThread.State.PAUSE));
        errlog.resetForTest();
        assert(rxSend(ctrl, req, [30]) == [cast(ubyte)'S']);
        auto mark = errlog.newCommandMark(9);
        scope(exit) errlog.release(mark);
        immutable t0 = MonoTime.currTime;
        errlog.setMark(mark);
        assert(rxSend(ctrl, fetchCmd, [1, 1]) == zero8);
        errlog.setMark(null);
        assert(MonoTime.currTime - t0 >= limit);
        assert(atomicLoad(mark.timedOut));
        assert(errlog.testCount(ErrType.RX_ERROR, "T16U10") == 0);
        ctrl.resumeDeviceThreads();
        auto r = rxParse(rxSend(ctrl, fetchCmd, [1, 1]), 3);
        assert(r.length == 1);
        rxCheckContent(r[0], 30);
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
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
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
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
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
        auto ctrl = make("T16Throw", devs, true);
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
        foreach(d; devs) atomicStore(d.flow, false);
        assert(rxSend(ctrl, req, [30]) == S);
        bool thrown;
        try {
            ulong[2] mm = [1, 1];
            ctrl.processMessage(Cmd.RX_FETCH, cast(ubyte[]) mm[], (scope const(ubyte)[] buf){ throw new Exception("send failed"); });
        } catch(Exception e) { thrown = true; }
        assert(thrown);
        foreach(d; devs) atomicStore(d.flow, true);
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
        scope(exit) { atomicStore(stop_signal_called, false); ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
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
        rxMsg(ctrl, zero8[] ~ [stop], (scope const(ubyte)[] buf){});
        ctrl.dropOwed();
        assert(rxPendingBytes_ == base);
    }

    // 捨てた要求が，別のコントローラの要求を上限で塞がない
    {
        auto devsA = [new FlowReceiver(1)];
        auto devsB = [new FlowReceiver(1)];
        atomicStore(devsA[0].flow, false);      // 流れない受信：期限のあとに捨てる
        auto a = make("T16A", devsA, true);
        scope(exit) { a.killDeviceThreads(); waitFor({ return a.allDeviceThreadsFinished(); }, "the device threads to finish"); }
        auto b = make("T16B", devsB, true);
        scope(exit) { b.killDeviceThreads(); waitFor({ return b.allDeviceThreadsFinished(); }, "the device threads to finish"); }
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
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
        rxSend(ctrl, fetchCmd, [1, 0]);
        assert(rxSend(ctrl, fetchCmd, [1, 1]) == zero8);
    }
}


// late command の後に格子の時刻へ予約し直す（IGridRestartReceiver）．ハードウェアなし
version(unittest)
{
    import std.complex : Complex;
    import core.time : seconds;

    private struct GridCall { int op; ulong a; ulong b; double m; }   // op: 1 start, 2 stop, 3 nextGridIndex, 4 restartOnGrid

    // start からの通し番号をサンプルの値として出し，restartOnGrid(a, k) の後は k×a から出す
    // 実際の D のラッパーと同じく，空のバッファーでの singleReceive は受け付けない
    private class GridFake : IGridRestartReceiver!(Complex!float)
    {
        alias C = Complex!float;
        size_t chunk = size_t.max;      // 1回の singleReceive で出す最大サンプル数
        int lateRemain;                 // この回数だけ，開始（予約し直しを含む）が late になる
        ulong nextAnswer = 7;
        bool restartOk = true;
        bool stopOk = true;
        size_t failStopFrom = size_t.max;   // count(2) がこの回数以上の stop は失敗する
        bool stall;                     // 開始しても，サンプルを出さず late も出さない（要求を完了させない）
        bool waitAfterRestart;          // 予約し直した後，late の印は出さず，サンプルも出さない
        long periodStep = 320;          // gridPeriod が答える間隔（刻み）．0 なら求められない
        long tickOffset;                // 最初のサンプルの刻みの，予約した刻みからのずれ
        size_t startLag;                // 予約し直した後の最初のサンプルが，予約より何サンプル遅れるか（tickOffset も合わせて設定する）
        size_t nch = 1;                 // チャネル数
        double tickRate = 200e6;        // gridPeriod が答える刻みのレート
        void delegate() @nogc hook;     // count(2) == hookAtStop 回目の stopForRegrid の中（デバイススレッド）で呼ぶ
        size_t hookAtStop;
        shared bool gate = true;        // false の間は late の印を出さない（受信要求を先に積むため）
        bool running, blocked, lateFlag, latePending, firstReady;
        uint restartCount;
        ulong lastK;
        shared ulong idx;
        GridCall[64] calls;
        shared size_t ncalls;

        void log(int op, ulong a, ulong b, double m) @nogc
        {
            immutable n = atomicLoad(ncalls);
            calls[n] = GridCall(op, a, b, m);
            atomicStore(ncalls, n + 1);
        }
        size_t count(int op) @nogc { size_t n; foreach(c; calls[0 .. atomicLoad(ncalls)]) if(c.op == op) ++n; return n; }

        string nameImpl() shared const @nogc { return "GridFake"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return (cast(const) this).nch; }

        void startContinuousReceive(scope const(ubyte)[]) @nogc
        {
            log(1, 0, 0, 0);
            running = true;
            atomicStore(idx, 0UL);
            restartCount = 0;
            blocked = lateFlag = latePending = firstReady = false;
            if(lateRemain > 0) { --lateRemain; blocked = latePending = true; }
        }

        void stopContinuousReceive(scope const(ubyte)[]) @nogc { stopForRegrid(); }

        bool stopForRegrid() @nogc
        {
            log(2, 0, 0, 0);
            running = blocked = lateFlag = latePending = firstReady = false;
            if(hook !is null && count(2) == hookAtStop) hook();
            return stopOk && count(2) < failStopFrom;
        }

        void singleReceive(scope C[][] bufs, scope const(ubyte)[], scope size_t[] rx) @nogc
        {
            assert(bufs[0].length > 0, "empty buffer");     // 実際のラッパーと同じ．in 契約は inclusiveincontracts で効かない
            size_t n = bufs[0].length < chunk ? bufs[0].length : chunk;
            if(blocked && latePending && atomicLoad(gate)) { lateFlag = true; latePending = false; }
            if(blocked || !running || stall) n = 0;
            immutable i0 = atomicLoad(idx);
            foreach(b; bufs) foreach(j; 0 .. n) b[j] = C(i0 + j, 0);
            atomicStore(idx, i0 + n);
            if(n > 0 && restartCount > 0) firstReady = true;
            rx[] = n;
        }

        bool takeLate() @nogc { immutable r = lateFlag; lateFlag = false; return r; }

        bool gridPeriod(size_t alignSize, out double tickRate, out long stepTicks) @nogc
        {
            tickRate = this.tickRate;
            stepTicks = periodStep;
            return periodStep != 0;
        }

        bool takeFirstSample(out GridStart info) @nogc
        {
            if(!firstReady) return false;
            firstReady = false;
            info = GridStart(cast(long)(lastK * 16) + tickOffset, cast(long)(lastK * 16), lastK, 0.5, 2.0, restartCount, true);
            return true;
        }

        ulong nextGridIndex(size_t alignSize, double marginSec) @nogc
        {
            log(3, alignSize, 0, marginSec);
            return nextAnswer;
        }

        bool restartOnGrid(size_t alignSize, ulong k) @nogc
        {
            log(4, alignSize, k, 0);
            if(!restartOk) return false;
            running = true;
            lastK = k;
            ++restartCount;
            atomicStore(idx, k * alignSize + startLag);
            blocked = lateFlag = latePending = firstReady = false;
            if(lateRemain > 0) { --lateRemain; blocked = latePending = true; }
            else if(waitAfterRestart) blocked = true;
            return true;
        }
    }

    // 始め直せない受信器（HackRF のように）
    private class PlainRx : IContinuousReceiver!(Complex!float)
    {
        alias C = Complex!float;
        string nameImpl() shared const @nogc { return "PlainRx"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        shared int stops;
        void startContinuousReceive(scope const(ubyte)[]) @nogc {}
        void stopContinuousReceive(scope const(ubyte)[]) @nogc { atomicOp!"+="(stops, 1); }
        void singleReceive(scope C[][] bufs, scope const(ubyte)[], scope size_t[] rx) @nogc
        {
            assert(bufs[0].length > 0, "empty buffer");     // 実際のラッパーと同じ．in 契約は inclusiveincontracts で効かない
            foreach(ref e; bufs[0]) e = C(1, 0);
            rx[] = bufs[0].length;
        }
    }

    // 受信要求を出す．受け付けられたら true
    private bool gridPush(CyclicRXController!(Complex!float) ctrl, ulong n)
    {
        ubyte[8] sub = 0;
        immutable(ubyte)[] resp;
        ulong[1] num = [n];
        rxMsg(ctrl, sub ~ [cast(ubyte)0b00010100] ~ cast(ubyte[])num[], (const(ubyte)[] b){ resp ~= b; });
        return resp == [cast(ubyte)'S'];
    }

    // 条件が成り立つまで待つ．期限（10秒）までに成り立たなければ，テストの失敗にする（デバイススレッドが止まっても，テストが戻らなくならないように）
    private void waitFor(scope bool delegate() cond, string what)
    {
        import core.thread : Thread;
        import core.time : MonoTime;
        immutable deadline = MonoTime.currTime + 10.seconds;
        while(!cond()) {
            assert(MonoTime.currTime < deadline, "timed out waiting for " ~ what);
            Thread.yield();
        }
    }

    // 結果を1つ取り出し，各ストリームの受信結果を返す（長さ0の結果は null の要素）．10秒待っても無ければ失敗
    private Complex!float[][] gridFetch(CyclicRXController!(Complex!float) ctrl)
    {
        alias C = Complex!float;
        ubyte[8] sub = 0;
        ulong[2] mm = [1, 0];       // minResult = 0：待たずに，今ある分だけ取る
        immutable(ubyte)[] resp;
        waitFor({
            resp = null;
            rxMsg(ctrl, sub ~ [cast(ubyte)0b00010101] ~ cast(ubyte[])mm[], (const(ubyte)[] b){ resp ~= b; });
            return BinaryReader(resp).read!ulong == 1;
        }, "a receive result");
        auto r = BinaryReader(resp);
        assert(r.read!ulong == 1);
        C[][] dst;
        foreach(i; 0 .. r.read!ulong) {
            immutable len = r.read!ulong;
            if(len) dst ~= r.readArray!C(len).dup; else dst ~= null;
        }
        return dst;
    }

    private Complex!float[][] gridRequest(CyclicRXController!(Complex!float) ctrl, ulong n)
    {
        assert(gridPush(ctrl, n));
        return gridFetch(ctrl);
    }

    private void gridSend(CyclicRXController!(Complex!float) ctrl, ubyte msgtype)
    {
        ubyte[8] sub = 0;
        rxMsg(ctrl, sub ~ [msgtype], (const(ubyte)[]){});
    }

    private bool gridIs(Complex!float[] a, ulong first)
    {
        foreach(j, e; a) if(e != Complex!float(first + j, 0)) return false;
        return a.length > 0;
    }

    private auto gridCtrl(string name, IStreamer[] devs, bool single = false)
    {
        import std.json;
        JSONValue[string] cfg = ["alignSize": JSONValue(16)];
        if(single) cfg["singleThread"] = JSONValue(true);
        auto ctrl = new CyclicRXController!(Complex!float)();
        ctrl.setup(name, devs, cfg);
        return ctrl;
    }

    private void waitDone(CyclicRXController!(Complex!float) ctrl, size_t n)
    {
        foreach(size_t i, ctrl.ThreadType t; ctrl.threadList)
            waitFor({ return t._requestDoneQueue.length >= n; }, "the results");
    }
}


// L1: 1回 late．stop → nextGridIndex → restartOnGrid の順に呼ばれ，先に出した要求が捨てられずに格子の上で満たされる
unittest
{
    errlog.resetForTest();
    auto dev = new GridFake;
    dev.lateRemain = 1;
    dev.nextAnswer = 7;
    atomicStore(dev.gate, false);           // スレッドを起こす前に閉じる．要求を積む前に late を処理すると失敗する
    auto ctrl = gridCtrl("GridCtrl", [cast(IStreamer) dev]);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    assert(gridPush(ctrl, 30));             // alignSize の倍数でない長さ．late より前に積む
    atomicStore(dev.gate, true);
    auto res = gridFetch(ctrl);
    assert(res.length == 1 && res[0].length == 30);
    assert(gridIs(res[0], 7 * 16));
    // start → stop → nextGridIndex(align, 0.1) → restartOnGrid(align, 7)．それぞれ1回
    assert(atomicLoad(dev.ncalls) == 4);
    assert(dev.calls[0].op == 1 && dev.calls[1].op == 2);
    assert(dev.calls[2].op == 3 && dev.calls[2].a == 16 && dev.calls[2].m == 0.1);
    assert(dev.calls[3].op == 4 && dev.calls[3].a == 16 && dev.calls[3].b == 7);
    // 成功の記録は，全ストリーマーの最初のサンプルが揃ったときに1件（出どころはコントローラ名）
    assert(errlog.testCount(ErrType.RX_LATE_COMMAND, "GridCtrl", "late command: could not start at t0=0.500000000 s; started at t1=2.000000000 s (t0 + 7 x 16 samples, attempt 1)") == 1);
    assert(errlog.testCount(ErrType.RX_LATE_COMMAND, "GridCtrl") == 1);
}


// L1b: late で予約し直した後に alignSize を変えても，新しい格子は t0 から数えた倍数になる（#20）．
// 予約し直した開始の位置（k×alignSize）を数え直さないと，失われた時間の分だけ位置がずれ，新しい格子が t0 の倍数から外れる
unittest
{
    errlog.resetForTest();
    auto dev = new GridFake;
    dev.lateRemain = 1;
    dev.nextAnswer = 7;
    atomicStore(dev.gate, false);
    auto ctrl = gridCtrl("GridCtrlAlign", [cast(IStreamer) dev]);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    assert(gridPush(ctrl, 5));
    atomicStore(dev.gate, true);
    auto res = gridFetch(ctrl);
    assert(res.length == 1 && gridIs(res[0], 7 * 16));

    ubyte[8] sub = 0;
    ulong[1] newAlign = [10];
    rxMsg(ctrl, sub ~ [cast(ubyte)0b00010011] ~ cast(ubyte[])newAlign[], (const(ubyte)[]){});
    res = gridRequest(ctrl, 10);
    assert(res.length == 1 && res[0].length == 10);
    immutable first = cast(ulong) res[0][0].re;
    assert(first % 10 == 0 && first >= 7 * 16 + 5);
    assert(gridIs(res[0], first));
}


// L2: singleThread で2本．A は late，B は先に1枠を埋めて待っている．B には空のバッファーで読みに行かず，両方が止められ，答えの大きい方の k で揃う
unittest
{
    import core.thread : Thread;
    auto a = new GridFake, b = new GridFake;
    a.lateRemain = 1; a.nextAnswer = 7;
    b.nextAnswer = 9;
    atomicStore(a.gate, false);
    auto ctrl = gridCtrl("GridCtrl2", [cast(IStreamer) b, a], true);   // 先に読む B が枠を埋める
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    assert(gridPush(ctrl, 30));
    waitFor({ return atomicLoad(b.idx) >= 16; }, "B to fill a frame");   // B は1枠を埋めた
    atomicStore(a.gate, true);
    auto res = gridFetch(ctrl);
    assert(res.length == 2);
    assert(gridIs(res[0], 9 * 16));
    assert(gridIs(res[1], 9 * 16));     // B の先に埋めた分（0..15）は捨てられている
    assert(a.count(2) == 1 && b.count(2) == 1);
    foreach(d; [a, b]) {
        assert(d.count(4) == 1);
        assert(d.calls[atomicLoad(d.ncalls) - 1].op == 4 && d.calls[atomicLoad(d.ncalls) - 1].b == 9);
    }
}


// L3: 5回続けて late，6回目で始まる．余裕は 0.1 秒から2倍ずつ
unittest
{
    errlog.resetForTest();
    auto dev = new GridFake;
    dev.lateRemain = 5;
    atomicStore(dev.gate, false);
    auto ctrl = gridCtrl("GridCtrl3", [cast(IStreamer) dev]);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    assert(gridPush(ctrl, 20));
    atomicStore(dev.gate, true);
    auto res = gridFetch(ctrl);
    assert(res.length == 1 && gridIs(res[0], 7 * 16));
    double[] margins;
    foreach(c; dev.calls[0 .. atomicLoad(dev.ncalls)]) if(c.op == 3) margins ~= c.m;
    assert(margins == [0.1, 0.2, 0.4, 0.8, 1.6]);
    // 記録は，実際に始まった試行（6回目の開始 = 予約し直し5回目）の1件
    assert(errlog.testCount(ErrType.RX_LATE_COMMAND, "GridCtrl3", "late command: could not start") == 1);
    assert(errlog.testCount(ErrType.RX_LATE_COMMAND, "GridCtrl3", "late command: could not start at t0=0.500000000 s; started at t1=2.000000000 s (t0 + 7 x 16 samples, attempt 5)") == 1);
}


// L4: late が続く．要求は長さ0で返り，記録は結果が見えるより前に1件．上限で止めてから諦める．stop → start で元に戻る
unittest
{
    import core.thread : Thread;
    errlog.resetForTest();
    auto dev = new GridFake;
    dev.lateRemain = 1000;
    auto ctrl = gridCtrl("GridCtrl4", [cast(IStreamer) dev]);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    assert(gridPush(ctrl, 20));
    waitDone(ctrl, 1);    // 結果が見えた
    assert(errlog.testCount(ErrType.RX_LATE_COMMAND, "GridCtrl4", "late command: gave up after 5 restarts") == 1);
    assert(dev.count(4) == 5);          // 予約し直しは5回まで
    assert(dev.count(2) == 6);          // 予約し直しの前の stop 5回と，上限での追加の stop 1回
    assert(!dev.running);

    auto res = gridFetch(ctrl);         // 待っていた要求
    assert(res.length == 1 && res[0].length == 0);
    res = gridRequest(ctrl, 20);        // その後の要求も長さ0
    assert(res.length == 1 && res[0].length == 0);
    assert(errlog.testCount(ErrType.RX_LATE_COMMAND, "GridCtrl4") == 1);
    // 諦めの長さ0は普通の結果として数える．取得が受け付けた要求を超えず，捨てた要求（_owed）にも数えない（#16 と重ならない）
    assert(ctrl._accepted == 2 && ctrl._consumed == 2 && ctrl._owed[0] == 0);

    // stop → start で戻る
    dev.lateRemain = 0;
    gridSend(ctrl, 0b00010010);
    gridSend(ctrl, 0b00010001);
    ctrl.syncDeviceThreads(5.seconds);     // 戻り値は使わない：全部終わっていると false を返す（tasksDone == tasksPushed のとき）
    res = gridRequest(ctrl, 20);
    assert(res.length == 1 && res[0].length == 20);
    immutable first = cast(ulong) res[0][0].re;      // 受信は要求より先に流れ始めているので，先頭は枠の境界のどこか
    assert(first % 16 == 0 && gridIs(res[0], first));
}


// L5: 2本（singleThread）で，A の予約し直しは成功し，B は失敗する．A の予約も取り消す（止める）
unittest
{
    errlog.resetForTest();
    auto a = new GridFake, b = new GridFake;
    a.lateRemain = 1;
    b.restartOk = false;
    auto ctrl = gridCtrl("GridCtrl5", [cast(IStreamer) a, b], true);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    auto res = gridRequest(ctrl, 20);
    assert(res.length == 2 && res[0].length == 0 && res[1].length == 0);
    assert(errlog.testCount(ErrType.RX_LATE_COMMAND, "GridCtrl5", "late command: could not re-arm") == 1);
    assert(a.count(4) == 1 && b.count(4) == 1);
    assert(a.count(2) == 2);        // 予約し直しの前の stop 1回と，B の失敗の後に A の予約を取り消す stop 1回
    assert(!a.running && !b.running);
}


// L5b: nextGridIndex が ulong.max なら諦める
unittest
{
    errlog.resetForTest();
    auto dev = new GridFake;
    dev.lateRemain = 1;
    dev.nextAnswer = ulong.max;
    auto ctrl = gridCtrl("GridCtrl5b", [cast(IStreamer) dev]);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    auto res = gridRequest(ctrl, 20);
    assert(res.length == 1 && res[0].length == 0);
    assert(errlog.testCount(ErrType.RX_LATE_COMMAND, "GridCtrl5b", "late command: could not re-arm") == 1);
    assert(dev.count(4) == 0 && !dev.running);
}


// L5c: 止められなかったとき（STOP の失敗）は，予約し直さずに諦める
unittest
{
    errlog.resetForTest();
    auto dev = new GridFake;
    dev.lateRemain = 1;
    dev.stopOk = false;
    auto ctrl = gridCtrl("GridCtrl5c", [cast(IStreamer) dev]);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    auto res = gridRequest(ctrl, 20);
    assert(res.length == 1 && res[0].length == 0);
    assert(errlog.testCount(ErrType.RX_LATE_COMMAND, "GridCtrl5c",
        "late command: could not stop the receiver cleanly to re-arm it (an exception, or the old data was not drained within 1 second or 10000 reads; see the server log); the stop failed, so reception may still be running. Stop and start the receive loop again") == 1);
    assert(dev.count(4) == 0);

    // 停止が失敗した諦めは「分からない」：STOP は装置にもう一度停止を送り，成功すれば止まっている
    immutable stops = dev.count(2);
    auto mark = errlog.newCommandMark(100);
    scope(exit) errlog.release(mark);
    errlog.setMark(mark);
    ctrl.processMessage(Cmd.STOP, null, (scope const(ubyte)[] b){});
    errlog.setMark(null);
    waitFor({ return ctrl.threadList[0].tasksDone == ctrl.threadList[0].tasksPushed; }, "the STOP task");
    assert(cast(const(uint)[]) mark.response[16 .. mark.responseLen] == [2, 0]);    // wasRunning，state
    assert(dev.count(2) == stops + 1);
}


// L5d: B の予約が失敗し，A の予約を取り消す STOP も失敗したら，文面は「停止した」と言わない
unittest
{
    errlog.resetForTest();
    auto a = new GridFake, b = new GridFake;
    a.lateRemain = 1;
    b.restartOk = false;
    a.failStopFrom = 2;     // 予約し直しの前の STOP は成功し，B の失敗の後の取り消しの STOP が失敗する
    auto ctrl = gridCtrl("GridCtrl5d", [cast(IStreamer) a, b], true);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    gridRequest(ctrl, 20);
    assert(errlog.testCount(ErrType.RX_LATE_COMMAND, "GridCtrl5d",
        "late command: could not re-arm the start; the stop failed, so reception may still be running. Stop and start the receive loop again") == 1);
}


// L6: 予約し直した後（サンプルはまだ出ない）に stop．止まったままで，その後 restartOnGrid は呼ばれない．時刻なしの start で受信できる
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    auto dev = new GridFake;
    dev.lateRemain = 1;
    dev.waitAfterRestart = true;
    auto ctrl = gridCtrl("GridCtrl6", [cast(IStreamer) dev]);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    waitFor({ return dev.count(4) >= 1; }, "the re-arm");     // 予約し直した（count は atomic に数えている）
    gridSend(ctrl, 0b00010010);
    ctrl.syncDeviceThreads(5.seconds);
    assert(!dev.running);
    Thread.sleep(20.msecs);
    assert(dev.count(4) == 1);

    dev.waitAfterRestart = false;
    gridSend(ctrl, 0b00010001);
    ctrl.syncDeviceThreads(5.seconds);
    auto res = gridRequest(ctrl, 20);
    assert(res.length == 1 && res[0].length == 20);
    immutable first = cast(ulong) res[0][0].re;
    assert(first % 16 == 0 && gridIs(res[0], first));
    assert(dev.count(4) == 1);
}


// L8: 受信要求を3件積んだまま諦める．その直後（要求がまだ待ち行列にあるうちに）stop → start が処理されても，3件とも長さ0で返り，
// start の後に出した要求は新しい受信で満たされる
unittest
{
    errlog.resetForTest();
    auto dev = new GridFake;
    dev.lateRemain = 1000;
    atomicStore(dev.gate, false);
    auto ctrl = gridCtrl("GridCtrl8", [cast(IStreamer) dev]);
    // 諦めるときの STOP（6回目）の中で，デバイススレッド自身が stop → start のタスクを積む．次の tick の前に処理される
    dev.hookAtStop = 6;
    dev.hook = cast(void delegate() @nogc){
        dev.lateRemain = 0;
        gridSend(ctrl, 0b00010010);
        gridSend(ctrl, 0b00010001);
    };
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    foreach(_; 0 .. 3) assert(gridPush(ctrl, 20));
    atomicStore(dev.gate, true);
    foreach(_; 0 .. 3) {
        auto z = gridFetch(ctrl);
        assert(z.length == 1 && z[0].length == 0);
    }
    assert(errlog.testCount(ErrType.RX_LATE_COMMAND, "GridCtrl8", "late command: gave up") == 1);
    assert(dev.count(1) == 2);      // start の後で，新しい受信が始まっている
    auto res = gridRequest(ctrl, 20);
    assert(res.length == 1 && res[0].length == 20);
    immutable first = cast(ulong) res[0][0].re;
    assert(first % 16 == 0 && gridIs(res[0], first));
}


// L8b: 諦めた直後に利用者の stop が処理され（受信が止まった状態で），start の前に結果を取る．待っていた要求は長さ0で返り，取得が止まらない
unittest
{
    errlog.resetForTest();
    auto dev = new GridFake;
    dev.lateRemain = 1000;
    atomicStore(dev.gate, false);
    auto ctrl = gridCtrl("GridCtrl8b", [cast(IStreamer) dev]);
    dev.hookAtStop = 6;
    dev.hook = cast(void delegate() @nogc){
        dev.lateRemain = 0;
        gridSend(ctrl, 0b00010010);     // stop だけ．start は，結果を取ってから送る
    };
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    foreach(_; 0 .. 2) assert(gridPush(ctrl, 20));
    atomicStore(dev.gate, true);
    foreach(_; 0 .. 2) {
        auto z = gridFetch(ctrl);       // 10秒の期限つき．受信が止まっていても返る
        assert(z.length == 1 && z[0].length == 0);
    }
    gridSend(ctrl, 0b00010001);
    auto res = gridRequest(ctrl, 20);
    assert(res.length == 1 && res[0].length == 20);
}


// L8c: 既定の別スレッド構成で，A のスレッドだけが諦める．B は要求を完了する前に stop される．start の前に結果を取っても，全チャネルが長さ0で返る
unittest
{
    errlog.resetForTest();
    auto a = new GridFake, b = new GridFake;
    a.lateRemain = 1000;
    b.stall = true;
    atomicStore(a.gate, false);
    auto ctrl = gridCtrl("GridCtrl8c", [cast(IStreamer) a, b]);
    a.hookAtStop = 6;
    a.hook = cast(void delegate() @nogc){
        gridSend(ctrl, 0b00010010);     // 両スレッドを止める（B は要求を完了していない）
    };
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    assert(gridPush(ctrl, 20));
    atomicStore(a.gate, true);
    auto z = gridFetch(ctrl);           // 10秒の期限つき
    assert(z.length == 2 && z[0].length == 0 && z[1].length == 0);
}


// L8d: 既定の別スレッド構成で，B は要求を成功で完了してから，A が諦める（A の失敗が，B の成功済みの要求にも及ぶ）．応答の全チャネルが長さ0で返る
unittest
{
    errlog.resetForTest();
    auto a = new GridFake, b = new GridFake;
    a.lateRemain = 1000;
    atomicStore(a.gate, false);
    auto ctrl = gridCtrl("GridCtrl8d", [cast(IStreamer) a, b]);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    assert(gridPush(ctrl, 20));
    waitFor({ return ctrl.threadList[1]._requestDoneQueue.length >= 1; }, "B to finish the request");
    assert(ctrl.threadList[0]._requestDoneQueue.length == 0);
    atomicStore(a.gate, true);          // ここから A が諦める
    auto z = gridFetch(ctrl);
    assert(z.length == 2 && z[0].length == 0 && z[1].length == 0);
}


// L8e: 諦めた後に受け付けた要求が，次の tick より先に STOP されても，STOP の後に長さ0で返る（取得が止まらない）．
// 要求の投入と STOP の間に tick が入ると，旧実装でも通る（tick は諦めた後の要求を失敗にするため）．tick の周期（約1 ms）より短い間に投入と STOP を済ませる
unittest
{
    errlog.resetForTest();
    auto dev = new GridFake;
    dev.lateRemain = 1000;
    atomicStore(dev.gate, false);
    auto ctrl = gridCtrl("GridCtrl8e", [cast(IStreamer) dev]);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    atomicStore(dev.gate, true);
    waitFor({ return errlog.testCount(ErrType.RX_LATE_COMMAND, "GridCtrl8e", "late command: gave up") == 1; }, "the give-up record");
    assert(gridPush(ctrl, 20));
    gridSend(ctrl, 0b00010010);
    auto z = gridFetch(ctrl);       // 10秒の期限つき
    assert(z.length == 1 && z[0].length == 0);
}


// L9: 既定の別スレッド構成で，A のスレッドだけが諦める．応答の全チャネルが長さ0になる（長さの違うチャネルが混ざらない）
unittest
{
    errlog.resetForTest();
    auto a = new GridFake, b = new GridFake;
    a.lateRemain = 1000;
    auto ctrl = gridCtrl("GridCtrl9", [cast(IStreamer) a, b]);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
    assert(ctrl.threadList.length == 2);

    foreach(_; 0 .. 2) {
        auto res = gridRequest(ctrl, 20);
        assert(res.length == 2 && res[0].length == 0 && res[1].length == 0);
    }
}


// L10: 成功の記録は，実際に始まった試行の1件だけ．A が先に流れても，B が late なら捨てた試行は記録しない
unittest
{
    errlog.resetForTest();
    auto a = new GridFake, b = new GridFake;
    a.lateRemain = 1; a.nextAnswer = 7;
    b.lateRemain = 2; b.nextAnswer = 9;     // 開始と，予約し直し1回目で late
    atomicStore(a.gate, false);
    atomicStore(b.gate, false);
    auto ctrl = gridCtrl("GridCtrl10", [cast(IStreamer) a, b], true);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    assert(gridPush(ctrl, 20));
    atomicStore(a.gate, true);
    atomicStore(b.gate, true);
    auto res = gridFetch(ctrl);
    assert(res.length == 2 && gridIs(res[0], 9 * 16));
    assert(errlog.testCount(ErrType.RX_LATE_COMMAND, "GridCtrl10") == 1);
    assert(errlog.testCount(ErrType.RX_LATE_COMMAND, "GridCtrl10", "late command: could not start at t0=0.500000000 s; started at t1=2.000000000 s (t0 + 9 x 16 samples, attempt 2)") == 1);
}


// L11: 実測の最初のサンプルの刻みが予約と違うときは，記録の文面にそう書く
unittest
{
    errlog.resetForTest();
    auto dev = new GridFake;
    dev.lateRemain = 1;
    dev.tickOffset = 3;
    auto ctrl = gridCtrl("GridCtrl11", [cast(IStreamer) dev]);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    gridRequest(ctrl, 20);
    assert(errlog.testCount(ErrType.RX_LATE_COMMAND, "GridCtrl11", "late command: could not start at t0=0.500000000 s; started at t1=2.000000000 s (t0 + 7 x 16 samples, attempt 1); the first sample was at tick 115, not the reserved tick 112") == 1);
}


// L12: 共通の t1 にできないとき（刻みの間隔が違う，間隔が求められない，始め直せない受信器が同じスレッドにある）は，予約し直さず諦める
unittest
{
    foreach(variant; 0 .. 4) {
        errlog.resetForTest();
        auto a = new GridFake, b = new GridFake;
        a.lateRemain = 1;
        IStreamer second = b;
        if(variant == 0) b.periodStep = 640;
        if(variant == 1) a.periodStep = 0;
        auto plain = new PlainRx;
        if(variant == 2) second = plain;
        if(variant == 3) b.tickRate = 100e6;       // 間隔は同じでも，刻みのレートが違う
        auto ctrl = gridCtrl("GridCtrl12", [cast(IStreamer) a, second], true);
        ctrl.spawnDeviceThreads();
        // スレッドの終了を待たずに抜けると，次のテストやプロセスの終了と onFinish が競り，破棄された装置を触って落ちることがある
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

        auto res = gridRequest(ctrl, 20);
        assert(res.length == 2 && res[0].length == 0 && res[1].length == 0);
        assert(errlog.testCount(ErrType.RX_LATE_COMMAND, "GridCtrl12", "late command: cannot re-arm") == 1);
        assert(a.count(4) == 0 && b.count(4) == 0);
        if(variant == 2) {
            assert(errlog.testCount(ErrType.RX_LATE_COMMAND, "GridCtrl12",
                "late command: cannot re-arm because this controller thread has a streamer that cannot restart on the grid; stop requested (result unknown for streamers without grid restart, such as HackRF). Stop and start the receive loop again") == 1);
        }
        if(variant == 2) assert(atomicLoad(plain.stops) == 1);     // 諦めるときは，始め直せないストリーマーも普通の stop で止める
    }
}



// ---- 受信の付属情報（時刻と抜け．S5） ----

version(unittest)
{
    // 装置のサンプル番号を値にする偽の受信器．jumps の順に，番号が at になる所で by だけ飛び（抜け），時刻はさらに off 刻みずれる
    private final class GapRx : IGridRestartReceiver!(Complex!float), IRxTiming
    {
        alias C = Complex!float;
        static struct Jump { ulong at; long by; long off; }
        enum ulong first = 1000;        // 最初のサンプルの番号（0 で埋めた所と区別するため0にしない）
        Jump[] jumps;
        long tps = 20;                  // 0 なら刻みとサンプルの比が整数でない
        double rate = 200e6;            // 刻みのレート．サンプルのレートは rate / tps
        ulong chunk = 5;
        ulong noTimeAt = ulong.max;     // この番号から始まる読みは時刻が無い
        ulong n, readAt;
        long off, readOff;
        size_t nextJump;

        string nameImpl() shared const @nogc { return "GapRx"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        void startContinuousReceive(scope const(ubyte)[]) @nogc { n = first; off = 0; nextJump = 0; }
        void stopContinuousReceive(scope const(ubyte)[]) @nogc {}
        void singleReceive(scope C[][] bufs, scope const(ubyte)[], scope size_t[] rx) @nogc
        {
            while(nextJump < jumps.length && jumps[nextJump].at <= n) {
                n += jumps[nextJump].by;
                off += jumps[nextJump].off;
                ++nextJump;
            }
            ulong len = bufs[0].length < chunk ? bufs[0].length : chunk;
            if(nextJump < jumps.length && jumps[nextJump].at - n < len) len = jumps[nextJump].at - n;
            foreach(i; 0 .. cast(size_t) len) bufs[0][i] = C(n + i, 0);
            readAt = n;
            readOff = off;
            n += len;
            rx[] = cast(size_t) len;
        }
        bool lastRxTick(double, out long tick) @nogc
        {
            if(readAt == noTimeAt) return false;
            tick = cast(long) readAt * (tps ? tps : 1) + readOff;
            return true;
        }
        bool takeLate() @nogc { return false; }
        bool stopForRegrid() @nogc { return true; }
        bool gridPeriod(size_t alignSize, out double tickRate, out long stepTicks) @nogc
        {
            tickRate = rate;
            stepTicks = tps * cast(long) alignSize;
            return tps != 0;
        }
        bool takeFirstSample(out GridStart) @nogc { return false; }
        ulong nextGridIndex(size_t, double) @nogc { return 0; }
        bool restartOnGrid(size_t, ulong) @nogc { return true; }
    }

    // 時刻は持たず，捨てた数を答える受信器（HackRF の形）
    private final class DropRx : IContinuousReceiver!(Complex!float), IRxDropCounter
    {
        alias C = Complex!float;
        ulong n = 1, reads;
        ulong dropped;
        double rate = 0;
        double dropRate() @nogc { return rate; }
        string nameImpl() shared const @nogc { return "DropRx"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        void startContinuousReceive(scope const(ubyte)[]) @nogc {}
        void stopContinuousReceive(scope const(ubyte)[]) @nogc {}
        void singleReceive(scope C[][] bufs, scope const(ubyte)[], scope size_t[] rx) @nogc
        {
            if(++reads == 3) { n += 7; dropped = 7; }
            immutable len = bufs[0].length < 4 ? bufs[0].length : 4;
            foreach(i; 0 .. len) bufs[0][i] = C(n + i, 0);
            n += len;
            rx[] = len;
        }
        ulong takeDropped(out bool unknown) @nogc { immutable r = dropped; dropped = 0; return r; }
    }

    // タイミングを答える GridFake．刻み／サンプル = 320 / 16 = 20
    private final class TimedGridFake : GridFake, IRxTiming
    {
        ulong readStart;
        override void singleReceive(scope C[][] bufs, scope const(ubyte)[] q, scope size_t[] rx) @nogc
        {
            readStart = atomicLoad(idx);
            super.singleReceive(bufs, q, rx);
        }
        bool lastRxTick(double, out long tick) @nogc { tick = cast(long) readStart * 20; return true; }
        override bool takeFirstSample(out GridStart info) @nogc
        {
            if(!super.takeFirstSample(info)) return false;
            info.reservedTick = cast(long)(lastK * 16) * 20;
            info.actualTick = info.reservedTick + tickOffset;
            return true;
        }
    }

    private struct S5Part
    {
        uint flags, tps;
        ulong startSeq, dropped;
        long startTick, firstTick, originTick;
        ulong[3][] gaps;        // offset, count, resumeTick
        Complex!float[][] chs;
    }

    // 結果を 1 つ取り出し，ストリーマーごとの Part を返す
    private S5Part[] s5Fetch(CyclicRXController!(Complex!float) ctrl)
    {
        ulong[2] mm = [0, 1];
        ubyte[] resp;
        waitFor({
            resp = null;
            ctrl.processMessage(Cmd.RX_FETCH, cast(ubyte[]) mm[], (scope const(ubyte)[] b){ resp ~= b; });
            return (cast(ulong[]) resp[0 .. 16])[1] == 1;
        }, "a receive result");
        auto r = BinaryReader(resp);
        assert(r.read!ulong == r.length);
        r.read!ulong; r.read!ulong; r.read!ulong;       // 件数，status，requestCmdSeq
        S5Part[] dst;
        foreach(_; 0 .. r.read!ulong) {
            S5Part p;
            immutable w0 = r.read!ulong;
            p.flags = cast(uint) w0;
            p.tps = cast(uint) (w0 >> 32);
            r.read!ulong;       // tickRate
            p.startSeq = r.read!ulong;
            p.startTick = r.read!long;
            p.firstTick = r.read!long;
            p.originTick = r.read!long;
            p.dropped = r.read!ulong;
            foreach(__; 0 .. r.read!ulong) {
                ulong[3] g = [r.read!ulong, r.read!ulong, r.read!ulong];
                p.gaps ~= g;
            }
            foreach(__; 0 .. r.read!ulong) {
                immutable len = cast(size_t) r.read!ulong;
                p.chs ~= r.readArray!(Complex!float)(len).dup;
            }
            dst ~= p;
        }
        assert(r.length == 0);
        return dst;
    }

    // 0 の位置と抜けの一覧と firstTick を突き合わせる：抜けの中は 0，外はその時刻の番号のサンプル．
    // 抜けの直後のサンプルは，名目の位置から半サンプル以内
    private void s5Check(in S5Part p, size_t len, long maxOff = 0)
    {
        import std.math : abs;
        assert(p.flags == PartFlag.hasTime && p.tps == 20);
        assert(p.chs.length == 1 && p.chs[0].length == len);
        ulong total;
        auto inGap = new bool[len];
        foreach(g; p.gaps) {
            inGap[cast(size_t) g[0] .. cast(size_t)(g[0] + g[1])] = true;
            total += g[1];
            // 一覧の resumeTick は，名目の位置（抜けの終わり）から半サンプル以内
            if(g[0] + g[1] < len) assert(abs(cast(long) g[2] - (p.firstTick + cast(long)(g[0] + g[1]) * p.tps)) <= p.tps / 2);
        }
        assert(total == p.dropped);
        foreach(i, e; p.chs[0]) {
            if(inGap[i]) assert(e == Complex!float(0, 0));
            else {
                immutable long t = p.firstTick + cast(long) i * p.tps;
                assert(abs(cast(long) e.re * p.tps - t) <= maxOff + p.tps / 2);
            }
        }
    }

    // 止まった状態で要求を積んでから始める（どの要求も続けて録れ，抜けが要求の外へ落ちない）
    private void s5Run(string name, IStreamer[] devs, ulong[] lens, void delegate(size_t, S5Part[]) check, bool single = false)
    {
        import std.json;
        errlog.resetForTest();
        JSONValue[string] cfg = ["alignSize": JSONValue(16), "initStreaming": JSONValue(false), "singleThread": JSONValue(single)];
        auto ctrl = new CyclicRXController!(Complex!float)();
        ctrl.setup(name, devs, cfg);
        ctrl.spawnDeviceThreads();
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
        foreach(n; lens) assert(gridPush(ctrl, n));
        gridSend(ctrl, 0b00010001);
        foreach(i; 0 .. lens.length) check(i, s5Fetch(ctrl));
    }
}


// 枠の中の抜け，枠をまたぐ抜け，要求より長い抜け（alignSize 16）
unittest
{
    auto a = new GapRx;
    a.jumps = [GapRx.Jump(1004, 3), GapRx.Jump(1013, 10), GapRx.Jump(1040, 200)];
    ulong got;
    s5Run("S5a", [cast(IStreamer) a], [48, 96, 160], (i, p) {
        assert(p.length == 1);
        s5Check(p[0], [48, 96, 160][i]);
        assert(p[0].originTick == 1000 * 20 && p[0].startTick == 1000 * 20);
        if(i == 0) {
            // 4..7（枠の中），13..23（枠をまたぐ），40 から 200（要求より長い）
            assert(p[0].gaps == [[4UL, 3, 1007 * 20], [13UL, 10, 1023 * 20], [40UL, 8, 1240 * 20]]);
            assert(p[0].firstTick == 1000 * 20);
        }
        got += p[0].dropped;
    });
    assert(got == 213);     // 要求は枠の倍数なので捨て枠は無く，抜けはすべてどれかの結果に入る
}


// 負の飛びは TIME_BROKEN．そこから数え直す
unittest
{
    auto a = new GapRx;
    a.jumps = [GapRx.Jump(1004, -3), GapRx.Jump(1020, 4)];
    s5Run("S5b", [cast(IStreamer) a], [16, 32], (i, p) {
        if(i == 0) assert(p[0].flags == (PartFlag.hasTime | PartFlag.timeBroken) && p[0].dropped == 0);
    });
    assert(errlog.testCount(ErrType.RX_ERROR, "S5b", "the device time went backwards by 3 samples") == 1);
}


// 257 件目からは一覧に入らない（印が付き，合計は正しい）
unittest
{
    auto a = new GapRx;
    a.chunk = 2;
    foreach(k; 0 .. 300) a.jumps ~= GapRx.Jump(1002 + 3 * k, 1);
    s5Run("S5c", [cast(IStreamer) a], [1000], (i, p) {
        assert(p[0].flags == (PartFlag.hasTime | PartFlag.gapsTruncated));
        assert(p[0].gaps.length == maxGaps && p[0].dropped == 300);
    });
}


// 複数のストリーマー（別スレッドと同じスレッド）．抜けはストリーマーごと
unittest
{
    foreach(single; [false, true]) {
        auto a = new GapRx, b = new GapRx;
        a.jumps = [GapRx.Jump(1005, 40)];
        b.chunk = 3;
        b.jumps = [GapRx.Jump(1030, 2)];
        s5Run("S5d", [cast(IStreamer) a, b], [64, 64], (i, p) {
            assert(p.length == 2);
            foreach(e; p) s5Check(e, 64);
            if(i == 0) assert(p[0].dropped == 40 && p[1].dropped == 2 && p[0].firstTick == p[1].firstTick);
        }, single);
    }
}


// 格子に乗らない再開を何回くり返しても，ずれは半サンプルを超えない
unittest
{
    auto a = new GapRx;
    foreach(k; 0 .. 100) a.jumps ~= GapRx.Jump(1010 + 20 * k, 4, 9);      // 半サンプル（10 刻み）未満ずつ，積もる
    ulong total;
    s5Run("S5e", [cast(IStreamer) a], [4096], (i, p) {
        s5Check(p[0], 4096, 100 * 9);    // 値は装置の番号なので，積もった時刻のずれの分は離れる
        total = p[0].dropped;
    });
    assert(total > 400 && total <= 400 + 45 + 1);       // 4 x 100 + 積もった 900 刻み
}


// 比が整数でないときは埋めず，HAS_TIME も付けない
unittest
{
    auto a = new GapRx;
    a.tps = 0;
    a.jumps = [GapRx.Jump(1004, 5)];
    s5Run("S5f", [cast(IStreamer) a], [16], (i, p) {
        assert(p[0].flags == 0 && p[0].tps == 0 && p[0].firstTick == 0 && p[0].originTick == 0 && p[0].dropped == 0 && p[0].gaps.length == 0);
        assert(p[0].chs[0][3].re == 1003 && p[0].chs[0][4].re == 1009);
    });
}


// 時刻の無い読みがあれば GAPS_UNKNOWN
unittest
{
    auto a = new GapRx;
    a.noTimeAt = 1016;     // 2 つ目の枠の最初の読み
    s5Run("S5g", [cast(IStreamer) a], [16, 16], (i, p) {
        assert(p[0].flags == (i == 1 ? PartFlag.hasTime | PartFlag.gapsUnknown : PartFlag.hasTime));
    });
}


// 時刻が無くても，捨てた数が分かる受信器は埋めて一覧に書く
unittest
{
    auto a = new DropRx;
    s5Run("S5h", [cast(IStreamer) a], [32], (i, p) {
        assert(p[0].flags == 0 && p[0].dropped == 7 && p[0].gaps == [[8UL, 7, 0]]);
        foreach(j, e; p[0].chs[0]) assert(e.re == (j >= 8 && j < 15 ? 0 : 1 + j));
    });
}


// 数えられなかった抜けを後で 0 にしたら，その 0 が入る結果すべてに GAPS_UNKNOWN
unittest
{
    auto a = new GapRx;
    a.jumps = [GapRx.Jump(1005, 10)];
    a.noTimeAt = 1015;      // 抜けの直後の読み
    s5Run("S5k", [cast(IStreamer) a], [16, 16, 16], (i, p) {
        assert(p[0].flags == (i < 2 ? PartFlag.hasTime | PartFlag.gapsUnknown : PartFlag.hasTime));
        assert(p[0].dropped == [6, 4, 0][i]);
    });
}


// 印は結果に入る範囲だけ．枠の中の最初の位置で判定する（要求が alignSize の倍数でないとき）
unittest
{
    auto a = new GapRx;
    a.chunk = 4;
    a.noTimeAt = 1008;      // 位置 8：4 サンプルの要求の外
    s5Run("S5l", [cast(IStreamer) a], [4, 16], (i, p) { assert(p[0].flags == PartFlag.hasTime); });

    auto b = new GapRx;
    b.jumps = [GapRx.Jump(1002, -1), GapRx.Jump(1008, -1)];    // 同じ枠の位置 2 と 9 で後ろへ飛ぶ
    s5Run("S5m", [cast(IStreamer) b], [4], (i, p) { assert(p[0].flags == (PartFlag.hasTime | PartFlag.timeBroken)); });
}


// 失敗した結果の Part には，サンプルに付く欄と印を書かない（成功したスレッドの分も）
unittest
{
    errlog.resetForTest();
    auto a = new GapRx;
    a.jumps = [GapRx.Jump(1002, -1)];
    auto b = new GridFake;
    b.lateRemain = 1000;
    atomicStore(b.gate, false);
    JSONValue[string] cfg = ["alignSize": JSONValue(16), "initStreaming": JSONValue(false)];
    auto ctrl = new CyclicRXController!(Complex!float)();
    ctrl.setup("S5n", [cast(IStreamer) a, b], cfg);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    assert(gridPush(ctrl, 16));
    gridSend(ctrl, 0b00010001);
    waitFor({ return ctrl.threadList[0]._requestDoneQueue.length >= 1; }, "A to finish the request");
    atomicStore(b.gate, true);
    auto p = s5Fetch(ctrl);
    assert(p[0].flags == PartFlag.hasTime && p[0].firstTick == 0 && p[0].dropped == 0 && p[0].chs[0].length == 0);
}


// 要求が無い間の長い抜けは，書かずに進む（2^40 サンプルは書いていたら終わらない）．進めた後も位置と時刻は合う
unittest
{
    foreach(by; [1L << 23, 1L << 40]) {
        errlog.resetForTest();
        auto a = new GapRx;
        a.rate = 2e16;      // 1e15 S/s：2^40 サンプルでも埋める上限（10 秒）の内
        a.jumps = [GapRx.Jump(1100, by - 5000)];
        auto ctrl = gridCtrl("S5o", [cast(IStreamer) a]);
        ctrl.spawnDeviceThreads();
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
        auto t = ctrl.threadList[0];
        waitFor({ return atomicLoad(*cast(shared) &t._blockPos) > by; }, "the skip");

        assert(gridPush(ctrl, 64));
        auto p = s5Fetch(ctrl)[0];
        assert(p.firstTick - p.originTick > (by - 5000) * 20 && (p.firstTick - p.originTick) % (16 * 20) == 0);
        if(by == 1L << 23) s5Check(p, 64);     // float の値で番号が表せる範囲
    }
}


// 10 秒ちょうどの抜けは埋め，超える抜けは埋めずに TIME_BROKEN にして，そこから数え直す（要求がある間）
unittest
{
    foreach(over; [false, true]) {
        auto a = new GapRx;
        a.rate = 2000;      // 100 S/s：上限は 1000 サンプル
        a.jumps = [GapRx.Jump(1004, 1000 + over)];
        s5Run("S5p", [cast(IStreamer) a], [1024, 16], (i, p) {
            if(i == 0 && over) {
                assert(p[0].flags == (PartFlag.hasTime | PartFlag.timeBroken));
                assert(p[0].dropped == 0 && p[0].gaps.length == 0);
                assert(p[0].chs[0][4].re == 2005);
            } else {
                s5Check(p[0], i == 0 ? 1024 : 16);
                assert(p[0].dropped == (i == 0 ? 1000 : 0));
            }
        });
        assert(errlog.testCount(ErrType.RX_ERROR, "S5p", "a gap of 1001 samples (10.010 s, longer than 10 s) was not zero-filled") == over);
    }
}


// 同じ境目を，要求が無い間に通る．後の結果には印が付かず，時刻とサンプルが合う
unittest
{
    foreach(over; [false, true]) {
        errlog.resetForTest();
        auto a = new GapRx;
        a.rate = 2000;
        a.jumps = [GapRx.Jump(1100, 1000 + over)];
        auto ctrl = gridCtrl("S5q", [cast(IStreamer) a]);
        ctrl.spawnDeviceThreads();
        scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
        waitFor({ return atomicLoad(*cast(shared) &a.n) > 4000; }, "the jump to pass");

        assert(gridPush(ctrl, 64));
        s5Check(s5Fetch(ctrl)[0], 64);
        assert(errlog.testCount(ErrType.RX_ERROR, "S5q", "a gap of ") == over);
    }
}


// 時刻の無い受信器の捨てた数も，10 秒を超えたら埋めない
unittest
{
    foreach(over; [false, true]) {
        auto a = new DropRx;
        a.rate = over ? 0.6 : 0.7;      // 7 サンプルは，10 秒ちょうどか，超える
        s5Run("S5r", [cast(IStreamer) a], [32], (i, p) {
            assert(p[0].flags == (over ? PartFlag.timeBroken : 0));
            assert(p[0].dropped == (over ? 0 : 7));
        });
    }
}


// 始まりの遅れ（#43 の形）は先頭の抜けになる．予約し直した開始は LATE_START で，firstTick は予約した刻み．
// 2 チャネルで，抜けが 1 回の読みや 1 つの枠より長い場合も
unittest
{
    foreach(chunk; [size_t.max, 5]) {
        foreach(lag; [16, 20, 100]) {
            errlog.resetForTest();
            auto dev = new TimedGridFake;
            dev.nch = 2;
            dev.chunk = chunk;
            dev.lateRemain = 1;
            dev.startLag = lag;
            dev.tickOffset = lag * 20;
            atomicStore(dev.gate, false);
            auto ctrl = gridCtrl("S5i", [cast(IStreamer) dev]);
            ctrl.spawnDeviceThreads();
            scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

            assert(gridPush(ctrl, 130));
            atomicStore(dev.gate, true);
            auto p = s5Fetch(ctrl)[0];
            assert(p.flags == (PartFlag.hasTime | PartFlag.lateStart));
            assert(p.startTick == 7 * 16 * 20 && p.firstTick == p.startTick && p.originTick == 0);     // originTick は頼んだ時刻 t0
            assert(p.dropped == lag && p.gaps == [[0UL, lag, cast(ulong) (p.startTick + lag * 20)]]);
            foreach(ch; p.chs) {
                foreach(e; ch[0 .. lag]) assert(e == Complex!float(0, 0));
                assert(gridIs(ch[lag .. $], 7 * 16 + lag));
            }
            foreach(size_t i, ctrl.ThreadType t; ctrl.threadList)
                waitFor({ return atomicLoad(t._progress) >= lag / 16; }, "the zero fill to count as progress");
            assert(errlog.testCount(ErrType.RX_LATE_COMMAND, "S5i", "late command: could not start at t0=0.500000000 s; started at t1=2.000000000 s (t0 + 7 x 16 samples, attempt 1); the first sample was at tick ") == 1);
        }
    }
}


// 同じスレッドの 2 本で片方だけ遅れたら，両方が同じ firstTick から始まり，遅れた方にだけ先頭の抜けが付く
unittest
{
    errlog.resetForTest();
    auto a = new TimedGridFake, b = new TimedGridFake;
    a.lateRemain = 1;
    a.startLag = 20;
    a.tickOffset = 400;
    atomicStore(a.gate, false);
    auto ctrl = gridCtrl("S5j", [cast(IStreamer) b, a], true);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }

    assert(gridPush(ctrl, 30));
    atomicStore(a.gate, true);
    auto p = s5Fetch(ctrl);
    assert(p[0].firstTick == p[1].firstTick && p[0].dropped == 0 && p[1].dropped == 20);
    assert(gridIs(p[0].chs[0], 7 * 16));
    assert(gridIs(p[1].chs[0][20 .. $], 7 * 16 + 20));
}

// 積むのは全部か無しか：1 本の列に空きが後始末の分（2 つ）しかなければ，どのスレッドにも積まず，alignSize も変えない
unittest
{
    import core.thread : Thread;
    import errlog;

    errlog.resetForTest();
    auto ctrl = new RxCtrl();
    ctrl.setup("S1Full", [cast(IStreamer) new FlowReceiver(1), new FlowReceiver(1)], ["alignSize": JSONValue(10), "initStreaming": JSONValue(false)]);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
    ctrl.pauseDeviceThreads();
    scope(exit) ctrl.resumeDeviceThreads();    // killDeviceThreads より先に動く
    waitFor({ return ctrl.threadList[0].state == IControllerThread.State.PAUSE && ctrl.threadList[1].state == IControllerThread.State.PAUSE; }, "pause");

    static bool noop(Thread)(Thread t) { return t.invoke(function(CyclicRXControllerThread!(Complex!float) th) @nogc {}); }
    while(ctrl.threadList[1].hasRoomForCommand) assert(noop(ctrl.threadList[1]));
    immutable pushed0 = ctrl.threadList[0].tasksPushed, pushed1 = ctrl.threadList[1].tasksPushed;

    ulong[1] newAlign = [32];
    ctrl.processMessage(Cmd.RX_SET_ALIGN, cast(ubyte[]) newAlign[], (scope const(ubyte)[] buf){});
    ulong[2] now = [0, 0];
    ctrl.processMessage(Cmd.START, cast(ubyte[]) now[], (scope const(ubyte)[] buf){});
    assert(ctrl._alignSize == 10);
    assert(ctrl.threadList[0].tasksPushed == pushed0 && ctrl.threadList[1].tasksPushed == pushed1);
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, "S1Full", "task queue full; command dropped") == 2);

    // 後始末の停止は，空けてある 2 つに積める
    assert(noop(ctrl.threadList[1]) && noop(ctrl.threadList[1]));
    assert(!noop(ctrl.threadList[1]));
}


// 取得の待ちの最中にデバイススレッドが終わったら，諦めて返る
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import errlog;

    errlog.resetForTest();
    auto dev = new FlowReceiver(1);
    atomicStore(dev.flow, false);    // サンプルが来ないので，要求は終わらない
    auto ctrl = new RxCtrl();
    ctrl.setup("S1Dead", [cast(IStreamer) dev], ["alignSize": JSONValue(10), "initStreaming": JSONValue(true)]);
    ctrl.spawnDeviceThreads();
    scope(exit) { ctrl.killDeviceThreads(); waitFor({ return ctrl.allDeviceThreadsFinished(); }, "the device threads to finish"); }
    assert(ctrl.pushReceiveRequest(100));

    auto killer = new Thread({ Thread.sleep(100.msecs); ctrl.killDeviceThreads(); }).start();
    ulong[2] minmax = [1, 1];
    ctrl.processMessage(Cmd.RX_FETCH, cast(ubyte[]) minmax[], (scope const(ubyte)[] buf){});
    killer.join();
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, "S1Dead", "A device thread of this controller has finished") == 1);
}
