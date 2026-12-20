# master の直しの実機試験（#26 #38 #22 #16 #19 #20 #21 #25 #33 #31 #23 #18）

master に入った直しのうち、実機でまだ動かしていないものを、X310（UHD）とHackRF One 2台で確かめる手順です。試験の予定日は2026-12-07です。送信を伴う試験の前には、毎回、配線とアッテネータをオーナーに確認します。

**台本が途中で止まったら（例外、Ctrl-C、PCの停止）、送信が続いていることがある。台本が途中で止まったら、必ず`python3 master_bench.py stop`を実行する（止まっていても害はない）。** 送信するコマンドは、抜けるときに新しい接続で送信を止めようとする。**`stop`が`WARNING`を出したとき、サーバーが落ちているとき（segfaultやterminate）、サーバーのログに`did not finish`があるときは、X310の電源を入れ直す。Replayは、デバイスの破棄でしか止まらないため。**

コントローラは、止めたあとも最後の信号を持っている。**`m26`（送信なし）と`r19 nosig`は、起動し直したばかりのサーバーでだけ実行する**（信号が残っていると、`sync()`や開始がその信号を送る）。台本は信号の有無を確かめられない。

実機のないところで確かめたのは、`dub test`（UHD 4.7〜4.11の5組のビルド）と、各issueの手の試験（デバイスなし）だけです。デバイスが絡む挙動は、この試験で初めて動きます。

## 試す順番（リリースの前に確かめたいものから）

1. **M1（#26）**：同じUSRPを2つのデバイスとして開けるか。開けなければ、リリースの前に変換を「1つのTRXにまとめる」に改める（#26 Q2）。
2. **M2（#38、#22）**：Replayで送信している最中の`docker stop`で、送信が止まるか。
3. **M3（#16）**：受信の取得で永久に待たない（H1〜H7）。
4. そのほか：M4〜M13。デバイスなしのもの（M4、M6a、M6c、M11）は、実機をつなぐ前に済ませてよい。

サーバーの構成（下のS-A〜S-I）ごとにまとめて行うと、起動し直す回数が減ります。ただし上の1〜3は、順番どおり先に行います。

## 用意するもの

- USRP X310 1台（RF A、RF Bの両方を使う）。子基板は`rx_replay_bench`と同じ。
- HackRF One 2台（M5の設定例の起動だけに使う。アンテナ端子は何もつながないか、つなぐなら間にアッテネータを入れる。ループ送信の試験は含まない。HackRFの送信の直しは`work/err-uhd`にあり、master には無い）。
- 配線（`rx_replay_bench/README.md`と同じ）：RF Aの`TX/RX` → アッテネータ → 2分配器 → RF Aの`RX2`とRF Bの`RX2`。M2とM10cは、`TX/RX` → アッテネータ → スペクトラムアナライザ（または別の受信器）につなぎ替える。M10aとM10c（RF AとRF Bの両方から送信する）では、RF Bの`TX/RX`に50 Ωの終端器（またはアッテネータ）を付ける。
- **送信する手順の前に、配線とアッテネータを必ず確認する。** `master_bench.py`の送信するコマンドは、送信の前に確認を求める（`--yes`で省略）。
- 設定ファイルの`"args"`（`addr0=...`）を実機に合わせる。以下の設定は`192.168.10.2`で書いてある。
- PC側のPythonには`numpy`、`scipy`、`soundfile`、`matplotlib`が要る（`client/ezsdr.py`が読み込む）。
- M2では、スペクトラムアナライザ。無ければ、ホストに`hackrf-tools`が入っていればHackRF（`hackrf_sweep`など）でもよい。HackRFの入力の許容を超えないよう、アッテネータの値はオーナーが決める。

## サーバーの起動

master の最新から、X310に書き込まれているFPGA imageに合うUHDの版で、手元でイメージを作る（ghcr.ioの配布版は使わない）。`git status`で未コミットの変更が無いことを確かめてから作る。

```sh
# masterのリポジトリのルートで
docker build -f docker/v3_prebuild/Dockerfile \
  --build-arg UHD_VERSION=v4.11 --build-arg LDC_VERSION=1.41.0 \
  --label ezsdr.commit=$(git rev-parse --short HEAD) \
  -t ezsdr-master:uhd4.11 .
# UHD 4.7〜4.9 なら LDC_VERSION=1.39.0

# 構成ごとに設定ファイルを選んで起動し、ログを残す
cd client/examples/master_bench && mkdir -p results
docker run -i --rm --init --net=host ezsdr-master:uhd4.11 \
  < ../rx_replay_bench/cfg_default_1ch.json 2>&1 | tee results/server_<番号>.log
```

構成を変えるときは、サーバーを止めて（Ctrl-C）起動し直す。M2だけは、`docker stop`を試すので、`--rm`なしで名前を付けて起動する（下の表）。

### サーバーの構成

設定ファイルは`client/examples/master_bench/`で作る・使う。`rx_replay_bench/`は`../rx_replay_bench/`。

| 名前 | 設定ファイル | 作り方 | 使う項目 |
|---|---|---|---|
| S-A | `results/cfg_10M.json`（`UHD_RFNoC`。TXはreplay、RXは`default`。10 MS/s。200 MS/sではoverflowで偽のFAILになるため） | `sed 's/"RATE": 200e6/"RATE": 10e6/' ../rx_replay_bench/cfg_default_1ch.json > results/cfg_10M.json` | M3 H1〜H3、M6b、M8、M9a、M9b |
| S-I | `../rx_replay_bench/cfg_default_1ch.json`（S-Aの元。200 MS/s） | そのまま | M2だけ |
| S-B | `results/cfg_maxrecv.json`（S-Aに`"maxReceiveBytes": 100e6`を足したもの。先にS-Aの設定を作る） | `sed 's/"port": 8888/"port": 8888, "maxReceiveBytes": 100e6/' results/cfg_10M.json > results/cfg_maxrecv.json` | M3 H7、M9c |
| S-C | `results/cfg_1M.json`（S-Aのレートを1 MS/sにしたもの） | `sed 's/"RATE": 200e6/"RATE": 1e6/' ../rx_replay_bench/cfg_default_1ch.json > results/cfg_1M.json` | M3 H4、H5 |
| S-D | `cfg_multiusrp.json`（`MultiUSRP`、TRX、10 MS/s） | そのまま | M3 H6、M7 |
| S-E | `cfg_replay_tx_2ch.json`（`UHD_RFNoC`。TXはreplayで2チャネル（Radio AとB）、RXは`default`でRadio B。10 MS/s） | そのまま | M10a、M10b |
| S-F | `results/cfg_loopdram.json`（`USRP_TX_LoopDRAM`、2チャネル） | `sed -e 's/addr0=[0-9.]*/addr0=192.168.10.2/' -e 's/"freq": \[0, 0\]/"freq": [2.4e9, 2.4e9]/' ../../../config_examples/x310_UBX_DRAM_TX2x1_v3.json > results/cfg_loopdram.json` | M10c |
| S-G | `results/cfg_v2.json`（v2形式。`config_examples/old/x310_UBX_TXRX.json`のIPと利得を替えたもの） | `sed -e 's/192.168.41.31/192.168.10.2/g' -e 's/"gain": 30/"gain": 10/' ../../../config_examples/old/x310_UBX_TXRX.json > results/cfg_v2.json`（利得は例。送受信の間のアッテネータに合わせる） | M1 |
| S-H | デバイスなし（`{"version":3,"devices":{},"controllers":{},"port":8888}`を標準入力で渡す） | `echo '{"version":3,"devices":{},"controllers":{},"port":8888}' \| docker run -i --rm --init --net=host ezsdr-master:uhd4.11` | M4、M6a、M6c |

## 試験スクリプト

`client/examples/master_bench/`で実行する。

```sh
python3 master_bench.py [--host H] [--port P] [--yes] [--rate R] <cmd> [<sub>] [--n N] [--maxbytes B] [--no-rx]
```

| コマンド | 内容 | 送信 |
|---|---|---|
| `m26 [--tx]` | `SimpleClient`で`sync()`し、`receive`する。`--tx`は1 MHzの正弦波を送信し、受信のスペクトルのピークを見る（レートは設定どおりの20 MS/sに固定） | `--tx`のときだけ |
| `txstart` | `TX0`に周期4096の正弦波を設定して開始し、すぐ戻る | する |
| `stop` | `TX0`の送信を止める（台本が途中で止まったとき用） | しない |
| `pause` | `stopController("TX0")`（コントローラの一時停止） | しない |
| `r16 h1`〜`h7` | #16のコメントのH1〜H7 | しない |
| `r19 nosig\|empty\|swap` | #19 | `swap`だけ |
| `r20 zero\|big\|live` | #20 | しない |
| `r21 zero\|count\|maxbytes` | #21 | しない |
| `r25 big\|stall` | #25 | しない（`big`はデバイスなし） |
| `r33 t1\|t2` | #33（生のTCPで長さの違う信号を送る） | する |
| `r34 t4\|t5\|t6 [--no-rx]` | #34（再生中の差し替え。`setTransmitSignal`で足りる。`--no-rx`はアナライザで見る） | する |
| `ledger` | サーバーのエラーログを`since=0`で全部表示する（デバイスなし） | しない |

`--rate`は、設定のレートに合わせる（信号の周波数の計算に使う。既定は`10e6`）。`r19`、`r20`、`r21`、`r25`、`r33`、`r34`は、最後にエラーログ（`ledger`）を表示する（`m26`、`r16`、`txstart`、`stop`、`pause`は表示しない。`r16`は`python3 master_bench.py ledger`で見る）。`--dev`は時刻合わせの対象のデバイス名（既定は`USRP0`）。`OK`と`FAIL`の行が自動の判定で、合否の基準は下の表が正である。サーバーが処理する接続は一度に一つなので、スクリプトの実行中は別のクライアントをつながない。

## 試験項目

| # | 確かめること | 構成 | 手順 | 合格の基準 |
|---|---|---|---|---|
| M1 | #26：v2の設定が自動で変換され、**同じUSRPを`USRP0`（TX）と`USRP1`（RX）の2つのデバイスとして開けて**、送受信できる | S-G | 1. `docker run -i --rm --init --net=host ezsdr-master:uhd4.11 < results/cfg_v2.json 2>&1 \| tee results/server_m1.log`。2. `python3 master_bench.py m26`（送信しない。`sync()`は信号が無い状態で送信を開始するので、`TX_SIGNAL_REJECTED`（`no transmit signal has been set`）の警告が1回出てよい）。3. **送信する。アッテネータをオーナーに確認してから**、`python3 master_bench.py m26 --tx` | 起動のログに`Converted the v2 config to v3`と、`[EzSDR][v2->v3] WARNING:`の行（コメントのキー4行、`USRP0 and USRP1 have the same address`、`timesync`）が出て、UHDの例外（`terminate called`など）なしに`Waiting for client connection`まで進む。`m26`が`OK   receive: shape=(1, 4096)`。`m26 --tx`が`OK   peak`（1.000 MHz ± 20 kHz、中央値より20 dB以上。足りなければ利得を上げる）。**開けない、または送受信できないときは不合格**。UHDのメッセージをログごと残し、#26に書く（変換を「まとめる」に改める） |
| M2a | #38：Replayで送信している最中の`docker stop -t 40`で、終了の処理が走って送信が止まる（`--init`あり） | S-I（TXはreplay、200 MS/s）。**配線は`TX/RX` → アッテネータ → スペクトラムアナライザ** | 1. 端末Aで、`--rm`なしで起動：`docker run -i --init --net=host --name ezsdr-bench ezsdr-master:uhd4.11 < ../rx_replay_bench/cfg_default_1ch.json 2>&1 \| tee results/server_m2a.log`。2. **送信する。アッテネータをオーナーに確認してから**、端末Bで`python3 master_bench.py --rate 200e6 txstart`。アナライザで中心周波数 + 約1 MHzの信号を確かめる。3. `time docker stop -t 40 ezsdr-bench`。4. `docker inspect -f '{{.State.ExitCode}}' ezsdr-bench`のあと`docker rm ezsdr-bench` | ログに`SIGTERM received. Stopping the server...`。`docker stop`が15秒以内に戻る（時間を記録する）。終了コード0。**`docker stop`が戻ったあと、アナライザの信号が消えている**（消えないときは不合格。X310の電源を入れ直して止める）。ログに`device thread did not finish within 15 s`が無い |
| M2b | #38：`--init`なしでも同じ | S-I | M2aを、`--init`を外して繰り返す（`docker run -i --net=host --name ezsdr-bench ...`） | M2aと同じ |
| M2c | #22：一時停止中（`stopController`のあと）の`docker stop`が、終わらずに待たされない | S-I | M2aの手順2のあと、`python3 master_bench.py pause`。アナライザの信号の有無を記録する（一時停止で止まるかは確かめていない）。続けて手順3、4 | `docker stop`が15秒以内に戻る（変更前は一時停止中のスレッドが終わらなかった）。終了コード0。戻ったあと信号が消えている。`device thread did not finish`が出ていない（出たら、使用中のデバイスを破棄しなかったということで、不合格ではなく報告に書く） |
| M3-H1 | #16 H1：受信を止めた状態で`rx.receive(1000)` | S-A | `python3 master_bench.py r16 h1` | 1秒以内に`(チャネル数, 0)`と`COMMAND_REJECTED`（`Receive loop is not running`）の警告。続けて`startReceiveLoop()` → `rx.receive(2000)`が2000サンプルを返す。スクリプトが`OK`を2行出す |
| M3-H2 | #16 H2：要求なしで`rx.receiveResponseOnly()` | S-A | `python3 master_bench.py r16 h2` | 1秒以内に`RuntimeError`（`Expected 1 response, got 0`）。サーバーは次の命令に答える（`server alive`の行） |
| M3-H3 | #16 H3：`startReceiveLoop(onTime(今＋5秒))` → `rx.receive(1000)` | S-A | `python3 master_bench.py r16 h3`（デバイスの時刻を0にしてから、経過時間＋5秒の時刻で開始する） | 約5秒後（3〜7秒。デバイスの時刻合わせは0.5〜1.5秒後のPPSで0になるので、窓を広くとる）に1000サンプル。警告なし。`OK`の行 |
| M3-H4 | #16 H4：1 MS/sで2億サンプルの`rx.receive`（200秒）が最後まで受かる | S-C | `python3 master_bench.py r16 h4 --n 200000000`（PC側に3.2 GiB以上のメモリーが要る。サーバーは1.6 GiBと、受け取った結果の持ち分） | 最後まで受かる（`OK`の行）。警告なし |
| M3-H5 | #16 H5：受信中に長い`rx.receive`を呼び、USRPのケーブルを抜く | S-C | `python3 master_bench.py r16 h5`を実行し、`USRP のケーブルを抜いたら Enter`と出たら、X310の10 GbEケーブルを抜いてEnterを押す。ケーブルを抜いたままの状態で、結果が返ったあとに`python3 master_bench.py ledger`を実行する。終わったらケーブルを戻し、サーバーを起動し直す | 抜いてから60〜75秒で、長さ0の結果（`returned shape=(1, 0)`）と`RX_ERROR`（または`DEVICE_EXCEPTION`）。サーバーは次の接続を受け付ける |
| M3-H6 | #16 H6：`MultiUSRP`で過去の時刻を指定して開始 → `rx.receive(1000)` | S-D | `python3 master_bench.py r16 h6` | 60〜75秒で長さ0と`RX_ERROR`。続けて`stopReceiveLoop()` → `startReceiveLoop()` → `rx.receive(1000)`が通る（`OK`の行が2つ） |
| M3-H7 | #16 H7：H1のあと、サーバーの`maxReceiveBytes`いっぱいの要求が通る（捨てた要求の分が合計から引かれている） | S-B（`maxReceiveBytes`は100e6） | `python3 master_bench.py r16 h7 --maxbytes 100e6` | `OK   full-size request after an abandoned one` |
| M4 | #31：デバイスなしで、設定の不備が場所つきで断られ、終了コード1で終わる | S-H と同じ起動の仕方で、下の入力を1つずつ | 下の「M4の入力」の5つを、それぞれ`echo '<JSON>' \| docker run -i --rm --init --net=host ezsdr-master:uhd4.11; echo "exit $?"` | 1〜4は終了コード1で、下の「M4の入力」に書いた行が出る（スタックトレースなし）。5は警告を出して起動する（Ctrl-Cで止める） |
| M5 | #31：配布している設定例が、実機で起動する（警告なし） | X310の例と、HackRFの例 | 各設定例を、`args`（HackRFは`serial`）を実機に合わせて1つずつ起動する。X310：`for f in RFNoC_x310 RFNoC_x310_rx_replay x310_UBX_TXRX_v3 x310_UBX_DRAM_TX1x2_v3 x310_UBX_DRAM_TX2x1_v3; do sed 's/addr0=[0-9.]*/addr0=192.168.10.2/' ../../../config_examples/$f.json > results/ex_$f.json; done`（子基板が例と違うものは省く。`x310_CBX_TX2_RX2.json`はCBX用）。HackRF：`hackrf_info`でシリアルを調べ、`sed -e 's/2597349f/<TX機>/' -e 's/334a5bcf/<RX機>/' ../../../config_examples/hackrf_one_tx_rx.json > results/ex_hackrf.json`。HackRFのコンテナには`--privileged -v /dev/bus/usb:/dev/bus/usb`を足す（USBをコンテナへ渡す標準的な書き方。未確認）。起動したら`python3 master_bench.py ledger`を実行し、Ctrl-Cで止める（送信しない） | どれも、`Invalid config`と、Ez-SDRの`[EzSDR] WARNING:`の行が出ず（UHDなどの出力は対象外）、`Waiting for client connection`まで進む。`ledger`は`0 records`（HackRFの2台は、つながないか、アッテネータ越しにつないだままで起動する。起動時にデバイスが記録を出すものは、その内容を報告に書く） |
| M6a | #25：巨大な命令長を断り、接続を切る（デバイスなし） | S-H | `python3 master_bench.py r25 big` | `OK   server closed the connection`。エラーログに`COMMAND_REJECTED`、source `@server`、`Message too large: 17179869185 bytes (limit 17179869184)`。サーバーは落ちず、スクリプトが続けて新しい接続で記録を読める |
| M6b | #25：読まないクライアントへの送信が、60秒で時間切れになり、サーバーが次の接続を受け付ける | S-A | `python3 master_bench.py r25 stall --n 20000000`（受信要求を出し、結果を読まずに75秒待つ） | 75秒後にエラーログに`COMMAND_REJECTED`、source `RX0`、`Send to the client timed out (no progress for 60 s)`（`OK   ledger has`の行）。そのあとの新しい接続が答える |
| M6c | #25：待ち受けに`SO_REUSEADDR`が付き、サーバーを止めた直後に同じポートで起動できる（デバイスなし） | S-H | 1. S-Hで起動する（`docker run -i --rm --init --net=host --name ezsdr-bench ...`）。2. `python3 master_bench.py r25 big`（サーバーの側から接続を閉じさせる）。3. すぐ別の端末で`docker stop ezsdr-bench`し、**直後に**同じ手順1で起動し直す。4. `python3 master_bench.py ledger` | 手順3の起動がすぐに待ち受けを始め（`Waiting for client connection`）、手順4が5秒以内に答える。起動に何秒もかかる、または`bind`の失敗でサーバーが終わるときは不合格 |
| M7a | #19：信号を一度も設定していないループ送信の開始を、コントローラが断る | S-D | `python3 master_bench.py r19 nosig`（送信しない） | `TX_SIGNAL_REJECTED`、source `TX0`、`no transmit signal has been set; not starting`。サーバーは生きている（スクリプトがエラーログを読める） |
| M7b | #19：長さ0の信号を含む設定を、命令全体として断る | S-D（M7aの続き） | `python3 master_bench.py r19 empty`（送信しない） | `TX_SIGNAL_REJECTED`、source `TX0`、`signal of length 0`。サーバーは生きている |
| M7c | #19：送信中の差し替えが、範囲外の読み出しなく、新しい信号で始まる（**送信する。アッテネータをオーナーに確認してから**） | S-D | **アッテネータをオーナーに確認してから**、`python3 master_bench.py r19 swap`（1 MHzの信号を送信し、受信のピークを確かめたあと、長さを変えた信号に30回続けて差し替え、最後の信号のピークを確かめる） | `OK   first`と`OK   last`。サーバーが落ちない。数える記録は、M7cで増えた分で、`TX_SIGNAL_REJECTED`、`COMMAND_REJECTED`、`TX_SEND_FAILED`が増えていないこと（M7aとM7bの2件は残っていてよい。同じサーバーでM3-H6を先に行ったときの`RX_ERROR`なども残る。`TX_UNDERFLOW`は10 MS/sでは通常出ないが、出たらホスト負荷を疑って報告に書く）。最後は送信を止めている |
| M8a | #20：`changeAlignSize(0)`を断り、前の値を残す | S-A | `python3 master_bench.py r20 zero`（送信しない） | `COMMAND_REJECTED`、source `RX0`、`alignSize of 0; alignSize not changed`。続く`receive(4096)`が通る（`OK`の行） |
| M8b | #20、#21：巨大な`alignSize`を断る | S-A | `python3 master_bench.py r20 big` | `COMMAND_REJECTED`、source `RX0`、`alignSize of 4294967297 exceeds the limit ...; alignSize not changed`。続く`receive(4096)`が通る |
| M8c | #20：受信要求を出した後の`alignSize`の変更で、範囲外の読み出しやNaNが出ない | S-A | `python3 master_bench.py r20 live`（受信要求 → `changeAlignSize`（1000〜20000の乱数）→ 結果の取得を30回。信号は出さない） | `OK   0 bad results in 30 rounds`（形が`(1, 8192)`、全部有限、全部0ではない）。グリッドの位置までは確かめない |
| M9a | #21：サンプル数0の受信要求を断る | S-A | `python3 master_bench.py r21 zero` | `OK`（`RuntimeError`に`Unexpected response: 70`）。エラーログに`COMMAND_REJECTED`、`Receive request of 0 samples` |
| M9b | #21：取得の最大数と最小数の誤りで、結果の数0が返る | S-A | `python3 master_bench.py r21 count`（最大1・最小2と、最大2000・最小1025を生のTCPで送る） | `OK`が2行（結果の数0）。エラーログに`Invalid result count: max 1, min 2`と`max 2000, min 1025`。サーバーは生きている |
| M9c | #21：受信要求の合計が`maxReceiveBytes`を超えると`'F'`で断られ、結果を取り出すと空く | S-B | `python3 master_bench.py r21 maxbytes --maxbytes 100e6` | `OK`が5行（上限を超える要求は`F`、60 %の要求は`S`、さらに60 %は`F`、最初の結果が返る、取り出した後の要求が通る）。エラーログに`Receive request too large`が2件以上 |
| M10a | #33：Replay送信の再生中に、長さの違う信号を断り、再生は変わらない（**送信する。アッテネータをオーナーに確認してから**。RF Bの`TX/RX`には50 Ωの終端器などをつなぐ） | S-E | **アッテネータをオーナーに確認してから**、`python3 master_bench.py r33 t1`（`[S1,S1]`を再生 → 生のTCPで`[S1,S2]`（長さ16384と8192）を送る） | エラーログに`TX_SIGNAL_REJECTED`が1件、source `USRP0:TX:0`、`Replay TX signals must have the same length on all channels: channel 0 has 16384 samples, channel 1 has 8192`。`OK   before`と`OK   after the mismatched set`（どちらも同じ周波数のピーク）。サーバーは落ちない |
| M10b | #33：止めた状態で長さの違う信号を設定して開始しても、何も送信されない（`master`の挙動。#33のコメント） | S-E（サーバーを起動し直した直後） | **アッテネータをオーナーに確認してから**、`python3 master_bench.py r33 t2` | 設定で記録が1件（M10aと同じ文面）。開始では記録が入らない。`OK   after start: no tone`（f1とf2のビンが、中央値より10 dB未満） |
| M10c | #33：`USRP_TX_LoopDRAM`でM10aを繰り返す（受信のコントローラが無いので、スペクトラムアナライザで見る） | S-F。配線は`TX/RX` → アッテネータ → アナライザ | **アッテネータをオーナーに確認してから**、`python3 master_bench.py --rate 200e6 r33 t1 --no-rx`。スクリプトが`input()`で止まるので、そのたびにアナライザを見て、`[S1,S2]`を送る前後で、信号の周波数（中心 + 約1 MHz）が変わらないことを確かめてからEnterを押す。RF Bの`TX/RX`にも終端器（またはアッテネータ）を付ける | M10aと同じ記録（source `USRP_TX0:TX:0`。#27の後は、`USRP_TX_LoopDRAM`が`UHD_RFNoC`として動くので、設定のストリーマーが`USRP_TX0:0`のままでも、source は`USRP_TX0:TX:0`のままで変わらない）。アナライザで、差し替えの前後とも同じ周波数の信号（`-2.5 MHz`の信号が出ない） |
| M14a | #34：Replay送信の再生中に、長さの違う信号を断り、再生は変わらない（T4。**送信する。アッテネータをオーナーに確認してから**。RF Bの`TX/RX`には50 Ωの終端器などをつなぐ） | S-E | **送信の前に、毎回、配線とアッテネータをオーナーに確認してから**、`python3 master_bench.py r34 t4`（`[S1,S1]`（16384サンプル）を再生 → `CyclicTransmitter.setTransmitSignal`で`[S2,S2]`（8192サンプル）を設定。全チャネルが同じ長さなので、生のTCPは要らない） | エラーログに`TX_SIGNAL_REJECTED`が1件、source `USRP0:TX:0`、`cannot change the signal length while transmitting (playing 16384 samples, got 8192); ...`。`OK   before`と`OK   after the shorter set (rejected)`（S1のピークで、S2の周波数のビンが中央値より10 dB未満）。サーバーは落ちない |
| M14b | #34：再生中に同じ長さの信号へ差し替えると、書き込みが終わったあとは新しい信号だけになる（T5。命令が戻ってから2秒あとに受けた分で判定する） | S-E | **送信の前に、毎回、配線とアッテネータをオーナーに確認してから**（RF Bの`TX/RX`の終端はM14a〜cすべてに要る）、`python3 master_bench.py r34 t5`（`[S1,S1]`を再生 → 同じ長さで別の周波数の`[S3,S3]`を設定） | エラーログに`TX_SIGNAL_REJECTED`が入らない。`OK   after the same-length set`（S3のピークで、S1のビンが中央値より10 dB未満） |
| M14c | #34：止める → 短い信号を設定 → 開始で、新しい周期で送る（T6） | S-E | **送信の前に、毎回、配線とアッテネータをオーナーに確認してから**（RF Bの`TX/RX`の終端も）、`python3 master_bench.py r34 t6`（S1を再生 → 止める → S1と違う周波数で半分の長さのS2を設定 → 開始。直前にS3は送らない） | エラーログに`TX_SIGNAL_REJECTED`が入らない。`OK   after stop, set, start`（S2の周波数のピークで、S1のビンが中央値より10 dB未満）。周期の違いまでは見ない |
| M14d | #34：直す前のビルドで、長さの違う差し替えが前の信号の残りを送ることの確認（T3。**任意**。推論（UHDのソース）の確認だけ） | S-E（直す前のイメージ） | **送信の前に、毎回、配線とアッテネータをオーナーに確認してから**（RF Bの`TX/RX`の終端も）、直す前のイメージで`python3 master_bench.py r34 t4` | 直す前は断られず、`OK   after the shorter set (rejected)`が`FAIL`になる（S1のピークが残ったまま、S2の周波数のビンが10 dB以上になる、と推測。未確認） |
| M14e | #34：`USRP_TX_LoopDRAM`でT4とT5を繰り返す（T7。受信のコントローラが無いので、スペクトラムアナライザで見る。M10cと同じ受け方） | S-F。配線は`TX/RX` → アッテネータ → アナライザ。RF Bの`TX/RX`にも終端器 | **送信の前に、毎回、配線とアッテネータをオーナーに確認してから**、`python3 master_bench.py --rate 200e6 r34 t4 --no-rx`、続けて`... r34 t5 --no-rx`。`input()`で止まるので、そのたびにアナライザを見てからEnterを押す。#27の後は、起動時に`UHD_RFNoC`の送信Replayへ書き下される設定で行う（`USRP_TX_LoopDRAM`のまま） | T4：エラーログにM14aと同じ断り（source `USRP_TX0:TX:0`、長さは`--rate 200e6`でも16384と8192サンプル）。差し替えの前後とも1 MHz付近の信号（-2.5 MHzは出ない）。T5：記録なし。差し替えの後は-2.5 MHz付近の信号だけ（1 MHzは出ない）。`r34 t6`はこの構成では使わない |
| M11 | #23：Pythonの`typeConvert`（デバイスなし） | なし | `docker run --rm -v "$PWD/../..":/w:ro -w /w python:3.12-slim sh -c 'pip install -q numpy scipy matplotlib soundfile && python3 -B test_typeconvert.py'` | `ok`。実機の手順は無い（下の「手順なし」） |
| M12 | #18：`MultiUSRP`の`clockref`・`timeref`・`subdev`が2台目以降に効く | USRP 2台（X310が1台のときは**省略可**） | 省略可。2台あるとき：`"args": "addr0=<A>,addr1=<B>"`、`"clockref": ["internal", "external"]`にして起動する。2台目に外部の10 MHzを入れていなければ、UHDが2台目で外部クロックのロックに失敗して起動が止まるはず（推測。UHDの文面は未確認）。外部の10 MHzとPPSを両方に入れたときは起動する | 変更前は2台目が内部クロックのままで、黙って起動していた。変更後は、2台目の`clockref`が効いたことが、上の挙動の差で分かる |
| M13 | #31 段階3：デバイスを開いたあとのUHDの失敗が、`terminate`ではなく場所つきのエラーと終了コード1になる（**送信しない**） | USRP 2台（X310が1台のときは、下の2を省略してよい） | 1. `cfg_default_1ch.json`の`"args"`の`addr0=`を、つながっていないアドレス（例：`addr0=192.168.10.99`）にして起動する。2. `"type": "MultiUSRP"`で`"args": "addr0=<A>,addr1=<B>"`、`"clockref": ["internal", "nosuch"]`の設定で起動する（2026-12-07に`terminate called after throwing an instance of 'uhd::key_error'`で落ちた設定）。3. どちらの後も`echo $?`で終了コードを見る。`docker run`の`-t`なしで、標準エラーを`2>&1`で取る | 1・2とも、`terminate`と`Aborted`は出ない。標準エラーに`[EzSDR] Invalid config: devices.<名前>: <UHDの文面>`の行が出る（1はデバイスが見つからない旨、2は`nosuch`が`clock_source`として不正な旨。文面はUHD次第）。終了コードは1。`START`は出ない。2は、1台目を開いたあとの失敗なので、サーバーのログに`Using Device:`の行は出るが、プロセスが残らず、`docker ps`にもX310を掴んだままのコンテナがない（直後に同じデバイスで別のサーバーを起動できる）<br>3. 別々のデバイスで、先のデバイスを開いてから後のデバイスで失敗する場合：`devices`に、#2（`MultiUSRP`、`"mode": "RX"`、`addr0=192.168.47.37`、受信だけ）を先に、存在しないアドレス（`addr0=127.0.0.2`）のデバイスを後に書いて起動する。送信はしない。そのあと`uhd_usrp_probe --args addr=192.168.47.37`で#2が開けることを確かめる（これは片付けが走ったことの証明にはならない。デバイスを掴んだままのプロセスが無い、ということだけを示す）。合否：標準エラーに`[EzSDR] Invalid config: devices.<後のデバイスの名前>: `で始まる行が出て、終了コードは1（`terminate`なし）。 |

### M4の入力

```sh
# 1. devicesが無い
echo '{"version":3,"controllers":{},"port":8888}' | docker run -i --rm --init --net=host ezsdr-master:uhd4.11
#   → devices: required key is missing. Add "devices": { "<name>": { "type": ... } }.
# 2. portが文字列
echo '{"version":3,"devices":{},"controllers":{},"port":"8888"}' | docker run -i --rm --init --net=host ezsdr-master:uhd4.11
#   → port: must be an integer from 1 to 65535, got string "8888".
# 3. typeの綴りの誤りと、参照先が無いデバイス
echo '{"version":3,"devices":{"H":{"type":"HackRf","mode":"TX"}},"controllers":{"C":{"type":"CyclicTX","streamers":["Q"]}},"port":8888}' | docker run -i --rm --init --net=host ezsdr-master:uhd4.11
#   → devices.H.type: unknown device type 'HackRf'. Did you mean 'HackRF'? ...
#   → controllers.C.streamers[0]: device 'Q' is not defined. ...
# 4. HackRFの"mode"の綴り（以前は"RX"として動いた）
echo '{"version":3,"devices":{"H":{"type":"HackRF","mode":"tx","serial":"x","rate":20e6,"freq":2.4e9}},"controllers":{"C":{"type":"CyclicTX","streamers":["H"]}},"port":8888}' | docker run -i --rm --init --net=host ezsdr-master:uhd4.11
#   → devices.H.mode: unknown mode 'tx'. Did you mean 'TX'? Use one of 'TX', 'RX'.
# 5. 知らないキー（警告のあと起動する）
echo '{"version":3,"devices":{},"controllers":{},"port":8888,"prot":1}' | docker run -i --rm --init --net=host ezsdr-master:uhd4.11
#   → [EzSDR] WARNING: (top level): unknown key 'prot' is ignored. Did you mean 'port'?
```

上の「→」の行は、2026-12-06に、master の`5315db6`から作ったUHD 4.7のイメージ（デバイスなし）で確かめた出力の要旨である（4は`rate`と`freq`を足した入力で、`mode`の行だけが出ることを確かめた）。

デバイスを開く前に断られるので、`MultiUSRP`の`"mode"`とストリーマーの向きの食い違い（例：`"mode": "RX"`のデバイスの`U:TX:0`を`CyclicTX`から使う）も、デバイスなしで確かめられる（`8328427`以降のイメージ）。入力は`{"version":3,"devices":{"U":{"type":"MultiUSRP","mode":"RX","rx-channels":[],"tx-streamers":[{"channels":[0]}]}},"controllers":{"TX0":{"type":"CyclicTX","streamers":["U:TX:0"]}},"port":8888}`で、終了コード1と、`controllers.TX0.streamers[0]: 'U:TX:0' is a TX streamer, but devices.U.mode is "RX". Set "mode": "TRX" ...`の行が出れば合格。

## 手順なし

- **#23（Pythonの`typeConvert`）の実機：** 手順なし。変換はPC側の計算だけで、`test_typeconvert.py`（M11）が全値を確かめる。実機で見える差は、整数型の信号が範囲を超えたときの波形のひずみだけで、合否の基準を決められない。
- **#18（2台目以降の`clockref`など）：** X310が1台なので、M12は省略可。
- **#33 の`USRP_TX_LoopDRAM`で、止めた状態の設定と開始（T2）：** 手順なし。#33のコメントはT1の繰り返しだけを決めている。
- **#19 のHackRFでの差し替え（先頭から始まる）：** 手順なし。HackRFの送信には、masterでは、ループの途中にゼロが入る既知の不具合がある（#24。`work/err-uhd`で直してある）。判定できない。
- **#20 のグリッドの位置：** 手順なし。M8cは、範囲外の読み出しやNaNが出ないことだけを見る。変更後の受信の先頭が`t0 + k×新alignSize`に揃うかは、`rx_replay_bench`のような既知の波形での測定が要る。
- **#25 の同時接続の待ち（Q3）：** 手順なし。コードは変えておらず、文書だけの変更である。
- **#22 の、設定を読み終える前のSIGTERM：** 手順なし。ハンドラを登録する前なので効かず、範囲の外とした（#22のコメント）。

## 残すもの

- 各試験のサーバーのログ（`tee`した`results/server_*.log`）。
- `master_bench.py`の標準出力（`results/<番号>.txt`。`python3 master_bench.py ... 2>&1 | tee results/<番号>.txt`）。
- 使った設定ファイル（`results/cfg_*.json`、`results/ex_*.json`）。
- M2：アナライザの画面（`docker stop`の前、後）と、`time docker stop`の時間、終了コード。
- 試験したイメージのコミット（`docker inspect -f '{{index .Config.Labels "ezsdr.commit"}}' ezsdr-master:uhd4.11`）、`UHD_VERSION`、X310のFPGA imageの版。
- 合否と気づいたことは、issueごとにコメントする：#26（M1）、#38と#22（M2）、#16（M3）、#31（M4、M5）、#25（M6）、#19（M7）、#20（M8）、#21（M9）、#33（M10）、#31 段階3（M13）、#34（M14）。
- 不合格のとき：サーバーのログの該当部分、実行したコマンド、`ledger`の出力。
