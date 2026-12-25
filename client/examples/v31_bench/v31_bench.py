"""
v3.1 の S1〜S6 を実機で確かめる台本（手順と合否の基準は README.md）．ezsdr.py の低い層（call，parseWait，parseLog）だけを使う．

  python3 v31_bench.py selftest                                        # 装置もサーバも使わない
  python3 v31_bench.py [--host H] [--port P] [--rate R] [--timebase local|pps] notx    # 送信しない
  python3 v31_bench.py [--host H] [--port P] [--n N] nowait            # 送信しない（送信信号の書き込みだけ）
  python3 v31_bench.py [--host H] [--port P] [--yes] --config CFG [--fresh] tx    # **送信する**．CFG はサーバに渡した設定
  python3 v31_bench.py [--host H] [--port P] sync                      # 送信しない（S4・S5：TIME_SYNC，SYNC，firstTick，抜け，遅刻）
  python3 v31_bench.py [--host H] [--port P] [--yes] --config CFG synctx        # **送信する**（S4：送受信の SYNC）
  python3 v31_bench.py [--host H] [--port P] [--yes] --config CFG disconnect    # **送信する**（S6：stopOnDisconnect と kill）
  python3 v31_bench.py [--host H] [--port P] stop                      # 送信を全部止める
"""
import argparse
import builtins
import contextlib
import json
import os
import select
import signal
import struct
import subprocess
import sys
import time

import numpy as np

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
import ezsdr  # noqa: E402

# 命令の番号（source/controller/package.d:219-235）
LOG_READ, TIME_SYNC, SYNC, WAIT, DESCRIBE, DEV_TIME_GET = 0x02, 0x03, 0x04, 0x05, 0x01, 0x10
START, STOP, SET_PARAM, GET_PARAM, TX_SET_SIGNAL, RX_REQUEST, RX_FETCH, RX_SET_ALIGN = \
    0x20, 0x21, 0x22, 0x23, 0x30, 0x40, 0x41, 0x42

DTYPES = {"ComplexFloat32": np.complex64, "ComplexFloat64": np.complex128,
          "ComplexInt16": ezsdr.complex_int16, "ComplexInt8": ezsdr.complex_int8}
USRP = ("MultiUSRP", "UHD_RFNoC", "USRP_TX_LoopDRAM")
D_SEC = 2e-3    # 受信の開始から送信の開始までの差
ONSET_TOL = 500     # 立ち上がりの位置の許容（サンプル）
HAS_TIME, LATE_START = 1, 2     # Part の flags（source/controller/cyclicrx.d:42）
ZERO_RUN = 64       # これより長い「ちょうど 0」の並びは，抜けの一覧に無ければ FAIL
REPEAT = 10
NREQ = 1 << 16
MARGIN_NS = 500_000_000     # SYNC の marginNs
BURST_N, BURST_AT, BURST_LEN = 16384, 4096, 4096    # 送信の周期，バーストの開始と長さ
WAITING_N = 20_000_000      # 取得の待ちの最中に kill するための要求（10 MS/s で 2 秒）
TX_CMDS = ("tx", "synctx", "disconnect")
CHILD = None        # S6 の子プロセス
AMP_OFF = None      # 送信していないときの受信の振幅（チャネルごと）

failures = 0
TX_NAMES = []       # 後始末で止める送信コントローラ（Bench が DESCRIBE から入れる）


def print(*args, **kwargs):
    """出力は例外を出さない（`| tee` の先が死んだ後の BrokenPipeError で，STOP や値の戻しを飛ばさないように）"""
    try:
        builtins.print(*args, **kwargs)
    except (OSError, ValueError):
        pass


def stop_tx(c, names):
    """全部に STOP を送る（一つが失敗や中断をしても残りに送る）．何も出力せず，止まったと分からないものの理由を返す"""
    bad = []
    for name in names:
        try:
            r = c.call(STOP, name)
            e = parse_entries(r.body, 2)
            if not (r.status == ezsdr.OK and e and all(state == 0 for _, state in e)):
                bad.append(f"{name}: status {r.status}, entries {e}, {[tuple(x) for x in r.records]}")
        except BaseException as ex:  # noqa: BLE001
            bad.append(f"{name}: {ex!r}")
    return bad


def warn_stop(bad):
    for x in bad:
        print(f"WARNING: could not stop {x}; it may still be transmitting. Stop the server (and power-cycle an X310)", flush=True)


def check_config(cfg_devices, values, devices, txch, get):
    """--config がこのサーバの設定と違えば，理由を返す．設定の利得が今の値より高いときは，上げずに断る（--yes でも）"""
    names = {d["name"] for d in devices}
    if set(cfg_devices) != names:
        return f"装置の名前が違います（--config {sorted(cfg_devices)}，サーバ {sorted(names)}）"
    for name, ch, _, keys in txch:
        if "gain" in keys:
            cur = get(name, ch, "gain")
            if cur is None or values[True, "gain"] > cur + 0.01:
                return f"{name} ch{ch}: --config の送信の利得 {values[True, 'gain']:g} が，サーバの今の値 {cur} より高いか，今の値が読めません"
    return None


def verdict(ok, msg):
    global failures
    failures += not ok
    print(("PASS: " if ok else "FAIL: ") + msg)
    return ok


def gstep(b, is_tx):
    """利得を上げる幅 [dB]．HackRF の受信（LNA）は，Pro では 0 と 8，16 と 24，32 と 40 が同じ段なので 16（source/device/hackrf.d の compatWarnings）"""
    return 16 if "HackRF" in b.types and not is_tx else 8


def config_values(cfg):
    """サーバの設定の {(送信か, "freq"|"gain"): 値}．この試験の設定は，向きごとに全チャネルが同じ値"""
    v = {}

    def add(is_tx, key, x):
        v.setdefault((is_tx, key), set()).update(float(y) for y in (x if isinstance(x, list) else [x]))

    for dev in cfg["devices"].values():
        for key in ("freq", "gain"):
            for is_tx, d in ((True, "tx"), (False, "rx")):
                for e in [dev] + dev.get("radios", []):
                    if f"{d}-{key}" in e:
                        add(is_tx, key, e[f"{d}-{key}"])
                for e in dev.get(f"{d}-channels", []):
                    if key in e:
                        add(is_tx, key, e[key])
            for e in dev.get("tx-streamers", []):
                if key in e:
                    add(True, key, e[key])
            if dev["type"] == "HackRF":
                add(dev["mode"] == "TX", key, dev[key])
    assert all(len(x) == 1 for x in v.values()), f"per-channel values differ in the config: {v}"
    return {k: x.pop() for k, x in v.items()}


def confirm(a, what):
    if a.yes:
        print(f"--yes: {what}")
        return
    if input(f"{what}\n配線（送信 → 30 dB のアッテネータ → 受信）をオーナーに確認しましたか？ [y/N] ").strip().lower() != "y":
        sys.exit("中止しました")


# ---- 本体の形 ----

def s(text):
    b = text.encode()
    return struct.pack("<Q", len(b)) + b


def parse_entries(body, fields):
    """START（source/controller/package.d:90）と STOP（:93）の応答の本体：u64 n と欄の並び"""
    if not body:    # TIMEOUT や，作業を積む前の ERROR
        return []
    (n,) = struct.unpack_from("<Q", body, 0)
    assert len(body) == 8 + n * 4 * fields, f"bad body length {len(body)} for {n} entries"
    return [struct.unpack_from(f"<{fields}I", body, 8 + i * 4 * fields) for i in range(n)]


def parse_time_sync(body):
    """TIME_SYNC の本体：[(名前, timeBase, result)]．検査で断られたら空"""
    if not body:
        return []
    r, pos = [], 8
    for _ in range(struct.unpack_from("<Q", body)[0]):
        (n,) = struct.unpack_from("<Q", body, pos)
        name = body[pos + 8:pos + 8 + n].decode()
        r.append((name, *struct.unpack_from("<II", body, pos + 8 + n)))
        pos += 16 + n
    return r


def parse_time(body):
    """DEV_TIME_GET（source/dispatcher.d:234-249）：(timeBase, 有効, tick, tickRate)"""
    return struct.unpack("<IIqd", body) if body else (0, 0, 0, 0.0)


def parse_fetch(body, dtype):
    """RX_FETCH の応答の本体（source/controller/cyclicrx.d:1373-1402）"""
    if not body:
        return []
    pos = 0

    def get(fmt):
        nonlocal pos
        v = struct.unpack_from("<" + fmt, body, pos)
        pos += struct.calcsize("<" + fmt)
        return v

    results = []
    for _ in range(get("Q")[0]):
        status, _, req, nst = get("IIQQ")
        parts = []
        for _ in range(nst):
            flags, tps, rate, startSeq, startTick, firstTick, originTick, dropped, ngaps = get("IIdQqqqQQ")
            gaps = [get("QQq") for _ in range(ngaps)]       # (offset, count, resumeTick)
            chans = []
            for _ in range(get("Q")[0]):
                (n,) = get("Q")
                x = np.frombuffer(body, dtype, n, pos)
                pos += n * dtype.itemsize
                chans.append(ezsdr.typeConvert(x, dtype, np.complex64))
            parts.append(dict(flags=flags, ticksPerSample=tps, tickRate=rate, startSeq=startSeq, startTick=startTick,
                              firstTick=firstTick, originTick=originTick, dropped=dropped, gaps=gaps, channels=chans))
        results.append(dict(status=status, req=req, parts=parts))
    assert pos == len(body), f"{len(body) - pos} trailing bytes"
    return results


# ---- 解析 ----

def tone(f, n, rate, amp=0.3):
    return (amp * np.exp(2j * np.pi * round(f * n / rate) * np.arange(n) / n)).astype(np.complex64)


def peak(x, rate):
    """(周波数 [Hz], 強さ [dB])．DC の近く（±100 kHz）は見ない"""
    p = np.abs(np.fft.fft(x * np.hanning(len(x)))) ** 2 / len(x) ** 2
    f = np.fft.fftfreq(len(x), 1 / rate)
    p[np.abs(f) < 100e3] = 0
    i = int(np.argmax(p))
    return f[i], 10 * np.log10(p[i] + 1e-30)


def onset(x, d):
    """無音のあとに信号が立ち上がる位置．立ち上がりが読めなければ None．d は期待する位置"""
    env = np.convolve(np.abs(x - x[:d // 2].mean()), np.ones(64) / 64, "same")
    noise = np.median(env[len(x) // 20:d // 2])
    level = np.median(env[-len(x) // 4:])
    if not level > 5 * noise:
        return None
    i = len(x) // 20 + int(np.argmax(env[len(x) // 20:] > (level + noise) / 2))
    return i


def parse_sync(body):
    """SYNC の本体（source/sync.d の runSync）：(failedStage, [(装置, timeBase, result)], {コントローラ: [(running, timeUse, startAtNs)]})"""
    if not body:
        return None
    pos = 0

    def get(fmt):
        nonlocal pos
        v = struct.unpack_from("<" + fmt, body, pos)
        pos += struct.calcsize("<" + fmt)
        return v

    def name():
        nonlocal pos
        (n,) = get("Q")
        pos += n
        return body[pos - n:pos].decode()

    failed = get("IIq")[0]
    devs = [(name(), *get("II")) for _ in range(get("Q")[0])]
    ctrls = {}
    for _ in range(get("Q")[0]):
        x = name()
        ctrls[x] = [get("IIq") for _ in range(get("Q")[0])]
    assert pos == len(body), f"{len(body) - pos} trailing bytes"
    return failed, devs, ctrls


def zero_runs(x):
    """x がちょうど 0 の区間 [(開始, 長さ)]"""
    z = np.concatenate(([False], x == 0, [False]))
    e = np.flatnonzero(z[1:] != z[:-1])
    return [(int(a), int(b - a)) for a, b in zip(e[::2], e[1::2])]


def check_gaps(p):
    """抜けの一覧と，データの 0 が合わなければ理由の一覧"""
    bad = []
    end = 0
    size = min((len(x) for x in p["channels"]), default=0)
    for off, n, _ in p["gaps"]:
        if n <= 0 or off < end or off + n > size:
            bad.append(f"gap (offset {off}, count {n}) is empty, overlapping, unordered or outside {size} samples")
        end = off + n
    if p["dropped"] != sum(n for _, n, _ in p["gaps"]):
        bad.append(f"dropped {p['dropped']} != sum of gaps {p['gaps']}")
    for i, x in enumerate(p["channels"]):
        listed = np.zeros(len(x), bool)
        for off, n, _ in p["gaps"]:
            listed[off:off + n] = True
        if np.any(x[listed] != 0):
            bad.append(f"ch{i}: non-zero samples inside a listed gap")
        long = [(a, n) for a, n in zero_runs(np.where(listed, 1, x)) if n > ZERO_RUN]
        if long:
            bad.append(f"ch{i}: unlisted zero runs (offset, length) {long[:4]}")
    return bad


def check_part(p, at_ns, align, nch, n, rate, seq, late=False):
    """受信要求を開始より前に出した結果の Part を確かめ，理由の一覧を返す．at_ns は頼んだ（SYNC は応答の）開始時刻，
    nch・n・rate はチャネル数・サンプル数・レート，seq は開始した命令の cmdSeq"""
    bad = check_gaps(p)
    if [len(x) for x in p["channels"]] != [n] * nch:
        bad.append(f"sample counts {[len(x) for x in p['channels']]} (expected {nch} x {n})")
    if p["startSeq"] != seq:
        bad.append(f"startSeq {p['startSeq']} != {seq}")
    if not p["tickRate"] or not p["ticksPerSample"]:
        return bad + [f"no time (flags {p['flags']})"]
    if abs(p["tickRate"] / p["ticksPerSample"] - rate) > 1:
        bad.append(f"tickRate / ticksPerSample {p['tickRate']:g} / {p['ticksPerSample']} != rate {rate:g}")
    want = round(at_ns * p["tickRate"] / 1e9)
    if p["flags"] != (HAS_TIME | (LATE_START if late else 0)):
        bad.append(f"flags {p['flags']}")
    if p["originTick"] != want:
        bad.append(f"originTick {p['originTick']} != requested {want}")
    if p["firstTick"] != p["startTick"]:
        bad.append(f"firstTick {p['firstTick']} != startTick {p['startTick']}")
    if late:
        step = align * p["ticksPerSample"]
        if not (p["startTick"] > want and (p["firstTick"] - want) % step == 0):
            bad.append(f"firstTick {p['firstTick']} is not on the grid {want} + k * {step} (k > 0)")
    else:
        if p["startTick"] != want:
            bad.append(f"startTick {p['startTick']} != requested {want} ({(p['startTick'] - want) / p['ticksPerSample']:+g} samples)")
        if p["gaps"]:
            bad.append(f"gaps (offset, count, resumeTick) {p['gaps'][:4]}")
    return bad


def amplitude(x):
    """DC を除いた振幅の 99 パーセンタイル（バーストの比は 25 % なので，信号があればバーストの振幅）"""
    return float(np.percentile(np.abs(x - x.mean()), 99))


def present(amps, off):
    """全チャネルに信号がある．ほかのチャネルからの回り込みを通さないように，絶対値も最大のチャネルの 1/10 より大きいことを見る"""
    return len(amps) == len(off) > 0 and all(a > 5 * o and a > 0.1 * max(amps) for a, o in zip(amps, off))


def gone(amps, off):
    return len(amps) == len(off) > 0 and all(a < 2 * o for a, o in zip(amps, off))


def burst():
    x = np.zeros(BURST_N, np.complex64)
    x[BURST_AT:BURST_AT + BURST_LEN] = tone(1e6, BURST_LEN, 10e6)
    return x


def burst_onset(x):
    """最初のバーストの立ち上がり（振幅の半分を超える最初のサンプル）．読めなければ None"""
    y = np.abs(x - x[:BURST_AT // 2].mean())
    level, noise = np.percentile(y, 99), np.median(y[:BURST_AT // 2])
    return int(np.argmax(y > level / 2)) if level > 5 * noise else None


# ---- サーバ ----

def brief(recs):
    return [(x.type, x.source, x.message) for x in recs]


def expect_records(what, recs, allowed=lambda x: False):
    bad = brief(x for x in recs if not allowed(x))
    verdict(not bad, f"{what}: unexpected records {bad}" if bad else f"{what}: no unexpected record")


def devices_ok(b, results):
    """TIME_SYNC・SYNC の [(装置, timeBase, result)]：全装置があり，時刻のある装置は合わせた（0），無い装置は飛ばした（1）"""
    return results == [(d["name"], d["timeBase"], int(d["timeBase"] == 0)) for d in b.devices]


class Bench:
    def __init__(self, c, a, quiet=False):
        self.c, self.a, self.since = c, a, 0
        d = json.loads(self.call(DESCRIBE).body)
        self.devices = d["devices"]
        self.tx = [x for x in d["controllers"] if x["type"].startswith("CyclicTX")]
        self.rx = [x for x in d["controllers"] if x["type"].startswith("CyclicRX")]
        TX_NAMES[:] = [x["name"] for x in self.tx]
        self.types = {x["type"] for x in self.devices}
        self.base = max(x["timeBase"] for x in self.devices)
        if not quiet:
            print("server:", c.serverVersion)
            print("DESCRIBE:", json.dumps(d))
        self.records(show=not quiet)      # これより前の記録は見ない

    def call(self, cmd, target="", payload=b"", flags=0, want=ezsdr.OK):
        try:
            r = self.c.call(cmd, target, payload, flags)
        except KeyboardInterrupt:
            if self.a.cmd in TX_CMDS:      # このあとの後始末は，サーバが前の命令を終える（最大 60 秒）まで返らないことがある
                print("\nWARNING: 送信が続いているかもしれません．すぐ止めるには，サーバを止めてください（docker stop ezsdr-v31）", flush=True)
            raise
        if want is not None and r.status != want:
            verdict(False, f"cmd 0x{cmd:02X} {target!r}: status {r.status} (expected {want}), {[tuple(x) for x in r.records]}")
        return r

    def records(self, show=True):
        body = self.call(LOG_READ, payload=struct.pack("<Q", self.since)).body
        if not body:    # 失敗は call が FAIL にしている
            return []
        latest, _, recs = ezsdr.parseLog(body)
        self.since = latest
        if show:
            for x in recs:
                print(f"  ledger {x.type} count={x.count} cmdSeq={x.cmdSeq} source={x.source!r} message={x.message!r}")
        return recs

    def channels(self, ctrls):
        """コントローラの通しのチャネル：(名前, 番号, レート, 使えるキー)"""
        r = []
        for x in ctrls:
            for i, ch in enumerate(y for st in x["streamers"] for y in st["channels"]):
                r.append((x["name"], i, ch["rate"], ch["params"]))
        return r

    def start(self, ctrl, at=None, want=ezsdr.OK):
        r = self.call(START, ctrl, struct.pack("<QQ", at is not None, int(round((at or 0) * 1e9))), want=want)
        return r.cmdSeq, parse_entries(r.body, 4)    # wasRunning, action, timeUse, 予備

    def stop(self, ctrl):
        return parse_entries(self.call(STOP, ctrl).body, 2)     # wasRunning, state

    def stop_all(self, ctrls):
        """全部に STOP を送ってから結果を出す．全部が止まったと分かれば真"""
        bad = stop_tx(self.c, [x["name"] for x in ctrls])
        warn_stop(bad)
        for x in bad:
            verdict(False, f"STOP {x}")
        return not bad

    def stop_or_abort(self, ctrls):
        if not self.stop_all(ctrls):
            sys.exit("STOP に失敗したので，中止します")

    def get(self, ctrl, ch, key):
        r = self.call(GET_PARAM, ctrl, struct.pack("<Q", ch) + s(key))
        return struct.unpack("<d", r.body)[0] if r.status == ezsdr.OK else None

    def set(self, ctrl, ch, key, value, want=ezsdr.OK):
        r = self.call(SET_PARAM, ctrl, struct.pack("<Q", ch) + s(key) + struct.pack("<d", value), want=want)
        return r, struct.unpack("<d", r.body)[0] if r.status == ezsdr.OK else None

    def set_signal(self, ctrl, signals, flags=0, want=ezsdr.OK):
        dtype = DTYPES[ctrl["sampleType"]]
        parts = [struct.pack("<Q", len(signals))]
        for x in signals:
            x = ezsdr.typeConvert(x, np.complex64, dtype)
            parts += [struct.pack("<Q", len(x)), x.tobytes()]
        return self.call(TX_SET_SIGNAL, ctrl["name"], b"".join(parts), flags, want)

    def request(self, ctrl, n):
        return self.call(RX_REQUEST, ctrl["name"], struct.pack("<Q", n)).cmdSeq

    def fetch(self, ctrl, want=ezsdr.OK):
        r = self.call(RX_FETCH, ctrl["name"], struct.pack("<QQ", 1, 1), want=want)
        return r, parse_fetch(r.body, np.dtype(DTYPES[ctrl["sampleType"]]))

    def parts(self, res):
        if not res or res[0]["status"]:
            msg = (f"RX_FETCH returned no usable result: {[(r['status'], r['req']) for r in res]}, "
                   f"records {brief(self.records())}")
            verdict(False, msg)
            raise RuntimeError(msg)
        return res[0]["parts"]

    def fetch_for(self, ctrl, req):
        """要求 req の結果を取る．前の要求の残りの結果は捨てる"""
        for _ in range(64):
            _, res = self.fetch(ctrl)
            if not res or res[0]["req"] == req:
                return res
            print(f"  dropped a stale result of request {res[0]['req']}")
        return []

    def multi(self, ctrl):
        """UHD の 2 チャネル以上の受信ストリーマは時刻なしで開始できない（起動時は止まっていて，時刻なしの START は失敗する）"""
        return bool(self.types & set(USRP)) and any(len(x["channels"]) > 1 for x in ctrl["streamers"])

    def drain(self, ctrl):
        """残っている受信要求と結果を出し切る（受信を開始し，印の要求の結果まで取る）"""
        self.start(ctrl["name"], self.now() + 1.0 if self.multi(ctrl) else None)
        self.capture(ctrl, 16)

    def capture(self, ctrl, n):
        """(Part の一覧, 全チャネル)"""
        parts = self.parts(self.fetch_for(ctrl, self.request(ctrl, n)))
        return parts, [x for p in parts for x in p["channels"]]

    def time(self, dev):
        return parse_time(self.call(DEV_TIME_GET, dev).body)

    def now(self):
        """最初の装置の時刻 [s]．読めなければ 0（bladeRF の原点が無い）"""
        _, valid, tick, rate = self.time(self.devices[0]["name"])
        return tick / rate if valid else 0.0

    def sync_time(self):
        """全装置の時刻合わせ（TIME_SYNC）．動いているコントローラがあると断られるので，先に送信を止める（受信は呼び出し側が止める）"""
        self.stop_or_abort(self.tx)
        names = [d["name"] for d in self.devices]
        r = self.call(TIME_SYNC, payload=struct.pack("<Q", len(names)) + b"".join(s(x) for x in names))
        results = parse_time_sync(r.body)
        return verdict(r.status == ezsdr.OK and devices_ok(self, results),
                       f"TIME_SYNC: (name, timeBase, result) {results}")


# ---- 送信しない手順 ----

def check_start(b, ctrl, at, action, what):
    seq, e = b.start(ctrl["name"], at, ezsdr.ERROR if action == 3 else ezsdr.OK)
    n = len(ctrl["streamers"])
    use = 0 if at is None else (b.base or 3)
    was = int(action in (0, 2))     # 3（失敗）は，止まっている所からだけ使う
    verdict(len(e) == n and all(x[0] == was and x[1] == action and x[2] == (use if action in (1, 2) else 0) for x in e),
            f"{what} {ctrl['name']}: entries {e} (expected {n} x wasRunning {was}, action {action}, timeUse {use if action else 0})")
    return seq


def cmd_notx(a, b):
    b.stop_or_abort(b.tx)    # STOP は送信しない
    b.records()
    fresh_valid = [b.time(d["name"])[1] for d in b.devices]
    if "BladeRF" in b.types:
        verdict(not any(fresh_valid), f"bladeRF time is invalid before the first timed start (freshly started server only): {fresh_valid}")

    # S1：命令ごとの状態と記録
    r = b.call(STOP, "nosuch", want=ezsdr.ERROR)
    verdict([x.type for x in r.records] == ["COMMAND_REJECTED"] and r.records[0].cmdSeq == r.cmdSeq,
            "unknown target: ERROR with one COMMAND_REJECTED record of this command; the connection stays")
    for t in b.tx:
        nch = sum(len(x["channels"]) for x in t["streamers"])
        r = b.set_signal(t, [np.zeros(16, np.complex64)] * (nch + 1), want=ezsdr.ERROR)
        verdict([x.type for x in r.records] == ["TX_SIGNAL_REJECTED"] and r.records[0].cmdSeq == r.cmdSeq,
                f"{t['name']}: wrong number of signals is rejected")
    r = b.call(WAIT)
    verdict(ezsdr.parseWait(r.body) == [], "WAIT with nothing pending returns no entry")

    # S2：DESCRIBE
    for d in b.devices:
        want = 0 if d["type"] == "HackRF" else 2 if d["type"] == "BladeRF" else {"pps": 1, "local": 2}[a.timebase]
        verdict(d["timeBase"] == want, f"DESCRIBE {d['name']} ({d['type']}): timeBase {d['timeBase']} (expected {want}; 1 pps, 2 local, 0 none)")
    for name, ch, rate, _ in b.channels(b.tx + b.rx):
        verdict(rate is not None and abs(rate - a.rate) < 1, f"DESCRIBE {name} ch{ch}: rate {rate} (set {a.rate:g})")

    # S3：GET_PARAM・SET_PARAM（値の読み返し，範囲外，ほかのチャネルは変わらない）
    chans = b.channels(b.tx + b.rx)

    def snapshot():
        return {(n, c, k): b.get(n, c, k) for n, c, _, ks in chans for k in ks}

    for name, ch, _, keys in chans:
        for key in keys:
            before = snapshot()
            old = before[name, ch, key]
            for bad in (100e9 if key == "freq" else 1000.0,):
                r, _ = b.set(name, ch, key, bad, want=ezsdr.ERROR)
                verdict(r.records and r.records[0].type == "COMMAND_REJECTED" and snapshot() == before,
                        f"{name} ch{ch} {key}={bad:g}: rejected, nothing changed")
            # 送信の利得は送信しない手順では変えない（tx の手順で確かめる）
            if old is None or (key == "gain" and any(name == t["name"] for t in b.tx)):
                continue
            new = old + (5e5 if key == "freq" else gstep(b, False))    # HackRF Pro の経由の周波数（+1 MHz）は避ける
            try:
                _, actual = b.set(name, ch, key, new)
                after = snapshot()
            finally:
                restore(b, name, ch, {key: old})
            others = {k: v for k, v in after.items() if k != (name, ch, key)}
            verdict(actual is not None and abs(actual - new) <= (1e3 if key == "freq" else 1.5) and after[name, ch, key] == actual
                    and others == {k: v for k, v in before.items() if k != (name, ch, key)},
                    f"{name} ch{ch} {key} {old:g} -> {new:g}: read back {actual}, other channels unchanged")
    for x in b.tx + b.rx:
        nch = len(b.channels([x]))
        r, _ = b.set(x["name"], nch, "freq", 2.4e9, want=ezsdr.ERROR)
        verdict(r.records and r.records[0].type == "COMMAND_REJECTED", f"{x['name']}: channel {nch} (out of range) is rejected")
    b.records()

    # S2：START・STOP の本体（受信だけ）と，止まっている受信への RX_FETCH
    for x in b.rx:
        name, n = x["name"], len(x["streamers"])
        multi = b.multi(x)
        st = b.stop(name)
        boot = (int(not multi), 0)      # 起動直後の受信
        verdict(len(st) == n and all(e == boot for e in st), f"STOP {name} after boot: {st} (expected {n} x {boot})")
        st = b.stop(name)
        verdict(len(st) == n and all(e == (0, 0) for e in st), f"STOP stopped {name}: {st}")
        req = b.request(x, 8192)
        r, res = b.fetch(x, want=ezsdr.ERROR)
        verdict(res == [] and [y.type for y in r.records] == ["COMMAND_REJECTED"], f"RX_FETCH while stopped on {name}: ERROR, no result")
        seq = check_start(b, x, b.now() + 1.0 if multi else None, 1, "START stopped")
        res = b.fetch_for(x, req)
        verdict(bool(res) and res[0]["status"] == 0 and res[0]["req"] == req and all(p["startSeq"] == seq for p in res[0]["parts"]),
                f"{name}: the kept request is recorded after START (request {req}, result {[(r['req'], [p['startSeq'] for p in r['parts']]) for r in res]})")
        check_start(b, x, None, 0, "untimed START running")

    # S2：時刻
    b.stop_all(b.rx)
    b.sync_time()
    for d in b.devices:
        t0 = time.perf_counter()
        first = b.time(d["name"])
        time.sleep(1.0)
        second = b.time(d["name"])
        el = time.perf_counter() - t0
        if d["type"] == "HackRF":
            verdict(first[0] == 0 and not first[1], f"DEV_TIME_GET {d['name']}: {first}")
        elif d["type"] == "BladeRF":
            verdict(first[0] == d["timeBase"] and not first[1], f"DEV_TIME_GET {d['name']}: invalid after time sync (origin cleared): {first}")
        else:
            adv = (second[2] - first[2]) / second[3] if second[3] else 0
            now = first[2] / first[3] if first[3] else -1
            verdict(first[0] == d["timeBase"] and first[1] and second[1] and abs(adv - el) < 0.05 and 0 <= now < 3,
                    f"DEV_TIME_GET {d['name']}: base {first[0]}, {now:.3f} s after sync, advanced {adv:.3f} s in {el:.3f} s")

    # S2：時刻つきの開始（受信だけ）．止まっている所と，動いている所
    for x in b.rx:
        for action in (1, 2):
            at = b.now() + 1.0
            seq = check_start(b, x, at, action, "timed START")
            parts, _ = b.capture(x, 8192)
            time.sleep(0.2)
            recs = b.records()
            verdict(not recs, f"{x['name']}: no late record")
            if b.types & set(USRP + ("BladeRF",)):
                off = [p["startTick"] / p["tickRate"] - at if p["tickRate"] else None for p in parts]
                verdict(all(p["startSeq"] == seq for p in parts) and all(o is not None and abs(o) < 1e-6 for o in off),
                        f"{x['name']}: reserved start - requested time = {off} s")
        if "BladeRF" in b.types:
            _, valid, _, _ = b.time(b.devices[0]["name"])
            verdict(valid, "bladeRF time is valid after the first timed start")
            t1, p1 = b.now(), time.perf_counter()
            time.sleep(1.0)
            adv, el = b.now() - t1, time.perf_counter() - p1
            verdict(abs(adv - el) < 0.05, f"bladeRF time advanced {adv:.3f} s in {el:.3f} s")


def cmd_nowait(a, b):
    """S1b：二つの送信コントローラへの信号の書き込み（送信はしない）"""
    if len(b.tx) < 2:
        sys.exit("送信コントローラが 2 つ要ります（cfg_x310_replay.json）")
    tx = b.tx[:2]
    b.stop_or_abort(b.tx)
    sig = [[tone(1e6, a.n, a.rate)] * sum(len(x["channels"]) for x in t["streamers"]) for t in tx]
    b.set_signal(tx[0], sig[0]), b.set_signal(tx[1], sig[1])    # 1 回目の確保の時間を外す
    t0 = time.perf_counter()
    for t, x in zip(tx, sig):
        b.set_signal(t, x)
    seq = time.perf_counter() - t0
    t0 = time.perf_counter()
    acc = [b.set_signal(t, x, flags=ezsdr.NOWAIT, want=ezsdr.ACCEPTED) for t, x in zip(tx, sig)]
    r = b.call(WAIT)
    par = time.perf_counter() - t0
    w = ezsdr.parseWait(r.body) if r.body else []
    verdict([(e.cmdSeq, e.target, e.status) for e in w] == [(x.cmdSeq, t["name"], ezsdr.OK) for x, t in zip(acc, tx)],
            f"WAIT: {[(e.cmdSeq, e.target, e.status) for e in w]}")
    verdict(par < 0.8 * seq, f"two uploads of {a.n} samples: sequential {seq:.3f} s, NOWAIT + WAIT {par:.3f} s (pass if < 0.8 x sequential)")


# ---- 送信する手順 ----

def describe_tx(b):
    lines = [f"  装置 {d['name']}（{d['type']}）" for d in b.devices]
    for name, ch, _, _ in b.channels(b.tx):
        f, g = b.get(name, ch, "freq"), b.get(name, ch, "gain")
        lines.append(f"  {name} ch{ch}: 周波数 {f} Hz，送信の利得 {g}")
    return "\n".join(lines)


def onset_check(b, chans, d):
    time.sleep(0.2)
    verdict(not b.records(), "no late or error record")
    for i, x in enumerate(chans[:len(b.channels(b.tx))]):
        k = onset(x, d)
        verdict(k is not None and abs(k - d) <= ONSET_TOL, f"RX ch{i}: signal starts at sample {k} (expected {d} +- {ONSET_TOL})")


def restore(b, name, ch, values):
    """{キー: 値} を全部戻してみる．一つでも戻せなければ中止する（外側の finally が送信を止める）"""
    bad = [f"{key}={v:g}" for key, v in values.items() if b.set(name, ch, key, v, want=None)[0].status != ezsdr.OK]
    if bad:
        sys.exit(f"{name} ch{ch} の {', '.join(bad)} を戻せないので中止します．次に送信する前にサーバを起動し直してください")


def tx_setup(a, b, what):
    """--config を確かめ，周波数と利得を設定の値にして，確認を取る"""
    if not a.config:
        sys.exit(f"{a.cmd} には --config（サーバに渡した設定）が要ります")
    with open(a.config) as f:
        raw = json.load(f)
    cfg = config_values(raw)
    txch, rxch = b.channels(b.tx), b.channels(b.rx)
    rate = txch[0][2]
    b.stop_or_abort(b.tx)
    why = check_config(raw["devices"], cfg, b.devices, txch, b.get)
    if why:
        sys.exit(why)
    # 断るものは，何も書き換える前に断る
    if a.cmd != "tx" and not (cfg[True, "gain"] == 0 and cfg[True, "freq"] == cfg[False, "freq"] == 2.4e9
                              and all(r is not None and abs(r - 10e6) < 1 for _, _, r, _ in txch + rxch)):
        sys.exit(f"{a.cmd} は 2.4 GHz，10 MS/s，送信の利得 0 の設定だけで実行します")
    # 前の実行で上げた利得や周波数が残っていても，設定の値から始める
    tol = {"freq": 1e3, "gain": 1.5 if a.cmd == "tx" else 0.01}
    for is_tx, chs in ((True, txch), (False, rxch)):
        for name, ch, _, keys in chs:
            for key in keys:
                r, actual = b.set(name, ch, key, cfg[is_tx, key])
                if r.status != ezsdr.OK or abs(actual - cfg[is_tx, key]) > tol[key]:
                    sys.exit(f"{name} ch{ch} {key} を設定の値 {cfg[is_tx, key]:g} にできない（読み返し {actual}）ので，中止します")
    confirm(a, what + "\n" + describe_tx(b))
    b.records()
    return cfg, txch, rxch, rate


def cmd_tx(a, b):
    cfg, txch, rxch, rate = tx_setup(a, b, "次の設定で送信します（この手順の中の開始の繰り返しも含む）")
    n = 4096
    k = 0
    for t in b.tx:
        nch = sum(len(x["channels"]) for x in t["streamers"])
        b.set_signal(t, [tone(1e6 * (k + i + 1), n, rate) for i in range(nch)])
        k += nch
    d = int(round(D_SEC * rate))

    if not b.rx:
        for t in b.tx:
            b.start(t["name"])
        for name, ch, _, _ in txch:
            old = b.get(name, ch, "freq")
            input(f"アナライザで見る．Enter で {name} ch{ch} の周波数を +500 kHz：")
            try:
                b.set(name, ch, "freq", old + 5e5)
                input("このチャネルのピークだけが 500 kHz 動いたことを確かめて Enter（値を戻す）：")
            finally:
                restore(b, name, ch, {"freq": old})
        verdict(not b.records(), "no record left in the ledger")
        print("MANUAL: 受信コントローラが無いので，上の目視で合否を決める")
        return

    rx = b.rx[0]

    def measure():
        time.sleep(0.5)
        _, chans = b.capture(rx, 1 << 16)
        return [peak(x, rate) for x in chans]

    if "HackRF" in b.types:
        # HackRF Pro は，起動時に経由した周波数（設定の値 + 1 MHz）へ最初の開始の前に変えると，同調をやり直す（#36）
        if not a.fresh:
            print("NOT CHECKED: HackRF Pro の開始前の周波数変更（起動してから送信を一度も開始していないサーバで --fresh を付ける）")
        else:
            name, ch = txch[0][:2]
            confirm(a, f"{name} の周波数を {cfg[True, 'freq']:g} + 1 MHz にして，最初の送信を開始します")
            try:
                b.set(name, ch, "freq", cfg[True, "freq"] + 1e6)
                b.start(name)
                f = measure()[0][0]
                want = round(1e6 * n / rate) * rate / n + 1e6
                verdict(abs(f - want) < 100e3, f"first START on the detour frequency: RX peak {f / 1e3:.0f} kHz (expected {want / 1e3:.0f} kHz)")
            finally:
                try:
                    b.stop_or_abort(b.tx)
                finally:
                    restore(b, name, ch, {"freq": cfg[True, "freq"]})

    if b.base:  # 時刻のある装置：受信の d サンプル後に送信が始まる
        b.drain(rx)     # 残った要求があると，立ち上がりの位置がずれる
        b.stop_or_abort(b.rx)
        b.sync_time()
        print("-- stopped -> RX_REQUEST -> timed START (RX at T, TX at T + 2 ms)")
        req = b.request(rx, 2 * d)
        at = b.now() + 1.0
        check_start(b, rx, at, 1, "timed START")
        for t in b.tx:
            check_start(b, t, at + D_SEC, 1, "timed START")
        res = b.fetch_for(rx, req)
        parts = b.parts(res)
        verdict(res[0]["req"] == req, "the request issued before START is the one recorded")
        onset_check(b, [x for p in parts for x in p["channels"]], d)
        print("-- running -> timed START (action 2) -> RX_REQUEST")
        at = b.now() + 1.0
        check_start(b, rx, at, 2, "timed START running")
        for t in b.tx:
            check_start(b, t, at + D_SEC, 2, "timed START running")
        onset_check(b, b.capture(rx, 2 * d)[1], d)
    else:       # HackRF
        for t in b.tx:
            check_start(b, t, 1.0, 1, "timed START")
            check_start(b, t, 1.0, 2, "timed START running")
        verdict(not b.records(), "timed START: no record in the ledger")

    def one_changes(name, ch, key, delta, idx, is_tx):
        """(name, ch) を delta だけ変える．受信のチャネル idx だけが変わることを確かめる"""
        old = b.get(name, ch, key)
        before = measure()
        if is_tx and key == "gain":
            confirm(a, f"{name} ch{ch} の送信の利得を {old:g} -> {old + delta:g} dB に上げます")
        try:
            b.set(name, ch, key, old + delta)
            after = measure()
        finally:
            restore(b, name, ch, {key: old})
        for i, ((f0, p0), (f1, p1)) in enumerate(zip(before, after)):
            want_f = (delta if is_tx else -delta) if key == "freq" and i == idx else 0
            want_p = delta if key == "gain" and i == idx else 0
            ok = abs(f1 - f0 - want_f) < 20e3 and (key == "freq" or abs(p1 - p0 - want_p) < max(1.5, 0.4 * want_p))
            verdict(ok, f"{name} ch{ch} {key} {delta:+g}: RX ch{i} peak {f0 / 1e3:.0f} -> {f1 / 1e3:.0f} kHz, {p0:.1f} -> {p1:.1f} dB "
                        f"(expected {want_f / 1e3:+.0f} kHz{'' if key == 'freq' else f', {want_p:+g} dB'})")

    for t in b.tx:
        b.start(t["name"])
    print("-- SET_PARAM while streaming")
    for is_tx, chs in ((True, txch), (False, rxch)):
        for i, (name, ch, _, keys) in enumerate(chs[:len(txch)]):
            if "freq" in keys:
                one_changes(name, ch, "freq", 5e5, i, is_tx)
            if "gain" in keys:
                one_changes(name, ch, "gain", gstep(b, is_tx), i, is_tx)

    print("-- SET_PARAM while stopped, then START")
    step = gstep(b, True)
    for i, (name, ch, _, keys) in enumerate(txch):
        old = {key: b.get(name, ch, key) for key in keys}
        before = measure()
        b.stop_or_abort([t for t in b.tx if t["name"] == name])
        confirm(a, f"{name} を止めて ch{ch} の周波数を +500 kHz，利得を {old['gain']:g} -> {old['gain'] + step:g} dB にして開始します")
        try:
            b.set(name, ch, "freq", old["freq"] + 5e5)
            b.set(name, ch, "gain", old["gain"] + step)
            muted = measure()
            verdict(muted[i][1] < before[i][1] - 10, f"{name} ch{ch}: stays silent while stopped ({before[i][1]:.1f} -> {muted[i][1]:.1f} dB)")
            b.start(name)
            after = measure()
            gain = b.get(name, ch, "gain")
        finally:
            restore(b, name, ch, old)
        for j, ((f0, p0), (f1, p1)) in enumerate(zip(before, after)):
            if j == i:
                ok = gain is not None and abs(gain - old["gain"] - step) <= 1.5 and abs(f1 - f0 - 5e5) < 20e3 and p1 - p0 > step - 3
            else:
                ok = abs(f1 - f0) < 20e3 and abs(p1 - p0) < 1.5
            verdict(ok, f"{name} ch{ch} changed while stopped: RX ch{j} {f0 / 1e3:.0f} -> {f1 / 1e3:.0f} kHz, {p0:.1f} -> {p1:.1f} dB "
                        f"(expected {f'+500 kHz, +{step} dB' if j == i else 'no change'})")
    verdict(not b.records(), "no record left in the ledger")


# ---- S4・S5（送信しない） ----

def names_payload(*lists):
    return b"".join(struct.pack("<Q", len(x)) + b"".join(s(n) for n in x) for x in lists)


def do_sync(b, tx, rx):
    """SYNC を実行して判定する．成功なら ({コントローラ: ストリーマごとの startAtNs}, cmdSeq)，失敗なら None"""
    ctrls = tx + rx
    r = b.call(SYNC, payload=names_payload([d["name"] for d in b.devices], [x["name"] for x in tx], [x["name"] for x in rx])
               + struct.pack("<Q", MARGIN_NS))
    res = parse_sync(r.body)
    bases = {d["timeBase"] for d in b.devices} - {0}
    ok = (r.status == ezsdr.OK and res is not None and res[0] == 0 and devices_ok(b, res[1])
          and list(res[2]) == [x["name"] for x in ctrls]
          and all(len(res[2][x["name"]]) == len(x["streamers"]) > 0 for x in ctrls)
          and all(running == 1 and use in bases for v in res[2].values() for running, use, _ in v)
          # 装置が 1 台なら，送受信の全ストリーマが同じ開始時刻
          and (len(b.devices) > 1 or len({at for v in res[2].values() for _, _, at in v}) == 1))
    verdict(ok, f"SYNC: status {r.status}, failedStage {res and res[0]}, devices {res and res[1]}, "
                f"controllers (running, timeUse, startAtNs) {res and res[2]}, records {brief(r.records)}")
    return ({k: [e[2] for e in v] for k, v in res[2].items()}, r.cmdSeq) if ok else None


def judge_parts(b, parts, ats, rx, n, seq, what, late=False):
    nch = [len(x["channels"]) for x in rx["streamers"]]
    rate = [x["channels"][0]["rate"] for x in rx["streamers"]]
    if not len(parts) == len(ats) == len(nch):
        return verdict(False, f"{what}: {len(parts)} parts, {len(ats)} start times, {len(nch)} streamers")
    bad = [f"streamer {i}: {x}" for i, p in enumerate(parts)
           for x in check_part(p, ats[i], rx["alignSize"], nch[i], n, rate[i], seq, late)]
    info = [(p["flags"], p["startTick"], p["firstTick"], p["originTick"], p["gaps"][:4]) for p in parts]
    return verdict(not bad, f"{what}: (flags, startTick, firstTick, originTick, gaps) {info} {'; '.join(bad)}")


def timed_start(b, rx, at_ns):
    seq, e = b.start(rx["name"], at_ns / 1e9)
    verdict(all(x[1] == 1 and x[2] == (b.base or 3) for x in e) and len(e) == len(rx["streamers"]), f"timed START: entries {e}")
    return seq


def cmd_sync(a, b):
    if not b.rx or not b.base:
        sys.exit("受信コントローラと，時刻のある装置が要ります（cfg_x310_replay.json，cfg_x310_multi.json）")
    rx = b.rx[0]
    ns = len(rx["streamers"])
    b.stop_or_abort(b.tx)
    b.drain(rx)     # 受信を一度動かしておく（#46 の条件）
    b.records()

    for i in range(REPEAT):
        b.stop_or_abort(b.rx)
        print(f"-- TIME_SYNC + timed START {i + 1}/{REPEAT}")
        if not b.sync_time():
            continue
        req = b.request(rx, NREQ)
        at = int(np.ceil((b.now() + 1.0) * 1e3)) * 1_000_000
        seq = timed_start(b, rx, at)
        judge_parts(b, b.parts(b.fetch_for(rx, req)), [at] * ns, rx, NREQ, seq, f"timed START {i + 1}")
        expect_records(f"timed START {i + 1}", b.records())

    for i in range(REPEAT):
        b.stop_or_abort(b.rx)
        print(f"-- SYNC (rx only) {i + 1}/{REPEAT}")
        req = b.request(rx, NREQ)
        done = do_sync(b, [], [rx])
        if done is None:
            b.drain(rx)
            continue
        ats, seq = done
        judge_parts(b, b.parts(b.fetch_for(rx, req)), ats[rx["name"]], rx, NREQ, seq, f"SYNC {i + 1}")
        expect_records(f"SYNC {i + 1}", b.records())

    for i in range(REPEAT):
        b.stop_or_abort(b.rx)
        print(f"-- late timed START {i + 1}/{REPEAT}")
        time.sleep(max(0.0, 1.0 - b.now()))
        req = b.request(rx, NREQ)
        at = int((b.now() - 0.5) * 1e3) * 1_000_000
        seq = timed_start(b, rx, at)
        judge_parts(b, b.parts(b.fetch_for(rx, req)), [at] * ns, rx, NREQ, seq, f"late START {i + 1}", late=True)
        time.sleep(0.2)
        recs = b.records()
        verdict([x.type for x in recs] == ["RX_LATE_COMMAND"] and "could not start" in recs[0].message,
                f"one RX_LATE_COMMAND record: {brief(recs)}")


# ---- S4（送受信） ----

def capture_amps(b):
    time.sleep(0.5)
    return [amplitude(x) for x in b.capture(b.rx[0], NREQ)[1]]


def fmt(amps):
    return "[" + ", ".join(f"{x:.2e}" for x in amps) + "]"


def verify_silent(b, what):
    b.stop_or_abort(b.tx)
    amps = capture_amps(b)
    verdict(gone(amps, AMP_OFF), f"{what}: transmission stopped, RX amplitude {fmt(amps)} (noise {fmt(AMP_OFF)}, pass if < 2x)")


def prepare_burst(a, b, what):
    """送信の準備をして，送信していないときの振幅を測る"""
    global AMP_OFF
    if not b.rx or not b.tx or not b.base:
        sys.exit("送信と受信のコントローラと，時刻のある装置が要ります（cfg_x310_replay.json，cfg_x310_multi.json）")
    tx_setup(a, b, what)
    for t in b.tx:
        b.set_signal(t, [burst()] * sum(len(x["channels"]) for x in t["streamers"]))
    b.drain(b.rx[0])
    AMP_OFF = capture_amps(b)
    print(f"RX amplitude without transmission: {fmt(AMP_OFF)}")


def cmd_synctx(a, b):
    prepare_burst(a, b, f"SYNC で送受信を {REPEAT} 回始め直して送信します（周期 {BURST_N} サンプルのバースト，振幅 0.3）")
    rx = b.rx[0]
    onsets = []
    for i in range(REPEAT):
        b.stop_or_abort(b.rx)
        print(f"-- SYNC (tx + rx) {i + 1}/{REPEAT}")
        req = b.request(rx, 2 * BURST_N)
        done = do_sync(b, b.tx, [rx])
        if done is None:
            b.stop_or_abort(b.tx)
            b.drain(rx)
            continue
        ats, seq = done
        parts = b.parts(b.fetch_for(rx, req))
        judge_parts(b, parts, ats[rx["name"]], rx, 2 * BURST_N, seq, f"SYNC {i + 1}")
        k = [burst_onset(x) for p in parts for x in p["channels"]]
        onsets.append(k)
        amps = [amplitude(x) for p in parts for x in p["channels"]]
        verdict(present(amps, AMP_OFF), f"SYNC {i + 1}: signal on every channel, RX amplitude {fmt(amps)} (noise {fmt(AMP_OFF)})")
        verdict(len(k) == len(AMP_OFF) and all(x is not None and abs(x - BURST_AT) <= ONSET_TOL for x in k),
                f"SYNC {i + 1}: onset per channel {k} (expected {BURST_AT} +- {ONSET_TOL})")
        time.sleep(0.2)     # 送信の遅れた記録（underflow など）を，この回のうちに拾う
        expect_records(f"SYNC {i + 1}", b.records())
    flat = [x for k in onsets for x in k if x is not None]
    complete = len(onsets) == REPEAT and len(flat) == sum(map(len, onsets)) > 0
    spread = [max(c) - min(c) for c in zip(*onsets)] if complete else None
    verdict(complete and max(spread) <= 1, f"onset over {REPEAT} SYNCs: spread per channel {spread} samples (pass if <= 1), values {onsets}")
    verdict(complete and max(flat) - min(flat) <= 1, f"onset across channels: {sorted(set(flat))} (pass if within 1 sample)")
    verify_silent(b, "after synctx")


# ---- S6 ----

def say(**kw):
    print("@@" + json.dumps(kw), flush=True)


def cmd_child(a):
    """disconnect の子．送信を始めて接続を持ったまま待つ（親が kill する）"""
    if a.mode is None or sys.stdin.isatty():
        sys.exit("child は disconnect が起動するものです")
    signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGINT, signal.SIGTERM, signal.SIGHUP})

    def parent_gone():      # 親は stdin に書かないので，読めるのは EOF だけ
        return bool(select.select([sys.stdin], [], [], 0)[0])
    with ezsdr.EzSDRClient(a.host, a.port, stopOnDisconnect=a.flag) as c:
        b = Bench(c, a, quiet=True)
        try:
            if parent_gone():
                return
            if a.mode == "sync":
                if do_sync(b, b.tx, b.rx[:1]) is None:
                    return
                say(ready=True)
            else:
                for t in b.tx:
                    if parent_gone():
                        return
                    b.start(t["name"])
                say(ready=True, amps=capture_amps(b))
                if a.mode == "fetch":
                    req = b.request(b.rx[0], WAITING_N)
                    say(fetching=True)
                    b.fetch_for(b.rx[0], req)
                    say(fetched=True)
            select.select([sys.stdin], [], [], 60)     # 親が死ぬ（EOF）か 60 秒で，下で止めて終わる
        finally:
            warn_stop(stop_tx(c, TX_NAMES))


def kill_child():
    global CHILD
    if CHILD is not None:
        CHILD.kill()        # この子の PID だけ（SIGKILL）
        CHILD.wait()
        CHILD = None


def child_messages(proc, timeout=60):
    """子の出力を流しながら，@@ の行を順に返す"""
    buf, end = b"", time.monotonic() + timeout
    while True:
        while b"\n" not in buf:
            if not select.select([proc.stdout], [], [], max(0.0, end - time.monotonic()))[0]:
                raise RuntimeError("the child did not answer in time")
            got = os.read(proc.stdout.fileno(), 65536)
            if not got:
                raise RuntimeError("the child exited unexpectedly")
            buf += got
        line, buf = buf.split(b"\n", 1)
        text = line.decode(errors="replace")
        if text.startswith("@@"):
            yield json.loads(text[2:])
        else:
            global failures
            failures += text.startswith("FAIL:")
            print("  child| " + text)


def cmd_disconnect(a):
    global CHILD

    @contextlib.contextmanager
    def session(since=None):    # サーバは一度に一つの接続しか扱わないので，子が生きている間，親はつながない
        with ezsdr.EzSDRClient(a.host, a.port) as c:
            b = Bench(c, a, quiet=True)
            if since is not None:
                b.since = since
            yield b

    with ezsdr.EzSDRClient(a.host, a.port) as c:
        prepare_burst(a, Bench(c, a), "送信を始めるクライアントを kill する試験です（周期バースト，振幅 0.3．止まらなければ台本が STOP します）")

    for what, flag, mode in (("stopOnDisconnect", True, "start"), ("no flag", False, "start"),
                             ("kill during a waiting RX_FETCH", True, "fetch"), ("kill right after SYNC", True, "sync")):
        print(f"-- {what}")
        with session() as b:
            b.stop_or_abort(b.tx)
            b.drain(b.rx[0])
            b.records()
            since = b.since
        cmd = [sys.executable, "-u", os.path.abspath(__file__), "--host", a.host, "--port", str(a.port), "--mode", mode]
        # 起動して CHILD に入れるまで合図を保留する（kill する相手を失わないように）
        old = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM, signal.SIGHUP})
        try:
            CHILD = subprocess.Popen(cmd + (["--flag"] if flag else []) + ["child"],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, start_new_session=True)
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, old)
        try:
            messages = child_messages(CHILD)
            m = next(messages)
            if mode != "sync":
                verdict(present(m["amps"], AMP_OFF), f"{what}: signal present before the kill, RX amplitude {fmt(m['amps'])} (pass if > 5x noise)")
            if mode == "fetch":
                next(messages)
                time.sleep(0.5)
        finally:
            kill_child()
        with session(since) as b:
            time.sleep(0.5)
            recs = b.records()
            stopped = sorted({x.source for x in recs if x.type == "TX_STOPPED_ON_DISCONNECT"})
            want = sorted(t["name"] for t in b.tx) if flag else []
            verdict(stopped == want, f"{what}: TX_STOPPED_ON_DISCONNECT (type 13) from {stopped} (expected {want})")
            def closed_fetch(x):
                return mode == "fetch" and x.type == "COMMAND_REJECTED" and "closed the connection while waiting" in x.message

            if mode == "fetch":
                verdict(any(map(closed_fetch, recs)), f"{what}: the server was waiting in RX_FETCH when the client died: {brief(recs)}")
            expect_records(what, recs, lambda x: closed_fetch(x) or (flag and x.type == "TX_STOPPED_ON_DISCONNECT"))
            b.drain(b.rx[0])
            amps = capture_amps(b)
            ok = gone(amps, AMP_OFF) if flag else present(amps, AMP_OFF)
            verdict(ok, f"{what}: signal {'gone' if flag else 'still present'} after the kill, RX amplitude {fmt(amps)} (noise {fmt(AMP_OFF)})")
            verify_silent(b, what)
            expect_records(f"{what} (after the kill)", b.records())


def cleanup_tx(a):
    """送信する手順の後始末．子を kill してから，新しい接続で止める．STOP を送り終えるまで何も出力しない"""
    global failures
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, signal.SIG_IGN)
    kill_child()
    bad = stop_tx(ezsdr.EzSDRClient(a.host, a.port), TX_NAMES)
    warn_stop(bad)
    failures += len(bad)
    if AMP_OFF is not None and not bad:     # 途中で終わったときも，受信で確かめる
        try:
            with ezsdr.EzSDRClient(a.host, a.port) as c:
                b = Bench(c, a, quiet=True)
                b.drain(b.rx[0])
                amps = capture_amps(b)
            if not verdict(gone(amps, AMP_OFF), f"final check: no signal on RX, amplitude {fmt(amps)} (noise {fmt(AMP_OFF)})"):
                print("WARNING: STOP was acknowledged but RX still sees a signal; it may still be transmitting. "
                      "Stop the server (and power-cycle an X310)", flush=True)
        except BaseException as ex:  # noqa: BLE001
            verdict(False, f"final check could not receive ({ex!r}); STOP was acknowledged by every TX controller")
            print("WARNING: could not confirm by receiving that the transmission stopped. "
                  "If in doubt, stop the server (and power-cycle an X310)", flush=True)


# ---- 自己確認 ----

def selftest():
    import socket
    import threading

    body = struct.pack("<Q", 2) + struct.pack("<4I", 0, 1, 2, 0) + struct.pack("<4I", 1, 2, 2, 0)
    assert parse_entries(body, 4) == [(0, 1, 2, 0), (1, 2, 2, 0)]
    assert parse_time(struct.pack("<IIqd", 2, 1, 5, 2e8)) == (2, 1, 5, 2e8)
    assert parse_time_sync(struct.pack("<Q", 1) + s("A") + struct.pack("<II", 1, 0)) == [("A", 1, 0)] and parse_time_sync(b"") == []
    class Dead:     # 1 本目は中断，2 本目は state 2
        def call(self, cmd, target):
            if target == "TX0":
                raise KeyboardInterrupt
            return ezsdr.Reply(ezsdr.OK, [], struct.pack("<QII", 1, 1, 2 if target == "TX1" else 0), 1, 0, 0)

    assert [x[:3] for x in stop_tx(Dead(), ["TX0", "TX1", "TX2"])] == ["TX0", "TX1"]
    dev, ch = [{"name": "A"}], [("TX0", 0, 1e6, ["gain"])]
    assert check_config({"A": 0}, {(True, "gain"): 0}, dev, ch, lambda *_: 0.0) is None
    assert check_config({"B": 0}, {(True, "gain"): 0}, dev, ch, lambda *_: 0.0)
    assert check_config({"A": 0}, {(True, "gain"): 10}, dev, ch, lambda *_: 0.0)
    assert parse_entries(b"", 4) == [] and parse_fetch(b"", np.dtype(np.complex64)) == [] and parse_time(b"")[1] == 0
    here = os.path.dirname(os.path.abspath(__file__))
    for name, tx_gain, rx_gain in (("x310_replay", 0, 0), ("x310_multi", 0, 0), ("x310_loopdram", 0, None), ("hackrf", 0, 16), ("blade", 20, 30)):
        with open(os.path.join(here, f"cfg_{name}.json")) as f:
            v = config_values(json.load(f))
        assert v[True, "gain"] == tx_gain and v.get((False, "gain")) == rx_gain, (name, v)
    x = np.arange(4, dtype=np.complex64)
    part = struct.pack("<IIdQqqqQQQQqQ", 1, 20, 2e8, 7, 100, 120, 100, 2, 1, 1, 2, 160, 2) + 2 * (struct.pack("<Q", 4) + x.tobytes())
    r = parse_fetch(struct.pack("<Q", 1) + struct.pack("<3Q", 0, 3, 1) + part, np.dtype(np.complex64))
    q = r[0]["parts"][0]
    assert r[0]["req"] == 3 and q["startSeq"] == 7 and np.array_equal(q["channels"][1], x)
    assert (q["ticksPerSample"], q["firstTick"], q["originTick"], q["dropped"], q["gaps"]) == (20, 120, 100, 2, [(1, 2, 160)])

    rate = 10e6
    rng = np.random.default_rng(1)
    y = (rng.standard_normal(40000) + 1j * rng.standard_normal(40000)) * 1e-4
    y[20000:] += tone(1e6, 20000, rate)
    assert abs(onset(y, 20000) - 20000) < 64
    assert onset(y[:20000].repeat(2), 20000) is None
    assert abs(peak(y[20000:], rate)[0] - 1e6) < 1e3

    body = struct.pack("<IIqQ", 0, 0, 5_000_000, 1) + s("A") + struct.pack("<II", 1, 0) + struct.pack("<Q", 1) + s("R") + struct.pack("<QIIq", 1, 1, 1, 7)
    assert parse_sync(body) == (0, [("A", 1, 0)], {"R": [(1, 1, 7)]}) and parse_sync(b"") is None
    data = np.ones(1000, np.complex64)
    good = dict(flags=1, ticksPerSample=20, tickRate=2e8, startSeq=1, startTick=200000, firstTick=200000, originTick=200000,
                dropped=0, gaps=[], channels=[data, data])
    def cp(p, at, align, late=False):
        return check_part(p, at, align, 2, 1000, 1e7, 1, late)

    assert cp(good, 1_000_000, 16) == []
    assert cp(dict(good, channels=[]), 1_000_000, 16) and cp(dict(good, channels=[data, data[:0]]), 1_000_000, 16)
    assert cp(dict(good, startSeq=2), 1_000_000, 16) and cp(dict(good, ticksPerSample=40), 1_000_000, 16)
    for gaps in ([(900, 200, 0)], [(0, 100, 0), (50, 100, 0)], [(0, 0, 0)]):
        assert check_gaps(dict(good, gaps=gaps, dropped=sum(g[1] for g in gaps)))
    assert not present([1.0, 0.05], [1e-4, 1e-4]) and present([1.0, 0.5], [1e-4, 1e-4])    # 回り込みだけの ch1
    b = type("B", (), {"devices": [{"name": "A", "timeBase": 2}]})
    assert devices_ok(b, [("A", 2, 0)]) and not devices_ok(b, [("A", 2, 1)]) and not devices_ok(b, [])
    hole = data.copy()
    hole[:200] = 0
    listed = [(0, 200, 0)]
    assert cp(dict(good, channels=[data, hole]), 1_000_000, 16)     # 一覧に無い 0
    assert cp(dict(good, channels=[hole, hole], gaps=listed, dropped=200), 1_000_000, 16)    # 遅刻していないのに抜け
    assert check_gaps(dict(good, channels=[hole, hole], gaps=listed, dropped=200)) == []
    assert check_gaps(dict(good, gaps=listed, dropped=200))      # 一覧の区間が 0 でない
    assert cp(dict(good, startTick=200000 + 39920, firstTick=200000 + 39920), 1_000_000, 16)
    late = dict(good, flags=3, startTick=200000 + 320 * 7, firstTick=200000 + 320 * 7)
    assert cp(late, 1_000_000, 16, late=True) == []
    assert cp(dict(late, firstTick=late["firstTick"] + 20), 1_000_000, 16, late=True)
    assert cp(good, 1_000_000, 16, late=True)
    noise = (np.random.default_rng(2).standard_normal(2 * BURST_N) * 1e-4).astype(np.complex64)
    sig = noise + np.tile(burst(), 2)
    assert burst_onset(sig) == BURST_AT and burst_onset(noise) is None
    off = [amplitude(noise)]
    assert present([amplitude(sig)], off) and gone([amplitude(noise + 0.1)], off)
    assert not gone([amplitude(sig)], off) and not present([], []) and not gone([], [])

    # 偽のサーバ：挨拶と一つの応答（source/dispatcher.d の writeFrame の形）
    srv = socket.create_server(("127.0.0.1", 0))

    def serve():
        c, _ = srv.accept()
        c.recv(24, socket.MSG_WAITALL)
        c.sendall(struct.pack("<8sIIIIQ", b"EZSDR\0\0\0", 0, 1, 0, 0, 4) + b"fake")
        (n,) = struct.unpack("<Q", c.recv(8, socket.MSG_WAITALL))
        c.recv(n, socket.MSG_WAITALL)
        body = struct.pack("<Q", 1) + struct.pack("<2I", 1, 0)
        rec = struct.pack("<QIIQqqqq", 1, 1, 1, 5, 0, 0, -2**63, -2**63) + s("c") + s("m")
        frame = struct.pack("<IIIIQQQ", STOP, 1, 0, 0, 5, 1, 1) + rec + struct.pack("<Q", len(body)) + body
        c.sendall(struct.pack("<Q", len(frame)) + frame)
        c.close()

    threading.Thread(target=serve, daemon=True).start()
    with ezsdr.EzSDRClient(*srv.getsockname()) as c:
        r = c.call(STOP, "TX0")
    assert r.status == ezsdr.ERROR and r.records[0].cmdSeq == 5 and parse_entries(r.body, 2) == [(1, 0)]
    print("selftest OK")


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=8888)
    p.add_argument("--rate", type=float, default=10e6, help="設定ファイルのレート（DESCRIBE の確認と nowait の信号）")
    p.add_argument("--timebase", choices=("local", "pps"), default="local", help="USRP の timeref が external・gpsdo なら pps")
    p.add_argument("--n", type=int, default=8_000_000, help="nowait の信号のサンプル数")
    p.add_argument("--config", help="tx：サーバに渡した設定ファイル")
    p.add_argument("--fresh", action="store_true", help="tx：サーバを起動してから送信を一度も開始していない（HackRF Pro の開始前の周波数変更を確かめる）")
    p.add_argument("--yes", action="store_true", help="送信の前の確認を省く（オーナーに配線とアッテネータを確認したあとだけ）")
    p.add_argument("--mode", choices=("start", "fetch", "sync"), help=argparse.SUPPRESS)     # child
    p.add_argument("--flag", action="store_true", help=argparse.SUPPRESS)                    # child
    p.add_argument("cmd", choices=("selftest", "notx", "nowait", "tx", "sync", "synctx", "disconnect", "stop", "child"))
    a = p.parse_args()
    if a.cmd == "selftest":
        selftest()
        sys.exit()
    def interrupt(signum, frame):   # 端末が切れた，kill された：finally を通す（2 回目以降は無視）
        for sig in (signal.SIGHUP, signal.SIGTERM):
            signal.signal(sig, signal.SIG_IGN)
        raise KeyboardInterrupt

    for sig in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(sig, interrupt)

    if a.cmd == "stop":     # STOP を送るまで何も出力しない
        c = ezsdr.EzSDRClient(a.host, a.port)
        body = c.call(DESCRIBE).body
        bad = stop_tx(c, [x["name"] for x in json.loads(body)["controllers"] if x["type"].startswith("CyclicTX")])
        warn_stop(bad)
        sys.exit(bool(bad))
    if a.cmd == "child":
        cmd_child(a)
        sys.exit()
    try:
        if a.cmd == "disconnect":
            cmd_disconnect(a)
        else:
            with ezsdr.EzSDRClient(a.host, a.port) as c:
                {"notx": cmd_notx, "nowait": cmd_nowait, "tx": cmd_tx, "sync": cmd_sync, "synctx": cmd_synctx}[a.cmd](a, Bench(c, a))
    finally:
        # 途中で壊れた接続を引きずらないように，新しい接続で送信を止める
        if a.cmd in TX_CMDS:
            cleanup_tx(a)
    print(f"{failures} FAIL")
    sys.exit(failures != 0)
