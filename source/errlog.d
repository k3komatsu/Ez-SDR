/// Process-wide error log (issue #15 stage 1). One fixed-size ring, no GC, no malloc.
/// Every public function is @nogc nothrow and may be called from non-D threads (libusb, UHD, std::async).
module errlog;

import core.sys.posix.time : clock_gettime, timespec, CLOCK_REALTIME;
import core.stdc.stdio : snprintf;
import core.stdc.stdlib : malloc, free;
import core.atomic;

import multithread : SpinLock;

enum ErrType : uint
{
    COMMAND_REJECTED  = 1,
    DEVICE_EXCEPTION  = 2,
    TX_SIGNAL_REJECTED = 3,
    TX_SEND_FAILED    = 4,
    TX_UNDERFLOW      = 5,
    TX_SEQ_ERROR      = 6,
    TX_TIME_ERROR     = 7,
    RX_OVERFLOW       = 8,
    RX_LATE_COMMAND   = 9,
    RX_ERROR          = 10,
    CAPTURE_FAILED    = 11,
    DEVICE_ERROR      = 12,
    TX_STOPPED_ON_DISCONNECT = 13,
}

enum size_t ringSize = 256;     /// number of records kept; the oldest is overwritten
enum size_t sourceMax = 64;     /// bytes of source kept (longer is truncated)
enum size_t messageMax = 256;   /// bytes of message kept (longer is truncated)

struct ErrRecord
{
    ulong seq;          /// starts at 1
    ulong firstTimeUs;  /// wall clock, microseconds since the Unix epoch
    ulong lastTimeUs;
    uint type;          /// ErrType
    uint count;         /// saturates at uint.max
    ushort sourceLen;
    ushort messageLen;
    size_t sourceFullLen;  /// length of the source before truncation
    /// Coalescing key = type + (sourceFullLen, sourceHash, stored source prefix) + (messageFullLen, messageHash, stored message prefix).
    /// A 64-bit FNV-1a collision with the same type, length and stored prefix would merge two records; accepted as negligible.
    ulong sourceHash;    /// FNV-1a of the full source (part of the coalescing key)
    size_t messageFullLen;  /// length of the message before truncation
    ulong messageHash;   /// FNV-1a of the full message (part of the coalescing key)
    ulong cmdSeq;        /// この記録を出した命令の通し番号．非同期なら 0（まとめる鍵の一部）
    long devFirstNs = long.min;   /// 装置の時刻 [ns]．無ければ long.min
    long devLastNs = long.min;
    char[sourceMax] sourceBuf;
    char[messageMax] messageBuf;

    const(char)[] source() const return @nogc nothrow { return sourceBuf[0 .. sourceLen]; }
    const(char)[] message() const return @nogc nothrow { return messageBuf[0 .. messageLen]; }
}

/// 命令の印（v3.1 §3.1）．TCP スレッドと，その命令の作業を実行するデバイススレッドが持つ．
/// 待ちを打ち切ったあとで走る作業も書き込むので，手放した持ち主の数で解放する
struct CommandMark
{
    ulong cmdSeq;
    ulong conn;                 /// 命令を受けた接続の番号（stopOnDisconnect の持ち主）
    shared uint refs = 1;       /// 持ち主の数（1 より大きい間は，作業が済んでいない）
    shared uint reported;       /// この命令の印が付いた記録の数（まとめた分も数える）
    shared uint created;        /// 記録簿に新しく作った件数（消えていないかの判定）
    shared bool timedOut;       /// 待ちを打ち切った
    bool peerGone;              /// 相手が閉じたので応答を書かない（TCP スレッドだけが触る）
    uint pushed;                /// デバイススレッドに積んだ作業の数（TCP スレッドだけが触る）
    ubyte* response;            /// 応答の本体（先頭は u64 の長さ）．デバイススレッドが欄を埋める．無ければ null
    size_t responseLen;
    shared uint restartFailed;  /// 始め直しの中の停止が失敗した（締める段でコントローラの全スレッドを止める）
}

private CommandMark* mark_;     // スレッドごと．static this() は使わない（D に登録していないスレッドもある）

CommandMark* newCommandMark(ulong cmdSeq) @nogc nothrow
{
    auto p = cast(CommandMark*) malloc(CommandMark.sizeof);
    assert(p !is null);
    *p = CommandMark.init;
    p.cmdSeq = cmdSeq;
    return p;
}

void retain(CommandMark* m) @nogc nothrow { if(m !is null) atomicOp!"+="(m.refs, 1); }
void release(CommandMark* m) @nogc nothrow
{
    if(m !is null && atomicOp!"-="(m.refs, 1) == 0) {
        free(m.response);
        free(m);
    }
}

CommandMark* currentMark() @nogc nothrow { return mark_; }

/// このスレッドの印を入れ替え，前の印を返す
CommandMark* setMark(CommandMark* m) @nogc nothrow
{
    auto prev = mark_;
    mark_ = m;
    return prev;
}

/// C++ の，送信の通知を読む所で印を外すため（errlog.hpp の UnmarkedReports）
extern(C) void* ezsdrSetReportMark(void* m) @nogc nothrow { return setMark(cast(CommandMark*) m); }

private uint marked_;   // このスレッドが出した，印の付く種類の記録の数

/// fn の中で，このスレッドが印の付く種類の記録を出したら true．装置の開始・停止・設定が失敗したかの判定に使う．
/// 命令の外（起動時の開始，遅刻の諦め）では，その場限りの印を付けて数える（UnmarkedReports の中の記録は数えない）
bool reportsFailure(scope void delegate() @nogc fn) @nogc
{
    CommandMark local;      // cmdSeq 0：記録は命令の無いものと同じになる
    auto cur = currentMark();
    if(cur is null) setMark(&local);
    scope(exit) if(cur is null) setMark(null);
    immutable before = marked_;
    fn();
    return marked_ != before;
}

/// 命令の応答に載せない種類は，どのスレッドで出ても印を付けない
bool isAsyncType(uint type) @nogc nothrow pure
{
    switch(type) {
        case ErrType.TX_UNDERFLOW, ErrType.TX_SEQ_ERROR, ErrType.TX_TIME_ERROR, ErrType.RX_OVERFLOW, ErrType.RX_LATE_COMMAND,
             ErrType.TX_STOPPED_ON_DISCONNECT:
            return true;
        default:
            return false;
    }
}

private:

shared SpinLock lock_;
__gshared ErrRecord[ringSize] ring_;
__gshared ulong nextSeq_ = 1;   // seq of the next record to be created
__gshared ulong lastRead_ = 0;  // records with seq <= lastRead_ are never coalesced into

// Wall clock (CLOCK_REALTIME): can jump if the system clock is set. 0 if clock_gettime fails.
ulong nowUs() @nogc nothrow
{
    timespec ts;
    if(clock_gettime(CLOCK_REALTIME, &ts) != 0) return 0;
    return cast(ulong)ts.tv_sec * 1_000_000 + cast(ulong)ts.tv_nsec / 1000;
}

ulong fnv1a(const(char)[] s) @nogc nothrow
{
    ulong h = 0xcbf29ce484222325UL;
    foreach(c; s) { h ^= cast(ubyte)c; h *= 0x100000001b3UL; }
    return h;
}

// Cut to at most `max` bytes without splitting a UTF-8 sequence.
const(char)[] truncUtf8(const(char)[] s, size_t max) @nogc nothrow
{
    if(s.length <= max) return s;
    size_t n = max;
    while(n > 0 && (s[n] & 0xC0) == 0x80) --n;  // s[n] is a continuation byte: drop it and its lead byte
    return s[0 .. n];
}

public:

/// Record one event. If an unread record with the same (type, source, message) exists, only its count
/// and last time change. Otherwise a new record is appended (so a different message from the same source is a new record).
/// The key is (type, full source, full message): values that differ only after the truncation limit stay distinct
/// (except for a 64-bit FNV-1a collision with the same type, length and stored prefix, accepted as negligible).
/// High-rate events must use fixed messages, so that they still coalesce.
/// Times are wall clock (CLOCK_REALTIME), taken under the lock.
void report(uint type, const(char)[] source, const(char)[] message, long devNs = long.min) @nogc nothrow
{
    immutable srcHash = fnv1a(source);
    immutable srcFullLen = source.length;
    immutable msgHash = fnv1a(message);
    immutable msgFullLen = message.length;
    source = truncUtf8(source, sourceMax);
    message = truncUtf8(message, messageMax);
    auto mark = isAsyncType(type) ? null : mark_;
    immutable cmdSeq = mark is null ? 0 : mark.cmdSeq;

    lock_.lock();
    scope(exit) lock_.unlock();
    if(mark !is null) { atomicOp!"+="(mark.reported, 1); ++marked_; }     // 締める側（dispatcher の statusOf）が読む
    immutable t = nowUs();

    // scan newest to oldest over the unread, still retained records
    immutable oldest = nextSeq_ > ringSize ? nextSeq_ - ringSize : 1;
    immutable from = lastRead_ + 1 > oldest ? lastRead_ + 1 : oldest;
    for(ulong s = nextSeq_; s > from;) {
        --s;
        auto r = &ring_[cast(size_t)((s - 1) % ringSize)];
        if(r.type == type && r.cmdSeq == cmdSeq && r.sourceHash == srcHash && r.sourceFullLen == srcFullLen && r.source == source
           && r.messageHash == msgHash && r.messageFullLen == msgFullLen && r.message == message) {
            if(r.count != uint.max) ++r.count;
            r.lastTimeUs = t;
            if(devNs != long.min) {
                if(r.devFirstNs == long.min) r.devFirstNs = devNs;
                r.devLastNs = devNs;
            }
            return;
        }
    }

    auto r = &ring_[cast(size_t)((nextSeq_ - 1) % ringSize)];
    r.seq = nextSeq_++;
    r.firstTimeUs = t;
    r.lastTimeUs = t;
    r.type = type;
    r.cmdSeq = cmdSeq;
    r.devFirstNs = devNs;
    r.devLastNs = devNs;
    r.count = 1;
    if(mark !is null) atomicOp!"+="(mark.created, 1);
    r.sourceFullLen = srcFullLen;
    r.sourceHash = srcHash;
    r.messageHash = msgHash;
    r.messageFullLen = msgFullLen;
    r.sourceLen = cast(ushort)source.length;
    r.messageLen = cast(ushort)message.length;
    r.sourceBuf[0 .. source.length] = source[];
    r.messageBuf[0 .. message.length] = message[];
}

/// `report` with a printf-style message built on the stack (no GC). `fmt` must be a string literal;
/// pass a string as `cast(int)s.length, s.ptr` for `%.*s`. The message is truncated by `report`.
void reportf(Args...)(uint type, const(char)[] source, const(char)* fmt, Args args) @nogc nothrow
{
    char[1024] b = void;   // messageMax より大きくして，切り詰めは report が UTF-8 の境界で行う
    immutable n = snprintf(b.ptr, b.length, fmt, args);
    immutable len = n < 0 ? 0 : (cast(size_t)n < b.length ? cast(size_t)n : b.length - 1);
    report(type, source, b[0 .. len]);
}

/// Copy all records with seq > since into `buf` (oldest first), under the lock. `buf.length` must be
/// >= ringSize so one call always copies everything after `since`. The caller serializes `buf[0 .. n]`
/// outside the lock. Returns n.
/// `latest` is the newest seq that exists at this moment (or `since`, clamped, if nothing is newer).
/// Everything up to `latest` is marked read (no longer coalesced into), so `since` acts as an
/// acknowledgement: pass `latest` as `since` next time. A `since` beyond the newest seq is clamped.
/// `lost` is true if records after `since` were already overwritten.
/// If `buf` is shorter than ringSize, nothing is read or marked: it returns 0 with `latest = since`
/// (unclamped) and `lost = false`, which say nothing about the log.
size_t readSince(ulong since, ErrRecord[] buf, out ulong latest, out bool lost) @nogc nothrow
in(buf.length >= ringSize)
{
    return readSinceImpl(since, buf, latest, lost);
}

// Separate from readSince because `in` is compiled out in release builds: a short buffer must
// never be written past its end, so the check is a runtime one.
private size_t readSinceImpl(ulong since, ErrRecord[] buf, out ulong latest, out bool lost) @nogc nothrow
{
    if(buf.length < ringSize) { latest = since; lost = false; return 0; }
    lock_.lock();
    scope(exit) lock_.unlock();

    immutable newest = nextSeq_ - 1;
    if(since > newest) since = newest;
    immutable oldest = nextSeq_ > ringSize ? nextSeq_ - ringSize : 1;
    immutable first = since + 1 > oldest ? since + 1 : oldest;  // since <= newest: no wrap
    lost = newest > 0 && oldest > since + 1;
    size_t n = 0;
    for(ulong s = first; s <= newest; ++s)
        buf[n++] = ring_[cast(size_t)((s - 1) % ringSize)];
    latest = newest > since ? newest : since;
    if(latest > lastRead_) lastRead_ = latest;
    return n;
}

/// 命令の締め：ロックを 1 回だけ取って，記録簿に残っている命令の記録を命令ごとに古い順で buf へ写して数を返す（読み済みにはしない）．
/// 同じ時点の最新の通し番号 latest と，命令ごとに記録の一部が消えたか lost（marks と同じ長さ）も返す．
/// 命令どうしの記録は重ならないので，buf.length が ringSize 以上なら全部入る
size_t readByCommands(scope CommandMark*[] marks, ErrRecord[] buf, out ulong latest, scope bool[] lost) @nogc nothrow
{
    lock_.lock();
    scope(exit) lock_.unlock();
    immutable oldest = nextSeq_ > ringSize ? nextSeq_ - ringSize : 1;
    size_t n = 0;
    foreach(i, m; marks) {
        immutable created = atomicLoad(m.created);
        immutable start = n;
        // 記録を作っていない命令は環を調べない（デバイススレッドがこのロックを空回りで待つ）
        if(created) foreach(s; oldest .. nextSeq_) {
            auto r = &ring_[cast(size_t)((s - 1) % ringSize)];
            if(r.cmdSeq == m.cmdSeq && n < buf.length) buf[n++] = *r;
        }
        lost[i] = n - start < created;
    }
    latest = nextSeq_ - 1;
    return n;
}

/// For C++ (libusb/UHD/std::async threads). Null pointers are treated as empty strings.
extern(C) void ezsdrReportError(uint type, const(char)* source, const(char)* msg) @nogc nothrow
{
    ezsdrReportErrorAt(type, source, msg, long.min);
}

/// 装置の時刻 [ns] を付ける（送信の通知）．long.min なら時刻なし
extern(C) void ezsdrReportErrorAt(uint type, const(char)* source, const(char)* msg, long devNs) @nogc nothrow
{
    static const(char)[] cstr(const(char)* p) @nogc nothrow
    {
        size_t n = 0;
        if(p is null) return null;
        while(p[n] != '\0') ++n;
        return p[0 .. n];
    }
    report(type, cstr(source), cstr(msg), devNs);
}

version(unittest)
{
    void resetForTest() @nogc nothrow
    {
        lock_.lock();
        scope(exit) lock_.unlock();
        ring_[] = ErrRecord.init;
        nextSeq_ = 1;
        lastRead_ = 0;
    }

    /// Sum of `count` over the retained records with this type and source whose message starts with
    /// `msgPrefix`. Does not mark anything read. Tests in other modules use it to avoid a big buffer.
    ulong testCount(uint type, const(char)[] source, const(char)[] msgPrefix = null) @nogc nothrow
    {
        lock_.lock();
        scope(exit) lock_.unlock();
        immutable oldest = nextSeq_ > ringSize ? nextSeq_ - ringSize : 1;
        ulong sum = 0;
        foreach(s; oldest .. nextSeq_) {
            auto r = &ring_[cast(size_t)((s - 1) % ringSize)];
            auto m = r.message;
            if(r.type == type && r.source == source && m.length >= msgPrefix.length && m[0 .. msgPrefix.length] == msgPrefix)
                sum += r.count;
        }
        return sum;
    }

    private __gshared ErrRecord[ringSize] tbuf_;   // too big for a thread stack; tests run one at a time
}

unittest // append and read
{
    resetForTest();
    report(ErrType.RX_OVERFLOW, "rx0", "overflow");
    report(ErrType.TX_UNDERFLOW, "tx0", "underflow");
    ulong latest; bool lost;
    auto n = readSince(0, tbuf_[], latest, lost);
    assert(n == 2 && latest == 2 && !lost);
    assert(tbuf_[0].seq == 1 && tbuf_[0].type == 8 && tbuf_[0].count == 1);
    assert(tbuf_[0].source == "rx0" && tbuf_[0].message == "overflow");
    assert(tbuf_[1].seq == 2 && tbuf_[1].source == "tx0");
    assert(tbuf_[0].firstTimeUs > 1_600_000_000_000_000UL && tbuf_[0].firstTimeUs == tbuf_[0].lastTimeUs);
}

unittest // since
{
    resetForTest();
    foreach(i; 0 .. 5) { report(1, "a", "m"); lastRead_ = nextSeq_ - 1; } // read-marked each time: 5 records
    ulong latest; bool lost;
    assert(readSince(3, tbuf_[], latest, lost) == 2 && latest == 5 && !lost && tbuf_[0].seq == 4);
    assert(readSince(5, tbuf_[], latest, lost) == 0 && latest == 5 && !lost);
}

unittest // overflow
{
    resetForTest();
    foreach(i; 0 .. 300) { report(1, "a", "m"); lastRead_ = nextSeq_ - 1; }
    ulong latest; bool lost;
    auto n = readSince(0, tbuf_[], latest, lost);
    assert(n == 256 && lost && latest == 300 && tbuf_[0].seq == 45 && tbuf_[255].seq == 300);
    assert(readSince(100, tbuf_[], latest, lost) == 200 && !lost);
    assert(readSince(43, tbuf_[], latest, lost) == 256 && lost);
    assert(readSince(44, tbuf_[], latest, lost) == 256 && !lost);
}

unittest // coalescing
{
    resetForTest();
    report(2, "dev", "first");
    import core.thread : Thread;
    import core.time : msecs;
    Thread.sleep(5.msecs);
    report(2, "dev", "first");
    report(2, "other", "first");
    report(3, "dev", "first");
    report(2, "dev", "second");  // a different message from the same source and type is a new record
    ulong latest; bool lost;
    assert(readSince(0, tbuf_[], latest, lost) == 4);
    assert(tbuf_[0].count == 2 && tbuf_[0].message == "first");
    assert(tbuf_[0].lastTimeUs > tbuf_[0].firstTimeUs);
    assert(tbuf_[3].count == 1 && tbuf_[3].message == "second");
    report(2, "dev", "first");   // read: new record
    assert(readSince(latest, tbuf_[], latest, lost) == 1 && tbuf_[0].seq == 5 && tbuf_[0].message == "first");
    // saturation
    resetForTest();
    report(1, "a", "m");
    ring_[0].count = uint.max;
    report(1, "a", "m");
    assert(ring_[0].count == uint.max);
}

unittest // short buffer is refused without side effects
{
    resetForTest();
    report(1, "a", "m");
    ulong latest; bool lost;
    ErrRecord[1] one;
    // the `in` contract would abort here, so call the impl that holds the release-mode guard
    assert(readSinceImpl(0, one[], latest, lost) == 0 && latest == 0 && !lost);
    report(1, "a", "m");   // nothing was marked read: still coalesces
    assert(readSince(0, tbuf_[], latest, lost) == 1 && tbuf_[0].count == 2 && latest == 1);
}

unittest // future since
{
    resetForTest();
    ulong latest; bool lost;
    assert(readSince(2, tbuf_[], latest, lost) == 0 && latest == 0 && !lost);
    report(1, "a", "m");
    report(1, "a", "m");
    assert(readSince(0, tbuf_[], latest, lost) == 1 && tbuf_[0].count == 2);
    assert(readSince(ulong.max, tbuf_[], latest, lost) == 0 && !lost && latest == 1);
}

unittest // sources sharing a 64-byte prefix stay distinct; UTF-8 is not cut
{
    resetForTest();
    char[70] a = 'x', b = 'x';
    b[69] = 'y';
    report(1, a[], "m");
    report(1, b[], "m");
    ulong latest; bool lost;
    assert(readSince(0, tbuf_[], latest, lost) == 2 && tbuf_[0].count == 1 && tbuf_[1].count == 1);
    resetForTest();
    char[63] pre = 'x';
    report(1, (pre[] ~ "あ"), "m");   // GC concat is fine in a test
    assert(readSince(0, tbuf_[], latest, lost) == 1 && tbuf_[0].source == pre[]);
}

unittest // messages sharing the stored prefix stay distinct
{
    resetForTest();
    char[300] a = 'x', b = 'x';
    b[299] = 'y';
    report(1, "s", a[]);
    report(1, "s", b[]);
    report(1, "s", a[]);
    ulong latest; bool lost;
    assert(readSince(0, tbuf_[], latest, lost) == 2 && tbuf_[0].count == 2 && tbuf_[1].count == 1);
}

unittest // 命令の印：cmdSeq が付き，非同期の種類には付かず，印の違う記録はまとめない
{
    resetForTest();
    auto m = newCommandMark(7);
    scope(exit) release(m);
    report(ErrType.DEVICE_ERROR, "d", "x");
    setMark(m);
    report(ErrType.DEVICE_ERROR, "d", "x");
    report(ErrType.DEVICE_ERROR, "d", "x");
    report(ErrType.TX_UNDERFLOW, "d", "u");
    auto prev = ezsdrSetReportMark(null);   // 送信の通知を読む間
    report(ErrType.DEVICE_ERROR, "d", "unexpected");
    ezsdrSetReportMark(prev);
    assert(currentMark() is m);
    setMark(null);
    assert(atomicLoad(m.reported) == 2 && atomicLoad(m.created) == 1);
    ulong latest; bool lost;
    assert(readSince(0, tbuf_[], latest, lost) == 4);
    assert(tbuf_[0].cmdSeq == 0 && tbuf_[1].cmdSeq == 7 && tbuf_[1].count == 2);
    assert(tbuf_[2].cmdSeq == 0 && tbuf_[3].cmdSeq == 0);
    assert(tbuf_[1].devFirstNs == long.min && tbuf_[1].devLastNs == long.min);
    CommandMark*[1] marks = [m];
    bool[1] gone;
    assert(readByCommands(marks[], tbuf_[], latest, gone[]) == 1 && tbuf_[0].seq == 2);
    assert(latest == 4 && !gone[0]);
}

unittest // 装置の時刻：まとめるときは最初と最後を持つ．時刻なしの記録は消さない
{
    resetForTest();
    ezsdrReportError(ErrType.TX_UNDERFLOW, "d", "u");
    ezsdrReportErrorAt(ErrType.TX_UNDERFLOW, "d", "u", 5);
    ezsdrReportErrorAt(ErrType.TX_UNDERFLOW, "d", "u", 9);
    ezsdrReportError(ErrType.TX_UNDERFLOW, "d", "u");
    ezsdrReportErrorAt(ErrType.TX_TIME_ERROR, "d", "t", 7);
    ulong latest; bool lost;
    assert(readSince(0, tbuf_[], latest, lost) == 2);
    assert(tbuf_[0].count == 4 && tbuf_[0].devFirstNs == 5 && tbuf_[0].devLastNs == 9);
    assert(tbuf_[1].devFirstNs == 7 && tbuf_[1].devLastNs == 7);
}

unittest // reportf formats on the stack
{
    resetForTest();
    reportf(ErrType.COMMAND_REJECTED, "src", "n=%llu s=%.*s", 7UL, 3, "abcdef".ptr);
    assert(testCount(ErrType.COMMAND_REJECTED, "src", "n=7 s=abc") == 1);
}

unittest // reportf leaves the truncation to report: a multibyte character across the limit is not cut
{
    resetForTest();
    char[300] s = 'a';
    s[messageMax - 2 .. messageMax + 1] = "あ"[];     // 3 バイトが 254..256 を占め，限界 256 をまたぐ
    reportf(ErrType.COMMAND_REJECTED, "u8", "%.*s", cast(int) s.length, s.ptr);
    ErrRecord[] buf = new ErrRecord[ringSize];
    ulong latest; bool lost;
    assert(readSince(0, buf, latest, lost) == 1);
    assert(buf[0].messageLen == messageMax - 2);     // 「あ」の手前で切れている
    foreach(c; buf[0].message[0 .. messageMax - 2]) assert(c == 'a');
}

unittest // truncation and C entry
{
    resetForTest();
    char[400] big = 'x';
    report(1, big[], big[]);
    ezsdrReportError(2, null, null);
    ezsdrReportError(3, "s", "m");
    ulong latest; bool lost;
    assert(readSince(0, tbuf_[], latest, lost) == 3);
    assert(tbuf_[0].source.length == sourceMax && tbuf_[0].message.length == messageMax);
    assert(tbuf_[1].source.length == 0 && tbuf_[1].message.length == 0);
    assert(tbuf_[2].source == "s" && tbuf_[2].message == "m");
}

unittest // concurrent report
{
    import core.thread : Thread;
    resetForTest();
    enum nThreads = 4, per = 10_000;
    Thread[nThreads] ts;
    foreach(i; 0 .. nThreads) {
        ts[i] = new Thread({
            foreach(k; 0 .. per) report(1 + k % 3, (k & 1) ? "a" : "b", "m");
        });
        ts[i].start();
    }
    foreach(t; ts) t.join();
    ulong latest; bool lost;
    auto n = readSince(0, tbuf_[], latest, lost);
    ulong[2][3] got, want;
    foreach(ref r; tbuf_[0 .. n]) got[r.type - 1][r.source == "a"] += r.count;
    foreach(k; 0 .. per) want[k % 3][(k & 1) != 0] += nThreads;
    assert(!lost && got == want);
    assert(n <= 6);
}

version(unittest)
{
    import core.sys.posix.pthread;
    import core.atomic : atomicOp, atomicLoad, atomicStore;

    shared int rawDone_, rawGo_;
    enum rawPer = 20_000, rawHead = 1_000;

    extern(C) void* rawWorker(void* arg) @nogc nothrow
    {
        immutable i = cast(size_t)arg;
        immutable char[3][4] names = ["k0", "k1", "k2", "k3"];
        foreach(k; 0 .. rawPer) {
            // after the first rawHead reports, wait until the reader has read records: forces overlap
            if(k == rawHead) while(atomicLoad(rawGo_) == 0) {}
            ezsdrReportError(cast(uint)(1 + i), names[i].ptr, "raw");
        }
        atomicOp!"+="(rawDone_, 1);
        return null;
    }
}

unittest // report from raw POSIX threads (not registered with druntime) while a D thread reads
{
    import core.thread : Thread;
    resetForTest();
    enum nT = 4;
    rawDone_ = 0;
    rawGo_ = 0;
    pthread_t[nT] th;
    foreach(i; 0 .. nT) assert(pthread_create(&th[i], null, &rawWorker, cast(void*)i) == 0);
    ulong[nT] got;   // per (type, source) pair: worker i uses type i+1 and source "k<i>"
    ulong since = 0;
    size_t overlapReads;
    size_t drain()
    {
        ulong latest; bool lost;
        auto n = readSince(since, tbuf_[], latest, lost);
        assert(!lost);
        foreach(ref r; tbuf_[0 .. n]) {
            assert(r.type >= 1 && r.type <= nT);
            assert(r.source.length == 2 && r.source[0] == 'k' && r.source[1] == '0' + (r.type - 1));
            got[r.type - 1] += r.count;
        }
        since = latest;
        return n;
    }
    import core.time : MonoTime, seconds;
    immutable deadline = MonoTime.currTime + 60.seconds;  // fail instead of hanging if raw reports never arrive
    while(atomicLoad(rawDone_) < nT) {
        assert(MonoTime.currTime < deadline, "raw-thread reports did not arrive");
        if(drain() > 0) {
            // count before releasing the workers: until rawGo_ is set no worker can finish
            if(atomicLoad(rawDone_) < nT) ++overlapReads;
            atomicStore(rawGo_, 1);
        }
        Thread.yield();
    }
    foreach(i; 0 .. nT) pthread_join(th[i], null);
    drain();
    assert(overlapReads >= 1);
    foreach(i; 0 .. nT) assert(got[i] == rawPer);
}

version(unittest) private extern(C) void ezsdrTestReportUnmarked(uint type, const(char)* source, const(char)* msg) nothrow;

unittest // 送信の通知を読む間（C++ の UnmarkedReports）の記録には印が付かず，抜けると印が戻る
{
    resetForTest();
    auto m = newCommandMark(3);
    scope(exit) release(m);
    setMark(m);
    scope(exit) setMark(null);
    ezsdrTestReportUnmarked(ErrType.DEVICE_ERROR, "s", "unexpected asynchronous transmit event");
    assert(atomicLoad(m.reported) == 0 && currentMark() is m);
    ulong latest; bool lost;
    assert(readSince(0, tbuf_[], latest, lost) == 1 && tbuf_[0].cmdSeq == 0);
}

// default 送信の非同期の通知の event code → 種類と文面（cpp/txasync.hpp）．値は UHD 4.7〜4.11 の event_code_t
version(unittest) private extern(C) uint ezsdrClassifyTxAsyncEvent(int ev, const(char)** msg) nothrow;

unittest // TX の非同期の通知の対応
{
    import core.stdc.string : strcmp;
    static void check(int ev, uint type, const(char)* text)
    {
        const(char)* m;
        assert(ezsdrClassifyTxAsyncEvent(ev, &m) == type);
        assert(type == 0 || strcmp(m, text) == 0);
    }
    check(0x0, 0, null);                  // EVENT_CODE_OK（4.9 以降）
    check(0x1, 0, null);                  // BURST_ACK
    check(0x2, ErrType.TX_UNDERFLOW, "underflow (an internal send buffer has emptied)");
    check(0x10, ErrType.TX_UNDERFLOW, "underflow (an internal send buffer has emptied)");   // UNDERFLOW_IN_PACKET
    check(0x4, ErrType.TX_SEQ_ERROR, "sequence error (packet loss between host and device)");
    check(0x20, ErrType.TX_SEQ_ERROR, "sequence error (packet loss between host and device)");  // SEQ_ERROR_IN_BURST
    check(0x8, ErrType.TX_TIME_ERROR, "time error (a packet had a time that was late)");
    check(0x40, ErrType.DEVICE_ERROR, "unexpected asynchronous transmit event");     // USER_PAYLOAD
}

version(unittest) private extern(C) void ezsdrFormatTxAsyncMessage(char* buf, size_t n, const(char)* msg, size_t channel) nothrow;

unittest // MultiUSRP の文面にはチャネル番号が入る
{
    import core.stdc.string : strcmp;
    char[128] b;
    ezsdrFormatTxAsyncMessage(b.ptr, b.length, "underflow (x)", 1);
    assert(strcmp(b.ptr, "underflow (x) (channel 1)") == 0);
}
