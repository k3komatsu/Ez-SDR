# エラー記録簿の実機試験（issue #15 段階4b・4c）

`UHD_RFNoC`と`MultiUSRP`が、受信の欠落、late command、送信信号の拒否、例外をエラー記録簿に記録し、Pythonクライアントで見えることと、late commandの後に受信が格子の時刻から始まり直すこと（`docs/v3/usrp.md`の「受信の開始に間に合わなかったとき」）を、USRP X310で確かめる手順です。試験の予定日は2026-12-07で、#9の試験（`client/examples/rx_replay_bench/README.md`）の後に行います。

実機のないところで確かめたのは、`dub test`（5組のビルド）だけです。C++の記録の呼び出し、`md.error_code`の読み取り、例外の捕捉は、この試験で初めて動きます。

## 用意するもの

- USRP X310 1台。配線とアッテネータは`rx_replay_bench`と同じ（RF Aの`TX/RX` → アッテネータ → 2分配器 → RF Aの`RX2`とRF Bの`RX2`）。
- **送信する手順の前に、ループバックにアッテネータが入っていることを必ず確認する。** 下の表で「送信」と書いた手順が対象で、`err_bench.py e3`は送信の前に確認を求めます（`--yes`で省略）。
- 設定ファイルの`"args"`（`addr0=...`）を実機に合わせて書き換える。
  - `UHD_RFNoC`：`client/examples/rx_replay_bench/cfg_default_1ch.json`（`default`のRXとReplayのTX）。
  - `MultiUSRP`：`client/examples/err_bench/cfg_multiusrp.json`。
- ホストに負荷をかけるコマンド（E1）：`stress-ng`など。入っていなければ`python3 -c "while True: pass"`を数本。
- PC側のPythonには`numpy`などが要る（`client/ezsdr.py`が読み込む）。

## サーバの起動

試験するコミットからイメージを作る。UHDのバージョンはFPGA imageに合わせる（`rx_replay_bench/README.md`と同じ）。

```sh
docker build -f docker/v3_prebuild/Dockerfile \
  --build-arg UHD_VERSION=v4.11 --build-arg RUNTIME_IMAGE=ubuntu:26.04 --build-arg LDC_VERSION=1.41.0 \
  -t ezsdr-err:uhd4.11 .
docker run -i --rm --init --net=host ezsdr-err:uhd4.11 \
  < client/examples/rx_replay_bench/cfg_default_1ch.json 2>&1 | tee server_e1_rfnoc.log
```

設定を変える試験では、サーバを止めて（Ctrl-C）起動し直す。

## 試験スクリプト

`client/examples/err_bench/`で実行する。

```sh
python3 err_bench.py e1 [--seconds 20]
python3 err_bench.py e2 [--receive] [--stop] [--log FILE]
python3 err_bench.py e6 [--reps 8] [--log FILE]
python3 err_bench.py e3 [--yes]
python3 err_bench.py e4
```

どれも、最後にサーバの記録簿を`since=0`で全部読んで表示する。`ezsdr.py`が自動で読んだ分も含めて見える。

## 試験項目

| # | 確かめること | 設定 | 手順 | 合格の基準 |
|---|---|---|---|---|
| E1a | `UHD_RFNoC`の`default`のRXで、overflowが記録され、まとめられる | RFNoC。`RATE: 200e6`（足りなければ`CONSTANTS`のレートを上げず、負荷を増やす） | 1. サーバを起動する。2. 別のターミナルでホストに負荷をかける（全コアに`stress-ng --cpu 0`など）。3. `python3 err_bench.py e1 --seconds 20`。4. 負荷を止める。（送信はしない） | `USRP0:RX:0`から`RX_OVERFLOW`が記録され、記録全体の`count`の合計が2以上（受信開始の直後の最初の自動確認の前にoverflowが起きると、同じsourceで2件に分かれることがある）。サーバのログに`O`が出ている（UHDの出力。Ez-SDRはoverflowのたびには何も出力しない）。overflowが起きない場合は不合格ではなく、負荷を強めて再試験。 |
| E1b | `MultiUSRP`で同じ | MultiUSRP。`cfg_multiusrp.json` | 同上 | 同上。この構成では、変更前は`md.error_code`を見ていないので、記録は無い（比較したいときは、master のイメージで同じ試験をして、記録もログも無いことを確かめる）。 |
| E2a | `UHD_RFNoC`のlate commandで、受信が格子の時刻から始まり、記録される | RFNoC（`cfg_default_1ch.json`）。`RATE`を`200e6`と`10e6`にして2回 | `timeout 60 python3 err_bench.py e2 --receive`（`timeout`は、受信が返らないときに止めるため）。（送信はしない。スクリプトが最初に`stopReceiveLoop()`する。`initStreaming`の既定が`true`で、サーバの起動時にすでに受信が始まっていると、時刻つきの`start`が無視されるため） | 受信が返る（`受信できた: (1, 4096)`）。`RX_LATE_COMMAND`が出どころ＝コントローラ名（`RX0`）で1件、文面に`t0=0.5`、`t1`、`attempt 1`。文面に`the first sample was at tick`が付かない（付くと、実測の最初のサンプルの刻みが予約と違う）。サーバのログの`first sample at tick X, reserved tick Y`で、XとYが一致し、`(t1の刻み − t0の刻み)`が`alignSize × 間引き比`で割り切れる。ログに`Restarting continuous receive due to late command`が出ない。 |
| E2b | `MultiUSRP`で同じ | MultiUSRP（`cfg_multiusrp.json`） | 同上 | 同上。スクリプトが出す「startReceiveLoopから結果が返るまで」が10秒未満（待ちの3.0秒を含む）。 |
| E2c | 送信との位置関係が、間に合った場合と同じ（**送信する**） | RFNoC（`cfg_default_1ch.json`）。`RATE`を`200e6`、`50e6`、`10e6`にして、それぞれ行う | **アッテネータをオーナーに確認してから**、`rx_replay_bench.py capture --label e2c_ontime_<rate>`と`capture --label e2c_late_<rate> --rx-late 1.0`（送信は時刻どおり、受信のstartだけを開始時刻の1秒以上後に送る）。`compare results/e2c_ontime_<rate>.json results/e2c_late_<rate>.json`。lateの側は5回繰り返す | どの回も`failures=0`、`lags`が1種類で、`ontime`と同じ値。lateの側だけに`EzSDRWarning`（`RX_LATE_COMMAND`）が出る。200e6で食い違うときは、`rx_replay_bench/README.md`のT1の注意（`default`自身の欠落）に従い、50e6と10e6で判断する。 |
| E2d | 2チャネルのストリーマーで、チャネル間がずれない（**送信する**） | RFNoC。`rx_replay_bench/cfg_default_2ch.json`（二つのRadioからホストへ直接流す。`cfg_replay_2ch.json`は受信がReplay経由なので使えない）。`RATE: 10e6` | **アッテネータをオーナーに確認してから**、`capture --label e2d_ontime --reps 20`と`capture --label e2d_late --rx-late 1.0 --reps 20`、`compare results/e2d_ontime.json results/e2d_late.json` | `failures=0`。`ch1 - ch0 lag`が1種類で、`ontime`と同じ。周期4096の波形のlagは、4096サンプル単位のずれを見分けられないので、サーバのログの`first sample at tick`も照合する。1本のストリーマーの2チャネルは1回の`recv`で1個の時刻を共有するので、`ontime`の値が`t0`の刻み、`late`の値が予約した刻み（`reserved tick`）と一致することで、2チャネルが同じ枠から始まったと判断する。 |
| E2e | t1を待つ間のstopで、旧予約が消え、その後の新しい時刻つきstartが予約どおりに始まる | RFNoC。`RATE: 1e6`（DDCが間引く）にし、スクリプトが`alignSize`を`2**20`にする（格子の間隔が約1.05秒）。再予約の直後の`recv`は、時刻つきの開始を待つ間は最大0.1秒で戻り、その後にSTOPが処理される。旧t1は再予約から約0.1秒先（余裕）に、格子の切り上げ（0〜1.05秒）を足した時刻なので、切り上げが小さい試行（約1割）ではSTOPがt1に間に合わない。その試行は判定に使わず、スクリプトが最大5回やり直す（5回とも間に合わなければ(1)の不合格）。(1)は、STOPを発行した時点の装置時刻（ログ`stop issued at device time T s`。捨て読みの前に出る）で判定する。サーバの出力を`tee`したファイルを`--log`で渡す | `timeout 120 python3 err_bench.py e2 --stop --log server_e2e.log`（lateにして、サーバのログに再予約の行が出たら`stopReceiveLoop()`し、ホストは読まずに3秒待つ。次に遠い未来の時刻つきの`startReceiveLoop`を出して直ちに`stopReceiveLoop()`し、その捨て読みを見る。最後に、装置の時刻より約5秒先の時刻つきの`startReceiveLoop`と`receive(4096)`。送信しない。`--log`を省くと、ログを見て手でEnterを押し、結果も手で確かめる） | (1) 最初のstopのログ`stop issued at device time T s`のTが、再予約のログ`re-arming the start at t1=X s`のXより小さい（STOPの発行が旧t1より前）。(2) 観測用の（遠い未来の）開始から直後のstopまでの間に、ログ`first sample at tick`が出ず、stopのログ`drained N samples, M events`が`N == 0`かつ`M == 0`（Mはタイムアウト以外の通知、overflowなど。drainはoverflowで打ち切らず、本当のタイムアウトまで読む）（最初のstopから本当の開始までの間に、旧予約のデータが1つでも届いていれば、通常のtickが読んで`first sample at tick`が出るか、stopの捨て読みが0にならない）。(3) 新しい開始のログ`first sample at tick X, reserved tick Y`で、X == Y。(4) 受信が返る。(5) `RX_LATE_COMMAND`は記録されない（始め直しが成立する前に止めたため）。(6) サーバが落ちない。`--log`を付けたとき、(1)〜(3)の不合格と`RX_LATE_COMMAND`の記録があれば、スクリプトは非0で終わる。限界：時刻情報のないメタデータの旧サンプルを、STOPの捨て読みより先に通常の`recv`が読み切る経路は、掲載のFPGA構成で起きるかを確かめていない（起きると(2)は旧データを見落とす）。UHDの`O`（overflow）は参考で、合否には使わない。 |
| E2f | 間に合うstartが変わらない | RFNoCとMultiUSRP | RFNoC：E2cの`ontime`と、`rx_replay_bench/README.md`のT1の`default`。MultiUSRP：`cfg_multiusrp.json`でサーバを起動し、`rx_replay_bench.py capture --label e2f_multiusrp_ontime --dev USRP0`（`--rx-late`なし）。同じ設定で、masterから作ったイメージでも同じ`capture --label e2f_multiusrp_master`を行い、`compare results/e2f_multiusrp_ontime.json results/e2f_multiusrp_master.json`（すべて**送信する**。アッテネータをオーナーに確認する） | `RX_LATE_COMMAND`が記録されない。`lags`が1種類で、masterと同じ値（E5と兼ねる）。 |
| E2g | #17：`MultiUSRP`のstopの捨て読みが、2チャネルとfc64でメモリを壊さない | MultiUSRP。`cfg_multiusrp_2ch_fc64.json`（X310のRadio AとB、`ComplexFloat64`） | `timeout 180 python3 err_bench.py e6 --log server_e2g.log`（`--log`はサーバの出力を`tee`したファイル。受信器は`dtype_wire=None, dtype_cpu=np.complex128`で作り、サーバの型を取得する。X310のMultiUSRPは2チャネルの時刻なしの開始を拒否するので、各回を装置の時刻に基づく時刻つきの開始にして、受信が始まってから`stopReceiveLoop()`する。これを8回繰り返し、各回で最初のサンプルの刻みが予約と一致すること（開始の成功）と、利用者のstopの完了行の捨て読みのサンプル数を確かめる。開始前に、サーバの型が`ComplexFloat64`でなければ失敗にする。1回でも失敗すれば不合格（利用者のstopの完了行が`ended by timeout`でない回も不合格）。捨て読みのサンプル数が正の回が1つもなくても不合格（流れている最中に止められていない）。レートは10 MS/s（2チャネル×200 MS/sは10 GbEを超える）。送信しない） | サーバが落ちず、最後の受信が`(2, 4096)`の`complex128`で返る（違えばスクリプトが非0で終わる）。変更前のイメージ（master）では、メモリ破壊で落ちることがある（落ちなくても不合格とは限らない）。 |
| E3 | #10の再現：奇数サンプルの信号がReplay TXに断られ、クライアントに伝わる | RFNoC | **送信の確認をしてから**`python3 err_bench.py e3`。スクリプトは奇数サンプル（4095）の信号を設定し、続けて送信開始を試みる。実際には送信されないはずだが、断りが効かなかった場合は前の信号が送信されるので、アッテネータの確認は必須 | `setTransmitSignal`が`EzSDRError`で、`types`に`TX_SIGNAL_REJECTED`、メッセージに`multiple of the Replay word`。`startTransmitLoop`も`EzSDRError`で`TX_SIGNAL_REJECTED`（`not starting`）。スペクトラムアナライザなどで、信号が出ていない。サーバのログに同じ理由が出ている。 |
| E4a | 壊れたJSONの`setParam`で`MultiUSRP`が落ちず、記録される | MultiUSRP | `python3 err_bench.py e4`（送信なし） | `EzSDRError`で`DEVICE_EXCEPTION`、sourceが`USRP0`、メッセージが`setParam failed: ...`。続く`getParamFromDevice`が返り、サーバが生きている。変更前は、サーバが落ちて`ConnectionError`になる。 |
| E4b | 同じ試験を`UHD_RFNoC`で | RFNoC | 同上 | 同上 |
| E5 | 回帰：`rx_replay_bench`のT1とT2が、masterのイメージの結果と同じ | `rx_replay_bench/README.md`のT1、T2のとおり | このブランチのイメージで、T1（`default`と`replay`、200M、50M、10M）とT2（`--reps 100`）を行う。**送信する**（`rx_replay_bench`が確認を求める） | T1：両方の`lags`が1種類で同じ値、masterの値とも同じ。T2：`failures=0`、`lags`が1種類でmasterと同じ、`phase std`がmasterと同程度（0.1 rad程度以下）。サーバのログに`Replay capture failed`が出ない。`rx_replay_bench.py`の標準エラーに`EzSDRWarning`が出ない（既定の`errors="warn"`で、`CAPTURE_FAILED`などが記録されれば警告になる）。 |
| E7a | `USRP_TX_LoopDRAM`の`setParam`、`getParam`、`query`でサーバが落ちず、`COMMAND_REJECTED`が記録される（変更前は`assert(0)`で落ちる） | `config_examples/x310_UBX_DRAM_TX1x2_v3.json`（`args`を実機に合わせる） | サーバを起動し、`ezsdr.EzSDRClient("127.0.0.1", 8888)`で`setParamToDevice("USRP_TX0","foo","1")`と`getParamFromDevice("USRP_TX0","foo")`を呼び、`client.fetchErrors(since=0)`を表示する（送信しない） | どちらも`EzSDRError`にならずに戻り、`getParamFromDevice`は`"null"`。`COMMAND_REJECTED`が出どころ`USRP_TX0`で`setParam is not supported by this device: key foo`と`getParam is not supported ...: key foo`。サーバが生きている。 |
| E7b | `USRP_TX_LoopDRAM`の正常な送信で、記録が増えない（回帰。**送信する。アッテネータをオーナーに確認する**） | 同上 | **アッテネータをオーナーに確認してから**、`TX0`に信号を設定して`startTransmitLoop`、数秒後に`stopTransmitLoop`。 | 記録簿に何も入らない。スペクトラムアナライザなどで、変更前と同じ信号が出る。`setTransmitSignal`の失敗（`TX_SIGNAL_REJECTED`、`TX_SEND_FAILED`）は実機では起こしにくいので、`unittest`で確かめておらず、この試験でも確かめない。 |
| E8b | `HackRF`の受信で、待ち行列が満杯のとき`RX_OVERFLOW`が1件にまとまる | 同上。`HackRF_1`の`bufferSize`を小さく（例：`4096`）して、ホストに負荷をかける | `CyclicReceiver`で`startReceiveLoop()`したまま、`receive`を呼ばずに数秒待ち、`fetchErrors(since=0)`を表示する（送信しない） | `RX_OVERFLOW`が出どころ`HackRF_1`、文面`RX queue full; samples dropped`で、`count`が2以上の1件。サーバのログに`HackRF-RX: Received ... but only ... samples are stored`が出ている。 |
| E8c | `HackRF`の送信の待ち行列が空のときの`TX_UNDERFLOW`と、開始の初期充填で記録されないこと | - | 実機の手順は無い。信号を設定せずに開始すると、既存の`% length`が0で割り、サーバが落ちることがあるため。`unittest`（`source/device/hackrf.d`の末尾）で、開始の先行充填（libhackrfが開始の中で呼ぶ4回）のコールバックでは記録されず、5回目以降の空のコールバックで`TX_UNDERFLOW`が記録されることを確かめた。 | - | - |
| E8d | `HackRF`の開始の失敗（`DEVICE_ERROR`） | - | 実機の手順は無い。二重の開始はコントローラが止めるので`hackrf_start_rx`まで届かず、失敗を安全に起こせない。`unittest`でだけ確かめた（文面と、`HACKRF_ERROR_LIBUSB`が固定の名前になること）。 | - | - |
| H0 | #24：`"mode"`の誤りを断る（不正な値を試す場合は**送信しない**。HackRF不要。`"TX"`に戻して起動すると実機を開く） | `config_examples/hackrf_one_tx_rx.json` | 設定の`"mode"`を`"tx"`にして起動する。`"TX"`に戻して起動する | `"tx"`ではサーバが起動せず、装置名と`"tx"`を含むメッセージが出る。`"TX"`では起動する。 |
| H1 | #24：ループの途中にゼロが入らない（**送信する。毎回、配線とアッテネータ、利得（設定例は`useRFAmp: true`、`gain: 47`）をオーナーに確認する**） | HackRF One 2台。TXのアンテナ端子 → アッテネータ → RXのアンテナ端子 | 振幅が一定の信号（例：int8で振幅100の複素正弦波）を、256の倍数でない長さ（例：1337）で`transmit()`する。1秒待ってから、RXで100万サンプル以上を受信する。`abs(x)`が中央値の1/4を下回るサンプルの連なりを数える。`fetchErrors(since=0)`を表示する。直す前のコミット（11f913c）のイメージでも同じことを行う | 直した後：連なりが0個で、`TX_UNDERFLOW`も0件。直す前：長さ199前後までの連なりが多数ある。`TX_UNDERFLOW`が記録された回は、その分の連なり（約131072サンプル）を除いて数える。直す前に現象が見えなければ、そのことをissue #24に書く。 |
| H2 | #24：開始の直後にゼロのブロックが無い（**送信する。H1と同じ確認**） | 同上 | RXで`receiveRequestOnly()`により受信要求を出してから（`startReceiveLoop()`だけでは立ち上がりを含む録音を確保できない）、TXで`transmit()`する。開始をまたぐ受信（例：200万サンプル）で、信号が立ち上がった位置から後ろに、13万サンプル前後の無信号の区間があるかを見る | 直した後：立ち上がりの後に無信号の区間が無い。直す前：立ち上がって最大2048サンプルの後に、約39万サンプルの無信号がある。 |
| H3 | #24：`bufferSize`が効く（**送信する。H1と同じ確認**） | 同上。TXの`bufferSize`を4096と省略（131072）にする | 20 MS/sでH1を行う。転送の長さはログに出ないので判定に使わない（待ち行列の容量が`bufferSize`に従うことは`unittest`で確かめた）。`TX_UNDERFLOW`の件数はホスト負荷にも左右されるので参考にとどめる | どちらの`bufferSize`でもサーバが起動して送信でき、underflowの無い区間にはゼロの連なりが無い。 |
| H4 | #24：`onTime`付きの開始で始まり、記録が増えない（**送信する。H1と同じ確認**） | 同上 | `SimpleClient.sync()`はHackRFだけの構成では`USRP0`を待ち続けるので使わない。`dtype_wire=None`の`CyclicTransmitter`と`CyclicReceiver`で、信号を設定し、`onTime`付き（`startTransmitLoop(ezsdr.onTime(...))`）で開始を直接送り、RXで受信する。`fetchErrors(since=0)`を表示する | 信号が受信でき、HackRFを出どころとする記録が無い。`onTime`の時刻を待たずに始まる。 |
| E9a | `default`送信の非同期の通知（underflow）が、送信している最中に`TX_UNDERFLOW`として記録される（**送信する。アッテネータをオーナーに確認する**） | RFNoC：`err_bench/cfg_default_tx.json`（TXが`default`。`rx_replay_bench/cfg_default_1ch.json`はTXがreplayなので使えない）。`RATE: 200e6`。MultiUSRP：`cfg_multiusrp.json`。ホストに負荷をかける（`stress-ng --cpu 0`） | **アッテネータをオーナーに確認してから**、`python3 err_bench.py e9 --block 256 --seconds 30`。送信を始め、`TX_UNDERFLOW`が記録されるのを待ち（記録されたら止める）、記録を表示する。サーバのログの`U`の数も数える | 表示が「送信中に`TX_UNDERFLOW`が記録された: True」。RFNoCは出どころ`USRP0:TX:0`、文面`underflow (an internal send buffer has emptied)`。MultiUSRPも、X310（RFNoCの装置）では出どころがストリーマー名で、チャネル番号は付かない。B2xxなどRFNoCでない装置では、出どころが`USRP0:TX`、文面の最後に`(channel N)`が付く（`md.channel`は装置のチャネル番号）。`count`が1以上。サーバのログに`U`が出ている（UHDの出力。Ez-SDRは件ごとには何も出さない）。通知は最大10ms程度遅れて記録される。送信中にサーバが落ちない。 |
| E9b | 過去の時刻で送信を始めると`TX_TIME_ERROR`が記録される（**送信する。アッテネータをオーナーに確認する**） | 同上。`RATE: 10e6` | **アッテネータをオーナーに確認してから**、`python3 err_bench.py e9 --late --block 4096 --seconds 10`（`ezsdr.onTime(0.001)`、装置の時刻より前の時刻で`startTransmitLoop`する） | 「送信中に`TX_TIME_ERROR`が記録された: True」。出どころと文面の形はE9aと同じで、文面は`time error (a packet had a time that was late)`。サーバのログに`L`が出ている（UHDの出力）。通知が返らない機種では記録されない（その場合は不合格にせず、報告に書く）。 |
| E9c | 通知を読むことが、送信の速度を落とさない（**送信する。アッテネータをオーナーに確認する**） | RFNoCとMultiUSRP。PCがぎりぎり追いつくレートにする（E9aでunderflowが時々起きる程度。例：RFNoCは`RATE: 50e6`、`--block 4096`）。条件は変えない（同じPC、同じ負荷、同じ設定、同じ`--block`） | **アッテネータをオーナーに確認してから**、このブランチのイメージと、masterから作ったイメージで、それぞれ`python3 err_bench.py e9 --block 4096 --seconds 30 --full-time`を3回行う。各回で、サーバのログの`U`の数と、スクリプトが表示する`TX_UNDERFLOW`のcountの合計（masterは記録が無いので0）を控える。サーバの`top`のCPU使用率も控える | 3回の`U`の数の中央値が、このブランチでmasterと同じ程度（目安：masterの1.2倍以内。ばらつきが大きいときは回数を増やす）。このブランチの`TX_UNDERFLOW`のcountの合計が、`U`の数の近く（通知は`U`と1対1ではないため、同じ桁であればよい）。CPU使用率の増加は数ポイント以内。 |

諦めた場合（5回予約し直しても始まらない）は、実機では起こせないので、`dub test`の`unittest`（`source/controller/cyclicrx.d`のL4、L5）だけで確かめています。一部のチャネルだけがlateになる場面も、狙って起こせません。

## 残すもの

- 各試験のサーバのログ（`tee`したファイル）。
- `err_bench.py`の標準出力（記録の`seq`、種類、`count`、source、メッセージ）。
- E5は`results/*.json`と`compare`の出力。
- 不合格のとき：サーバのログの該当部分、`UHD_VERSION`、FPGA imageの版、実行したコマンド。
