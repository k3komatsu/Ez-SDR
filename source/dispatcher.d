module dispatcher;

import std.stdio;
import controller;
import device;
import utils;
import multithread;
import std.exception;
import core.atomic;
import core.thread : Thread;
import core.time : Duration, MonoTime, seconds, usecs;
import std.experimental.allocator.mallocator : Mallocator;
import errlog;
import std.json : JSONValue;
import tcp_iface : serverVersion;
import stopflag : stop_signal_called;
import sync : SyncContext, runSync, runTimeSync;


/// 応答の状態（v3.1 の設計 §2.3）
enum Status : uint { OK = 0, ERROR = 1, TIMEOUT = 2, ACCEPTED = 3 }


/// 命令の枠の flags の bit0：作業を積んだら ACCEPTED で返り，結果は WAIT で返す
enum uint flagNoWait = 1;
/// 結果をまだ WAIT で返していない NOWAIT の命令の上限
enum size_t maxPending = 1024;


class MessageDispatcher
{
    alias dbg = debugMsg!"MessageDispatcher";

    shared(bool)* stop;                     /// 終了の合図．命令の待ちを打ち切る
    Duration commandLimit = 60.seconds;     /// 作業の完了を待つ上限
    const(ubyte)[] describeBody;            /// DESCRIBE の応答の本体（先頭は u64 の長さ）．起動時に一度作る
    bool stopOnDisconnect;                  /// 今の接続の挨拶の印
    int peerFd = -1;                        /// 今の接続のソケット
    bool peerGone;                          /// 出力：命令の待ちで相手の切断に気づいた．何も読まずに後始末へ進む


    this(LocalRef!(shared(IDevice))[string] devices, IController[string] controllers)
    {
        this.devs = devices;
        this.ctrls = controllers;
        this.stop = &stop_signal_called;
    }


    /// 接続が閉じたときに呼ぶ．未報告の結果を捨てる（積んだ作業は実行され，記録は記録簿に残る）．
    /// stopOnDisconnect の接続なら，その接続が始めた送信を止める．待ちは全体で commandLimit まで
    void dropPending()
    {
        immutable deadline = MonoTime.currTime + commandLimit;
        // 始め直しの停止の失敗の後始末は，切断の停止より先に積み，結果を捨てる前に行う
        this.settlePending(true, deadline);
        // 停止は，先に積んだ開始のあとに実行されるので，上の待ちが時間切れでも送信は残らない．
        // 終了の合図が立っていれば積まない（スレッドの終了の処理が止める）
        if(stopOnDisconnect && !atomicLoad(*stop)) {
            foreach(c; ctrls) c.queueStopStartedBy(conn_);
            // 次の接続の TIME_SYNC・SYNC が，実行されていない停止のせいで断られないように，済むまで待つ
            while(!atomicLoad(*stop)) {
                bool waiting;
                foreach(c; ctrls) waiting |= c.pendingFrom(conn_);
                if(!waiting) break;
                if(MonoTime.currTime >= deadline) {
                    writefln("[EzSDR] the stop on disconnect did not finish within %s", commandLimit);
                    break;
                }
                Thread.sleep(500.usecs);
            }
        }
        foreach(c; ctrls) c.setStopFlag(stop, -1);
        this.releasePending();
        ++conn_;
        stopOnDisconnect = false;
        peerFd = -1;
        peerGone = false;
    }


    private void releasePending()
    {
        foreach(m; marks_[0 .. nPending_]) release(m);
        nPending_ = 0;
    }


    /**
    命令の枠一つ（frameLen より後ろ）を実行し，応答の枠を一つ writer に書く．
    命令の失敗（例外を含む）は ERROR の応答にする．writer が投げた例外だけは外へ出る
    */
    void dispatch(scope const(ubyte)[] frame, scope void delegate(scope const(ubyte)[]) writer)
    {
        auto reader = BinaryReader(frame);
        immutable cmd = reader.tryDeserialize!uint;
        immutable flags = reader.tryDeserialize!uint;
        auto target = reader.tryDeserializeArray!char;

        immutable uint cmdId = cmd.isNull ? 0 : cmd.get;
        auto mark = newCommandMark(++lastCmdSeq_);
        mark.conn = conn_;
        auto prevMark = setMark(mark);
        scope(exit) {
            setMark(prevMark);
            release(mark);
        }
        abandoned_ = false;

        IController ctrl;
        bool sent;

        // 本体の最初の書き込みは，本体の長さ（u64）で始まる．その前に作業の完了を待ち，状態と記録を締めて枠の頭を書く
        void respond(scope const(ubyte)[] chunk)
        {
            if(sent) {
                writer(chunk);
                return;
            }
            sent = true;
            this.writeResponse(cmdId, mark, ctrl, chunk, writer);
        }

        const(char)[] source = "@server";
        try {
            enforce(!target.isNull && !flags.isNull && !cmd.isNull, "Malformed command header");
            if(target.get.length) source = target.get;
            enforce((flags.get & ~flagNoWait) == 0, "Unsupported command flags");

            // NOWAIT が効くのは，デバイススレッドで実行するこの四つだけ．ほかの命令では無視する
            immutable noWait = (flags.get & flagNoWait) && noWaitApplies(cmdId);
            enforce(!noWait || nPending_ < maxPending, "Too many commands without WAIT (limit 1024); send WAIT first");

            if(cmdId == Cmd.WAIT) {
                enforce(target.get.length == 0, "A server command takes no target");
                enforce(reader.length == 0, "WAIT takes no payload");
                this.waitPending(mark, sent, writer);
            } else
                this.execute(cmd.get, target.get, reader.buffer, noWait, ctrl, &respond);

            // 検査で断ったものは何も積んでいないので，ここを通らず，下で ERROR になる
            if(noWait && !sent && mark.pushed) {
                retain(mark);
                marks_[nPending_] = mark;
                // 始め直す（停止が失敗しうる）のは，時刻つきの START だけ
                immutable timedStart = cmdId == Cmd.START && reader.buffer.length == 16 && reader.buffer[0] != 0;
                pending_[nPending_++] = Pending(cmdId, ctrl, timedStart);
                sent = true;
                ulong latest;
                errlog.readByCommands(null, errBuf_[], latest, null);
                immutable ulong[1] noBody = 0;
                this.writeFrame(cmdId, Status.ACCEPTED, false, mark.cmdSeq, latest, 0, cast(const(ubyte)[]) noBody[], writer);
            }
        } catch(Exception ex) {
            if(sent) throw ex;      // 応答を書き始めた後は，枠が壊れるので接続を切る
            report(ErrType.COMMAND_REJECTED, source, ex.msg);
        }

        if(mark.peerGone) peerGone = true;
        else if(!sent) {
            ulong[1] noBody = 0;
            // START・STOP の本体は，デバイススレッドが欄を埋める（締める段で待ったあとに読む）
            respond(mark.response !is null ? mark.response[0 .. mark.responseLen] : cast(ubyte[]) noBody[]);
        }
    }


  private:
    LocalRef!(shared(IDevice))[string] devs;
    IController[string] ctrls;
    ulong lastCmdSeq_;      // 接続をまたいで増える
    ulong conn_ = 1;        // 接続の番号．閉じるたびに増える
    bool abandoned_;        // 今の命令（SYNC）の作業に，終わったスレッドのものがある

    // 未報告の NOWAIT の命令（受け付けた順）．SYNC・TIME_SYNC は，nPending_ != 0 なら断る
    static struct Pending { uint cmd; IController ctrl; bool followUp; }    // followUp：後始末の停止を積む機会が残っている
    Pending[maxPending] pending_;
    CommandMark*[maxPending] marks_;    // pending_ と同じ並び
    size_t nPending_;


    /// 命令の「積む」段．ctrl には，作業を積んだかもしれないコントローラを入れる
    void execute(uint cmd, scope const(char)[] target, scope const(ubyte)[] payload, bool noWait, ref IController ctrl,
                 scope void delegate(scope const(ubyte)[]) respond)
    {
        dbg.writefln("cmd = %s, target = %s, payload.length = %s", cmd, target, payload.length);

        if(cmd < 0x10) {
            enforce(target.length == 0, "A server command takes no target");
            if(cmd == Cmd.DESCRIBE) {
                enforce(payload.length == 0, "DESCRIBE takes no payload");
                enforce(describeBody.length != 0, "DESCRIBE: not available");
                respond(describeBody);
                return;
            }
            if(cmd == Cmd.TIME_SYNC || cmd == Cmd.SYNC) {
                auto ctx = SyncContext(devs, ctrls, stop, commandLimit, nPending_);
                if(cmd == Cmd.SYNC) runSync(ctx, payload, (chunk) { abandoned_ = ctx.dead; respond(chunk); });
                else runTimeSync(ctx, payload, respond);
                return;
            }
            enforce(cmd == Cmd.LOG_READ, "Unknown command");
            this.readLog(payload, respond);
        } else if(cmd < 0x20) {
            auto dev = target in devs;
            enforce(dev !is null, "Invalid target: a device name is required");
            this.deviceCommand(cmd, *dev, payload, respond);
        } else {
            auto c = target in ctrls;
            enforce(c !is null, "Invalid target: a controller name is required");
            enforce(cmd <= 0xFF, "Unknown command");
            enforce(!c.anyDeviceThreadFinished, "A device thread of this controller has finished");
            ctrl = *c;
            c.setStopFlag(stop, peerFd);
            // 次の二つの待ちは，合わせて一つの上限
            immutable deadline = MonoTime.currTime + commandLimit;
            this.finishPendingStarts(ctrl, deadline);
            // SET_PARAM・GET_PARAM は作業の列を通らないので，先に積んだ作業が済んでから実行する
            if((cmd == Cmd.SET_PARAM || cmd == Cmd.GET_PARAM) && !this.waitQueued(cmd, ctrl, deadline)) return;
            c.processMessage(cmd, payload, respond);
        }
    }


    /// コントローラに積んだ作業がすべて済むのを待つ．偽なら何も実行しない（時間切れと終了の合図は TIMEOUT，終わったスレッドは ERROR）
    private bool waitQueued(uint cmd, IController ctrl, MonoTime deadline)
    {
        while(ctrl.syncDeviceThreads(Duration.zero)) {      // 上限 0 は，残っているかを聞くだけ
            if(ctrl.anyDeviceThreadFinished) {
                report(ErrType.DEVICE_EXCEPTION, ctrl.name, "a device thread finished before the command was executed");
                return false;
            }
            immutable stopping = atomicLoad(*stop);
            if(stopping || MonoTime.currTime >= deadline) {
                atomicStore(currentMark().timedOut, true);
                if(!stopping) writefln("[EzSDR] command 0x%02X: queued commands did not finish within %s; not executed", cmd, commandLimit);
                return false;
            }
            Thread.sleep(500.usecs);
        }
        return true;
    }


    private void deviceCommand(uint cmd, ref LocalRef!(shared(IDevice)) dev, scope const(ubyte)[] payload,
                               scope void delegate(scope const(ubyte)[]) respond)
    {
        switch(cmd) {
        case Cmd.DEV_TIME_GET: {
            enforce(payload.length == 0, "DEV_TIME_GET takes no payload");
            auto clock = cast(shared(IClockDevice)) dev.get;
            uint base = TimeBase.none, valid = 0;
            long tick = 0;
            double tickRate = 0;
            if(clock !is null) {
                base = clock.timeBase;
                valid = clock.timeNow(tick, tickRate);
                if(!valid) { tick = 0; tickRate = 0; }     // out 引数は nan で始まる
            }
            ulong[4] buf = [24, base | (cast(ulong) valid << 32), tick, *cast(ulong*) &tickRate];
            respond(cast(ubyte[]) buf[]);
            break;
        }
        default:
            enforce(0, "Unknown command");
        }
    }


    /// LOG_READ：要求は since u64．応答の本体は latest u64, flags u32（bit0 ＝ 一部が消えていた）, 予備 u32, n u64, Record[n]
    private void readLog(scope const(ubyte)[] payload, scope void delegate(scope const(ubyte)[]) respond)
    {
        enforce(payload.length == ulong.sizeof, "LOG_READ: the payload must be u64 since");
        auto reader = BinaryReader(payload);
        immutable since = reader.read!ulong;

        ulong latest;
        bool lost;
        immutable n = errlog.readSince(since, errBuf_[], latest, lost);   // ロックの中でコピーされる

        // ロックの外で，GC を使わず固定のバッファに組み立てる
        auto w = RespWriter(logBuf_[], 8);
        w.put(latest);
        w.put(cast(uint) lost);
        w.put(cast(uint) 0);
        w.put(cast(ulong) n);
        foreach(ref r; errBuf_[0 .. n])
            w.putRecord(r);
        immutable ulong bodyLen = w.pos - 8;
        logBuf_[0 .. 8] = (cast(const(ubyte)*)&bodyLen)[0 .. 8];
        respond(logBuf_[0 .. w.pos]);
    }


    /// 「締める」段の待ち：この命令が積んだ作業が，印を手放すのを deadline まで待つ
    private void settle(uint cmd, CommandMark* mark, IController ctrl, MonoTime deadline)
    {
        while(atomicLoad(mark.refs) > 1) {
            if(atomicLoad(*stop)) {
                if(atomicLoad(mark.refs) == 1) break;
                atomicStore(mark.timedOut, true);
                break;
            }
            if(ctrl !is null && ctrl.anyDeviceThreadFinished) {
                if(atomicLoad(mark.refs) == 1) break;
                auto prevMark = setMark(mark);
                report(ErrType.DEVICE_EXCEPTION, ctrl.name, "a device thread finished before the command was executed");
                setMark(prevMark);
                break;
            }
            if(atomicLoad(mark.timedOut)) break;    // 一度打ち切った命令は，もう待たない
            if(MonoTime.currTime >= deadline) {
                if(atomicLoad(mark.refs) == 1) break;   // 確かめたあとで済んでいた
                atomicStore(mark.timedOut, true);
                writefln("[EzSDR] command 0x%02X (cmdSeq %s) did not finish within %s", cmd, mark.cmdSeq, commandLimit);
                break;
            }
            Thread.sleep(500.usecs);
        }
    }


    /**
    命令を締める：作業の完了を待ち，始め直しの停止が失敗した START なら，コントローラの全スレッドに停止を積んで待つ（§1.5）
    */
    private void settleCommand(uint cmd, CommandMark* mark, IController ctrl, MonoTime deadline)
    {
        this.settle(cmd, mark, ctrl, deadline);
        if(ctrl !is null && this.queueCleanup(mark, ctrl)) this.settle(cmd, mark, ctrl, deadline);
    }


    /// 始め直しの停止が失敗していれば，全スレッドに停止を積んで true
    private bool queueCleanup(CommandMark* mark, IController ctrl)
    {
        if(!cas(&mark.restartFailed, 1u, 0u)) return false;
        auto prev = setMark(mark);
        ctrl.abortStart();
        setMark(prev);
        return true;
    }


    /// 未報告の命令を一つの期限で締める．済んだものから後始末を積む（止まらないコントローラが，ほかの後始末を遅らせないように）．
    /// startsOnly（切断のとき）は，後始末の残る START だけを，停止を積むまで待つ
    private void settlePending(bool startsOnly, MonoTime deadline)
    {
        while(MonoTime.currTime < deadline && !atomicLoad(*stop)) {
            bool waiting;
            foreach(i, ref p; pending_[0 .. nPending_]) {
                if(startsOnly && !p.followUp) continue;
                if(atomicLoad(marks_[i].refs) > 1)
                    waiting |= !atomicLoad(marks_[i].timedOut) && !p.ctrl.anyDeviceThreadFinished;
                else if(p.followUp) {
                    p.followUp = false;
                    waiting |= this.queueCleanup(marks_[i], p.ctrl);
                }
            }
            if(!waiting) break;
            Thread.sleep(500.usecs);
        }
        // 残りは時間切れ・終了・終わったスレッドの扱いを settle に任せる
        foreach(i, ref p; pending_[0 .. nPending_]) {
            if(p.followUp) {
                p.followUp = false;
                this.settleCommand(p.cmd, marks_[i], p.ctrl, deadline);
            } else if(!startsOnly)
                this.settle(p.cmd, marks_[i], p.ctrl, deadline);
        }
    }


    /// このコントローラへの次の命令を積む前に（次が NOWAIT でも），NOWAIT の時刻つきの START を締める．
    /// 後始末の停止が次の命令の作業より後になると，次の START で始めたものを止めてしまう．
    /// 時間切れで締められなかったものは，この後は後始末をしない
    private void finishPendingStarts(IController ctrl, MonoTime deadline)
    {
        foreach(i; 0 .. nPending_)
            if(pending_[i].followUp && pending_[i].ctrl is ctrl) {
                pending_[i].followUp = false;
                this.settleCommand(pending_[i].cmd, marks_[i], ctrl, deadline);
            }
    }


    private static Status statusOf(CommandMark* mark)
    {
        return atomicLoad(mark.timedOut) ? Status.TIMEOUT : atomicLoad(mark.reported) ? Status.ERROR : Status.OK;
    }


    /// 「締める」段と，枠の頭の書き出し．bodyHead は本体の長さ（u64）で始まる
    private void writeResponse(uint cmd, CommandMark* mark, IController ctrl, scope const(ubyte)[] bodyHead,
                               scope void delegate(scope const(ubyte)[]) writer)
    {
        // 終わったスレッドに積んだ作業は実行されないので，待たない（SYNC が待って記録してある）
        if(!abandoned_) this.settleCommand(cmd, mark, ctrl, MonoTime.currTime + commandLimit);

        // 作業が済んでいなければ，デバイススレッドが欄を書いているので読まない
        immutable ulong[1] noBody = 0;
        if(mark.response !is null && bodyHead.ptr is mark.response && atomicLoad(mark.refs) != 1)
            bodyHead = cast(const(ubyte)[]) noBody[];

        ulong latest;
        CommandMark*[1] marks = [mark];
        bool[1] lost;
        immutable n = errlog.readByCommands(marks[], errBuf_[], latest, lost[]);
        this.writeFrame(cmd, statusOf(mark), lost[0], mark.cmdSeq, latest, n, bodyHead, writer);
    }


    /// WAIT：未報告の命令すべてを一つの期限まで待ち，命令ごとの結果（本体）と記録を返して，一覧を空にする．
    /// 本体は u64 n, {u64 cmdSeq; u32 cmd; u32 status; u32 flags; u32 予備; 文字列 target; u64 bodyLen}[n]
    private void waitPending(CommandMark* own, ref bool sent, scope void delegate(scope const(ubyte)[]) writer)
    {
        immutable count = nPending_;
        this.settlePending(false, MonoTime.currTime + commandLimit);

        // 作業が済んでいない命令の欄は読まない（本体は空）
        bool[maxPending] done;
        size_t size = 16;       // 本体の長さと n
        foreach(i, ref p; pending_[0 .. count]) {
            done[i] = marks_[i].response !is null && atomicLoad(marks_[i].refs) == 1;
            size += 40 + p.ctrl.name.length + (done[i] ? marks_[i].responseLen - 8 : 0);
        }
        auto buf = cast(ubyte[]) Mallocator.instance.allocate(size);
        scope(exit) Mallocator.instance.deallocate(buf);
        enforce(buf.length == size, "WAIT: out of memory");

        bool[maxPending] lost;
        ulong latest;
        immutable n = errlog.readByCommands(marks_[0 .. count], errBuf_[], latest, lost[0 .. count]);

        auto w = RespWriter(buf);
        w.put(cast(ulong) (size - 8));
        w.put(cast(ulong) count);
        Status total = Status.OK;
        foreach(i, ref p; pending_[0 .. count]) {
            immutable status = statusOf(marks_[i]);
            if(status == Status.TIMEOUT || total == Status.OK) total = status;
            w.put(marks_[i].cmdSeq);
            w.put(p.cmd);
            w.put(cast(uint) status);
            w.put(cast(uint) lost[i]);
            w.put(cast(uint) 0);
            w.put(cast(ulong) p.ctrl.name.length);
            w.putBytes(cast(const(ubyte)[]) p.ctrl.name);
            // 待って実行したときと同じ本体（START・STOP は，ストリーマごとの並び）
            if(done[i])
                w.putBytes(marks_[i].response[0 .. marks_[i].responseLen]);
            else
                w.put(cast(ulong) 0);
        }
        this.releasePending();          // TIMEOUT のものも一覧から外す

        sent = true;
        this.writeFrame(Cmd.WAIT, total, false, own.cmdSeq, latest, n, buf, writer);
    }


    /// 応答の枠を書く．記録は errBuf_[0 .. n]
    private void writeFrame(uint cmd, Status status, bool lost, ulong cmdSeq, ulong latest, size_t n,
                            scope const(ubyte)[] bodyHead, scope void delegate(scope const(ubyte)[]) writer)
    {
        ulong bodyLen;
        (cast(ubyte*)&bodyLen)[0 .. 8] = bodyHead[0 .. 8];

        auto w = RespWriter(respBuf_[], 8);
        w.put(cmd);
        w.put(cast(uint) status);
        w.put(cast(uint) lost);    // この命令の記録の一部が消えた
        w.put(cast(uint) 0);
        w.put(cmdSeq);
        w.put(latest);
        w.put(cast(ulong) n);
        foreach(ref r; errBuf_[0 .. n])
            w.putRecord(r);
        immutable ulong frameLen = w.pos - 8 + 8 + bodyLen;
        respBuf_[0 .. 8] = (cast(const(ubyte)*)&frameLen)[0 .. 8];

        // 小さい本体は枠の頭と一度に送る（分けて送ると Nagle で待たされる）
        if(w.fits(bodyHead.length)) {
            w.putBytes(bodyHead);
            writer(respBuf_[0 .. w.pos]);
        } else {
            writer(respBuf_[0 .. w.pos]);
            writer(bodyHead);
        }
    }
}


/**
DESCRIBE の応答の本体（先頭は u64 の長さ）を作る．値は起動したあと変わらないものだけ（§1.8）．起動時に一度だけ呼ぶ（GC を使う）．
deviceList・controllerList は設定 JSON の並び
*/
const(ubyte)[] makeDescribeBody(JSONValue[] deviceList, JSONValue[] controllerList,
                                LocalRef!(shared(IDevice))[string] devices, IController[string] controllers)
{
    JSONValue[] devs, ctrls;
    foreach(d; deviceList) {
        auto name = d["name"].str;
        auto clock = cast(shared(IClockDevice)) devices[name].get;
        devs ~= JSONValue(["name": JSONValue(name), "type": d["type"],
                           "timeBase": JSONValue(cast(uint) (clock is null ? TimeBase.none : clock.timeBase))]);
    }
    foreach(c; controllerList) {
        auto name = c["name"].str;
        auto entry = controllers[name].describe();
        entry["name"] = name;
        entry["type"] = c["type"];
        ctrls ~= entry;
    }
    auto text = JSONValue(["server": JSONValue(serverVersion), "devices": JSONValue(devs), "controllers": JSONValue(ctrls)]).toString();
    ulong[1] len = text.length;
    return cast(const(ubyte)[]) len[].dup ~ cast(const(ubyte)[]) text;
}


// 命令は TCP スレッドからしか呼ばれない（接続は一度に一つ）ので，バッファは共有してよい．
// サーバは GC.disable() しているので，応答は GC で作らず，固定のバッファに組み立てる．
private __gshared ErrRecord[ringSize] errBuf_;
// 記録 = 固定 56 + 文字列二つ（u64 の長さ + 中身の最大）
private enum size_t recordSizeMax = 56 + 8 + sourceMax + 8 + messageMax;
private enum size_t logMax = 8 + 24 + ringSize * recordSizeMax;
private __gshared ubyte[logMax] logBuf_;
// 枠の頭 56 + 記録 + 一緒に送る小さい本体
private __gshared ubyte[56 + ringSize * recordSizeMax + 4096] respBuf_;

private struct RespWriter
{
    ubyte[] buf;
    size_t pos;

    // スライスの範囲検査はリリースで外れるので，書く前に fits で空きを確かめる
    bool fits(size_t n) const { return pos + n <= buf.length; }

    // 既存の直列化（rawWriteValue）と同じくホストのバイト順（little-endian）
    void put(T)(T v)
    {
        assert(fits(T.sizeof));
        buf[pos .. pos + T.sizeof] = (cast(const(ubyte)*)&v)[0 .. T.sizeof];
        pos += T.sizeof;
    }

    void putBytes(const(ubyte)[] b)
    {
        assert(fits(b.length));
        buf[pos .. pos + b.length] = b[];
        pos += b.length;
    }

    // バッファは記録の最大の長さ × ringSize より大きいので，記録は必ず入る
    void putRecord(ref const ErrRecord r)
    {
        put(r.seq);
        put(r.type);
        put(r.count);
        put(r.cmdSeq);
        put(r.firstTimeUs);
        put(r.lastTimeUs);
        put(r.devFirstNs);
        put(r.devLastNs);
        put(cast(ulong) r.sourceLen);
        putBytes(cast(const(ubyte)[]) r.source);
        put(cast(ulong) r.messageLen);
        putBytes(cast(const(ubyte)[]) r.message);
    }
}
