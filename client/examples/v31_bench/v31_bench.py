"""
v3.1 の S1〜S3 を実機で確かめる台本（手順と合否の基準は README.md）．ezsdr.py の低い層（call，parseWait，parseLog）だけを使う．

  python3 v31_bench.py selftest                                        # 装置もサーバも使わない
  python3 v31_bench.py [--host H] [--port P] [--rate R] [--timebase local|pps] notx    # 送信しない
  python3 v31_bench.py [--host H] [--port P] [--n N] nowait            # 送信しない（送信信号の書き込みだけ）
  python3 v31_bench.py [--host H] [--port P] [--yes] --config CFG [--fresh] tx    # **送信する**．CFG はサーバに渡した設定
  python3 v31_bench.py [--host H] [--port P] stop                      # 送信を全部止める
"""
import argparse
import builtins
import json
import os
import signal
import struct
import sys
import time

import numpy as np

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
import ezsdr  # noqa: E402

# 命令の番号（source/controller/package.d:219-235）
LOG_READ, TIME_SYNC, WAIT, DESCRIBE, DEV_TIME_GET = 0x02, 0x03, 0x05, 0x01, 0x10
START, STOP, SET_PARAM, GET_PARAM, TX_SET_SIGNAL, RX_REQUEST, RX_FETCH, RX_SET_ALIGN = \
    0x20, 0x21, 0x22, 0x23, 0x30, 0x40, 0x41, 0x42

DTYPES = {"ComplexFloat32": np.complex64, "ComplexFloat64": np.complex128,
          "ComplexInt16": ezsdr.complex_int16, "ComplexInt8": ezsdr.complex_int8}
USRP = ("MultiUSRP", "UHD_RFNoC", "USRP_TX_LoopDRAM")
D_SEC = 2e-3    # 受信の開始から送信の開始までの差
ONSET_TOL = 500     # 立ち上がりの位置の許容（サンプル）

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


# ---- サーバ ----

class Bench:
    def __init__(self, c, a):
        self.c, self.a, self.since = c, a, 0
        d = json.loads(self.call(DESCRIBE).body)
        self.devices = d["devices"]
        self.tx = [x for x in d["controllers"] if x["type"].startswith("CyclicTX")]
        self.rx = [x for x in d["controllers"] if x["type"].startswith("CyclicRX")]
        TX_NAMES[:] = [x["name"] for x in self.tx]
        self.types = {x["type"] for x in self.devices}
        self.base = max(x["timeBase"] for x in self.devices)
        print("server:", c.serverVersion)
        print("DESCRIBE:", json.dumps(d))
        self.records()      # これより前の記録は見ない

    def call(self, cmd, target="", payload=b"", flags=0, want=ezsdr.OK):
        try:
            r = self.c.call(cmd, target, payload, flags)
        except KeyboardInterrupt:
            if self.a.cmd == "tx":      # このあとの後始末は，サーバが前の命令を終える（最大 60 秒）まで返らないことがある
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
            raise RuntimeError("RX_FETCH returned no usable result")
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
        self.stop_all(self.tx)
        names = [d["name"] for d in self.devices]
        r = self.call(TIME_SYNC, payload=struct.pack("<Q", len(names)) + b"".join(s(x) for x in names))
        results = parse_time_sync(r.body)
        return verdict(r.status == ezsdr.OK and [x[0] for x in results] == names and all(x[2] in (0, 1) for x in results),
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
        if multi:
            check_start(b, x, None, 3, "untimed START of a multi-channel streamer")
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


def cmd_tx(a, b):
    if not a.config:
        sys.exit("tx には --config（サーバに渡した設定）が要ります")
    with open(a.config) as f:
        raw = json.load(f)
    cfg = config_values(raw)
    txch, rxch = b.channels(b.tx), b.channels(b.rx)
    rate = txch[0][2]
    b.stop_or_abort(b.tx)
    why = check_config(raw["devices"], cfg, b.devices, txch, b.get)
    if why:
        sys.exit(why)
    # 前の実行で上げた利得や周波数が残っていても，設定の値から始める
    for is_tx, chs in ((True, txch), (False, rxch)):
        for name, ch, _, keys in chs:
            for key in keys:
                if b.set(name, ch, key, cfg[is_tx, key])[0].status != ezsdr.OK:
                    sys.exit(f"{name} ch{ch} {key} を設定の値にできないので，中止します")
    confirm(a, "次の設定で送信します（この手順の中の開始の繰り返しも含む）\n" + describe_tx(b))
    b.records()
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
        b.stop_all(b.rx)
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
    p.add_argument("cmd", choices=("selftest", "notx", "nowait", "tx", "stop"))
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
    try:
        with ezsdr.EzSDRClient(a.host, a.port) as c:
            {"notx": cmd_notx, "nowait": cmd_nowait, "tx": cmd_tx}[a.cmd](a, Bench(c, a))
    finally:
        # 途中で壊れた接続を引きずらないように，新しい接続で送信を止める．STOP を送り終えるまで何も出力しない
        if a.cmd == "tx":
            bad = stop_tx(ezsdr.EzSDRClient(a.host, a.port), TX_NAMES)
            warn_stop(bad)
            failures += len(bad)
    print(f"{failures} FAIL")
    sys.exit(failures != 0)
