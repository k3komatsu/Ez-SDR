"""
bladeRF 2.0 micro の受信の実機試験の台本（手順と合否の基準は README.md．T2，T3）．T4 は ../setparam_bench/setparam_bench.py を使う．

  python3 bladerf_bench.py [--host H] [--port P] t2 [--n 1000000] [--times 10]
  python3 bladerf_bench.py [--host H] [--port P] [--dev BLADE0] t3 [--n 4096] [--align 4096]

どちらも送信しない（bladeRF の受信だけ）．
"""
import argparse
import os
import sys
import time

import numpy as np

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
import ezsdr  # noqa: E402


def verdict(ok, msg):
    print(("PASS: " if ok else "FAIL: ") + msg)


def records(c):
    """記録簿を読む（読むと消える）．errors が "ignore" の接続の fetchErrors() は [] を返すので，読むときだけ "warn" に戻す"""
    c.errors = "warn"
    try:
        return c.fetchErrors()
    finally:
        c.errors = "ignore"


def open_client(a):
    c = ezsdr.EzSDRClient(a.host, a.port)
    c.__enter__()
    if not c.supportsErrors:
        sys.exit("このサーバはエラーの記録簿に対応していません（#15）")
    c.errors = "ignore"
    records(c)
    return c


def receiver(c, ctrl):
    # dtype_cpu を wire と同じにして，サーバの値をそのまま受ける（ComplexInt16 の下位 4 bit を見るため）
    wire = ezsdr.CyclicReceiver(c, ctrl, dtype_wire=None).dtype_wire
    return ezsdr.CyclicReceiver(c, ctrl, dtype_wire=wire, dtype_cpu=wire), wire


def cmd_t2(a, c):
    rx, wire = receiver(c, a.ctrl)
    rx.startReceiveLoop()
    bad = 0
    for i in range(a.times):
        x = rx.receive(a.n)
        ok = x.shape == (1, a.n)
        if wire == ezsdr.complex_int16:
            re, im = x["real"].astype(np.int64).ravel(), x["imag"].astype(np.int64).ravel()
            lowzero = bool(((re & 15) == 0).all() and ((im & 15) == 0).all())    # 12 bit を 4 bit 左へずらした値
            full = 32752
            noise = np.std(re) > 0 and np.max(np.abs(re)) < full + 1
            ok = ok and lowzero and noise
            print(f"  {i}: shape {x.shape}, std {np.std(re):.1f}, max {np.max(np.abs(re))}, low 4 bits zero: {lowzero}")
        else:
            y = x.ravel()
            noise = np.std(y.real) > 0 and np.max(np.abs(y.real)) < 1.0
            ok = ok and noise and np.isfinite(y).all()
            print(f"  {i}: shape {x.shape}, std {np.std(y.real):.4f}, max {np.max(np.abs(y.real)):.4f}")
        bad += not ok
    rx.stopReceiveLoop()
    recs = records(c)
    for r in recs:
        print(f"  ledger {r.type} count={r.count} source={r.source!r} message={r.message!r}")
    verdict(bad == 0, f"{a.times - bad}/{a.times} receives returned {a.n} samples of noise (not all zero, not saturated)")
    verdict(not recs, "the error ledger is empty")


def cmd_t3(a, c):
    rx, _ = receiver(c, a.ctrl)
    rx.changeAlignSize(a.align)
    # 試験の最初に受信を止め，原点を未定に戻す．サーバは起動直後から受信中なので，止めないと最初の開始の命令は何もしない
    rx.stopReceiveLoop()
    c.setParamToDevice(a.dev, "set_time_unknown_pps_to_zero", "0")
    time.sleep(0.5)
    records(c)
    # 未来の時刻：この開始が原点を決める．先頭のサンプルは，開始の命令の 0.5 秒後に来る（予約が効いた確認）．late は記録されない
    t = time.perf_counter()
    rx.startReceiveLoop(ezsdr.onTime(0.5))
    x = rx.receive(a.n)
    dt = time.perf_counter() - t
    rx.stopReceiveLoop()
    time.sleep(0.2)
    recs = records(c)
    verdict(x.shape == (1, a.n) and not recs and 0.4 <= dt < 1.5,
            f"future onTime(0.5): {x.shape[1]} samples after {dt:.2f} s (expected about 0.5 s), {len(recs)} records")
    # 過去の時刻：late になり，格子の上の時刻から受信が続く．古いサンプルが返ってはいけない
    def past(label, wait, when):
        time.sleep(wait)
        t = time.perf_counter()
        rx.startReceiveLoop(ezsdr.onTime(when))
        x = rx.receive(a.n)
        dt = time.perf_counter() - t
        rx.stopReceiveLoop()
        time.sleep(0.2)
        recs = records(c)
        late = [r for r in recs if r.type == "RX_LATE_COMMAND"]
        for r in recs:
            print(f"  ledger {r.type} count={r.count} source={r.source!r} message={r.message!r}")
        # 古いサンプルが記録なしで即座に返ると dt が小さい．late なら格子の余裕（0.1 秒）だけ待つ
        verdict(len(late) == 1 and x.shape == (1, a.n) and dt >= 0.09,
                f"{label}: {len(late)} RX_LATE_COMMAND, {x.shape[1]} samples after {dt:.2f} s (expected >= 0.1 s)")
    # (a) 古い過去（原点から 0 秒．上流の TIME_PAST でも late になるので，latePending の確認にはならない）
    past("past onTime(0.0)", 0.0, 0.0)
    # (b) 止めた位置の少し後：未来側は原点 + 約 0.5 秒まで読んだので，0.2 秒待った今は約 0.7 秒．0.6 秒は過去だが，
    #     未読のバッファーに残っている見込み（推測）．latePending が無いと古いサンプルが記録なしで返る
    past("past onTime(0.6) after 0.2 s wait", 0.2, 0.6)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=8888)
    p.add_argument("--ctrl", default="RX0")
    p.add_argument("--dev", default="BLADE0", help="t3：装置名")
    sp = p.add_subparsers(dest="cmd", required=True)
    q = sp.add_parser("t2"); q.add_argument("--n", type=int, default=1000000); q.add_argument("--times", type=int, default=10)
    q = sp.add_parser("t3"); q.add_argument("--n", type=int, default=4096); q.add_argument("--align", type=int, default=4096)
    a = p.parse_args()
    c = open_client(a)
    try:
        {"t2": cmd_t2, "t3": cmd_t3}[a.cmd](a, c)
    finally:
        c.__exit__(None, None, None)
