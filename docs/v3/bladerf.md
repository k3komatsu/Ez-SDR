# bladeRF 2.0 micro（`"type": "BladeRF"`）

対象はbladeRF 2.0 microです（xA4で実装しています．xA5・xA9も同じ経路ですが，確認していません）．初代bladeRF（x40・x115）は，デバイスを開いたときにエラーになります．
libbladeRFは2.6.0（タグ2025.10）を使います．

**対応機能：受信（`<名前>:RX:0`），ループ送信（`<名前>:TX:0`），`setParam`・`getParam`です．** 実機での確認手順は`client/examples/bladerf_bench/README.md`にあります．**実機では，まだ何も確認していません．**

## 設定

設定例：`config_examples/bladerf2_micro_trx.json`

| キー | 型 | 必須 | 意味 |
|---|---|---|---|
| `type` | 文字列 | 必須 | `"BladeRF"` |
| `serial` | 文字列 | 省略可 | シリアル番号（先頭からの一部でも指定可）．省略すると，接続されている1台を使用します．**省略時に2台以上接続されている場合，および前方一致で2台以上該当する場合は，開かずにエラーになります**（意図しないデバイスの使用を防ぐため．見つかったシリアルを列挙します） |
| `rate` | 数値 | 必須 | サンプルレート[Hz]．送受信で共通．520834〜61440000の整数 |
| `tx-freq` | 数値 | 送信を使う場合は必須 | 送信の中心周波数[Hz]．47 MHz〜6 GHz |
| `tx-gain` | 数値 | `tx-freq`指定時は必須 | 送信の利得[dB]．整数．範囲はデバイスから取得します（−23〜66．60でおよそ0 dBm） |
| `tx-bw` | 数値 | 省略可 | 送信の帯域幅[Hz]．200 kHz〜56 MHz．省略時は`rate`（56 MHzを超える場合は56 MHz） |
| `rx-freq` | 数値 | 受信を使う場合は必須 | 受信の中心周波数[Hz]．70 MHz〜6 GHz |
| `rx-gain` | 数値 | `rx-freq`指定時は必須 | 受信の利得[dB]．整数．範囲は周波数によって変わります（下限は−16〜1.3 GHz，−15〜4 GHz，−12〜6 GHz，上限は60）．**受信の利得は必ず手動設定です**（AGCのまま測定しないよう，省略できません） |
| `rx-bw` | 数値 | 省略可 | 受信の帯域幅[Hz]．`tx-bw`と同じ |
| `srvfmt` | 文字列 | 省略可 | サーバー側の型．`"ComplexFloat32"`（デフォルト）または`"ComplexInt16"`．コントローラの型（`CyclicRX:ComplexInt16`など）と合わせます |

* `"mode"`はありません．`tx-freq`と`rx-freq`の少なくとも一方が必要で，指定した方向を使用できます．
* ストリーマーは`<名前>:TX:0`と`<名前>:RX:0`の2つのみです（番号は0のみ）．**同じストリーマーを2つ以上のコントローラ（または同じコントローラの二か所）が参照する設定は，起動時にエラーになります．**`rx-freq`が無いデバイスの`RX:0`，および`tx-freq`が無いデバイスの`TX:0`はエラーになります．
* `ComplexFloat32`は，±1.0がデバイスの12 bitの±2047に対応します（受信時は2048で割ります）．`ComplexInt16`はフルスケール32767（Pythonクライアントの`complex_int16`と同じ）で，デバイスの12 bitへ4 bitシフトします（受信時は4 bit左シフト）．8 bit（`ComplexInt8`）と`ComplexFloat64`はエラーになります．
* 範囲外の値と，レートが指定した値にならない場合は，デバイスを開いたあとにエラーになります（`[EzSDR] Invalid config: devices.BLADE0.rate: ...`，終了コード1）．
* 受信側は，デバイスを開いている間ずっと有効のままにします（時刻カウンタを止めないため）．`rx-freq`が無い設定でも，内部で有効にしてデータを破棄します．送信側は，最初の送信の開始で有効にし，サーバーが終了するまで無効にしません（送信側を一度無効にすると，デバイスを開き直すまで送信できなくなるためです．実測）．**このため，最初の送信のあとは，サーバーが終了するまで，`tx-freq`の位置の弱いキャリア（LOの漏れ）がTXの端子から出続けます．** `stopTransmitLoop`は，信号を止めて送信の利得を下限にするだけです．送受信の合計転送量が増えるため，**40 MSPSを超えるレートは保証しません**（起動時に警告を出します）．
* 送信（`CyclicTX`）には`startTransmitLoop`・`stopTransmitLoop`・`setTransmitSignal`・`transmit`を使い，`MultiUSRP`と同じ命令です．信号を差し替えると次の呼び出しから先頭に戻ります（`MultiUSRP`と同じ）．型は`srvfmt`の値で，送受信の両方に適用されます．送信中（開始から停止まで）も，受信は止まりません．

## デバイスを開く前に

* **FPGAイメージ（`hostedxA4.rbf`）はコンテナイメージに含まれていません．** 次のどちらかの方法で用意します．FPGAが読み込まれていない場合，起動時に`devices.<名前>: the FPGA is not loaded. ...`でエラーになります．
  1. ホストに置いたFPGAイメージをマウントします：`docker run -v /path/to/fpga:/fpga:ro -e BLADERF_SEARCH_DIR=/fpga ...`．`HOME`が空でユーザーが`/etc/passwd`に無い場合，ライブラリがFPGAイメージや設定ファイル（`bladeRF.conf`）を探索する途中でクラッシュする（上流が`getpwuid`のNULLを参照する）ため，`BLADERF_SEARCH_DIR`を使う方法のみ案内します．**コンテナを`--user`で実行するときは，空でない`HOME`も指定してください**（例：`-e HOME=/tmp`）．
  2. デバイスのフラッシュに書き込んでおきます（ホストで一度`bladeRF-cli -L hostedxA4.rbf`を実行）．コンテナにFPGAイメージは不要ですが，`bladeRF.conf`の探索はデバイスを開くたびに走るため，`HOME`が空でユーザーが`/etc/passwd`に無いと，こちらでもクラッシュすることがあります（1と同じ理由）．`--user`で実行するときは，空でない`HOME`を指定してください（例：`-e HOME=/tmp`）．
* FPGAイメージは，デバイスのファームウェアのバージョンと対応します．ファームウェアv2.5.0以降はFPGA v0.16.0，v2.4.0以前はFPGA v0.15.xです．組み合わせが合わない場合，libbladeRFがデバイスを開くときにエラーになります（`devices.<名前>: cannot open bladeRF: ...`）．ファームウェアとFPGAの書き換えはサーバーからは行いません（ホストで`bladeRF-cli`を使います）．
* コンテナにUSBデバイスを渡します：`--device /dev/bus/usb`（うまくいかない場合は`-v /dev/bus/usb:/dev/bus/usb --privileged`）．udevルールはホスト側の設定です．USB 3.0（SuperSpeed）で接続します．USB 2.0では警告を出します．
* 起動すると，標準出力にデバイス情報を1行出力します：`[bladerf] BLADE0: serial ..., board bladerf2, FPGA xA4 v0.16.0 (loaded from host), firmware v2.6.0, libbladeRF 2.6.0, USB 3`．

## 時刻の意味

* デバイス時刻は，FPGAのサンプルカウンタ（レートで進む）を基準の原点から数えた秒数です．`onTime(t)`は「原点から`t`秒」を意味し，分解能は1サンプルです．
* **原点は，起動後または`set_time_unknown_pps_to_zero`の受信後に，そのデバイスへ最初に届いた時刻指定付きの開始の命令の時点です．** それ以降の命令は同じ原点から数えます．時刻指定なしの開始は原点を変更しません．`wait_set_time_unknown_pps`は何もせず，すぐ返ります．
* PPS，UTC，および複数デバイス間（bladeRF同士，bladeRFとUSRP）では時刻が合いません．USRPはPPSエッジを0にしますが，bladeRFは最初の時刻指定付きの命令が届いた時点を0にします．
* 受信の開始時刻がすでに過ぎていた場合，`MultiUSRP`と同じ処理（`docs/v3/usrp.md`）で`t0 + k×alignSize`の時刻に開始し直し，`RX_LATE_COMMAND`を記録します．刻みのレートは`rate`です．
* 時刻指定なしの受信は，現在時刻から10 ms先のサンプルから開始します（溜まっている古いサンプルは破棄します）．
* 送信の`onTime(t)`も同じ原点から数えます．`SimpleClient.sync()`と`syncUSRPLoopTXRX()`はクライアントを変更せずに使えますが，揃うのは**同じbladeRFの送信と受信のみ**です（時刻はデバイスごとで，複数デバイス間では合いません）．同じデバイスの送信と受信を同じ`t`で開始すると，同じサンプルタイミングで始まります（実機で確認します）．
* 送信の準備（`sync_config`と有効化．周波数の校正を含む）に時間がかかっても，**原点は命令の処理を始めた時点**で決まります．準備のあと，開始時刻が「現在時刻 + 5 ms」より前になっていた場合は，下記の遅延として扱います．
* 送信の開始時刻がすでに過ぎていた場合（または5 ms以内に迫っていた場合）は，`TX_TIME_ERROR`（`timed start is in the past; started immediately`）を記録し，**すぐ（現在時刻から50 ms先）に開始します．** 信号は先頭から送信しますが，時刻は揃いません（`MultiUSRP`は遅れた分のサンプルを破棄して続けますが，`BladeRF`は破棄しません）．時刻指定なしの送信も，現在時刻から50 ms先に開始します．前の送信の終了直後は，libbladeRF内部の時刻（前の送信の終了 + バッファ1つ分）より前を指定した場合も同様に遅延扱いになります（上流が過去の時刻を拒否するため）．
* 送信開始の処理（`bladerf_sync_config`と送信側の有効化．周波数の校正を含む）にかかる時間は，実機で計測します．この時間が`sync()`の待ち時間（0.2秒の`onTime`）より長いと，`TX_TIME_ERROR`になります．

## `setParam`・`getParam`

キーは`tx-freq`，`rx-freq`，`tx-gain`，`rx-gain`（「実行中に周波数と利得を変える」）です．範囲はデバイスから取得し，範囲外の値はlibbladeRFを呼ぶ前に拒否します（libbladeRFは利得を暗黙に範囲内へ丸めるため）．利得は整数のみです（`'value' must be a whole number`）．停止中の`tx-gain`の`setParam`は値を覚えるだけで，次の送信の開始でデバイスに設定します．`getParam tx-gain`は，停止中も指定した値を返します．受信の利得の範囲は周波数帯によって変わるため，`rx-freq`を帯をまたいで変更すると，`getParam rx-gain`の読み値が変わることがあります（利得は再設定しません）．送信の命令は，`tx-freq`を指定した設定でのみ受け付けます．

## 記録（エラーの通知）

`docs/v3.md`の記録の表のとおりです．`BladeRF`が記録する項目は次のとおりです：`COMMAND_REJECTED`（`setParam`・`getParam`の拒否），`DEVICE_ERROR`（`setParam`・`getParam`でのlibbladeRFの失敗，または送信の開始・停止における`bladerf_sync_config`・`bladerf_enable_module`・利得の設定の失敗），`RX_OVERFLOW`（`samples dropped (timestamp discontinuity)`），`RX_ERROR`（`bladerf_sync_rx failed: ...`），`RX_LATE_COMMAND`，`TX_TIME_ERROR`（上記），`TX_UNDERFLOW`（`host fell behind the device; the signal slipped in time`），`TX_SEND_FAILED`（`bladerf_sync_tx failed: ...`．その呼び出しは0サンプルを返します．どの送信失敗でも，停止して開始し直すまで送信しません）．`query`は`COMMAND_REJECTED`（`query is not supported by this device`）になります．

### 送信のunderrunの検出と限界

libbladeRFもFPGAも，送信underrunを通知しません（FPGAは検出してLEDを点灯するのみです）．そのため，`BladeRF`はホスト側で，デバイス時刻（`bladerf_get_timestamp`）とホストが書き込んだサンプル位置を0.1秒ごとに比較し，デバイス時刻が書き込み位置に達していれば`TX_UNDERFLOW`を1件記録します．**検出できるのは，ホストの遅延が，ホスト側とデバイス側に溜まっているバッファ分（バッファ32個分．レートによって変わり，およそ34〜250 ms分．10 MSPSで約210 ms）を使い切ったときのみです．** バッファ内に収まった短い遅延と，チェックの合間に起きてバッファ残量が戻った小さな抜けは記録されません（デバイスのTX LEDは小さな抜けでも点灯します）．underrunが起きると，それ以降の信号は時刻が後ろへずれたまま続きます（ゼロは挟まりますが，信号は飛びません）．実機での確認手順は`client/examples/bladerf_bench/README.md`のT7です．

**送信の失敗と復帰．** `bladerf_sync_tx`が失敗（タイムアウトなど）したあと，`BladeRF`はそのバーストを再送せず（libbladeRFは部分的な成功を通知せず，再送すると波形が重複するため），`TX_SEND_FAILED`を記録して0サンプルを返し続けます．**`stopTransmitLoop`のあとに`startTransmitLoop`をやり直すと復帰します．** 失敗した呼び出しが進めえた最大の時刻は，次の開始の下限に反映されます．

**underrun後の停止．** underrunを検出した送信または失敗した送信の停止時は，FPGAのTX FIFO（8192サンプル．`bladerf_p.vhd`の`TX_FIFO_LENGTH`）とFX3のDMAバッファ（22528サンプル．`rf.c`．保守的な値）に古い波形が残る可能性があります（過去の時刻のメッセージは次の開始予約より先に出力されるとソースから読み取っていますが，実機では未確認）．そのため，ホストのバッファ全体とこのFIFO分の時間が経過するまで待ってから利得を下限にします（停止が最大でバッファ全体の時間の2倍 + 約0.4秒遅れます．10 MSPSで約0.8秒）．上限までに確認できなければ，`DEVICE_ERROR`（`transmit stop: could not confirm ...`）を記録します．**検出できなかった小さなunderrunで残った波形は，この待機処理の対象外です**（既知の制限）．

## 制限（今の版）

以下の機能には対応していません：X2（2チャネル），8 bit形式，外部10 MHz参照，AGC，利得の段ごとの設定・バイアスティー・ループバック，実行中のレート変更，FPGAとファームウェアの書き込み，バッファサイズの設定（レートから決まります）．
