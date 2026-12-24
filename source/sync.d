/**
SYNC と TIME_SYNC（v3.1 の設計 §1.2，§1.7，§2.4，§3.7）．TCP スレッドが実行する．
GC は止めてあるので，作業用の配列は Mallocator で確保する
*/
module sync;

import core.atomic;
import core.thread : Thread;
import core.time : Duration, MonoTime, usecs;
import std.experimental.allocator : makeArray, dispose;
import std.experimental.allocator.mallocator : Mallocator;
import std.exception : enforce;
import std.math : ceil, isFinite;

import controller;
import device;
import errlog;
import multithread;
import utils;


/// 装置の間で時刻が一致したとみなす差 [s]
private enum double maxSkewSec = 0.1;
private enum ulong minMarginNs = 1_000_000, maxMarginNs = 3_600_000_000_000;
private alias alloc = Mallocator.instance;


struct SyncContext
{
    LocalRef!(shared(IDevice))[string] devs;
    IController[string] ctrls;
    shared(bool)* stop;         /// 終了の合図
    Duration limit;             /// SYNC 全体の上限
    size_t nPending;            /// 結果をまだ WAIT で返していない NOWAIT の命令の数
    bool dead;                  /// 出力：SYNC の途中でデバイススレッドが終わった（締める段で待たないため）
}


/// 装置ごとの result：0 合わせた，1 時刻なしで飛ばした，2 失敗した，3 していない（ほかの理由で中止した）
private enum Result : uint { synced = 0, skipped = 1, failed = 2, notDone = 3 }


private struct Dev
{
    const(char)[] name;
    shared(IDevice) dev;
    shared(IClockDevice) clock;
    TimeBase base;
    uint result;
    CommandMark* sub;           // 時刻合わせの間の，この装置の記録を数える印
    double min = 0, max = 0;    // 読んだ時刻（全マザーボード）
    bool valid;                 // 上が読めた
    ulong atNs;                 // SYNC で渡す開始時刻（none の装置は使わない）
}


private Dev makeDev(const(char)[] name, shared(IDevice) dev)
{
    Dev d;
    d.name = name;
    d.dev = dev;
    d.clock = cast(shared(IClockDevice)) dev;
    d.base = d.clock is null ? TimeBase.none : d.clock.timeBase;
    d.result = d.base == TimeBase.none ? Result.skipped : Result.notDone;
    return d;
}


/// 命令の記録を 1 件出して false
private bool refuse(Args...)(const(char)* fmt, Args args)
{
    reportf(ErrType.COMMAND_REJECTED, "@server", fmt, args);
    return false;
}


// 本体の名前の並び（u64 n, 文字列[n]）．返す配列は Mallocator（呼び出し側が手放す）で，中身は本体を指す．形の誤りは Exception
private const(char)[][] readNames(ref BinaryReader reader)
{
    immutable n = reader.tryDeserialize!ulong;
    enforce(!n.isNull && n.get <= reader.length / ulong.sizeof, "Malformed payload");
    auto names = alloc.makeArray!(const(char)[])(cast(size_t) n.get);
    scope(failure) alloc.dispose(names);
    foreach(ref e; names) {
        auto s = reader.tryDeserializeArray!char;
        enforce(!s.isNull, "Malformed payload");
        e = s.get;
    }
    return names;
}


private bool isDuplicate(const(char)[][] names, size_t i)
{
    foreach(e; names[0 .. i]) if(e == names[i]) return true;
    return false;
}


private bool usesDevice(IController c, shared(IDevice) dev)
{
    foreach(s; c.syncStreamers)
        if((cast(shared) s).device is dev) return true;
    return false;
}


private bool usesAny(IController c, const(Dev)[] devs)
{
    foreach(ref d; devs)
        if(usesDevice(c, cast(shared(IDevice)) d.dev)) return true;
    return false;
}


// 一覧の装置．無い名前と重複は断って false
private bool resolveDevices(ref SyncContext ctx, const(char)[] what, const(char)[][] names, Dev[] devs)
{
    foreach(i, name; names) {
        auto p = name in ctx.devs;
        if(p is null) return refuse("%.*s: no device named '%.*s'", cast(int) what.length, what.ptr, cast(int) name.length, name.ptr);
        if(isDuplicate(names, i)) return refuse("%.*s: device '%.*s' is listed twice", cast(int) what.length, what.ptr, cast(int) name.length, name.ptr);
        devs[i] = makeDev(name, p.get);
    }
    return true;
}


// コントローラに，実行されていない作業も終わったスレッドも無いことを確かめる
private bool checkIdle(const(char)[] what, IController c)
{
    if(c.anyDeviceThreadFinished)
        return refuse("%.*s: a device thread of controller '%.*s' has finished", cast(int) what.length, what.ptr, cast(int) c.name.length, c.name.ptr);
    if(!c.threadsReady)
        return refuse("%.*s: a device thread of controller '%.*s' is still starting; send it again", cast(int) what.length, what.ptr, cast(int) c.name.length, c.name.ptr);
    if(c.syncDeviceThreads(Duration.zero))
        return refuse("%.*s: a command of controller '%.*s' has not finished yet; send it again after it has", cast(int) what.length, what.ptr, cast(int) c.name.length, c.name.ptr);
    return true;
}


// 時刻を合わせる装置を使うコントローラが，止まっていることを確かめる
private bool checkStopped(const(char)[] what, IController c)
{
    bool running;
    foreach(i; 0 .. c.syncStreamers.length) {
        immutable st = c.streamerState(i);
        if(st == RunState.unknown)
            return refuse("%.*s: the stop of controller '%.*s' failed earlier and its state is unknown; send STOP to it",
                          cast(int) what.length, what.ptr, cast(int) c.name.length, c.name.ptr);
        running |= st == RunState.running;
    }
    if(running)
        return refuse("%.*s: controller '%.*s' is running on a listed device; STOP it first", cast(int) what.length, what.ptr, cast(int) c.name.length, c.name.ptr);
    return true;
}


// 装置の時刻を sub の印で読む．原点の無い bladeRF は，記録を出さずに valid が偽になる
private void readTime(ref Dev d) @nogc
{
    immutable failed = reportsFailure({ d.valid = d.clock.timeRange(d.min, d.max); });
    if(!d.valid && !failed && d.base == TimeBase.pps)
        report(ErrType.DEVICE_ERROR, d.name, "cannot read the device time");
    if(d.valid && !(isFinite(d.min) && isFinite(d.max) && d.min >= 0)) {
        reportf(ErrType.DEVICE_ERROR, d.name, "invalid device time (%f to %f s)", d.min, d.max);
        d.valid = false;
    }
}


/**
装置を並べて時刻合わせをし，終わったあとに確かめる（TIME_SYNC と SYNC の段 3）．結果は devs の result に入れる．全部の装置が成功なら true．
装置ごとの結果は，装置ごとの印の記録の数で決める．数は命令の印に足す
*/
private bool syncTimes(Dev[] devs)
{
    auto main = currentMark();
    scope(exit) setMark(main);

    // 全部の装置に積んでから待つ（同じ PPS の縁で 0 にするため）
    foreach(ref d; devs) {
        if(d.base == TimeBase.none) continue;
        d.sub = newCommandMark(main.cmdSeq);
        setMark(d.sub);
        d.dev.setParam("set_time_unknown_pps_to_zero", "[]", null);
    }
    foreach(ref d; devs) {
        if(d.sub is null) continue;
        setMark(d.sub);
        d.dev.setParam("wait_set_time_unknown_pps", "[]", null);
    }

    // 確かめ：マザーボード 0 の時刻が 0〜2 秒，pps の装置はマザーボードの間（local の装置は比べない）
    foreach(ref d; devs) {
        if(d.sub is null || atomicLoad(d.sub.reported)) continue;
        setMark(d.sub);
        readTime(d);
        if(!d.valid) continue;
        long tick;
        double rate;
        if(!d.clock.timeNow(tick, rate)) continue;     // 読み出しの失敗は装置が記録する
        immutable t0 = tick / rate;                     // マザーボード 0
        if(!(t0 >= 0 && t0 < 2))
            reportf(ErrType.DEVICE_ERROR, d.name, "the device time is %.3f s after the time sync (expected 0 to 2 s)", t0);
        else if(d.base == TimeBase.pps && d.max - d.min > maxSkewSec)
            reportf(ErrType.DEVICE_ERROR, d.name, "the mboard times differ by %.3f s after the time sync", d.max - d.min);
    }

    // pps の装置の間
    setMark(main);
    double lo = 0, hi = 0;
    bool any;
    foreach(ref d; devs) {
        if(d.base != TimeBase.pps || !d.valid || atomicLoad(d.sub.reported)) continue;
        lo = !any || d.min < lo ? d.min : lo;
        hi = !any || d.max > hi ? d.max : hi;
        any = true;
    }
    immutable mismatch = any && hi - lo > maxSkewSec;
    if(mismatch)
        reportf(ErrType.DEVICE_ERROR, "@server", "the times of the pps devices differ by %.3f s after the time sync", hi - lo);

    bool all = !mismatch;
    foreach(ref d; devs) {
        if(d.sub is null) continue;
        immutable reported = atomicLoad(d.sub.reported);
        d.result = reported || (mismatch && d.base == TimeBase.pps) ? Result.failed : Result.synced;
        all &= d.result == Result.synced;
        atomicOp!"+="(main.reported, reported);
        atomicOp!"+="(main.created, atomicLoad(d.sub.created));
        release(d.sub);     // 装置の非同期の作業は，wait で済んでいる
        d.sub = null;
    }
    return all;
}


// 応答の本体を組み立てる（先頭の u64 は本体の長さ）
private struct Writer
{
    ubyte[] buf;
    size_t pos = 8;

    void put(T)(T v)
    {
        assert(pos + T.sizeof <= buf.length);
        buf[pos .. pos + T.sizeof] = (cast(const(ubyte)*)&v)[0 .. T.sizeof];
        pos += T.sizeof;
    }

    void putString(const(char)[] s)
    {
        put(cast(ulong) s.length);
        assert(pos + s.length <= buf.length);
        buf[pos .. pos + s.length] = cast(const(ubyte)[]) s;
        pos += s.length;
    }

    const(ubyte)[] finish()
    {
        immutable ulong len = pos - 8;
        buf[0 .. 8] = (cast(const(ubyte)*)&len)[0 .. 8];
        return buf[0 .. pos];
    }
}


private void putDevices(ref Writer w, const(Dev)[] devs)
{
    w.put(cast(ulong) devs.length);
    foreach(ref d; devs) {
        w.putString(d.name);
        w.put(cast(uint) d.base);
        w.put(d.result);
    }
}


private size_t devicesSize(const(Dev)[] devs)
{
    size_t n = 8;
    foreach(ref d; devs) n += 16 + d.name.length;
    return n;
}


/// TIME_SYNC：本体は u64 n, デバイス名[n]．応答は u64 n, {名前; u32 timeBase; u32 result}[n]．検査で断ったときは本体なし
void runTimeSync(ref SyncContext ctx, scope const(ubyte)[] payload, scope void delegate(scope const(ubyte)[]) respond)
{
    auto reader = BinaryReader(payload);
    auto names = readNames(reader);
    scope(exit) alloc.dispose(names);
    enforce(reader.length == 0, "TIME_SYNC: trailing bytes");

    auto devs = alloc.makeArray!Dev(names.length);
    scope(exit) alloc.dispose(devs);

    bool check()
    {
        if(ctx.nPending != 0) return refuse("TIME_SYNC: some NOWAIT commands have no result yet; send WAIT first");
        if(!resolveDevices(ctx, "TIME_SYNC", names, devs)) return false;
        foreach(c; ctx.ctrls)
            if(usesAny(c, devs) && !(checkIdle("TIME_SYNC", c) && checkStopped("TIME_SYNC", c))) return false;
        return true;
    }
    if(!check()) return;        // 何も触らない

    syncTimes(devs);

    auto buf = alloc.makeArray!ubyte(8 + devicesSize(devs));
    scope(exit) alloc.dispose(buf);
    auto w = Writer(buf);
    putDevices(w, devs);
    respond(w.finish());
}


private struct Ctrl
{
    IController c;
    size_t first, n;    // streams の中の場所
}


// 挙げたコントローラのストリーマ一本
private struct Stream
{
    IStreamer s;
    size_t dev;             // used の番号
    SyncStart start;
    uint timeUse;
    long startAtNs = long.min;
}


private enum Stage : uint { none = 0, check = 1, stop = 2, timeSync = 3, verify = 4, start = 5 }


/**
SYNC：本体は u64 nDev, 名前[]; u64 nTx, 名前[]; u64 nRx, 名前[]; u64 marginNs．
応答の本体（失敗でも返す）は u32 failedStage, u32 予備, i64 startAtNs（pps の装置の開始時刻．無ければ long.min）,
u64 nDev, {名前; u32 timeBase; u32 result}[nDev], u64 nCtrl, {名前; u64 n; {u32 running; u32 timeUse; i64 startAtNs}[n]}[nCtrl]（送信，受信の順）．
検査で断ったときは failedStage=1 で，残りは空
*/
void runSync(ref SyncContext ctx, scope const(ubyte)[] payload, scope void delegate(scope const(ubyte)[]) respond)
{
    immutable deadline = MonoTime.currTime + ctx.limit;

    auto reader = BinaryReader(payload);
    auto devNames = readNames(reader);
    scope(exit) alloc.dispose(devNames);
    auto txNames = readNames(reader);
    scope(exit) alloc.dispose(txNames);
    auto rxNames = readNames(reader);
    scope(exit) alloc.dispose(rxNames);
    immutable margin = reader.tryDeserialize!ulong;
    enforce(!margin.isNull && reader.length == 0, "SYNC: malformed payload");

    Stage failed = Stage.none;
    long commonStart = long.min;

    auto devs = alloc.makeArray!Dev(devNames.length);
    scope(exit) alloc.dispose(devs);
    auto ctrls = alloc.makeArray!Ctrl(txNames.length + rxNames.length);
    scope(exit) alloc.dispose(ctrls);
    Stream[] streams;
    Dev[] used;             // 挙げたコントローラが使う装置
    scope(exit) { alloc.dispose(streams); alloc.dispose(used); }

    // 段 1：検査（何も変えない）
    bool check()
    {
        if(ctx.nPending != 0) return refuse("SYNC: some NOWAIT commands have no result yet; send WAIT first");
        if(margin.get < minMarginNs || margin.get > maxMarginNs)
            return refuse("SYNC: marginNs %llu is out of range (1 ms to 3600 s)", margin.get);
        if(!resolveDevices(ctx, "SYNC", devNames, devs)) return false;

        size_t total;
        foreach(i, ref e; ctrls) {
            immutable tx = i < txNames.length;
            auto name = tx ? txNames[i] : rxNames[i - txNames.length];
            auto p = name in ctx.ctrls;
            if(p is null) return refuse("SYNC: no controller named '%.*s'", cast(int) name.length, name.ptr);
            if(p.direction != (tx ? Direction.tx : Direction.rx))
                return refuse("SYNC: controller '%.*s' is not a %s controller", cast(int) name.length, name.ptr, tx ? "transmit".ptr : "receive".ptr);
            foreach(ref o; ctrls[0 .. i])
                if(o.c is *p) return refuse("SYNC: controller '%.*s' is listed twice", cast(int) name.length, name.ptr);
            e = Ctrl(*p, total, p.syncStreamers.length);
            total += e.n;
        }

        foreach(ref e; ctrls) if(!checkIdle("SYNC", e.c)) return false;
        foreach(c; ctx.ctrls) {
            bool listed;
            foreach(ref e; ctrls) listed |= e.c is c;
            if(!listed && usesAny(c, devs) && !(checkIdle("SYNC", c) && checkStopped("SYNC", c))) return false;
        }

        foreach(ref e; ctrls[0 .. txNames.length])
            foreach(i; 0 .. e.n)
                if(!e.c.hasSignal(i))
                    return refuse("SYNC: controller '%.*s' has no valid transmit signal (the last TX_SET_SIGNAL did not succeed)", cast(int) e.c.name.length, e.c.name.ptr);

        streams = alloc.makeArray!Stream(total);
        used = alloc.makeArray!Dev(ctx.devs.length);
        size_t nused;
        foreach(ref e; ctrls) {
            foreach(i, s; e.c.syncStreamers) {
                auto dev = (cast(shared) s).device;
                size_t k;
                while(k < nused && used[k].dev !is dev) ++k;
                if(k == nused) used[nused++] = makeDev(dev.name, dev);
                streams[e.first + i] = Stream(s, k);
            }
        }
        // 一つのスレッドに渡す開始時刻は一つ．pps の装置どうしは同じ時刻，local の装置は装置ごと
        foreach(ref e; ctrls) {
            if(!e.c.sharesThread) continue;
            Dev* a;
            foreach(ref st; streams[e.first .. e.first + e.n]) {
                auto d = &used[st.dev];
                if(d.base == TimeBase.none) continue;
                if(a is null) a = d;
                else if(a.dev !is d.dev && (a.base == TimeBase.local || d.base == TimeBase.local))
                    return refuse("SYNC: controller '%.*s' (singleThread) mixes devices with different time bases (%.*s: %s, %.*s: %s); remove singleThread or split the controller",
                                  cast(int) e.c.name.length, e.c.name.ptr,
                                  cast(int) a.name.length, a.name.ptr, a.base == TimeBase.pps ? "pps".ptr : "local".ptr,
                                  cast(int) d.name.length, d.name.ptr, d.base == TimeBase.pps ? "pps".ptr : "local".ptr);
            }
        }
        return true;
    }

    // 終了の合図か全体の上限．以後は何も開始せず，TIMEOUT にする
    bool cutOff()
    {
        if(!atomicLoad(*ctx.stop) && MonoTime.currTime < deadline) return false;
        atomicStore(currentMark().timedOut, true);
        return true;
    }

    // 生きているスレッドに積んだ作業がすべて済むまで待つ．時間切れ・終了の合図・終わったスレッドがあれば false
    bool waitAll()
    {
        for(;;) {
            if(atomicLoad(*ctx.stop)) return !cutOff();
            bool pending;
            IController dead;
            foreach(ref e; ctrls) {
                pending |= e.c.liveThreadsPending;      // 先に読む（あとで終わったスレッドは，下で見つかる）
                if(e.c.anyDeviceThreadFinished) dead = e.c;
            }
            if(!pending) {
                if(dead is null) return atomicLoad(*ctx.stop) ? !cutOff() : true;     // 読んでいる間に立った終了の合図
                if(!ctx.dead) report(ErrType.DEVICE_EXCEPTION, dead.name, "a device thread finished before the command was executed");
                ctx.dead = true;
                return false;
            }
            if(cutOff()) return false;
            Thread.sleep(500.usecs);
        }
    }

    bool timedOut() { return atomicLoad(currentMark().timedOut); }

    void stopAll() { foreach(ref e; ctrls) e.c.abortStart(); }

    bool allIn(RunState state)
    {
        foreach(ref e; ctrls)
            foreach(i; 0 .. e.n)
                if(e.c.streamerState(i) != state) return false;
        return true;
    }

    // 段 4：照合と開始時刻．失敗は記録して false
    bool verify()
    {
        double lo = 0, hi = 0;
        bool any, ok = true;
        foreach(ref d; used) {
            if(d.dev is null || d.base == TimeBase.none) continue;
            ok &= !reportsFailure({ readTime(d); });
            if(d.base == TimeBase.pps && d.valid) {
                lo = !any || d.min < lo ? d.min : lo;
                hi = !any || d.max > hi ? d.max : hi;
                any = true;
            }
        }
        if(!ok) return false;
        if(any && hi - lo > maxSkewSec) {
            reportf(ErrType.DEVICE_ERROR, "@server", "the times of the pps devices differ by %.3f s; run a time sync (put the devices in the SYNC list)", hi - lo);
            return false;
        }

        // 1 ms の倍数に切り上げる
        static ulong roundUp(double ns) { return cast(ulong) ceil(ns / 1e6) * 1_000_000; }
        if(any) commonStart = roundUp(hi * 1e9 + margin.get);
        foreach(ref d; used) {
            if(d.dev is null) continue;
            if(d.base == TimeBase.pps) d.atNs = commonStart;
            // local は装置ごと．原点の無い bladeRF は余裕だけ
            else d.atNs = roundUp((d.valid ? d.max * 1e9 : 0) + margin.get);
        }
        foreach(ref st; streams) {
            auto d = &used[st.dev];
            st.start = SyncStart(d.base != TimeBase.none, d.base == TimeBase.none ? 0 : d.atNs);
        }
        return true;
    }

    bool startQueued;

    // 段 2〜5．失敗した段を返す
    Stage run()
    {
        stopAll();
        if(!waitAll() || !allIn(RunState.stopped)) return Stage.stop;

        if(devs.length != 0 && !syncTimes(devs)) return Stage.timeSync;
        // 時刻合わせは TCP スレッドで待つので，ここで上限と終了の合図を確かめる
        if(cutOff()) return Stage.timeSync;

        if(!verify()) return Stage.verify;
        if(cutOff()) return Stage.start;

        startQueued = true;
        foreach(ref e; ctrls) {
            auto starts = alloc.makeArray!SyncStart(e.n);
            scope(exit) alloc.dispose(starts);
            foreach(i, ref st; streams[e.first .. e.first + e.n]) {
                starts[i] = st.start;
                st.timeUse = st.start.timed ? timeUseOf(st.s, st.start.atNs) : 3;
                if(st.start.timed) st.startAtNs = st.start.atNs;
            }
            e.c.queueSyncStart(starts);
        }
        if(!waitAll() || !allIn(RunState.running)) return Stage.start;
        return Stage.none;
    }

    if(!check()) failed = Stage.check;
    else {
        failed = run();
        if(failed == Stage.none) {
            foreach(ref e; ctrls) e.c.releaseSyncHold();
        } else {
            // 受信の遅刻の諦めのように，命令の印の無い理由で状態が違うことがある．failedStage != 0 の応答は OK にしない
            if(!atomicLoad(currentMark().reported) && !timedOut())
                reportf(ErrType.DEVICE_ERROR, "@server", "SYNC failed at stage %u: a streamer is not in the expected state (did a receiver stop during the start?)", cast(uint) failed);
            // 開始を積んだあとの失敗は，始めた分を止める（それより前は，停止の段で全部に停止を送ってある）．時間切れは，積むだけで待たない
            if(startQueued) {
                stopAll();
                if(!timedOut()) waitAll();
            }
        }
    }

    immutable checked = failed != Stage.check;
    size_t size = 8 + 16 + 8 + 8;
    if(checked) {
        size += devicesSize(devs);
        foreach(ref e; ctrls) size += 16 + e.c.name.length + e.n * 16;
    }
    auto buf = alloc.makeArray!ubyte(size);
    scope(exit) alloc.dispose(buf);
    auto w = Writer(buf);
    w.put(cast(uint) failed);
    w.put(cast(uint) 0);
    w.put(commonStart);
    if(!checked) {
        w.put(cast(ulong) 0);
        w.put(cast(ulong) 0);
    } else {
        putDevices(w, devs);
        w.put(cast(ulong) ctrls.length);
        foreach(ref e; ctrls) {
            // 作業が残るコントローラは，止まったかを確かめられていない
            immutable unverified = e.c.syncDeviceThreads(Duration.zero);
            w.putString(e.c.name);
            w.put(cast(ulong) e.n);
            foreach(i, ref st; streams[e.first .. e.first + e.n]) {
                w.put(cast(uint) (unverified ? RunState.unknown : e.c.streamerState(i)));
                w.put(st.timeUse);
                w.put(st.startAtNs);
            }
        }
    }
    respond(w.finish());
}
