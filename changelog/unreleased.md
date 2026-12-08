# EzSDR（未リリース．v3.0.29 からの変更）

リリースするときに，このファイルを`v3.0.N.md`に改名し，版数に合わせて書き直します．

## Summary

* `HackRF`を開けないとき（シリアルの誤り，つながっていない，ほかのプロセスが使っている）などの装置を開いたあとの失敗を，D の例外とスタックトレースで終わらずに，場所つきのエラー（`[EzSDR] Invalid config: devices.<名前>: hackrf_open_by_serial (serial ...) failed: HackRF not found`）と終了コード1にした（#44）
* `UHD_RFNoC`の`set_time_unknown_pps_to_zero`を，UHDの`set_time_unknown_pps`と同じ手順（PPSの縁を待つ→全mboardの全timekeeperに書く→1秒待つ→mboard間を比べる）にして，時刻合わせが成功すれば，`wait_set_time_unknown_pps`が戻った時点で装置の時刻が0の少し先になるようにした．`wait_set_time_unknown_pps`は，`MultiUSRP`も含め，タスクの終わりを待つようにした（#42，#30）
* `syncUSRPLoopTXRX()`が，`devs`の先頭だけでなく全デバイスの時刻合わせを待ってから開始を送るようにした（#42）
* 停止・送信信号の設定・送信の停止に付けた正しい形の時刻のオプションで，`MultiUSRP`・`UHD_RFNoC`・`BladeRF`・`HackRF`がデバッグビルドの`assert`に当たっていたのを，文書どおり無視するようにした（#41）

## 以前と動きが変わる点

* **`HackRF`を開けない（または設定の値を装置が断る）とき，終了コード1で終わる（#44）．** 以前は D の例外とスタックトレースで終わり，`hackrf_open_by_serial failed.`などの文面でした．今は標準エラーに`[EzSDR] Invalid config: devices.<名前>: <呼び出し> failed: <libhackrfのエラー名>`の1行を出して終了コード1で終わります．失敗した呼び出しが設定のキーに対応するとき（`"rate"`，`"bw"`，`"HW_sync"`，`"freq"`，`"useRFAmp"`，`"useANTPwr"`，`"gain"`，`"clkout"`）は`devices.<名前>.<キー>`です．開いたあとに失敗したときは，装置を閉じてから終わります．起動中の`setParam`などは変わりません．
* **`UHD_RFNoC`の時刻合わせが，PPSの縁を待つようになる（#42）．** `SimpleClient.sync()`は，平均0.5秒（最大1秒）長くかかります．時刻合わせの間（最大約2秒），同じデバイスの周波数・利得の`setParam`・`getParam`は待ちます（送受信は待ちません）．PPSが来ないとき（`"timeref"`が`"external"`でPPSが無い，など）は，約1.1秒後に`DEVICE_EXCEPTION`（`set_time_unknown_pps_to_zero failed: no PPS edge on mboard 0 within 1.1 s ...`）を記録し，装置の時刻は変えません．mboard間の時刻の差が負か10 msを超えたときは，`DEVICE_ERROR`を記録します（時刻は直しません）．
* **`wait_set_time_unknown_pps`は，登録済みの時刻合わせがすべて終わるまで戻る（#30）．** 戻ったことは，タスクが終わった（失敗を含む）ことを示すだけで，成功は保証しません．`set`を送っていなければすぐ戻ります．PPSが来なかったときは古い時刻のまま戻り，`DEVICE_EXCEPTION`が入ります．以前はロックを取ってすぐ放すだけで，`set`の直後に送ると，合わせる前に戻ることがありました．`setParam`と`getParam`の両方で，`MultiUSRP`と`UHD_RFNoC`が同じです．`syncUSRPLoopTXRX()`も，`devs`の全デバイスの時刻合わせを待つようにしました（以前は先頭のデバイスだけを待ったので，先頭がHackRFなどすぐ戻る装置で後に`UHD_RFNoC`があると，`onTime(0.2)`の開始が遅刻することがありました）．装置を破棄するときも，実行中の時刻合わせの終わりを待ちます．

## 変更の説明

`HackRF`の`setup`の中のlibhackrfの失敗（`hackrf_init`，`hackrf_open_by_serial`，`hackrf_board_id_read`，設定値の書き込み）を，`MultiUSRP`・`UHD_RFNoC`（#31 段階3）と同じ形のエラーにしました．`hackrf_init`は`construct`から`setup`へ移しました（名前の場所を付けるため）．

`UHD_RFNoC`の`set_time_unknown_pps_to_zero`は，以前はPPSの縁を待たずに`set_time_next_pps(0)`を書くだけでした．時刻が0になるのは書いてから0〜1秒後の次の縁で，`wait_set_time_unknown_pps`はそれを待たずに戻ったので，`SimpleClient.sync()`の直後の`onTime(0.2)`の開始が遅刻することがありました（2026-12-08にX300で，`USRP_TX_LoopDRAM`の2チャネルの送信で`TX_TIME_ERROR`を確かめました）．今はUHDのRFNoC版`multi_usrp::set_time_unknown_pps`と同じ手順にしました．ただし，最後にmboard間を比べる時刻は，UHDが読むRadioブロックの時刻ではなく，mboardのtimekeeperの時刻です．使い方は変わりません．

```python
client = ezsdr.SimpleClient(ip, port, 1, 1)
client.sync()   # 全デバイスの時刻合わせを待ってから，onTime(0.2)で開始する
```

停止の命令と送信信号の設定に付けた正しい形の時刻のオプションは，文書（`docs/v3.md`）では「無視」ですが，`MultiUSRP`・`UHD_RFNoC`・`BladeRF`の受信の停止，`MultiUSRP`・`UHD_RFNoC`の送信の停止，`singleThread`のコントローラの信号の設定（`MultiUSRP`・`UHD_RFNoC`・`HackRF`）では，デバッグビルド（`dub test`を含む）のD の`assert`に当たっていました．配布のリリースビルドでは`assert`が外れるので，動きは変わりません．`assert`を外し，文書どおり無視するようにしました．
