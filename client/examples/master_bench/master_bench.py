"""
master に入った直しのうち，実機で未確認のものの試験の台本（手順と合否の基準は README.md）．

  python3 master_bench.py [--host H] [--port P] [--yes] [--rate R] <cmd> [<sub>] [opts]

装置なしで動くのは r25 big と ledger だけ．送信するのは m26 --tx，txstart，r19 swap，r33，r34（--yes で確認を省く）．
"""
import argparse
import random
import socket
import sys
import threading
import time
import os
import warnings

import numpy as np

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
import ezsdr  # noqa: E402
import sigdatafmt  # noqa: E402

U8, U64 = np.uint8, np.uint64


def confirm(args):
    if args.yes:
        return
    if input("送信します．配線とアッテネータをオーナーに確認しましたか？ [y/N] ").strip().lower() != "y":
        sys.exit("中止しました")


def tone(f, n, fs, amp=0.3):
    """周期 n の複素正弦波．周波数は fs/n の整数倍に丸める．(信号, 実際の周波数) を返す"""
    k = round(f * n / fs)
    return (amp * np.exp(2j * np.pi * k * np.arange(n) / n)).astype(np.complex64), k * fs / n


def bin_db(x, fs, f):
    """周波数 f に最も近いビンの強さの，スペクトルの中央値に対する大きさ [dB]"""
    seg = np.asarray(x[0][:1 << 18])
    p = np.abs(np.fft.fft(seg * np.hanning(len(seg)))) ** 2
    i = int(round(f / fs * len(seg))) % len(seg)
    return 10 * np.log10(p[i] / np.median(p) + 1e-30)


def stop_tx(host, port, ctrl="TX0"):
    """送信を止める．書きかけの命令の途中で割り込まれた接続は使えないので，新しい接続で送る
    （呼ぶ前に自分の接続を閉じておく）．失敗しても WARNING を出して例外を投げ直す（Ctrl-C も）"""
    try:
        with ezsdr.EzSDRClient(host, port) as c:
            ezsdr.CyclicTransmitter(c, ctrl).stopTransmitLoop()
    except BaseException as e:
        print(f"WARNING: could not stop {ctrl}: {e!r}; stop the server and power-cycle the X310")
        raise


def peak(x, fs):
    """先頭チャネルのスペクトルのピーク周波数 [Hz] と，中央値に対する大きさ [dB]"""
    seg = np.asarray(x[0][:1 << 18])
    p = np.abs(np.fft.fftshift(np.fft.fft(seg * np.hanning(len(seg))))) ** 2
    f = np.fft.fftshift(np.fft.fftfreq(len(seg), 1 / fs))
    i = int(np.argmax(p))
    return f[i], 10 * np.log10(p[i] / np.median(p) + 1e-30)


def ledger(host, port):
    """記録簿を since=0 で全部表示する．サーバが処理する接続は一度に一つなので，呼ぶ前に自分の接続を閉じておく"""
    with ezsdr.EzSDRClient(host, port) as c:
        recs = c.fetchErrors(since=0)
    print(f"--- ledger: {len(recs)} records")
    for r in recs:
        print(f"seq={r.seq} {r.type} count={r.count} source={r.source!r} message={r.message!r}")
    return recs


def sync_dev(c, dev):
    """次の PPS で装置の時刻を 0 にする．戻った時点の経過時間 [s] が装置の時刻にほぼ等しい"""
    c.setParamToDevice(dev, "set_time_unknown_pps_to_zero", "[]")
    time.sleep(1.5)
    c.getParamFromDevice(dev, "wait_set_time_unknown_pps")
    return time.perf_counter()


def raw_tx(c, ctrl, signals):
    """長さの違う信号も送れる生の設定命令（CyclicTransmitter.setTransmitSignal は配列にするので送れない）"""
    msg = sigdatafmt.valueToBytes(0b00010000, U8)
    for s in signals:
        msg += sigdatafmt.valueToBytes(len(s), U64) + sigdatafmt.arrayToBytes(s, np.complex64)
    with c._cmd(ctrl):
        c.sendMsg(ctrl, sigdatafmt.valueToBytes(0, U64) + msg)


def raw_get(c, rx, mx, mn):
    """受信結果の取得を，最大数 mx・最小数 mn で送る．返った結果の数を返す"""
    msg = sigdatafmt.valueToBytes(0b00010101, U8) + sigdatafmt.valueToBytes(mx, U64) + sigdatafmt.valueToBytes(mn, U64)
    with c._cmd():
        rx.sendMsgWQ(msg, b'')
        return int(sigdatafmt.readIntFromSock(c.sock, U64))


def close(c):
    if c is not None and c.sock is not None:
        c.__exit__(None, None, None)


def verdict(ok, text):
    print(("OK   " if ok else "FAIL ") + text)


V2_RATE = 20e6     # config_examples/old/x310_UBX_TXRX.json の rate


def cmd_m26(a, c):
    if a.tx:
        confirm(a)      # sync() が前回の信号を送りうるので，最初に確認する
    try:
        with ezsdr.SimpleClient(a.host, a.port, 1, 1) as s:
            s.sync()    # 信号が無いので TX_SIGNAL_REJECTED の警告が 1 回出てよい（#19）
            x = s.receive(4096)
            verdict(x.shape == (1, 4096) and np.isfinite(x).all() and np.abs(x).max() > 0, f"receive: shape={x.shape}")
            if a.tx:
                sig, f = tone(1e6, 20000, V2_RATE)
                s.txs[0].setTransmitSignal([sig])
                s.sync()
                time.sleep(0.5)
                pf, db = peak(s.receive(1 << 16), V2_RATE)
                verdict(abs(pf - f) < 20e3 and db > 20, f"peak {pf / 1e6:.3f} MHz (expect {f / 1e6:.3f}), {db:.1f} dB above median")
    finally:       # 送信なしのつもりでも，古い信号が送られていたら止める
        stop_tx(a.host, a.port)


def cmd_txstart(a, c):
    confirm(a)
    n = 4096
    tx = ezsdr.CyclicTransmitter(c, "TX0")
    s, f = tone(1e6, n, a.rate)
    tx.stopTransmitLoop()
    tx.setTransmitSignal([s])
    tx.startTransmitLoop()
    print(f"TX0 started: tone {f / 1e6:.3f} MHz (center + offset). Now run docker stop -t 40.")


def cmd_stop(a, c):
    stop_tx(a.host, a.port)
    print("TX0 stopTransmitLoop sent.")


def cmd_pause(a, c):
    c.stopController("TX0")
    print("TX0 paused (stopController).")


def cmd_r16(a, c):
    rx = ezsdr.CyclicReceiver(c, "RX0")
    dev = a.dev
    if a.sub == "h1":
        rx.stopReceiveLoop()
        t = time.perf_counter()
        with warnings.catch_warnings(record=True) as w:
            warnings.simplefilter("always")
            x = rx.receive(1000)
        dt = time.perf_counter() - t
        verdict(x.shape[1] == 0 and dt < 1 and any("Receive loop is not running" in str(e.message) for e in w), f"stopped receive: shape={x.shape}, {dt:.2f} s, warnings={[str(e.message) for e in w]}")
        rx.startReceiveLoop()
        x = rx.receive(2000)
        verdict(x.shape == (1, 2000), f"after start: shape={x.shape}")
    elif a.sub == "h2":
        t = time.perf_counter()
        try:
            rx.receiveResponseOnly()
            verdict(False, "no exception")
        except RuntimeError as e:
            verdict(time.perf_counter() - t < 1, f"RuntimeError in {time.perf_counter() - t:.2f} s: {e}")
        print("server alive:", len(c.fetchErrors(since=0)), "records")
    elif a.sub == "h3":
        rx.stopReceiveLoop()
        t0 = sync_dev(c, dev)   # 装置の時刻は戻った時点で 0.5〜1.5 秒（PPS の位置による）なので，窓を広くとる
        rx.startReceiveLoop(ezsdr.onTime(time.perf_counter() - t0 + 5.0))
        t = time.perf_counter()
        with warnings.catch_warnings(record=True) as w:
            warnings.simplefilter("always")
            x = rx.receive(1000)
        dt = time.perf_counter() - t
        verdict(x.shape == (1, 1000) and 3 < dt < 7 and not w, f"timed start: shape={x.shape}, {dt:.1f} s, warnings={len(w)}")
    elif a.sub == "h4":
        t = time.perf_counter()
        with warnings.catch_warnings(record=True) as w:
            warnings.simplefilter("always")
            x = rx.receive(a.n)
        verdict(x.shape == (1, a.n) and not w, f"long receive: shape={x.shape}, {time.perf_counter() - t:.0f} s, warnings={len(w)}")
    elif a.sub == "h5":
        t_start = time.time()
        unplug = []
        threading.Thread(target=lambda: (input("USRP のケーブルを抜いたら Enter: "), unplug.append(time.time())), daemon=True).start()
        with warnings.catch_warnings(record=True) as w:
            warnings.simplefilter("always")
            x = rx.receive(a.n)
        end = time.time()
        print(f"returned shape={x.shape} after {end - t_start:.0f} s; since unplug: {end - unplug[0]:.0f} s" if unplug else f"returned shape={x.shape}; Enter was not pressed")
        print("warnings:", [str(e.message) for e in w])
    elif a.sub == "h6":      # MultiUSRP．過去の時刻の開始
        rx.stopReceiveLoop()
        sync_dev(c, dev)
        time.sleep(1)
        rx.startReceiveLoop(ezsdr.onTime(0.001))
        t = time.perf_counter()
        with warnings.catch_warnings(record=True) as w:
            warnings.simplefilter("always")
            x = rx.receive(1000)
        dt = time.perf_counter() - t
        verdict(x.shape[1] == 0 and 55 < dt < 80, f"past-time start: shape={x.shape}, {dt:.0f} s, warnings={[str(e.message) for e in w]}")
        rx.stopReceiveLoop()
        rx.startReceiveLoop()
        x = rx.receive(1000)
        verdict(x.shape == (1, 1000), f"stop -> start -> receive: shape={x.shape}")
    elif a.sub == "h7":      # サーバを maxReceiveBytes=a.maxbytes で起動しておく．H1 のあとに通る
        rx.stopReceiveLoop()
        rx.receive(1000)    # 捨てられる要求
        rx.startReceiveLoop()
        n = int(a.maxbytes // 8)
        x = rx.receive(n)
        verdict(x.shape == (1, n), f"full-size request after an abandoned one: shape={x.shape}")


def cmd_r19(a, c):
    tx = ezsdr.CyclicTransmitter(c, "TX0")
    if a.sub == "nosig":
        tx.startTransmitLoop()      # 信号を一度も設定していないサーバで
    elif a.sub == "empty":
        tx.setTransmitSignal(np.zeros((1, 0)))
    elif a.sub == "swap":
        confirm(a)
        rx = ezsdr.CyclicReceiver(c, "RX0")
        try:
            tx.stopTransmitLoop()
            s, f = tone(1e6, 4096, a.rate)
            tx.setTransmitSignal([s])
            tx.startTransmitLoop()
            time.sleep(1)
            pf, db = peak(rx.receive(1 << 18), a.rate)
            verdict(abs(pf - f) < 20e3 and db > 20, f"first: {pf / 1e6:.3f} MHz (expect {f / 1e6:.3f}), {db:.1f} dB")
            for _ in range(30):         # 送信中に，長さの違う信号へ次々に差し替える
                s, f = tone(random.choice([-3e6, -1e6, 2e6, 3e6]), random.randrange(100, 50000, 2), a.rate)
                tx.setTransmitSignal([s])
                time.sleep(random.random() * 0.2)
            time.sleep(1)
            pf, db = peak(rx.receive(1 << 18), a.rate)
            verdict(abs(pf - f) < 20e3 and db > 20, f"last: {pf / 1e6:.3f} MHz (expect {f / 1e6:.3f}), {db:.1f} dB")
        finally:
            close(c)
            stop_tx(a.host, a.port)
    close(c)
    ledger(a.host, a.port)


def cmd_r20(a, c):
    rx = ezsdr.CyclicReceiver(c, "RX0")
    if a.sub in ("zero", "big"):
        rx.changeAlignSize(0 if a.sub == "zero" else 2**32 + 1)
        x = rx.receive(4096)
        verdict(x.shape == (1, 4096), f"receive after the rejected change: shape={x.shape}")
    else:
        n, bad = 8192, 0
        for i in range(30):
            rx.receiveRequestOnly(n)
            rx.changeAlignSize(random.randrange(1000, 20000))
            x = rx.receiveResponseOnly()
            if x.shape != (1, n) or not np.isfinite(x).all() or np.abs(x).max() == 0:
                bad += 1
                print(f"round {i}: bad result shape={x.shape}")
        rx.changeAlignSize(4096)
        verdict(bad == 0, f"{bad} bad results in 30 rounds")
    close(c)
    ledger(a.host, a.port)


def cmd_r21(a, c):
    rx = ezsdr.CyclicReceiver(c, "RX0")
    if a.sub == "zero":
        try:
            rx.receiveRequestOnly(0)
            verdict(False, "request of 0 samples was accepted")
        except RuntimeError as e:
            verdict("70" in str(e), str(e))
    elif a.sub == "count":
        for mx, mn in ((1, 2), (2000, 1025)):
            n = raw_get(c, rx, mx, mn)
            verdict(n == 0, f"max={mx} min={mn}: {n} results")
        print("server alive:", len(c.fetchErrors(since=0)), "records")
    else:       # maxbytes．サーバを maxReceiveBytes=a.maxbytes で起動しておく
        m = int(a.maxbytes // 8)
        part = int(m * 0.6)
        with warnings.catch_warnings():
            warnings.simplefilter("ignore")
            for n, expect in ((m + 1, "F"), (part, "S"), (part, "F")):
                try:
                    rx.receiveRequestOnly(n)
                    got = "S"
                except RuntimeError:
                    got = "F"
                verdict(got == expect, f"request {n}: {got} (expect {expect})")
            x = rx.receiveResponseOnly()
            verdict(x.shape == (1, part), f"first request result: shape={x.shape}")
            x = rx.receive(part)
            verdict(x.shape == (1, part), f"request after the result was taken: shape={x.shape}")
    close(c)
    ledger(a.host, a.port)


def cmd_r25(a, c):
    if a.sub == "big":      # 装置なし．本体の長さが 2**34 を超える命令
        with socket.create_connection((a.host, a.port), timeout=5) as sk:
            sigdatafmt.writeStringToSock(sk, "3.0.11")
            sigdatafmt.writeStringToSock(sk, "@server")
            sigdatafmt.writeIntToSock(sk, 2**34 + 1, U64)
            try:
                got = sk.recv(1)
            except ConnectionError:
                got = b''
            verdict(got == b'', "server closed the connection without reading the body")
    else:       # stall．結果を読まずに 75 秒待つ
        rx = ezsdr.CyclicReceiver(c, "RX0")
        rx.receiveRequestOnly(a.n)
        msg = sigdatafmt.valueToBytes(0b00010101, U8) + sigdatafmt.valueToBytes(1, U64) * 2
        rx.sendMsgWQ(msg, b'')
        print(f"not reading the {a.n}-sample result; waiting 75 s ...")
        time.sleep(75)
    close(c)
    recs = ledger(a.host, a.port)
    key = "Message too large" if a.sub == "big" else "Send to the client timed out"
    verdict(any(key in r.message for r in recs), f"ledger has '{key}'")


def cmd_r33(a, c):
    confirm(a)
    tx = ezsdr.CyclicTransmitter(c, "TX0")
    s1, f1 = tone(1e6, 16384, a.rate)
    s2, f2 = tone(-2.5e6, 8192, a.rate)
    rx = None if a.no_rx else ezsdr.CyclicReceiver(c, "RX0")

    def look(name, expect):
        if rx is None:
            input(f"{name}：アナライザで信号を確かめて Enter（S1 は {f1 / 1e6:.3f} MHz，S2 は {f2 / 1e6:.3f} MHz）: ")
            return
        x = rx.receive(1 << 18)
        d1, d2 = bin_db(x, a.rate, f1), bin_db(x, a.rate, f2)
        if expect is None:      # 雑音の 1 ビンは中央値の 10 dB を超えにくい
            verdict(max(d1, d2) < 10, f"{name}: no tone (S1 bin {d1:.1f} dB, S2 bin {d2:.1f} dB)")
        else:
            pf, db = peak(x, a.rate)
            verdict(abs(pf - expect) < 20e3 and db > 20, f"{name}: {pf / 1e6:.3f} MHz (expect {expect / 1e6:.3f}), {db:.1f} dB")

    try:
        tx.stopTransmitLoop()
        if a.sub == "t1":
            tx.setTransmitSignal([s1, s1])
            tx.startTransmitLoop()
            time.sleep(1)
            look("before", f1)
            raw_tx(c, "TX0", [s1, s2])
            time.sleep(1)
            look("after the mismatched set", f1)
        else:
            raw_tx(c, "TX0", [s1, s2])
            tx.startTransmitLoop()
            time.sleep(1)
            look("after start", None)
    finally:
        close(c)
        stop_tx(a.host, a.port)
    ledger(a.host, a.port)


def cmd_r34(a, c):
    """#34：再生中は同じ長さの差し替えだけを受ける．CyclicTransmitter.setTransmitSignal は全チャネルに同じ長さを送るので，これで足りる"""
    confirm(a)
    tx = ezsdr.CyclicTransmitter(c, "TX0")
    rx = None if a.no_rx else ezsdr.CyclicReceiver(c, "RX0")
    s1, f1 = tone(1e6, 16384, a.rate)
    s2, f2 = tone(-2.5e6, 8192, a.rate)       # 半分の長さ，S1 と違う周波数
    s3, f3 = tone(-2.5e6, 16384, a.rate)      # 同じ長さで別の周波数

    def look(name, expect, absent):
        if rx is None:
            input(f"{name}：アナライザで確かめて Enter（出るのは {expect / 1e6:.3f} MHz，出ないのは {absent / 1e6:.3f} MHz）: ")
            return
        x = rx.receive(1 << 18)
        pf, db = peak(x, a.rate)
        dab = bin_db(x, a.rate, absent)
        verdict(abs(pf - expect) < 20e3 and db > 20 and dab < 10,
                f"{name}: {pf / 1e6:.3f} MHz (expect {expect / 1e6:.3f}), {db:.1f} dB, other tone {dab:.1f} dB")

    try:
        tx.stopTransmitLoop()
        tx.setTransmitSignal([s1, s1])
        tx.startTransmitLoop()
        time.sleep(1)
        look("before", f1, f2)
        if a.sub == "t4":
            tx.setTransmitSignal([s2, s2])    # 長さが違う：断られ，S1 が続く
            time.sleep(1)
            look("after the shorter set (rejected)", f1, f2)
        elif a.sub == "t5":
            tx.setTransmitSignal([s3, s3])    # 同じ長さ：その場で S3 になる．命令が戻ってから 2 秒あとに受ける
            time.sleep(2)
            look("after the same-length set", f3, f1)
        else:
            tx.stopTransmitLoop()             # S1 の再生中から止めて，S1 と違う周波数の短い S2 を設定する
            tx.setTransmitSignal([s2, s2])
            tx.startTransmitLoop()
            time.sleep(1)
            look("after stop, set, start", f2, f1)
    finally:
        close(c)
        stop_tx(a.host, a.port)
    ledger(a.host, a.port)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=8888)
    p.add_argument("--yes", action="store_true", help="アッテネータの確認を省く")
    p.add_argument("--rate", type=float, default=10e6, help="設定のレート（信号の周波数の計算に使う）")
    p.add_argument("--dev", default="USRP0")
    sp = p.add_subparsers(dest="cmd", required=True)
    q = sp.add_parser("m26"); q.add_argument("--tx", action="store_true")
    sp.add_parser("txstart")
    sp.add_parser("stop")
    sp.add_parser("pause")
    sp.add_parser("ledger")
    for name, subs in (("r16", "h1 h2 h3 h4 h5 h6 h7"), ("r19", "nosig empty swap"), ("r20", "zero big live"),
                       ("r21", "zero count maxbytes"), ("r25", "big stall"), ("r33", "t1 t2"), ("r34", "t4 t5 t6")):
        q = sp.add_parser(name)
        q.add_argument("sub", choices=subs.split())
        q.add_argument("--n", type=int, default=int(2e8), help="h4，h5，r25 stall の受信サンプル数")
        q.add_argument("--maxbytes", type=float, default=100e6, help="サーバの maxReceiveBytes")
        q.add_argument("--no-rx", action="store_true", help="r33，r34：受信のコントローラが無い構成")
    a = p.parse_args()
    if a.cmd == "stop":
        return cmd_stop(a, None)
    if a.cmd == "ledger":
        return ledger(a.host, a.port)
    if a.cmd == "r25" and a.sub == "big":
        return cmd_r25(a, None)
    if a.cmd == "m26":
        return cmd_m26(a, None)
    c = ezsdr.EzSDRClient(a.host, a.port)
    c.__enter__()
    try:
        globals()["cmd_" + a.cmd](a, c)
    finally:
        close(c)


if __name__ == "__main__":
    main()
