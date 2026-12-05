# エラー記録簿の実機試験（issue #15 段階4b・4c）

`UHD_RFNoC`と`MultiUSRP`が、受信の欠落、late command、送信信号の拒否、例外をエラー記録簿に記録し、Pythonクライアントで見えることを、USRP X310で確かめる手順です。試験の予定日は2026-12-07で、#9の試験（`client/examples/rx_replay_bench/README.md`）の後に行います。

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
python3 err_bench.py e2 [--receive]
python3 err_bench.py e3 [--yes]
python3 err_bench.py e4
```

どれも、最後にサーバの記録簿を`since=0`で全部読んで表示する。`ezsdr.py`が自動で読んだ分も含めて見える。

## 試験項目

| # | 確かめること | 設定 | 手順 | 合格の基準 |
|---|---|---|---|---|
| E1a | `UHD_RFNoC`の`default`のRXで、overflowが記録され、まとめられる | RFNoC。`RATE: 200e6`（足りなければ`CONSTANTS`のレートを上げず、負荷を増やす） | 1. サーバを起動する。2. 別のターミナルでホストに負荷をかける（全コアに`stress-ng --cpu 0`など）。3. `python3 err_bench.py e1 --seconds 20`。4. 負荷を止める。（送信はしない） | `USRP0:RX:0`から`RX_OVERFLOW`が記録され、記録全体の`count`の合計が2以上（受信開始の直後の最初の自動確認の前にoverflowが起きると、同じsourceで2件に分かれることがある）。サーバのログに`O`が出ている（UHDの出力。Ez-SDRはoverflowのたびには何も出力しない）。overflowが起きない場合は不合格ではなく、負荷を強めて再試験。 |
| E1b | `MultiUSRP`で同じ | MultiUSRP。`cfg_multiusrp.json` | 同上 | 同上。この構成では、変更前は`md.error_code`を見ていないので、記録は無い（比較したいときは、master のイメージで同じ試験をして、記録もログも無いことを確かめる）。 |
| E2a | `UHD_RFNoC`のlate commandが記録され、受信が再開する | RFNoC | `python3 err_bench.py e2 --receive`。（送信はしない） | `RX_LATE_COMMAND`が1件以上。`--receive`の受信が返る（`受信できた: (1, 4096)`）。サーバのログに`Restarting continuous receive due to late command`。 |
| E2b | `MultiUSRP`のlate commandが記録される（記録だけを確かめる） | MultiUSRP | `python3 err_bench.py e2`（`--receive`なし。送信はしない） | `RX_LATE_COMMAND`が1件以上。サーバが生きていて、`stopReceiveLoop`が通っている（スクリプトが最後まで終わる）。 |
| E3 | #10の再現：奇数サンプルの信号がReplay TXに断られ、クライアントに伝わる | RFNoC | **送信の確認をしてから**`python3 err_bench.py e3`。スクリプトは奇数サンプル（4095）の信号を設定し、続けて送信開始を試みる。実際には送信されないはずだが、断りが効かなかった場合は前の信号が送信されるので、アッテネータの確認は必須 | `setTransmitSignal`が`EzSDRError`で、`types`に`TX_SIGNAL_REJECTED`、メッセージに`multiple of the Replay word`。`startTransmitLoop`も`EzSDRError`で`TX_SIGNAL_REJECTED`（`not starting`）。スペクトラムアナライザなどで、信号が出ていない。サーバのログに同じ理由が出ている。 |
| E4a | 壊れたJSONの`setParam`で`MultiUSRP`が落ちず、記録される | MultiUSRP | `python3 err_bench.py e4`（送信なし） | `EzSDRError`で`DEVICE_EXCEPTION`、sourceが`USRP0`、メッセージが`setParam failed: ...`。続く`getParamFromDevice`が返り、サーバが生きている。変更前は、サーバが落ちて`ConnectionError`になる。 |
| E4b | 同じ試験を`UHD_RFNoC`で | RFNoC | 同上 | 同上 |
| E5 | 回帰：`rx_replay_bench`のT1とT2が、masterのイメージの結果と同じ | `rx_replay_bench/README.md`のT1、T2のとおり | このブランチのイメージで、T1（`default`と`replay`、200M、50M、10M）とT2（`--reps 100`）を行う。**送信する**（`rx_replay_bench`が確認を求める） | T1：両方の`lags`が1種類で同じ値、masterの値とも同じ。T2：`failures=0`、`lags`が1種類でmasterと同じ、`phase std`がmasterと同程度（0.1 rad程度以下）。サーバのログに`Replay capture failed`が出ない。`rx_replay_bench.py`の標準エラーに`EzSDRWarning`が出ない（既定の`errors="warn"`で、`CAPTURE_FAILED`などが記録されれば警告になる）。 |

### E2c（任意）：MultiUSRPのlate commandの後の今の挙動

今の挙動は、late commandの後に何も流れてこず、`receive`が返らないことです。このとき`popReceiveResult`が待ち続け、TCPのスレッドが塞がるので、記録を読むことも、ほかのコマンドを送ることもできません。**Ctrl-Cした後は、サーバを再起動する必要があります。** この挙動は設計し直す予定です（issue #15のコメント7433325325：alignSizeの格子の上の時刻で受信を予約し直す）。確かめたいときだけ、`python3 err_bench.py e2 --receive`を行い、返らないことを見たら、Ctrl-Cしてサーバを再起動する。合否の基準は無い。

## 残すもの

- 各試験のサーバのログ（`tee`したファイル）。
- `err_bench.py`の標準出力（記録の`seq`、種類、`count`、source、メッセージ）。
- E5は`results/*.json`と`compare`の出力。
- 不合格のとき：サーバのログの該当部分、`UHD_VERSION`、FPGA imageの版、実行したコマンド。
