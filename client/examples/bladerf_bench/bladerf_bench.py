"""
bladeRF 2.0 micro の実機試験の台本（手順と合否の基準は README.md）．T4，T5，T7 の送信・受信は ../setparam_bench/setparam_bench.py を使う．

  python3 bladerf_bench.py [--host H] [--port P] t2 [--n 1000000] [--times 10]
  python3 bladerf_bench.py [--host H] [--port P] [--dev BLADE0] t3 [--n 4096] [--align 4096]
  python3 bladerf_bench.py [--host H] [--port P] [--dev BLADE0] [--yes] t6 [--times 20] [--amp 0.5]
  python3 bladerf_bench.py [--host H] [--port P] [--yes] t7 --container <サーバのコンテナ名> [--rate 10e6]
  python3 bladerf_bench.py [--host H] [--port P] [--yes] t8 --seconds 600 [--n 1000000]

t2，t3 は送信しない（bladeRF の受信だけ）．**t6，t7，t8 は bladeRF が送信する（TX1 → アッテネータ → RX1）．実行の前に，配線と 30 dB 以上のアッテネータをオーナーに確認する**
（スクリプトも送信の前に確認を求める．`--yes` で省けるが，オーナーに確認したあとだけ使う）．
"""
import argparse
import os
import subprocess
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


def confirm(a, what):
    if a.yes:
        return
    if input(f"{what}．配線（TX1 → アッテネータ → RX1）と 30 dB 以上のアッテネータをオーナーに確認しましたか？ [y/N] ").strip().lower() != "y":
        sys.exit("中止しました")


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


def zadoff_chu(n, root=25):
    k = np.arange(n)
    return np.exp(-1j * np.pi * root * k * (k + 1) / n).astype(np.complex64)


def settle(c, ctrl):
    """そのコントローラのスレッドが，これまでの命令を処理し終えるまで待ち（最大 10 秒），その間の記録を返す（読むと消える）"""
    c.errors = "warn"
    try:
        return c._fetch(None, 10000, ctrl)
    finally:
        c.errors = "ignore"


def stop_tx(a, c):
    """後片付け：元の接続を閉じてから，新しい接続で送信を止める（途中で壊れた接続や，読みかけの応答を引きずらない．setparam_bench.py の先例）．
    例外や Ctrl+C のあとでも試みる．失敗しても本体の例外を隠さない"""
    try:
        c.__exit__(None, None, None)
    except Exception:  # noqa: BLE001
        pass
    try:
        c2 = ezsdr.EzSDRClient(a.host, a.port)
        c2.__enter__()
        try:
            ezsdr.CyclicTransmitter(c2, a.txctrl).stopTransmitLoop()
        finally:
            c2.__exit__(None, None, None)
    except Exception as e:  # noqa: BLE001
        print(f"WARNING: stopTransmitLoop failed: {e}（サーバのコンテナ名で止めて，送信が止まったことを確かめる）")


def show(recs, tag=""):
    for r in recs:
        print(f"  {tag}ledger {r.type} count={r.count} source={r.source!r} message={r.message!r}")


def cmd_t6(a, c):
    """sync() を a.times 回繰り返し，毎回 receive(4096) して，送った系列との相互相関の頂点の位置と強さを記録する．送信の準備の時間も測る"""
    confirm(a, f"{a.dev} の TX1 から利得（設定の値）で送信します．この手順の中の再開（sync の繰り返しを含む）はすべてこの確認の範囲です")
    n = 4096
    sig = (a.amp * zadoff_chu(n)).astype(np.complex64)
    tx = ezsdr.CyclicTransmitter(c, a.txctrl)
    rx = ezsdr.CyclicReceiver(c, a.ctrl)
    rx.changeAlignSize(n)
    ref = np.fft.fft(sig)
    peaks, ratios, bad, errs = [], [], 0, 0
    try:
        tx.stopTransmitLoop()
        tx.setTransmitSignal([sig])
        # 送信の準備の時間（sync_config + enable_module）：時刻なしの開始の命令を送り，コントローラが処理し終えるまでを測る
        settle(c, a.txctrl)
        t = time.perf_counter()
        tx.startTransmitLoop()
        recs = settle(c, a.txctrl)
        begin = time.perf_counter() - t
        tx.stopTransmitLoop()
        recs += settle(c, a.txctrl)
        print(f"startTransmitLoop (untimed) was processed in {begin * 1000:.0f} ms")
        show(recs)
        errs += len(recs)
        for i in range(a.times):
            ezsdr.syncUSRPLoopTXRX(c, [a.dev], [tx], [rx])
            x = np.asarray(rx.receive(n)[0])
            recs = settle(c, a.txctrl) + records(c)
            show(recs, f"[{i}] ")
            errs += len(recs)
            bad += any(r.type in ("TX_TIME_ERROR", "RX_LATE_COMMAND") for r in recs)
            cc = np.abs(np.fft.ifft(np.fft.fft(x) * np.conj(ref)))      # 周期 n の信号の円相関．頂点の位置は，受信の先頭と送信の周期の位相差
            peaks.append(int(np.argmax(cc)))
            ratios.append(float(cc.max() / (np.median(cc) + 1e-30)))
    finally:
        try:
            rx.stopReceiveLoop()
        except Exception:  # noqa: BLE001
            pass
        stop_tx(a, c)
    print("peak positions:", peaks)
    print("peak / median:", [f"{r:.0f}" for r in ratios])
    spread = max(peaks) - min(peaks) if peaks else -1
    # 周期の頂点が 0 と n-1 にまたがるときは，円周上の幅で見る
    circ = min(max((p - peaks[0]) % n for p in peaks), max((peaks[0] - p) % n for p in peaks)) if peaks else -1
    verdict(errs == 0, f"the ledger is empty over the whole procedure ({errs} records; DEVICE_ERROR, TX_TIME_ERROR, RX_LATE_COMMAND and the others all count)")
    verdict(bool(ratios) and min(ratios) >= a.min_ratio, f"correlation peak / median >= {a.min_ratio:g} in every sync (provisional threshold; min {min(ratios) if ratios else 0:.0f})")
    verdict(circ <= 1, f"peak position spread {circ} samples (pass if <= 1; 1 may be the half-sample offset of the two counters, write it in the results; linear spread {spread})")
    verdict(begin < 0.15, f"the start of transmit took {begin * 1000:.0f} ms (pass if < 150 ms)")


def cmd_t7(a, c):
    """underrun を起こして検出を確かめ，すぐ止めて別の波形で開始し，古い波形が先に出ないことを自分の RX で確かめる（TX1 → アッテネータ → RX1）"""
    confirm(a, f"{a.dev} の TX1 から利得（設定の値）で送信します．この手順の中の再開はすべてこの確認の範囲です")
    n = 1 << 16
    def tone(f, amp=0.5):
        k = round(f * n / a.rate)
        return (amp * np.exp(2j * np.pi * k * np.arange(n) / n)).astype(np.complex64), k * a.rate / n
    A, fa = tone(100e3)
    B, fb = tone(300e3)
    tx = ezsdr.CyclicTransmitter(c, a.txctrl)
    rx = ezsdr.CyclicReceiver(c, a.ctrl)
    recs = []
    try:
        tx.stopTransmitLoop()
        tx.setTransmitSignal([A])
        settle(c, a.txctrl)
        records(c)      # 試験の前のカーソル．ここから先の記録を全部数える
        tx.startTransmitLoop()
        recs += settle(c, a.txctrl)
        time.sleep(1.0)
        # underrun：サーバのコンテナを 0.5 秒止める（コンテナ名で）．解除の直後に止めて，別の波形で開始する
        subprocess.run(["docker", "pause", a.container], check=True)
        time.sleep(0.5)     # libbladeRF の空きバッファー待ちの上限（1000 ms）より短く
        subprocess.run(["docker", "unpause", a.container], check=True)
        tx.stopTransmitLoop()
        recs += settle(c, a.txctrl)     # 停止（古い波形の排出の待ちを含む）が終わってから，受信と B の開始に進む
        tx.setTransmitSignal([B])
        rx.startReceiveLoop()
        tx.startTransmitLoop()
        x = np.asarray(rx.receive(a.nsamples)[0])
        recs += settle(c, a.txctrl) + records(c)
    finally:
        try:
            rx.stopReceiveLoop()
        except Exception:  # noqa: BLE001
            pass
        stop_tx(a, c)
    recs += settle(c, a.txctrl) + records(c)
    show(recs)
    uf = [r for r in recs if r.type == "TX_UNDERFLOW"]
    verdict(len(uf) >= 1, f"{len(uf)} TX_UNDERFLOW records after pausing the server for 0.5 s (also check the TX LED by eye)")
    # 8192 サンプルごとに A と B の周波数の強さを見て，最初にどちらかが出た区間で判定する．
    # 全体の電力のしきい値は使わない（自己ループでは信号が弱く，開始前の雑音と DC を信号と数える）
    m = 8192
    f = np.fft.fftfreq(m, 1 / a.rate)
    w = np.hanning(m)
    lv = np.array([[np.abs(np.fft.fft(x[i:i + m] * w))[np.abs(f - v) < 3e3].max() for v in (fa, fb)] for i in range(0, len(x) - m + 1, m)])
    on = np.flatnonzero(lv.max(axis=1) > 0.1 * lv.max())     # 最も強い区間から -20 dB まで
    ia, ib = lv[on[0]]
    verdict(ib > ia and lv[:, 1].max() == lv.max(), f"the first signal after the restart is the {'new' if ib > ia else 'old'} waveform (block {on[0]}; new {fb / 1e3:+.0f} kHz, old {fa / 1e3:+.0f} kHz)")


def cmd_t8(a, c):
    """送信ループを続けながら receive を繰り返す（a.seconds 秒）．開始から停止の完了までの記録簿の件数を数える"""
    confirm(a, f"{a.txctrl} の送信を {a.seconds} 秒続けます．この手順の中の再開はすべてこの確認の範囲です")
    sig = (0.5 * zadoff_chu(4096)).astype(np.complex64)
    tx = ezsdr.CyclicTransmitter(c, a.txctrl)
    rx = ezsdr.CyclicReceiver(c, a.ctrl)
    counts, nrx, t0 = {}, 0, time.perf_counter()
    def add(recs):
        for r in recs:
            counts[r.type] = counts.get(r.type, 0) + r.count
        show(recs)
    try:
        tx.stopTransmitLoop()
        tx.setTransmitSignal([sig])
        settle(c, a.txctrl)
        records(c)      # 試験の前のカーソル．開始のエラーも数えるため，これ以降は捨てない
        tx.startTransmitLoop()
        rx.startReceiveLoop()
        add(settle(c, a.txctrl))
        t0 = time.perf_counter()
        while time.perf_counter() - t0 < a.seconds:
            rx.receive(a.n)
            nrx += 1
            add(records(c))
    finally:
        try:
            rx.stopReceiveLoop()
        except Exception:  # noqa: BLE001
            pass
        stop_tx(a, c)
        add(settle(c, a.txctrl))        # 停止の完了まで
        add(records(c))
    print(f"{nrx} receives of {a.n} samples in {time.perf_counter() - t0:.0f} s; ledger counts: {counts}")
    verdict(not counts, "no records (10 and 30.72 MSPS: pass if empty; 40 and 61.44 MSPS: no verdict, write the counts in the results)")


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=8888)
    p.add_argument("--ctrl", default="RX0")
    p.add_argument("--dev", default="BLADE0", help="t3，t6：装置名")
    p.add_argument("--txctrl", default="TX0", help="t6，t8：送信のコントローラ名")
    p.add_argument("--yes", action="store_true", help="送信の前の確認を省く（オーナーに配線とアッテネータを確認したあとだけ）")
    sp = p.add_subparsers(dest="cmd", required=True)
    q = sp.add_parser("t2"); q.add_argument("--n", type=int, default=1000000); q.add_argument("--times", type=int, default=10)
    q = sp.add_parser("t3"); q.add_argument("--n", type=int, default=4096); q.add_argument("--align", type=int, default=4096)
    q = sp.add_parser("t6"); q.add_argument("--times", type=int, default=20); q.add_argument("--amp", type=float, default=0.5)
    q.add_argument("--min-ratio", type=float, default=20.0, help="相関の頂点／中央値のしきい値（仮の値）")
    q = sp.add_parser("t7"); q.add_argument("--container", required=True, help="サーバのコンテナ名（docker pause・unpause に使う）")
    q.add_argument("--rate", type=float, default=10e6); q.add_argument("--nsamples", type=int, default=1 << 21)
    q = sp.add_parser("t8"); q.add_argument("--seconds", type=float, default=600); q.add_argument("--n", type=int, default=1000000)
    a = p.parse_args()
    c = open_client(a)
    try:
        {"t2": cmd_t2, "t3": cmd_t3, "t6": cmd_t6, "t7": cmd_t7, "t8": cmd_t8}[a.cmd](a, c)
    finally:
        c.__exit__(None, None, None)
