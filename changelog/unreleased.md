# EzSDR（未リリース．v3.0.28 からの変更）

リリースするときに，このファイルを`v3.0.N.md`に改名し，版数に合わせて書き直します．
「ブランチ`work/err-uhd`」の節は，まだ`master`に取り込んでいない変更です．実機で確かめてから取り込みます．

## Summary

* `UHD_RFNoC`に，ReplayブロックのDRAMに録ってから読み出す受信（`"rx-streamers"`の`"replay"`）を追加（#9）
* `UHD_RFNoC`の送信Replayと設定の入口で，黙って失敗する・サーバが落ちる不具合を修正（#10〜#14）
* `MultiUSRP`で，`"clockref"`，`"timeref"`，`"tx-subdev"`，`"rx-subdev"`が2台目以降のUSRPに効かなかった不具合を修正（#18）
* ループ送信で，信号を設定する前の開始と長さ0の信号によるサーバの停止，送信中の差し替えでの範囲外の読み出しを修正（#19）
* v2・v1形式の設定JSONを，起動時にv3の設定へ自動で変換するようにした（#26）．あわせて`SimpleClient.sync()`が全デバイスの時刻合わせを待ってから戻るようにした（#29）
* Pythonクライアントの`typeConvert`が，整数型（`complex_int8`，`complex_int16`）への変換で，値が範囲を超えると回り込んだり切り捨てで1ずれたりしていたのを，丸めと飽和に直した．NaN・infは`ValueError`，int8とint16の間はスケール付きにした（#23）
* `CyclicRX`の`changeAlignSize`で，0を指定すると受信要求が終わらなくなる不具合と，受信中に変えると範囲外の読み出しやNaNが出る不具合を修正（#20）
* `UHD_RFNoC`のReplay送信と`USRP_TX_LoopDRAM`で，チャネルによって長さの違う信号を設定すると，短いチャネルでホストのメモリーの範囲外を読んでいた不具合を修正．今は断る（#33）
* サーバで起きたエラーを記録し，Pythonクライアントから読めるようにした（#15．段階1〜4aは`master`，残りはブランチ`work/err-uhd`）

## Replayブロックを使った受信（#9）

`"rx-streamers"`の`"type"`に`"replay"`を指定すると，受信要求のたびに，`alignSize`の格子の次の時刻から要求の長さだけ装置のDRAMに録り，PCへ読み出して返します．
受信信号の先頭は`"default"`と同じく格子に揃いますが，要求と要求の間の信号はつながりません．
設定と制限は`docs/v3/usrp.md`の「UHD_RFNoC：Replayブロックを使った受信」，設定例は`config_examples/RFNoC_x310_rx_replay.json`を参照してください．

```json
"rx-streamers": [
    { "type": "replay", "connect_from": ["0/Replay#0:1"] }
]
```

## UHD_RFNoCの不具合の修正（#10〜#14）

* 送信Replayで信号の設定が断られたり失敗したりすると，次の送信開始では何も送信しません．以前は前の信号が送信され続けるか，新旧の信号が混ざって送信されました（#12）．
* 送信ReplayのDRAMへの書き込みの待ちに，5秒の期限を付けました．以前は終わらずに止まることがありました（#11）．
* 例外がC++の入口を越えてサーバが落ちる不具合を直しました（#14）．
* `"default"`のストリーマで，`"srvfmt"`がfc32以外のときにUHDとD側でサンプルの形式が食い違っていたのを直しました（#13）．Replayのストリーマは，`"srvfmt"`はfc32，`"devfmt"`はsc16に限ります（それ以外は起動時に断られます）．
* 受信の停止時の捨て読みが，2チャネル以上でバッファの外へ書いていたのを直しました．

## Replay送信とLoopDRAMで長さの違う信号を断る（#33）

`UHD_RFNoC`のReplay（`"tx-streamers"`の`"replay"`）と`USRP_TX_LoopDRAM`は，信号をチャネル0の長さで全チャネル分送っていました．チャネルによって長さが違うと，短いチャネルではホストのメモリーの範囲外を読み，長いチャネルでは先頭だけが送られていました．
今は，全チャネルの長さが揃っていない信号は，そのストリーマへの設定が断られます．デバイス（C++）には渡さないので，前の信号が残り，再生中なら再生は続きます．断ったことは`TX_SIGNAL_REJECTED`（出どころはストリーマー名，メッセージは`Replay TX signals must have the same length on all channels: channel 0 has N samples, channel k has M`）として記録されます．
`MultiUSRP`，`UHD_RFNoC`の`"default"`，`HackRF`は，これまでどおりチャネルごとに長さが違ってかまいません．

## MultiUSRPの複数台の設定（#18）

`"clockref"`，`"timeref"`，`"tx-subdev"`，`"rx-subdev"`の配列の`i`番目の値は，`i`台目のUSRP（マザーボード`i`）に設定されます（`docs/v3/usrp.md`の説明どおり）．
以前は，すべての値が1台目に上書きで設定され，2台目以降は内部クロック・内部時刻・既定のsubdevのままでした．1台で使う場合は変わりません．

## エラーの通知（#15）

サーバで起きたエラー（命令の拒否，送受信のoverflow・underflow，録音の失敗など）を，サーバ内の記録簿（256件の環状バッファ）に記録します．
Pythonクライアントは，各命令の終わりに記録簿を読み，既定では`EzSDRWarning`の警告として表示します．

```python
client = ezsdr.EzSDRClient(ip, port)                   # errors="warn"が既定
client = ezsdr.EzSDRClient(ip, port, errors="raise")   # エラーを例外（EzSDRError）にする
client = ezsdr.EzSDRClient(ip, port, errors="ignore")  # 従来と同じ通信
client.fetchErrors()                                   # 記録を読む
```

* 古いクライアントと古いサーバは，そのまま使えます．接続時の版数`"3.0.11"`は従来どおりで，新しいクライアントは`"3.0.11+err1"`で接続し，古いサーバなら自動で従来の通信に戻ります．
* TCPの仕様（問い合わせ命令`@server`の`0b00000101`）とPythonの使い方は`docs/v3.md`の「エラーの通知」を参照してください．

`master`に入っているもの：記録簿，問い合わせ命令，Pythonクライアント，コントローラ・ディスパッチャ・TCPでの記録（段階1〜4a）．
送信信号の設定命令で，信号の本数がチャネル数より少ないときは，命令全体を断るようにしました（`TX_SIGNAL_REJECTED`）．

## v2・v1形式の設定JSONの変換（#26，#29）

`"version": 2`の設定，または`"version"`のない（v1形式の）設定を渡すと，サーバは起動時にv3の設定へ変換します．
変換したv3のJSONと注意の行（`[EzSDR][v2->v3] WARNING: ...`）を標準出力に表示してから起動するので，表示されたJSONを保存すれば移行できます．
`"version"`が2でも3でもないときと，変換できない設定は，キーの場所を書いたメッセージで断ります．

* `xcvr`，`tx`，`rx`の順に，v2の要素1つがデバイス`USRP0`，`USRP1`，…の1つになり，コントローラは`TX{i}`，`RX{i}`（v2のTCPの番号）になります．`SimpleClient`の`tidx`・`ridx`がそのまま通ります．
* v2の起動時の時刻合わせはなくなります．送受信の先頭を揃えるには`SimpleClient.sync()`を呼んでください．`gain`を省略すると0 dBになるなど，v2と動きが違う点は注意の行に出ます．
* v1形式の変換が，`tx-args`・`rx-args`，`timesync`，`recv_align`を写していなかった不具合を直しました．
* 変換の関数は`source/app.d`から`source/settingfile.d`に移しました．
* 使い方と対応の決まりは`docs/v3.md`の「v2の設定からの移行」を参照してください．実機では未確認です（同じUSRPを2つのデバイスで開けるか，など）．

```json
{ "version": 2, "tx": [{ "args": "addr0=192.168.41.31", "rate": 20e6, "freq": 2.4e9, "gain": 30, "channels": "0", "timesync": true }], "port": 8888 }
```

↓（抜粋）

```json
"devices": { "USRP0": { "type": "MultiUSRP", "mode": "TX", "args": "addr0=192.168.41.31",
    "tx-channels": [{ "for-channels": [0], "rate": 20e6, "freq": 2.4e9, "gain": 30 }], "tx-streamers": [{ "channels": [0] }] } },
"controllers": { "TX0": { "type": "CyclicTX", "streamers": ["USRP0:TX:0"] } }
```

`SimpleClient.sync()`は，時刻合わせの完了を`USRP0`だけでなく全デバイスについて待ってから戻るようにしました（#29）．
`wait_set_time_unknown_pps`を全デバイスへの`setParam`で送り，その直後にエラー問い合わせの往復を1回入れます．サーバは同じ接続の命令を順に処理するので，その応答が返った時点で全デバイスの待ちが終わっています．
`errors="ignore"`のときと古いサーバでは，従来どおり`USRP0`への`getParam`で待ちます（変換が出す設定には必ず`USRP0`があります）．
デバイスが複数のサーバでも動きます．

## ループ送信の信号の設定と開始（#19）

* 一度も信号を設定していないコントローラに送信開始を送ると，`LoopByBurst`のデバイス（`MultiUSRP`，`UHD_RFNoC`の`"default"`，`HackRF`）が0での割り算で落ちていました．今は開始せずに断り，`TX_SIGNAL_REJECTED`（`no transmit signal has been set; not starting`）を記録します．あとで信号を設定して開始すれば始まります．
* 長さ0の信号を含む設定命令は，命令全体を断り，前の信号を残します（`TX_SIGNAL_REJECTED`，`signal of length 0`）．以前は，`UHD_RFNoC`のReplayと`USRP_TX_LoopDRAM`では長さ0の信号が前の信号を無効にしていました．
* 送信中に短い信号へ差し替えると，古い位置が新しい長さを超えて範囲外を読んでいました．`MultiUSRP`，`UHD_RFNoC`の`"default"`，`HackRF`では，差し替えた信号は必ず先頭から送ります．`UHD_RFNoC`のReplayと`USRP_TX_LoopDRAM`の再生中の差し替えは対象外で，#34で扱います．
* 検査するのは使う本数（チャネル数の合計）の分だけで，余分に送られた信号は今までどおり捨てます．
* `SimpleClient.sync()`は全ての送信コントローラに開始を送るので，信号を設定していない送信コントローラがあると，その記録が入ります．既定の`errors="warn"`では，同じクライアントで出どころ・種類・文面が同じ警告は1回だけ出ます．`errors="raise"`では，その都度例外になります．
* 実機では未確認です．

## Pythonクライアントの`typeConvert`（#23）

`CyclicTransmitter`と`CyclicReceiver`で，`dtype_cpu`と`dtype_wire`が違う型のときだけ変わります．既定（どちらも`complex64`）の利用者には影響しません．フルスケールは今までどおり，int8が127，int16が32767です．

* 複素数からint8・int16へは，127・32767を掛けて最も近い整数に丸め（ちょうど0.5は偶数へ），型の範囲（-128〜127，-32768〜32767）に飽和させます．警告は出ません．以前は0方向への切り捨てで，範囲を超えた値は符号の反転しうる値に回り込んでいました．
* 整数から複素数に直して同じ整数型に戻すと，int8とint16のすべての値で元に戻ります．以前はcomplex128を経由すると虚部だけが0の側へ1ずれていました（正の値は1小さく，負の値は1大きく．int8で24値，int16で896値）．
* NaNかinfを含む信号を整数へ変えようとすると`ValueError`になり，サーバには何も送りません．以前は警告つきで0になっていました．`transmit()`は先に送信を止めるので，このとき送信は止まった状態になります．
* int8とint16の間は，複素数を経由する2段の変換（127と32767を対応させる）になりました．以前は値をそのまま写していました．

| 向き | 入力（実部） | 以前 | 今 |
|---|---|---|---|
| 複素数→int8 | 1.5 / -1.2 / 0.5 | -66 / 104 / 63 | 127 / -128 / 64 |
| 複素数→int16 | 1.5 / 0.9999 | -16386 / 32763 | 32767 / 32764 |
| int16→int8 | 20000 / 100 | 32 / 100 | 78 / 0 |
| int8→int16 | 127 / 1 | 127 / 1 | 32767 / 258 |

受信の向きも変わります．たとえば`CyclicReceiver(dtype_wire=complex_int8, dtype_cpu=complex_int16)`は，以前は-128〜127の生の値を返していましたが，今は約258倍にスケールされ，-128は-32768に飽和します．

int8の範囲の値を生のまま`dtype_cpu=complex_int16`で持ってHackRF（`dtype_wire=complex_int8`）へ送っていた場合は，値がスケールされます．生の値をそのまま通したいときは，`dtype_cpu`と`dtype_wire`を同じ型にしてください．

自己試験は`client/test_typeconvert.py`です．実機では未確認です．

## 受信のalignSizeの変更（#20）

* `changeAlignSize`に0を送ると，枠の長さが0になって受信要求が終わらなくなっていました．今は断り，`COMMAND_REJECTED`（`alignSize of 0; alignSize not changed`）をコントローラ名で記録して，前の値を残します．
* 受信中に変えると，処理中の要求の途中で枠の大きさが変わり，小さくすると範囲外を読み，大きくすると初期値（NaN）が結果に入ることがありました．今は，受信要求ごとに，受け付けた時点のalignSizeで受けます．変更より前の要求は古い値で最後まで受け，変更より後の要求は新しい値で受けます．
* 変更した後の受信の先頭は，受信開始の時刻から新しいalignSizeの倍数だけ後に揃います．通常の受信（`"default"`）で先に送った要求がないとき，変更の直後の要求は最大で「古いalignSize＋新しいalignSize」サンプル始まりが遅れます．Replayは捨て読みはありませんが，録音の先頭が新しい格子へ切り上がるので遅れることがあります．
* 止めている間の変更は，通常の受信では次の開始（一時停止からの再開を含む）の最初の枠から効きます．止めている間に「受信要求，変更，開始」の順で送った要求は，古いalignSizeで，今までどおり開始時刻t0から受けます（次の要求から新しいalignSizeになります）．変更より前の要求が古い値で途切れないのは，ストリームが続いている間です．
* TCPの命令，応答，Pythonクライアントの関数は変わりません．実機では未確認です．

## ブランチ`work/err-uhd`（未取り込み．実機で未確認）

* `UHD_RFNoC`と`MultiUSRP`のエラーを記録します（受信のoverflow，録音の失敗，C++の例外など）．
* 受信の開始時刻に間に合わなかったとき（late command），`UHD_RFNoC`の`"default"`受信と`MultiUSRP`の受信は，`alignSize`の格子の先の時刻へ自動で予約し直します．5回で諦め，そのとき抱えていた受信要求は長さ0で返し，`RX_LATE_COMMAND`を記録します（`docs/v3/usrp.md`の「受信の開始に間に合わなかったとき」）．
* `MultiUSRP`の受信の停止時の捨て読みが，2チャネル以上かfc32より大きい型でバッファの外へ書いていたのを直しました（#17）．
* `HackRF`と`USRP_TX_LoopDRAM`のエラーを記録します．`USRP_TX_LoopDRAM`の`setParam`・`getParam`・`query`でサーバが落ちなくなりました．設定に失敗した信号は，次の送信開始で再生しません．
* `UHD_RFNoC`と`MultiUSRP`の`"default"`送信のunderflow・seq error・time errorを記録します（最大10 ms程度遅れて記録されます）．
* `docs/v3.md`の「まずは使ってみる」のTCPの例が，版数を送らず，長さをbig-endianで書いていたのを直しました．
* `HackRF`の送信で，ループ信号の途中（長さが256の倍数でないとき）と開始の直後に，ゼロが入っていたのを直しました．送信の待ち行列の長さは`bufferSize`に従います（下限1024）．`"mode"`は`"TX"`か`"RX"`だけを受け付けます．送信の`onTime`は，指定の時刻を待たずに，待ち行列が満ちたら開始します（#24）．
