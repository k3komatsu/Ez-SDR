"""
ReplayブロックによるRX（UHD_RFNoCの rx-streamers type "replay"，issue #9）の実機試験．

  python3 rx_replay_bench.py capture --label t2_200M --n 65536 --reps 100
  python3 rx_replay_bench.py compare results/t1_default.json results/t1_replay.json

capture は，周期 P の既知の波形を TX0 で繰り返し送信しながら RX0 で reps 回受信し，
各回・各チャネルについて，受信信号の先頭の周期と送信波形の相互相関のピーク位置（lag）と位相を記録する．
受信の先頭が alignSize の格子に揃っていれば（alignSize は P の倍数），lag は毎回同じになる．
手順と合否の基準は README.md を参照．
"""
import argparse
import datetime
import json
import os
import subprocess
import sys
import time

import numpy as np

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
import ezsdr  # noqa: E402

PERIOD = 4096       # 送信波形の周期．alignSize はこの倍数にする
START_TIME = 3.0    # 時刻を0にしてから送受信を始めるまでの時刻 [s]


def make_waveform(period=PERIOD, amplitude=0.3, seed=0):
    """自己相関の鋭い既知の波形（QPSKの乱数系列）"""
    rng = np.random.default_rng(seed)
    sym = np.exp(1j * (np.pi / 2 * rng.integers(0, 4, period) + np.pi / 4))
    return (amplitude * sym).astype(np.complex64)


def analyze(rx, ref, whole=False):
    """rx の各周期（whole=False なら先頭の1周期だけ）と ref の巡回相互相関のピーク位置・位相・正規化した大きさ"""
    p = len(ref)
    nblocks = len(rx) // p if whole else min(1, len(rx) // p)
    fref = np.conj(np.fft.fft(ref))
    lags, phases, quals = [], [], []
    for s in range(0, nblocks, 4096):   # メモリを抑えるため 4096 周期ずつ
        blk = rx[s * p:min(nblocks, s + 4096) * p].reshape(-1, p)
        r = np.fft.ifft(np.fft.fft(blk, axis=1) * fref[None, :], axis=1)
        idx = np.argmax(np.abs(r), axis=1)
        peak = r[np.arange(len(idx)), idx]
        norm = np.linalg.norm(blk, axis=1) * np.linalg.norm(ref) + 1e-30
        lags.append(idx)
        phases.append(np.angle(peak))
        quals.append(np.abs(peak) / norm)
    if not lags:
        return np.array([], int), np.array([]), np.array([])
    return np.concatenate(lags), np.concatenate(phases), np.concatenate(quals)


def git_commit():
    try:
        return subprocess.check_output(["git", "rev-parse", "--short", "HEAD"],
                                       cwd=os.path.dirname(os.path.abspath(__file__)), text=True).strip()
    except Exception:
        return None


def sync_and_start(client, args, tx, rx, ref):
    tx.stopTransmitLoop()
    rx.stopReceiveLoop()
    rx.changeAlignSize(args.align)
    if not args.no_tx:
        tx.setTransmitSignal([ref])

    # 次のPPSで時刻を0にし，それが済んでから START_TIME に送受信を始める
    client.setParamToDevice(args.dev, "set_time_unknown_pps_to_zero", "[]")
    time.sleep(1.5)
    client.getParamFromDevice(args.dev, "wait_set_time_unknown_pps")
    if not args.no_tx:
        tx.startTransmitLoop(ezsdr.onTime(START_TIME))
    if args.rx_late > 0:
        # 受信の start だけを，開始時刻より rx_late 秒以上遅れて送る（late command．default の受信は t0 + k×alignSize に始め直す）
        time.sleep(START_TIME + args.rx_late)
    rx.startReceiveLoop(ezsdr.onTime(START_TIME))   # replay では受信の格子の原点になる


def cmd_capture(args):
    assert args.align % PERIOD == 0, f"--align must be a multiple of {PERIOD}"
    if args.n < PERIOD and not args.no_tx:
        sys.exit(f"--n must be at least {PERIOD} (one period) unless --no-tx")
    if not args.no_tx and not args.yes:
        ans = input("送信します．ループバックにアッテネータが入っていることを確認しましたか？ [y/N] ")
        if ans.strip().lower() != "y":
            sys.exit("中止しました")

    ref = make_waveform()
    records = []
    err = None
    with ezsdr.EzSDRClient(args.host, args.port) as client:
        tx = ezsdr.CyclicTransmitter(client, args.tx)
        rx = ezsdr.CyclicReceiver(client, args.rx)
        try:
            sync_and_start(client, args, tx, rx, ref)
            for i in range(args.reps):
                t = time.monotonic()
                sig = rx.receive(args.n)
                elapsed = time.monotonic() - t
                rec = {"rep": i, "elapsed": elapsed, "ok": bool(sig.ndim == 2 and sig.shape[1] == args.n), "channels": []}
                if rec["ok"] and not args.no_tx:
                    for ch in sig:
                        lags, phases, quals = analyze(ch, ref, whole=args.continuity)
                        c = {"lag": int(lags[0]), "phase": float(phases[0]), "quality": float(quals[0])}
                        if args.continuity:
                            c["blocks"] = int(len(lags))
                            c["blocks_lag_mismatch"] = int(np.count_nonzero(lags != lags[0]))
                            c["min_quality"] = float(quals.min())
                        rec["channels"].append(c)
                records.append(rec)
                print(f"[{i + 1}/{args.reps}] ok={rec['ok']} elapsed={elapsed:.2f}s "
                      + " ".join(f"ch{k}: lag={c['lag']} phase={c['phase']:+.3f} q={c['quality']:.2f}"
                                 + (f" mismatch={c['blocks_lag_mismatch']}/{c['blocks']}" if args.continuity else "")
                                 for k, c in enumerate(rec["channels"])), flush=True)
        except BaseException as e:
            err = e     # 結果を保存してから投げ直す
            print(f"capture aborted: {e!r}", file=sys.stderr)
        finally:
            # receive が例外で止まっても，送受信を止め，ここまでの結果を残す
            for stop in (rx.stopReceiveLoop, tx.stopTransmitLoop if not args.no_tx else None):
                try:
                    if stop:
                        stop()
                except Exception as e:
                    print(f"stop failed: {e}", file=sys.stderr)

    result = {"label": args.label, "time": datetime.datetime.now().isoformat(timespec="seconds"),
              "commit": git_commit(), "note": args.note, "n": args.n, "align": args.align, "period": PERIOD,
              "reps": args.reps, "no_tx": args.no_tx, "continuity": args.continuity, "records": records}
    os.makedirs(args.out, exist_ok=True)
    path = os.path.join(args.out, f"{args.label}.json")
    with open(path, "w") as f:
        json.dump(result, f, indent=1)
    print(f"saved: {path}")
    if records:
        summarize(result)
    if err:
        raise err


def summarize(result):
    recs = result["records"]
    fails = sum(not r["ok"] for r in recs)
    el = [r["elapsed"] for r in recs]
    print(f"== {result['label']}: n={result['n']} reps={len(recs)} failures={fails} "
          f"elapsed mean={np.mean(el):.2f}s max={np.max(el):.2f}s")
    nch = max((len(r["channels"]) for r in recs), default=0)
    for k in range(nch):
        chs = [r["channels"][k] for r in recs if len(r["channels"]) > k]
        lags, counts = np.unique([c["lag"] for c in chs], return_counts=True)
        ph = np.unwrap([c["phase"] for c in chs])
        print(f"   ch{k}: lags {dict(zip(lags.tolist(), counts.tolist()))}  "
              f"phase std={np.std(ph):.4f} rad  min quality={min(c['quality'] for c in chs):.2f}")
        if result.get("continuity"):
            print(f"   ch{k}: blocks with a different lag: {[c['blocks_lag_mismatch'] for c in chs]} "
                  f"of {chs[0]['blocks']}")
    if nch == 2:
        d, counts = np.unique([r["channels"][1]["lag"] - r["channels"][0]["lag"] for r in recs if len(r["channels"]) == 2],
                              return_counts=True)
        print(f"   ch1 - ch0 lag: {dict(zip(d.tolist(), counts.tolist()))}")


def cmd_selftest(args):
    """解析を合成信号で確かめる（実機なし）"""
    ref = make_waveform()
    rng = np.random.default_rng(1)
    rx = np.roll(np.tile(ref, 64), 123) * np.exp(0.7j)
    rx = rx + 0.05 * (rng.standard_normal(rx.size) + 1j * rng.standard_normal(rx.size))
    lags, phases, quals = analyze(rx, ref)
    assert len(lags) == 1 and lags[0] == 123 and abs(phases[0] - 0.7) < 0.05 and quals[0] > 0.9, (lags, phases, quals)
    rx[40 * PERIOD + 7:] = np.roll(rx[40 * PERIOD + 7:], 1)   # 40周期目の途中から1サンプルずらす
    lags, _, _ = analyze(rx, ref, whole=True)
    assert len(lags) == 64 and np.count_nonzero(lags != 123) == 24, lags
    print("selftest ok")


def cmd_compare(args):
    for path in args.files:
        with open(path) as f:
            summarize(json.load(f))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    c = sub.add_parser("capture", help="同期して送受信を始め，reps 回受信して記録する")
    c.add_argument("--label", required=True, help="結果のファイル名（results/<label>.json）")
    c.add_argument("--n", type=int, default=65536, help="1回の受信サンプル数")
    c.add_argument("--reps", type=int, default=20)
    c.add_argument("--align", type=int, default=4096, help=f"alignSize（{PERIOD} の倍数）")
    c.add_argument("--continuity", action="store_true", help="先頭だけでなく全周期の lag を調べる（長い受信の欠落の検出）")
    c.add_argument("--rx-late", type=float, default=0.0, metavar="SEC",
                   help="受信の start だけを開始時刻の SEC 秒以上後に送る（late command の試験．default の受信は格子の上で始め直す）")
    c.add_argument("--no-tx", action="store_true", help="送信しない（容量の試験用．lag は調べない）")
    c.add_argument("--note", default="", help="結果に残すメモ（UHD の版，レート，配線など）")
    c.add_argument("--yes", action="store_true", help="アッテネータの確認の問い合わせを省く")
    c.add_argument("--host", default="127.0.0.1")
    c.add_argument("--port", type=int, default=8888)
    c.add_argument("--dev", default="USRP0")
    c.add_argument("--tx", default="TX0")
    c.add_argument("--rx", default="RX0")
    c.add_argument("--out", default="results")
    c.set_defaults(func=cmd_capture)

    p = sub.add_parser("compare", help="記録した結果を並べて表示する")
    p.add_argument("files", nargs="+")
    p.set_defaults(func=cmd_compare)

    t = sub.add_parser("selftest", help="解析を合成信号で確かめる（実機なし）")
    t.set_defaults(func=cmd_selftest)

    args = ap.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
