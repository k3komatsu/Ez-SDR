module dispatcher;

import std.stdio;
import controller;
import device;
import utils;
import multithread;
import std.exception;
import std.regex;
import core.time : msecs;
import errlog;


class MessageDispatcher
{
    alias dbg = debugMsg!"MessageDispatcher";

    this(LocalRef!(shared(IDevice))[string] devices, IController[string] controllers)
    {
        this.devs = devices;
        this.ctrls = controllers;
    }


    void dispatchToServer(scope const(char)[] target, scope const(ubyte)[] msgbuf, scope void delegate(scope const(ubyte)[]) writer)
    {
        dbg.writefln("msgbuf.length = %s", msgbuf.length);
        dbg.writefln("msgbuf = %s", msgbuf);

        auto reader = BinaryReader(msgbuf);
        scope msgtypeid = reader.tryDeserialize!ubyte;
        if(msgtypeid.isNull) {
            dbg.writefln("[Error] cannot read msgtypeid");
            return;
        }

        switch(msgtypeid.get) {
        case 0b00000000:    // 設定ファイルを返す
            enforce(0, "This command is not implemented yet.");
            break;

        case 0b00000001:    // regexに一致するコントローラを動かす
            scope const(char)[] targetRegexString = reader.tryDeserializeArray!char.enforceIsNotNull("[Error] Cannot deserialize target regex string.").get;
            auto re = regex(targetRegexString);
            foreach(string tag, IController c; ctrls) {
                if(tag.matchFirst(re)) {
                    c.resumeDeviceThreads();
                    dbg.writefln("Controller '%s' is resumed.", tag);
                }
            }
            break;

        case 0b00000010:    // regexに一致するコントローラを止める
            scope const(char)[] targetRegexString = reader.tryDeserializeArray!char.enforceIsNotNull("[Error] Cannot deserialize target regex string.").get;
            auto re = regex(targetRegexString);
            foreach(string tag, IController c; ctrls) {
                if(tag.matchFirst(re)) {
                    c.pauseDeviceThreads();
                    dbg.writefln("Controller '%s' is stopped.", tag);
                }
            }
            break;

        case 0b00000011:    // すべてのコントローラーを動かす
            foreach(t, c; ctrls)
                c.resumeDeviceThreads();
            break;
        case 0b00000100:    // すべてのコントローラーを止める
            foreach(t, c; ctrls)
                c.pauseDeviceThreads();
            break;
        case 0b00000101:    // エラー記録簿の問い合わせ（#15）
            queryErrors(reader, writer);
            break;
        default:
            dbg.writefln("msgtype = %s is not supported.", msgbuf[0]);
            break;
        }
    }


    /// 要求: since u64, 待つ上限[ms] u32 (サーバ側で maxWaitMs に切り詰める), コントローラ名 (u64 長 + UTF-8；空なら待たない)．
    /// 要求の後ろの余分なバイトは無視する．応答の形は docs/v3.md の「エラーの通知」を参照．
    private void queryErrors(ref BinaryReader reader, scope void delegate(scope const(ubyte)[]) writer)
    {
        immutable since = reader.tryDeserialize!ulong.enforceIsNotNull("[Error] Cannot deserialize since.").get;
        immutable limitMs = reader.tryDeserialize!uint.enforceIsNotNull("[Error] Cannot deserialize wait limit.").get;
        const(char)[] name = reader.tryDeserializeArray!char.enforceIsNotNull("[Error] Cannot deserialize controller name.").get;

        uint flags = 0;
        if(name.length != 0) {
            if(auto c = name in ctrls) {
                // TCP スレッドは一つしかないので，上限で長時間塞がないよう切り詰める
                immutable ms = limitMs < maxWaitMs ? limitMs : maxWaitMs;
                if(c.syncDeviceThreads(ms.msecs)) flags |= 1;
            } else
                flags |= 4;
        }

        ulong latest;
        bool lost;
        immutable n = errlog.readSince(since, errBuf_[], latest, lost);   // ロックの中でコピーされる
        if(lost) flags |= 2;

        // ロックの外で，GC を使わず固定のバッファに組み立てる．先頭 8 バイトは本体のバイト数
        auto w = RespWriter(respBuf_[], 8);
        w.put(latest);
        w.put(flags);
        immutable countPos = w.pos;
        w.put(cast(uint)0);     // 件数は入れられた分だけ，最後に書き戻す
        uint written = 0;
        ulong lastSeq = since < latest ? since : latest;   // 実際に書いた最後の通し番号（latest を上限に切り詰めた since から始める）
        foreach(ref r; errBuf_[0 .. n]) {
            // respMax があれば今は到達しない．リリースでも溢れさせないための保険
            if(!w.fits(recordMax(r))) break;
            ++written;
            lastSeq = r.seq;
            w.put(r.seq);
            w.put(r.firstTimeUs);
            w.put(r.lastTimeUs);
            w.put(r.type);
            w.put(r.count);
            w.put(r.sourceLen);
            w.putBytes(cast(const(ubyte)[]) r.source);
            w.put(r.messageLen);
            w.putBytes(cast(const(ubyte)[]) r.message);
        }
        respBuf_[countPos .. countPos + 4] = (cast(const(ubyte)*)&written)[0 .. 4];
        // 途中で止めたら，クライアントが次の since に使う latest を，書いた最後の通し番号に戻す（送れなかった記録がまた返る）
        if(written < n) respBuf_[8 .. 16] = (cast(const(ubyte)*)&lastSeq)[0 .. 8];
        immutable ulong bodyLen = w.pos - 8;
        respBuf_[0 .. 8] = (cast(const(ubyte)*)&bodyLen)[0 .. 8];
        writer(respBuf_[0 .. w.pos]);
    }


    void dispatchToAllCtrls(scope const(char)[] tag, scope const(ubyte)[] msgbuf, scope void delegate(scope const(ubyte)[]) writer)
    {
        foreach(t, c; ctrls)
            c.processMessage(msgbuf, writer);
    }


    void dispatchOtherRegex(scope const(char)[] tag, scope const(ubyte)[] msgbuf, scope void delegate(scope const(ubyte)[]) writer)
    {
        if(auto c = tag in ctrls)
            c.processMessage(msgbuf, writer);
        else if(auto d = tag in devs)
        {
            if(msgbuf.length == 0) return;
            switch(msgbuf[0]) {
            case 0b00000010:    // SetParam
                writefln("[WARNIGN] SetParam does not implemented yet.");
                break;
            case 0b00000011:    // GetParam
                writefln("[WARNIGN] GetParam does not implemented yet.");
                break;
            default:
                dbg.writefln("msgtype = %s is not supported.", msgbuf[0]);
                break;
            }
        }
        else
            writefln("[WARNIGN] cannot find tag '%s'", tag);
    }


    void dispatchToDevice(ref LocalRef!(shared(IDevice)) dev, scope const(ubyte)[] msgbuf, scope void delegate(scope const(ubyte)[]) writer)
    {
        // writeln("[WARNIGN] dispatchToDevice is not implemented yet.");
        dbg.writefln("msgbuf.length = %s", msgbuf.length);
        if(msgbuf.length == 0) return;

        auto reader = BinaryReader(msgbuf[1 .. $]);
        dbg.writefln("msgbuf = %s", msgbuf);


        switch(msgbuf[0]) {
        case 0b00000000:        // setParam
            size_t keylen = reader.read!ulong;
            dbg.writefln("keylen = %s", keylen);
            const(char)[] key = reader.readArray!char(keylen);
            dbg.writefln("key = %s", key);
            size_t valuelen = reader.read!ulong;
            dbg.writefln("valuelen = %s", valuelen);
            const(char)[] value = reader.readArray!char(valuelen);
            dbg.writefln("value = %s", value);
            
            dev.get.setParam(key, value, null);
            break;
        case 0b00000001:        // getParam
            size_t keylen = reader.read!ulong;
            dbg.writefln("keylen = %s", keylen);
            const(char)[] key = reader.readArray!char(keylen);
            dbg.writefln("key = %s", key);

            UniqueArray!char ret = dev.get.getParam(key, null);
            {
                ulong[1] len = [ret.length];
                writer(cast(ubyte[]) len[]);
            }
            writer(cast(ubyte[]) ret.array);
            break;
        case 0b00000010:        // query
            size_t qslen = reader.read!ulong;
            dbg.writefln("qslen = %s", qslen);
            const(char)[] qs = reader.readArray!char(qslen);
            dbg.writefln("qs = %s", qs);

            dev.get.query(cast(ubyte[]) qs, writer);
            break;
        default:
            dbg.writefln("msgtype = %s is not supported.", msgbuf[0]);
            break;
        }
    }


    void dispatch(scope const(char)[] target, scope const(ubyte)[] msgbuf, scope void delegate(scope const(ubyte)[]) writer)
    {
        if(target.length == 0) return;

        if(target == "@allctrls") {
            this.dispatchToAllCtrls(target, msgbuf, writer);
        } else if(target == "@server") {
            this.dispatchToServer(target, msgbuf, writer);
        } else if(target == "@alldevs") {
            foreach(string key, LocalRef!(shared(IDevice)) d; devs)
                this.dispatchToDevice(d, msgbuf, writer);
        } else if(target[0] == '/') {
            this.dispatchOtherRegex(target[1 .. $], msgbuf, writer);
        } else if(auto pdev = target in devs) {
            this.dispatchToDevice(*pdev, msgbuf, writer);
        } else if(auto pctrl = target in ctrls) {
            pctrl.processMessage(msgbuf, writer);
        } else {
            writefln("Invalid target '%s'", target);
        }
    }


  private:
    LocalRef!(shared(IDevice))[string] devs;
    IController[string] ctrls;
}


/// 問い合わせで待つ時間の上限[ms]（#15 Q3）
enum uint maxWaitMs = 10_000;

// 問い合わせは TCP スレッドからしか呼ばれない（接続は一度に一つ）ので，バッファは共有してよい．
// サーバは GC.disable() しているので，応答は GC で作らず，この固定のバッファに組み立てる．
private __gshared ErrRecord[ringSize] errBuf_;
// 先頭の長さ(8) + latest(8) flags(4) count(4) + 各件（固定 32 + 長さ 2 + 出どころ + 長さ 2 + メッセージ の最大）
private enum size_t recordSizeMax = 32 + 2 + sourceMax + 2 + messageMax;
private enum size_t respMax = 8 + 16 + ringSize * recordSizeMax;
static assert(respMax == 8 + 16 + ringSize * (32 + 2 + sourceMax + 2 + messageMax));  // ringSize，sourceMax，messageMax を変えたら respMax も追従する

private size_t recordMax(ref const ErrRecord r) { return 32 + 2 + r.source.length + 2 + r.message.length; }
private __gshared ubyte[respMax] respBuf_;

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
}
