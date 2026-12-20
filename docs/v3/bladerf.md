# bladeRF 2.0 micro（`"type": "BladeRF"`）

対象は，bladeRF 2.0 micro（xA4で作っています．xA5・xA9は同じ経路ですが，確かめていません）です．初代bladeRF（x40・x115）は，デバイスを開いたときに断ります．
libbladeRFは2.6.0（タグ2025.10）を使います．

**できること：受信（`<名前>:RX:0`），ループ送信（`<名前>:TX:0`），`setParam`・`getParam`です．** 実機での確かめは，`client/examples/bladerf_bench/README.md`の手順です．**実機では，まだ何も確かめていません．**

## 設定

設定例：`config_examples/bladerf2_micro_trx.json`

| キー | 型 | 必須 | 意味 |
|---|---|---|---|
| `type` | 文字列 | 必須 | `"BladeRF"` |
| `serial` | 文字列 | 省ける | シリアル番号（先頭からの一部でもよい）．省くと，つながっている一台を使います．**省いて二台以上つながっているとき，および前方一致で二台以上に当たるときは，開かずに断ります**（意図しないデバイスを使わないため．見つかったシリアルを並べます） |
| `rate` | 数値 | 必須 | サンプルレート[Hz]．送受信で共通．520834〜61440000の整数 |
| `tx-freq` | 数値 | 送信を使うなら必須 | 送信の中心周波数[Hz]．47 MHz〜6 GHz |
| `tx-gain` | 数値 | `tx-freq`があれば必須 | 送信の利得[dB]．整数．範囲はデバイスに聞きます（−23〜66．60でおよそ0 dBm） |
| `tx-bw` | 数値 | 省ける | 送信の帯域幅[Hz]．200 kHz〜56 MHz．省くと`rate`（56 MHzを超えるなら56 MHz） |
| `rx-freq` | 数値 | 受信を使うなら必須 | 受信の中心周波数[Hz]．70 MHz〜6 GHz |
| `rx-gain` | 数値 | `rx-freq`があれば必須 | 受信の利得[dB]．整数．範囲は周波数で変わります（下限は−16〜1.3 GHz，−15〜4 GHz，−12〜6 GHz，上限は60）．**受信の利得は必ず手動です**（AGCのまま測らないよう，省けません） |
| `rx-bw` | 数値 | 省ける | 受信の帯域幅[Hz]．`tx-bw`と同じ |
| `srvfmt` | 文字列 | 省ける | サーバー側の型．`"ComplexFloat32"`（既定）か`"ComplexInt16"`．コントローラの型（`CyclicRX:ComplexInt16`など）と同じにします |

* `"mode"`はありません．`tx-freq`と`rx-freq`の少なくとも一方が必要で，書いたほうの向きを使えます．
* ストリーマーは`<名前>:TX:0`と`<名前>:RX:0`の二つだけです（番号は0だけ）．**同じストリーマーを二つ以上のコントローラ（または同じコントローラの二か所）が参照する設定は，起動時に断ります．**`rx-freq`の無いデバイスの`RX:0`，`tx-freq`の無いデバイスの`TX:0`は断ります．
* `ComplexFloat32`は，±1.0がデバイスの12 bitの±2047です（受信は2048で割ります）．`ComplexInt16`は満尺32767（Pythonクライアントの`complex_int16`と同じ）で，デバイスの12 bitへ4 bitずらします（受信は4 bit左へ）．8 bit（`ComplexInt8`）と`ComplexFloat64`は断ります．
* 範囲外の値と，レートが頼んだ値にならないときは，デバイスを開いたあとに断ります（`[EzSDR] Invalid config: devices.BLADE0.rate: ...`，終了コード1）．
* 受信側は，デバイスを開いている間ずっと有効にします（時刻のカウンタを止めないため）．`rx-freq`が無い設定でも，内部で有効にして，データは捨てます．送信側は，送信の開始から停止までだけ有効にします．送受信の合計の転送が増えるので，**40 MSPSを超えるレートは保証しません**（起動時に警告を出します）．
* 送信（`CyclicTX`）は`startTransmitLoop`・`stopTransmitLoop`・`setTransmitSignal`・`transmit`で，`MultiUSRP`と同じ命令です．信号の差し替えは次の呼び出しから先頭に戻ります（`MultiUSRP`と同じ）．型は`srvfmt`の値で，送受信の両方に効きます．送信の合図（開始から停止まで）のあいだ，受信は止まりません．

## デバイスを開く前に

* **FPGAの画像（`hostedxA4.rbf`）はイメージに入っていません．** 次のどちらかで与えます．FPGAが読み込まれていなければ，起動時に`devices.<名前>: the FPGA is not loaded. ...`で断ります．
  1. ホストに置いた画像をマウントします：`docker run -v /path/to/fpga:/fpga:ro -e BLADERF_SEARCH_DIR=/fpga ...`．`HOME`が空でユーザーが`/etc/passwd`に無いと，ライブラリが画像や設定ファイル（`bladeRF.conf`）を探す途中で落ちる（上流が`getpwuid`のNULLを参照する）ので，`BLADERF_SEARCH_DIR`を使う形だけを案内します．**コンテナを`--user`で動かすときは，空でない`HOME`も与えてください**（例：`-e HOME=/tmp`）．
  2. デバイスのフラッシュに書いておきます（ホストで一度`bladeRF-cli -L hostedxA4.rbf`）．画像はコンテナに要りませんが，`bladeRF.conf`の探索は開くたびに走るので，`HOME`が空でユーザーが`/etc/passwd`に無いと，こちらでも落ちることがあります（1と同じ理由）．`--user`で動かすときは，空でない`HOME`を与えてください（例：`-e HOME=/tmp`）．
* 画像は，デバイスのファームウェアの版と組になります．ファームウェアv2.5.0以降はFPGA v0.16.0，v2.4.0以前はFPGA v0.15.xです．合わない組は，libbladeRFが開くときに断ります（`devices.<名前>: cannot open bladeRF: ...`）．ファームウェアとFPGAの書き換えはサーバーからは行いません（ホストで`bladeRF-cli`を使います）．
* コンテナにUSBを渡します：`--device /dev/bus/usb`（だめなら`-v /dev/bus/usb:/dev/bus/usb --privileged`）．udevの規則はホスト側の設定です．USB 3.0（SuperSpeed）でつなぎます．USB 2.0では警告を出します．
* 起動すると，標準出力に素性を1行出します：`[bladerf] BLADE0: serial ..., board bladerf2, FPGA xA4 v0.16.0 (loaded from host), firmware v2.6.0, libbladeRF 2.6.0, USB 3`．

## 時刻の意味

* デバイスの時刻は，FPGAのサンプルのカウンタ（レートで進む）を，ある原点から数えた秒です．`onTime(t)`は「原点から`t`秒」で，刻みは1サンプルです．
* **原点は，起動した後，または`set_time_unknown_pps_to_zero`を受けた後に，そのデバイスへ最初に届いた時刻つきの開始の命令の時点です．** それ以降の命令は同じ原点で数えます．時刻なしの開始は原点を動かしません．`wait_set_time_unknown_pps`は何もせず，すぐ返ります．
* PPS，UTC，複数のデバイスの間（bladeRFどうし，bladeRFとUSRP）の時刻は合いません．USRPはPPSの縁を0にしますが，bladeRFは最初の時刻つきの命令が届いた時点を0にします．
* 受信の開始時刻がすでに過ぎていたら，`MultiUSRP`と同じ流れ（`docs/v3/usrp.md`）で，`t0 + k×alignSize`の時刻に始め直し，`RX_LATE_COMMAND`を記録します．刻みのレートは`rate`です．
* 時刻なしの受信は，今から10 ms先のサンプルから始めます（溜まっている古いサンプルは捨てます）．
* 送信の`onTime(t)`も同じ原点で数えます．`SimpleClient.sync()`と`syncUSRPLoopTXRX()`は，クライアントを変えずに使えますが，揃うのは**同じbladeRFの送信と受信だけ**です（時刻はデバイスごとで，複数のデバイスの間では合いません）．同じデバイスの送信と受信を同じ`t`で始めると，同じサンプルの刻みで始まります（実機で確かめます）．
* 送信の準備（`sync_config`と有効化．周波数の校正を含む）に時間がかかっても，**原点は命令を処理し始めた時点**で決めます．準備のあと，開始時刻が「今 + 5 ms」より前になっていたら，下の遅れとして扱います．
* 送信の開始時刻がすでに過ぎていたら（または5 ms以内に迫っていたら），`TX_TIME_ERROR`（`timed start is in the past; started immediately`）を記録して，**すぐ（今から50 ms先に）始めます．** 信号は先頭から送りますが，時刻は揃いません（`MultiUSRP`は遅れた間のサンプルを捨てて続けますが，`BladeRF`は捨てません）．時刻なしの送信も，今から50 ms先に始めます．前の送信の終わりの直後は，libbladeRFの内部の時刻（前の送信の終わり + バッファー1つ分）より前を指定しても同じく遅れ扱いになります（上流が過去の時刻を断るため）．
* 送信の開始の手間（`bladerf_sync_config`と送信側の有効化．周波数の校正を含む）の時間は，実機で測ります．これが`sync()`の待ち（0.2秒の`onTime`）より長いと，`TX_TIME_ERROR`になります．

## `setParam`・`getParam`

キーは`tx-freq`，`rx-freq`，`tx-gain`，`rx-gain`（「実行中に周波数と利得を変える」）．範囲はデバイスに聞き，範囲外はlibbladeRFを呼ぶ前に断ります（libbladeRFは利得を黙って範囲に丸めるため）．利得は整数だけです（`'value' must be a whole number`）．受信の利得の範囲は周波数の帯で変わるので，`rx-freq`を帯をまたいで変えると，`getParam rx-gain`の読み値が変わることがあります（利得は設定し直しません）．送信の命令は，`tx-freq`を書いた設定でだけ受けます．

## 記録（エラーの通知）

`docs/v3.md`の記録の表のとおりです．`BladeRF`が記録するのは，`COMMAND_REJECTED`（`setParam`・`getParam`の断り），`DEVICE_ERROR`（`setParam`・`getParam`でlibbladeRFが失敗，送信の開始・停止の`bladerf_sync_config`・`bladerf_enable_module`の失敗），`RX_OVERFLOW`（`samples dropped (timestamp discontinuity)`），`RX_ERROR`（`bladerf_sync_rx failed: ...`），`RX_LATE_COMMAND`，`TX_TIME_ERROR`（上記），`TX_UNDERFLOW`（`host fell behind the device; the signal slipped in time`），`TX_SEND_FAILED`（`bladerf_sync_tx failed: ...`．その呼び出しは0サンプルを返します．どの送信の失敗でも，停止して開始し直すまで送りません）です．`query`は`COMMAND_REJECTED`（`query is not supported by this device`）です．

### 送信のunderrunの検出と限界

libbladeRFもFPGAも，送信のunderrunを知らせません（FPGAは検出してLEDを点けるだけです）．そのため，`BladeRF`は，ホストの側で，デバイスの時刻（`bladerf_get_timestamp`）と，ホストが書いたサンプルの位置を0.1秒に一度比べ，デバイスの時刻が書いた位置に達していたら`TX_UNDERFLOW`を1件記録します．**検出できるのは，ホストの遅れが，手元とデバイスに溜まっている分（バッファー32個分．レートで変わり，およそ34〜250 ms分．10 MSPSで約210 ms）を使い切ったときだけです．** 溜まりの中に収まった短い遅れと，検査の合間に起きて溜まりが戻った小さな抜けは記録されません（デバイスのTXのLEDは小さな抜けでも点きます）．underrunが起きると，それ以降の信号は，時刻が後ろへずれたまま続きます（ゼロは挟まりますが，信号は飛びません）．実機での確かめは`client/examples/bladerf_bench/README.md`のT7です．

**送信の失敗と復帰．** `bladerf_sync_tx`が失敗した（タイムアウトなど）あと，`BladeRF`はそのバーストを再送せず（libbladeRFは部分成功を知らせず，再送すると波形が重複するため），`TX_SEND_FAILED`を記録して0サンプルを返し続けます．**`stopTransmitLoop`のあと`startTransmitLoop`をやり直すと復帰します．** 失敗した呼び出しが進めえた最大の時刻は，次の開始の下限に反映します．

**underrunのあとの停止．** underrunを検出した送信，または失敗した送信の停止は，FPGAのTX FIFO（8192サンプル．`bladerf_p.vhd`の`TX_FIFO_LENGTH`）とFX3のDMAバッファー（22528サンプル．`rf.c`。保守的な値）に古い波形が残りうる（過去の時刻のメッセージは，次の開始の予約より先に出ると，ソースから読んだ．実機では未確認）ので，TXを有効にしたまま，ホストのバッファー全体とこのFIFOの分の時間が過ぎるまで待ってから無効にします（停止が，最大でバッファー全体の時間の2倍 + 約0.4秒遅れます．10 MSPSで約0.8秒）．上限で確かめられなければ`DEVICE_ERROR`（`transmit stop: could not confirm ...`）を記録します．**検出できなかった小さなunderrunで残った波形は，この待ちの対象外です**（既知の制限）．

## 制限（今の版）

X2（2チャネル）が無い，8 bit形式が無い，外部10 MHz参照が無い，AGCが無い，利得の段ごとの設定・バイアスティー・ループバックが無い，レートの実行中の変更が無い，FPGAとファームウェアの書き込みが無い，バッファーの大きさの設定が無い（レートから決めます）．
