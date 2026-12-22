# bladeRF 2.0 micro の実機試験（#37．段階 B1：受信と`setParam`，段階 B2：送信）

`"type": "BladeRF"`（`docs/v3/bladerf.md`）を，手元のbladeRF 2.0 micro xA4で確かめる手順です．試験は T0〜T4（受信まで，B1）と T5〜T9（送信，B2）です．**実機では何も確かめていません**（ハードウェアなしで確かめたのは，`dub test`と，デバイスなしの起動の失敗の文面だけです）．

## 決まり

- 試験は，オーナーの了承を得て，usrp-lnx03で行います．
- **X300またはbladeRFから送信する手順（T4〜T9）の前には，毎回，配線と30 dB以上のアッテネータをオーナーに確認します．** 確認が取れるまで，送信するコマンドを実行しません．確かめる内容は，(1) 送信の端子（X300の`TX/RX`，bladeRFの`TX1`，J2）がアンテナではなくケーブルにつながっていること，(2) 間に30 dB以上のアッテネータが入っていること，(3) 受け側の端子（bladeRFの`RX1`，J1，またはX300の`RX2`）．bladeRFの送信は利得60でおよそ0 dBm（設計の読み．実測していない）なので，**試験の利得は30から始めます**．X300の利得は低い値（`cfg_x300_tx.json`は0）から始めます．**確認が覆うのは，同じ配線のままの，その手順の中の送信の再開すべて（T6の`sync`の繰り返し，T7の止め直しなど）です．配線を変えたら，もう一度確認します．** `bladerf_bench.py`のt6，t7，t8と`setparam_bench.py`の送信の手順は，送信の前に確認を求めます．台本は，例外やCtrl+Cのときも送信の停止を試みます（止まったかは，サーバーのコンテナ名で止めるなどして確かめます）．
- T0〜T3では，bladeRFは**送信しません**（`cfg_blade_rx_*.json`は`tx-freq`を書かない）．アンテナ端子（`RX1`）には，何もつながないか50 Ωで終端します（T4は，アッテネータ経由でX300をつなぎます）．T5〜T9は`cfg_blade_trx_f32.json`（`tx-freq`あり）を使います．
- プロセスやコンテナを止めるときは，PIDかコンテナ名で指定します（名前のパターンでは止めません）．
- 結果は`~/local_work/bench-<日付>/results/`に，手順の番号ごとに残します．
- コンテナへのUSBの渡し方は`--device /dev/bus/usb`（だめなら`-v /dev/bus/usb:/dev/bus/usb --privileged`）です．どちらで通ったかを結果に書きます．

## 用意するもの

- bladeRF 2.0 micro xA4（USB 3.0でつなぐ）．
- 受け手・送り手のX300 #2（UBX-160，192.168.47.37）．T4で使います．
- 試験するコミットのDockerイメージ（ビルダー段のイメージは，T0で`bladeRF-cli`を使うため）：

```sh
# リポジトリのルートで
docker build -f docker/v3_prebuild/Dockerfile --build-arg UHD_VERSION=v4.10 --build-arg LDC_VERSION=1.41.0 \
  -t ezsdr-blade:uhd4.10 .
docker build -f docker/v3_prebuild/Dockerfile --build-arg UHD_VERSION=v4.10 --build-arg LDC_VERSION=1.41.0 \
  --target builder -t ezsdr-blade-builder:uhd4.10 .
# UHD 4.7〜4.9 なら LDC_VERSION=1.39.0
```

- 設定ファイル：`cfg_blade_rx_f32.json`，`cfg_blade_rx_i16.json`，`cfg_blade_trx_f32.json`（`"serial"`を T0 で読んだ値に書き換える），`cfg_x300_tx.json`（T4の送り手．`"args"`を合わせる），`cfg_x300_rx.json`（T5の受け手．`"args"`を合わせる）．
- PC側のPythonには`numpy`などが要ります（`client/ezsdr.py`が読み込みます）．

## 試験

| # | 送信 | 手順 | 合否の基準 |
|---|---|---|---|
| T0 | なし | **デバイスを開いて版とFPGAを読むだけ．** ビルダー段のイメージで，`docker run --rm -it --name blade-t0 --device /dev/bus/usb ezsdr-blade-builder:uhd4.10 bash`．**`/work`（イメージにコピーしたリポジトリ）ではなく，FPGAの画像（`*.rbf`）を置いていないディレクトリ（例：`cd /tmp`）で実行する**（ライブラリはカレントディレクトリなどから`hostedxA4.rbf`を見つけると，版を表示する前に自動でロードする．`BLADERF_SEARCH_DIR`も付けない）．中で`bladeRF-cli -p`，続けて`bladeRF-cli -e version -e info`．FPGAが未設定と出たら，ここで止めて結果をオーナーに報告する（画像は読み込まない） | シリアル，ファームウェアの版，FPGAが設定済みか，FPGAの版と発生元，USBの速度（SuperSpeed）が読める．この結果で，使うFPGAの画像の版（ファームウェアv2.5.0以降はFPGA v0.16.0，v2.4.0以前はv0.15.x）と与え方（`BLADERF_SEARCH_DIR`のマウントか，フラッシュ）を決める．ファームウェアと合う画像が無い，またはUSB 2.0でつながっているなら，先へ進まずオーナーに報告する．**ファームウェアとFPGAの書き換えは，オーナーがホストで行う** |
| T0b | なし | T0で決めた画像を`BLADERF_SEARCH_DIR`で与え（`-v <画像のディレクトリ>:/fpga:ro -e BLADERF_SEARCH_DIR=/fpga`），もう一度`bladeRF-cli -e version -e info` | FPGAが設定済みになり，版が画像の版と一致する．ライブラリが版の組の警告・エラーを出さない |
| T1 | なし | 受信だけの設定（`cfg_blade_rx_f32.json`）でサーバーを起動する：`docker run -i --rm --init --net=host --name blade-t1 --device /dev/bus/usb -v <画像のディレクトリ>:/fpga:ro -e BLADERF_SEARCH_DIR=/fpga ezsdr-blade:uhd4.10 < cfg_blade_rx_f32.json 2>&1 \| tee t1.log`．続けて，誤った設定を一つずつ：`serial`違い，`rate`が範囲外（100000），`rx-gain`が範囲外（100），`rx-gain`なし，`BLADERF_SEARCH_DIR`なしでFPGA未設定（電源を入れ直した直後で，フラッシュに書いていない場合だけ） | 正しい設定：素性の1行（`[bladerf] BLADE0: serial ..., board bladerf2, FPGA ...`）がT0と一致し，エラーなく待ち受ける．誤った設定：それぞれ`docs/v3/bladerf.md`の文面（`[EzSDR] Invalid config: devices.BLADE0...`）が標準エラーに出て，終了コード1．デバイスは開いたままにならない（直後に正しい設定で起動できる） |
| T2 | なし | T1のサーバーに対し，アンテナ端子を50 Ωで終端（または開放）し，10 MSPSで`python3 bladerf_bench.py t2`（1e6サンプルを10回）．`cfg_blade_rx_f32.json`（`ComplexFloat32`）と`cfg_blade_rx_i16.json`（`ComplexInt16`）の両方で | 毎回，頼んだ数が返る．エラーログが空．値が雑音（全ゼロでも飽和でもない）．`ComplexInt16`の値が16の倍数（下位4 bitが0） |
| T3 | なし | `cfg_blade_rx_f32.json`で`python3 bladerf_bench.py t3`．未来の時刻（`onTime(0.5)`）で開始して受信 → 止める → 原点を決めたあとで過去の時刻で開始して受信（(a)`onTime(0.0)`．(b)止めて0.2秒待ってから`onTime(0.6)`）．`alignSize`は4096．台本が最初に受信を止めて原点を戻す（サーバーは起動直後から受信中で，止めないと最初の開始の命令は何もしない） | 未来の時刻：開始の命令の約0.5秒後に先頭のサンプルが来て（台本が経過時間を測る），記録なし．過去の時刻((a)(b)とも)：`RX_LATE_COMMAND`が1件で，受信は続き，開始の命令から先頭のサンプルまで0.1秒以上かかる（古いサンプルが即座に返っていない）．照合は記録の有無と経過時間で行う．`[rx_grid]`の行は予約値なので，合否に使わない．(a)は上流の`TIME_PAST`でもlateになるので，過去側の処理の確認になるのは(b)．(b)の目標がまだ読まれていないバッファーに残っているかは推測（10 MSPSで1バッファー約6.5 msが32個，止めた位置から約210 ms分）で，実機で確かめていない．(b)がFAILで，`RX_LATE_COMMAND`が0件かつ経過時間が短いなら古いサンプルが返った（過去の時刻の判定の不具合）．`RX_LATE_COMMAND`は1件で経過時間だけ短い，または件数が合わないときは，バッファーの状況の前提が外れた可能性があるので，待ち時間（0.2秒）と時刻（0.6）を変えて調べる |
| T4 | **あり（X300から）** | **送信の前に，配線と30 dB以上のアッテネータをオーナーに確認する．** X300 #2（`cfg_x300_tx.json`，ポート8889）から，中心（2.45 GHz）+100 kHzのCWを低い利得で送り，アッテネータ経由でbladeRFの`RX1`に入れる：`python3 ../setparam_bench/setparam_bench.py --port 8889 --dev USRP0 --rate 10e6 tx start --tone 100e3`（確認）．bladeRFのサーバー（ポート8888）で`python3 ../setparam_bench/setparam_bench.py --dev BLADE0 --rate 10e6 rx`（受信のスペクトルのピークと電力）．受信中に`set rx-freq 2.451e9`，`set rx-gain <現在値-10>`，範囲外の値（`rx-gain 100`，`rx-freq 1e6`），`get rx-freq`，`get rx-gain`．終わったら`python3 ../setparam_bench/setparam_bench.py --port 8889 --dev USRP0 --rate 10e6 tx stop`（`--port 8889`が要る） | ピークが+100 kHz±デバイス間の周波数差（2.45 GHzで±数kHz以内を目安．外部参照なし）に見える．`rx-freq`を+1 MHzにするとピークが1 MHz動く（−900 kHz）．`rx-gain`を10 dB下げるとレベルが10±2 dB下がる．範囲外は`COMMAND_REJECTED`で，何も変わらない．`getParam`が設定した値を返す |

| T5 | **あり** | **送信の前に，配線（bladeRF `TX1` → アッテネータ → X300 #2の`RX2`）と30 dB以上のアッテネータをオーナーに確認する．** bladeRF（`cfg_blade_trx_f32.json`，ポート8888）から，CW（+100 kHz，振幅0.5，利得30）をループ送信：`python3 ../setparam_bench/setparam_bench.py --dev BLADE0 --rate 10e6 tx start --tone 100e3 --amp 0.5`．X300（`cfg_x300_rx.json`，ポート8889）で受けてFFT：`python3 ../setparam_bench/setparam_bench.py --port 8889 --dev USRP0 --rate 10e6 rx`．次に`tx stop`して，もう一度`rx`．送信中に`set tx-gain <現在値+10>`と`set tx-freq 2.451e9`（X300の中心周波数は2.45 GHzのまま．トーンの位置が変わる），`get tx-freq`・`get tx-gain` | 送信中：トーンが見え，鏡像・LOの漏れ以外に目立つスプリアスが無い．停止後：トーンが，送信中のトーンより20 dB以上低い（雑音に埋もれる）．LOの漏れは残ってよい（停止はTXを無効にせず利得を下限にするだけ）が，同じオフセット（`tx-freq`の位置）で比べて，停止後の漏れが送信中の漏れより弱い（下限の利得では利得30より約9 dB弱い，という実測がある．弱くならなければ，利得が下がっていないので不合格）．**停止中の利得の手順**（利得30，`set`・`get`は`setparam_bench.py`）：(1) 利得30で送信して停止する → トーンが消え，漏れが送信中より弱い．(2) `get tx-gain` → 30．(3) 停止中に`set tx-gain 40` → 漏れのレベルが(1)の停止後から変わらない．(4) `get tx-gain` → 40．(5) 範囲外の`set tx-gain 100` → `COMMAND_REJECTED`（これだけはエラーログに出てよい）で，`get tx-gain`は40のまま．(6) もう一度開始する → トーンが(1)より約10 dB高い（±2 dB）．(7) 停止する → 漏れが(1)の停止後のレベルに戻る．`tx-gain`+10でレベルが10±2 dB上がる．`tx-freq`+1 MHzでトーンが1 MHz動く（T4と同じ精度）．エラーログが空 |
| T6 | **あり** | **送信の前に，配線（bladeRF `TX1` → アッテネータ → bladeRF `RX1`）と30 dB以上のアッテネータをオーナーに確認する．確認が覆うのは，同じ配線のままの，この手順の中の再開（準備の時間の測定，`sync`の20回，送信の止め直し）のすべてである．配線を変えたら，もう一度確認する．** `cfg_blade_trx_f32.json`（`alignSize` 4096）で，`python3 bladerf_bench.py t6 --times 20`．長さ4096のZadoff-Chu系列をループ送信し，`syncUSRPLoopTXRX`（`SimpleClient.sync()`と同じ手順）を20回，毎回`receive(4096)`して，送った系列との円相関の頂点の位置と強さ（頂点／中央値）を記録する．あわせて，時刻なしの`startTransmitLoop`の準備の時間（`sync_config`+`enable_module`）を，コントローラが処理し終えるまで待って測る．台本は例外やCtrl+Cのときも送信の停止を試みる | 全体を通してエラーログが空（`DEVICE_ERROR`，`TX_TIME_ERROR`，`RX_LATE_COMMAND`を含め，1件もない）．頂点の位置が20回とも同じ（許す幅は±1サンプル．0でなく±1が出たら，送受信のカウンタの半サンプルのずれとして結果に書く）．頂点／中央値が毎回20以上（**仮のしきい値**．ゼロの受信や雑音だけを合格にしないため．実測で見直す）．準備の時間が150 ms未満．合わないときは，`bladerf_get_timestamp`のRXとTXを続けて読んだ差と，受信の刻みの連続を記録して報告する |
| T7 | **あり** | **送信の前に，T6と同じ配線とアッテネータをオーナーに確認する．確認は，この手順の中の再開（underrunのあとの止め直しと，別の波形での開始）を覆う．** `cfg_blade_trx_f32.json`のサーバーをコンテナ名つきで起動（`--name blade-t7`）し，`python3 bladerf_bench.py t7 --container blade-t7`．台本が，波形A（+100 kHz）をループ送信し，`docker pause blade-t7`（コンテナ名で）で0.5秒止めて（libbladeRFの1秒の待ちの上限より短く）`docker unpause`し，**すぐに**送信を止め，停止（古い波形の排出の待ちを含む）が終わるのを待ってから，波形B（+300 kHz）で開始して，bladeRFの自分のRXで受ける．エラーログは試験の前のカーソルから増分で数える（台本の中で読む）．往復時間とバッファを測るには，下の「T7の試験用のビルド」を使う（本体には入れない） | `TX_UNDERFLOW`が1件以上記録される．デバイスのTXのLEDが点く（目視）．再開後，最初に出る信号が新しい波形B（+300 kHz）で，古い波形A（+100 kHz）が先に出ない（underrunのあとの停止は，TXを有効にしたまま，ホストのバッファーとFPGAのTX FIFO（8192サンプル）とFX3のDMAバッファーの分まで待ってから利得を下限にする）．古い波形が先に出たら不合格で，結果に残す．往復時間とバッファ（`T_sw - T_hw`）の数字を結果に書く（設計の「後の案」の材料） |
| T8 | **あり** | **送信の前に，T6と同じ配線とアッテネータをオーナーに確認する．確認は，この手順の中の再開（`rate`を変えたサーバーの再起動を除く）を覆う．`rate`ごとにサーバーを起動し直すときは，配線が同じでも，起動のたびに送信の前に確認する．** `cfg_blade_trx_f32.json`の`rate`を10e6と30.72e6にして，それぞれ`python3 bladerf_bench.py t8 --seconds 600`（送信ループと`receive(1e6)`の繰り返し）．続けて`rate`を40e6と61.44e6にして`--seconds 60`（保証しない範囲の様子見） | 10・30.72 MSPS：開始から停止の完了までのエラーログに`RX_OVERFLOW`・`TX_UNDERFLOW`・`DEVICE_ERROR`などが無い（台本が数える）．40・61.44 MSPS：合否は付けず，記録の件数を結果に書く（上限とバッファーの数字を見直す材料） |
| T9 | **あり** | **送信の前に，配線（bladeRF `TX1` → アッテネータ → X300 #2の`RX2`．T5と同じ．自己ループ（`RX1`）では送信が止まったことを観測できない）と30 dB以上のアッテネータをオーナーに確認する．サーバーを起動し直したあとで送信する前にも，毎回確認する．** (a) T5の配線で，bladeRFのサーバーをコンテナ名`blade-t9`で起動し，T5の手順で送信を始め，送信中に`docker stop blade-t9`（**コンテナ名で**）．X300（`cfg_x300_rx.json`）で見て，送信が止まったことを確かめる．(b) もう一度起動して送信を始め，送信中に`ezsdr`本体のPIDを`docker top blade-t9`で確かめて（`--init`で起動すると`docker inspect -f {{.State.Pid}}`は`init`のPIDになるので使わない．`docker top`の`ezsdr`の行のPIDを，ホスト側のPIDとして読む）`kill -9 <PID>`（**PIDで**）．X300で，送信が出続けているかを見る．そのあと同じ設定で起動し直して（確認のあとで），送信と受信をする | (a) サーバーが終了し（SIGTERMでの正常終了），X300で見て送信が止まっている．(b) 起動し直したサーバーがデバイスを開けて，送信・受信ができる（前のプロセスの状態が残っていても壊れない）．起動し直す前に送信が出続けていたかどうかを結果に書く（出ていたら既知の制限として`docs/v3/bladerf.md`に書く） |

### T7の試験用のビルド（本体には入れない）

往復時間とバッファを測るには，`cpp/bladerf/bladerf.cpp`の`burstTransmitImplUnsafe`の最後にある underrun の検査を，次のように一時的に変えてビルドします（測ったら外す．コミットしない）．

```diff
-        uint64_t hw = 0;
-        if(tryTick(d, BLADERF_TX, hw) && s.underrun.check(hw, s.swTick))
+        uint64_t hw = 0;
+        const auto q0 = std::chrono::steady_clock::now();
+        const bool got = tryTick(d, BLADERF_TX, hw);
+        const auto q1 = std::chrono::steady_clock::now();
+        if(got) std::cout << "[t7] rtt_us=" << std::chrono::duration_cast<std::chrono::microseconds>(q1 - q0).count()
+                          << " backlog_samples=" << static_cast<int64_t>(s.swTick - hw) << std::endl;
+        if(got && s.underrun.check(hw, s.swTick))
```

出力の`[t7]`の行（0.1秒に1行）から，100行分を結果に残します．

- T4で使う`setparam_bench.py`の引数の書き方は，`python3 ../setparam_bench/setparam_bench.py --help`で確かめます．
- T4のX300は，送信を止めてから（`python3 ../setparam_bench/setparam_bench.py --port 8889 --dev USRP0 --rate 10e6 tx stop`）サーバーを止めます．止まったかは，bladeRFの`rx`で確かめます（ピークが消える）．
- 結果が合わなかったときは，サーバーのログ（標準出力）と`bladeRF-cli -e version -e info`の出力を，結果と一緒に残します．
