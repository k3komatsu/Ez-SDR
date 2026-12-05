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


immutable string ifaceVersion = "3.0.11";
/// エラー記録簿の問い合わせに対応することを示す版数．受け付けたら 'S' を 1 バイト返す（#15）．
immutable string ifaceVersionErr1 = ifaceVersion ~ "+err1";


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


/// 命令の本体（宛先と長さを除いた部分）の上限（#25）．壊れた長さを理由付きで断るためで，メモリーを守るのは malloc の失敗の検査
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
                    console.writeln("Checking client...");

                    // クライアントのバージョンチェック
                    try {
                        {
                            size_t len = rawReadValue!ushort(client).enforceProtocol!"!a.isNull && a.get > 0"( "Failed to read client version length").get;
                            string clientVersion = rawReadString(client, len).enforceProtocol!"!a.isNull"("Failed to read client version").get;
                            if(clientVersion != ifaceVersion && clientVersion != ifaceVersionErr1) {
                                throw new ProtocolError("Client interface version mismatch: expected " ~ ifaceVersion ~ ", got " ~ clientVersion);
                            } else {
                                dbg.writefln("Client interface version: %s", clientVersion);
                            }
                            if(clientVersion == ifaceVersionErr1)
                                client.rawWriteValue!ubyte('S');
                        }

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

                            auto taglen = client.rawReadValue!ushort();
                            if(taglen.isNull) {
                                // 接続が切れた可能性がある
                                console.writeln("Failed to read tag length. Client may have disconnected.");
                                continue Lconnect;
                            }

                            dbg.writefln("taglen = %s", taglen.get);
                            enforceProtocol!"a > 0"(taglen.get, "Failed to read tag length");

                            char[] tag = cast(char[]) alloc.allocate(taglen.get);
                            scope(exit) alloc.deallocate(tag);
                            if(client.rawReadBuffer(tag) != taglen.get) throw new ProtocolError("Failed to read tag buffer");
                            dbg.writefln("tag = %s", tag);

                            ulong msglen = client.rawReadValue!ulong().enforceProtocol!"!a.isNull"("Failed to read message length").get;
                            dbg.writefln("msglen = %s", msglen);

                            if(msglen > maxMsgLen) {
                                // GC から確保しない（メモリー不足でも待ち受けを閉じないため）
                                errlog.reportf(errlog.ErrType.COMMAND_REJECTED, tag, "Message too large: %llu bytes (limit %llu)", msglen, maxMsgLen);
                                continue Lconnect;
                            }

                            // GC の確保の失敗は OutOfMemoryError になり，その前に全スレッドを止める回収が走る．malloc なら null で分かる
                            ubyte[] msgbuf = cast(ubyte[])Mallocator.instance.allocate(msglen);
                            scope(exit) Mallocator.instance.deallocate(msgbuf);
                            if(msgbuf.length != msglen) {
                                errlog.reportf(errlog.ErrType.COMMAND_REJECTED, tag, "Out of memory for a message of %llu bytes", msglen);
                                continue Lconnect;
                            }
                            if(client.rawReadBuffer(msgbuf) != msglen) throw new ProtocolError("Failed to read message buffer");

                            // 例外の理由を記録簿に残してから投げ直す．接続は今までどおり切る（#15 Q7）
                            try {
                                dispatcher.dispatch(tag, msgbuf, (scope const(ubyte)[] buf){ client.rawWriteBufferUntil(buf, sendTimeout, stop_signal_called); });
                            } catch(Exception ex) {
                                if(auto ste = cast(SendTimeoutError) ex) {
                                    if(ste.shuttingDown) errlog.report(errlog.ErrType.COMMAND_REJECTED, tag, ste.msg);
                                    else errlog.reportf(errlog.ErrType.COMMAND_REJECTED, tag, "Send to the client timed out (no progress for %lld s)", cast(long) sendTimeout.total!"seconds");
                                }
                                else
                                    errlog.report(errlog.ErrType.COMMAND_REJECTED, tag, ex.msg);
                                throw ex;
                            }

                            dbg.writefln("Message dispatched: tag = %s, msglen = %s", tag, msglen);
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

unittest
{
    shared bool stop_signal_called = false;
    scope(exit) atomicStore(stop_signal_called, true);

    class TestController : ControllerImpl!IControllerThread
    {
        override
        void processMessage(scope const(ubyte)[] msgbuf, void delegate(scope const(ubyte)[]) writer) 
        {
            copiedMessage = msgbuf.dup;
        }


        override
        void spawnDeviceThreads() {}

        ubyte[] copiedMessage;
    }

    immutable string testTag = "TEST";
    auto controller = new TestController();
    auto t = new Thread({
        auto dispatcher = new MessageDispatcher(null, [testTag: controller]);
        eventIOLoop!(Complex!float)(stop_signal_called, 8080, theAllocator, dispatcher);
    }).start();

    // 別スレッドでTCPクライアントを作って接続テスト
    Thread.sleep(1.seconds);
    auto client = new TcpSocket(AddressFamily.INET);
    client.connect(new InternetAddress("127.0.0.1", 8080));
    scope(exit) client.close();

    // クライアントのバージョンチェック
    client.rawWriteValue!ushort(ifaceVersion.length);
    client.rawWriteBuffer(cast(ubyte[])ifaceVersion);
    client.rawWriteValue!ushort(testTag.length);
    client.rawWriteBuffer(cast(ubyte[])testTag);
    ubyte[] testMsg = [1, 2, 3, 4, 5];
    client.rawWriteValue!ulong(testMsg.length);
    client.rawWriteBuffer(testMsg);
    Thread.sleep(200.msecs);
    assert(controller.copiedMessage == testMsg);

    Thread.sleep(1.seconds);
    atomicStore(stop_signal_called, true);
    t.join();
}


version(unittest)
{
    import errlog;
    import core.time : MonoTime;
    import device : IStreamer;

    class ErrTestController : ControllerImpl!IControllerThread
    {
        ubyte[] copiedMessage;
        shared bool got;    // copiedMessage を書き終えたら立てる（読む側は got を見てから読む）
        override void processMessage(scope const(ubyte)[] msgbuf, void delegate(scope const(ubyte)[]) writer)
        {
            copiedMessage = msgbuf.dup;
            atomicStore(got, true);
        }
        override void spawnDeviceThreads() {}
    }

    // processMessage が D の例外を投げるコントローラ
    class ThrowController : ControllerImpl!IControllerThread
    {
        override void processMessage(scope const(ubyte)[] msgbuf, void delegate(scope const(ubyte)[]) writer) { throw new Exception("boom from controller"); }
        override void spawnDeviceThreads() {}
    }

    // processMessage が Error を投げるコントローラ（#25 U2）
    class ErrorController : ControllerImpl!IControllerThread
    {
        override void processMessage(scope const(ubyte)[] msgbuf, void delegate(scope const(ubyte)[]) writer) { throw new Error("error from controller"); }
        override void spawnDeviceThreads() {}
    }

    // 命令を受けると 64 MiB を書くコントローラ（#25 U3，U4）
    class BigWriteController : ControllerImpl!IControllerThread
    {
        enum size_t total = 64 << 20;
        override void processMessage(scope const(ubyte)[] msgbuf, void delegate(scope const(ubyte)[]) writer)
        {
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

    // デバイススレッドを一本持つコントローラ
    class ErrThreadController : ControllerImpl!ErrTestThread
    {
        size_t numThreads = 1;
        override void processMessage(scope const(ubyte)[] msgbuf, void delegate(scope const(ubyte)[]) writer) {}
        override void spawnDeviceThreads()
        {
            foreach(i; 0 .. numThreads) {
                auto t = new ErrTestThread();
                this.registerThread(t);
                t.start(true);
            }
        }
    }

    // サーバを起動して，接続したクライアントを返す．version を送るところまで行う
    struct ErrTestServer
    {
        shared bool stop;
        Thread th;
        TcpSocket client;
        ErrTestController ctrl;
        ErrThreadController thrCtrl, thr2Ctrl;   // スレッド 1 本／2 本
        IController txCtrl;     // 入れておくと "TXC" で届く
        Duration retryInterval = 10.seconds;
        Duration sendTimeout = 60.seconds;

        void start(ushort port, string version_)
        {
            ctrl = new ErrTestController();
            thrCtrl = new ErrThreadController();
            thrCtrl.spawnDeviceThreads();
            thr2Ctrl = new ErrThreadController();
            thr2Ctrl.numThreads = 2;
            thr2Ctrl.spawnDeviceThreads();
            th = new Thread({
                IController[string] cs = ["TEST": cast(IController) ctrl, "THR": cast(IController) thrCtrl, "THR2": cast(IController) thr2Ctrl, "THROW": cast(IController) new ThrowController(),
                    "ERR": cast(IController) new ErrorController(), "BIG": cast(IController) new BigWriteController()];
                if(txCtrl !is null) cs["TXC"] = txCtrl;
                auto dispatcher = new MessageDispatcher(null, cs);
                eventIOLoop!(Complex!float)(stop, port, theAllocator, dispatcher, retryInterval, sendTimeout);
            }).start();
            Thread.sleep(500.msecs);
            connect(port, version_);
        }

        // つなぎ直す．サーバが待ち受けを開き直している間は，最大 10 秒まで再試行する
        void connect(ushort port, string version_)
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
            client.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 3.seconds);
            client.rawWriteValue!ushort(cast(ushort)version_.length);
            client.rawWriteBuffer(cast(const(ubyte)[])version_);
        }

        void stopAndJoin()
        {
            client.close();
            atomicStore(stop, true);
            th.join();
            thrCtrl.killDeviceThreads(2.seconds);
            thr2Ctrl.killDeviceThreads(2.seconds);
        }

        void send(string tag, const(ubyte)[] msg)
        {
            client.rawWriteValue!ushort(cast(ushort)tag.length);
            client.rawWriteBuffer(cast(const(ubyte)[])tag);
            client.rawWriteValue!ulong(msg.length);
            client.rawWriteBuffer(msg);
        }

        // 応答の本体（先頭のバイト数は除く）を返す
        ubyte[] query(ulong since, uint limitMs, string ctrlName)
        {
            ubyte[] m = [cast(ubyte)5];
            m ~= (cast(ubyte*)&since)[0 .. 8];
            m ~= (cast(ubyte*)&limitMs)[0 .. 4];
            ulong l = ctrlName.length;
            m ~= (cast(ubyte*)&l)[0 .. 8];
            m ~= cast(const(ubyte)[])ctrlName;
            send("@server", m);
            auto n = client.rawReadValue!ulong().get;
            auto body_ = new ubyte[cast(size_t)n];
            assert(client.rawReadBuffer(body_) == n);
            return body_;
        }
    }
}

unittest // 版数 "3.0.11" は何も返さない．既存の命令は届く
{
    ErrTestServer srv;
    srv.start(8081, ifaceVersion);
    scope(exit) srv.stopAndJoin();

    ubyte[] testMsg = [1, 2, 3];
    srv.send("TEST", testMsg);
    foreach(i; 0 .. 200) {
        if(atomicLoad(srv.ctrl.got)) break;
        Thread.sleep(10.msecs);
    }
    assert(atomicLoad(srv.ctrl.got));
    assert(srv.ctrl.copiedMessage == testMsg);

    srv.client.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 300.msecs);
    ubyte[1] b;
    assert(srv.client.receive(b[]) == Socket.ERROR);    // 時間切れ．何も届いていない
}

unittest // 版数 "3.0.11+err1" は 'S' を 1 バイトだけ返す
{
    ErrTestServer srv;
    srv.start(8082, ifaceVersionErr1);
    scope(exit) srv.stopAndJoin();

    ubyte[1] b;
    assert(srv.client.receive(b[]) == 1 && b[0] == 'S');
    srv.client.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 300.msecs);
    assert(srv.client.receive(b[]) == Socket.ERROR);
}

unittest // 問い合わせ: 応答の形，since，未知のコントローラ
{
    ErrTestServer srv;
    srv.start(8083, ifaceVersionErr1);
    scope(exit) srv.stopAndJoin();
    ubyte[1] s;
    assert(srv.client.receive(s[]) == 1 && s[0] == 'S');

    errlog.resetForTest();
    errlog.report(ErrType.RX_OVERFLOW, "rx0", "overflow");
    errlog.report(ErrType.TX_UNDERFLOW, "tx0", "under");
    errlog.report(ErrType.RX_OVERFLOW, "rx0", "overflow");   // 同じ種類・出どころ・メッセージなのでまとめられる

    auto body_ = srv.query(0, 0, "");
    auto r = BinaryReader(body_);
    assert(r.read!ulong == 2);      // latest
    assert(r.read!uint == 0);       // flags
    assert(r.read!uint == 2);       // 件数
    assert(r.read!ulong == 1);      // seq
    immutable first = r.read!ulong;
    immutable last = r.read!ulong;
    assert(first > 1_600_000_000_000_000UL && last >= first);
    assert(r.read!uint == ErrType.RX_OVERFLOW);
    assert(r.read!uint == 2);       // count
    assert(r.read!ushort == 3 && r.readArray!char(3) == "rx0");
    assert(r.read!ushort == 8 && r.readArray!char(8) == "overflow");
    assert(r.read!ulong == 2);
    r.read!ulong; r.read!ulong;
    assert(r.read!uint == ErrType.TX_UNDERFLOW);
    assert(r.read!uint == 1);
    assert(r.read!ushort == 3 && r.readArray!char(3) == "tx0");
    assert(r.read!ushort == 5 && r.readArray!char(5) == "under");
    assert(r.length == 0);

    // since = latest: 0 件
    body_ = srv.query(2, 0, "");
    r = BinaryReader(body_);
    assert(r.read!ulong == 2 && r.read!uint == 0 && r.read!uint == 0 && r.length == 0);

    // 未知のコントローラ: bit2．待たない
    body_ = srv.query(2, 5000, "NOSUCH");
    r = BinaryReader(body_);
    assert(r.read!ulong == 2 && r.read!uint == 4);

    // 既知のコントローラ（スレッド 0 本）: 待たずに戻る
    body_ = srv.query(2, 5000, "TEST");
    r = BinaryReader(body_);
    assert(r.read!ulong == 2 && r.read!uint == 0);

    // スレッドを持つコントローラ：一時停止中は上限で戻って bit0．再開すれば bit0 なし（上限を大きくした問い合わせが，再開後の完了を待つ）
    {
        srv.thrCtrl.pauseDeviceThreads();
        scope(exit) srv.thrCtrl.resumeDeviceThreads();   // 失敗しても止めたままにしない
        auto t0 = MonoTime.currTime;
        body_ = srv.query(2, 100, "THR");
        r = BinaryReader(body_);
        assert(r.read!ulong == 2 && r.read!uint == 1);
        assert(MonoTime.currTime - t0 >= 100.msecs);
        srv.thrCtrl.resumeDeviceThreads();
        body_ = srv.query(2, 5000, "THR");
        r = BinaryReader(body_);
        assert(r.read!ulong == 2 && r.read!uint == 0);
    }

    // 2 本のうち 2 本目だけ止める：最初のスレッドしか待たない実装だと bit0 が立たない
    {
        srv.thr2Ctrl.threadList[1].pause();
        scope(exit) srv.thr2Ctrl.threadList[1].resume();
        body_ = srv.query(2, 100, "THR2");
        r = BinaryReader(body_);
        assert(r.read!ulong == 2 && r.read!uint == 1);
        srv.thr2Ctrl.threadList[1].resume();
        body_ = srv.query(2, 5000, "THR2");
        r = BinaryReader(body_);
        assert(r.read!ulong == 2 && r.read!uint == 0);
    }

    // 実行中のデバイスタスクが終わりぎわに記録した分も，待った後の読み出しに入る（待つ→読む の順）
    {
        errlog.resetForTest();
        srv.thrCtrl.threadList[0].invoke(function(ErrTestThread t) @nogc {
            Thread.sleep(200.msecs);
            errlog.report(ErrType.DEVICE_ERROR, "late", "reported at the end of a task");
        });
        body_ = srv.query(0, 5000, "THR");
        r = BinaryReader(body_);
        assert(r.read!ulong == 1 && r.read!uint == 0 && r.read!uint == 1);
        assert(r.read!ulong == 1);
        r.read!ulong; r.read!ulong;
        assert(r.read!uint == ErrType.DEVICE_ERROR);
    }

    // 取りこぼし: bit1
    errlog.resetForTest();
    auto tmp = new ErrRecord[ringSize];
    foreach(i; 0 .. 300) {
        errlog.report(1, "a", "m");
        ulong l; bool lost;
        errlog.readSince(i, tmp[], l, lost);      // 読み済みにして，まとめられないようにする
    }
    body_ = srv.query(0, 0, "");
    r = BinaryReader(body_);
    assert(r.read!ulong == 300 && r.read!uint == 2 && r.read!uint == 256);
}


unittest // 最大長の出どころとメッセージで 256 件：respMax の見積りを通す
{
    ErrTestServer srv;
    srv.start(8084, ifaceVersionErr1);
    scope(exit) srv.stopAndJoin();
    ubyte[1] sb;
    assert(srv.client.receive(sb[]) == 1 && sb[0] == 'S');

    errlog.resetForTest();
    char[100] src = 'x';
    char[300] msg = 'y';
    foreach(i; 0 .. ringSize) {
        src[98] = cast(char)('a' + i / 16);     // 64 バイトで切られた後は同じ．全体では違うのでまとめられない
        src[99] = cast(char)('a' + i % 16);
        errlog.report(1, src[], msg[]);
    }
    auto body_ = srv.query(0, 0, "");
    enum perRecord = 32 + 2 + sourceMax + 2 + messageMax;
    assert(body_.length == 16 + ringSize * perRecord);
    auto r = BinaryReader(body_);
    assert(r.read!ulong == ringSize && r.read!uint == 0 && r.read!uint == ringSize);
    foreach(i; 0 .. ringSize) {
        assert(r.read!ulong == i + 1);
        r.read!ulong; r.read!ulong; r.read!uint; r.read!uint;
        assert(r.read!ushort == sourceMax && r.readArray!char(sourceMax) == src[0 .. sourceMax]);
        assert(r.read!ushort == messageMax && r.readArray!char(messageMax) == msg[0 .. messageMax]);
    }
    assert(r.length == 0);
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


unittest // 例外でコマンドが失敗したら COMMAND_REJECTED を記録し，接続は今までどおり切る（#15 Q7）
{
    ErrTestServer srv;
    srv.start(8085, ifaceVersionErr1);
    scope(exit) srv.stopAndJoin();
    ubyte[1] s;
    assert(srv.client.receive(s[]) == 1 && s[0] == 'S');

    errlog.resetForTest();
    srv.send("THROW", [cast(ubyte)1]);
    ubyte[1] b;
    assert(srv.client.receive(b[]) == 0);    // サーバが接続を閉じた
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, "THROW", "boom from controller") == 1);
}


unittest // 本数の足りない送信信号は断られるが，接続は切れず，同じ接続の次の命令が正しく答えられる（#15 Q8）
{
    import controller.cyclictx;
    import device : ILoopTransmitter, IDevice;
    import types : StreamerElementType;
    import std.complex : Complex;
    alias C = Complex!float;

    class MiniTx : ILoopTransmitter!C
    {
        size_t cntSet;
        string nameImpl() shared const @nogc { return "MiniTx"; }
        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexFloat32; }
        shared(IDevice) device() shared @nogc { return null; }
        size_t numChannelImpl() shared const @nogc { return 2; }
        void setLoopTransmitSignal(scope const C[][] signal, scope const(ubyte)[] q) { ++cntSet; }
        void startLoopTransmit(scope const(ubyte)[] q) {}
        void stopLoopTransmit(scope const(ubyte)[] q) {}
        void performLoopTransmit(scope const(ubyte)[] q) { Thread.sleep(1.msecs); }
    }

    auto tx = new CyclicTXController!C();
    auto mini = new MiniTx;
    tx.setup("TXC", [cast(IStreamer) mini], null);
    tx.spawnDeviceThreads();
    scope(exit) tx.killDeviceThreads(2.seconds);

    ErrTestServer srv;
    srv.txCtrl = tx;
    srv.start(8086, ifaceVersionErr1);
    scope(exit) srv.stopAndJoin();
    ubyte[1] s;
    assert(srv.client.receive(s[]) == 1 && s[0] == 'S');

    errlog.resetForTest();
    // 2 チャネルのストリーマに信号を 1 本
    ubyte[] m = new ubyte[8];
    m ~= [cast(ubyte)0b00010000];
    ulong[1] one = [1];
    m ~= cast(ubyte[]) one[];
    C[1] sig = [C(1, 1)];
    m ~= cast(ubyte[]) sig[];
    srv.send("TXC", m);
    // 同じ接続で，サンプル型の取得
    srv.send("TXC", new ubyte[8] ~ [cast(ubyte)0b00010110]);
    auto n = srv.client.rawReadValue!ulong().get;
    assert(n == "ComplexFloat32".length);
    auto str = new ubyte[cast(size_t)n];
    assert(srv.client.rawReadBuffer(str) == n);
    assert(cast(char[]) str == "ComplexFloat32");
    assert(errlog.testCount(ErrType.TX_SIGNAL_REJECTED, "TXC", "expected 2 signals, got 1") == 1);
    assert(mini.cntSet == 0);
}


// 普通の命令が（つなぎ直した接続で）届くことを確かめる
version(unittest)
private void assertCommandArrives(ref ErrTestServer srv, ushort port)
{
    srv.client.close();
    atomicStore(srv.ctrl.got, false);
    srv.connect(port, ifaceVersion);
    srv.send("TEST", [cast(ubyte)7]);
    foreach(i; 0 .. 500) {
        if(atomicLoad(srv.ctrl.got)) break;
        Thread.sleep(10.msecs);
    }
    assert(atomicLoad(srv.ctrl.got) && srv.ctrl.copiedMessage == [cast(ubyte)7]);
}


unittest // 上限を超える msglen は，本体を読まずに断って切る．待ち受けは開き直さない（#25 U1）
{
    ErrTestServer srv;
    srv.start(8087, ifaceVersion);
    scope(exit) srv.stopAndJoin();

    foreach(len; [maxMsgLen + 1, ulong.max]) {
        errlog.resetForTest();
        srv.client.rawWriteValue!ushort(4);
        srv.client.rawWriteBuffer(cast(const(ubyte)[])"TEST");
        srv.client.rawWriteValue!ulong(len);
        ubyte[1] b;
        assert(srv.client.receive(b[]) == 0);    // サーバが接続を閉じた
        assert(errlog.testCount(ErrType.COMMAND_REJECTED, "TEST", "Message too large") == 1);
        const t0 = MonoTime.currTime;
        srv.assertCommandArrives(8087);
        assert(MonoTime.currTime - t0 < 3.seconds);     // 休みに入っていない
    }
}


unittest // Error で待ち受けが開き直されても，接続を受け付けるたびに回数が戻るので，11 回目でも終わらない（#25 U2）
{
    ErrTestServer srv;
    srv.retryInterval = 10.msecs;
    srv.start(8088, ifaceVersionErr1);
    scope(exit) srv.stopAndJoin();
    ubyte[1] b;
    assert(srv.client.receive(b[]) == 1 && b[0] == 'S');

    foreach(i; 0 .. 11) {
        srv.send("ERR", [cast(ubyte)1]);
        assert(srv.client.receive(b[]) == 0);    // Error で接続が切れた
        // 開き直した待ち受けが版数に応えること．サーバは待ち受けを閉じる前の短い間，接続を受けて RST を返すことがあるので，
        // 'S' が届くまでを一つの試行とし，期限まで接続からやり直す
        immutable deadline = MonoTime.currTime + 10.seconds;
        while(true) {
            srv.client.close();
            bool ok;
            try {
                srv.connect(8088, ifaceVersionErr1);
                ok = srv.client.receive(b[]) == 1 && b[0] == 'S';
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
    srv.start(8089, ifaceVersion);
    scope(exit) srv.stopAndJoin();

    errlog.resetForTest();
    srv.send("BIG", [cast(ubyte)1]);
    // 読まずに待つ．サーバは 64 MiB を送りきれず，時間切れで切る
    foreach(i; 0 .. 100) {
        if(errlog.testCount(ErrType.COMMAND_REJECTED, "BIG", "Send to the client timed out") == 1) break;
        Thread.sleep(100.msecs);
    }
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, "BIG", "Send to the client timed out") == 1);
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
    srv.start(8091, ifaceVersion);
    scope(exit) srv.stopAndJoin();

    errlog.resetForTest();
    srv.send("BIG", [cast(ubyte)1]);
    Thread.sleep(500.msecs);        // サーバが送信の途中で詰まるのを待つ
    atomicStore(srv.stop, true);
    immutable t0 = MonoTime.currTime;
    foreach(i; 0 .. 200) {
        if(errlog.testCount(ErrType.COMMAND_REJECTED, "BIG", "Send aborted: server is shutting down") == 1) break;
        Thread.sleep(100.msecs);
    }
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, "BIG", "Send aborted: server is shutting down") == 1);
    assert(MonoTime.currTime - t0 < 30.seconds);     // 60 秒の時間切れではない
}


unittest // 少しずつでも読んでいれば，合計が時間切れより長くなっても切られない（#25 U4）
{
    ErrTestServer srv;
    srv.sendTimeout = 2.seconds;
    srv.start(8090, ifaceVersion);
    scope(exit) srv.stopAndJoin();

    errlog.resetForTest();
    const t0 = MonoTime.currTime;
    srv.send("BIG", [cast(ubyte)1]);
    auto b = new ubyte[1 << 20];
    size_t got;
    while(got < BigWriteController.total) {
        Thread.sleep(100.msecs);
        immutable n = srv.client.receive(b[]);     // 受信側の時間切れは 3 秒
        assert(n > 0);
        got += n;
    }
    assert(got == BigWriteController.total);
    assert(MonoTime.currTime - t0 > srv.sendTimeout);   // 転送全体は時間切れより長い．進みが無い時間だけが数えられる
    assert(errlog.testCount(ErrType.COMMAND_REJECTED, "BIG") == 0);
}
