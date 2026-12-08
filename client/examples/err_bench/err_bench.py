"""
エラー記録簿（issue #15 段階4b/4c）の実機試験の補助．手順と合否の基準は README.md を参照．

  python3 err_bench.py e1 [--seconds 20]     # RX overflow（別のターミナルでホストに負荷をかける）
  python3 err_bench.py e2 [--receive] [--stop] [--log FILE]   # 過去の時刻から受信を始める（late command）．送信しない
  python3 err_bench.py e6                    # MultiUSRP で受信中に stop を繰り返す（#17 の捨て読み）．cfg_multiusrp_2ch_fc64.json
  python3 err_bench.py e3                    # 奇数サンプルの信号を TX Replay へ（送信の確認を求める）
  python3 err_bench.py e4 [--dev USRP0]      # 壊れた JSON の setParam
  python3 err_bench.py e9 [--late] [--block N] [--seconds S] [--full-time]   # default 送信の非同期の通知（送信の確認を求める）

どれも，サーバの記録簿を since=0 で全部読んで表示する（自動の確認が先に読んでいても全部見える）．
"""
import argparse
import os
import re
import sys
import time

import numpy as np

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
import ezsdr  # noqa: E402


def last_seq(client):
    """記録簿の今の最大の seq（無ければ 0）"""
    return max((r.seq for r in client.fetchErrors(since=0)), default=0)


def show(client, only=None, after=0):
    recs = [r for r in client.fetchErrors(since=0) if r.seq > after]
    if only:
        recs = [r for r in recs if r.type in only]
    for r in recs:
        print(f"  seq={r.seq} {r.type} x{r.count} [{r.source}] {r.message}")
    if not recs:
        print("  (記録なし)")
    return recs


def confirm(args):
    if not args.yes:
        ans = input("送信します．ループバックにアッテネータが入っていることを確認しましたか？ [y/N] ")
        if ans.strip().lower() != "y":
            sys.exit("中止しました")


def sync(client, dev):
    client.setParamToDevice(dev, "set_time_unknown_pps_to_zero", "[]")
    time.sleep(1.5)
    client.getParamFromDevice(dev, "wait_set_time_unknown_pps")


def e1(client, args):
    rx = ezsdr.CyclicReceiver(client, args.rx)
    rx.startReceiveLoop()
    print(f"{args.seconds} 秒間，受信しながら待ちます．今のうちにホストに負荷をかけてください．")
    time.sleep(args.seconds)
    rx.stopReceiveLoop()
    recs = show(client, {"RX_OVERFLOW"})
    print(f"合格の基準：RX_OVERFLOW が記録され，count の合計 > 1（今回の合計 {sum(r.count for r in recs)}）" if recs else "overflow が起きなかった．負荷かレートを上げて再試験")


def server_log_tail(args):
    """--log のファイル（サーバの出力を tee したもの）の今の末尾の位置．無ければ None"""
    return os.path.getsize(args.log) if args.log else None


def read_log_since(args, pos):
    with open(args.log, "r", errors="replace") as f:
        f.seek(pos)
        return f.read()


def wait_log(args, pos, needle, timeout=30.0, hint=""):
    """サーバのログに needle が出るまで待ち，出た行を返す．--log が無ければ，操作者が見て Enter を押す"""
    if not args.log:
        input(f"サーバのログに「{needle}」が出たら Enter を押してください ")
        return None
    t = time.monotonic()
    while time.monotonic() - t < timeout:
        for line in read_log_since(args, pos).splitlines():
            if needle in line:
                return line
        time.sleep(0.05)
    sys.exit(f"サーバのログに「{needle}」が {timeout} 秒以内に出ませんでした{hint}")


def e2(client, args):
    rx = ezsdr.CyclicReceiver(client, args.rx)
    rx.stopReceiveLoop()    # initStreaming が既定の true だと，起動時にすでに受信が始まっていて，時刻つきの start は無視される
    sync(client, args.dev)
    t_zero = time.monotonic()   # 装置の時刻は，これから 0〜1.5 秒（PPS の待ち）進んだ値
    time.sleep(2.0)     # 時刻が1秒を過ぎてから，0.5秒（過去）を指定する
    pos = server_log_tail(args)
    t_start = time.monotonic()
    if args.stop:
        # E2e：RATE 1e6，alignSize 2**20（格子の間隔が約1.05秒）で行う．再予約の直後の recv は，最初のパケットが来なければ最大0.1秒
        # （時刻つきの開始を待つ間の待ち時間）で戻り，その後に STOP が処理される．t1 は再予約から約0.1秒先（余裕）に格子の切り上げ
        # （0〜1.05秒）を足した時刻なので，切り上げが小さい試行（約1割）は STOP が t1 に間に合わない．その試行は判定に使わず，やり直す（最大5回）
        rx.changeAlignSize(2 ** 20)
    fails = []      # --log のとき，不合格の項目
    base_seq = last_seq(client)     # 採用した試行の前の記録は，最後の RX_LATE_COMMAND の確認に使わない（捨てた試行で記録されることがある）
    rx.startReceiveLoop(ezsdr.onTime(0.5))
    if args.stop:
        # 判定：(1) STOP の発行が旧予約の t1 より前．(2) 旧 t1 の後に受信データが届いていない（次の stop の捨て読みが0サンプル）
        # (3) 新しい時刻つきの開始の最初のサンプルの刻みが，自分の予約と一致する．ログに必要な行は，サーバが出す
        for trial in range(5 if args.log else 1):
            if trial > 0:
                pos = server_log_tail(args)
                base_seq = last_seq(client)
                rx.startReceiveLoop(ezsdr.onTime(0.5))      # もう一度 late にする
            line = wait_log(args, pos, "re-arming the start")   # 予約し直しの命令を出す直前（まだサンプルは出ていない）
            pos = server_log_tail(args)
            rx.stopReceiveLoop()                                # t1 の前に止める
            t1 = float(re.search(r"re-arming the start at t1=([0-9.]+)", line).group(1)) if line else None
            issue_line = wait_log(args, pos, "stop issued at device time",
                                  hint="．(1) の不合格ではなく，ログの行が出ていません（装置の時刻の取得に失敗した，またはサーバが古い可能性があります）")
            stop_line = wait_log(args, pos, "stop completed at device time")
            if not args.log:
                print("(1) サーバのログで，「stop issued at device time T」の T が，「re-arming the start at t1=」の t1 より小さいことを確かめてください")
                break
            mi = re.search(r"device time ([0-9.]+) s", issue_line)
            t_issue = float(mi.group(1)) if mi else None
            ok1 = t_issue is not None and t1 is not None and t_issue < t1
            print(f"(1) STOP の発行の装置時刻 {t_issue} s、旧予約の t1 {t1} s：", "STOP が先（合格）" if ok1 else "STOP が旧 t1 に間に合わなかった，または時刻が読めない")
            if ok1:
                break
            print(f"試行 {trial + 1}/5：切り上げが小さく，取消が間に合わない試行でした．" + ("やり直します．" if trial < 4 else "（不合格）"))
        else:
            fails.append("(1)")
        # ホストは読まずに，旧予約の t1（約0.1秒先）を十分に過ぎるまで待つ．旧予約が残っていれば，装置は流し始め，
        # 読む者がいないので UHD が overflow（標準出力に 'O'）を出す．これは参考（合否は (2) で決める）
        time.sleep(3.0)
        # (2) 観測用に，遠い未来の時刻つきの開始を出して直ちに stop する．旧予約のデータが残っていて，通常の tick がそれを読んだなら，
        #     「first sample at tick」のログが出る（予約時刻より前にサンプルが届くはずがない）．読む前に stop したなら，捨て読みが0でなくなる．
        #     どちらかなら不合格（最初の stop から本当の開始までの間に，受信データが1つでもあった）
        pos = server_log_tail(args)
        rx.startReceiveLoop(ezsdr.onTime((time.monotonic() - t_zero) + 30.0))   # 遠い未来．この stop で取り消す
        rx.stopReceiveLoop()
        drain_line = wait_log(args, pos, "stop completed at device time")
        if args.log:
            seg = read_log_since(args, pos)
            dm = re.search(r"drained (\d+) samples, (\d+) events", drain_line)
            n, ev = (int(dm.group(1)), int(dm.group(2))) if dm else (None, None)
            read = "first sample at tick" in seg
            ok2 = dm is not None and not read and n == 0 and ev == 0
            print(f"(2) 観測用の開始から stop までの間に読まれたサンプル：{'あり' if read else 'なし'}、捨て読みのサンプル数 {n}、タイムアウト以外の通知 {ev} 件：",
                  "合格" if ok2 else "不合格（旧予約のデータが届いていた，またはログが読めない）")
            ovf = re.search(r"(?<![A-Za-z])O+(?![A-Za-z])", seg) is not None
            print("（参考）UHD の overflow 'O'：", "出た" if ovf else "出ていない")
            if not ok2: fails.append("(2)")
        else:
            print("(2) 直前のログに「first sample at tick」が無く，「drained N samples, M events」が N == 0 かつ M == 0 であることを確かめてください")
        # (3) 新しい時刻つきの開始：装置の時刻より十分先（推定の経過時間 + 5 秒）に予約し，最初のサンプルの刻みが自分の予約と一致する
        pos = server_log_tail(args)
        rx.changeAlignSize(4096)
        t_new = (time.monotonic() - t_zero) + 5.0
        rx.startReceiveLoop(ezsdr.onTime(t_new))
        sig = rx.receive(4096)
        if args.log:
            m = re.search(r"first sample at tick (\d+), reserved tick (\d+)", read_log_since(args, pos))
            if m:
                print(f"(3) 新しい開始の最初のサンプルの刻み {m.group(1)}、予約した刻み {m.group(2)}：", "一致（合格）" if m.group(1) == m.group(2) else "不一致（不合格）")
                if m.group(1) != m.group(2): fails.append("(3)")
            else:
                print("(3) サーバのログに「first sample at tick」が出ていません（不合格）")
                fails.append("(3)")
        else:
            print("(3) サーバのログの「first sample at tick X, reserved tick Y」で X == Y を確かめてください（新しい開始のもの）")
        print("受信できた:", sig.shape)
        rx.stopReceiveLoop()
        print("合格の基準：(1)(2)(3) がすべて合格．受信が返る．RX_LATE_COMMAND は記録されない（始め直しが成立する前に止めたため）")
        recs = show(client, {"RX_LATE_COMMAND"}, after=base_seq)
        if args.log:
            if recs: fails.append("RX_LATE_COMMAND が記録された")
            if fails:
                sys.exit("E2e 不合格：" + "、".join(fails))
            print("E2e 合格")
        return
    time.sleep(3.0)
    if args.receive:
        print("受信を要求します．受信は，t0 の後の格子の時刻 t1 から始まります（数秒かかることがあります）．")
        sig = rx.receive(4096)
        print("受信できた:", sig.shape)
        print(f"startReceiveLoop から結果が返るまで {time.monotonic() - t_start:.2f} 秒（待ちの 3.0 秒を含む．E2b の基準は 10 秒未満）")
    rx.stopReceiveLoop()
    show(client, {"RX_LATE_COMMAND"})


def e6(client, args):
    """#17：MultiUSRP の stop の捨て読み（2チャネル，fc64）．データが流れている最中に stop を繰り返す"""
    # サーバの型（ComplexFloat64）を取得し，complex128 で受ける（既定の complex64 だと，チャネル0の半分しか読まず，クライアントが誤読する）
    rx = ezsdr.CyclicReceiver(client, args.rx, dtype_wire=None, dtype_cpu=np.complex128)
    # X310 の MultiUSRP は，2チャネルの時刻なしの start を拒否する．各回を，装置の時刻に基づく時刻つきの start にする
    if rx.dtype_wire != np.complex128:
        sys.exit(f"サーバの型が ComplexFloat64（fc64）ではありません：{rx.dtype_wire}．cfg_multiusrp_2ch_fc64.json で起動してください（不合格）")
    rx.stopReceiveLoop()
    sync(client, args.dev)
    t_zero = time.monotonic()     # 装置の時刻は，これから 0〜1.5 秒（PPS の待ち）進んだ値
    failures = 0
    drained_positive = 0     # 捨て読みのサンプルが正だった回数（流れている最中に止めたことの確認）
    for i in range(args.reps):
        rx.stopReceiveLoop()
        pos = server_log_tail(args)
        rx.startReceiveLoop(ezsdr.onTime((time.monotonic() - t_zero) + 2.0))   # 少なくとも約0.5秒先
        time.sleep(3.5 + 0.05 * (i % 5))     # 受信が始まり，バッファーにデータが溜まっている最中に止める
        pos_stop = server_log_tail(args)     # 利用者の STOP より後のログだけを，STOP の完了行として照合する（途中の再予約の stop と区別する）
        rx.stopReceiveLoop()
        if args.log:
            # 各回：開始が成功した（最後の最初のサンプルの刻みが予約と一致）ことと，利用者の STOP の捨て読みのサンプル数を確かめる
            stop_line = wait_log(args, pos_stop, "stop completed at device time")
            seg = read_log_since(args, pos)
            ms = re.findall(r"first sample at tick (\d+), reserved tick (\d+)", seg)
            m = ms[-1] if ms else None
            d = re.search(r"drained (\d+) samples", stop_line)
            ok = bool(m and d and m[0] == m[1] and "ended by timeout" in stop_line)
            if d and int(d.group(1)) > 0: drained_positive += 1
            print(f"[{i + 1}/{args.reps}] 最初のサンプルの刻み/予約 {m}、捨て読み {d.group(1) if d else None} サンプル：", "合格" if ok else "不合格（開始の不一致，または STOP の捨て読みが timeout で終わっていない）")
            failures += not ok
    if args.log and failures:
        sys.exit(f"{failures} 回で開始または stop の確認に失敗しました（不合格）")
    if args.log and drained_positive == 0:
        sys.exit("捨て読みのサンプルが正だった回が1つもありません．流れている最中に止められていません（不合格）")
    rx.startReceiveLoop(ezsdr.onTime((time.monotonic() - t_zero) + 2.0))
    sig = rx.receive(4096)
    print("stop を", args.reps, "回繰り返した後の受信:", sig.shape, sig.dtype, "（合格：サーバが落ちず，(2, 4096) の complex128 が返る）")
    rx.stopReceiveLoop()
    show(client, None)
    if sig.shape != (2, 4096) or sig.dtype != np.complex128:
        sys.exit(f"最後の受信が (2, 4096) の complex128 ではありません：{sig.shape} {sig.dtype}（不合格）")


def e3(client, args):
    confirm(args)
    tx = ezsdr.CyclicTransmitter(client, args.tx)
    tx.stopTransmitLoop()
    odd = (0.3 * np.exp(1j * np.arange(4095))).astype(np.complex64)   # 奇数サンプル
    for name, fn in (("setTransmitSignal(奇数)", lambda: tx.setTransmitSignal([odd])),
                     ("startTransmitLoop(信号なし)", lambda: tx.startTransmitLoop())):
        try:
            fn()
            print(f"{name}: 例外なし（不合格）")
        except ezsdr.EzSDRError as e:
            print(f"{name}: EzSDRError  {e}  types={[r.type for r in e.records]}")
    tx.stopTransmitLoop()
    show(client, {"TX_SIGNAL_REJECTED"})


def e4(client, args):
    try:
        client.setParamToDevice(args.dev, "set_time_unknown_pps_to_zero", "[")
        print("例外なし（不合格）")
    except ezsdr.EzSDRError as e:
        print(f"EzSDRError  {e}  types={[r.type for r in e.records]}")
    print("サーバの生存確認:", client.getParamFromDevice(args.dev, "wait_set_time_unknown_pps"))
    show(client, {"COMMAND_REJECTED", "DEVICE_EXCEPTION"})


def e9(client, args):
    """default 送信の非同期の通知．送信している最中に記録されたことを確かめてから止める"""
    confirm(args)
    want = "TX_TIME_ERROR" if args.late else "TX_UNDERFLOW"
    tx = ezsdr.CyclicTransmitter(client, args.tx)
    tx.stopTransmitLoop()
    base = last_seq(client)
    tx.setTransmitSignal([(0.3 * np.exp(1j * np.arange(args.block))).astype(np.complex64)])
    tx.startTransmitLoop(ezsdr.onTime(0.001) if args.late else b"")   # late：過去の時刻（装置の時刻は 0.001 秒より先）
    t0 = time.time()
    def fetch():
        return [r for r in client.fetchErrors(since=0) if r.seq > base and r.type == want]
    if args.full_time:
        time.sleep(args.seconds)   # 途中で読むと既読になり，256 件のリングを超えて消えて count の合計が少なく出る
        seen = fetch()
    else:
        seen = []
        while time.time() - t0 < args.seconds and not seen:
            time.sleep(0.2)
            seen = fetch()
    print(f"送信中（{time.time() - t0:.1f} 秒）に {want} が記録された: {bool(seen)}")
    tx.stopTransmitLoop()
    recs = show(client, {"TX_UNDERFLOW", "TX_SEQ_ERROR", "TX_TIME_ERROR", "DEVICE_ERROR", "DEVICE_EXCEPTION"}, after=base)
    print(f"TX_UNDERFLOW の count の合計 {sum(r.count for r in recs if r.type == 'TX_UNDERFLOW')}（E9c：サーバのログの U の数と，master のイメージの結果と比べる）")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("test", choices=["e1", "e2", "e3", "e4", "e6", "e9"])
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8888)
    ap.add_argument("--dev", default="USRP0")
    ap.add_argument("--rx", default="RX0")
    ap.add_argument("--tx", default="TX0")
    ap.add_argument("--seconds", type=float, default=20.0)
    ap.add_argument("--receive", action="store_true")
    ap.add_argument("--stop", action="store_true", help="e2：late の後，t1 を待つ間に stop し，時刻なしで start し直す（E2e）")
    ap.add_argument("--log", default=None, help="e2 --stop：サーバの出力を tee したファイル（再予約と，stop の後のサンプルの確認に使う）")
    ap.add_argument("--reps", type=int, default=8, help="e6：stop を繰り返す回数（1回あたり約3.5秒）")
    ap.add_argument("--late", action="store_true", help="e9：過去の時刻で送信を始める（TX_TIME_ERROR）")
    ap.add_argument("--block", type=int, default=256, help="e9：送信する信号の長さ（サンプル）")
    ap.add_argument("--full-time", action="store_true", help="e9：記録されても --seconds の間は送り続ける（E9c）")
    ap.add_argument("--yes", action="store_true", help="送信の確認を省く")
    args = ap.parse_args()
    # raise にすると，コマンドの中で EzSDRError になる（e3，e4）．e1，e2 は警告のまま（"ignore" だと fetchErrors も空になる）
    with ezsdr.EzSDRClient(args.host, args.port, errors="raise" if args.test in ("e3", "e4") else "warn") as client:
        print("supportsErrors:", client.supportsErrors)
        globals()[args.test](client, args)


if __name__ == "__main__":
    main()
