module tcp_iface;

import core.thread;
import core.atomic;

import std.algorithm;
import std.socket;
import std.traits;
import std.experimental.allocator;
import std.stdio;
import std.typecons;
import std.complex;
import std.exception;
import std.sumtype;
import std.experimental.allocator.mallocator : Mallocator;

import utils;
import msgqueue;
import controller;
import dispatcher;
import errlog;


/// 接続の初めの挨拶（v3.1 の設計 §2.1）
immutable ubyte[8] helloMagic = cast(immutable(ubyte)[8]) "EZSDR\0\0\0";
enum uint protocolMajor = 1;    /// major が等しいクライアントだけを受ける
enum uint protocolMinor = 0;
enum string serverVersion = "Ez-SDR 3.1.0";


class RestartWithConfigData : Exception
{
    string configJSON;

    this(string json, string file = __FILE__, ulong line = cast(ulong)__LINE__, Throwable nextInChain = null) pure nothrow @nogc @safe
    {
        super(json, file, line, nextInChain);
        this.configJSON = json;
    }
}


class ProtocolError : Exception
{
    this(string msg, string file = __FILE__, ulong line = cast(ulong)__LINE__, Throwable nextInChain = null) pure nothrow @nogc @safe
    {
        super(msg, file, line, nextInChain);
    }
}


struct MessageBuilder
{
    enum ASYNC_ID = 0xFFFF_FFFF_FFFF_FFFF;

    UniqueArray!char _src;
    UniqueArray!char _dst;
    ulong id;
    UniqueArray!ubyte _payload;

    this(scope string src, scope string dst, ulong id, scope const(ubyte)[] msg = null)
    {
        _src = UniqueArray!char(src);
        _dst = UniqueArray!char(dst);
        this.id = id;

        if(msg !is null)
            _payload = UniqueArray!ubyte(msg);
    }

    const(char)[] src() const { return _src.array; }
    const(char)[] dst() const { return _dst.array; }
    const(ubyte)[] payload() const { return _payload.array; }


    void writeTo(scope void delegate(scope const(ubyte)[]) writer)
    {
        rawWriteValue!ulong(writer, this.src.length);
        writer((cast(ubyte*)this.src.ptr)[0 .. this.src.length]);

        rawWriteValue!ulong(writer, this.dst.length);
        writer((cast(ubyte*)this.dst.ptr)[0 .. this.dst.length]);

        rawWriteValue!ulong(writer, this.id);

        rawWriteValue!ulong(writer, this.payload.length);
        writer(this.payload);
    }


    static
    MessageBuilder readFrom(scope void delegate(scope ubyte[]) reader)
    {
        MessageBuilder ret;
        size_t srclen = rawReadValue!ulong(reader);
        ret._src = UniqueArray!char(srclen);
        reader(cast(ubyte[]) ret._src.array);

        size_t dstlen = rawReadValue!ulong(reader);
        ret._dst = UniqueArray!char(dstlen);
        reader(cast(ubyte[]) ret._dst.array);

        ret.id = rawReadValue!ulong(reader);

        size_t msglen = rawReadValue!ulong(reader);
        ret._payload = UniqueArray!ubyte(msglen);
        reader(ret._payload.array);

        return ret;
    }
    

    void put(scope const(ubyte)[] msg)
    {
        _payload.resize(_payload.length + msg.length);
        _payload.array[$ - msg.length .. $] = msg[];
    }

    
    MessageBuilder makeReply(string src = null, string dst = null) const
    {
        MessageBuilder ret;
        ret._src = src is null ? this._dst.dup : UniqueArray!char(src);
        ret._dst = dst is null ? this._src.dup : UniqueArray!char(dst);
        ret.id = this.id;
        return ret;
    }


    static
    MessageBuilder makeAsyncMessage(scope string src, scope string dst)
    {
        return MessageBuilder(src, dst, ASYNC_ID, null);
    }
}

unittest
{
    MessageBuilder builder = MessageBuilder("SRC", "DST", 3);
    assert(builder.src == "SRC");
    assert(builder.dst == "DST");
    assert(builder.id == 3);
    assert(builder.payload.length == 0);

    auto reply1 = builder.makeReply();
    assert(reply1.src == "DST");
    assert(reply1.dst == "SRC");
    assert(reply1.id == 3);

    auto reply2 = builder.makeReply("newSrc");
    assert(reply2.src == "newSrc");
    assert(reply2.dst == "SRC");
    assert(reply2.id == 3);

    auto reply3 = builder.makeReply(null, "newDst");
    assert(reply3.src == "DST");
    assert(reply3.dst == "newDst");
    assert(reply3.id == 3);
}

unittest
{
    MessageBuilder builder = MessageBuilder("src", "dst", 3);
    builder.put(cast(ubyte[])[1, 2, 3]);
    assert(builder.payload == cast(ubyte[])[1, 2, 3]);

    builder.put(cast(ubyte[])[4, 5, 6]);
    assert(builder.payload == cast(ubyte[])[1, 2, 3, 4, 5, 6]);

    ubyte[] msg;
    builder.writeTo((scope const(ubyte)[] arr){ msg ~= arr; });

    import utils;
    BinaryReader reader = BinaryReader(msg);
    assert(reader.tryDeserializeArray!char.enforceIsNotNull.get == "src");
    assert(reader.tryDeserializeArray!char.enforceIsNotNull.get == "dst");
    assert(reader.tryDeserialize!ulong.enforceIsNotNull.get == 3);
    assert(reader.tryDeserializeArray!ubyte.enforceIsNotNull.get == cast(ubyte[])[1, 2, 3, 4, 5, 6]);

    MessageBuilder parsed = MessageBuilder.readFrom((scope ubyte[] arr){
        assert(arr.length <= msg.length);
        arr[0 .. $] = msg[0 .. arr.length];
        msg = msg[arr.length .. $];
    });
    assert(parsed.src == "src");
    assert(parsed.dst == "dst");
    assert(parsed.id == 3);
    assert(parsed.payload == cast(ubyte[])[1, 2, 3, 4, 5, 6]);
}


/// 命令の枠（frameLen より後ろ）の上限（#25）．壊れた長さを理由付きで断るためで，メモリーを守るのは malloc の失敗の検査
enum ulong maxMsgLen = 1UL << 34;


/// 応答の送信が時間切れになったことを表す（rawWriteBuffer が投げる）
class SendTimeoutError : Exception
{
    /// 終了の合図が立っている間に，送れない時間が来たとき true
    bool shuttingDown;

    this(bool shuttingDown = false, string file = __FILE__, ulong line = cast(ulong)__LINE__) pure nothrow @nogc @safe
    {
        super(shuttingDown ? "Send aborted: server is shutting down" : "Send to the client timed out", file, line);
        this.shuttingDown = shuttingDown;
    }
}


/// 挨拶を読んで返事を書く．受けたら true．false のときは呼び出し側がすぐ閉じる
private bool greet(Socket client, Duration sendTimeout, ref shared bool stop, out bool stopOnDisconnect)
{
    void reply(uint result, scope const(char)[] text)
    {
        ubyte[256] buf = void;
        size_t pos;
        void put(scope const(void)[] b) { buf[pos .. pos + b.length] = cast(const(ubyte)[]) b; pos += b.length; }
        put(helloMagic[]);
        uint[4] head = [result, protocolMajor, protocolMinor, 0];
        put(head[]);
        ulong[1] len = [text.length];
        put(len[]);
        put(text);
        client.rawWriteBufferUntil(buf[0 .. pos], sendTimeout, stop);
    }

    void refuse(string reason)
    {
        writeln("[EzSDR] Refused a client: ", reason);
        reply(1, reason);
    }

    ubyte[8] magic;
    immutable n = client.rawReadBuffer(magic[]);
    // 何も届かないまま閉じた・時間切れ，または終了の合図：返事も記録も書かずに閉じる
    if(n == 0 || atomicLoad(stop)) return false;
    if(n != magic.length || magic != helloMagic) {
        // v3.0.x のクライアントの先頭は，u16 の長さ + "3.0.11"（+ "+err1"）．版の文字列を読み切ってから返事を書く
        // （読み残したまま閉じると，返事が RST で消える）
        enum plain = "\x06\x003.0.11", err1 = "\x0B\x003.0.11";
        if(n == magic.length && (magic[] == cast(const(ubyte)[]) plain || magic[] == cast(const(ubyte)[]) err1)) {
            if(magic[0] == 0x0B) {
                ubyte[5] rest;
                client.rawReadBuffer(rest[]);
            }
            writefln("[EzSDR] client sent legacy version string '%s'", magic[0] == 0x0B ? "3.0.11+err1" : "3.0.11");
        }
        refuse("This server (" ~ serverVersion ~ ") does not accept this client. Use the ezsdr.py of the same version as the server.");
        return false;
    }

    ubyte[16] rest;
    if(client.rawReadBuffer(rest[]) != rest.length) return false;
    auto reader = BinaryReader(rest[]);
    immutable major = reader.read!uint;
    reader.read!uint;       // minor は知らせるだけ
    immutable flags = reader.read!ulong;
    if(major != protocolMajor) {
        refuse("Protocol major version mismatch: " ~ serverVersion ~ " accepts only major 1");
        return false;
    }
    // bit0 ＝ stopOnDisconnect．知らない bit は断る
    if((flags & ~1UL) != 0) {
        refuse("Unsupported connection flags");
        return false;
    }
    stopOnDisconnect = (flags & 1) != 0;
    reply(0, serverVersion);
    return true;
}


/**
TCPを監視して，イベントの処理をします

retryInterval と sendTimeout は，テストで短くするための引数です．
*/
void eventIOLoop(C, Alloc)(
    ref shared bool stop_signal_called,
    ushort port,
    ref Alloc alloc,
    MessageDispatcher dispatcher,
    Duration retryInterval = 10.seconds,
    Duration sendTimeout = 60.seconds
)
{
    alias dbg = debugMsg!"eventIOLoop";
    alias console = consoleMsg!"eventIOLoop";
    dispatcher.stop = &stop_signal_called;

    size_t tryCount = 0;
    while(!atomicLoad(stop_signal_called) && tryCount < 10)
    {
        scope(exit)
            ++tryCount;

        if(tryCount > 0) {
            dbg.writefln("Retrying to start eventIOLoop... (attempt %s)", tryCount);
            Thread.sleep(retryInterval);
        }

        try {
            auto socket = new TcpSocket(AddressFamily.INET);
            scope(exit) {
                // socket.shutdown();
                socket.close();
                dbg.writefln("END eventIOLoop");
            }

            // 開き直すとき，直前の接続の TIME_WAIT で bind が失敗し続けないようにする（待ち受け中のポートへの二重 bind は防がれる）
            socket.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
            socket.bind(new InternetAddress("127.0.0.1", port));
            socket.listen(10);
            dbg.writefln("START EVENT LOOP");

            alias C = Complex!float;

            auto readSet = new SocketSet(1);

            console.write("Waiting for client connection...");
            Lconnect: while(!atomicLoad(stop_signal_called)) {
                try {
                    Disposer.instance.tryDisposeAll();

                    {
                        readSet.reset();
                        readSet.add(socket);

                        // ready == 0: timeout, ready == -1: error or interrupted
                        // ready > 0: number of ready sockets (should be 1 in this case)
                        int ready = Socket.select(readSet, null, null, 1.seconds);
                        if(ready == 0 || ready == -1) {
                            if(ready == -1)
                                dbg.writeln("\nInterrupted");

                            continue Lconnect;
                        }
                    }
                    console.writeln();

                    auto client = socket.accept();
                    scope(exit) client.close();
                    tryCount = 0;   // 「続けて 10 回」失敗したら終わる，の意味にする（#25）
                    client.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 1.seconds);
                    // 短い単位で送れない時間を合計し（rawWriteBufferUntil），終了の合図にも気づけるようにする
                    client.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, sendTimeout < 1.seconds ? sendTimeout : 1.seconds);
                    client.setKeepAlive(60, 10);
                    console.writeln("Checking client...");

                    try {
                        bool stopOnDisconnect;
                        if(!greet(client, sendTimeout, stop_signal_called, stopOnDisconnect))
                            continue Lconnect;
                        dispatcher.stopOnDisconnect = stopOnDisconnect;
                        dispatcher.peerFd = cast(int) client.handle;
                        // 後始末の間，切るクライアントのソケットは開けておかない
                        scope(exit) { client.close(); dispatcher.dropPending(); }

                        console.writeln("Client connected. Waiting for message...");

                        LnextMsg: while(!atomicLoad(stop_signal_called) && client.isAlive) {
                            {
                                readSet.reset();
                                readSet.add(client);
                                int ready = Socket.select(readSet, null, null, 1.seconds);
                                if(ready == 0) {
                                    // timeout
                                    continue LnextMsg;
                                } else if(ready == -1) {
                                    // error or interrupted
                                    console.writeln("\nClient socket error or interrupted");
                                    continue Lconnect;
                                    break;
                                }
                            }

                            auto frameLen = client.rawReadValue!ulong();
                            if(frameLen.isNull) {
                                // 接続が切れた可能性がある
                                console.writeln("Failed to read frame length. Client may have disconnected.");
                                continue Lconnect;
                            }
                            immutable msglen = frameLen.get;
                            dbg.writefln("msglen = %s", msglen);

                            if(msglen > maxMsgLen) {
                                // GC から確保しない（メモリー不足でも待ち受けを閉じないため）
                                errlog.reportf(errlog.ErrType.COMMAND_REJECTED, "@server", "Message too large: %llu bytes (limit %llu)", msglen, maxMsgLen);
                                continue Lconnect;
                            }

                            // GC の確保の失敗は OutOfMemoryError になり，その前に全スレッドを止める回収が走る．malloc なら null で分かる
                            ubyte[] msgbuf = cast(ubyte[])Mallocator.instance.allocate(msglen);
                            scope(exit) Mallocator.instance.deallocate(msgbuf);
                            if(msgbuf.length != msglen) {
                                errlog.reportf(errlog.ErrType.COMMAND_REJECTED, "@server", "Out of memory for a message of %llu bytes", msglen);
                                continue Lconnect;
                            }
                            if(client.rawReadBuffer(msgbuf) != msglen) throw new ProtocolError("Failed to read message buffer");

                            // 命令の失敗は応答になる．ここへ来るのは応答を書けなかったときで，理由を記録簿に残して切る
                            try {
                                dispatcher.dispatch(msgbuf, (scope const(ubyte)[] buf){ client.rawWriteBufferUntil(buf, sendTimeout, stop_signal_called); });
                            } catch(Exception ex) {
                                if(auto ste = cast(SendTimeoutError) ex) {
                                    if(ste.shuttingDown) errlog.report(errlog.ErrType.COMMAND_REJECTED, "@server", ste.msg);
                                    else errlog.reportf(errlog.ErrType.COMMAND_REJECTED, "@server", "Send to the client timed out (no progress for %lld s)", cast(long) sendTimeout.total!"seconds");
                                }
                                else
                                    errlog.report(errlog.ErrType.COMMAND_REJECTED, "@server", ex.msg);
                                throw ex;
                            }

                            if(dispatcher.peerGone) continue Lconnect;

                            console.writefln("waiting for next message...");
                        }
                    } catch(ProtocolError ex) {
                        console.writeln("Protocol error: ", ex.msg);
                        console.writeln("Disconnecting client...");
                        continue Lconnect;
                    }
                } catch(Exception ex) {
                    console.writeln(ex);
                }
            }

            console.flush();
        
        } catch(Throwable ex) {
            console.writeln(ex);
        }
    }
}

private
T enforceProtocol(alias pred, T)(T value, string msg, string file = __FILE__, ulong line = cast(ulong)__LINE__)
{
    import std.functional : unaryFun;

    if(!unaryFun!pred(value))
        throw new ProtocolError(msg, file, line);

    return value;
}


size_t rawReadBuffer(Socket sock, scope void[] buffer)
{
    auto origin = buffer;

    size_t tot = 0;
    while(buffer.length != 0) {
        immutable long size = sock.receive(buffer);
        if(size == Socket.ERROR || size <= 0)
            return tot;

        tot += size;
        buffer = buffer[size .. $];
    }

    // writefln!"rawReadBuffer: %(%X%)"(cast(ubyte[])origin);

    return tot;
}


size_t rawWriteBuffer(Socket sock, scope const(void)[] buffer)
{
    size_t tot = 0;
    while(buffer.length != 0) {
        immutable size = sock.send(buffer);
        if(size == Socket.ERROR && wouldHaveBlocked())
            throw new SendTimeoutError();   // SO_SNDTIMEO の時間切れ（1 バイトも進まなかった）
        enforce(size != Socket.ERROR, "Error on rawWriteBuffer");

        tot += size;

        if(size == 0)
            return tot;

        buffer = buffer[size .. $];
    }

    return tot; 
}


/// rawWriteBuffer の，進まない時間を自分で合計する版．ソケットの SNDTIMEO は短く（1 秒以下）しておく．
/// 進まない時間の合計が limit になるか，終了の合図が立っているときに 1 回でも進まなければ SendTimeoutError
size_t rawWriteBufferUntil(Socket sock, scope const(void)[] buffer, Duration limit, ref shared bool stop)
{
    import core.stdc.errno : errno, EINTR;
    size_t tot = 0;
    Duration idle;
    while(buffer.length != 0) {
        immutable t0 = MonoTime.currTime;
        immutable size = sock.send(buffer);
        // EINTR（シグナルで send が戻った）も，進まなかった時間として数える
        if(size == Socket.ERROR && (wouldHaveBlocked() || errno == EINTR)) {
            idle += MonoTime.currTime - t0;
            if(atomicLoad(stop)) throw new SendTimeoutError(true);
            if(idle >= limit) throw new SendTimeoutError();
            continue;
        }
        enforce(size != Socket.ERROR, "Error on rawWriteBuffer");
        idle = Duration.zero;

        tot += size;
        if(size == 0) return tot;
        buffer = buffer[size .. $];
    }
    return tot;
}


Nullable!T rawReadValue(T)(Socket sock)
if(!hasIndirections!T)
{
    T dst;
    size_t size = rawReadBuffer(sock, (cast(void*)&dst)[0 .. T.sizeof]);
    if(size != T.sizeof)
        return Nullable!T.init;
    else
        return nullable(dst);
}


bool rawReadArray(T)(Socket sock, scope T[] buf)
if(!hasIndirections!T)
{
    size_t size = rawReadBuffer(sock, cast(void[])buf);
    if(size != T.sizeof * buf.length)
        return false;
    else
        return true;
}


Nullable!string rawReadString(Socket sock, size_t len)
{
    char[] buf = new char[len];
    bool done = rawReadArray(sock, buf);
    if(done)
        return nullable(cast(string)buf);
    else
        return Nullable!string.init;
}


bool rawWriteValue(T)(Socket sock, T value)
if(!hasIndirections!T)
{
    immutable size = rawWriteBuffer(sock, (cast(void*)&value)[0 .. T.sizeof]);

    if(size != T.sizeof)
        return false;
    else
        return true;
}


bool rawWriteArray(T)(Socket sock, in T[] buf)
if(!hasIndirections!T)
{
    immutable size = rawWriteBuffer(sock, cast(void[])buf);

    if(size != T.sizeof * buf.length)
        return false;
    else
        return true;
}


// alias readCommandID = readEnum!CommandID;

private
Nullable!Enum readEnum(Enum)(Socket sock)
{
    auto value = rawReadValue!ubyte(sock);
    if(value.isNull)
        return typeof(return).init;
    else {
        switch(value.get) {
            import std.traits : EnumMembers;
            static foreach(m; EnumMembers!Enum)
                case m: return typeof(return)(m);
            
            default:
                return typeof(return).init;
        }
    }
}


private
void binaryDump(Socket sock, ref shared bool stop_signal_called)
{
    while(!stop_signal_called) {
        auto v = rawReadValue!ubyte(sock);
        if(!v.isNull)
            writef("%X", v.get);

        stdout.flush();
    }
}


private
void rawWriteValue(T)(scope void delegate(scope const(ubyte)[]) writer, T value)
{
    writer((cast(ubyte*)&value)[0 .. T.sizeof]);
}


private
T rawReadValue(T)(scope void delegate(scope ubyte[]) reader)
{
    T dst;
    reader((cast(ubyte*)&dst)[0 .. T.sizeof]);
    return dst;
}


version(unittest)
{
    import errlog;
    import core.time : MonoTime;
    import std.json : JSONValue;
    import multithread : LocalRef, localRef;
    import device : IStreamer, IDevice, IParamChannel;
    import std.array : replicate;
    import types : StreamerElementType;

    // 最後に受けた命令を覚えるコントローラ
    class ErrTestController : ControllerImpl!IControllerThread
    {
        ubyte[] copiedMessage;
        shared uint lastCmd;
        override void processMessage(uint cmd, scope const(ubyte)[] payload, scope void delegate(scope const(ubyte)[]) writer)
        {
            copiedMessage = payload.dup;
            atomicStore(lastCmd, cmd);
        }
        override void spawnDeviceThreads() {}
    }

    // processMessage が D の例外を投げるコントローラ
    class ThrowController : ControllerImpl!IControllerThread
    {
        override void processMessage(uint cmd, scope const(ubyte)[] payload, scope void delegate(scope const(ubyte)[]) writer) { throw new Exception("boom from controller"); }
        override void spawnDeviceThreads() {}
    }

    // processMessage が Error を投げるコントローラ（#25 U2）
    class ErrorController : ControllerImpl!IControllerThread
    {
        override void processMessage(uint cmd, scope const(ubyte)[] payload, scope void delegate(scope const(ubyte)[]) writer) { throw new Error("error from controller"); }
        override void spawnDeviceThreads() {}
    }

    // 命令を受けると 64 MiB の本体を書くコントローラ（#25 U3，U4）
    class BigWriteController : ControllerImpl!IControllerThread
    {
        enum size_t total = 64 << 20;
        override void processMessage(uint cmd, scope const(ubyte)[] payload, scope void delegate(scope const(ubyte)[]) writer)
        {
            ulong[1] len = total;
            writer(cast(ubyte[]) len[]);
            auto buf = new ubyte[1 << 20];
            foreach(i; 0 .. total / buf.length)
                writer(buf);
        }
        override void spawnDeviceThreads() {}
    }

    class ErrTestThread : ControllerThreadImpl!IStreamer
    {
        override void onInit() @nogc {}
        override void onRunTick() @nogc { Thread.yield(); }
        override void onStart() @nogc {}
        override void onFinish() @nogc {}
        override void onPause() @nogc {}
        override void onResume() @nogc {}
    }

    shared bool workGate;       // false の間，WorkController の mode 2 の作業は戻らない
    shared size_t workDone;

    // デバイススレッドを一本持つコントローラ．0x80 と NOWAIT が効く命令の本体の 1 バイト目で，作業の中でする事を選ぶ
    class WorkController : ControllerImpl!ErrTestThread
    {
        size_t numThreads = 1;
        override void processMessage(uint cmd, scope const(ubyte)[] payload, scope void delegate(scope const(ubyte)[]) writer)
        {
            immutable known = cmd == 0x80 || cmd == Cmd.START || cmd == Cmd.STOP || cmd == Cmd.TX_SET_SIGNAL || cmd == Cmd.RX_SET_ALIGN;
            if(!known || !this.roomForCommand()) return;
            this.threadList[0].invoke(function(ErrTestThread t, ubyte mode) @nogc {
                final switch(mode) {
                    case 0:     // 命令の記録と，非同期の種類
                        errlog.report(ErrType.DEVICE_ERROR, "work", "in the task");
                        errlog.report(ErrType.TX_UNDERFLOW, "work", "async kind");
                        break;
                    case 1:     // 環より多い記録
                        foreach(i; 0 .. ringSize + 10) errlog.reportf(ErrType.DEVICE_ERROR, "work", "record %d", cast(int) i);
                        break;
                    case 2:     // 戻らない作業．打ち切られたあとで記録する
                        errlog.report(ErrType.DEVICE_ERROR, "work", "before blocking");
                        while(!atomicLoad(workGate)) Thread.sleep(1.msecs);
                        errlog.report(ErrType.DEVICE_ERROR, "work", "after the timeout");
                        break;
                    case 3:     // 作業の間に，ほかのスレッドが記録する
                        static extern(C) void* other(void*) @nogc nothrow { errlog.report(ErrType.DEVICE_ERROR, "other", "from another thread"); return null; }
                        import core.sys.posix.pthread : pthread_create, pthread_join, pthread_t;
                        pthread_t th;
                        pthread_create(&th, null, &other, null);
                        pthread_join(th, null);
                        break;
                }
                atomicOp!"+="(workDone, 1);
            }, cast(ubyte) payload[0]);
        }
        override void spawnDeviceThreads()
        {
            foreach(i; 0 .. numThreads) {
                auto t = new ErrTestThread();
                this.registerThread(t);
                t.start(true);
            }
        }
    }

    struct TestRecord
    {
        ulong seq, cmdSeq;
        uint type, count;
        long devFirstNs;
        string source, message;
    }

    struct TestReply
    {
        uint cmd, status, flags;
        ulong cmdSeq, latest;
        TestRecord[] records;
        ubyte[] body_;

        bool has(string message) const { foreach(r; records) if(r.message == message) return true; return false; }
    }

    TestRecord[] readRecords(ref BinaryReader r, ulong n)
    {
        TestRecord[] dst;
        foreach(i; 0 .. n) {
            TestRecord rec;
            rec.seq = r.read!ulong;
            rec.type = r.read!uint;
            rec.count = r.read!uint;
            rec.cmdSeq = r.read!ulong;
            r.read!ulong; r.read!ulong;     // host の時刻
            rec.devFirstNs = r.read!long;
            r.read!long;
            rec.source = r.tryDeserializeArray!char.get.idup;
            rec.message = r.tryDeserializeArray!char.get.idup;
            dst ~= rec;
        }
        return dst;
    }

    ubyte[] bytesOf(T)(T[] v...) { return (cast(ubyte[]) v).dup; }
    ubyte[] str(string s) { return bytesOf!ulong(s.length) ~ cast(ubyte[]) s.dup; }

    // サーバを起動して，挨拶を済ませたクライアントを返す
    struct ErrTestServer
    {
        shared bool stop;
        Thread th;
        TcpSocket client;
        ErrTestController ctrl;
        WorkController work, work2;
        IController[string] extra;      // start の前に入れると，その名前で届く
        LocalRef!(shared(IDevice))[string] devs;
        Duration retryInterval = 10.seconds;
        Duration sendTimeout = 60.seconds;
        Duration commandLimit = 60.seconds;
        const(ubyte)[] describe;        // DESCRIBE の本体

        void startServer(ushort port)
        {
            // 本体と同じく GC を止める．GC の合図で receive が EINTR になると，サーバは接続を切る
            import core.memory : GC;
            GC.disable();
            ctrl = new ErrTestController();
            work = new WorkController();
            work.setup("WORK", null, null);
            work.spawnDeviceThreads();
            work2 = new WorkController();
            work2.setup("WORK2", null, null);
            work2.spawnDeviceThreads();
            th = new Thread({
                IController[string] cs = ["TEST": cast(IController) ctrl, "WORK": cast(IController) work, "WORK2": cast(IController) work2, "THROW": cast(IController) new ThrowController(),
                    "ERR": cast(IController) new ErrorController(), "BIG": cast(IController) new BigWriteController()];
                foreach(k, v; extra) cs[k] = v;
                auto dispatcher = new MessageDispatcher(devs, cs);
                dispatcher.commandLimit = commandLimit;
                dispatcher.describeBody = describe;
                eventIOLoop!(Complex!float)(stop, port, theAllocator, dispatcher, retryInterval, sendTimeout);
            }).start();
            Thread.sleep(500.msecs);
        }

        void start(ushort port)
        {
            startServer(port);
            connect(port);
        }

        // つなぐだけ（挨拶は送らない）．サーバが待ち受けを開き直している間は，最大 10 秒まで再試行する
        void open(ushort port)
        {
            client = new TcpSocket(AddressFamily.INET);
            immutable deadline = MonoTime.currTime + 10.seconds;
            while(true) {
                try { client.connect(new InternetAddress("127.0.0.1", port)); break; }
                catch(SocketOSException) {
                    assert(MonoTime.currTime < deadline, "could not connect");
                    client.close();
                    client = new TcpSocket(AddressFamily.INET);
                    Thread.sleep(20.msecs);
                }
            }
            client.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 5.seconds);
        }

        // 挨拶の返事：(結果, major, 文面)
        static struct Hello { bool got; uint result, major; string text; }

        Hello readHello()
        {
            ubyte[32] head;
            if(client.rawReadBuffer(head[]) != head.length) return Hello.init;
            assert(head[0 .. 8] == helloMagic);
            auto r = BinaryReader(head[8 .. $]);
            Hello h;
            h.got = true;
            h.result = r.read!uint;
            h.major = r.read!uint;
            r.read!uint; r.read!uint;
            auto text = new char[cast(size_t) r.read!ulong];
            assert(client.rawReadBuffer(text) == text.length);
            h.text = text.idup;
            return h;
        }

        void greetWith(uint major, ulong flags)
        {
            client.rawWriteBuffer(helloMagic[] ~ bytesOf!uint(major, 0) ~ bytesOf!ulong(flags));
        }

        void connect(ushort port, ulong flags = 0)
        {
            open(port);
            greetWith(protocolMajor, flags);
            immutable h = readHello();
            assert(h.got && h.result == 0 && h.major == 1 && h.text == serverVersion);
        }

        void stopAndJoin()
        {
            client.close();
            atomicStore(workGate, true);
            atomicStore(stop, true);
            th.join();
            work.killDeviceThreads(2.seconds);
            work2.killDeviceThreads(2.seconds);
            import core.memory : GC;
            GC.enable();
        }

        void send(uint cmd, string target, const(ubyte)[] payload = null, uint flags = 0)
        {
            auto f = bytesOf!uint(cmd, flags) ~ str(target) ~ payload;
            client.rawWriteBuffer(bytesOf!ulong(f.length) ~ f);
        }

        // 別のスレッドの GC の合図で receive が EINTR で戻っても，読み続ける
        void readAll(ubyte[] buf)
        {
            import core.stdc.errno : errno, EINTR;
            while(buf.length) {
                immutable n = client.receive(buf);
                if(n == Socket.ERROR && errno == EINTR) continue;
                assert(n > 0, "no reply");
                buf = buf[n .. $];
            }
        }

        TestReply recv()
        {
            ulong[1] n;
            readAll(cast(ubyte[]) n[]);
            auto buf = new ubyte[cast(size_t) n[0]];
            readAll(buf);
            auto r = BinaryReader(buf);
            TestReply p;
            p.cmd = r.read!uint;
            p.status = r.read!uint;
            p.flags = r.read!uint;
            r.read!uint;
            p.cmdSeq = r.read!ulong;
            p.latest = r.read!ulong;
            p.records = readRecords(r, r.read!ulong);
            immutable len = r.read!ulong;
            assert(r.length == len);
            p.body_ = r.buffer.dup;
            return p;
        }

        // WAIT を送り，(応答, Entry の並び) を返す
        static struct Entry { ulong cmdSeq; uint cmd, status, flags; string target; }

        Entry[] wait(out TestReply p)
        {
            p = call(Cmd.WAIT, "");
            return entries(p);
        }

        static Entry[] entries(TestReply p)
        {
            auto r = BinaryReader(p.body_);
            Entry[] dst;
            foreach(i; 0 .. r.read!ulong) {
                Entry e;
                e.cmdSeq = r.read!ulong;
                e.cmd = r.read!uint;
                e.status = r.read!uint;
                e.flags = r.read!uint;
                r.read!uint;
                e.target = r.tryDeserializeArray!char.get.idup;
                assert(r.read!ulong == 0);      // 本体は空
                dst ~= e;
            }
            assert(r.length == 0);
            return dst;
        }

        TestReply call(uint cmd, string target, const(ubyte)[] payload = null, uint flags = 0)
        {
            send(cmd, target, payload, flags);
            auto p = recv();
            assert(p.cmd == cmd);
            return p;
        }

        TestRecord[] log(ulong since = 0)
        {
            auto p = call(Cmd.LOG_READ, "", bytesOf!ulong(since));
            assert(p.status == 0);
            auto r = BinaryReader(p.body_);
            r.read!ulong; r.read!uint; r.read!uint;
            auto recs = readRecords(r, r.read!ulong);
            assert(r.length == 0);
            return recs;
        }
    }
}


unittest // 挨拶：受ける・断る．v3.0.x の版の文字列は，読み切って返事を書くので，返事が読める
{
    ErrTestServer srv;
    srv.startServer(8081);
    srv.open(8081);
    scope(exit) srv.stopAndJoin();

    ubyte[1] b;
    foreach(ver; ["3.0.11", "3.0.11+err1"]) {
        srv.client.close();
        srv.open(8081);
        srv.client.rawWriteBuffer(bytesOf!ushort(cast(ushort) ver.length) ~ cast(ubyte[]) ver.dup);
        immutable h = srv.readHello();
        assert(h.got && h.result == 1 && h.major == 1 && h.text.length > 0, ver);
        assert(srv.client.receive(b[]) == 0);    // サーバが閉じた
    }

    // major の違いと，知らない印は断る
    foreach(v; [[2UL, 0UL], [1UL, 2UL], [1UL, 3UL]]) {
        srv.client.close();
        srv.open(8081);
        srv.greetWith(cast(uint) v[0], v[1]);
        immutable h = srv.readHello();
        assert(h.got && h.result == 1);
        assert(srv.client.receive(b[]) == 0);
    }

    // 何も送らないクライアントには，返事を書かずに閉じる
    srv.client.close();
    srv.open(8081);
    assert(srv.client.receive(b[]) == 0);

    // 断ったあとも受け付ける
    srv.client.close();
    srv.connect(8081);
    assert(srv.call(0x80, "TEST", [1, 2, 3]).status == 0);
    assert(srv.ctrl.copiedMessage == [1, 2, 3] && atomicLoad(srv.ctrl.lastCmd) == 0x80);
}


unittest // 形の誤りは ERROR で，接続は切れない．cmdSeq は増える
{
    ErrTestServer srv;
    srv.start(8082);
    scope(exit) srv.stopAndJoin();
    errlog.resetForTest();

    ulong last;
    void error(TestReply p, string message)
    {
        assert(p.status == 1 && p.records.length == 1 && p.has(message), message);
        assert(p.records[0].cmdSeq == p.cmdSeq && p.cmdSeq > last && p.latest >= p.records[0].seq);
        assert(p.records[0].devFirstNs == long.min);
        last = p.cmdSeq;
    }

    error(srv.call(0x80, "NOSUCH"), "Invalid target: a controller name is required");
    error(srv.call(0x1E, "TEST"), "Invalid target: a device name is required");
    error(srv.call(Cmd.LOG_READ, "TEST", bytesOf!ulong(0)), "A server command takes no target");
    error(srv.call(Cmd.LOG_READ, "", [1, 2]), "LOG_READ: the payload must be u64 since");
    error(srv.call(0x05, "TEST"), "A server command takes no target");
    error(srv.call(0x05, "", [1]), "WAIT takes no payload");
    error(srv.call(0x06, ""), "Unknown command");
    error(srv.call(0x100, "TEST"), "Unknown command");
    error(srv.call(0x80, "TEST", null, 2), "Unsupported command flags");
    error(srv.call(0x80, "THROW"), "boom from controller");

    // 枠の頭が欠けている
    srv.client.rawWriteBuffer(bytesOf!ulong(3) ~ cast(ubyte[]) [1, 2, 3]);
    auto p = srv.recv();
    assert(p.cmd == 0);
    error(p, "Malformed command header");

    assert(srv.call(0x80, "TEST", [9]).status == 0);
    assert(srv.ctrl.copiedMessage == [9]);
    assert(srv.log().length >= 8);
}


unittest // 作業の中の記録は応答に載り，ほかのスレッドの記録と非同期の種類は載らない．記録が消えたら印
{
    ErrTestServer srv;
    srv.start(8083);
    scope(exit) srv.stopAndJoin();
    errlog.resetForTest();

    auto p = srv.call(0x80, "WORK", [0]);
    assert(p.status == 1 && p.flags == 0 && p.records.length == 1 && p.has("in the task"));
    auto recs = srv.log();
    assert(recs.length == 2 && recs[0].cmdSeq == p.cmdSeq && recs[1].message == "async kind" && recs[1].cmdSeq == 0);

    p = srv.call(0x80, "WORK", [3]);
    assert(p.status == 0 && p.records.length == 0);
    recs = srv.log(p.latest - 1);
    assert(recs.length == 1 && recs[0].source == "other" && recs[0].cmdSeq == 0);

    p = srv.call(0x80, "WORK", [1]);
    assert(p.status == 1 && p.flags == 1 && p.records.length == ringSize);
}


unittest // 塞がったスレッドは TIMEOUT（記録があっても）．あとで走った作業は，同じ cmdSeq で記録できる
{
    atomicStore(workGate, false);
    ErrTestServer srv;
    srv.commandLimit = 300.msecs;
    srv.start(8084);
    scope(exit) srv.stopAndJoin();
    errlog.resetForTest();
    immutable done = atomicLoad(workDone);

    immutable t0 = MonoTime.currTime;
    auto p = srv.call(0x80, "WORK", [2]);
    assert(MonoTime.currTime - t0 >= 300.msecs);
    assert(p.status == 2 && p.records.length == 1 && p.has("before blocking"));
    atomicStore(workGate, true);
    while(atomicLoad(workDone) == done) Thread.sleep(1.msecs);
    auto recs = srv.log();
    assert(recs.length == 2 && recs[1].message == "after the timeout" && recs[1].cmdSeq == p.cmdSeq);
}


unittest // 待ちの最中の終了の合図で TIMEOUT が返る
{
    atomicStore(workGate, false);
    ErrTestServer srv;
    srv.start(8085);
    scope(exit) srv.stopAndJoin();

    srv.send(0x80, "WORK", [2]);
    Thread.sleep(200.msecs);
    immutable t0 = MonoTime.currTime;
    atomicStore(srv.stop, true);
    assert(srv.recv().status == 2);
    assert(MonoTime.currTime - t0 < 3.seconds);
}


unittest // 終了したデバイススレッドのコントローラへの命令は，待たずに ERROR
{
    ErrTestServer srv;
    srv.start(8086);
    scope(exit) srv.stopAndJoin();

    srv.work.killDeviceThreads(2.seconds);
    immutable t0 = MonoTime.currTime;
    auto p = srv.call(0x80, "WORK", [0]);
    assert(p.status == 1 && p.has("A device thread of this controller has finished"));
    assert(MonoTime.currTime - t0 < 3.seconds);
}


unittest // batch：NOWAIT は ACCEPTED．コントローラの間は並行，中は積んだ順．WAIT の Entry と記録は cmdSeq で合う
{
    atomicStore(workGate, false);
    ErrTestServer srv;
    srv.start(8094);
    scope(exit) srv.stopAndJoin();
    errlog.resetForTest();
    immutable done = atomicLoad(workDone);

    TestReply p;
    assert(srv.wait(p).length == 0 && p.status == 0);
    // 積んだ作業が済むのを待つ
    void drain() { auto t = srv.work.threadList[0]; while(t.tasksDone != t.tasksPushed) Thread.sleep(1.msecs); }

    // WORK の作業を塞いだまま，WORK に二つ目，WORK2 に一つ積む
    TestReply accepted(string target, ubyte mode, uint cmd = Cmd.START)
    {
        auto a = srv.call(cmd, target, [mode], flagNoWait);
        assert(a.status == Status.ACCEPTED && a.records.length == 0 && a.body_.length == 0 && a.flags == 0);
        return a;
    }
    auto a = accepted("WORK", 2);
    auto b = accepted("WORK", 0, Cmd.STOP);
    auto c = accepted("WORK2", 0, Cmd.TX_SET_SIGNAL);
    auto d = accepted("WORK2", 3, Cmd.RX_SET_ALIGN);
    // 検査の断りはその場で ERROR になり，WAIT に出ない
    p = srv.call(Cmd.START, "THROW", null, flagNoWait);
    assert(p.status == 1 && p.has("boom from controller"));
    assert(srv.call(Cmd.START, "NOSUCH", null, flagNoWait).status == 1);
    // 並行：WORK が塞がっていても WORK2 は終わる．順：WORK の二つ目は，一つ目が済むまで走らない
    while(atomicLoad(workDone) - done < 2) Thread.sleep(1.msecs);
    Thread.sleep(50.msecs);
    assert(atomicLoad(workDone) - done == 2);

    srv.send(Cmd.WAIT, "");
    Thread.sleep(100.msecs);
    atomicStore(workGate, true);
    p = srv.recv();
    auto es = ErrTestServer.entries(p);
    assert(p.status == 1 && es.length == 4);
    assert(es[0] == ErrTestServer.Entry(a.cmdSeq, Cmd.START, 1, 0, "WORK"));
    assert(es[1] == ErrTestServer.Entry(b.cmdSeq, Cmd.STOP, 1, 0, "WORK"));
    assert(es[2] == ErrTestServer.Entry(c.cmdSeq, Cmd.TX_SET_SIGNAL, 1, 0, "WORK2"));
    assert(es[3] == ErrTestServer.Entry(d.cmdSeq, Cmd.RX_SET_ALIGN, 0, 0, "WORK2"));
    // 記録は命令ごとに，受け付けた順
    assert(p.records.length == 4);
    foreach(i, s; [a.cmdSeq, a.cmdSeq, b.cmdSeq, c.cmdSeq]) assert(p.records[i].cmdSeq == s);
    assert(p.records[0].message == "before blocking" && p.records[1].message == "after the timeout");
    assert(srv.wait(p).length == 0);
    auto recs = srv.log();
    ulong seqOf(ulong cmdSeq, string message) { foreach(x; recs) if(x.cmdSeq == cmdSeq && x.message == message) return x.seq; assert(0, message); }
    assert(seqOf(a.cmdSeq, "after the timeout") < seqOf(b.cmdSeq, "in the task"));
    assert(seqOf(c.cmdSeq, "in the task") < seqOf(a.cmdSeq, "after the timeout"));

    // WAIT を送らずに普通の命令を送っても，前の結果は次の WAIT で返る
    a = accepted("WORK", 3);
    p = srv.call(0x80, "WORK", [0]);
    assert(p.status == 1 && p.records.length == 1 && p.records[0].cmdSeq == p.cmdSeq);
    b = accepted("WORK", 0);
    es = srv.wait(p);
    assert(p.status == 1 && es.length == 2);
    assert(es[0] == ErrTestServer.Entry(a.cmdSeq, Cmd.START, 0, 0, "WORK"));
    assert(es[1] == ErrTestServer.Entry(b.cmdSeq, Cmd.START, 1, 0, "WORK"));
    assert(p.records.length == 1 && p.records[0].cmdSeq == b.cmdSeq && p.has("in the task"));

    // 効かない命令の NOWAIT は，普通の応答
    p = srv.call(0x80, "WORK", [0], flagNoWait);
    assert(p.status == 1 && p.has("in the task"));
    assert(srv.wait(p).length == 0);

    // 記録が環より多くても状態は正しく，消えた印が立つ
    a = accepted("WORK", 0);
    b = accepted("WORK", 1);
    es = srv.wait(p);
    assert(p.status == 1 && p.records.length == ringSize);
    assert(es[0].status == 1 && es[0].flags == 1 && es[1].status == 1 && es[1].flags == 1);

    // 閉じた接続の結果は次の接続の WAIT に出ず，記録は LOG_READ で読める
    errlog.resetForTest();
    a = accepted("WORK", 0);
    srv.client.close();
    srv.connect(8094);
    drain();
    assert(srv.wait(p).length == 0 && p.status == 0);
    bool found;
    foreach(x; srv.log()) if(x.cmdSeq == a.cmdSeq) found = true;
    assert(found);

    // 未報告は 1024 件まで
    // スレッドの作業の列は短いので，空くのを待ちながら積む
    foreach(i; 0 .. maxPending) { accepted("WORK", 3); drain(); }
    p = srv.call(Cmd.START, "WORK", [3], flagNoWait);
    assert(p.status == 1 && p.records.length == 1 && p.records[0].message[0 .. 17] == "Too many commands");
    assert(srv.wait(p).length == maxPending && p.status == 0);
}


unittest // batch：塞がったままなら WAIT は TIMEOUT で返し，一覧から外す
{
    atomicStore(workGate, false);
    ErrTestServer srv;
    srv.commandLimit = 300.msecs;
    srv.start(8095);
    scope(exit) srv.stopAndJoin();

    assert(srv.call(Cmd.START, "WORK", [2], flagNoWait).status == Status.ACCEPTED);
    assert(srv.call(Cmd.START, "WORK2", [3], flagNoWait).status == Status.ACCEPTED);
    TestReply p;
    auto es = srv.wait(p);
    assert(p.status == 2 && es.length == 2 && es[0].status == 2 && es[1].status == 0);
    assert(srv.wait(p).length == 0 && p.status == 0);
}


unittest // batch：列が満杯の NOWAIT は，その場で ERROR になり，未報告の一覧に入らない
{
    atomicStore(workGate, false);
    ErrTestServer srv;
    srv.start(8096);
    scope(exit) srv.stopAndJoin();
    errlog.resetForTest();

    size_t accepted;
    TestReply p;
    while((p = srv.call(Cmd.START, "WORK", [2], flagNoWait)).status == Status.ACCEPTED)
        assert(++accepted < maxPending);
    assert(accepted > 0 && p.status == Status.ERROR && p.records.length == 1 && p.has("task queue full; command dropped"));
    atomicStore(workGate, true);
    assert(srv.wait(p).length == accepted);
}


version(unittest) private extern(C) void ezsdrTestReportUnmarked(uint type, const(char)* source, const(char)* msg) @nogc nothrow;

unittest // CyclicTX と CyclicRX を実ソケットで：開始・停止・信号・受信．通知の読み切りの記録は STOP の応答に載らない
{
    import controller.cyclictx;
    import controller.cyclicrx;
    import device : ILoopTransmitter, IContinuousReceiver;
    import std.complex : Complex;
    alias C = Complex!float;
    class MiniTx : ILoopTransmitter!C
    {
        shared size_t cntSet, cntStart, cntStop;
        shared ulong startNs;
        string nameImpl() shared const @nogc { return "MiniTx"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return 2; }
        void setLoopTransmitSignal(scope const C[][] signal, scope const(ubyte)[] q) @nogc { atomicOp!"+="(cntSet, 1); }
        void startLoopTransmit(scope const(ubyte)[] q) @nogc
        {
            // 時刻つきは [u64 8][u32 タグ][u64 nsec]
            if(q.length == 20) atomicStore(startNs, *cast(const(ulong)*) &q[12]);
            atomicOp!"+="(cntStart, 1);
        }
        void stopLoopTransmit(scope const(ubyte)[] q) @nogc
        {
            ezsdrTestReportUnmarked(ErrType.DEVICE_ERROR, "MiniTx", "unexpected asynchronous transmit event");
            atomicOp!"+="(cntStop, 1);
        }
        void performLoopTransmit(scope const(ubyte)[] q) @nogc { Thread.sleep(1.msecs); }
    }

    class MiniRx : IContinuousReceiver!C
    {
        string nameImpl() shared const @nogc { return "MiniRx"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        void startContinuousReceive(scope const(ubyte)[] q) @nogc {}
        void stopContinuousReceive(scope const(ubyte)[] q) @nogc {}
        void singleReceive(scope C[][] bufs, scope const(ubyte)[] q, scope size_t[] rx) @nogc
        {
            bufs[0][] = C(1, 2);
            rx[0] = bufs[0].length;
            Thread.sleep(1.msecs);
        }
    }

    auto tx = new CyclicTXController!C();
    auto mini = new MiniTx;
    tx.setup("TXC", [cast(IStreamer) mini], null);
    tx.spawnDeviceThreads();
    scope(exit) tx.killDeviceThreads(2.seconds);
    auto rx = new CyclicRXController!C();
    rx.setup("RXC", [cast(IStreamer) new MiniRx, new MiniRx], null);
    rx.spawnDeviceThreads();
    scope(exit) rx.killDeviceThreads(2.seconds);

    ErrTestServer srv;
    srv.extra = ["TXC": cast(IController) tx, "RXC": cast(IController) rx];
    srv.start(8092);
    scope(exit) srv.stopAndJoin();
    errlog.resetForTest();

    auto sig = bytesOf!C(C(1, 1));
    // 2 チャネルに信号を 1 本
    auto p = srv.call(Cmd.TX_SET_SIGNAL, "TXC", bytesOf!ulong(1, 1) ~ sig);
    assert(p.status == 1 && p.has("TX_SET_SIGNAL: expected 2 signal(s) for 2 channel(s), got 1") && p.records[0].type == ErrType.TX_SIGNAL_REJECTED);
    // 信号が無いままの開始
    p = srv.call(Cmd.START, "TXC", bytesOf!ulong(0, 0));
    assert(p.status == 1 && p.has("no transmit signal has been set; not starting"));
    // 形の誤った開始は，どのデバイスにも届かない
    foreach(bad; [bytesOf!ulong(1), bytesOf!ulong(2, 0), bytesOf!ulong(0, 0, 0)])
        assert(srv.call(Cmd.START, "TXC", bad).status == 1);
    assert(atomicLoad(mini.cntSet) == 0 && atomicLoad(mini.cntStart) == 0);

    // OK は実行し終えた後：応答の時点で呼ばれている
    assert(srv.call(Cmd.TX_SET_SIGNAL, "TXC", bytesOf!ulong(2, 1) ~ sig ~ bytesOf!ulong(1) ~ sig).status == 0);
    assert(atomicLoad(mini.cntSet) == 1);
    assert(srv.call(Cmd.START, "TXC", bytesOf!ulong(1, 123)).status == 0);
    assert(atomicLoad(mini.cntStart) == 1 && atomicLoad(mini.startNs) == 123);
    p = srv.call(Cmd.STOP, "TXC");
    assert(p.status == 0 && p.records.length == 0 && p.body_ == bytesOf!ulong(1) ~ bytesOf!uint(1, 0));     // 動いていた → 止まった
    assert(atomicLoad(mini.cntStop) == 1);
    auto recs = srv.log(p.latest - 1);
    assert(recs.length == 1 && recs[0].source == "MiniTx" && recs[0].cmdSeq == 0);

    // 型ごとの範囲の命令を，CyclicTX は受けない
    p = srv.call(0x80, "TXC");
    assert(p.status == 1 && p.has("Unknown command 0x80"));

    // 受信：要求の cmdSeq と，結果の枠（2 ストリーマ，付属情報は 0）
    assert(srv.call(Cmd.RX_SET_ALIGN, "RXC", bytesOf!ulong(16)).status == 0);
    auto q = srv.call(Cmd.RX_REQUEST, "RXC", bytesOf!ulong(5));
    assert(q.status == 0);
    p = srv.call(Cmd.RX_FETCH, "RXC", bytesOf!ulong(1, 1));
    assert(p.status == 0);
    auto r = BinaryReader(p.body_);
    assert(r.read!ulong == 1);
    assert(r.read!ulong == 0 && r.read!ulong == q.cmdSeq && r.read!ulong == 2);    // status，requestCmdSeq，nStreamers
    foreach(i; 0 .. 2) {
        foreach(k; 0 .. 8) assert(r.read!ulong == 0);
        assert(r.read!ulong == 1 && r.read!ulong == 5);
        foreach(e; r.readArray!C(5)) assert(e == C(1, 2));
    }
    assert(r.length == 0);

    // 止まった受信で足りない結果は，要求を残して ERROR．開始のあとの取得で返る
    assert(srv.call(Cmd.STOP, "RXC").status == 0);
    q = srv.call(Cmd.RX_REQUEST, "RXC", bytesOf!ulong(5));
    assert(q.status == 0);
    p = srv.call(Cmd.RX_FETCH, "RXC", bytesOf!ulong(1, 1));
    assert(p.status == 1 && p.records.length == 1 && p.records[0].type == ErrType.COMMAND_REJECTED);
    assert(p.has("RX_FETCH: the receiver is stopped (1 request(s) waiting, 0 result(s) ready); start it and fetch again"));
    assert(p.body_ == bytesOf!ulong(0));
    auto started = srv.call(Cmd.START, "RXC", bytesOf!ulong(0, 0));
    assert(started.status == 0 && started.body_ == bytesOf!ulong(2) ~ bytesOf!uint(0, 1, 0, 0, 0, 1, 0, 0));   // 止まっていた → 始めた
    p = srv.call(Cmd.RX_FETCH, "RXC", bytesOf!ulong(1, 1));
    assert(p.status == 0);
    r = BinaryReader(p.body_);
    assert(r.read!ulong == 1 && r.read!ulong == 0 && r.read!ulong == q.cmdSeq && r.read!ulong == 2);
    foreach(k; 0 .. 2) assert(r.read!ulong == 0);       // flags と ticksPerSample，tickRate
    assert(r.read!ulong == started.cmdSeq);             // startSeq
    // 要求が無いときの取得は，結果 0 件の ERROR
    p = srv.call(Cmd.RX_FETCH, "RXC", bytesOf!ulong(1, 1));
    assert(p.status == 1 && p.body_ == bytesOf!ulong(0));

    // 受信結果の待ちは，サーバの終了の合図で打ち切る
    assert(srv.call(Cmd.START, "RXC", bytesOf!ulong(0, 0)).status == 0);
    assert(srv.call(Cmd.RX_REQUEST, "RXC", bytesOf!ulong(1_000_000)).status == 0);
    srv.send(Cmd.RX_FETCH, "RXC", bytesOf!ulong(1, 1));
    Thread.sleep(200.msecs);
    immutable t0 = MonoTime.currTime;
    atomicStore(srv.stop, true);
    assert(srv.recv().status == 2);
    assert(MonoTime.currTime - t0 < 3.seconds);
}


unittest // S6：stopOnDisconnect
{
    import controller.cyclictx;
    import controller.cyclicrx;
    import device : ILoopTransmitter, IContinuousReceiver;
    alias C = Complex!float;

    class NoClockDevice : IDevice {
        void construct() {}
        void destruct() {}
        void setup(string, JSONValue[string]) {}
        string nameImpl() shared const @nogc { return "DEV"; }
        IStreamer makeStreamer(string[] args) shared { return null; }
        void setParam(const(char)[] key, const(char)[] value, scope const(ubyte)[] optArgs) shared @nogc {}
        UniqueArray!char getParam(const(char)[] key, scope const(ubyte)[] optArgs) shared @nogc { return typeof(return).init; }
        void query(scope const(ubyte)[] optArgs, scope void delegate(scope const(ubyte)[]) writer) shared @nogc {}
    }

    class Tx : ILoopTransmitter!C
    {
        shared(NoClockDevice) dev;
        shared size_t cntStart, cntStop;
        shared bool holdStart, failStop;
        this() { dev = cast(shared) new NoClockDevice; }
        string nameImpl() shared const @nogc { return "Tx"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return dev; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        void setLoopTransmitSignal(scope const C[][] signal, scope const(ubyte)[] q) @nogc {}
        void startLoopTransmit(scope const(ubyte)[] q) @nogc
        {
            while(atomicLoad(holdStart)) Thread.sleep(1.msecs);
            atomicOp!"+="(cntStart, 1);
        }
        void stopLoopTransmit(scope const(ubyte)[] q) @nogc
        {
            atomicOp!"+="(cntStop, 1);
            if(atomicLoad(failStop)) errlog.report(ErrType.DEVICE_ERROR, "Tx", "stop failed");
        }
        void performLoopTransmit(scope const(ubyte)[] q) @nogc { Thread.sleep(1.msecs); }
    }

    class Rx : IContinuousReceiver!C
    {
        string nameImpl() shared const @nogc { return "Rx"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        void startContinuousReceive(scope const(ubyte)[] q) @nogc {}
        void stopContinuousReceive(scope const(ubyte)[] q) @nogc {}
        void singleReceive(scope C[][] bufs, scope const(ubyte)[] q, scope size_t[] rx) @nogc
        {
            rx[0] = bufs[0].length;
            Thread.sleep(1.msecs);
        }
    }

    auto tx = new CyclicTXController!C();
    auto mini = new Tx;
    tx.setup("TXC", [cast(IStreamer) mini], null);
    tx.spawnDeviceThreads();
    scope(exit) tx.killDeviceThreads(2.seconds);
    auto rx = new CyclicRXController!C();
    rx.setup("RXC", [cast(IStreamer) new Rx], null);
    rx.spawnDeviceThreads();
    scope(exit) rx.killDeviceThreads(2.seconds);

    // tx2 は塞ぐだけ，tx3 は 2 本目の停止を失敗させる
    auto tx2 = new CyclicTXController!C();
    auto mini2 = new Tx;
    tx2.setup("TX2", [cast(IStreamer) mini2], null);
    tx2.spawnDeviceThreads();
    scope(exit) tx2.killDeviceThreads(2.seconds);
    auto tx3 = new CyclicTXController!C();
    auto mini3 = new Tx, mini4 = new Tx;
    tx3.setup("TX3", [cast(IStreamer) mini3, mini4], null);
    tx3.spawnDeviceThreads();
    scope(exit) tx3.killDeviceThreads(2.seconds);

    enum ushort port = 8120;
    ErrTestServer srv;
    srv.devs["DEV"] = localRef(cast(shared(IDevice)) mini.dev);      // SYNC が引く
    srv.extra = ["TXC": cast(IController) tx, "RXC": cast(IController) rx, "TX2": cast(IController) tx2, "TX3": cast(IController) tx3];
    srv.commandLimit = 1.seconds;
    srv.startServer(port);
    srv.open(port);
    bool joined;
    scope(exit) if(!joined) { atomicStore(mini.holdStart, false); atomicStore(mini2.holdStart, false); srv.stopAndJoin(); }

    enum ulong SOD = 1;
    size_t stops() { return atomicLoad(mini.cntStop); }
    ulong records() { return errlog.testCount(ErrType.TX_STOPPED_ON_DISCONNECT, "TXC"); }
    void connect(ulong flags) { srv.client.close(); srv.connect(port, flags); }
    // サーバは接続を一つずつ扱うので，次の挨拶の返事が届いた時点で，切断の後始末は終わっている
    void reconnect() { connect(0); }
    void start(ulong timed = 0) { assert(srv.call(Cmd.START, "TXC", bytesOf!ulong(timed, 123)).status == 0); }
    void stopTx() { assert(srv.call(Cmd.STOP, "TXC").status == 0); }
    void signal() { assert(srv.call(Cmd.TX_SET_SIGNAL, "TXC", bytesOf!ulong(1, 1) ~ bytesOf!C(C(1, 1))).status == 0); }
    static void waitFor(scope bool delegate() cond)
    {
        immutable deadline = MonoTime.currTime + 10.seconds;
        while(!cond()) { assert(MonoTime.currTime < deadline); Thread.sleep(1.msecs); }
    }
    size_t n;
    void begin() { errlog.resetForTest(); n = stops(); }

    // 印つきで始めて閉じると停止が 1 回で記録が 1 件
    connect(SOD); signal(); begin(); start(); reconnect();
    assert(stops() == n + 1 && records() == 1);
    foreach(r; srv.log()) assert(r.cmdSeq == 0 || r.type != ErrType.TX_STOPPED_ON_DISCONNECT);

    // 印なしは止めない
    begin(); start(); reconnect();
    assert(stops() == n && records() == 0);
    // ほかの接続が始めて動いている送信は，何もしない START のあとに閉じても止めない
    connect(SOD); start(); reconnect();
    assert(stops() == n && records() == 0);
    // 始め直すと持ち主が移る
    connect(SOD); begin(); start(1); reconnect();
    assert(stops() == n + 2 && records() == 1);

    // 先に積んだ STOP で止まっていたら，何も送らず記録も出さない
    connect(SOD); begin(); start(); stopTx(); reconnect();
    assert(stops() == n + 1 && records() == 0);

    // STOP が失敗して「分からない」になった送信には，切断でもう一度停止を送る
    connect(SOD); begin(); start();
    atomicStore(mini.failStop, true);
    assert(srv.call(Cmd.STOP, "TXC").status == 1);
    atomicStore(mini.failStop, false);
    reconnect();
    assert(stops() == n + 2 && records() == 1 && tx.streamerState(0) == RunState.stopped);
    // 切断の停止が失敗したら，記録は出さず「分からない」で残る
    connect(SOD); begin(); start();
    atomicStore(mini.failStop, true);
    reconnect();
    assert(stops() == n + 1 && records() == 0 && tx.streamerState(0) == RunState.unknown);
    atomicStore(mini.failStop, false);
    stopTx();

    // SYNC が始めた送信も止める
    connect(SOD); begin();
    assert(srv.call(Cmd.SYNC, "", bytesOf!ulong(0, 1) ~ str("TXC") ~ bytesOf!ulong(0, 10_000_000)).status == 0);
    n = stops();        // SYNC の停止の段の分
    reconnect();
    assert(stops() == n + 1 && records() == 1);

    // 印付きの START を残して閉じると，完了を待ってから止める．後始末の間に来た次の接続は，終わってから受ける
    connect(SOD); begin();
    atomicStore(mini.holdStart, true);
    assert(srv.call(Cmd.START, "TXC", bytesOf!ulong(0, 0), flagNoWait).status == Status.ACCEPTED);
    auto opener = new Thread({ Thread.sleep(300.msecs); atomicStore(mini.holdStart, false); });
    auto t0 = MonoTime.currTime;
    opener.start();
    reconnect();
    assert(MonoTime.currTime - t0 >= 300.msecs);
    assert(stops() == n + 1 && records() == 1);
    opener.join();

    // TIMEOUT で返った START も同じ．後始末は全体で上限まで（上限のあとで開始が済んでも，積んだ停止で止まる）
    connect(SOD); begin();
    atomicStore(mini.holdStart, true);
    assert(srv.call(Cmd.START, "TXC", bytesOf!ulong(0, 0)).status == 2);
    t0 = MonoTime.currTime;
    reconnect();
    immutable took = MonoTime.currTime - t0;
    assert(took >= 900.msecs && took < 1900.msecs);
    assert(stops() == n);
    atomicStore(mini.holdStart, false);
    waitFor(() => stops() == n + 1 && records() == 1);

    // 塞がったスレッドで列が満杯でも，後始末用の空きに停止を積める
    connect(SOD); begin();
    atomicStore(mini.holdStart, true);
    size_t accepted;
    while(srv.call(Cmd.START, "TXC", bytesOf!ulong(0, 0), flagNoWait).status == Status.ACCEPTED)
        assert(++accepted < maxPending);
    reconnect();
    atomicStore(mini.holdStart, false);
    waitFor(() => stops() == n + 1 && records() == 1);

    // この接続が何も積んでいないコントローラは，塞がっていても停止を積まず，待たない
    connect(0);
    assert(srv.call(Cmd.TX_SET_SIGNAL, "TX2", bytesOf!ulong(1, 1) ~ bytesOf!C(C(1, 1))).status == 0);
    atomicStore(mini2.holdStart, true);
    assert(srv.call(Cmd.START, "TX2", bytesOf!ulong(0, 0), flagNoWait).status == Status.ACCEPTED);
    connect(SOD);
    stopTx();
    immutable pushed2 = tx2.threadList[0].tasksPushed;
    t0 = MonoTime.currTime;
    reconnect();
    assert(MonoTime.currTime - t0 < 500.msecs && tx2.threadList[0].tasksPushed == pushed2);
    atomicStore(mini2.holdStart, false);
    assert(srv.call(Cmd.STOP, "TX2").status == 0);

    // 始め直しの停止が失敗した NOWAIT の START を残して閉じると，後始末の停止が先で，切断の記録は出ない
    connect(0);
    assert(srv.call(Cmd.TX_SET_SIGNAL, "TX3", bytesOf!ulong(2, 1) ~ bytesOf!C(C(1, 1)) ~ bytesOf!ulong(1) ~ bytesOf!C(C(1, 1))).status == 0);
    assert(srv.call(Cmd.START, "TX3", bytesOf!ulong(0, 0)).status == 0);
    connect(SOD);
    errlog.resetForTest();
    atomicStore(mini4.failStop, true);
    assert(srv.call(Cmd.START, "TX3", bytesOf!ulong(1, 123), flagNoWait).status == Status.ACCEPTED);
    reconnect();
    atomicStore(mini4.failStop, false);
    assert(tx3.streamerState(0) == RunState.stopped && atomicLoad(mini3.cntStop) == 2);
    assert(errlog.testCount(ErrType.TX_STOPPED_ON_DISCONNECT, "TX3") == 0);
    assert(srv.call(Cmd.STOP, "TX3").status == 0);

    // 待ちの最中に閉じた相手が先に送ってあった命令は，読まずに後始末へ進む．閉じたソケットには書かない
    connect(0); begin();
    assert(srv.call(Cmd.RX_SET_ALIGN, "RXC", bytesOf!ulong(16)).status == 0);
    assert(srv.call(Cmd.RX_REQUEST, "RXC", bytesOf!ulong(1_000_000)).status == 0);
    srv.send(Cmd.RX_FETCH, "RXC", bytesOf!ulong(1, 1));
    srv.send(Cmd.START, "TXC", bytesOf!ulong(0, 0));
    immutable started = atomicLoad(mini.cntStart);
    Thread.sleep(200.msecs);
    reconnect();
    assert(atomicLoad(mini.cntStart) == started);
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, "@server") == 0);

    // 受信結果の待ちの最中に閉じると待ちが終わり（印が無くても），要求は残る．送信は印があれば止まる
    foreach(flags; [0UL, SOD]) {
        connect(flags); begin(); start();
        assert(srv.call(Cmd.RX_SET_ALIGN, "RXC", bytesOf!ulong(16)).status == 0);
        assert(srv.call(Cmd.RX_REQUEST, "RXC", bytesOf!ulong(1_000_000)).status == 0);
        srv.send(Cmd.RX_FETCH, "RXC", bytesOf!ulong(1, 1));
        Thread.sleep(200.msecs);
        t0 = MonoTime.currTime;
        reconnect();
        assert(MonoTime.currTime - t0 < 900.msecs);
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "RXC", "RX_FETCH: the client closed the connection") == 1);
        assert(stops() == n + flags);
        stopTx();
    }

    // 切断の後始末の待ちは，終了の合図で打ち切る
    connect(SOD);
    atomicStore(mini.holdStart, true);
    assert(srv.call(Cmd.START, "TXC", bytesOf!ulong(0, 0), flagNoWait).status == Status.ACCEPTED);
    srv.client.close();
    Thread.sleep(100.msecs);
    t0 = MonoTime.currTime;
    atomicStore(srv.stop, true);
    srv.th.join();
    assert(MonoTime.currTime - t0 < 700.msecs);
    atomicStore(mini.holdStart, false);
    srv.stopAndJoin();
    joined = true;
}


// 普通の命令が（つなぎ直した接続で）届くことを確かめる
version(unittest)
private void assertCommandArrives(ref ErrTestServer srv, ushort port)
{
    srv.client.close();
    srv.connect(port);
    assert(srv.call(0x80, "TEST", [cast(ubyte)7]).status == 0);
    assert(srv.ctrl.copiedMessage == [cast(ubyte)7]);
}


unittest // 上限を超える msglen は，本体を読まずに断って切る．待ち受けは開き直さない（#25 U1）
{
    ErrTestServer srv;
    srv.start(8087);
    scope(exit) srv.stopAndJoin();

    foreach(len; [maxMsgLen + 1, ulong.max]) {
        errlog.resetForTest();
        srv.client.rawWriteValue!ulong(len);
        ubyte[1] b;
        assert(srv.client.receive(b[]) == 0);    // サーバが接続を閉じた
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "@server", "Message too large") == 1);
        const t0 = MonoTime.currTime;
        srv.assertCommandArrives(8087);
        assert(MonoTime.currTime - t0 < 3.seconds);     // 休みに入っていない
    }
}


unittest // Error で待ち受けが開き直されても，接続を受け付けるたびに回数が戻るので，11 回目でも終わらない（#25 U2）
{
    ErrTestServer srv;
    srv.retryInterval = 10.msecs;
    srv.start(8088);
    scope(exit) srv.stopAndJoin();
    ubyte[1] b;

    foreach(i; 0 .. 11) {
        srv.send(0x80, "ERR");
        assert(srv.client.receive(b[]) == 0);    // Error で接続が切れた
        // 開き直した待ち受けが挨拶に応えること．サーバは待ち受けを閉じる前の短い間，接続を受けて RST を返すことがあるので，
        // 返事が届くまでを一つの試行とし，期限まで接続からやり直す
        immutable deadline = MonoTime.currTime + 10.seconds;
        while(true) {
            srv.client.close();
            bool ok;
            try {
                srv.open(8088);
                srv.greetWith(protocolMajor, 0);
                ok = srv.readHello().got;
            } catch(Exception) {}
            if(ok) break;
            assert(MonoTime.currTime < deadline, "the server did not answer after reopening");
            Thread.sleep(20.msecs);
        }
    }
    srv.assertCommandArrives(8088);
}


unittest // 送信の時間切れ（短くしてある）：読まないクライアントは切られ，記録が残る（#25 U3）
{
    ErrTestServer srv;
    srv.sendTimeout = 300.msecs;
    srv.start(8089);
    scope(exit) srv.stopAndJoin();

    errlog.resetForTest();
    srv.send(0x80, "BIG");
    // 読まずに待つ．サーバは 64 MiB を送りきれず，時間切れで切る
    foreach(i; 0 .. 100) {
        if(errlog.testCount(ErrType.COMMAND_REJECTED, "@server", "Send to the client timed out") == 1) break;
        Thread.sleep(100.msecs);
    }
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, "@server", "Send to the client timed out") == 1);
    // 切断された：読み出しは，EOF か，切断を示すエラー（受信の時間切れではない）で終わる
    ubyte[65536] b;
    size_t got;
    while(true) {
        immutable n = srv.client.receive(b[]);
        if(n == Socket.ERROR) assert(!wouldHaveBlocked());
        if(n <= 0) break;
        got += n;
    }
    assert(got < BigWriteController.total);
    srv.assertCommandArrives(8089);
}


unittest // 終了の合図が立つと，読まないクライアントへの送信は 1 単位で抜け，記録が残る（#22）
{
    ErrTestServer srv;       // sendTimeout は既定の 60 秒のまま
    srv.start(8091);
    scope(exit) srv.stopAndJoin();

    errlog.resetForTest();
    srv.send(0x80, "BIG");
    Thread.sleep(500.msecs);        // サーバが送信の途中で詰まるのを待つ
    atomicStore(srv.stop, true);
    immutable t0 = MonoTime.currTime;
    foreach(i; 0 .. 200) {
        if(errlog.testCount(ErrType.COMMAND_REJECTED, "@server", "Send aborted: server is shutting down") == 1) break;
        Thread.sleep(100.msecs);
    }
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, "@server", "Send aborted: server is shutting down") == 1);
    assert(MonoTime.currTime - t0 < 30.seconds);     // 60 秒の時間切れではない
}


unittest // 少しずつでも読んでいれば，合計が時間切れより長くなっても切られない（#25 U4）
{
    ErrTestServer srv;
    srv.sendTimeout = 2.seconds;
    srv.start(8090);
    scope(exit) srv.stopAndJoin();

    errlog.resetForTest();
    const t0 = MonoTime.currTime;
    srv.send(0x80, "BIG");
    auto b = new ubyte[1 << 20];
    size_t got;
    while(got < 56 + BigWriteController.total) {     // 枠の長さと頭（本体の長さを含む）で 56 バイト + 本体
        Thread.sleep(100.msecs);
        immutable n = srv.client.receive(b[]);     // 受信側の時間切れは 3 秒
        assert(n > 0);
        got += n;
    }
    assert(got == 56 + BigWriteController.total);
    assert(MonoTime.currTime - t0 > srv.sendTimeout);   // 転送全体は時間切れより長い．進みが無い時間だけが数えられる
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, "@server") == 0);
}


// ---- S2（開始・構成・時刻）の試験．偽のストリーマーで，実際のコントローラとディスパッチャを通す ----

version(unittest)
{
    import device : ILoopTransmitter, IGridRestartReceiver, IAlignedCaptureReceiver, IClockDevice, IZeroTimeIgnored,
                    IChannelRate, IKeepsSignal, TimeBase, GridStart, CaptureTime, IRxTiming;

    private alias S2C = Complex!float;

    private class S2Dev : IDevice, IClockDevice
    {
        void construct() {}
        void destruct() {}
        void setup(string, JSONValue[string]) {}
        string nameImpl() shared const @nogc { return "D"; }
        IStreamer makeStreamer(string[] args) shared { return null; }
        void setParam(const(char)[], const(char)[], scope const(ubyte)[]) shared @nogc {}
        UniqueArray!char getParam(const(char)[], scope const(ubyte)[]) shared @nogc { return typeof(return).init; }
        void query(scope const(ubyte)[], scope void delegate(scope const(ubyte)[])) shared @nogc {}
        TimeBase timeBase() shared @nogc { return TimeBase.pps; }
        bool timeNow(out long tick, out double tickRate) shared @nogc { tick = 1234; tickRate = 1e6; return true; }
        bool timeRange(out double minSec, out double maxSec) shared @nogc { minSec = maxSec = 1234e-6; return true; }
    }

    private class S2Tx : ILoopTransmitter!S2C, IChannelRate
    {
        shared size_t nStart, nStop, nSet;
        shared bool failStart, failStop, failSet, block;
        shared uint stopMsecs;      // 停止にかかる時間
        shared(IDevice) dev;
        this(shared(IDevice) d = null) { dev = d; }
        string nameImpl() shared const @nogc { return "S2Tx"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return dev; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        double channelRate(size_t) { return 2e6; }
        void setLoopTransmitSignal(scope const S2C[][], scope const(ubyte)[]) @nogc
        {
            atomicOp!"+="(nSet, 1);
            if(atomicLoad(failSet)) errlog.report(ErrType.TX_SIGNAL_REJECTED, "S2Tx", "set failed");
        }
        void startLoopTransmit(scope const(ubyte)[]) @nogc
        {
            atomicOp!"+="(nStart, 1);
            while(atomicLoad(block)) Thread.sleep(1.msecs);
            if(atomicLoad(failStart)) errlog.report(ErrType.DEVICE_ERROR, "S2Tx", "start failed");
        }
        void stopLoopTransmit(scope const(ubyte)[]) @nogc
        {
            atomicOp!"+="(nStop, 1);
            Thread.sleep(atomicLoad(stopMsecs).msecs);
            if(atomicLoad(failStop)) errlog.report(ErrType.DEVICE_ERROR, "S2Tx", "stop failed");
        }
        void performLoopTransmit(scope const(ubyte)[]) @nogc { Thread.sleep(1.msecs); }
    }

    private class S2TxReplay : S2Tx, IZeroTimeIgnored { this(shared(IDevice) d) { super(d); } }
    // 設定が失敗しても前の信号が残る
    private class S2TxKeeps : S2Tx, IKeepsSignal { bool hasValidSignal() @nogc { return true; } }

    private class S2NoTimeDev : S2Dev
    {
        override bool timeNow(out long tick, out double tickRate) shared @nogc { return false; }
        override bool timeRange(out double minSec, out double maxSec) shared @nogc { return false; }
    }

    // サンプルの値は (開始からの番号, 何回目の開始か)
    private class S2Rx : IGridRestartReceiver!S2C, IRxTiming
    {
        shared size_t nStart, nStop;
        shared bool flow = true, failStart, failStop;
        shared ulong limit = ulong.max;     // 1 回の開始で出すサンプル数の上限
        ulong idx, startNo;
        long timedAt;
        bool firstPending;
        ulong readAt;       // 直前の読みの先頭の番号（1 サンプル = 1 刻み）
        string nameImpl() shared const @nogc { return "S2Rx"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        void startContinuousReceive(scope const(ubyte)[] q) @nogc
        {
            atomicOp!"+="(nStart, 1);
            if(atomicLoad(failStart)) { errlog.report(ErrType.DEVICE_ERROR, "S2Rx", "start failed"); return; }
            idx = 0;
            ++startNo;
            firstPending = q.length == 20;
            timedAt = firstPending ? *cast(const(long)*) (q.ptr + 12) : 0;
        }
        void stopContinuousReceive(scope const(ubyte)[]) @nogc
        {
            atomicOp!"+="(nStop, 1);
            if(atomicLoad(failStop)) errlog.report(ErrType.DEVICE_ERROR, "S2Rx", "stop failed");
        }
        void singleReceive(scope S2C[][] bufs, scope const(ubyte)[], scope size_t[] rx) @nogc
        {
            Thread.sleep(200.usecs);
            immutable lim = atomicLoad(limit);
            size_t n = !atomicLoad(flow) || idx >= lim ? 0 : (bufs[0].length < 4 ? bufs[0].length : 4);
            if(n > lim - idx) n = cast(size_t) (lim - idx);
            foreach(j; 0 .. n) bufs[0][j] = S2C(idx + j, startNo);
            readAt = idx;
            idx += n;
            rx[] = n;
        }
        bool lastRxTick(double, out long tick) @nogc { tick = timedAt + cast(long) readAt; return true; }
        bool takeLate() @nogc { return false; }
        bool stopForRegrid() @nogc { return true; }
        bool gridPeriod(size_t alignSize, out double tickRate, out long stepTicks) @nogc { tickRate = 1e6; stepTicks = alignSize; return true; }
        bool takeFirstSample(out GridStart info) @nogc
        {
            if(!firstPending) return false;
            firstPending = false;
            info.reservedTick = info.actualTick = timedAt;
            info.hasActual = true;
            return true;
        }
        ulong nextGridIndex(size_t, double) @nogc { return 0; }
        bool restartOnGrid(size_t, ulong) @nogc { return true; }
    }

    // 1 回おきに失敗する，装置に録る受信器
    private class S2Capture : IAlignedCaptureReceiver!S2C
    {
        size_t n;
        string nameImpl() shared const @nogc { return "S2Capture"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        void startContinuousReceive(scope const(ubyte)[]) @nogc {}
        void stopContinuousReceive(scope const(ubyte)[]) @nogc {}
        void singleReceive(scope S2C[][], scope const(ubyte)[], scope size_t[]) @nogc { assert(0); }
        size_t maxCaptureSamples() @nogc { return 100; }
        bool alignedCapture(scope S2C[][] buffers, size_t, out CaptureTime) @nogc
        {
            if(++n % 2 == 0) { errlog.report(ErrType.RX_ERROR, "S2Capture", "capture failed"); return false; }
            buffers[0][] = S2C(7, 7);
            return true;
        }
    }

    private struct S2Part { ulong tickRate, startSeq, startTick; S2C[] samples; }
    private struct S2Result { ulong status, requestCmdSeq; S2Part[] parts; }

    private S2Result[] s2Results(const(ubyte)[] bytes)
    {
        auto r = BinaryReader(bytes);
        S2Result[] dst;
        foreach(_; 0 .. r.read!ulong) {
            S2Result res;
            res.status = r.read!ulong;
            res.requestCmdSeq = r.read!ulong;
            foreach(__; 0 .. r.read!ulong) {
                ulong[8] w;     // flags と tps，tickRate，startSeq，startTick，firstTick，originTick，droppedTotal，nGaps
                foreach(ref e; w) e = r.read!ulong;
                S2Part part = S2Part(w[1], w[2], w[3]);
                foreach(___; 0 .. w[7] * 3) r.read!ulong;
                immutable nch = r.read!ulong;
                foreach(___; 0 .. nch) {
                    immutable n = cast(size_t) r.read!ulong;
                    part.samples ~= r.readArray!S2C(n);
                }
                res.parts ~= part;
            }
            dst ~= res;
        }
        assert(r.length == 0);
        return dst;
    }

    // START の本体は {wasRunning, action, timeUse, 予備}，STOP は {wasRunning, state} の並び
    private uint[] s2Words(const(ubyte)[] bytes, size_t perStreamer)
    {
        auto r = BinaryReader(bytes);
        immutable n = r.read!ulong;
        uint[] dst;
        foreach(_; 0 .. n * perStreamer) dst ~= r.read!uint;
        assert(r.length == 0);
        return dst;
    }

    // すべてが一つの開始の連続したサンプル
    private void s2Continuous(S2C[] e, size_t len, ulong startNo, ulong first = ulong.max)
    {
        assert(e.length == len);
        if(first != ulong.max) assert(e[0].re == first);
        foreach(i, x; e) assert(x.re == e[0].re + i && x.im == startNo);
    }
}


unittest // S2：送信の開始・停止の意味と応答
{
    import controller.cyclictx;
    import core.atomic;

    auto dev = cast(shared(IDevice)) new S2Dev;
    auto a = new S2Tx(dev), b = new S2Tx(dev), plain = new S2Tx, replay = new S2TxReplay(dev);
    auto tx = new CyclicTXController!S2C();
    auto tx2 = new CyclicTXController!S2C();
    auto txp = new CyclicTXController!S2C();
    auto txr = new CyclicTXController!S2C();
    tx.setup("TX", [cast(IStreamer) a], null);
    auto c = new S2Tx(dev);
    tx2.setup("TX2", [cast(IStreamer) c, b], null);
    txp.setup("TXP", [cast(IStreamer) plain], null);
    txr.setup("TXR", [cast(IStreamer) replay], null);
    auto keeps = new S2TxKeeps;
    auto txk = new CyclicTXController!S2C();
    txk.setup("TXK", [cast(IStreamer) keeps], null);
    foreach(x; [tx, tx2, txp, txr, txk]) x.spawnDeviceThreads();
    scope(exit) foreach(x; [tx, tx2, txp, txr, txk]) x.killDeviceThreads(2.seconds);

    ErrTestServer srv;
    srv.extra = ["TX": cast(IController) tx, "TX2": cast(IController) tx2, "TXP": cast(IController) txp, "TXR": cast(IController) txr,
                 "TXK": cast(IController) txk];
    srv.start(8097);
    scope(exit) srv.stopAndJoin();
    errlog.resetForTest();

    auto sig = bytesOf!S2C(S2C(1, 1));
    auto one = bytesOf!ulong(1, 1) ~ sig;
    auto two = bytesOf!ulong(2, 1) ~ sig ~ bytesOf!ulong(1) ~ sig;
    auto now = bytesOf!ulong(0, 0);
    auto at = bytesOf!ulong(1, 5);
    TestReply start(string t, const(ubyte)[] p = null) { return srv.call(Cmd.START, t, p is null ? now : p); }
    uint[] startWords(TestReply p) { return s2Words(p.body_, 4); }
    TestReply stopIt(string t) { return srv.call(Cmd.STOP, t); }

    foreach(t; ["TX", "TXP", "TXR"]) assert(srv.call(Cmd.TX_SET_SIGNAL, t, one).status == 0);

    // 止まっている → 始めた．動いている所への時刻なしは何もしない
    auto p = start("TX");
    assert(p.status == 0 && startWords(p) == [0, 1, 0, 0]);
    p = start("TX");
    assert(p.status == 0 && startWords(p) == [1, 0, 0, 0]);
    assert(atomicLoad(a.nStart) == 1 && atomicLoad(a.nStop) == 0);
    // 時刻つきは停止 1 回と開始 1 回
    p = start("TX", at);
    assert(p.status == 0 && startWords(p) == [1, 2, 1, 0]);
    assert(atomicLoad(a.nStart) == 2 && atomicLoad(a.nStop) == 1);

    // 停止の失敗 → 分からない．もう一度の STOP は装置に届く
    atomicStore(a.failStop, true);
    p = stopIt("TX");
    assert(p.status == 1 && s2Words(p.body_, 2) == [1, 2]);
    // 分からない状態への時刻つきの開始は，停止を送り直す．また失敗したら開始しない
    p = start("TX", at);
    assert(p.status == 1 && startWords(p) == [2, 3, 0, 0]);
    assert(atomicLoad(a.nStart) == 2 && atomicLoad(a.nStop) == 4);     // STOP，送り直し，後始末の停止
    atomicStore(a.failStop, false);
    p = stopIt("TX");
    assert(p.status == 0 && s2Words(p.body_, 2) == [2, 0] && atomicLoad(a.nStop) == 5);
    assert(s2Words(stopIt("TX").body_, 2) == [0, 0] && atomicLoad(a.nStop) == 5);
    // 分からない状態への時刻なしの開始は，止まっているとみなして始める．時刻つきは送り直してから始める
    foreach(timed; [false, true]) {
        start("TX");
        atomicStore(a.failStop, true);
        stopIt("TX");
        atomicStore(a.failStop, false);
        immutable stops = atomicLoad(a.nStop);
        p = start("TX", timed ? at : now);
        assert(p.status == 0 && startWords(p) == (timed ? [2, 2, 1, 0] : [2, 1, 0, 0]));
        assert(atomicLoad(a.nStop) == stops + (timed ? 1 : 0));
        stopIt("TX");
    }

    // 開始の失敗は「動いている」にしない
    atomicStore(a.failStart, true);
    immutable stops = atomicLoad(a.nStop);
    p = start("TX");
    assert(p.status == 1 && startWords(p) == [0, 3, 0, 0] && atomicLoad(a.nStop) == stops + 1);
    atomicStore(a.failStart, false);
    p = start("TX");
    assert(p.status == 0 && startWords(p) == [0, 1, 0, 0]);
    stopIt("TX");

    // 最後の信号の設定が失敗したら，開始しない
    atomicStore(a.failSet, true);
    assert(srv.call(Cmd.TX_SET_SIGNAL, "TX", one).status == 1);
    p = start("TX");
    assert(p.status == 1 && p.has("no transmit signal has been set; not starting") && startWords(p) == [0, 3, 0, 0]);
    atomicStore(a.failSet, false);
    assert(srv.call(Cmd.TX_SET_SIGNAL, "TX", one).status == 0);
    assert(start("TX").status == 0);

    // timeUse：時刻の無い装置と，Replay への時刻 0 は 3
    assert(startWords(start("TXP", at)) == [0, 1, 3, 0]);
    assert(startWords(start("TXR", bytesOf!ulong(1, 0))) == [0, 1, 3, 0]);
    assert(startWords(start("TXR", at)) == [1, 2, 1, 0]);

    // 前の信号を残す装置は，設定が失敗しても開始できる
    assert(srv.call(Cmd.TX_SET_SIGNAL, "TXK", one).status == 0);
    atomicStore(keeps.failSet, true);
    assert(srv.call(Cmd.TX_SET_SIGNAL, "TXK", one).status == 1);
    assert(start("TXK").status == 0);

    // 2 スレッドで片方の始め直しの停止が失敗すると，全スレッドが止まって ERROR
    assert(srv.call(Cmd.TX_SET_SIGNAL, "TX2", two).status == 0);
    foreach(noWait; [false, true]) {
        assert(start("TX2").status == 0);
        atomicStore(b.failStop, true);
        immutable cStops = atomicLoad(c.nStop);
        if(noWait) {
            auto q = srv.call(Cmd.START, "TX2", at, flagNoWait);
            assert(q.status == Status.ACCEPTED);
            p = srv.call(Cmd.WAIT, "");
            assert(p.status == 1);
            auto r = BinaryReader(p.body_);
            assert(r.read!ulong == 1 && r.read!ulong == q.cmdSeq && r.read!uint == Cmd.START && r.read!uint == 1);
            r.read!uint; r.read!uint;
            assert(cast(string) r.readArray!char(cast(size_t) r.read!ulong) == "TX2");
            assert(r.read!ulong == r.length && s2Words(r.buffer, 4) == [1, 3, 0, 0, 1, 3, 0, 0]);
        } else {
            p = start("TX2", at);
            assert(p.status == 1 && startWords(p) == [1, 3, 0, 0, 1, 3, 0, 0]);
        }
        assert(atomicLoad(c.nStop) == cStops + 2);      // 始め直しと，後始末
        atomicStore(b.failStop, false);
        p = stopIt("TX2");
        assert(s2Words(p.body_, 2) == [0, 0, 2, 0]);
    }

    // NOWAIT の始め直しの後始末は，後の NOWAIT の STOP・START より先に積む（後の START で始めたものは止めない）
    assert(start("TX2").status == 0);
    atomicStore(b.failStop, true);
    atomicStore(c.stopMsecs, 200);
    assert(srv.call(Cmd.START, "TX2", at, flagNoWait).status == Status.ACCEPTED);
    assert(srv.call(Cmd.STOP, "TX2", null, flagNoWait).status == Status.ACCEPTED);
    atomicStore(b.failStop, false);
    atomicStore(c.stopMsecs, 0);
    assert(srv.call(Cmd.START, "TX2", now, flagNoWait).status == Status.ACCEPTED);
    srv.call(Cmd.WAIT, "");
    p = start("TX2");
    assert(p.status == 0 && startWords(p) == [1, 0, 0, 0, 1, 0, 0, 0]);
    stopIt("TX2");
}


unittest // S2：受信の要求と開始の順，止まっている間の取得，Part の startSeq・startTick
{
    import controller.cyclicrx;
    import core.atomic;

    auto a = new S2Rx, b0 = new S2Rx, b1 = new S2Rx;
    auto rx = new CyclicRXController!S2C();
    auto rx2 = new CyclicRXController!S2C();
    auto cap = new CyclicRXController!S2C();
    rx.setup("RX", [cast(IStreamer) a], ["alignSize": JSONValue(10)]);
    rx2.setup("RX2", [cast(IStreamer) b0, b1], ["alignSize": JSONValue(10)]);
    cap.setup("CAP", [cast(IStreamer) new S2Capture], null);
    foreach(x; [rx, rx2, cap]) x.spawnDeviceThreads();
    scope(exit) foreach(x; [rx, rx2, cap]) x.killDeviceThreads(2.seconds);

    ErrTestServer srv;
    srv.extra = ["RX": cast(IController) rx, "RX2": cast(IController) rx2, "CAP": cast(IController) cap];
    srv.start(8098);
    scope(exit) srv.stopAndJoin();
    errlog.resetForTest();

    TestReply start(const(ubyte)[] p = null) { return srv.call(Cmd.START, "RX", p is null ? bytesOf!ulong(0, 0) : p); }
    auto at = bytesOf!ulong(1, 5000);
    TestReply stopIt() { return srv.call(Cmd.STOP, "RX"); }
    TestReply req(ulong n, string t = "RX") { auto p = srv.call(Cmd.RX_REQUEST, t, bytesOf!ulong(n)); assert(p.status == 0); return p; }
    TestReply fetch(string t = "RX") { return srv.call(Cmd.RX_FETCH, t, bytesOf!ulong(1, 1)); }
    S2Result one(string t = "RX") { auto p = fetch(t); assert(p.status == 0, p.records.length ? p.records[0].message : ""); auto r = s2Results(p.body_); assert(r.length == 1); return r[0]; }
    void align_(ulong n) { assert(srv.call(Cmd.RX_SET_ALIGN, "RX", bytesOf!ulong(n)).status == 0); }
    void pause_() { Thread.sleep(100.msecs); }

    // 動いている受信への要求は開始を待たずに録られ，あとの時刻つきの開始で消えない
    auto q = req(30);
    pause_();
    auto s = start(at);
    assert(s.status == 0 && s2Words(s.body_, 4) == [1, 2, 3, 0]);      // 装置が無いので timeUse 3
    assert(atomicLoad(a.nStart) == 2 && atomicLoad(a.nStop) == 1);
    auto r = one();
    assert(r.requestCmdSeq == q.cmdSeq && r.parts[0].startSeq == 0 && r.parts[0].startTick == 0);
    s2Continuous(r.parts[0].samples, 30, 1);

    // 時刻つきの開始のあとの要求は，その開始の枠から録られる
    req(20);
    r = one();
    assert(r.parts[0].startSeq == s.cmdSeq && r.parts[0].startTick == 5000 && r.parts[0].tickRate != 0);
    s2Continuous(r.parts[0].samples, 20, 2);

    // 始め直しをまたいだ要求は，後の開始のサンプルだけ
    atomicStore(a.limit, 15);
    start(at);
    req(30);
    pause_();
    s = start(at);
    atomicStore(a.limit, ulong.max);
    r = one();
    assert(r.parts[0].startSeq == s.cmdSeq);
    s2Continuous(r.parts[0].samples, 30, 4, 0);

    // 止めて録りかけになった要求は，時刻なしの開始でも頭から録り直す
    atomicStore(a.limit, 15);
    start(at);
    req(30);
    pause_();
    assert(s2Words(stopIt().body_, 2) == [1, 0]);
    s = start();
    atomicStore(a.limit, ulong.max);
    r = one();
    assert(r.parts[0].startSeq == s.cmdSeq && r.parts[0].startTick == 0);
    s2Continuous(r.parts[0].samples, 30, 6, 0);

    // できている結果が足りていれば，止まっていても OK
    req(10);
    pause_();
    stopIt();
    s2Continuous(one().parts[0].samples, 10, 6);

    // 止まっている間に積んだ要求は，開始の後の最初の枠から．alignSize が違っても捨て読みは入らない
    align_(7);
    req(14);
    align_(10);
    auto f = fetch();
    assert(f.status == 1 && f.body_ == bytesOf!ulong(0));
    start();
    s2Continuous(one().parts[0].samples, 14, 7, 0);

    // 時刻つきの開始の後に alignSize を変えた要求は，新しい格子の次の点から
    atomicStore(a.flow, false);
    start(at);
    pause_();
    align_(7);
    req(14);
    atomicStore(a.flow, true);
    r = one();
    assert(r.parts[0].samples[0].re > 0 && r.parts[0].samples[0].re % 7 == 0);
    align_(10);

    // 待っている最中に止まった取得は ERROR で，要求が残る
    atomicStore(a.flow, false);
    pause_();
    req(10);
    assert(srv.call(Cmd.STOP, "RX", null, flagNoWait).status == Status.ACCEPTED);
    f = fetch();
    assert(f.status == 1 && f.body_ == bytesOf!ulong(0));
    assert(f.has("RX_FETCH: the receiver is stopped (1 request(s) waiting, 0 result(s) ready); start it and fetch again"));
    assert(srv.call(Cmd.WAIT, "").status == 0);
    atomicStore(a.flow, true);

    // 開始の失敗は ERROR で action 3．受信は止まっている扱いのまま，次の開始で始まる
    atomicStore(a.failStart, true);
    s = start();
    assert(s.status == 1 && s2Words(s.body_, 4) == [0, 3, 0, 0]);
    assert(fetch().status == 1);
    atomicStore(a.failStart, false);
    assert(s2Words(start().body_, 4) == [0, 1, 0, 0]);
    one();

    // 停止の失敗
    atomicStore(a.failStop, true);
    auto t = stopIt();
    assert(t.status == 1 && s2Words(t.body_, 2) == [1, 2]);
    atomicStore(a.failStop, false);
    t = stopIt();
    assert(t.status == 0 && s2Words(t.body_, 2) == [2, 0]);

    // 2 スレッド：録り終えていた Part は録り直さない．Part ごとに startSeq が違う
    atomicStore(b1.flow, false);
    q = req(10, "RX2");
    pause_();
    s = srv.call(Cmd.START, "RX2", at);
    assert(s.status == 0);
    atomicStore(b1.flow, true);
    r = one("RX2");
    assert(r.requestCmdSeq == q.cmdSeq);
    assert(r.parts[0].startSeq == 0 && r.parts[1].startSeq == s.cmdSeq);
    assert(r.parts[0].startTick == 0 && r.parts[1].startTick == 5000);
    s2Continuous(r.parts[0].samples, 10, 1);
    s2Continuous(r.parts[1].samples, 10, 2, 0);

    // 失敗の結果を含む取得は ERROR で，正しい結果も本体に入る
    auto q1 = req(8, "CAP"), q2 = req(8, "CAP");
    pause_();
    f = srv.call(Cmd.RX_FETCH, "CAP", bytesOf!ulong(2, 2));
    assert(f.status == 1);
    auto both = s2Results(f.body_);
    assert(both.length == 2);
    assert(both[0].status == 0 && both[0].requestCmdSeq == q1.cmdSeq && both[0].parts[0].samples.length == 8);
    assert(both[1].status == 1 && both[1].requestCmdSeq == q2.cmdSeq && both[1].parts[0].samples.length == 0);
}


unittest // S2：1 スレッドの受信の開始の失敗と，完了キューの空きを待つ要求
{
    import controller.cyclicrx;
    import core.atomic;

    auto a = new S2Rx, b = new S2Rx, c = new S2Rx;
    auto rx = new CyclicRXController!S2C();
    auto one = new CyclicRXController!S2C();
    rx.setup("RX", [cast(IStreamer) a, b], ["alignSize": JSONValue(10), "singleThread": JSONValue(true)]);
    one.setup("ONE", [cast(IStreamer) c], ["alignSize": JSONValue(1)]);
    foreach(x; [rx, one]) x.spawnDeviceThreads();
    scope(exit) foreach(x; [rx, one]) x.killDeviceThreads(2.seconds);

    ErrTestServer srv;
    srv.extra = ["RX": cast(IController) rx, "ONE": cast(IController) one];
    srv.start(8100);
    scope(exit) srv.stopAndJoin();
    errlog.resetForTest();
    auto now = bytesOf!ulong(0, 0), at = bytesOf!ulong(1, 5000);
    // サーバと同じく GC を止める（回収の信号がサーバの recv を打ち切る）
    import core.memory : GC;
    GC.disable();
    scope(exit) GC.enable();

    // 片方の開始が失敗したら，もう片方も止める．次の開始は両方を始める
    assert(srv.call(Cmd.STOP, "RX").status == 0);
    atomicStore(b.failStart, true);
    immutable stops = atomicLoad(a.nStop);
    auto p = srv.call(Cmd.START, "RX", at);
    assert(p.status == 1 && s2Words(p.body_, 4) == [0, 3, 0, 0, 0, 3, 0, 0]);
    assert(atomicLoad(a.nStop) == stops + 1);
    atomicStore(b.failStart, false);
    p = srv.call(Cmd.START, "RX", now);
    assert(p.status == 0 && s2Words(p.body_, 4) == [0, 1, 0, 0, 0, 1, 0, 0]);

    // 完了キュー（1024 件）の空きを待つ録り終えた要求は，始め直しで録り直さない
    foreach(i; 0 .. 1025) assert(srv.call(Cmd.RX_REQUEST, "ONE", bytesOf!ulong(1)).status == 0);
    Thread.sleep(1.seconds);
    assert(srv.call(Cmd.START, "ONE", at).status == 0);
    Thread.sleep(100.msecs);
    S2Result[] all;
    while(all.length < 1025) {
        p = srv.call(Cmd.RX_FETCH, "ONE", bytesOf!ulong(1, 1025 - all.length));
        assert(p.status == 0);
        all ~= s2Results(p.body_);
    }
    assert(all[$ - 1].parts[0].startSeq == 0 && all[$ - 1].parts[0].samples[0].im == 1);

    // 空きを待つ録り終えた要求は，停止した受信でも，空きができれば結果になる
    foreach(i; 0 .. 1025) assert(srv.call(Cmd.RX_REQUEST, "ONE", bytesOf!ulong(1)).status == 0);
    Thread.sleep(1.seconds);
    assert(srv.call(Cmd.STOP, "ONE").status == 0);
    for(size_t got = 0; got < 1025; ) {
        p = srv.call(Cmd.RX_FETCH, "ONE", bytesOf!ulong(1, 1025 - got));
        assert(p.status == 0);
        got += s2Results(p.body_).length;
    }
}


unittest // S2：打ち切った NOWAIT の START を，後の命令で待ち直さない
{
    import controller.cyclictx;
    import core.atomic;

    auto a = new S2Tx;
    auto tx = new CyclicTXController!S2C();
    tx.setup("TX", [cast(IStreamer) a], null);
    tx.spawnDeviceThreads();
    scope(exit) tx.killDeviceThreads(2.seconds);

    ErrTestServer srv;
    srv.extra = ["TX": cast(IController) tx];
    srv.commandLimit = 500.msecs;
    srv.start(8101);
    scope(exit) srv.stopAndJoin();
    scope(exit) atomicStore(a.block, false);        // stopAndJoin より先に外す
    errlog.resetForTest();

    auto sig = bytesOf!ulong(1, 1) ~ bytesOf!S2C(S2C(1, 1));
    assert(srv.call(Cmd.TX_SET_SIGNAL, "TX", sig).status == 0);
    atomicStore(a.block, true);
    assert(srv.call(Cmd.START, "TX", bytesOf!ulong(1, 5), flagNoWait).status == Status.ACCEPTED);
    immutable t0 = MonoTime.currTime;
    foreach(i; 0 .. 4) assert(srv.call(Cmd.TX_SET_SIGNAL, "TX", sig, flagNoWait).status == Status.ACCEPTED);
    auto p = srv.call(Cmd.WAIT, "");
    assert(p.status == Status.TIMEOUT);
    assert(MonoTime.currTime - t0 < 2000.msecs);     // 上限 1 回分（後の命令と WAIT の分を含めても 2 回）
    // 打ち切った START の本体は空
    auto r = BinaryReader(p.body_);
    assert(r.read!ulong == 5);
    r.read!ulong;
    assert(r.read!uint == Cmd.START && r.read!uint == Status.TIMEOUT);
    r.read!uint; r.read!uint;
    r.readArray!char(cast(size_t) r.read!ulong);
    assert(r.read!ulong == 0);
}


unittest // S2：DESCRIBE の形と DEV_TIME_GET
{
    import controller.cyclictx;
    import controller.cyclicrx;
    import std.json : parseJSON, JSONType;

    LocalRef!(shared(IDevice))[string] devs;
    devs["D"] = localRef(cast(shared(IDevice)) new S2Dev);
    devs["N"] = localRef(cast(shared(IDevice)) new S2NoTimeDev);
    auto tx = new CyclicTXController!S2C();
    tx.setup("TX", [cast(IStreamer) new S2Tx], null);
    auto rx = new CyclicRXController!S2C();
    rx.setup("RX", [cast(IStreamer) new S2Rx], ["alignSize": JSONValue(10)]);
    IController[string] ctrls = ["TX": cast(IController) tx, "RX": cast(IController) rx];

    ErrTestServer srv;
    srv.extra = ctrls;
    srv.devs = devs;
    srv.describe = makeDescribeBody([parseJSON(`{"name": "D", "type": "MultiUSRP"}`)],
        [parseJSON(`{"name": "TX", "type": "CyclicTX"}`), parseJSON(`{"name": "RX", "type": "CyclicRX"}`)], devs, ctrls);
    // app.d と同じ順：本体を作ってから，デバイススレッドを起こす
    tx.spawnDeviceThreads();
    rx.spawnDeviceThreads();
    scope(exit) { tx.killDeviceThreads(2.seconds); rx.killDeviceThreads(2.seconds); }
    srv.start(8099);
    scope(exit) srv.stopAndJoin();

    auto p = srv.call(Cmd.DESCRIBE, "");
    assert(p.status == 0);
    auto j = parseJSON(cast(string) p.body_.idup);
    assert(j["server"].str == serverVersion);
    assert(j["devices"][0]["name"].str == "D" && j["devices"][0]["type"].str == "MultiUSRP" && j["devices"][0]["timeBase"].integer == 1);
    auto t = j["controllers"][0], r = j["controllers"][1];
    assert(t["name"].str == "TX" && t["type"].str == "CyclicTX" && t["direction"].str == "tx" && t["sampleType"].str == "ComplexFloat32");
    assert(r["streamers"].array.length == 1);
    assert(t["streamers"][0]["name"].str == "S2Tx" && t["streamers"][0]["channels"][0]["rate"].get!double == 2e6);
    assert(t["streamers"][0]["channels"][0]["params"].array.length == 0);
    assert(t["commands"][0]["code"].integer == 32 && t["commands"][0]["name"].str == "START" && t["commands"][0]["nowait"].type == JSONType.true_);
    assert(r["direction"].str == "rx" && r["alignSize"].integer == 10);
    assert(r["streamers"][0]["channels"][0]["rate"].type == JSONType.null_);       // レートを持たないストリーマー
    assert(r["commands"].array.length == 7 && r["commands"][5]["name"].str == "RX_FETCH" && r["commands"][5]["nowait"].type == JSONType.false_);
    assert(t["commands"][2]["code"].integer == 0x22 && t["commands"][2]["name"].str == "SET_PARAM" && t["commands"][2]["nowait"].type == JSONType.false_);
    assert(r["commands"][3]["code"].integer == 0x23 && r["commands"][3]["name"].str == "GET_PARAM");

    p = srv.call(Cmd.DEV_TIME_GET, "D");
    assert(p.status == 0 && p.body_ == bytesOf!uint(1, 1) ~ bytesOf!long(1234) ~ bytesOf!double(1e6));
    assert(srv.call(Cmd.DEV_TIME_GET, "D", bytesOf!ulong(0)).status == 1);
    // 読めない時刻は，刻みもレートも 0
    p = srv.call(Cmd.DEV_TIME_GET, "N");
    assert(p.status == 0 && p.body_ == bytesOf!uint(1, 0) ~ bytesOf!ulong(0, 0));
}


version(unittest)
{
    // 呼ばれた（チャネル，キー，値）を覚える．値は整数に丸めて返す．チャネル 1 は hasMask で引けなくできる
    private mixin template FakeParams()
    {
        shared size_t nSet, nGet, lastChannel = size_t.max;
        shared bool lastFreq, unresolved, fail;
        double[2] freqs = [100, 101], gains = [10, 11];
        bool hasParams(size_t ch) @nogc { return ch < numChannel && !(unresolved && ch == 1); }
        bool setChannelParam(size_t ch, bool freq, double value, out double actual) @nogc
        {
            atomicStore(lastChannel, ch);
            atomicStore(lastFreq, freq);
            if(atomicLoad(fail)) { errlog.report(ErrType.DEVICE_EXCEPTION, "fake", "setParam failed"); return false; }
            atomicOp!"+="(nSet, 1);
            (freq ? freqs : gains)[ch] = cast(long) value;
            actual = (freq ? freqs : gains)[ch];
            return true;
        }
        bool getChannelParam(size_t ch, bool freq, out double value) @nogc
        {
            atomicStore(lastChannel, ch);
            atomicOp!"+="(nGet, 1);
            value = (freq ? freqs : gains)[ch];
            return true;
        }
    }

    private class S3Tx : S2Tx, IParamChannel
    {
        mixin FakeParams;
        size_t chans;
        this(size_t n) { super(null); chans = n; }
        override size_t numChannelImpl() shared const @nogc { return chans; }
    }

    private class S3Rx : S2Rx, IParamChannel
    {
        mixin FakeParams;
    }
}


unittest // S3：SET_PARAM・GET_PARAM
{
    import controller.cyclictx;
    import controller.cyclicrx;

    auto a = new S3Tx(2), b = new S3Tx(1);
    auto plain = new S2Tx;
    auto rxs = new S3Rx;
    auto tx = new CyclicTXController!S2C();
    tx.setup("TX", [cast(IStreamer) a, b, plain], null);
    auto rx = new CyclicRXController!S2C();
    rx.setup("RX", [cast(IStreamer) rxs], ["alignSize": JSONValue(10)]);
    tx.spawnDeviceThreads();
    rx.spawnDeviceThreads();
    scope(exit) { tx.killDeviceThreads(2.seconds); rx.killDeviceThreads(2.seconds); }

    ErrTestServer srv;
    srv.extra = ["TX": cast(IController) tx, "RX": cast(IController) rx];
    srv.commandLimit = 500.msecs;
    srv.start(8101);
    scope(exit) { atomicStore(a.block, false); srv.stopAndJoin(); }
    errlog.resetForTest();

    static double f64(const(ubyte)[] b) { assert(b.length == 8); return *cast(const(double)*) b.ptr; }
    auto set(string t, ulong ch, string key, double v) { return srv.call(Cmd.SET_PARAM, t, bytesOf!ulong(ch) ~ str(key) ~ bytesOf!double(v)); }
    auto get(string t, ulong ch, string key) { return srv.call(Cmd.GET_PARAM, t, bytesOf!ulong(ch) ~ str(key)); }

    // 通しのチャネル番号は（ストリーマー，中の番号）になる．応答は装置から読んだ値
    auto p = set("TX", 1, "freq", 2.5);
    assert(p.status == 0 && f64(p.body_) == 2 && a.lastChannel == 1 && a.lastFreq && b.nSet == 0);
    p = set("TX", 2, "gain", 7);
    assert(p.status == 0 && f64(p.body_) == 7 && b.lastChannel == 0 && !b.lastFreq && a.nSet == 1);
    p = get("TX", 2, "gain");
    assert(p.status == 0 && f64(p.body_) == 7);
    p = get("TX", 0, "freq");
    assert(p.status == 0 && f64(p.body_) == 100 && a.lastChannel == 0);
    p = set("RX", 0, "freq", 5);
    assert(p.status == 0 && f64(p.body_) == 5 && rxs.nSet == 1);

    // 断るものは ERROR で本体が無く，何も呼ばない
    bool rejected(T)(T r, string message) { return r.status == 1 && r.body_.length == 0 && r.has(message); }
    immutable calls = a.nSet + b.nSet + a.nGet + b.nGet;
    assert(rejected(set("TX", 4, "freq", 1), "SET_PARAM: channel 4 is out of range"));
    assert(rejected(get("TX", ulong.max, "freq"), "GET_PARAM: channel 18446744073709551615 is out of range"));
    assert(rejected(set("TX", 0, "tx-freq", 1), `SET_PARAM: unknown key 'tx-freq' ("freq" or "gain")`));
    assert(rejected(set("TX", 0, "freq", double.nan), "SET_PARAM: the value must be a finite number"));
    assert(rejected(set("TX", 3, "freq", 1), "SET_PARAM: channel 3 has no settable parameters"));
    atomicStore(a.unresolved, true);
    assert(rejected(get("TX", 1, "gain"), "GET_PARAM: channel 1 has no settable parameters"));
    auto params = describeStreamers([cast(IStreamer) a, plain]);
    assert(params[0]["channels"][0]["params"].array.length == 2 && params[0]["channels"][1]["params"].array.length == 0);
    assert(params[1]["channels"][0]["params"].array.length == 0);
    atomicStore(a.unresolved, false);
    foreach(bad; [null, bytesOf!ulong(0), bytesOf!ulong(0) ~ str("freq"), bytesOf!ulong(0) ~ str("freq") ~ new ubyte[9]])
        assert(srv.call(Cmd.SET_PARAM, "TX", bad).status == 1);
    assert(srv.call(Cmd.GET_PARAM, "TX", bytesOf!ulong(0) ~ str("freq") ~ new ubyte[8]).status == 1);
    assert(a.nSet + b.nSet + a.nGet + b.nGet == calls);

    // 装置の失敗は記録つきの ERROR
    atomicStore(a.fail, true);
    assert(rejected(set("TX", 0, "freq", 1), "setParam failed"));
    atomicStore(a.fail, false);

    // 積んだ作業が済むまで待つ．待ち切れなければ TIMEOUT で，あとでも実行しない
    assert(srv.call(Cmd.TX_SET_SIGNAL, "TX", bytesOf!ulong(4) ~ (bytesOf!ulong(1) ~ bytesOf!S2C(S2C(1, 1))).replicate(4)).status == 0);
    atomicStore(a.block, true);
    srv.send(Cmd.START, "TX", bytesOf!ulong(0, 0), flagNoWait);
    assert(srv.recv().status == 3);
    immutable before = a.nSet;
    p = set("TX", 0, "freq", 9);
    assert(p.status == 2 && p.body_.length == 0 && a.nSet == before);
    atomicStore(a.block, false);
    p = set("TX", 0, "freq", 9);
    assert(p.status == 0 && a.nSet == before + 1);

    // 塞がった時刻つきの NOWAIT の START があっても，待ちは上限 1 回分
    atomicStore(a.block, true);
    srv.send(Cmd.START, "TX", bytesOf!ulong(1, 5), flagNoWait);
    assert(srv.recv().status == 3);
    immutable t0 = MonoTime.currTime;
    assert(set("TX", 0, "freq", 9).status == 2);
    assert(MonoTime.currTime - t0 < 900.msecs);

    // 長いキーは，記録には先頭だけを入れて断る
    atomicStore(a.block, false);
    p = set("TX", 0, "x".replicate(1000), 1);
    assert(p.status == 1 && p.records.length == 1);
}


// ---- S4（SYNC・TIME_SYNC）の試験．偽の装置と偽のストリーマーで，実際のコントローラとディスパッチャを通す ----

version(unittest)
{
    import device : ezsdrTestLatestTimeRearm;
    import controller.cyclictx : CyclicTXController;
    import controller.cyclicrx : CyclicRXController;

    private shared uint s4Seq;      // 停止・時刻合わせ・開始の順を確かめる通し番号

    // 時刻を持たない装置（HackRF の役）
    private class S4Plain : IDevice
    {
        string name_;
        shared uint nSet;
        this(string name) { name_ = name; }
        void construct() {}
        void destruct() {}
        void setup(string, JSONValue[string]) {}
        string nameImpl() shared const @nogc { return name_; }
        IStreamer makeStreamer(string[] args) shared { return null; }
        void setParam(const(char)[], const(char)[], scope const(ubyte)[]) shared @nogc { atomicOp!"+="(nSet, 1); }
        UniqueArray!char getParam(const(char)[], scope const(ubyte)[]) shared @nogc { return typeof(return).init; }
        void query(scope const(ubyte)[], scope void delegate(scope const(ubyte)[])) shared @nogc {}
    }

    private class S4Dev : S4Plain, IClockDevice
    {
        TimeBase base;
        double[2] times = [100, 100];   // マザーボードごとの今の時刻 [s]
        double[2] after = [0.5, 0.5];   // 時刻合わせのあと
        size_t mboards = 1;
        bool blade;                     // 原点の無い間は読めない
        bool decided;                   // bladeRF の原点がある
        bool failSync, failRead;
        uint syncSeq;
        shared(bool)* stopOnSync;       // 時刻合わせの間に立てる終了の合図

        this(string name, TimeBase b) { super(name); base = b; }

        override void setParam(const(char)[] key, const(char)[], scope const(ubyte)[]) shared @nogc
        {
            auto t = cast() this;
            atomicOp!"+="(t.nSet, 1);
            if(key == "set_time_unknown_pps_to_zero") {
                if(t.stopOnSync !is null) atomicStore(*t.stopOnSync, true);
                t.syncSeq = atomicOp!"+="(s4Seq, 1);
                if(!t.failSync) { t.times = t.after; t.decided = false; }
            } else if(t.failSync)
                errlog.report(ErrType.DEVICE_EXCEPTION, t.name_, "no PPS");
        }
        TimeBase timeBase() shared @nogc { return (cast() this).base; }
        bool timeNow(out long tick, out double tickRate) shared @nogc { tickRate = 1e6; tick = cast(long) ((cast() this).times[0] * 1e6); return true; }
        bool timeRange(out double minSec, out double maxSec) shared @nogc
        {
            auto t = cast() this;
            if(t.failRead) { errlog.report(ErrType.DEVICE_EXCEPTION, t.name_, "cannot read"); return false; }
            if(t.blade && !t.decided) return false;
            minSec = maxSec = t.times[0];
            foreach(x; t.times[1 .. t.mboards]) {
                if(x < minSec) minSec = x;
                if(x > maxSec) maxSec = x;
            }
            return true;
        }
    }

    private class S4Tx : S2Tx
    {
        long at = long.min;     // 最後の開始で受け取った時刻．時刻なしは long.min
        uint startSeq, stopSeq;
        shared uint startMsecs;
        shared bool die;            // 開始の中でデバイススレッドを終わらせる
        shared(bool)* stopOnStart;  // 開始の中で立てる終了の合図
        this(shared(IDevice) d) { super(d); }
        override void startLoopTransmit(scope const(ubyte)[] q) @nogc
        {
            at = q.length == 20 ? *cast(const(long)*) (q.ptr + 12) : long.min;
            startSeq = atomicOp!"+="(s4Seq, 1);
            Thread.sleep(atomicLoad(startMsecs).msecs);
            if(atomicLoad(die)) { __gshared Error e; e = cast(Error) cast(void*) s4DeadError; throw e; }
            if(stopOnStart !is null) atomicStore(*stopOnStart, true);
            super.startLoopTransmit(q);
        }
        override void stopLoopTransmit(scope const(ubyte)[] q) @nogc
        {
            stopSeq = atomicOp!"+="(s4Seq, 1);
            super.stopLoopTransmit(q);
        }
    }

    private class S4Rx : S2Rx
    {
        shared(IDevice) dev;
        shared bool blockStart;
        shared bool late;           // 時刻つきの開始に遅刻し，予約し直しにも失敗する
        this(shared(IDevice) d) { dev = d; }
        override bool takeLate() @nogc { return atomicLoad(late); }
        override bool restartOnGrid(size_t, ulong) @nogc { return !atomicLoad(late); }
        override shared(IDevice) device() shared @nogc { return dev; }
        override void startContinuousReceive(scope const(ubyte)[] q) @nogc
        {
            while(atomicLoad(blockStart)) Thread.sleep(1.msecs);
            super.startContinuousReceive(q);
        }
    }

    private __gshared Error s4DeadError;    // @nogc の中で投げるので，先に作る

    private shared(IDevice) s4Shared(S4Plain d) { return cast(shared(IDevice)) d; }

    private struct S4DevResult { string name; uint base, result; }
    private struct S4Entry { uint running, timeUse; long at; }
    private struct S4CtrlResult { string name; S4Entry[] e; }
    private struct S4Sync { uint stage; long startAt; S4DevResult[] devs; S4CtrlResult[] ctrls; }

    private S4DevResult[] s4DevResults(ref BinaryReader r)
    {
        S4DevResult[] dst;
        foreach(_; 0 .. r.read!ulong) {
            S4DevResult d;
            d.name = r.tryDeserializeArray!char.get.idup;
            d.base = r.read!uint;
            d.result = r.read!uint;
            dst ~= d;
        }
        return dst;
    }

    private S4Sync s4Sync(const(ubyte)[] bytes)
    {
        auto r = BinaryReader(bytes);
        S4Sync s;
        s.stage = r.read!uint;
        r.read!uint;
        s.startAt = r.read!long;
        s.devs = s4DevResults(r);
        foreach(_; 0 .. r.read!ulong) {
            S4CtrlResult c;
            c.name = r.tryDeserializeArray!char.get.idup;
            foreach(__; 0 .. r.read!ulong) {
                S4Entry e;
                e.running = r.read!uint;
                e.timeUse = r.read!uint;
                e.at = r.read!long;
                c.e ~= e;
            }
            s.ctrls ~= c;
        }
        assert(r.length == 0);
        return s;
    }

    private ubyte[] s4Names(string[] names...)
    {
        auto b = bytesOf!ulong(names.length);
        foreach(n; names) b ~= str(n);
        return b;
    }

    private ubyte[] s4Req(string[] devs, string[] tx, string[] rx, ulong margin = 200_000_000)
    {
        return s4Names(devs) ~ s4Names(tx) ~ s4Names(rx) ~ bytesOf!ulong(margin);
    }

    // 装置とコントローラを持つサーバ．port ごとに一つ
    private struct S4Fix
    {
        ErrTestServer srv;
        IController[] ctrls;

        void dev(S4Plain d) { srv.devs[d.name_] = localRef(s4Shared(d)); }

        S4Tx tx(string name, S4Plain[] devs, bool single = false)
        {
            auto c = new CyclicTXController!S2C();
            IStreamer[] list;
            S4Tx first;
            foreach(d; devs) {
                auto s = new S4Tx(s4Shared(d));
                if(first is null) first = s;
                list ~= s;
            }
            c.setup(name, list, ["singleThread": JSONValue(single)]);
            add(name, c);
            return first;
        }

        S4Rx rx(string name, S4Plain d, bool initStreaming = false, bool blockStart = false)
        {
            auto c = new CyclicRXController!S2C();
            auto s = new S4Rx(s4Shared(d));
            s.blockStart = blockStart;
            c.setup(name, [cast(IStreamer) s], ["alignSize": JSONValue(10), "initStreaming": JSONValue(initStreaming)]);
            add(name, c);
            return s;
        }

        void add(string name, IController c)
        {
            c.spawnDeviceThreads();
            ctrls ~= c;
            srv.extra[name] = c;
        }

        void start(ushort port)
        {
            srv.start(port);
            errlog.resetForTest();
        }

        void close()
        {
            srv.stopAndJoin();
            foreach(c; ctrls) c.killDeviceThreads(2.seconds);
        }

        // 長さ 1 の信号を全ストリーマーに
        void signal(string ctrl, size_t n = 1)
        {
            auto p = bytesOf!ulong(n);
            foreach(i; 0 .. n) p ~= bytesOf!ulong(1) ~ bytesOf!S2C(S2C(1, 1));
            assert(srv.call(Cmd.TX_SET_SIGNAL, ctrl, p).status == 0);
        }

        auto sync(const(ubyte)[] req) { return srv.call(Cmd.SYNC, "", req); }
    }
}


unittest // S4：順序（停止 → 時刻合わせ → 開始），時刻合わせの失敗では開始しない，照合の不一致，開始の途中の失敗，2 台のうち失敗した装置
{
    import controller.cyclictx;
    import controller.cyclicrx;

    S4Fix f;
    auto a = new S4Dev("A", TimeBase.pps), b = new S4Dev("B", TimeBase.pps);
    f.dev(a); f.dev(b);
    auto ta = f.tx("TA", [cast(S4Plain) a]), tb = f.tx("TB", [cast(S4Plain) b]);
    auto ra = f.rx("RA", a);
    f.start(8102);
    scope(exit) f.close();
    f.signal("TA"); f.signal("TB");
    auto req = s4Req(["A", "B"], ["TA", "TB"], ["RA"]);

    auto p = f.sync(req);
    auto s = s4Sync(p.body_);
    assert(p.status == 0 && s.stage == 0 && s.devs == [S4DevResult("A", 1, 0), S4DevResult("B", 1, 0)]);
    assert(s.startAt == 700_000_000);       // 0.5 s + 0.2 s
    assert(s.ctrls.length == 3 && s.ctrls[0].name == "TA" && s.ctrls[2].name == "RA");
    foreach(c; s.ctrls) assert(c.e == [S4Entry(1, 1, s.startAt)]);
    assert(ta.at == s.startAt && tb.at == s.startAt && ra.timedAt == s.startAt);
    assert(a.syncSeq < ta.startSeq && a.syncSeq < tb.startSeq);

    // もう一度：動いているものは，停止してから時刻を合わせる
    a.times = [100, 100]; b.times = [100, 100];
    p = f.sync(req);
    assert(p.status == 0);
    assert(ta.stopSeq < a.syncSeq && ta.stopSeq < b.syncSeq && a.syncSeq < ta.startSeq);

    // 時刻合わせの失敗：開始は一度も呼ばれず，全部止まる．失敗した装置だけ result = 2
    b.failSync = true;
    immutable na = atomicLoad(ta.nStart), nb = atomicLoad(tb.nStart), nr = atomicLoad(ra.nStart);
    p = f.sync(req);
    s = s4Sync(p.body_);
    assert(p.status == 1 && s.stage == 3 && p.has("no PPS"));
    assert(s.devs[0].result == 0 && s.devs[1].result == 2);
    assert(atomicLoad(ta.nStart) == na && atomicLoad(tb.nStart) == nb && atomicLoad(ra.nStart) == nr);
    foreach(c; s.ctrls) assert(c.e == [S4Entry(0, 0, long.min)]);
    b.failSync = false;

    // 時刻合わせのあとの照合：pps の装置の間が 0.1 秒を超える
    b.after = [0.8, 0.8];
    p = f.sync(req);
    s = s4Sync(p.body_);
    assert(p.status == 1 && s.stage == 3 && s.devs[0].result == 2 && s.devs[1].result == 2);
    assert(p.has("the times of the pps devices differ by 0.300 s after the time sync"));
    b.after = [0.5, 0.5];
    // 時刻が 2 秒以上
    a.after = [2.5, 2.5]; b.after = [2.5, 2.5];
    p = f.sync(req);
    assert(p.status == 1 && s4Sync(p.body_).stage == 3 && p.has("the device time is 2.500 s after the time sync (expected 0 to 2 s)"));
    a.after = [0.5, 0.5]; b.after = [0.5, 0.5];

    // 装置の一覧が空なら合わせず，段 4 の照合で見つける
    a.times = [10, 10]; b.times = [10.3, 10.3];
    immutable sets = atomicLoad(a.nSet);
    p = f.sync(s4Req(null, ["TA", "TB"], ["RA"]));
    s = s4Sync(p.body_);
    assert(p.status == 1 && s.stage == 4 && s.devs.length == 0 && atomicLoad(a.nSet) == sets);
    assert(atomicLoad(ta.nStart) == na);
    b.times = [10, 10];
    a.failRead = true;
    p = f.sync(s4Req(null, ["TA", "TB"], ["RA"]));
    assert(s4Sync(p.body_).stage == 4 && p.has("cannot read"));
    a.failRead = false;

    // 開始の途中の失敗：始めた分も止める
    atomicStore(tb.failStart, true);
    immutable stops = atomicLoad(ta.nStop);
    p = f.sync(req);
    s = s4Sync(p.body_);
    assert(p.status == 1 && s.stage == 5 && p.has("start failed"));
    assert(atomicLoad(ta.nStart) == na + 1 && atomicLoad(ta.nStop) > stops);
    foreach(c; s.ctrls) assert(c.e[0].running == 0);
    assert(s.ctrls[0].e[0].at == 700_000_000);      // 渡した値
    atomicStore(tb.failStart, false);
}


unittest // S4：失敗しても信号と受信要求が残り，同じ SYNC のやり直しで最初の枠から録れる
{
    import controller.cyclictx;
    import controller.cyclicrx;

    S4Fix f;
    auto a = new S4Dev("A", TimeBase.pps);
    f.dev(a);
    auto ta = f.tx("TA", [cast(S4Plain) a]);
    auto ra = f.rx("RA", a);
    f.start(8103);
    scope(exit) f.close();
    f.signal("TA");

    // 止まっている受信に積んだ要求
    assert(f.srv.call(Cmd.RX_REQUEST, "RA", bytesOf!ulong(20)).status == 0);
    // 受信は先に始まって録り終え，そのあとで送信の開始が失敗する
    atomicStore(ta.startMsecs, 200);
    atomicStore(ta.failStart, true);
    auto req = s4Req(["A"], ["TA"], ["RA"]);
    auto p = f.sync(req);
    assert(p.status == 1 && s4Sync(p.body_).stage == 5);
    assert(atomicLoad(ra.nStart) == 1);
    // 録った結果は出ず，要求は残る（止まっている受信への取得は，何も消費せず ERROR）
    p = f.srv.call(Cmd.RX_FETCH, "RA", bytesOf!ulong(1, 1));
    assert(p.status == 1 && s2Results(p.body_).length == 0);

    atomicStore(ta.startMsecs, 0);
    atomicStore(ta.failStart, false);
    p = f.sync(req);
    assert(p.status == 0);
    p = f.srv.call(Cmd.RX_FETCH, "RA", bytesOf!ulong(1, 1));
    auto res = s2Results(p.body_);
    assert(p.status == 0 && res.length == 1 && res[0].status == 0);
    s2Continuous(res[0].parts[0].samples, 20, 2, 0);    // 2 回目の開始の最初の枠から
    assert(res[0].parts[0].startSeq == p.cmdSeq - 1);
}


unittest // S4：検査で断るもの（何も触らない）．TIME_SYNC の断り
{
    import controller.cyclictx;
    import controller.cyclicrx;

    S4Fix f;
    auto a = new S4Dev("A", TimeBase.pps), l = new S4Dev("L", TimeBase.local), l2 = new S4Dev("L2", TimeBase.local);
    f.dev(a); f.dev(l); f.dev(l2);
    auto ta = f.tx("TA", [cast(S4Plain) a]);
    auto ra = f.rx("RA", a);
    auto mixed = f.tx("MIX", [cast(S4Plain) a, l], true);
    auto locals = f.tx("LL", [cast(S4Plain) l, l2], true);
    f.start(8104);
    scope(exit) { atomicStore(ta.block, false); f.close(); }
    auto srv = &f.srv;

    bool refused(TestReply p, string message)
    {
        auto s = s4Sync(p.body_);
        return p.status == 1 && s.stage == 1 && s.startAt == long.min && s.devs.length == 0 && s.ctrls.length == 0 && p.has(message);
    }
    bool untouched() { return atomicLoad(a.nSet) == 0 && atomicLoad(l.nSet) == 0; }

    assert(refused(f.sync(s4Req(["X"], null, null)), "SYNC: no device named 'X'"));
    assert(refused(f.sync(s4Req(["A", "A"], null, null)), "SYNC: device 'A' is listed twice"));
    assert(refused(f.sync(s4Req(null, ["X"], null)), "SYNC: no controller named 'X'"));
    assert(refused(f.sync(s4Req(null, ["RA"], null)), "SYNC: controller 'RA' is not a transmit controller"));
    assert(refused(f.sync(s4Req(null, null, ["TA"])), "SYNC: controller 'TA' is not a receive controller"));
    assert(refused(f.sync(s4Req(null, ["TA", "TA"], null)), "SYNC: controller 'TA' is listed twice"));
    assert(refused(f.sync(s4Req(["A"], null, null, 999_999)), "SYNC: marginNs 999999 is out of range (1 ms to 3600 s)"));
    assert(refused(f.sync(s4Req(["A"], null, null, 3_600_000_000_001)), "SYNC: marginNs 3600000000001 is out of range (1 ms to 3600 s)"));
    assert(refused(f.sync(s4Req(["A"], ["TA"], null)), "SYNC: controller 'TA' has no valid transmit signal (the last TX_SET_SIGNAL did not succeed)"));
    f.signal("TA"); f.signal("MIX", 2); f.signal("LL", 2);
    // 最後の設定が失敗した
    atomicStore(ta.failSet, true);
    assert(srv.call(Cmd.TX_SET_SIGNAL, "TA", bytesOf!ulong(1, 1) ~ bytesOf!S2C(S2C(1, 1))).status == 1);
    assert(refused(f.sync(s4Req(["A"], ["TA"], null)), "SYNC: controller 'TA' has no valid transmit signal (the last TX_SET_SIGNAL did not succeed)"));
    atomicStore(ta.failSet, false);
    f.signal("TA");

    // 一つのスレッドで時刻が割れる
    assert(refused(f.sync(s4Req(null, ["MIX"], null)),
                   "SYNC: controller 'MIX' (singleThread) mixes devices with different time bases (A: pps, L: local); remove singleThread or split the controller"));
    assert(refused(f.sync(s4Req(null, ["LL"], null)),
                   "SYNC: controller 'LL' (singleThread) mixes devices with different time bases (L: local, L2: local); remove singleThread or split the controller"));
    assert(untouched() && atomicLoad(mixed.nStop) == 0);
    // 時刻なしの START は通る
    assert(srv.call(Cmd.START, "MIX", bytesOf!ulong(0, 0)).status == 0);

    // 一覧に無い動作中のコントローラ
    assert(refused(f.sync(s4Req(["A"], ["TA"], null)), "SYNC: controller 'MIX' is running on a listed device; STOP it first"));
    auto p = srv.call(Cmd.TIME_SYNC, "", s4Names("A"));
    assert(p.status == 1 && p.body_.length == 0 && p.has("TIME_SYNC: controller 'MIX' is running on a listed device; STOP it first"));
    assert(srv.call(Cmd.STOP, "MIX").status == 0);
    // 動いている受信がある装置への TIME_SYNC
    assert(srv.call(Cmd.START, "RA", bytesOf!ulong(0, 0)).status == 0);
    p = srv.call(Cmd.TIME_SYNC, "", s4Names("A"));
    assert(p.status == 1 && p.has("TIME_SYNC: controller 'RA' is running on a listed device; STOP it first"));
    assert(srv.call(Cmd.STOP, "RA").status == 0);
    assert(untouched());

    // 停止が失敗したコントローラ：一覧に無ければ断る．挙げれば停止の段で止め直す
    assert(srv.call(Cmd.START, "TA", bytesOf!ulong(0, 0)).status == 0);
    atomicStore(ta.failStop, true);
    assert(srv.call(Cmd.STOP, "TA").status == 1);
    assert(refused(f.sync(s4Req(["A"], null, ["RA"])), "SYNC: the stop of controller 'TA' failed earlier and its state is unknown; send STOP to it"));
    p = srv.call(Cmd.TIME_SYNC, "", s4Names("A"));
    assert(p.status == 1 && p.has("TIME_SYNC: the stop of controller 'TA' failed earlier and its state is unknown; send STOP to it"));
    // 停止がまた失敗すると，停止の段の失敗で，running = 2
    p = f.sync(s4Req(["A"], ["TA"], ["RA"]));
    auto s = s4Sync(p.body_);
    assert(p.status == 1 && s.stage == 2 && s.ctrls[0].e == [S4Entry(2, 0, long.min)] && s.ctrls[1].e[0].running == 0);
    assert(s.devs == [S4DevResult("A", 1, 3)] && atomicLoad(a.nSet) == 0 && p.has("stop failed"));
    atomicStore(ta.failStop, false);
    immutable stops = atomicLoad(ta.nStop);
    p = f.sync(s4Req(["A"], ["TA"], ["RA"]));
    assert(p.status == 0 && atomicLoad(ta.nStop) > stops);
    assert(srv.call(Cmd.STOP, "TA").status == 0 && srv.call(Cmd.STOP, "RA").status == 0);

    // 結果を返していない NOWAIT の命令
    srv.send(Cmd.STOP, "RA", null, flagNoWait);
    assert(srv.recv().status == 3);
    assert(refused(f.sync(s4Req(["A"], ["TA"], null)), "SYNC: some NOWAIT commands have no result yet; send WAIT first"));
    p = srv.call(Cmd.TIME_SYNC, "", s4Names("A"));
    assert(p.status == 1 && p.has("TIME_SYNC: some NOWAIT commands have no result yet; send WAIT first"));
    assert(srv.call(Cmd.WAIT, "").status == 0);
}


unittest // S4：全体の上限で TIMEOUT．残った作業があれば次の SYNC・TIME_SYNC は断る
{
    import controller.cyclictx;

    S4Fix f;
    auto a = new S4Dev("A", TimeBase.pps);
    f.dev(a);
    auto ta = f.tx("TA", [cast(S4Plain) a]);
    f.srv.commandLimit = 500.msecs;
    f.start(8105);
    scope(exit) { atomicStore(ta.block, false); f.close(); }
    f.signal("TA");

    atomicStore(ta.block, true);
    immutable t0 = MonoTime.currTime;
    auto p = f.sync(s4Req(["A"], ["TA"], null));
    auto s = s4Sync(p.body_);
    assert(MonoTime.currTime - t0 < 900.msecs);     // 上限は段ごとではなく全体
    assert(p.status == 2 && s.stage == 5 && s.ctrls[0].e[0].running == 2);
    p = f.sync(s4Req(["A"], ["TA"], null));
    assert(p.status == 1 && s4Sync(p.body_).stage == 1
           && p.has("SYNC: a command of controller 'TA' has not finished yet; send it again after it has"));
    p = f.srv.call(Cmd.TIME_SYNC, "", s4Names("A"));
    assert(p.status == 1 && p.has("TIME_SYNC: a command of controller 'TA' has not finished yet; send it again after it has"));
    // 作業が済めば，積んであった停止も実行され，送り直せる
    atomicStore(ta.block, false);
    foreach(i; 0 .. 200) { if(atomicLoad(ta.nStop) >= 1) break; Thread.sleep(10.msecs); }
    Thread.sleep(50.msecs);
    assert(f.sync(s4Req(["A"], ["TA"], null)).status == 0);
}


unittest // S4：時刻なしの装置，local の装置（bladeRF の原点，internal の 2 台，2 マザーボード），pps と local の混在
{
    import controller.cyclictx;
    import controller.cyclicrx;

    S4Fix f;
    auto h = new S4Plain("H");
    auto blade = new S4Dev("BL", TimeBase.local);
    blade.blade = true;
    auto u1 = new S4Dev("U1", TimeBase.local), u2 = new S4Dev("U2", TimeBase.local);
    u1.after = [0.3, 0.3]; u2.after = [0.8, 0.8];       // 0.5 秒ずれていても失敗しない
    auto two = new S4Dev("M", TimeBase.local);
    two.mboards = 2; two.after = [0.3, 1.0];
    auto x = new S4Dev("X", TimeBase.pps);
    auto x2 = new S4Dev("X2", TimeBase.pps);
    x2.mboards = 2; x2.after = [0.5, 0.9];
    foreach(d; [cast(S4Plain) h, blade, u1, u2, two, x, x2]) f.dev(d);
    auto th = f.tx("TH", [h]), tb = f.tx("TB", [cast(S4Plain) blade]), t1 = f.tx("T1", [cast(S4Plain) u1]),
         t2 = f.tx("T2", [cast(S4Plain) u2]), tm = f.tx("TM", [cast(S4Plain) two]);
    auto rb = f.rx("RB", blade);
    // 2 スレッドのコントローラ．スレッドごとに違う時刻を渡す
    auto tmix = f.tx("MIX", [cast(S4Plain) x, u1]);
    f.start(8106);
    scope(exit) f.close();
    foreach(c; ["TH", "TB", "T1", "T2", "TM"]) f.signal(c);
    f.signal("MIX", 2);

    // HackRF だけ：時刻合わせは飛ばし，時刻を渡さない
    auto p = f.sync(s4Req(["H"], ["TH"], null));
    auto s = s4Sync(p.body_);
    assert(p.status == 0 && s.startAt == long.min && s.devs == [S4DevResult("H", 0, 1)]);
    assert(s.ctrls[0].e == [S4Entry(1, 3, long.min)] && th.at == long.min && atomicLoad(h.nSet) == 0);
    assert(f.srv.call(Cmd.STOP, "TH").status == 0);
    p = f.srv.call(Cmd.TIME_SYNC, "", s4Names("H", "X"));
    auto r = BinaryReader(p.body_);
    assert(p.status == 0 && s4DevResults(r) == [S4DevResult("H", 0, 1), S4DevResult("X", 1, 0)] && r.length == 0);

    // 原点の無い bladeRF：marginNs（時刻合わせで取り消される）
    blade.decided = true;
    p = f.sync(s4Req(["BL"], ["TB"], ["RB"]));
    s = s4Sync(p.body_);
    assert(p.status == 0 && s.startAt == long.min);
    assert(s.ctrls[0].e == [S4Entry(1, 2, 200_000_000)] && s.ctrls[1].e == [S4Entry(1, 2, 200_000_000)]);
    assert(tb.at == 200_000_000 && rb.timedAt == 200_000_000);
    // 原点が残っていれば，時刻合わせなしの 2 回目は今の時刻 ＋ 余裕
    blade.decided = true; blade.times = [42, 42];
    p = f.sync(s4Req(null, ["TB"], ["RB"]));
    s = s4Sync(p.body_);
    assert(p.status == 0 && tb.at == 42_200_000_000 && rb.timedAt == 42_200_000_000 && s.ctrls[1].e[0].at == 42_200_000_000);

    // internal の USRP 2 台：照合せず，それぞれの今の時刻 ＋ 余裕
    p = f.sync(s4Req(["U1", "U2"], ["T1", "T2"], null));
    s = s4Sync(p.body_);
    assert(p.status == 0 && s.startAt == long.min && s.devs == [S4DevResult("U1", 2, 0), S4DevResult("U2", 2, 0)]);
    assert(t1.at == 500_000_000 && t2.at == 1_000_000_000);
    assert(s.ctrls[0].e == [S4Entry(1, 2, t1.at)] && s.ctrls[1].e == [S4Entry(1, 2, t2.at)]);

    // local の 2 マザーボード：比べず，全マザーボードの最大 ＋ 余裕
    p = f.sync(s4Req(["M"], ["TM"], null));
    assert(p.status == 0 && tm.at == 1_200_000_000);
    assert(two.times == [0.3, 1.0]);

    // pps の 2 マザーボードのずれは DEVICE_ERROR
    p = f.srv.call(Cmd.TIME_SYNC, "", s4Names("X2"));
    r = BinaryReader(p.body_);
    assert(p.status == 1 && s4DevResults(r) == [S4DevResult("X2", 1, 2)] && p.records[0].type == ErrType.DEVICE_ERROR);
    assert(p.has("the mboard times differ by 0.400 s after the time sync"));

    // pps と local の混在．1 ms の倍数に切り上げる
    foreach(c; ["TB", "T1", "T2", "TM", "TH"]) assert(f.srv.call(Cmd.STOP, c).status == 0);
    assert(f.srv.call(Cmd.STOP, "RB").status == 0);
    u1.after = [0.3000001, 0.3000001];
    p = f.sync(s4Req(["X", "U1"], ["MIX"], null));
    s = s4Sync(p.body_);
    assert(p.status == 0 && s.startAt == 700_000_000);
    assert(s.ctrls[0].e == [S4Entry(1, 1, 700_000_000), S4Entry(1, 2, 501_000_000)]);
    assert(tmix.at == 700_000_000);
}


unittest // S4：マザーボード 1 が先に進んだ受信の予約し直し（rx_grid.hpp の latestTime）
{
    double[2] times = [5.0, 5.7];
    double t1, skew;
    bool current;
    // t0 = 1 s の格子（1000 サンプル = 0.1 ms）で，最大の時刻 ＋ 余裕の点を予約する
    auto k = ezsdrTestLatestTimeRearm(times.ptr, 2, 0.1, &t1, &skew, 0, &current);
    assert(k != ulong.max && t1 >= 5.8 && t1 < 5.801 && !current);   // どのマザーボードでも未来．予約前の late は古い通知
    assert(skew > 0.699 && skew < 0.701);
    // マザーボード 1 だけが予約の時刻を過ぎて late を返す（マザーボード 0 はまだ前）：今の予約の通知
    ezsdrTestLatestTimeRearm(times.ptr, 2, 0.1, &t1, &skew, 0.11, &current);
    assert(current && times[0] + 0.11 < t1);
}


unittest // S4：C++ の std::async の作業の記録に，命令の印が付く（時刻合わせの失敗が応答に出る）
{
    import errlog : newCommandMark, release, setMark;
    auto m = newCommandMark(99);
    scope(exit) release(m);
    auto prev = setMark(m);
    immutable ok = ezsdrTestAsyncReportMark();
    setMark(prev);
    assert(ok == 1 && atomicLoad(m.reported) == 1 && atomicLoad(m.created) == 1);
}


version(unittest) extern(C) int ezsdrTestAsyncReportMark() nothrow @nogc;


unittest // S4：デバイススレッドが SYNC の途中で終わっても，生きているスレッドの停止を待つ．記録は重ねない
{
    S4Fix f;
    auto a = new S4Dev("A", TimeBase.pps);
    f.dev(a);
    auto ta = f.tx("TA", [cast(S4Plain) a]), tb = f.tx("TB", [cast(S4Plain) a]);
    f.start(8107);
    scope(exit) f.close();
    f.signal("TA"); f.signal("TB");

    s4DeadError = new Error("the thread dies");
    atomicStore(ta.die, true);
    atomicStore(ta.startMsecs, 50);
    atomicStore(tb.stopMsecs, 300);
    auto p = f.sync(s4Req(null, ["TA", "TB"], null));
    auto s = s4Sync(p.body_);
    assert(p.status == 1 && s.stage == 5 && s.ctrls[0].e[0].running == 2);
    assert(s.ctrls[1].e[0].running == 0 && atomicLoad(tb.nStop) == 1);      // 応答の前に止まっている
    assert(testCount(ErrType.DEVICE_EXCEPTION, "TA", "a device thread finished before the command was executed") == 1);
}


unittest // S4：0〜2 秒の確かめはマザーボード 0 の時刻
{
    S4Fix f;
    auto a = new S4Dev("A", TimeBase.local);
    a.mboards = 2;
    a.after = [1.02, 2.01];     // マザーボード 1 は先に進んでいてよい
    f.dev(a);
    f.start(8108);
    scope(exit) f.close();
    assert(f.srv.call(Cmd.TIME_SYNC, "", s4Names("A")).status == 0);
    a.after = [2.01, 1.0];
    auto p = f.srv.call(Cmd.TIME_SYNC, "", s4Names("A"));
    assert(p.status == 1 && p.has("the device time is 2.010 s after the time sync (expected 0 to 2 s)"));
}


unittest // S4：終了の合図が立ったあとは開始せず，OK にしない
{
    foreach(duringStart; [false, true]) {
        S4Fix f;
        auto a = new S4Dev("A", TimeBase.pps);
        f.dev(a);
        auto ta = f.tx("TA", [cast(S4Plain) a]);
        f.start(duringStart ? 8110 : 8109);
        scope(exit) f.close();
        f.signal("TA");
        if(duringStart) ta.stopOnStart = &f.srv.stop;
        else a.stopOnSync = &f.srv.stop;
        auto p = f.sync(s4Req(["A"], ["TA"], null));
        assert(p.status == 2 && s4Sync(p.body_).stage == (duringStart ? 5 : 3));
        assert(atomicLoad(ta.nStart) == (duringStart ? 1 : 0));
    }
}


unittest // S4：持っている間も続きの枠から録る．失敗した SYNC のあとは，二つとも頭から録り直す
{
    S4Fix f;
    auto a = new S4Dev("A", TimeBase.pps);
    f.dev(a);
    auto ta = f.tx("TA", [cast(S4Plain) a]);
    f.rx("RA", a);
    f.start(8111);
    scope(exit) f.close();
    f.signal("TA");
    auto req = s4Req(["A"], ["TA"], ["RA"]);

    void requestTwo() { foreach(i; 0 .. 2) assert(f.srv.call(Cmd.RX_REQUEST, "RA", bytesOf!ulong(20)).status == 0); }
    void fetchTwo(ulong startNo)
    {
        auto p = f.srv.call(Cmd.RX_FETCH, "RA", bytesOf!ulong(2, 2));
        auto res = s2Results(p.body_);
        assert(p.status == 0 && res.length == 2);
        s2Continuous(res[0].parts[0].samples, 20, startNo, 0);
        s2Continuous(res[1].parts[0].samples, 20, startNo, 20);
    }

    atomicStore(ta.startMsecs, 200);    // 受信はこの間に二つとも録り終える
    requestTwo();
    assert(f.sync(req).status == 0);
    fetchTwo(1);

    assert(f.srv.call(Cmd.STOP, "RA").status == 0);
    requestTwo();
    atomicStore(ta.failStart, true);
    assert(f.sync(req).status == 1);
    assert(f.srv.call(Cmd.RX_FETCH, "RA", bytesOf!ulong(1, 1)).status == 1);
    atomicStore(ta.failStart, false);
    atomicStore(ta.startMsecs, 0);
    assert(f.sync(req).status == 0);
    fetchTwo(3);
}


unittest // S4：デバイススレッドの起動の処理が済むまで，TIME_SYNC・SYNC は断る
{
    S4Fix f;
    auto a = new S4Dev("A", TimeBase.pps);
    f.dev(a);
    auto ra = f.rx("RA", a, true, true);
    f.start(8112);
    scope(exit) { atomicStore(ra.blockStart, false); f.close(); }
    auto p = f.srv.call(Cmd.TIME_SYNC, "", s4Names("A"));
    assert(p.status == 1 && p.has("TIME_SYNC: a device thread of controller 'RA' is still starting; send it again"));
    assert(atomicLoad(a.nSet) == 0);
    atomicStore(ra.blockStart, false);
    foreach(i; 0 .. 200) { if(atomicLoad(ra.nStart) == 1) break; Thread.sleep(10.msecs); }
    Thread.sleep(50.msecs);
    p = f.srv.call(Cmd.TIME_SYNC, "", s4Names("A"));
    assert(p.status == 1 && p.has("TIME_SYNC: controller 'RA' is running on a listed device; STOP it first"));
}


unittest // S4：ほかの開始を待つ間に受信が遅刻を諦めたら ERROR．持っていた要求は失敗にせず，次の SYNC で録る
{
    S4Fix f;
    auto a = new S4Dev("A", TimeBase.pps);
    f.dev(a);
    auto ta = f.tx("TA", [cast(S4Plain) a]);
    auto ra = f.rx("RA", a);
    f.start(8113);
    scope(exit) f.close();
    f.signal("TA");
    auto req = s4Req(["A"], ["TA"], ["RA"]);

    assert(f.srv.call(Cmd.RX_REQUEST, "RA", bytesOf!ulong(20)).status == 0);
    atomicStore(ra.late, true);
    atomicStore(ra.flow, false);
    atomicStore(ta.startMsecs, 200);    // 受信はこの間に諦める
    auto p = f.sync(req);
    assert(p.status == 1 && s4Sync(p.body_).stage == 5);
    assert(p.has("SYNC failed at stage 5: a streamer is not in the expected state (did a receiver stop during the start?)"));

    // STOP しても，要求は失敗にならずに残る
    assert(f.srv.call(Cmd.STOP, "RA").status == 0);
    p = f.srv.call(Cmd.RX_FETCH, "RA", bytesOf!ulong(1, 1));
    assert(p.status == 1 && s2Results(p.body_).length == 0);

    atomicStore(ra.late, false);
    atomicStore(ra.flow, true);
    atomicStore(ta.startMsecs, 0);
    assert(f.sync(req).status == 0);
    p = f.srv.call(Cmd.RX_FETCH, "RA", bytesOf!ulong(1, 1));
    auto res = s2Results(p.body_);
    assert(p.status == 0 && res.length == 1 && res[0].status == 0);
    s2Continuous(res[0].parts[0].samples, 20, 2, 0);
}
