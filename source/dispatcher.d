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
import stopflag : stop_signal_called;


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


    this(LocalRef!(shared(IDevice))[string] devices, IController[string] controllers)
    {
        this.devs = devices;
        this.ctrls = controllers;
        this.stop = &stop_signal_called;
    }


    /// 接続が閉じたときに呼ぶ．未報告の結果を捨てる（積んだ作業は実行され，記録は記録簿に残る）
    void dropPending()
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
        auto prevMark = setMark(mark);
        scope(exit) {
            setMark(prevMark);
            release(mark);
        }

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
            immutable noWait = (flags.get & flagNoWait)
                && (cmdId == Cmd.START || cmdId == Cmd.STOP || cmdId == Cmd.TX_SET_SIGNAL || cmdId == Cmd.RX_SET_ALIGN);
            enforce(!noWait || nPending_ < maxPending, "Too many commands without WAIT (limit 1024); send WAIT first");

            if(cmdId == Cmd.WAIT) {
                enforce(target.get.length == 0, "A server command takes no target");
                enforce(reader.length == 0, "WAIT takes no payload");
                this.waitPending(mark, sent, writer);
            } else
                this.execute(cmd.get, target.get, reader.buffer, ctrl, &respond);

            // 検査で断ったものは何も積んでいないので，ここを通らず，下で ERROR になる
            if(noWait && !sent && mark.pushed) {
                retain(mark);
                marks_[nPending_] = mark;
                pending_[nPending_++] = Pending(cmdId, ctrl);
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

        if(!sent) {
            ulong[1] noBody = 0;
            respond(cast(ubyte[]) noBody[]);
        }
    }


  private:
    LocalRef!(shared(IDevice))[string] devs;
    IController[string] ctrls;
    ulong lastCmdSeq_;      // 接続をまたいで増える

    // 未報告の NOWAIT の命令（受け付けた順）．SYNC・TIME_SYNC（S4）は，nPending_ != 0 なら断る
    static struct Pending { uint cmd; IController ctrl; }
    Pending[maxPending] pending_;
    CommandMark*[maxPending] marks_;    // pending_ と同じ並び
    size_t nPending_;


    /// 命令の「積む」段．ctrl には，作業を積んだかもしれないコントローラを入れる
    void execute(uint cmd, scope const(char)[] target, scope const(ubyte)[] payload, ref IController ctrl,
                 scope void delegate(scope const(ubyte)[]) respond)
    {
        dbg.writefln("cmd = %s, target = %s, payload.length = %s", cmd, target, payload.length);

        if(cmd < 0x10) {
            enforce(target.length == 0, "A server command takes no target");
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
            c.setStopFlag(stop);
            c.processMessage(cmd, payload, respond);
        }
    }


    private void deviceCommand(uint cmd, ref LocalRef!(shared(IDevice)) dev, scope const(ubyte)[] payload,
                               scope void delegate(scope const(ubyte)[]) respond)
    {
        auto reader = BinaryReader(payload);
        // 短いメッセージは Error（範囲外）ではなく Exception にする
        switch(cmd) {
        case Cmd.DEV_SET_PARAM:
            const(char)[] key = reader.tryDeserializeArray!char.enforceIsNotNull("[Error] Cannot deserialize key.").get;
            const(char)[] value = reader.tryDeserializeArray!char.enforceIsNotNull("[Error] Cannot deserialize value.").get;
            enforce(reader.length == 0, "DEV_SET_PARAM: trailing bytes");
            dev.get.setParam(key, value, null);
            break;
        case Cmd.DEV_GET_PARAM:
            const(char)[] key = reader.tryDeserializeArray!char.enforceIsNotNull("[Error] Cannot deserialize key.").get;
            enforce(reader.length == 0, "DEV_GET_PARAM: trailing bytes");
            UniqueArray!char ret = dev.get.getParam(key, null);
            ulong[2] len = [ulong.sizeof + ret.length, ret.length];
            respond(cast(ubyte[]) len[]);
            respond(cast(ubyte[]) ret.array);
            break;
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
            if(MonoTime.currTime >= deadline) {
                if(atomicLoad(mark.refs) == 1) break;   // 確かめたあとで済んでいた
                atomicStore(mark.timedOut, true);
                writefln("[EzSDR] command 0x%02X (cmdSeq %s) did not finish within %s", cmd, mark.cmdSeq, commandLimit);
                break;
            }
            Thread.sleep(500.usecs);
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
        this.settle(cmd, mark, ctrl, MonoTime.currTime + commandLimit);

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
        size_t size = 16;       // 本体の長さと n
        foreach(ref p; pending_[0 .. count]) size += 40 + p.ctrl.name.length;
        auto buf = cast(ubyte[]) Mallocator.instance.allocate(size);
        scope(exit) Mallocator.instance.deallocate(buf);
        enforce(buf.length == size, "WAIT: out of memory");

        immutable deadline = MonoTime.currTime + commandLimit;
        foreach(i; 0 .. count) this.settle(pending_[i].cmd, marks_[i], pending_[i].ctrl, deadline);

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
            w.put(cast(ulong) 0);       // NOWAIT が効く命令の本体は，今はどれも空
        }
        this.dropPending();             // TIMEOUT のものも一覧から外す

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
