# bladeRF 2.0 micro（`"type": "BladeRF"`）

対象は，bladeRF 2.0 micro（xA4で作っています．xA5・xA9は同じ経路ですが，確かめていません）です．初代bladeRF（x40・x115）は，装置を開いたときに断ります．
libbladeRFは2.6.0（タグ2025.10）を使います．

**今の版でできること：受信（`<名前>:RX:0`）と，`setParam`・`getParam`です．送信（`<名前>:TX:0`）は実装中で，書くと起動時に断ります．** 設定の`"tx-freq"`などは今から書けます（装置にも設定しますが，送信側は有効にしません）．実機での確かめは，`client/examples/bladerf_bench/README.md`の手順です．

## 設定

設定例：`config_examples/bladerf2_micro_trx.json`

| キー | 型 | 必須 | 意味 |
|---|---|---|---|
| `type` | 文字列 | 必須 | `"BladeRF"` |
| `serial` | 文字列 | 省ける | シリアル番号（先頭からの一部でもよい）．省くと，つながっている一台を使います．**省いて二台以上つながっているとき，および前方一致で二台以上に当たるときは，開かずに断ります**（意図しない装置を使わないため．見つかったシリアルを並べます） |
| `rate` | 数値 | 必須 | サンプルレート[Hz]．送受信で共通．520834〜61440000の整数 |
| `tx-freq` | 数値 | 送信を使うなら必須 | 送信の中心周波数[Hz]．47 MHz〜6 GHz |
| `tx-gain` | 数値 | `tx-freq`があれば必須 | 送信の利得[dB]．整数．範囲は装置に聞きます（−23〜66．60でおよそ0 dBm） |
| `tx-bw` | 数値 | 省ける | 送信の帯域幅[Hz]．200 kHz〜56 MHz．省くと`rate`（56 MHzを超えるなら56 MHz） |
| `rx-freq` | 数値 | 受信を使うなら必須 | 受信の中心周波数[Hz]．70 MHz〜6 GHz |
| `rx-gain` | 数値 | `rx-freq`があれば必須 | 受信の利得[dB]．整数．範囲は周波数で変わります（下限は−16〜1.3 GHz，−15〜4 GHz，−12〜6 GHz，上限は60）．**受信の利得は必ず手動です**（AGCのまま測らないよう，省けません） |
| `rx-bw` | 数値 | 省ける | 受信の帯域幅[Hz]．`tx-bw`と同じ |
| `srvfmt` | 文字列 | 省ける | サーバ側の型．`"ComplexFloat32"`（既定）か`"ComplexInt16"`．コントローラの型（`CyclicRX:ComplexInt16`など）と同じにします |

* `"mode"`はありません．`tx-freq`と`rx-freq`の少なくとも一方が必要で，書いたほうの向きを使えます．
* ストリーマーは`<名前>:TX:0`と`<名前>:RX:0`の二つだけです（番号は0だけ）．**同じストリーマーを二つ以上のコントローラ（または同じコントローラの二か所）が参照する設定は，起動時に断ります．**`rx-freq`の無い装置の`RX:0`，`tx-freq`の無い装置の`TX:0`は断ります．
* `ComplexFloat32`は，±1.0が装置の12 bitの±2047です（受信は2048で割ります）．`ComplexInt16`は満尺32767（Pythonクライアントの`complex_int16`と同じ）で，装置の12 bitへ4 bitずらします（受信は4 bit左へ）．8 bit（`ComplexInt8`）と`ComplexFloat64`は断ります．
* 範囲外の値と，レートが頼んだ値にならないときは，装置を開いたあとに断ります（`[EzSDR] Invalid config: devices.BLADE0.rate: ...`，終了コード1）．
* 受信側は，装置を開いている間ずっと有効にします（時刻のカウンタを止めないため）．`rx-freq`が無い設定でも，内部で有効にして，データは捨てます．送受信の合計の転送が増えるので，**40 MSPSを超えるレートは保証しません**（起動時に警告を出します）．

## 装置を開く前に

* **FPGAの画像（`hostedxA4.rbf`）はイメージに入っていません．** 次のどちらかで与えます．FPGAが読み込まれていなければ，起動時に`devices.<名前>: the FPGA is not loaded. ...`で断ります．
  1. ホストに置いた画像をマウントします：`docker run -v /path/to/fpga:/fpga:ro -e BLADERF_SEARCH_DIR=/fpga ...`．`HOME`が空でユーザーが`/etc/passwd`に無いと，ライブラリが画像や設定ファイル（`bladeRF.conf`）を探す途中で落ちる（上流が`getpwuid`のNULLを参照する）ので，`BLADERF_SEARCH_DIR`を使う形だけを案内します．**コンテナを`--user`で動かすときは，空でない`HOME`も与えてください**（例：`-e HOME=/tmp`）．
  2. 装置のフラッシュに書いておきます（ホストで一度`bladeRF-cli -L hostedxA4.rbf`）．コンテナには何も要りません．
* 画像は，装置のファームウェアの版と組になります．ファームウェアv2.5.0以降はFPGA v0.16.0，v2.4.0以前はFPGA v0.15.xです．合わない組は，libbladeRFが開くときに断ります（`devices.<名前>: cannot open bladeRF: ...`）．ファームウェアとFPGAの書き換えはサーバからは行いません（ホストで`bladeRF-cli`を使います）．
* コンテナにUSBを渡します：`--device /dev/bus/usb`（だめなら`-v /dev/bus/usb:/dev/bus/usb --privileged`）．udevの規則はホスト側の設定です．USB 3.0（SuperSpeed）でつなぎます．USB 2.0では警告を出します．
* 起動すると，標準出力に素性を1行出します：`[bladerf] BLADE0: serial ..., board bladerf2, FPGA xA4 v0.16.0 (loaded from host), firmware v2.6.0, libbladeRF 2.6.0, USB 3`．

## 時刻の意味

* 装置の時刻は，FPGAのサンプルのカウンタ（レートで進む）を，ある原点から数えた秒です．`onTime(t)`は「原点から`t`秒」で，刻みは1サンプルです．
* **原点は，起動した後，または`set_time_unknown_pps_to_zero`を受けた後に，その装置へ最初に届いた時刻つきの開始の命令の時点です．** それ以降の命令は同じ原点で数えます．時刻なしの開始は原点を動かしません．`wait_set_time_unknown_pps`は何もせず，すぐ返ります．
* PPS，UTC，複数の装置の間（bladeRFどうし，bladeRFとUSRP）の時刻は合いません．USRPはPPSの縁を0にしますが，bladeRFは最初の時刻つきの命令が届いた時点を0にします．
* 受信の開始時刻がすでに過ぎていたら，`MultiUSRP`と同じ流れ（`docs/v3/usrp.md`）で，`t0 + k×alignSize`の時刻に始め直し，`RX_LATE_COMMAND`を記録します．刻みのレートは`rate`です．
* 時刻なしの受信は，今から10 ms先のサンプルから始めます（溜まっている古いサンプルは捨てます）．

## `setParam`・`getParam`

キーは`tx-freq`，`rx-freq`，`tx-gain`，`rx-gain`（「実行中に周波数と利得を変える」）．範囲は装置に聞き，範囲外はlibbladeRFを呼ぶ前に断ります（libbladeRFは利得を黙って範囲に丸めるため）．利得は整数だけです（`'value' must be a whole number`）．受信の利得の範囲は周波数の帯で変わるので，`rx-freq`を帯をまたいで変えると，`getParam rx-gain`の読み値が変わることがあります（利得は設定し直しません）．送信の命令は，`tx-freq`を書いた設定でだけ受けます．

## 記録（エラーの通知）

`docs/v3.md`の記録の表のとおりです．`BladeRF`が記録するのは，`COMMAND_REJECTED`（`setParam`・`getParam`の断り），`DEVICE_ERROR`（`setParam`・`getParam`でlibbladeRFが失敗），`RX_OVERFLOW`（`samples dropped (timestamp discontinuity)`），`RX_ERROR`（`bladerf_sync_rx failed: ...`），`RX_LATE_COMMAND`です．`query`は`COMMAND_REJECTED`（`query is not supported by this device`）です．

## 制限（今の版）

送信が無い，X2（2チャネル）が無い，8 bit形式が無い，外部10 MHz参照が無い，AGCが無い，利得の段ごとの設定・バイアスティー・ループバックが無い，レートの実行中の変更が無い，FPGAとファームウェアの書き込みが無い，バッファーの大きさの設定が無い（レートから決めます）．
