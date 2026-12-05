# Replayブロックによる受信の実機試験（issue #9）

`UHD_RFNoC`の`rx-streamers`の`"type": "replay"`（受信要求ごとに，alignSizeの格子に揃えた時刻からDRAMに録ってPCへ読み出す）を，USRP X310で確かめる手順です．

## 用意するもの

- USRP X310 1台（RF A，RF Bの両方を使う）
- 配線：RF Aの`TX/RX` → アッテネータ → 2分配器 → RF Aの`RX2`とRF Bの`RX2`
- **送信の前に，ループバックにアッテネータが入っていることを必ず確認する．** スクリプトは送信の前に確認を求めます（`--yes`で省略）．
- 設定ファイルの`"args"`（`addr0=...`）を実機に合わせて書き換える．`CONSTANTS`の`TX_GAIN`，`RX_GAIN`，`FREQ`も必要なら変える．
- PC側のPythonには`numpy`，`scipy`，`soundfile`，`matplotlib`が要る（`client/ezsdr.py`が読み込む）．

## サーバの起動

試験するコミットからDockerイメージを作ります．UHDのバージョンは，X310に書き込まれているFPGA imageに合わせます．

```sh
# リポジトリのルートで
docker build -f docker/v3_prebuild/Dockerfile \
  --build-arg UHD_VERSION=v4.11 --build-arg RUNTIME_IMAGE=ubuntu:26.04 --build-arg LDC_VERSION=1.41.0 \
  -t ezsdr-rxreplay:uhd4.11 .
# UHD 4.7〜4.9 なら RUNTIME_IMAGE=ubuntu:24.04 LDC_VERSION=1.39.0

# 試験ごとに設定ファイルを選んで起動し，ログを残す
docker run -i --rm --init --net=host ezsdr-rxreplay:uhd4.11 \
  < client/examples/rx_replay_bench/cfg_replay_1ch.json 2>&1 | tee server_t2_200M.log
```

設定ファイルを変える試験では，サーバを止めて（Ctrl-C）起動し直します．

## 試験スクリプト

`client/examples/rx_replay_bench/`で実行します．

```sh
python3 rx_replay_bench.py selftest        # 解析の自己確認（実機なし）．最初に1回
python3 rx_replay_bench.py capture --label <名前> [--n N] [--reps R] [--continuity] [--no-tx] --note "<UHDの版，レートなど>"
python3 rx_replay_bench.py compare results/<名前>.json ...
```

`capture`は，次の順で動きます．

1. 周期4096の既知の波形（QPSKの乱数系列）を`TX0`に設定する．
2. 次のPPSで時刻を0にする．
3. 時刻3.0秒から送信と受信を始める．受信開始の時刻が格子の原点になる．
4. `RX0`で`--reps`回受信する．各回，各チャネルの受信の先頭1周期と送信波形の相互相関を取り，そのピーク位置（`lag`）と位相を記録する．

受信の先頭がalignSizeの格子に揃っていれば，`lag`は毎回同じになります．結果は`results/<名前>.json`に保存され，最後に要約が表示されます．受信が失敗した回（長さ0の結果）は`failures`に数えます．

## 試験項目

| # | 確かめること | 設定ファイル（`CONSTANTS`） | コマンド | 合格の基準 |
|---|---|---|---|---|
| T1 | 受信の先頭の時刻が`"default"`と一致するか | `cfg_default_1ch.json`と`cfg_replay_1ch.json`で`RATE`を`200e6`，`50e6`，`10e6`（後の二つはDDCが間引く） | それぞれ`capture --label t1_default_200M`，`capture --label t1_replay_200M`の後，`compare results/t1_default_200M.json results/t1_replay_200M.json`（`50M`，`10M`も同様） | 両方とも`lags`が1種類で，同じ値 |
| T2 | 録るたびに先頭が同じか（DDCで間引くときを含む） | `cfg_replay_1ch.json`で`RATE`を`200e6`，`50e6`，`10e6` | `capture --label t2_200M --reps 100`（`t2_50M`，`t2_10M`も同様） | `failures=0`．`lags`が1種類．`phase std`が小さい（0.1 rad程度以下） |
| T3 | 1 channel 200 MS/sで録れる最大の長さまで，欠落なく録れるか | `cfg_replay_1ch.json`（`RATE: 200e6`） | `capture --label t3_full1ch --n 134216704 --reps 3 --continuity` | `failures=0`．`blocks with a different lag`がすべて0 |
| T3' | 最大を超える要求が断られるか | 同上 | `capture --label t3_over --n 134216705 --reps 1` | `RuntimeError: Unexpected response: 70`（`'F'`）で止まる |
| T4 | 2 channel × 200 MS/sで録り切れるか | `cfg_replay_2ch.json`で`RATE: 200e6` | `capture --label t4_full2ch --n 134216704 --reps 3 --no-tx` | `failures=0` |
| T5 | 送信のReplayと同時に使えるか | T2，T3の実行中 | サーバのログを`grep -E "Transmit error\|Replay capture failed" server_*.log` | 該当なし |
| T6 | 2 channelの読み出しでチャネル間がずれないか | `cfg_replay_2ch.json`（`RATE: 10e6`，送信はPCから） | `capture --label t6_2ch --reps 100` | `failures=0`．`ch1 - ch0 lag`が1種類 |

- T1の`"default"`は，200 MS/sでは10 GbEの帯域の都合で，それ自身がサンプルを落とすことがあります．200e6だけで`lags`が食い違っても，`"replay"`の不具合とは言えません．50e6と10e6の結果も合わせて判断します．
- 最大の`N`は，Replayの領域（送信と受信でポートを2つ使うので512 MiB = 134,217,728サンプル）からpre-rollの1024サンプルを引いた134,216,704サンプルです（Replayの語は8 byte = 2サンプルなので，2の倍数に切り下げます）．T3，T3'，T4はこの値に合わせています．DDCが無い構成では134,217,728サンプルまで録れます．
- DDCがつながっているときは，どの受信もDDCの過渡応答を避けるため，格子の時刻より1024サンプル（出力側）早く録り始め，その分を読み出さずに捨てます．返る信号の先頭は格子の時刻です．
- T4の2 channel構成でもReplayのポートを2つ使うので，領域は512 MiBで，最大の`N`はT3と同じです．200e6ではDDCは間引きませんが，ブロックがつながっていればpre-rollは掛かります．サーバのログに`DDC Decim`の行があれば，DDCがつながっています．
- T3とT4は，1回の受信でPCへ1 GiB（T4は2 GiB）を送ります．PCとサーバのメモリに余裕があることを確かめてください．
- T4では送信しないので，波形は調べず，録り切れたかどうか（`failures`）だけを見ます．
- `elapsed`は，受信要求から結果がPCに届くまでの時間です．録る時間と0.1秒の余裕のほか，読み出しの時間を含みます．

## 余裕があれば：UHD 4.7系のFPGA imageでも確かめる

UHD 4.10でradioの「最初のサンプルの揃い」がFPGA側で修正されています（`9a97c84a4`）．X310に4.7系のimageを書き込んで，4.7のサーバでT1とT2（`200e6`と`10e6`）を繰り返してください．
imageの書き込みには，同じ版のUHDイメージ（`ghcr.io/k3komatsu/uhd:v4.7`）の中の`uhd_image_loader --args "type=x300,addr=<IP>"`を使います．imageが入っていなければ，先に`uhd_images_downloader`を実行します．
書き込んだら，X310の電源を入れ直します．試験が終わったら，元の版のimageに戻してください．

## 残すもの

- `results/*.json`（`--note`にUHDの版，レート，アッテネータの値を書く）
- サーバのログ（`server_*.log`）
- 合否と気づいたことは，issue #9にまとめる
