module device;

import core.lifetime : forward;
import std.json;
import std.experimental.allocator.mallocator;
import std.experimental.allocator;
import utils : UniqueArray;
import types;


/// C++ の setup 系の関数（setupDevice，getTxStreamer など）は，失敗のとき null のハンドラを返し，理由をここで読む（cpp/errlog.hpp）．
/// 返す文字列は次の失敗まで有効．main スレッドだけが呼ぶ．
extern(C) const(char)* ezsdrLastSetupError() nothrow @nogc;


/// setParam の値（JSON）の読み取り（cpp/uhd_usrp/param_value.hpp）．D の unittest が確かめるための入口．UHD には触れない．
/// 成功なら 0（value と，対象の数。指定が無ければ 0）．断るなら 1 で，理由を err に NUL 終端で入れる
extern(C) int ezsdrParseParamValue(const(char)* key, const(char)* json, ulong jsonLen, const(char)* targetField,
                                   double* value, ulong* ntargets, char* err, ulong errCap) nothrow @nogc;


/// マザーボードの時刻がずれた装置の受信の予約し直し（cpp/uhd_usrp/rx_grid.hpp）を D の unittest が確かめるための入口．装置には触れない
extern(C) ulong ezsdrTestLatestTimeRearm(const(double)* times, ulong n, double margin, double* t1, double* skew,
                                         double lateAt, bool* lateCurrent) nothrow @nogc;


/// AsyncTaskPool::waitAll（cpp/asynctaskpool.hpp）の自己試験．D の unittest が呼ぶ．UHD には触れない．成功なら 1
extern(C) int ezsdrTestAsyncTaskPoolWaitAll() nothrow @nogc;


/// 場所と理由から，設定の不備のエラーを作る（"[EzSDR] Invalid config: " は app.d の main が付ける）
auto setupFailure(const(char)[] loc, const(char)[] reason)
{
    import settingfile : ConfigError;
    return new ConfigError((loc ~ ": " ~ (reason.length ? reason : "unknown error")).idup);
}


/// C++ が直前に置いた理由を読んで，場所を付けたエラーにする
auto lastSetupFailure(const(char)[] loc)
{
    import std.string : fromStringz;
    return setupFailure(loc, fromStringz(ezsdrLastSetupError()));
}


interface IDevice
{
    void construct();
    void destruct();
    void setup(string name, JSONValue[string] configJSON);

    string nameImpl() shared @nogc const;
    final string name() shared @nogc const { return this.nameImpl(); }
    final string name() @nogc const { return (cast(shared)this).nameImpl(); }

    IStreamer makeStreamer(string[] args) shared;
    void setParam(const(char)[] key, const(char)[] value, scope const(ubyte)[] optArgs) shared @nogc;
    UniqueArray!char getParam(const(char)[] key, scope const(ubyte)[] optArgs) shared @nogc;

    void query(scope const(ubyte)[] optArgs, scope void delegate(scope const(ubyte)[]) writer) shared @nogc;
}


interface IStreamer
{
    string nameImpl() shared @nogc const;
    final string name() shared @nogc const { return this.nameImpl(); }
    final string name() @nogc const { return (cast(shared)this).nameImpl(); }

    final size_t numChannel() shared @nogc const { return this.numChannelImpl(); }
    final size_t numChannel() @nogc const { return (cast(shared)this).numChannelImpl(); }
    size_t numChannelImpl() shared @nogc const;

    final StreamerElementType elementType() shared @nogc { return this.elementTypeImpl(); }
    final StreamerElementType elementType() @nogc { return (cast(shared)this).elementTypeImpl(); }
    StreamerElementType elementTypeImpl() shared @nogc;

    shared(IDevice) device() shared @nogc;
}


interface IBurstTransmitter(C) : IStreamer
{
    void beginBurstTransmit(scope const(ubyte)[] optArgs) @nogc;
    void endBurstTransmit(scope const(ubyte)[] optArgs) @nogc;
    void burstTransmit(scope const C[][] signal, scope const(ubyte)[] optArgs, scope size_t[] txsamples) @nogc;
}


interface IContinuousReceiver(C) : IStreamer
{
    void startContinuousReceive(scope const(ubyte)[] optArgs) @nogc;
    void stopContinuousReceive(scope const(ubyte)[] optArgs) @nogc;
    void singleReceive(scope C[][], scope const(ubyte)[] optArgs, scope size_t[] rxsamples) @nogc;
}


/// 受信の読みの先頭のサンプルの時刻を答えるストリーマー（任意．無ければ受信結果に時刻も抜けも付かない）
interface IRxTiming : IStreamer
{
    /// 直前の singleReceive で受け取った先頭のサンプルの刻み．時刻が無ければ false．サンプルを受け取った読みの直後に呼ぶ
    bool lastRxTick(double tickRate, out long tick) @nogc;
}


/// 時刻は持たないが，捨てたサンプルの数が分かるストリーマー（HackRF）．読みは捨てた位置をまたがない
interface IRxDropCounter : IStreamer
{
    /// 直前の singleReceive で受け取った先頭のサンプルの前で捨てた数（読むと消える）．unknown は，捨てた位置の控えが溢れた
    ulong takeDropped(out bool unknown) @nogc;

    /// サンプルのレート [S/s]（0 で埋める上限の秒数をサンプルに直す）．分からなければ 0（上限なし）
    double dropRate() @nogc;
}


/// 装置に録った結果の時刻（C++ の CaptureTime と同じ配置）．tps が 0 なら時刻は使えない
extern(C++) struct CaptureTime
{
    double tickRate;
    long originTick;
    long firstTick;
    uint tps;       /// 1 サンプルあたりの刻み
}


/// 名目の位置との差（刻み）を抜けのサンプル数にする（cpp/uhd_usrp/rx_grid.hpp）．負は時刻が後ろへ飛んだ
extern(C) long ezsdrGapSamples(long d, long tps) nothrow @nogc;
extern(C) int ezsdrTestGapSamples() nothrow @nogc;


unittest
{
    assert(ezsdrTestGapSamples() == 1);
}


/**
要求ごとに，受信開始の時刻（原点）からalignSizeサンプルの倍数の時刻から録る受信器（装置のDRAMに録るものなど）．
startContinuousReceiveは原点を決めるだけで，singleReceiveは使わない．
*/
interface IAlignedCaptureReceiver(C) : IContinuousReceiver!C
{
    size_t maxCaptureSamples() @nogc;

    /// buffersの長さ分を録って書き込む．失敗したらfalse
    bool alignedCapture(scope C[][] buffers, size_t alignSize, out CaptureTime time) @nogc;
}


/// 最初のサンプルが届いたときの情報（C++ の GridStart と同じ配置）
extern(C++) struct GridStart
{
    long actualTick;        /// 最初のサンプルの刻み．hasActual が偽なら不明
    long reservedTick;
    ulong k;
    double t0;
    double t1;
    uint attempt;
    bool hasActual;
}


/**
時刻つきの受信開始に間に合わなかったとき（late command），開始時刻t0からalignSizeサンプルの倍数だけ後の時刻に始め直せる受信器．
時刻なしで始めたときのt0は0とする．
*/
interface IGridRestartReceiver(C) : IContinuousReceiver!C
{
    /// 前回の呼び出し以降のsingleReceiveでlate commandが起きていたらtrue．読むと消える
    bool takeLate() @nogc;

    /// 止めて残りを捨てる．止められなかったらfalse（stopContinuousReceiveと違い，失敗を返す）
    bool stopForRegrid() @nogc;

    /// 格子の間隔（刻み）と刻みのレート．刻みのレートが出力のレートの整数倍でないなど，求められなければfalse．
    /// 同じスレッドの全ストリーマーでこの二つが等しいときだけ，共通のkで同じt1になる
    bool gridPeriod(size_t alignSize, out double tickRate, out long stepTicks) @nogc;

    /// 時刻つきの開始（予約し直しを含む）の後，最初のサンプルが届いていたらtrue．読むと消える
    bool takeFirstSample(out GridStart info) @nogc;

    /// t0 + k×alignSizeサンプルの時刻が，この装置の今の時刻からmarginSec秒以上先になる最小のk．求められなければulong.max
    ulong nextGridIndex(size_t alignSize, double marginSec) @nogc;

    /// t0 + k×alignSizeサンプルの時刻に受信開始を予約する．stopContinuousReceiveの後に呼ぶ．失敗したらfalse
    bool restartOnGrid(size_t alignSize, ulong k) @nogc;
}


/// 時刻の基準（v3.1 の設計 §1.7）．装置の型ではなく，設定で決まる
enum TimeBase : uint { none = 0, pps = 1, local = 2 }


/// UHD の get_time_source() の値が，外から入れた PPS でそろえられるものか
bool isPpsTimeSource(const(char)[] source) @nogc nothrow pure
{
    return source == "external" || source == "gpsdo" || source == "_external_";   // _external_ は N2x0 の外部の PPS
}


/// 装置の時刻の基準を，マザーボードごとの time source から決める．全部が外の PPS でそろえられるものなら pps，一つでも違えば local．
/// get は 1 を返せば buf に m 番目の time source（0 終端），0 は m 番目が無い，負は読めなかった（記録は get の中で行う）
TimeBase readTimeBase(scope int delegate(size_t m, char* buf, size_t len) @nogc get) @nogc
{
    import core.stdc.string : strlen;
    size_t m;
    for(; ; ++m) {
        char[64] buf = 0;
        immutable r = get(m, buf.ptr, buf.length);
        if(r < 0) return TimeBase.local;
        if(r == 0) break;
        if(!isPpsTimeSource(buf[0 .. strlen(buf.ptr)])) return TimeBase.local;
    }
    return m == 0 ? TimeBase.local : TimeBase.pps;
}


/// 時刻を持つ装置．持たない装置（HackRF）は実装しない
interface IClockDevice
{
    TimeBase timeBase() shared @nogc;

    /// 今の時刻（刻みと刻みのレート）．読めない（bladeRF で原点が決まる前など）ときは false
    bool timeNow(out long tick, out double tickRate) shared @nogc;

    /// 全マザーボードの今の時刻の最小と最大 [s]．読めないときは false（読み出しの失敗は記録する．bladeRF の原点が無いのは記録しない）
    bool timeRange(out double minSec, out double maxSec) shared @nogc;
}


/// 時刻 0 の時刻つきの開始を「指定なし」として扱うストリーマー（Replay 送信）
interface IZeroTimeIgnored {}


/// 信号の設定が失敗しても，前の信号を送れるままにすることがあるストリーマー
interface IKeepsSignal
{
    bool hasValidSignal() @nogc;
}


/// チャネルの周波数と利得を読み書きできるストリーマー（SET_PARAM・GET_PARAM）．channel はストリーマーの中の番号で，向きはストリーマーの向き．
/// 断る・失敗するときは，理由を記録して false
interface IParamChannel
{
    /// DESCRIBE の params と，SET_PARAM・GET_PARAM を受けるか
    bool hasParams(size_t channel) @nogc;

    /// freq が偽なら利得．actual は設定したあとに装置から読んだ値
    bool setChannelParam(size_t channel, bool freq, double value, out double actual) @nogc;

    bool getChannelParam(size_t channel, bool freq, out double value) @nogc;
}


/// C++ の hasChannelParam・channelParam（_handler）で IParamChannel を実装する
mixin template ParamByHandler()
{
    bool hasParams(size_t channel) @nogc { return .hasChannelParam(_handler, channel); }

    bool setChannelParam(size_t channel, bool freq, double value, out double actual) @nogc
    {
        return .channelParam(_handler, channel, freq, &value, &actual);
    }

    bool getChannelParam(size_t channel, bool freq, out double value) @nogc
    {
        return .channelParam(_handler, channel, freq, null, &value);
    }
}


/// チャネルのサンプルのレートが分かるストリーマー（DESCRIBE）
interface IChannelRate
{
    /// 分からなければ 0
    double channelRate(size_t channel);
}


unittest // 時刻の基準の判定
{
    foreach(s; ["external", "gpsdo", "_external_"]) assert(isPpsTimeSource(s));
    foreach(s; ["internal", "none", "mimo", "sfp0", "", "External", "unknown"]) assert(!isPpsTimeSource(s));

    static TimeBase of(string[] sources, bool fail = false)
    {
        return readTimeBase((size_t m, char* buf, size_t len) {
            if(m >= sources.length) return 0;
            if(fail && m == 1) return -1;
            buf[0 .. sources[m].length] = sources[m][];
            return 1;
        });
    }
    assert(of(["external", "gpsdo"]) == TimeBase.pps);
    assert(of(["_external_"]) == TimeBase.pps);
    assert(of(["external", "internal"]) == TimeBase.local);
    assert(of(["external", "newname"]) == TimeBase.local);
    assert(of(["external", "external"], true) == TimeBase.local);
    assert(of([]) == TimeBase.local);
}


interface ILoopTransmitter(C) : IStreamer
{
    void setLoopTransmitSignal(scope const C[][], scope const(ubyte)[] optArgs) @nogc;
    void startLoopTransmit(scope const(ubyte)[] optArgs) @nogc;
    void stopLoopTransmit(scope const(ubyte)[] optArgs) @nogc;
    void performLoopTransmit(scope const(ubyte)[] optArgs) @nogc;
}


mixin template LoopByBurst(C, size_t maxSlot = 32)
{
    import std.experimental.allocator.mallocator;
    import std.experimental.allocator;

    alias _alloc = Mallocator.instance;


    void setLoopTransmitSignal(scope const C[][] signals, scope const(ubyte)[] optArgs) @nogc
    in {
        assert(signals.length == this.numTxStream);
        // optArgs（検査を通った時刻のオプション）は無視する（docs/v3.md）
    }
    do {
        foreach(i; 0 .. signals.length) {
            if(_loopSignals[i].length != 0) {
                _alloc.dispose(cast(void[])_loopSignals[i]);
                _loopSignals[i] = null;
            }

            _loopSignals[i] = _alloc.makeArray!C(signals[i].length);
            _loopSignals[i][] = signals[i][];
            _doneSamples[i] = 0;    // 差し替えた信号は先頭から送る（古い位置は新しい長さを超えうる）
        }
    }


    void startLoopTransmit(scope const(ubyte)[] optArgs) @nogc
    {
        _doneSamples[] = 0;
        this.beginBurstTransmit(optArgs);
    }


    void stopLoopTransmit(scope const(ubyte)[] optArgs) @nogc
    {
        this.endBurstTransmit(optArgs);
    }


    void performLoopTransmit(scope const(ubyte)[] optArgs) @nogc
    {
        immutable size_t numCh = this.numChannel();

        // 信号が無い（長さ 0）と、下の剰余が 0 での割り算になる
        foreach(i; 0 .. numCh) if(_loopSignals[i].length == 0) return;

        C[][maxSlot] txsignals;
        foreach(i; 0 .. numCh) {
            txsignals[i] = _loopSignals[i][_doneSamples[i] ..  $];
        }

        size_t[maxSlot] dones;
        this.burstTransmit(txsignals[0 .. numCh], optArgs, dones[0 .. numCh]);

        _doneSamples[] += dones[];
        foreach(i; 0 .. numCh)
            _doneSamples[i] %= _loopSignals[i].length;
    }

  private:
    C[][maxSlot] _loopSignals;
    size_t[maxSlot] _doneSamples;
}


/// 全チャネルの長さが揃っていれば size_t.max，違えば長さがチャネル0と違う最初のチャネルの番号（0本と1本は揃っているとする）
size_t firstMismatchedChannel(C)(scope const C[][] signals) @nogc nothrow pure
{
    foreach(i; 1 .. signals.length)
        if(signals[i].length != signals[0].length) return i;
    return size_t.max;
}


/// Replay 送信で，再生中（playLen != 0）に長さの違う信号への差し替えを断るか（#34）．止まっているときは常に受ける
bool replayLengthChangeRejected(size_t playLen, size_t newLen) @nogc nothrow pure
{
    return playLen != 0 && newLen != playLen;
}


/// 開始後の再生中の長さ．有効な信号が無いとき（validLen == 0）は，停止に失敗して残った再生の長さを消さない
size_t playLenAfterStart(size_t playLen, size_t validLen) @nogc nothrow pure
{
    return validLen != 0 ? validLen : playLen;
}


/// 停止後の再生中の長さ．停止が失敗したら残す
size_t playLenAfterStop(size_t playLen, bool stopped) @nogc nothrow pure
{
    return stopped ? 0 : playLen;
}


unittest
{
    assert(playLenAfterStart(0, 8) == 8);
    assert(playLenAfterStart(0, 0) == 0);       // 有効な信号が無く，開始は C++ が断る
    assert(playLenAfterStart(8, 0) == 8);       // 停止に失敗した再生が残っている
    assert(playLenAfterStart(8, 4) == 4);
    assert(playLenAfterStop(8, true) == 0);
    assert(playLenAfterStop(8, false) == 8);
    // 停止の失敗 → 長さの違う設定は断られ続ける → 開始 → 停止の成功で戻る
    size_t p = playLenAfterStop(8, false);
    assert(replayLengthChangeRejected(p, 4));
    p = playLenAfterStart(p, 0);
    assert(replayLengthChangeRejected(p, 4));
    p = playLenAfterStop(p, true);
    assert(!replayLengthChangeRejected(p, 4));
}


unittest
{
    assert(!replayLengthChangeRejected(0, 8));      // 止まっている：どの長さも受ける
    assert(!replayLengthChangeRejected(0, 0));
    assert(!replayLengthChangeRejected(8, 8));      // 再生中で同じ長さ：その場で差し替える
    assert(replayLengthChangeRejected(8, 4));       // 短い
    assert(replayLengthChangeRejected(8, 16));      // 長い
    assert(replayLengthChangeRejected(8, 0));
}


unittest
{
    int[8] buf;
    const(int)[][3] s;
    assert(firstMismatchedChannel(s[0 .. 0]) == size_t.max);
    s[0] = buf[0 .. 4];
    assert(firstMismatchedChannel(s[0 .. 1]) == size_t.max);
    s[1] = buf[0 .. 4]; s[2] = buf[0 .. 4];
    assert(firstMismatchedChannel(s[]) == size_t.max);
    s[1] = buf[0 .. 2];
    assert(firstMismatchedChannel(s[0 .. 2]) == 1);
    s[1] = buf[0 .. 8];
    assert(firstMismatchedChannel(s[0 .. 2]) == 1);
    s[1] = buf[0 .. 4]; s[2] = buf[0 .. 6];
    assert(firstMismatchedChannel(s[]) == 2);
}


unittest
{
    // LoopByBurst：信号なし，差し替え，チャネルごとの周回
    static class Tx
    {
        mixin LoopByBurst!(int);
        size_t numTxStream;
        size_t[2] firstLen, nextDone;   // 直近の burstTransmit が受け取った長さ
        int[2] firstVal;
        size_t calls;
        size_t[2] sendN;                // 「送った」ことにする数

        size_t numChannel() const @nogc { return numTxStream; }
        void beginBurstTransmit(scope const(ubyte)[] o) @nogc {}
        void endBurstTransmit(scope const(ubyte)[] o) @nogc {}
        void burstTransmit(scope int[][] sigs, scope const(ubyte)[] o, scope size_t[] dones) @nogc
        {
            ++calls;
            foreach(i, s; sigs) {
                firstLen[i] = s.length;
                firstVal[i] = s[0];
                dones[i] = sendN[i] < s.length ? sendN[i] : s.length;
            }
        }
    }

    auto t = new Tx;
    t.numTxStream = 1;
    t.startLoopTransmit(null);
    t.performLoopTransmit(null);        // 信号なし：落ちず，送らない
    assert(t.calls == 0);

    t.sendN[0] = 5;
    {   // 正しい形の時刻のオプションは無視する（docs/v3.md．#41：以前は in 契約の assert に当たった）
        import std.array : appender;
        import device.addinfo : putOptArg, CommandTimeInfo;
        auto opt = appender!(ubyte[])();
        opt.putOptArg(CommandTimeInfo(123));
        t.setLoopTransmitSignal([[0, 1, 2, 3, 4, 5, 6, 7]], opt.data);
    }
    t.performLoopTransmit(null);
    assert(t.calls == 1 && t.firstLen[0] == 8);
    t.setLoopTransmitSignal([[10, 11, 12]], null);      // 位置 5 は新しい長さ 3 を超える
    t.performLoopTransmit(null);
    assert(t.firstLen[0] == 3 && t.firstVal[0] == 10);

    // 同じ長さへの差し替えでも，周回の途中（位置 2）から先頭へ戻る
    t.sendN[0] = 2;
    t.setLoopTransmitSignal([[20, 21, 22]], null);
    t.performLoopTransmit(null);
    assert(t.firstLen[0] == 3 && t.firstVal[0] == 20);   // 位置 2 まで送った
    t.setLoopTransmitSignal([[30, 31, 32]], null);
    t.performLoopTransmit(null);
    assert(t.firstLen[0] == 3 && t.firstVal[0] == 30);

    // 2 チャネルで長さが違う：チャネルごとの余りで周回する（最初の周回をまたいで確かめる）
    auto u = new Tx;
    u.numTxStream = 2;
    u.sendN = [2, 2];
    u.startLoopTransmit(null);
    u.setLoopTransmitSignal([[0, 1, 2], [0, 1, 2, 3]], null);
    // 送る前の残り長さ：2 本とも 2 サンプルずつ進み，チャネルごとに自分の長さで戻る
    size_t[2][4] expect = [[3, 4], [1, 2], [3, 4], [1, 2]];
    foreach(k; 0 .. 4) {
        u.performLoopTransmit(null);
        assert(u.firstLen[0] == expect[k][0] && u.firstLen[1] == expect[k][1]);
    }
}


IDevice newDevice(string type)
{
    import std.stdio;
    writefln("Lookup: %s", type);

    switch(type) {
        case "MultiUSRP":
            import device.uhd_usrp;
            return new UHDMultiUSRP();
        case "HackRF":
            import device.hackrf;
            return new HackRF();
        case "UHD_RFNoC":
            import device.uhd_rfnoc;
            return new UHDRFNoC();
        case "BladeRF":
            import device.bladerf;
            return new BladeRF();
        default:
            // 事前検査（settingfile.validateSettingsV3）を通れば届かない．表に足し忘れても segfault にしない
            import settingfile : ConfigError;
            throw new ConfigError("Cannot find device type '" ~ type ~ "'. Available: 'MultiUSRP', 'UHD_RFNoC', 'USRP_TX_LoopDRAM', 'HackRF', 'BladeRF'.");
    }

    // return null;
}


unittest // setupFailure: 場所と理由を ": " でつなぐ．理由が空なら固定の文にする
{
    assert(setupFailure("devices.USRP0", "boom").msg == "devices.USRP0: boom");
    assert(setupFailure("devices.USRP0.rx-streamers[1]", "").msg == "devices.USRP0.rx-streamers[1]: unknown error");
}


// setParam の値の読み取り（C++）。UHD は使わない
unittest
{
    import std.string : fromStringz, toStringz;

    // 成功なら null、断るなら理由を返す。v と n は読んだ値と対象の数
    string parse(string key, string json, const(char)* field, out double v, out ulong n)
    {
        char[512] err;
        if(ezsdrParseParamValue(key.toStringz, json.ptr, json.length, field, &v, &n, err.ptr, err.length) == 0) return null;
        return fromStringz(err.ptr).idup;
    }

    double v;
    ulong n;

    // 数値だけ、{"value": ...}、対象つき
    assert(parse("tx-freq", "2.45e9", "for-channels", v, n) is null && v == 2.45e9 && n == 0);
    assert(parse("tx-freq", " 20 ", "for", v, n) is null && v == 20 && n == 0);
    assert(parse("tx-gain", `{"value": 10}`, "for-channels", v, n) is null && v == 10 && n == 0);
    assert(parse("tx-freq", `{"value": 2.45e9, "for-channels": [0, 1]}`, "for-channels", v, n) is null && v == 2.45e9 && n == 2);
    assert(parse("rx-freq", `{"value": 1e9, "for": ["0/Radio#0:0"]}`, "for", v, n) is null && v == 1e9 && n == 1);
    assert(parse("tx-freq", `{"value": 5, "for-channels": [3]}`, "for-channels", v, n) is null && n == 1);

    // 生の NUL は読む前に断る（NUL 以降を黙って捨てない）
    assert(parse("tx-gain", "10\0abc", "for", v, n) == "setParam tx-gain: invalid value: the value contains a NUL byte");

    // JSON でない、数値でない、有限でない
    enum p = "setParam tx-freq: invalid value: ";
    assert(parse("tx-freq", "", "for", v, n) == p ~ "not valid JSON");
    assert(parse("tx-freq", "abc", "for", v, n) == p ~ "not valid JSON");
    assert(parse("tx-freq", "nan", "for", v, n) == p ~ "not valid JSON");
    assert(parse("tx-freq", `"2.4e9"`, "for", v, n) == p ~ "must be a number or an object with 'value'");
    assert(parse("tx-freq", "[1]", "for", v, n) == p ~ "must be a number or an object with 'value'");
    assert(parse("tx-freq", "1e999", "for", v, n) !is null);
    assert(parse("tx-freq", `{"value": "1"}`, "for", v, n) == p ~ "'value' must be a finite number");
    assert(parse("tx-freq", `{"value": true}`, "for", v, n) == p ~ "'value' must be a finite number");
    assert(parse("tx-freq", `{"for": ["0/Radio#0:0"]}`, "for", v, n) == p ~ "missing 'value'");

    // 知らない項目（"time" など）。対象の名前は装置の型で決まる
    assert(parse("tx-freq", `{"value": 1e9, "time": 1}`, "for", v, n) == p ~ "unknown field 'time'");
    assert(parse("tx-freq", `{"value": 1e9, "for": ["0/Radio#0:0"]}`, "for-channels", v, n) == p ~ "unknown field 'for'");
    assert(parse("tx-freq", `{"value": 1e9, "for-channels": [0]}`, "for", v, n) == p ~ "unknown field 'for-channels'");
    assert(parse("tx-freq", `{"value": 1e9, "for-channels": [0]}`, null, v, n) == p ~ "unknown field 'for-channels'");

    // 対象の書き方
    enum ch = "'for-channels' must be a non-empty array of channel numbers";
    assert(parse("tx-freq", `{"value": 1, "for-channels": 0}`, "for-channels", v, n) == p ~ ch);
    assert(parse("tx-freq", `{"value": 1, "for-channels": []}`, "for-channels", v, n) == p ~ ch);
    assert(parse("tx-freq", `{"value": 1, "for-channels": [-1]}`, "for-channels", v, n) == p ~ ch);
    assert(parse("tx-freq", `{"value": 1, "for-channels": [0.5]}`, "for-channels", v, n) == p ~ ch);
    assert(parse("tx-freq", `{"value": 1, "for-channels": ["0"]}`, "for-channels", v, n) == p ~ ch);
    assert(parse("tx-freq", `{"value": 1, "for": "0/Radio#0:0"}`, "for", v, n) == p ~ "'for' must be a non-empty array of strings");
    assert(parse("tx-freq", `{"value": 1, "for": [0]}`, "for", v, n) == p ~ "'for' must be a non-empty array of strings");
}


// 時刻合わせのタスクの待ち（C++）。UHD は使わない
unittest
{
    assert(ezsdrTestAsyncTaskPoolWaitAll() == 1);
}
