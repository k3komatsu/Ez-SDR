# bladeRF 2.0 micro の実機試験（#37．段階 B1：受信と`setParam`）

`"type": "BladeRF"`（`docs/v3/bladerf.md`）を，手元のbladeRF 2.0 micro xA4で確かめる手順です．この段階の試験は T0〜T4（受信まで）です．送信の試験（T5〜T9）は，送信を実装する段階（B2）で足します．**実機では何も確かめていません**（ハードウェアなしで確かめたのは，`dub test`と，装置なしの起動の失敗の文面だけです）．

## 決まり

- 試験は，オーナーの了承を得て，usrp-lnx03で行います．
- **X300から送信する手順（T4）の前には，毎回，配線と30 dB以上のアッテネータをオーナーに確認します．** 確認が取れるまで，送信するコマンドを実行しません．確かめる内容は，(1) X300の`TX/RX`端子がアンテナではなくケーブルにつながっていること，(2) 間に30 dB以上のアッテネータが入っていること，(3) 受け側（bladeRFの`RX1`，J1）の端子．X300の利得は低い値（`cfg_x300_tx.json`は0）から始めます．
- bladeRFは，この段階では**送信しません**（設定に`tx-freq`を書かない）．アンテナ端子（`RX1`）には，何もつながないか50 Ωで終端します（T4は，アッテネータ経由でX300をつなぎます）．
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

- 設定ファイル：`cfg_blade_rx_f32.json`，`cfg_blade_rx_i16.json`（`"serial"`を T0 で読んだ値に書き換える），`cfg_x300_tx.json`（T4の送り手．`"args"`を合わせる）．
- PC側のPythonには`numpy`などが要ります（`client/ezsdr.py`が読み込みます）．

## 試験

| # | 送信 | 手順 | 合否の基準 |
|---|---|---|---|
| T0 | なし | **装置を開いて版とFPGAを読むだけ．** ビルダー段のイメージで，`docker run --rm -it --name blade-t0 --device /dev/bus/usb ezsdr-blade-builder:uhd4.10 bash`．**`/work`（イメージにコピーしたリポジトリ）ではなく，FPGAの画像（`*.rbf`）を置いていないディレクトリ（例：`cd /tmp`）で実行する**（ライブラリはカレントディレクトリなどから`hostedxA4.rbf`を見つけると，版を表示する前に自動でロードする．`BLADERF_SEARCH_DIR`も付けない）．中で`bladeRF-cli -p`，続けて`bladeRF-cli -e version -e info`．FPGAが未設定と出たら，ここで止めて結果をオーナーに報告する（画像は読み込まない） | シリアル，ファームウェアの版，FPGAが設定済みか，FPGAの版と出どころ，USBの速度（SuperSpeed）が読める．この結果で，使うFPGAの画像の版（ファームウェアv2.5.0以降はFPGA v0.16.0，v2.4.0以前はv0.15.x）と与え方（`BLADERF_SEARCH_DIR`のマウントか，フラッシュ）を決める．ファームウェアと合う画像が無い，またはUSB 2.0でつながっているなら，先へ進まずオーナーに報告する．**ファームウェアとFPGAの書き換えは，オーナーがホストで行う** |
| T0b | なし | T0で決めた画像を`BLADERF_SEARCH_DIR`で与え（`-v <画像のディレクトリ>:/fpga:ro -e BLADERF_SEARCH_DIR=/fpga`），もう一度`bladeRF-cli -e version -e info` | FPGAが設定済みになり，版が画像の版と一致する．ライブラリが版の組の警告・エラーを出さない |
| T1 | なし | 受信だけの設定（`cfg_blade_rx_f32.json`）でサーバを起動する：`docker run -i --rm --init --net=host --name blade-t1 --device /dev/bus/usb -v <画像のディレクトリ>:/fpga:ro -e BLADERF_SEARCH_DIR=/fpga ezsdr-blade:uhd4.10 < cfg_blade_rx_f32.json 2>&1 \| tee t1.log`．続けて，誤った設定を一つずつ：`serial`違い，`rate`が範囲外（100000），`rx-gain`が範囲外（100），`rx-gain`なし，`BLADERF_SEARCH_DIR`なしでFPGA未設定（電源を入れ直した直後で，フラッシュに書いていない場合だけ） | 正しい設定：素性の1行（`[bladerf] BLADE0: serial ..., board bladerf2, FPGA ...`）がT0と一致し，エラーなく待ち受ける．誤った設定：それぞれ`docs/v3/bladerf.md`の文面（`[EzSDR] Invalid config: devices.BLADE0...`）が標準エラーに出て，終了コード1．装置は開いたままにならない（直後に正しい設定で起動できる） |
| T2 | なし | T1のサーバに対し，アンテナ端子を50 Ωで終端（または開放）し，10 MSPSで`python3 bladerf_bench.py t2`（1e6サンプルを10回）．`cfg_blade_rx_f32.json`（`ComplexFloat32`）と`cfg_blade_rx_i16.json`（`ComplexInt16`）の両方で | 毎回，頼んだ数が返る．記録簿が空．値が雑音（全ゼロでも飽和でもない）．`ComplexInt16`の値が16の倍数（下位4 bitが0） |
| T3 | なし | `cfg_blade_rx_f32.json`で`python3 bladerf_bench.py t3`．未来の時刻（`onTime(0.5)`）で開始して受信 → 止める → 原点を決めたあとで過去の時刻で開始して受信（(a)`onTime(0.0)`．(b)止めて0.2秒待ってから`onTime(0.6)`）．`alignSize`は4096．台本が最初に受信を止めて原点を戻す（サーバは起動直後から受信中で，止めないと最初の開始の命令は何もしない） | 未来の時刻：開始の命令の約0.5秒後に先頭のサンプルが来て（台本が経過時間を測る），記録なし．過去の時刻((a)(b)とも)：`RX_LATE_COMMAND`が1件で，受信は続き，開始の命令から先頭のサンプルまで0.1秒以上かかる（古いサンプルが即座に返っていない）．照合は記録の有無と経過時間で行う．`[rx_grid]`の行は予約値なので，合否に使わない．(a)は上流の`TIME_PAST`でもlateになるので，過去側の処理の確認になるのは(b)．(b)の目標がまだ読まれていないバッファーに残っているかは推測（10 MSPSで1バッファー約6.5 msが32個，止めた位置から約210 ms分）で，実機で確かめていない．(b)がFAILで，`RX_LATE_COMMAND`が0件かつ経過時間が短いなら古いサンプルが返った（過去の時刻の判定の不具合）．`RX_LATE_COMMAND`は1件で経過時間だけ短い，または件数が合わないときは，バッファーの状況の前提が外れた可能性があるので，待ち時間（0.2秒）と時刻（0.6）を変えて調べる |
| T4 | **あり（X300から）** | **送信の前に，配線と30 dB以上のアッテネータをオーナーに確認する．** X300 #2（`cfg_x300_tx.json`，ポート8889）から，中心（2.45 GHz）+100 kHzのCWを低い利得で送り，アッテネータ経由でbladeRFの`RX1`に入れる：`python3 ../setparam_bench/setparam_bench.py --port 8889 --dev USRP0 --rate 10e6 tx start --tone 100e3`（確認）．bladeRFのサーバ（ポート8888）で`python3 ../setparam_bench/setparam_bench.py --dev BLADE0 --rate 10e6 rx`（受信のスペクトルのピークと電力）．受信中に`set rx-freq 2.451e9`，`set rx-gain <現在値-10>`，範囲外の値（`rx-gain 100`，`rx-freq 1e6`），`get rx-freq`，`get rx-gain`．終わったら`python3 ../setparam_bench/setparam_bench.py --port 8889 --dev USRP0 --rate 10e6 tx stop`（`--port 8889`が要る） | ピークが+100 kHz±装置間の周波数差（2.45 GHzで±数kHz以内を目安．外部参照なし）に見える．`rx-freq`を+1 MHzにするとピークが1 MHz動く（−900 kHz）．`rx-gain`を10 dB下げるとレベルが10±2 dB下がる．範囲外は`COMMAND_REJECTED`で，何も変わらない．`getParam`が設定した値を返す |

- T4で使う`setparam_bench.py`の引数の書き方は，`python3 ../setparam_bench/setparam_bench.py --help`で確かめます．
- T4のX300は，送信を止めてから（`python3 ../setparam_bench/setparam_bench.py --port 8889 --dev USRP0 --rate 10e6 tx stop`）サーバを止めます．止まったかは，bladeRFの`rx`で確かめます（ピークが消える）．
- 結果が合わなかったときは，サーバのログ（標準出力）と`bladeRF-cli -e version -e info`の出力を，結果と一緒に残します．
