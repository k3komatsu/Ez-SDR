# EzSDR（未リリース．v3.0.29 からの変更）

リリースするときに，このファイルを`v3.0.N.md`に改名し，バージョンに合わせて書き直します．

## Summary

* `HackRF`を開けないとき（シリアルの誤り，つながっていない，ほかのプロセスが使っている）などのデバイスを開いたあとの失敗を，D の例外とスタックトレースで終わらずに，場所つきのエラー（`[EzSDR] Invalid config: devices.<名前>: hackrf_open_by_serial (serial ...) failed: HackRF not found`）と終了コード1にした（#44）
* `UHD_RFNoC`の`set_time_unknown_pps_to_zero`を，UHDの`set_time_unknown_pps`と同じ手順（PPSのエッジを待つ→全mboardの全timekeeperに書く→1秒待つ→mboard間を比べる）にして，時刻合わせが成功すれば，`wait_set_time_unknown_pps`が戻った時点でデバイスの時刻が0の少し先になるようにした．`wait_set_time_unknown_pps`は，`MultiUSRP`も含め，タスクの終わりを待つようにした（#42，#30）
* `syncUSRPLoopTXRX()`が，`devs`の先頭だけでなく全デバイスの時刻合わせを待ってから開始を送るようにした（#42）
* 停止・送信信号の設定・送信の停止に付けた正しい形の時刻のオプションで，`MultiUSRP`・`UHD_RFNoC`・`BladeRF`・`HackRF`がデバッグビルドの`assert`に当たっていたのを，文書どおり無視するようにした（#41）
* `HackRF`と`BladeRF`のストリーマーと，コントローラの要素型の食い違い，同じ`HackRF`の二重の参照，`HackRF`の範囲外の値を，デバイスを開く前に場所つきのエラーで断るようにした
* `HackRF`の`"useANTPwr"`を，開始の直前に毎回設定し直すようにした（停止のあとの給電の戻りはファームウェアの版による）
* `HackRF`の送信が，USBのエラーで止まったとき，`DEVICE_ERROR`を記録するようにした．開始に失敗した受信の停止で，`hackrf_stop_rx`を呼ばないようにした
* `BladeRF`の送信で，開始時刻が過ぎていたときの`TX_TIME_ERROR`が，1回の開始で2件記録されることがあったのを，1件にした
* Pythonクライアントに`CyclicReceiver.tryReceive()`を足した．受信結果を待たずに取得し，そろっていなければ`None`を返す．サーバーとTCPの形式は変えていない
* Pythonクライアントに`EzSDRClient.batch()`を足した．`with client.batch():`の中の命令は一つずつ確認せずに送り，抜けるときに触ったコントローラごとに一度だけ待って確認する．v3.0.29で命令ごとに待つようになったため，v3.0.28のように複数のコントローラへ命令を続けて積むには`errors="ignore"`にするしかなかったのを，エラーを見たまま行えるようにした
* `UHD_RFNoC`の`default`受信で，予約し直した受信の最初のサンプルが予約の刻みより遅れたとき，受信結果がグリッドから外れていたのを，次のグリッドの点まで読み捨ててから始めるようにした（#43）
* HackRF Proを受信の役で使ったあと，リセットせずに送信の役で開くと，送信が10 MHz低くずれていた（2.4 GHzで確認）のを直した．起動時に，Proの設定をすべて終えたあと，別の周波数で受信を一度始めて止め，目的の周波数に戻すようにした．失敗したら起動しない（#36）
* HackRF Proを開くときに，CLKINをP1にするようにした（ファームウェアv2026.01.3は起動時にP22を選ぶため，P1に入れた10 MHzが使われなかった）（#36）
* 使用例`client/examples/test_v3_TXRX.py`が，時刻合わせの終わりを待たずに`onTime(0.1)`で開始していたのを，`wait_set_time_unknown_pps`で待ってから開始するようにした（待たないとデバイスの時刻が古いままで，開始が遅刻する）
* `BladeRF`の送信が，一度停止すると，次の開始のあと失敗し続けた（デバイスを開き直すまで直らない）のを直した．停止では送信側を無効にせず，利得を下限にする

## 以前と動きが変わる点

* **予約し直した受信の最初のサンプルが予約の刻みより遅れたとき，次のグリッドの点まで読み捨てる（#43）．** 以前は，ずれを`RX_LATE_COMMAND`の記録に書くだけで，ずれたサンプルをそのまま受信結果に入れたので，以後の受信結果がすべて`t0 + k × alignSize`のグリッドから外れました．今は，遅れが1サンプルあたりの刻みで割り切れるとき，そのスレッドの全ストリーマーの共通の開始を次のグリッドの点にそろえて読み捨て，記録の末尾に`; moved to tick X (+M samples)`を付けます．共通の開始は，最も遅く届いたストリーマーの最初のサンプルから，さらに`alignSize`サンプル未満の範囲でグリッドにそろえた位置です．ずれの無い予約し直し，間に合った開始，時刻なしの開始は変わりません．詳しくは`docs/v3/usrp.md`の「受信の開始に間に合わなかったとき」．
* **`HackRF`を開けない（または設定の値をデバイスが断る）とき，終了コード1で終わる（#44）．** 以前は D の例外とスタックトレースで終わり，`hackrf_open_by_serial failed.`などの文面でした．今は標準エラーに`[EzSDR] Invalid config: devices.<名前>: <呼び出し> failed: <libhackrfのエラー名>`の1行を出して終了コード1で終わります．失敗した呼び出しが設定のキーに対応するとき（`"rate"`，`"bw"`，`"HW_sync"`，`"freq"`，`"useRFAmp"`，`"useANTPwr"`，`"gain"`，`"clkout"`）は`devices.<名前>.<キー>`です．開いたあとに失敗したときは，デバイスを閉じてから終わります．起動中の`setParam`などは変わりません．
* **`UHD_RFNoC`の時刻合わせが，PPSのエッジを待つようになる（#42）．** `SimpleClient.sync()`は，平均0.5秒（最大1秒）長くかかります．時刻合わせの間（最大約2秒），同じデバイスの周波数・利得の`setParam`・`getParam`は待ちます（送受信は待ちません）．PPSが来ないとき（`"timeref"`が`"external"`でPPSが無い，など）は，約1.1秒後に`DEVICE_EXCEPTION`（`set_time_unknown_pps_to_zero failed: no PPS edge on mboard 0 within 1.1 s ...`）を記録し，デバイスの時刻は変えません．mboard間の時刻の差が負か10 msを超えたときは，`DEVICE_ERROR`を記録します（時刻は直しません）．
* **`wait_set_time_unknown_pps`は，登録済みの時刻合わせがすべて終わるまで戻る（#30）．** 戻ったことは，タスクが終わった（失敗を含む）ことを示すだけで，成功は保証しません．`set`を送っていなければすぐ戻ります．PPSが来なかったときは古い時刻のまま戻り，`DEVICE_EXCEPTION`が入ります．以前はロックを取ってすぐ放すだけで，`set`の直後に送ると，合わせる前に戻ることがありました．`setParam`と`getParam`の両方で，`MultiUSRP`と`UHD_RFNoC`が同じです．`syncUSRPLoopTXRX()`も，`devs`の全デバイスの時刻合わせを待つようにしました（以前は先頭のデバイスだけを待ったので，先頭がHackRFなどすぐ戻るデバイスで後に`UHD_RFNoC`があると，`onTime(0.2)`の開始が遅刻することがありました）．デバイスを破棄するときも，実行中の時刻合わせの終わりを待ちます．
* **次の設定は，デバイスを開く前に断る．** `HackRF`のストリーマーを指すコントローラの要素型が`ComplexInt8`でない（`"type": "CyclicRX"`など．以前は，デバイスを開いたあとにスタックトレースで落ちました），`BladeRF`のストリーマーを指すコントローラの要素型が`"srvfmt"`（省略は`ComplexFloat32`）と違う，同じ`HackRF`を二か所以上のストリーマーで指す，`HackRF`の`"bufferSize": 0`・`"rate"`が1 Hz未満か2^27以上・`"bw"`が1 Hz未満か2^32以上・`"gain"`が2^32以上・`"serial": ""`．
* **`HackRF`の`"useANTPwr"`を，開始の直前に毎回設定し直す．** ファームウェアはOFF（停止）で給電を切りうるので，以前は，起動時に一度設定するだけでした．今は，設定に`"useANTPwr"`があるときだけ，開始の直前に毎回設定し直します（失敗したら`hackrf_set_antenna_enable failed`を`DEVICE_ERROR`に記録し，開始しません）．ファームウェアの版で挙動が違いうる．v2026.01.xは，OFFで切っても設定を覚え，次のRX・TXで戻す（`firmware/common/radio.c`）．v2024.02.1は，OFFの応答が停止処理の完了を待たないので，停止の直後に開始すると，設定し直したあとに前の停止処理が給電を切る順序が，ソース上は残る（`firmware/hackrf_usb/usb_api_transceiver.c`）．実機では確かめていません．
* **`HackRF`の送信が，USBのエラーで止まったとき，`DEVICE_ERROR`を記録する．** libhackrfは転送が1回失敗するとコールバックを止めるので，以前は送信が黙って止まりました．今は，キューが満杯のとき0.1秒に一度`hackrf_is_streaming`で確かめ，止まっていれば開始ごとに1件記録します（`hackrf_is_streaming: the transfer stopped (USB error); ...`）．止まった送信は自動では戻らないので，停止してから開始し直します．
* **HackRF Proは，起動時に受信で一度切り替えて，同調の状態を初期化する（#36）．** 実測（直す前）：Proを受信の役の2.4 GHzで使い，サーバーを止め，リセットせずに送信の役の2.4 GHzで開いて+1.002 MHzの正弦波を送ると，受け手では−8.9975 MHzに出ました（10 MHz低い．ほかの周波数は試していません）．原因：v2026.01.3のファームウェアは，動いている間，適用済みの周波数（`applied_freq`．リセットでしか消えない）と同じ値への設定では同調し直さず，Proは受信と送信で同調表が違うため，前のセッションの受信の同調が残ります（`radio.c`，ソースで確認）．直し方：Proの設定をすべて終えたあと，最後に，OFFにしてIDLEを待ち，目的の周波数+1 MHz（7250 MHzを超えるなら−1 MHz）に設定して受信を始め，RXに入るのを待って止め，止まるのを待ってから，目的の周波数を設定し直します．送信はしません．標準出力に`HackRF Pro: warmed up the tuning state (RX at <経由の周波数> Hz, then back to <周波数> Hz)`が出ます．待ちは各約1秒まで（libhackrfのUSBの呼び出しが戻らないときは待ち続けます）．最初の開始の前に`setParam`で周波数を経由の周波数と同じにしたときは，新しい値で初期化をやり直します（標準出力に`warmed up the tuning state again`が出ます．失敗したときは`DEVICE_ERROR`を記録し，デバイスの周波数を新しい値に送り直します．TCPの命令を処理するスレッドで動くので，その間，ほかの命令の処理が待たされます）．失敗したときは`devices.<名前>: warm-up: <呼び出し> failed: ...`か`devices.<名前>: warm-up (<段>): ...`で起動を拒否します（古いファームウェアで`hackrf_get_m0_state`が使えないときを含む）．Oneは何もしません．
* **HackRF Proを開くときに，CLKINをP1にする（#36）．** Proのファームウェアv2026.01.3は，起動時にCLKINをP22（内部ヘッダ）にします（上流のドキュメントではP1が既定です．上流のPR #1702で直されていますが，未リリースです）．実機で，P-AのP2（clkout）からP-BのP1に10 MHzを入れても，`hackrf_clock -i`は検出せず，`hackrf_debug -C 0`でCLKINをP1にすると検出しました．今は，Proだけ，起動時に`hackrf_set_clkin_ctrl`でP1にし，標準出力に`HackRF Pro: CLKIN set to P1 ...`を出します．失敗したときは起動を拒否します．P22のヘッダから入れるクロックは使われなくなります．Oneは変わりません．
* **`BladeRF`の`TX_TIME_ERROR`が，1回の開始で2件出ることがなくなる．** 開始時刻が過去と分かって記録したあと，最初の送信でもう一度記録していました．
* **`BladeRF`は，最初の送信のあと，サーバーが終了するまで，`tx-freq`の位置の弱いキャリア（LOの漏れ）がTXの端子から出続ける．** 停止は，信号を止めて送信の利得を下限にするだけです（利得30のときより約9 dB弱い，という実測があります）．停止中の`getParam tx-gain`は指定した値を返し，`setParam tx-gain`は次の開始から効きます．

## 変更の説明

`HackRF`と`BladeRF`の事前検査（`validateSettingsV3`）に，型の照合，二重の参照，値の範囲を足しました．次の設定は通らなくなります．

```json
{ "devices": { "H": { "type": "HackRF", "mode": "RX", "serial": "...", "rate": 10e6, "freq": 2.45e9 } },
  "controllers": { "RX0": { "type": "CyclicRX", "streamers": ["H"] } } }
```

`"type": "CyclicRX:ComplexInt8"`に直します．エラーには直し方が入ります（`'H' handles ComplexInt8, but this controller handles ComplexFloat32. Write "type": "CyclicRX:ComplexInt8" on the controller.`）．


`HackRF`の`setup`の中のlibhackrfの失敗（`hackrf_init`，`hackrf_open_by_serial`，`hackrf_board_id_read`，設定値の書き込み）を，`MultiUSRP`・`UHD_RFNoC`（#31 段階3）と同じ形のエラーにしました．`hackrf_init`は`construct`から`setup`へ移しました（名前の場所を付けるため）．

`UHD_RFNoC`の`set_time_unknown_pps_to_zero`は，以前はPPSのエッジを待たずに`set_time_next_pps(0)`を書くだけでした．時刻が0になるのは書いてから0〜1秒後の次のエッジで，`wait_set_time_unknown_pps`はそれを待たずに戻ったので，`SimpleClient.sync()`の直後の`onTime(0.2)`の開始が遅刻することがありました（2026-12-08にX300で，`USRP_TX_LoopDRAM`の2チャネルの送信で`TX_TIME_ERROR`を確かめました）．今はUHDのRFNoC版`multi_usrp::set_time_unknown_pps`と同じ手順にしました．ただし，最後にmboard間を比べる時刻は，UHDが読むRadioブロックの時刻ではなく，mboardのtimekeeperの時刻です．使い方は変わりません．

```python
client = ezsdr.SimpleClient(ip, port, 1, 1)
client.sync()   # 全デバイスの時刻合わせを待ってから，onTime(0.2)で開始する
```

停止の命令と送信信号の設定に付けた正しい形の時刻のオプションは，文書（`docs/v3.md`）では「無視」ですが，`MultiUSRP`・`UHD_RFNoC`・`BladeRF`の受信の停止，`MultiUSRP`・`UHD_RFNoC`の送信の停止，`singleThread`のコントローラの信号の設定（`MultiUSRP`・`UHD_RFNoC`・`HackRF`）では，デバッグビルド（`dub test`を含む）のD の`assert`に当たっていました．配布のリリースビルドでは`assert`が外れるので，動きは変わりません．`assert`を外し，文書どおり無視するようにしました．

`CyclicReceiver.tryReceive()`は，結果の取得を最大数1・最小数0で送ります（サーバーは以前から対応）．`receiveResponseOnly()`は最小数1で，結果がそろうまでサーバーのTCPのスレッドがふさがりますが，`tryReceive()`は待たないので，その間に同じ接続で`setParamToDevice`や`checkErrors`が通ります．

```python
rx.receiveRequestOnly(n)
sig = rx.tryReceive()      # そろっていれば配列，そろっていなければNone
```

最小数0では，サーバーの諦める判定に入る前に戻るので，受信が動いていないことも，サンプルが届かないことも，受信要求を送っていないことも検出しません．期限まで`tryReceive()`を繰り返し，過ぎたら`receiveResponseOnly()`を呼んでください（`docs/v3.md`の「待たない受信結果の取得」）．

`EzSDRClient.batch()`は，v3.0.29で入った命令ごとの確認（デバイススレッドの処理を最大10秒待つ）を，範囲の中だけまとめるものです．`syncUSRPLoopTXRX()`が内部で使っていた仕組みをそのまま公開しました．範囲の間は接続を開いたままにするので，中では同じクライアントの命令だけを使います．

```python
with client.batch():
    tx0.transmit([sig0])
    tx1.transmit([sig1])     # TX0 の処理の終わりを待たずに送る
# ここで TX0，TX1 の処理の終わりを待って，一度だけ確認する
```

`BladeRF`は，`bladerf_enable_module(TX, false)`のあとで送信側を有効にし直すと，`bladerf_sync_tx`が失敗し続けました（bladeRF 2.0 micro xA4，ファームウェア2.4.0，FPGA 0.15.3，libbladeRF 2.6.0．libbladeRF単体で再現）．使い方は変わりません．

```python
tx.startTransmitLoop(); tx.stopTransmitLoop()
tx.startTransmitLoop()   # 2回目以降の開始も送信できる
```
