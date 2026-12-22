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
import errlog;
import stopflag : stop_signal_called;


/// 応答の状態（v3.1 の設計 §2.3）
enum Status : uint { OK = 0, ERROR = 1, TIMEOUT = 2 }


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
            // bit0（NOWAIT）は batch（S1b）で足す．それまでは，知らない bit と同じく断る
            enforce(flags.get == 0, "Unsupported command flags");
            this.execute(cmd.get, target.get, reader.buffer, ctrl, &respond);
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


    /// 「締める」段と，枠の頭の書き出し．bodyHead は本体の長さ（u64）で始まる
    private void writeResponse(uint cmd, CommandMark* mark, IController ctrl, scope const(ubyte)[] bodyHead,
                               scope void delegate(scope const(ubyte)[]) writer)
    {
        // この命令が積んだ作業が，印を手放すのを待つ
        immutable deadline = MonoTime.currTime + commandLimit;
        while(atomicLoad(mark.refs) > 1) {
            if(atomicLoad(*stop)) {
                atomicStore(mark.timedOut, true);
                break;
            }
            if(ctrl !is null && ctrl.anyDeviceThreadFinished) {
                if(atomicLoad(mark.refs) == 1) break;
                report(ErrType.DEVICE_EXCEPTION, ctrl.name, "a device thread finished before the command was executed");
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

        ulong latest;
        bool lost, reported;
        immutable n = errlog.readByCommand(mark, errBuf_[], latest, lost, reported);
        immutable status = atomicLoad(mark.timedOut) ? Status.TIMEOUT : reported ? Status.ERROR : Status.OK;

        ulong bodyLen;
        (cast(ubyte*)&bodyLen)[0 .. 8] = bodyHead[0 .. 8];

        auto w = RespWriter(respBuf_[], 8);
        w.put(cmd);
        w.put(cast(uint) status);
        w.put(cast(uint) lost);    // この命令の記録の一部が消えた
        w.put(cast(uint) 0);
        w.put(mark.cmdSeq);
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
