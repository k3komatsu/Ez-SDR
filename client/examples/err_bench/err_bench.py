"""
エラー記録簿（issue #15 段階4b/4c）の実機試験の補助．手順と合否の基準は README.md を参照．

  python3 err_bench.py e1 [--seconds 20]     # RX overflow（別のターミナルでホストに負荷をかける）
  python3 err_bench.py e2 [--receive]        # 過去の時刻から受信を始める（late command）
  python3 err_bench.py e3                    # 奇数サンプルの信号を TX Replay へ（送信の確認を求める）
  python3 err_bench.py e4 [--dev USRP0]      # 壊れた JSON の setParam

どれも，サーバの記録簿を since=0 で全部読んで表示する（自動の確認が先に読んでいても全部見える）．
"""
import argparse
import os
import sys
import time

import numpy as np

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
import ezsdr  # noqa: E402


def show(client, only=None):
    recs = client.fetchErrors(since=0)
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


def e2(client, args):
    rx = ezsdr.CyclicReceiver(client, args.rx)
    sync(client, args.dev)
    time.sleep(2.0)     # 時刻が1秒を過ぎてから，0.5秒（過去）を指定する
    rx.startReceiveLoop(ezsdr.onTime(0.5))
    time.sleep(3.0)
    if args.receive:
        print("受信を要求します．MultiUSRP では結果が返らず止まります．止まったら Ctrl-C し，サーバを再起動してください．")
        sig = rx.receive(4096)
        print("受信できた:", sig.shape)
    rx.stopReceiveLoop()
    show(client, {"RX_LATE_COMMAND"})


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
    show(client, {"DEVICE_EXCEPTION"})


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("test", choices=["e1", "e2", "e3", "e4"])
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8888)
    ap.add_argument("--dev", default="USRP0")
    ap.add_argument("--rx", default="RX0")
    ap.add_argument("--tx", default="TX0")
    ap.add_argument("--seconds", type=float, default=20.0)
    ap.add_argument("--receive", action="store_true")
    ap.add_argument("--yes", action="store_true", help="送信の確認を省く")
    args = ap.parse_args()
    # raise にすると，コマンドの中で EzSDRError になる（e3，e4）．e1，e2 は警告のまま（"ignore" だと fetchErrors も空になる）
    with ezsdr.EzSDRClient(args.host, args.port, errors="raise" if args.test in ("e3", "e4") else "warn") as client:
        print("supportsErrors:", client.supportsErrors)
        globals()[args.test](client, args)


if __name__ == "__main__":
    main()
