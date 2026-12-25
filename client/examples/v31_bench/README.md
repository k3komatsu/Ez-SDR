# v3.1 の S1〜S6 の実機試験（#45）

`docs/design/v3.1-phase1.md` の §6 の S1・S1b・S2・S3 を，`call()` を使う台本 `v31_bench.py` で確かめる手順です．実機では一度も動いていません．時刻合わせは `TIME_SYNC` で行います（台本が，先にコントローラを止めて送ります）．`SYNC` と S4〜S6 の確認は，下の「S4〜S6」です．

**`tx`・`synctx`・`disconnect` は送信します．実行の前に，毎回，配線とアッテネータをオーナーに確認します．** 台本は，装置・周波数・利得を示して確認を求め，利得を上げる前にも聞きます（`--yes` はオーナーに確認したあとだけ）．`selftest`・`notx`・`nowait`・`sync`・`stop` は送信しません．台本が途中で止まったら `python3 v31_bench.py stop` を実行し，止められなければサーバを止めて，X310 は電源を入れ直します．

## 準備

- サーバは `master` からイメージを作ります（X310 は `--build-arg UHD_VERSION=v4.10 --build-arg LDC_VERSION=1.41.0`．`HANDOFF.md` §3）．
  ```sh
  docker run -i --rm --init --net=host --name ezsdr-v31 ezsdr-v31:uhd4.10 < cfg_x310_replay.json 2>&1 | tee server.log
  # HackRF は --device /dev/bus/usb を足す．bladeRF はさらに -v ~/local_work/bench-blade/fpga:/fpga:ro -e BLADERF_SEARCH_DIR=/fpga
  ```
- `"serial"`（HackRF，bladeRF）を実機の値に書き換えます．HackRF One と Pro は同じ `cfg_hackrf.json` を使います（シリアル番号を替える）．
- 配線：受信コントローラの通しのチャネル i が，送信の通しのチャネル i を 30 dB のアッテネータ越しに受けるようにします．X310 は slot A の `TX/RX` → A の `RX2`，slot B の `TX/RX` → B の `RX2`．HackRF は送信の台 → 受信の台，bladeRF は `TX1` → `RX1`．
- X310 #1 で `Reference Clock PLL failed to lock` が出たら，再試行せず，オーナーに電源を入れ直してもらうか `"clockref": ["external"]` にします．
- **`notx` はサーバを起動し直した直後に実行します**（bladeRF の時刻が無効であることの確認のため）．順は，装置ごとに `notx` → `nowait`（Replay だけ）→ `tx`．
- `tx` には，サーバに渡した設定を `--config` で渡します．台本は，最初に全チャネルの周波数と利得をその値に戻します．
- HackRF の `tx` は `--fresh` を付けます（そのサーバで送信を一度も開始していないとき．`notx` のあとはそのままでよい）．付けないと，HackRF Pro の開始前の周波数変更は `NOT CHECKED` になります．二度目の `tx` で確かめるには，サーバを起動し直します．HackRF One でもこの手順は通りますが，Pro の同調の確認になるのは Pro だけです．

## 手順（A：X310 #1，B：HackRF，C：bladeRF）

| # | 設定 | コマンド（`python3 v31_bench.py` に続ける．`tx` は `--config <設定>` を前に付ける） | 送信 |
|---|---|---|---|
| 0 | なし | `selftest` | なし |
| A1 | `cfg_x310_replay.json` | `notx`，`nowait` | なし |
| A2 | 同じ | `tx` | する |
| A3 | `cfg_x310_multi.json` | `notx`，そのあと `tx` | `tx` だけ |
| A4 | `cfg_x310_loopdram.json` | `--rate 200e6 notx`，そのあと `tx`（受信が無いので目視．下） | `tx` だけ |
| A5 | `timeref` を替えた設定（下） | `notx` | なし |
| B | `cfg_hackrf.json` | `--rate 20e6 notx`，そのあと `--fresh tx` | `tx` だけ |
| C | `cfg_blade.json` | `notx`，そのあと `tx` | `tx` だけ |

A5 の設定（どちらもサーバが起動することが合格の一つ目）：

```sh
# RFNoC の timeref ""（指定しない）
sed '0,/"internal"/s//""/' cfg_x310_replay.json > cfg_tr_empty.json      # notx
# 外部の PPS（OctoClock をつないでから）
sed '0,/"internal"/s//"external"/' cfg_x310_replay.json > cfg_tr_ext.json  # --timebase pps notx
```

## 合否の基準

どの手順も，`FAIL:` が無く，終了コードが 0 なら合格です．台本が自動で判定する内容：

| 項目 | 基準 |
|---|---|
| S1 | 挨拶が通る．知らない宛て先と信号の本数の誤りは `ERROR` で，その命令の `cmdSeq` の記録が 1 件．接続は切れない |
| S1b | `NOWAIT` が `ACCEPTED`，`WAIT` の Entry が `cmdSeq` 順に `OK`．2 本の書き込み（各 `--n` サンプル）が，順に送る場合の 0.8 倍より短い |
| `DESCRIBE` | 全チャネルのレートが null でなく `--rate` に等しい．`timeBase` が `--timebase` のとおり（bladeRF は local，HackRF は none） |
| `START`・`STOP` | 応答の欄がストリーマの数だけある．`wasRunning`・`action`・`timeUse` が表（§1.5）のとおり |
| 2 チャネルの受信ストリーマ（USRP） | 時刻なしでは開始できない（UHD の制約．X310 の RFNoC では `Invalid recv stream command`）．台本は時刻なしで開始しない．起動直後は止まっていて，受信は時刻つきの `START` で始める |
| `RX_FETCH` | 止まっている受信では `ERROR` で結果 0 件．`START` のあと，残った要求が録れて，`startSeq` がその `START` の `cmdSeq` |
| `DEV_TIME_GET` | 時刻合わせのあと 0〜3 秒で，1 秒で 1 秒ぶん（±50 ms）進む．bladeRF は時刻つきの開始の前は無効．HackRF は基準 0 で無効 |
| 時刻つきの受信の開始 | 止まった受信（`action` 1）と動いている受信（`action` 2）で，遅刻の記録が無い．USRP は `startTick ÷ tickRate` が頼んだ時刻（±1 µs） |
| 時刻つきの送受信（`tx`） | 受信の 2 ms 後に送信を始める．信号の立ち上がりが 2 ms 相当のサンプル ±500．止めて要求してから開始する形と，動いている所への開始（`action` 2）の後に要求する形の両方 |
| `SET_PARAM`・`GET_PARAM` | 読み返しが一致し，ほかのチャネルの値は変わらない．範囲外の値とチャネル番号は `ERROR` で，値は変わらない |
| 受信信号（`tx`） | 周波数 +500 kHz で対象の受信チャネルのピークだけが動く（受信側を変えたときは -500 kHz．±20 kHz）．利得 +8 dB（HackRF の受信は +16 dB）でそのチャネルだけが上がる（上げ幅の ±40 %，ほかは ±1.5 dB） |
| 停止中の変更（`tx`） | 停止中は利得を上げても無音（10 dB 以上低い）．開始すると対象のチャネルは +500 kHz で 5 dB より多く上がり，ほかは変わらない（bladeRF の停止中の利得を含む） |
| HackRF Pro の開始前の周波数（`--fresh`） | 最初の開始の前に経由の周波数（+1 MHz）へ変えて送信すると，受信のピークがトーン + 1 MHz（±100 kHz） |

立ち上がりの許容（±500 サンプル），`nowait` の 0.8 倍，利得の幅は，実機の値を見ていない仮の値です．`nowait` は TCP の転送が支配的だと並行でも縮まないので，`FAIL` のときは二つの時間とサーバのログを見て判断します．立ち上がりが `None` なら，信号が雑音の 5 倍に届いていません（配線かアッテネータを確かめる）．

## S4〜S6（X310 #1）

配線は上と同じです（slot A，B とも `TX/RX` → 30 dB → 同じ slot の `RX2`）．`cfg_x310_replay.json` と `cfg_x310_multi.json` のそれぞれでサーバを起動し，順に実行します．

```sh
python3 v31_bench.py sync                                             # 送信しない
python3 v31_bench.py --config cfg_x310_replay.json synctx             # 送信する
python3 v31_bench.py --config cfg_x310_replay.json disconnect         # 送信する
# cfg_x310_multi.json のサーバでは --config cfg_x310_multi.json
```

`synctx` と `disconnect` が送信するのは，2.4 GHz，10 MS/s，利得 0，振幅 0.3 の周期バースト（周期 16384 サンプルのうち 4096 サンプルが 1 MHz のトーン）で，両方の slot から出ます．設定がこの周波数・レート・利得でなければ実行しません．確認の問いは最初の 1 回だけで，その中の開始の繰り返しを含みます．

どの失敗や Ctrl-C でも，台本は子プロセスを kill してから新しい接続で `STOP` を送り，受信で信号が無いことを確かめて終わります（`final check`）．`WARNING` が出たら，サーバを止めて X310 の電源を入れ直します．台本自体が `kill -9` されたときは，子が自分で `STOP` して終わりますが，`python3 v31_bench.py stop` も実行してください．

| 項目 | 合格の基準 |
|---|---|
| `TIME_SYNC`（10 回） | `OK`，全装置の `result` が 0 か 1．続く時刻つきの開始で，下の「開始」の基準を満たす（#46 の手順） |
| `SYNC`（受信だけ，10 回） | `OK`，`failedStage` 0，全装置が `result` 0，全ストリーマが running で時刻つき，開始時刻が全ストリーマで同じ |
| 開始（`SYNC`・時刻つきの `START`） | 開始より前に出した要求の結果で，`flags` が `HAS_TIME` だけ，`originTick`・`startTick`・`firstTick` が頼んだ（`SYNC` は応答の）時刻の刻みに一致，抜けが 0 件，チャネル数・サンプル数・レート・`startSeq` が合う，64 サンプルより長い「ちょうど 0」の並びが無い，記録が無い |
| 遅刻する開始（0.5 秒前の時刻，10 回） | `flags` が `HAS_TIME` と `LATE_START`，`originTick` が頼んだ時刻，`firstTick` = `startTick` = 頼んだ時刻 + k × `alignSize` サンプル（k > 0）．抜けがあれば，その区間が全チャネルで 0 で，合計が `droppedTotal`，一覧の外に長い 0 が無い．`RX_LATE_COMMAND` の記録が 1 件 |
| `SYNC`（送受信，10 回） | 上の「開始」の基準に加え，バーストの立ち上がりが 4096 ± 500 で，10 回の幅が各チャネル 1 サンプル以内，チャネル間も 1 サンプル以内．最後に止めて無音 |
| `stopOnDisconnect` で開始して kill | 全送信コントローラの `TX_STOPPED_ON_DISCONNECT`（13）の記録があり，信号が消える |
| 指定なしで開始して kill | 13 の記録が無く，信号が残る．そのあと `STOP` して消える |
| `RX_FETCH` の待ちの最中に kill | 13 の記録と「closed the connection while waiting」の記録があり，信号が消える |
| `SYNC` の直後に kill | 13 の記録があり，信号が消える（kill の前に信号は測らない） |

`synctx`・`disconnect` では，表にある記録のほかに記録があれば FAIL です．

「信号がある」は各チャネルの振幅（99 パーセンタイル）が無送信時の 5 倍より大きく，かつ最大のチャネルの 1/10 より大きいこと（回り込みを通さないため），「消える」は 2 倍より小さいことです．この倍率と立ち上がりの 1 サンプルは，実機の値を見ていない仮の値です．

対象外：overflow の誘発（10 MS/s の設定ではクライアントから安全に起こせないので，overflow の前後の抜けと位相は確かめない），外部 PPS と 2 台・複数マザーボード，`SYNC` の失敗（PPS を抜くなど），`NOWAIT` の直後の kill，後始末の最中の `docker stop`，LoopDRAM，HackRF，bladeRF，送信の通知の装置の時刻．

## 自動で判定できないもの

- **LoopDRAM の信号**（A4）：受信コントローラが無いので，`tx` は 2 チャネルを送信し，チャネルごとに周波数を +500 kHz して止まります．アナライザで，そのチャネルだけが動くことを目視します（アナライザはアッテネータ越し）．
- **（任意・手動）HackRF の USB を抜いたあとの `STOP`：** `cfg_hackrf.json` で，配線を確認してから `tx` の途中の確認の問い（利得を上げる前）で止めておき，送信の台の USB を抜く．問いに `N` と答えると台本が `STOP` を送る．合格：台本とサーバが固まらず，`STOP` が 60 秒以内に応答し（`OK`，または `ERROR` と記録），`LOG_READ` に理由が残る．抜いた台は電源から入れ直す．
- **対象外**：Replay の受信（録る受信），複数のマザーボード，2 台の X300 の間の時刻（S4）．
