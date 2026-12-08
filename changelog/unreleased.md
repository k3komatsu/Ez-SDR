# EzSDR（未リリース．v3.0.29 からの変更）

リリースするときに，このファイルを`v3.0.N.md`に改名し，版数に合わせて書き直します．

## Summary

* `HackRF`を開けないとき（シリアルの誤り，つながっていない，ほかのプロセスが使っている）などの装置を開いたあとの失敗を，D の例外とスタックトレースで終わらずに，場所つきのエラー（`[EzSDR] Invalid config: devices.<名前>: hackrf_open_by_serial (serial ...) failed: HackRF not found`）と終了コード1にした（#44）

## 以前と動きが変わる点

* **`HackRF`を開けない（または設定の値を装置が断る）とき，終了コード1で終わる（#44）．** 以前は D の例外とスタックトレースで終わり，`hackrf_open_by_serial failed.`などの文面でした．今は標準エラーに`[EzSDR] Invalid config: devices.<名前>: <呼び出し> failed: <libhackrfのエラー名>`の1行を出して終了コード1で終わります．失敗した呼び出しが設定のキーに対応するとき（`"rate"`，`"bw"`，`"HW_sync"`，`"freq"`，`"useRFAmp"`，`"useANTPwr"`，`"gain"`，`"clkout"`）は`devices.<名前>.<キー>`です．開いたあとに失敗したときは，装置を閉じてから終わります．起動中の`setParam`などは変わりません．

## 変更の説明

`HackRF`の`setup`の中のlibhackrfの失敗（`hackrf_init`，`hackrf_open_by_serial`，`hackrf_board_id_read`，設定値の書き込み）を，`MultiUSRP`・`UHD_RFNoC`（#31 段階3）と同じ形のエラーにしました．`hackrf_init`は`construct`から`setup`へ移しました（名前の場所を付けるため）．
