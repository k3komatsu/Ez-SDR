"""
setParam・getParam で周波数と利得を変える機能（#40）の実機試験の台本（手順と合否の基準は README.md）．

  python3 setparam_bench.py [--host H] [--port P] [--yes] [--dev USRP0] <cmd>

  get KEY                       getParam を読んで表示する
  set KEY VALUE                 setParam を送り，前後の getParam と，増えた記録を表示する（tx-* は毎回確認を求める）
  tx start|stop [--ctrl TX0]    コントローラに周期 4096 の正弦波を設定して開始する，止める（開始は確認を求める）
  rx [--ctrl RX0] [--n N]       受信し，スペクトルのピーク周波数（中心からの差）と平均電力を表示する（送信しない）
  p6 --key KEY --a A --b B      同じ接続で，KEY の切り替えと受信の要求を交互に送り，受信結果が返ることを確かめる
                                （KEY は tx-freq か rx-freq だけ．tx-freq は確認を求める）
  p7 --kind multi|rfnoc|hackrf  断られる命令を送り，種類と文面，値が変わらないことを確かめる（確認を求める）
  sync [--key KEY]              SimpleClient.sync() を呼ぶ（P8，P9）．sync() は信号が設定された TX を開始するので，
                                呼ぶ直前に毎回確認を求める．--key を付けると，同じ値の setParam を挟んで 2 回呼ぶ

送信する，または送信の電力を変えうるのは tx start，tx-* の set，p6 の tx-freq，p7，sync（--yes で確認を省く）．
利得を上げる操作は，手順の中で毎回，配線とアッテネータをオーナーに確認する（README）．
"""
import argparse
import json
import os
import sys
import time

import numpy as np

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
import ezsdr  # noqa: E402


def confirm(args, what):
    if args.yes:
        return
    if input(f"{what}．配線とアッテネータをオーナーに確認しましたか？ [y/N] ").strip().lower() != "y":
        sys.exit("中止しました")


def verdict(ok, msg):
    print(("PASS: " if ok else "FAIL: ") + msg)


def show(recs, dev):
    for r in recs:
        if r.source == dev or r.source.startswith(dev + ":"):
            print(f"  ledger seq={r.seq} {r.type} count={r.count} source={r.source!r} message={r.message!r}")


def fetch(c):
    """記録を読む．errors が "ignore" の接続の fetchErrors() は常に [] を返す（ezsdr.py の _fetch）ので，読むときだけ一時的に "warn" に戻す．
    fetchErrors は _cmd を通らないので，自動の確認（警告）は走らない"""
    c.errors = "warn"
    try:
        return c.fetchErrors()
    finally:
        c.errors = "ignore"


def prepare(c):
    """記録簿を読める接続にする．警告は出さず（自動の確認で記録が読み済みにならないよう），記録は fetchErrors() で自分で読む"""
    if not c.supportsErrors:
        sys.exit("このサーバはエラーの記録簿に対応していません（#15）．試験できません")
    c.errors = "ignore"
    fetch(c)


def tone(f, n, fs, amp=0.3):
    k = round(f * n / fs)
    return (amp * np.exp(2j * np.pi * k * np.arange(n) / n)).astype(np.complex64), k * fs / n


def cmd_get(a, c):
    print(c.getParamFromDevice(a.dev, a.key))
    show(fetch(c), a.dev)


def cmd_set(a, c):
    if a.key.startswith("tx-"):
        confirm(a, f"{a.dev} の {a.key} を {a.value} にします（送信の周波数か電力が変わります）")
    fetch(c)
    print("before:", c.getParamFromDevice(a.dev, a.key))
    c.setParamToDevice(a.dev, a.key, a.value)
    print("after: ", c.getParamFromDevice(a.dev, a.key))
    show(fetch(c), a.dev)


def cmd_tx(a, c):
    tx = ezsdr.CyclicTransmitter(c, a.ctrl, dtype_wire=None)   # サーバの型に合わせる（HackRF は ComplexInt8）
    if a.sub == "start":
        confirm(a, f"{a.ctrl} の送信を開始します")
        sig, f = tone(a.tone, 4096, a.rate)
        tx.stopTransmitLoop()
        tx.setTransmitSignal([sig])
        tx.startTransmitLoop()
        print(f"{a.ctrl} started: tone {f / 1e6:.3f} MHz from the center")
    else:
        tx.stopTransmitLoop()
        print(f"{a.ctrl} stopped")


def measure(rx, n, rate):
    x = np.asarray(rx.receive(n)[0])
    p = np.abs(np.fft.fftshift(np.fft.fft(x * np.hanning(len(x))))) ** 2
    f = np.fft.fftshift(np.fft.fftfreq(len(x), 1 / rate))
    i = int(np.argmax(p))
    return f[i], 10 * np.log10(p[i] + 1e-30), 10 * np.log10(np.mean(np.abs(x) ** 2) + 1e-30)


def cmd_rx(a, c):
    rx = ezsdr.CyclicReceiver(c, a.ctrl, dtype_wire=None)
    rx.startReceiveLoop()
    pf, pdb, mdb = measure(rx, a.n, a.rate)
    print(f"peak {pf / 1e6:+.3f} MHz, peak {pdb:.1f} dB, mean power {mdb:.1f} dB (re 1.0)")


def cmd_p6(a, c):
    if a.key == "tx-freq":
        confirm(a, f"tx-freq を {a.a} と {a.b} の間で {a.n} 回切り替えます")
    rx = ezsdr.CyclicReceiver(c, a.rxctrl, dtype_wire=None)
    rx.startReceiveLoop()
    fetch(c)
    bad = 0
    t = time.perf_counter()
    for i in range(a.n):
        c.setParamToDevice(a.dev, a.key, a.a if i % 2 == 0 else a.b)
        x = rx.receive(a.nrx)    # 同じ接続で受信の要求を送り，結果が返ることを確かめる
        if x.shape[1] != a.nrx or not np.isfinite(x).all():
            bad += 1
        time.sleep(a.interval)
    print(f"{a.n} setParam + receive in {time.perf_counter() - t:.2f} s; last getParam:", c.getParamFromDevice(a.dev, a.key))
    recs = fetch(c)
    show(recs, a.dev)
    verdict(bad == 0, f"{a.n - bad}/{a.n} receives returned {a.nrx} samples")
    verdict(not any(r.type == "DEVICE_EXCEPTION" for r in recs), "no DEVICE_EXCEPTION (underflow/overflow counts are for the record, not pass/fail)")


def cmd_p7(a, c):
    confirm(a, "範囲外や不正な値を送ります（断られなければ送信の周波数や電力が変わります）")
    R = "COMMAND_REJECTED"
    hack = a.kind == "hackrf"
    cases = [
        ("tx-gain", "100", R, "100 is out of range"),
        ("ant", "1", R, "unknown key 'ant'"),
        ("tx-freq", '{"value": 1e9, "time": 1}', R, "invalid value" if hack else "unknown field 'time'"),
        ("tx-freq", "abc", R, "invalid value" if hack else "invalid value: not valid JSON"),
        ("tx-gain", "10\u0000abc", R, "invalid value" if hack else "contains a NUL byte"),
    ]
    if a.kind == "multi":
        cases.append(("tx-freq", '{"value": 1e9, "for-channels": [9]}', R, "channel 9 is not configured for TX"))
    if a.kind == "rfnoc":
        for port in ("0/Radio#0:4294967296", "0/Radio#0:0oops"):
            cases.append(("tx-gain", json.dumps({"value": 0, "for": [port]}), R, "is not a Radio port"))
        cases.append(("tx-freq", '{"value": 1e9, "for": ["0/Radio#9:0"]}', R, "is not configured for TX"))
    if hack:
        cases.append(("tx-gain", "48", R, "48 is out of range [0, 47]"))
        cases.append(("tx-freq", "7.3e9", R, "is out of range [1000000, 7250999999]"))
    if a.tx_only:
        cases.append(("rx-freq", "2.4e9", R, "this device has no RX channels"))

    keys = ("tx-freq", "tx-gain")
    base = {k: c.getParamFromDevice(a.dev, k) for k in keys}
    print("baseline:", base)
    for key, value, typ, expect in cases:
        fetch(c)
        c.setParamToDevice(a.dev, key, value)
        recs = [r for r in fetch(c) if r.source == a.dev]
        ok = any(r.type == typ and expect in r.message for r in recs)
        now = {k: c.getParamFromDevice(a.dev, k) for k in keys}     # 各命令の直後に，値が変わっていないことを確かめる
        verdict(ok and now == base, f"{key} {value!r}: expect {typ} {expect!r}; got {[(r.type, r.message) for r in recs]}; values {'unchanged' if now == base else 'CHANGED ' + str(now)}")
        if now != base:
            sys.exit("断られずに値が変わりました．以降の命令は送りません．止めて，値を確かめてください")


def cmd_sync(a, c):
    # SimpleClient は自分の接続を持つ．サーバは一度に一つの接続しか処理しないので，main は別の接続を開かずに呼ぶ（c は None）
    with ezsdr.SimpleClient(a.host, a.port, a.ntx, a.nrx) as s:
        prepare(s.client)
        calls = 2 if a.key else 1
        for i in range(calls):
            confirm(a, "SimpleClient.sync() を呼びます（信号が設定されたTXコントローラは送信を開始します）")
            s.sync()
            print(f"sync() #{i + 1} returned")
            if a.key and i == 0:
                cur = json.loads(s.client.getParamFromDevice(a.dev, a.key))
                s.client.setParamToDevice(a.dev, a.key, json.dumps(next(iter(cur.values()))))   # 同じ値を設定する
        recs = fetch(s.client)
        show(recs, a.dev)
        bad = [r for r in recs if r.type in ("DEVICE_EXCEPTION", "RX_LATE_COMMAND", "DEVICE_ERROR")]
        verdict(not bad, f"no DEVICE_EXCEPTION / RX_LATE_COMMAND / DEVICE_ERROR ({len(recs)} records)")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=8888)
    p.add_argument("--yes", action="store_true", help="アッテネータの確認を省く")
    p.add_argument("--dev", default="USRP0")
    p.add_argument("--rate", type=float, default=10e6, help="tx start，rx：設定のレート（周波数の計算に使う．HackRF の例は 20e6）")
    sp = p.add_subparsers(dest="cmd", required=True)
    q = sp.add_parser("get"); q.add_argument("key")
    q = sp.add_parser("set"); q.add_argument("key"); q.add_argument("value")
    q = sp.add_parser("tx"); q.add_argument("sub", choices=["start", "stop"]); q.add_argument("--tone", type=float, default=1e6)
    q.add_argument("--ctrl", default="TX0")
    q = sp.add_parser("rx"); q.add_argument("--n", type=int, default=1 << 16); q.add_argument("--ctrl", default="RX0")
    q = sp.add_parser("p6"); q.add_argument("--a", required=True); q.add_argument("--b", required=True)
    q.add_argument("--key", choices=["tx-freq", "rx-freq"], required=True)
    q.add_argument("--n", type=int, default=100); q.add_argument("--interval", type=float, default=0.01)
    q.add_argument("--nrx", type=int, default=4096); q.add_argument("--rxctrl", default="RX0")
    q = sp.add_parser("p7"); q.add_argument("--kind", choices=["multi", "rfnoc", "hackrf"], required=True)
    q.add_argument("--tx-only", action="store_true", help="装置が送信だけ（rx-freq も断られるか確かめる）")
    q = sp.add_parser("sync"); q.add_argument("--key", default=None, help="間に同じ値の setParam を挟む（例：rx-gain）")
    q.add_argument("--ntx", type=int, default=1); q.add_argument("--nrx", type=int, default=1)
    a = p.parse_args()
    if a.cmd == "sync":
        return cmd_sync(a, None)
    with ezsdr.EzSDRClient(a.host, a.port) as c:
        prepare(c)
        globals()["cmd_" + a.cmd](a, c)


if __name__ == "__main__":
    main()
