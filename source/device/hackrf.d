module device.hackrf;

import std.json;
import std.stdio;
import std.string;

import libhackrf;
import device;
import types;
import utils : UniqueArray;
import multithread;
import core.atomic : atomicLoad, atomicStore, atomicOp;
import errlog : report, reportf, ErrType;


shared bool HACKRF_IS_INITIALIZED = false;


shared static ~this()
{
    if(HACKRF_IS_INITIALIZED) {
        hackrf_exit();
    }
}


void initHackRF()
{
    synchronized {
        if(!HACKRF_IS_INITIALIZED) {
            auto ret = hackrf_init();
            enforceHackRFError(ret, "hackrf_init failed.");
            HACKRF_IS_INITIALIZED = true;
        }
    }
}


private
void enforceHackRFError(int flag, string msg, string file = __FILE__, int line = __LINE__)
{
    if(flag != hackrf_error.HACKRF_SUCCESS) {
        import std.conv : to;
        auto errorName = hackrf_error_name(cast(hackrf_error) flag).fromStringz().to!string;
        throw new Exception(msg ~ "\n HackRF error name: " ~ errorName, file, line);
    }
}


// エラー記録簿への記録。コールバックはlibusbのスレッドで動くので、@nogc nothrowの経路だけを使う。
// 高い頻度で起きるもの（overflow、underflow）は固定の文面にして、記録簿でまとめられるようにする。
private:

void reportHackRFCallFailure(const(char)[] source, const(char)* func, int ret) @nogc nothrow
{
    // hackrf_error_name(LIBUSB)はプロセスで共有するlast_libusb_errorを読むので、別の装置の原因が混ざる。固定の名前にする
    const(char)* name = ret == hackrf_error.HACKRF_ERROR_LIBUSB ? "HACKRF_ERROR_LIBUSB" : hackrf_error_name(cast(hackrf_error) ret);
    reportf(ErrType.DEVICE_ERROR, source, "%s failed: %s (%d)", func, name, ret);
}

void reportHackRFRxOverflow(const(char)[] source) @nogc nothrow
{
    report(ErrType.RX_OVERFLOW, source, "RX queue full; samples dropped");
}

void reportHackRFTxUnderflow(const(char)[] source) @nogc nothrow
{
    report(ErrType.TX_UNDERFLOW, source, "no samples to transmit; zeros sent");
}

public:

class HackRF : IDevice
{
    this(){}


    void construct()
    {
        initHackRF();
    }


    void destruct(){}


    string nameImpl() shared @nogc const { return _name; }


    void setup(string name, JSONValue[string] configJSON)
    {
        _name = name;
        _mode = parseMode(name, configJSON["mode"].get!string);

        writefln("HackRF device setup: %s", _name);

        // デバイスのオープン
        writefln("Try to open HackRF device by serial: %s ...", configJSON["serial"].get!string);
        hackrf_open_by_serial(configJSON["serial"].get!string.toStringz(), &_device)
            .enforceHackRFError("hackrf_open_by_serial failed.");
        writefln("HackRF device %s is opened as %s mode...", configJSON["serial"].get!string, _mode == HackRFMode.TX ? "TX" : "RX");
        
        // デバイスのサンプリングレートの設定
        hackrf_set_sample_rate(_device, configJSON["rate"].get!double)
            .enforceHackRFError("hackrf_set_sample_rate failed.");
        writefln("\tsample rate set: %s", configJSON["rate"].get!double);

        // baseband_filter_bandwidthの設定
        if(auto p = "bw" in configJSON) {
            hackrf_set_baseband_filter_bandwidth(_device, cast(uint) p.get!double)
                .enforceHackRFError("hackrf_set_baseband_filter_bandwidth failed.");
            writefln("\tbaseband filter bandwidth set: %s", p.get!double);
        }

        // ハードウェア同期モードの設定
        if(auto p = "HW_sync" in configJSON) {
            hackrf_set_hw_sync_mode(_device, p.get!bool ? 1 : 0)
                .enforceHackRFError("hackrf_set_hw_sync_mode failed.");
            writefln("\thardware sync mode set: %s", p.get!bool);
        }

        // 周波数の設定
        hackrf_set_freq(_device, cast(ulong) configJSON["freq"].get!double)
            .enforceHackRFError("hackrf_set_freq failed.");
        writefln("\tfrequency set: %s", cast(ulong) configJSON["freq"].get!double);

        // RF段のアンプを使うかどうかの設定(bool)
        if(auto p = "useRFAmp" in configJSON) {
            hackrf_set_amp_enable(_device, p.get!bool)
                .enforceHackRFError("hackrf_set_amp_enable failed.");
            writefln("\tRF amplifier set: %s", p.get!bool);
        }

        if(auto p = "useANTPwr" in configJSON) {
            hackrf_set_antenna_enable(_device, p.get!bool)
                .enforceHackRFError("hackrf_set_antenna_enable failed.");
            writefln("\tantenna power set: %s", p.get!bool);
        }

        if(auto p = "gain" in configJSON) {
            if(_mode == HackRFMode.TX) {
                hackrf_set_txvga_gain(_device, p.get!uint)
                    .enforceHackRFError("hackrf_set_txvga_gain failed.");
                writefln("\tTX VGA gain set: %s", p.get!uint);
            } else {
                hackrf_set_lna_gain(_device, p.get!uint)
                    .enforceHackRFError("hackrf_set_lna_gain failed.");
                writefln("\tRX LNA gain set: %s", p.get!uint);
            }
        }

        // clkoutの設定
        if(auto p = "clkout" in configJSON) {
            hackrf_set_clkout_enable(_device, p.get!bool ? 1 : 0)
                .enforceHackRFError("hackrf_set_clkout_enable failed.");
            writefln("\tclkout set: %s", p.get!bool);
        }

        if(auto p = "bufferSize" in configJSON) {
            _bufferSize = cast(size_t) p.get!ulong;
            writefln("\tbuffer size set: %s", _bufferSize);
            if(_mode == HackRFMode.TX && _bufferSize < 1024)
                writefln("\tTX buffer size is raised to 1024");
        } else {
            writefln("\tdefault buffer size: %s", _bufferSize);
        }
    }


    IStreamer makeStreamer(string[] args) shared
    {
        if(_mode == HackRFMode.TX) {
            return new HackRFTxStreamerImpl!(ComplexInt!byte)(_name, this, _bufferSize);
        } else {
            return new HackRFRxStreamerImpl!(ComplexInt!byte)(_name, this, _bufferSize);
        }
    }


    // HackRFには設定できる値が無い。@alldevsへの一斉送信で毎回警告が出ないよう、記録せず何もしない
    void setParam(const(char)[] key, const(char)[] value, scope const(ubyte)[] optArgs) shared @nogc {}
    UniqueArray!char getParam(const(char)[] key, scope const(ubyte)[] optArgs) shared @nogc { return typeof(return).init; }
    void query(scope const(ubyte)[] optArgs, scope void delegate(scope const(ubyte)[]) writer) shared @nogc {}


    private hackrf_device* _handler() @nogc
    {
        return _device;
    }


  private:
    hackrf_device* _device;
    string _name;
    HackRFMode _mode;
    size_t _bufferSize = 128*1024;

    enum HackRFMode
    {
        TX, RX
    }


    // "TX"と"RX"以外は断る。"tx"がRXとして動いて、意図しない装置が送信しないようにするため
    static HackRFMode parseMode(string name, string mode)
    {
        if(mode == "TX") return HackRFMode.TX;
        if(mode == "RX") return HackRFMode.RX;
        throw new Exception(format("HackRF device '%s': \"mode\" must be \"TX\" or \"RX\", got \"%s\"", name, mode));
    }



    static class HackRFTxStreamerImpl(C) : IStreamer, IBurstTransmitter!C, ILoopTransmitter!C
    {
        this(string name, shared(HackRF) dev, size_t bufferSize = 32*1024)
        {
            _name = name;
            _dev = dev;
            // 開始時の4回のコールバックへ256サンプル以上ずつ配るため、下限は1024
            _queue = new LockFreeSPSCQueue!C(bufferSize < 1024 ? 1024 : bufferSize);
        }


        shared(IDevice) device() shared @nogc { return _dev; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        string nameImpl() shared @nogc const { return _name; }


        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexInt8; }


        void beginBurstTransmit(scope const(ubyte)[] q) @nogc
        {
            // 時刻つきの開始には対応しない。sync()が全送信に付けるので、記録せずに無視してすぐ開始する
            _firstTransmit = true;
            atomicStore(_started, false);
            atomicStore(_prefill, 0);

            // キューに溜まっているすべてのデータを消す
            // まだ送信していない状態なので，cast()で型を変換してunsharedな関数を呼び出しても良い
            (cast() _queue).clear();
        }


        void endBurstTransmit(scope const(ubyte)[] q) @nogc
        {
            // 開始前（転送が組まれていない）のhackrf_stop_txはERROR_OTHERを返すので呼ばない
            if(atomicLoad(_started)) {
                synchronized(_dev) {
                    auto ret  = hackrf_stop_tx((cast() _dev)._handler());
                    if(ret != hackrf_error.HACKRF_SUCCESS) {
                        printf("hackrf_stop_tx failed\n");
                        reportHackRFCallFailure(_name, "hackrf_stop_tx", ret);
                    }
                }
            }

            // enforceHackRFError(ret, "hackrf_stop_tx failed.");
            atomicStore(_started, false);
            _firstTransmit = false;
        }


        void burstTransmit(scope const C[][] signal, scope const(ubyte)[] q, scope size_t[] txsamples) @nogc
        in(signal.length == 1, "signal must be a single channel signal")
        in(q.length == 0, "additional arguments is not supported")
        in(txsamples.length == 1, "txsamples must be a single element array")
        {
            txsamples[] = _queue.push(signal[0]);
            if(txsamples[0] == 0) {
                import core.thread;
                Thread.yield();
            }

            // {
            //     foreach(i; 0 .. txsamples[0]) {
            //         printf("HackRF-TX: Sample %d, Re: %d, Im: %d\n", 
            //             cast(int) i, cast(int) signal[0][i].re, cast(int) signal[0][i].im);
            //     }
            // }

            // 最初の送信時にコールバックを登録
            // 待ち行列が満ちてから開始する（開始時の4回のコールバックは呼び出したスレッドで走り、その間は誰も積めない）
            if(_firstTransmit && _queue.filled) {
                synchronized(_dev) {
                    // 開始時の4回は待ち行列の1/4ずつ（256の倍数）を取る
                    atomicStore(_initChunk, (_queue.length / 4) & ~cast(size_t) 255);
                    // libhackrf v2022.09.1以降のhackrf_start_txは、転送を投入する前に、呼び出したスレッドでコールバックをTRANSFER_COUNT(4)回呼ぶ。
                    // その4回を数えて先行充填と見分ける（_startedは戻った後に立つので、投入後の最初の完了コールバックと区別できない）
                    atomicStore(_prefill, 4);
                    auto ret = hackrf_start_tx((cast() _dev)._handler(), &HackRFTxStreamerImpl.burstTransmitCallback, cast(void*) this);
                    printf("HackRF-TX: Start burst transmit...\n");
                    // enforceHackRFError(ret, "hackrf_start_tx failed.");
                    if(ret != hackrf_error.HACKRF_SUCCESS) {
                        printf("hackrf_start_tx failed\n");
                        reportHackRFCallFailure(_name, "hackrf_start_tx", ret);
                        // 自動ではやり直さない（LoopByBurstの位置が進んでおり、信号の途中から送ってしまう）。停止→開始で初期化される。
                        // 既知の制限：libhackrfは投入の途中で失敗するとtransfers_setupが偽のまま残り、hackrf_stop_txでも投入済みの転送を取り消せない
                        atomicStore(_prefill, 0);
                        _firstTransmit = false;
                    } else {
                        _firstTransmit = false;
                        atomicStore(_started, true);   // endBurstTransmitがhackrf_stop_txを呼ぶかどうかの判断にだけ使う
                    }
                }
            }


            import core.stdc.stdio : fflush, stdout;
            fflush(stdout);
        }


        mixin LoopByBurst!C;


      private:
        string _name;
        shared(HackRF) _dev;
        shared(LockFreeSPSCQueue!C) _queue;
        bool _isRunning = false;
        bool _firstTransmit = false;
        shared bool _started = false;   // hackrf_start_txが成功して戻った後（停止でhackrf_stop_txを呼ぶ判断にだけ使う）
        shared size_t _initChunk;       // 先行充填のコールバックが取る量の上限（サンプル数）
        shared size_t _prefill;         // 先行充填の残り回数（開始の直前に4。1以上なら先行充填で、underflowを記録しない）


        extern(C) static int burstTransmitCallback(hackrf_transfer* transfer)
        {
            shared(HackRFTxStreamerImpl) self = cast(shared(HackRFTxStreamerImpl)) transfer.tx_ctx;


            // 256サンプル（512バイト）の倍数だけ取る。半端はlibhackrfがゼロで埋めてしまうので、待ち行列に残して次の回に続ける
            immutable bufSamples = transfer.buffer_length / C.sizeof;
            immutable prefilling = atomicLoad(self._prefill) > 0;
            if(prefilling) atomicOp!"-="(self._prefill, 1);
            immutable cap = !prefilling ? bufSamples : (atomicLoad(self._initChunk) < bufSamples ? atomicLoad(self._initChunk) : bufSamples);
            size_t tryCount = 0;
            size_t numSamples = 0;
            while(numSamples == 0 && tryCount < 1000) {
                immutable avail = self._queue.lengthAcquire;
                immutable n = (avail < cap ? avail : cap) & ~cast(size_t) 255;
                if(n > 0) {
                    numSamples = self._queue.pop(cast(C[])transfer.buffer[0 .. n * C.sizeof]);
                    transfer.valid_length = cast(int) (numSamples * C.sizeof);
                } else {
                    import core.thread;
                    Thread.yield();
                }

                ++tryCount;
            }

            // printf("HackRF-TX: Transmitting %d samples...\n", cast(int) numSamples);
            // printf("HackRF-TX: %d buffer is valid.\n", cast(int) transfer.valid_length);
            if(numSamples == 0) {
                printf("HackRF-TX: No samples to transmit...\n");
                if(!prefilling)
                    reportHackRFTxUnderflow(cast(const(char)[]) self._name);
                printf("HackRF-TX: Fill zeros to the buffer.\n");
                // 送信するサンプルがない場合は，バッファをゼロで埋める
                // これをしないと，HackRFが今後一切callbackを呼ばなくなるみたい
                transfer.buffer[0 .. transfer.buffer_length] = 0;
                transfer.valid_length = transfer.buffer_length;
            }

            // if(numSamples > 8) {
            //     foreach(i; 0 .. 8) {
            //         printf("Re: %d, Im: %d\n", 
            //             cast(int) transfer.buffer[i * 2], cast(int) transfer.buffer[i * 2 + 1]);
            //     }
            // }

            import core.stdc.stdio : fflush, stdout;
            fflush(stdout);
            return 0;
        }
    }


    static class HackRFRxStreamerImpl(C) : IStreamer, IContinuousReceiver!C
    {
        this(string name, shared(HackRF) dev, size_t bufferSize)
        {
            _name = name;
            _dev = dev;
            _queue = new LockFreeSPSCQueue!C(bufferSize);
        }


        shared(IDevice) device() shared @nogc { return _dev; }
        size_t numChannelImpl() shared const @nogc { return 1; }
        string nameImpl() shared @nogc const { return _name; }


        StreamerElementType elementTypeImpl() shared @nogc { return StreamerElementType.ComplexInt8; }


        void startContinuousReceive(scope const(ubyte)[] optArgs) @nogc
        {
            // バッファに溜まっているすべてのデータを消す
            // まだ受信していない状態なので，cast()で型を変換してunsharedな関数を呼び出しても良い
            (cast() _queue).clear();

            printf("HackRF-RX: Start continuous receive...\n");

            // 受信開始
            synchronized(_dev) {
                auto ret = hackrf_start_rx((cast() _dev)._handler(), &HackRFRxStreamerImpl.continuousReceiveCallback, cast(void*) this);
                // enforceHackRFError(ret, "hackrf_start_rx failed.");
                if(ret != hackrf_error.HACKRF_SUCCESS) {
                    printf("hackrf_start_rx failed\n");
                    reportHackRFCallFailure(_name, "hackrf_start_rx", ret);
                }
            }
        }


        void stopContinuousReceive(scope const(ubyte)[] optArgs) @nogc
        {
            synchronized(_dev) {
                auto ret = hackrf_stop_rx((cast() _dev)._handler());
                // enforceHackRFError(ret, "hackrf_stop_rx failed.");
                if(ret != hackrf_error.HACKRF_SUCCESS) {
                    printf("hackrf_stop_rx failed\n");
                    reportHackRFCallFailure(_name, "hackrf_stop_rx", ret);
                }
            }
        }


        void singleReceive(scope C[][] buffers, scope const(ubyte)[] optArgs, scope size_t[] rxsamples) @nogc
        in(buffers.length == 1, "buffers must be a single channel buffer")
        in(buffers.length == 1, "rxsamples must be a single element array")
        {
            rxsamples[] = _queue.pop(buffers[0]);
        }


      private:
        string _name;
        shared(HackRF) _dev;
        shared(LockFreeSPSCQueue!C) _queue;

        extern(C) static int continuousReceiveCallback(hackrf_transfer* transfer)
        {
            shared(HackRFRxStreamerImpl) self = cast(shared(HackRFRxStreamerImpl)) transfer.rx_ctx;
            
            C[] samplebuffer;
            samplebuffer = cast(C[]) transfer.buffer[0 .. transfer.valid_length];
            
            size_t numRx = 0;
            size_t tryCount = 0;
            while(samplebuffer.length && tryCount < 1000) {
                size_t num = self._queue.push(samplebuffer);
                samplebuffer = samplebuffer[num .. $];
                numRx += num;

                if(samplebuffer.length > 0) {
                    import core.thread;
                    Thread.yield();
                    ++tryCount;
                }
            }

            if(samplebuffer.length != 0) {
                printf("HackRF-RX: Received %d samples, but only %d samples are stored in the queue.\n", 
                    cast(int) (transfer.valid_length / C.sizeof), cast(int) numRx);
                reportHackRFRxOverflow(cast(const(char)[]) self._name);
            }

            return 0;
        }
    }
}


// 記録の文面と、コールバックの記録の経路。ハードウェアは使わない（待ちは1000回のyieldで終わる）
unittest
{
    import errlog : resetForTest, testCount;
    import std.string : fromStringz;

    resetForTest();
    reportHackRFCallFailure("hrf", "hackrf_start_rx", hackrf_error.HACKRF_ERROR_BUSY);
    assert(testCount(ErrType.DEVICE_ERROR, "hrf", "hackrf_start_rx failed: ") == 1);
    assert(testCount(ErrType.DEVICE_ERROR, "hrf", "hackrf_start_rx failed: " ~ hackrf_error_name(hackrf_error.HACKRF_ERROR_BUSY).fromStringz) == 1);
    // LIBUSBは固定の名前（hackrf_error_nameを呼ばない）
    reportHackRFCallFailure("hrf2", "hackrf_stop_rx", hackrf_error.HACKRF_ERROR_LIBUSB);
    assert(testCount(ErrType.DEVICE_ERROR, "hrf2", "hackrf_stop_rx failed: HACKRF_ERROR_LIBUSB (") == 1);
    // 同じ失敗は1件にまとまる
    reportHackRFCallFailure("hrf", "hackrf_start_rx", hackrf_error.HACKRF_ERROR_BUSY);
    assert(testCount(ErrType.DEVICE_ERROR, "hrf", "hackrf_start_rx failed: ") == 2);
}

unittest // RX: 待ち行列が満杯のとき RX_OVERFLOW が固定の文面で1件にまとまる
{
    import errlog : resetForTest, testCount;
    alias C = ComplexInt!byte;
    alias Rx = HackRF.HackRFRxStreamerImpl!C;

    resetForTest();
    auto rx = cast(shared) new Rx("hrf", null, 4);   // キューは4サンプル
    ubyte[16] raw;
    hackrf_transfer t;
    t.buffer = raw.ptr;
    t.buffer_length = 16;
    t.valid_length = 8;   // 4サンプルで満杯になる
    t.rx_ctx = cast(void*) rx;

    assert(Rx.continuousReceiveCallback(&t) == 0);
    assert(testCount(ErrType.RX_OVERFLOW, "hrf") == 0);
    assert(Rx.continuousReceiveCallback(&t) == 0);
    assert(Rx.continuousReceiveCallback(&t) == 0);
    assert(testCount(ErrType.RX_OVERFLOW, "hrf", "RX queue full; samples dropped") == 2);
}

unittest // TX: 送るサンプルが無いとき TX_UNDERFLOW が記録され、バッファはゼロで埋まる
{
    import errlog : resetForTest, testCount;
    alias C = ComplexInt!byte;
    alias Tx = HackRF.HackRFTxStreamerImpl!C;

    resetForTest();
    auto tx = cast(shared) new Tx("hrf", null);
    ubyte[16] raw = 0xff;
    hackrf_transfer t;
    t.buffer = raw.ptr;
    t.buffer_length = 16;
    t.tx_ctx = cast(void*) tx;

    // hackrf_start_txの先行充填（4回）では記録しない
    atomicStore(tx._prefill, 4);
    foreach(k; 0 .. 4) {
        assert(Tx.burstTransmitCallback(&t) == 0);
        assert(t.valid_length == 16);
        foreach(bb; raw) assert(bb == 0);
        raw[] = 0xff;
    }
    assert(testCount(ErrType.TX_UNDERFLOW, "hrf") == 0);

    // 5回目以降（投入後の完了コールバック。_startedが立つ前でも）は記録する
    assert(Tx.burstTransmitCallback(&t) == 0);
    assert(Tx.burstTransmitCallback(&t) == 0);
    assert(testCount(ErrType.TX_UNDERFLOW, "hrf", "no samples to transmit; zeros sent") == 2);
}


unittest // TX: 256サンプルの倍数だけ取り、半端は待ち行列に残して続きを出す
{
    import errlog : resetForTest, testCount;
    alias C = ComplexInt!byte;
    alias Tx = HackRF.HackRFTxStreamerImpl!C;

    resetForTest();
    auto tx = cast(shared) new Tx("hrf", null, 4096);
    auto buf = new ubyte[2 * 2048];
    hackrf_transfer t;
    t.buffer = buf.ptr;
    t.buffer_length = cast(int) buf.length;
    t.tx_ctx = cast(void*) tx;

    C[] sig = new C[1337];
    foreach(i, ref c; sig) { c.re = cast(byte) (i % 100 + 1); c.im = cast(byte) (i / 100 + 1); }
    assert(tx._queue.push(sig) == 1337);

    assert(Tx.burstTransmitCallback(&t) == 0);
    assert(t.valid_length == 1280 * 2);
    assert(cast(C[]) buf[0 .. 1280 * 2] == sig[0 .. 1280]);
    assert(tx._queue.length == 57);

    assert(tx._queue.push(sig[0 .. 199]) == 199);
    assert(Tx.burstTransmitCallback(&t) == 0);
    assert(t.valid_length == 256 * 2);
    assert(cast(C[]) buf[0 .. 57 * 2] == sig[1280 .. 1337]);   // 続きにゼロが入らない
    assert(cast(C[]) buf[57 * 2 .. 256 * 2] == sig[0 .. 199]);
    assert(testCount(ErrType.TX_UNDERFLOW, "hrf") == 0);
}

unittest // TX: 256サンプルに満たなければunderflow。バッファより多くても、バッファの分だけ取る
{
    import errlog : resetForTest, testCount;
    alias C = ComplexInt!byte;
    alias Tx = HackRF.HackRFTxStreamerImpl!C;

    resetForTest();
    auto tx = cast(shared) new Tx("hrf", null, 4096);
    auto buf = new ubyte[1024];
    buf[] = 0xff;
    hackrf_transfer t;
    t.buffer = buf.ptr;
    t.buffer_length = cast(int) buf.length;
    t.tx_ctx = cast(void*) tx;

    assert(tx._queue.push(new C[255]) == 255);
    assert(Tx.burstTransmitCallback(&t) == 0);
    assert(t.valid_length == 1024);
    foreach(b; buf) assert(b == 0);
    assert(testCount(ErrType.TX_UNDERFLOW, "hrf", "no samples to transmit; zeros sent") == 1);
    assert(tx._queue.length == 255);

    assert(tx._queue.push(new C[2048]) == 2048);
    assert(Tx.burstTransmitCallback(&t) == 0);
    assert(t.valid_length == 512 * 2);
    assert(tx._queue.length == 255 + 2048 - 512);
}

unittest // TX: 開始時は待ち行列の1/4ずつ取り、underflowを記録しない。bufferSizeが効く
{
    import errlog : resetForTest, testCount;
    alias C = ComplexInt!byte;
    alias Tx = HackRF.HackRFTxStreamerImpl!C;

    resetForTest();
    auto tx = cast(shared) new Tx("hrf", null, 1024);
    auto sig = new C[1024];
    foreach(i, ref c; sig) { c.re = cast(byte) (i % 100 + 1); c.im = 1; }
    assert(tx._queue.push(sig) == 1024 && tx._queue.filled);
    atomicStore(tx._initChunk, (tx._queue.length / 4) & ~cast(size_t) 255);
    assert(tx._initChunk == 256);
    atomicStore(tx._prefill, 4);

    auto buf = new ubyte[2 * 4096];
    hackrf_transfer t;
    t.buffer = buf.ptr;
    t.buffer_length = cast(int) buf.length;
    t.tx_ctx = cast(void*) tx;
    foreach(k; 0 .. 4) {
        assert(Tx.burstTransmitCallback(&t) == 0);
        assert(t.valid_length == 512);
        assert(cast(C[]) buf[0 .. 512] == sig[k * 256 .. (k + 1) * 256]);
    }
    assert(testCount(ErrType.TX_UNDERFLOW, "hrf") == 0);
    // 先行充填が終われば、空のコールバックは記録する
    assert(Tx.burstTransmitCallback(&t) == 0);
    assert(testCount(ErrType.TX_UNDERFLOW, "hrf") == 1);

    assert((cast(shared) new Tx("hrf", null, 4096))._queue.push(new C[5000]) == 4096);
    assert((cast(shared) new Tx("hrf", null, 10))._queue.push(new C[5000]) == 1024);
}

unittest // TX: onTime相当の引数でも開始しない（待ち行列が満ちるまで）。落ちない
{
    alias C = ComplexInt!byte;
    alias Tx = HackRF.HackRFTxStreamerImpl!C;

    auto tx = new Tx("hrf", null, 1024);
    ubyte[20] onTimeArgs;
    tx.beginBurstTransmit(onTimeArgs);
    auto sig = new C[1000];
    const(C)[][1] chs = [sig];
    size_t[1] n;
    tx.burstTransmit(chs[], null, n[]);   // 1000 < 1024: hackrf_start_txへ進めば_devがnullで落ちる
    assert(n[0] == 1000);
}

unittest // "mode"は"TX"か"RX"だけ
{
    alias M = HackRF.HackRFMode;
    assert(HackRF.parseMode("h", "TX") == M.TX);
    assert(HackRF.parseMode("h", "RX") == M.RX);
    foreach(bad; ["tx", "Rx", "", "TRX"]) {
        string msg;
        try HackRF.parseMode("HackRF_0", bad); catch(Exception e) msg = e.msg;
        assert(msg.length && msg.indexOf("HackRF_0") >= 0 && msg.indexOf("\"" ~ bad ~ "\"") >= 0);
    }
}
