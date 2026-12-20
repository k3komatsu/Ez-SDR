# Ez-SDRにおけるUSRPについて

現在のEz-SDRでは，USRPを制御するために以下の`MultiUSRP`と`UHD_RFNoC`という二つのデバイスインターフェイスを定義しています．
`MultiUSRP`は一般的な送受信用途であり，`UHD_RFNoC`はRFNoCのブロックを自分でつないで使う用途（Replayブロックを使った高速なループ送信や受信など）に利用できます．
`USRP_TX_LoopDRAM`は，起動時に`UHD_RFNoC`の設定に書き換えられて動きます（下の「USRP_TX_LoopDRAM」）．

## MultiUSRP

USRPを制御する最も一般的な方法は，`MultiUSRP`デバイスインターフェイスを利用することです．
このデバイスは，`libuhd`の`uhd::multiusrp`を用いてUSRPデバイスを制御します．
例として，このデバイスの設定用JSONは以下のような記述になります．

```json
{
    "type": "MultiUSRP",
    "mode": "TRX",
    "args": "addr0=192.168.44.34,addr1=192.168.43.33,send_frame_size=9000",
    "timeref": ["internal", "internal"],
    "clockref": ["internal", "internal"],
    "tx-subdev": ["A:0 B:0", "A:0 B:0"],
    "rx-subdev": ["A:0 B:0", "A:0 B:0"],
    "tx-channels": [
        {
            "for-channels": [0, 1],
            "rate": 100e6,
            "freq": 2.4e9,
            "gain": 30,
            "ant": "TX/RX"
        },
        {
            "for-channels": [2, 3],
            "rate": 100e6,
            "freq": 2.5e9,
            "gain": 30,
            "ant": "TX/RX"
        }
    ],
    "rx-channels": [
        {
            "for-channels": [0, 1],
            "rate": 100e6,
            "freq": 2.4e9,
            "gain": 30,
            "ant": "RX2"
        },
        {
            "for-channels": [2, 3],
            "rate": 100e6,
            "freq": 2.4e9,
            "gain": 30,
            "ant": "RX2"
        }
    ],
    "tx-streamers": [ { "channels": [0] }, { "channels": [1] }, { "channels": [2] }, { "channels": [3] } ],
    "rx-streamers": [ { "channels": [0] }, { "channels": [1] }, { "channels": [2] }, { "channels": [3] } ]
}
```

各フィールドの意味は次の通りです．

* `"type": "MultiUSRP"`：このデバイスインターフェイスが`MultiUSRP`であることを表します．
* `"mode": "..."`：このデバイスインターフェイスが送受信両方可能か，送信のみ可能か，受信のみ可能かを設定します．上記設定における`"TRX"`とは送信と受信の両方を扱うことを表します．もし，送信のみの場合は`"mode": "TX"`とし，受信のみの場合は`"mode": "RX"`としてください．
* `"args": "..."`：今回は2台のUSRPを制御し，`send_frame_size=9000`というパラメータも指定しています．これらの記述方法は`uhd::usrp::multi_usrp::make`に従いますので，詳細は[https://files.ettus.com/manual/page_multiple.html#multiple_setup](https://files.ettus.com/manual/page_multiple.html#multiple_setup)や[https://files.ettus.com/manual/page_configuration.html#config_devaddr](https://files.ettus.com/manual/page_configuration.html#config_devaddr)を参照してください．
* `"timeref": [...]`：PPS信号をUSRPの内部`"internal"`から取得するのか，外部`"external"`から取得するのか指定します．今回は2台のUSRPがあるので，それぞれで指定しています．この設定項目は省略可能です．また，複数のUSRPデバイスのなかで指定しないものがあれば空文字列`""`を与えてください．
* `"clockref": [...]`：10MHzの参照信号をUSRPの内部`"internal"`から取得するのか，外部`"external"`から取得するのか指定します．今回は2台のUSRPがあるので，それぞれで指定しています．この設定項目は省略可能です．また，複数のUSRPデバイスのなかで指定しないものがあれば空文字列`""`を与えてください．
* `"tx-subdev": [...]`：USRPの送信側のsubdevice設定をします．今回はUSRPが2台ありますので，それぞれに対して`A:0 B:0`と記述しています．記述方法は`uhd::multi_usrp::set_tx_subdev_spec`や`uhd::multi_usrp::set_rx_subdev_spec`に従いますので，記述方法の詳細は[https://files.ettus.com/manual/page_configuration.html#config_subdev](https://files.ettus.com/manual/page_configuration.html#config_subdev)や[https://files.ettus.com/manual/classuhd_1_1usrp_1_1multi__usrp.html#a3b8d9d9fb9a1ec51e81a207cd299e517](https://files.ettus.com/manual/classuhd_1_1usrp_1_1multi__usrp.html#a3b8d9d9fb9a1ec51e81a207cd299e517)及び[https://files.ettus.com/manual/classuhd_1_1usrp_1_1multi__usrp.html#a7f94ed00059cc7dd30567d031b3f9679](https://files.ettus.com/manual/classuhd_1_1usrp_1_1multi__usrp.html#a7f94ed00059cc7dd30567d031b3f9679)を参照してください．USRP X300系など，内部にドーターボードが2枚挿入可能なUSRPでは設定必須ですが，USRP N200系などでは設定不要です．複数のUSRPデバイスのなかで指定しないものがあれば空文字列`""`を与えてください．
* `"rx-subdev": [...]`：USRPの受信側のsubdevice設定をします．記述方法は`"tx-subdev"`と同じです．
* `"tx-channels": [...]`：USRPの送信channelの設定をします上記の例では，channelについては[`uhd::stream_args_t::channels`](https://files.ettus.com/manual/structuhd_1_1stream__args__t.html#aebfb903c0cb6c040d78ef90917e55a61)を参照してください．各channelには`rate`, `freq`, `gain`, `ant`が設定可能です．今回はchannel番号`0`と`1`に対して，サンプリングレートを100Msps，周波数を2.4GHz，利得を30dB，使用するポートを`TX/RX`とすることを設定し，channel番号`2`と`3`には周波数を2.5GHzに設定するようにしています．
* `"rx-channels": [...]`：`"tx-channels"`と同様の記述方法です．
* `"tx-streamers": [...]`：コントローラインターフェイスが利用する送信ストリームをchannel番号で定義します．このchannel番号のリストは[`uhd::stream_args_t::channels`]([https://files.ettus.com/manual/structuhd_1_1stream__args__t.html](https://files.ettus.com/manual/structuhd_1_1stream__args__t.html#aebfb903c0cb6c040d78ef90917e55a61))に設定され，これを用いて[`uhd::tx_streamer`](https://files.ettus.com/manual/classuhd_1_1tx__streamer.html)が作成されます．たとえば`{ "channels": [0, 3] }`とすればchannel番号`0`と`3`を利用するストリームも定義可能です．
* `"rx-streamers": [...]`：基本的には`"tx-streamers"`と同じで，受信用になります．

実行中に周波数と利得を変えるとき（`setParam`の`tx-freq`，`rx-gain`など．`docs/v3.md`の「実行中に周波数と利得を変える」），対象は`"for-channels"`で書きます．数値だけなら，その向きに設定した全チャネルに効きます．周波数は，そのチャネルを含む`"tx-channels"`（`"rx-channels"`）の項目の`"lo_offset"`と`"int_n"`を，起動時と同じように使って合わせ直します．

`"MultiUSRP"`デバイスインターフェイスで作成されるストリームは複数ありますので，これをコントローラに紐づける際には`"<DeviceName>:<TX or RX>:<Streamer Index>"`というように指定します．
たとえば，デバイスインターフェイス名が`USRP0`であり，`"tx-streamers"`で設定した先頭のストリームをコントローラに紐づけたい場合は`"USRP0:TX:0"`とします．

## USRP_TX_LoopDRAM

USRP X系では，内部のFPGAに実装されているRFNoCのReplayBlockを用いて高速に信号を送信できます．
`"USRP_TX_LoopDRAM"`は，このReplayBlockで信号を繰り返し送信するための設定の書き方です．
**起動すると，`UHD_RFNoC`の送信Replay（`"tx-streamers"`の`"replay"`）の設定に書き換えられ，`UHD_RFNoC`として動きます．** 設定JSONはそのまま使えます．コントローラの`"streamers"`も`"<デバイス名>:<番号>"`のままで動きます（書き換えのとき`"<デバイス名>:TX:<番号>"`に直されます）．
起動時には，書き換えた後の`UHD_RFNoC`の設定が標準出力に出ます．`UHD_RFNoC`の設定に移りたいときは，それを保存してください．

設定用JSONの記述は以下の通りです（全体は`config_examples/x310_UBX_DRAM_TX2x1_v3.json`と`config_examples/x310_UBX_DRAM_TX1x2_v3.json`）．

```json
{
    "type": "USRP_TX_LoopDRAM",
    "args": "addr0=192.168.10.2",
    "timeref": ["internal"],
    "clockref": ["internal"],
    "tx-streamers": [
        {
            "tx_args": ["", ""],
            "radio_id": [0, 1],
            "radio_ch": [0, 0],
            "replay_id": [0, 0],
            "replay_ch": [0, 1],
            "rate": [200e6, 200e6],
            "freq": [2.4e9, 2.4e9],
            "gain": [0, 0],
            "ant": ["", ""],
            "bw": [200e6, 200e6]
        }
    ]
}
```

* `"type": "..."`：このデバイスインターフェイスが`USRP_TX_LoopDRAM`であることを表します．
* `"args"`，`"clockref"`，`"timeref"`：`UHD_RFNoC`と同じです．
* `"tx-streamers"`：要素ごとに一つのストリームが作られます．要素の中の配列は，チャネルごとの値で，`"radio_id"`と同じ長さにします（`"tx_args"`以外は省くと，`"radio_id"`が1要素のときだけ既定値になります）．
  * `"radio_id"`，`"radio_ch"`，`"replay_id"`，`"replay_ch"`：このチャネルを`0/Replay#<replay_id>:<replay_ch>`から`0/Radio#<radio_id>:<radio_ch>`へつなぎます（既定は0）．
  * `"tx_args"`，`"freq"`，`"rate"`，`"gain"`，`"ant"`，`"bw"`：`UHD_RFNoC`の`"radios"`の`"tx-args"`，`"tx-freq"`，`"tx-rate"`，`"tx-gain"`，`"tx-ant"`，`"tx-bw"`になります．`"freq"`が無い，または負のチャネルと，同じストリームの後ろのチャネルには，Radioの設定をしません（起動時に警告が出ます）．

これをコントローラに紐づける際には，`"<デバイスインターフェイス名>:<番号>"`の形で指定します（例：`"USRP_TX0:0"`）．番号は`"tx-streamers"`の何番目かです．名前だけ（`"USRP_TX0"`）や`"USRP_TX0:TX:0"`の形の指定は，起動時に断られます（`use 'USRP_TX0:0'`など）．

上の設定を書き下すと，次の`UHD_RFNoC`の設定になります（`"tx-streamers"`が1要素，2チャネルの場合）．新しく書くときは，こちらの形で書いても同じです．

```json
{
    "type": "UHD_RFNoC",
    "args": "addr0=192.168.10.2",
    "timeref": ["internal"],
    "clockref": ["internal"],
    "connections": [
        "0/Replay#0:0 => 0/Radio#0:0",
        "0/Replay#0:1 => 0/Radio#1:0"
    ],
    "radios": [
        { "for": ["0/Radio#0:0"], "tx-args": "", "tx-freq": 2.4e9, "tx-rate": 200e6, "tx-gain": 0, "tx-ant": "", "tx-bw": 200e6 },
        { "for": ["0/Radio#1:0"], "tx-args": "", "tx-freq": 2.4e9, "tx-rate": 200e6, "tx-gain": 0, "tx-ant": "", "tx-bw": 200e6 }
    ],
    "tx-streamers": [
        { "type": "replay", "connect_to": ["0/Replay#0:0", "0/Replay#0:1"] }
    ]
}
```

コントローラは`"streamers": ["USRP_TX0:TX:0"]`になります．デバイス名は変わりません．

`UHD_RFNoC`として動くので，次の点は`UHD_RFNoC`の送信Replayと同じです．

* `"rate"`は，Radioの隣のDUCに設定されます（以前の`USRP_TX_LoopDRAM`は，X310ではDUCを設定していませんでした）．
* 時刻つきの開始（`onTime(t)`）はその時刻に始まります（以前は時刻を無視して，すぐ始めていました）．`SimpleClient.sync()`も使えます．
* サーバーの終了で再生を止めます．
* 領域（DRAMを使っているポート数で割った大きさ）より大きい信号，Replayの語の倍数でない長さの信号は断られます．DRAMへの書き込みが5秒進まないときも断ります（`TX_SIGNAL_REJECTED`）．
* 存在しない`"replay_id"`や`"radio_id"`は，起動時に`[EzSDR] Invalid config: devices.<名前>: `で始まるUHDの例外の文を出して，終了コード1で終わります．
* ログの接頭辞は`[uhd_rfnoc.cpp]`になります．エラーの記録の種類と文面は，`UHD_RFNoC`のReplay送信のものです（`docs/v3.md`の「エラーの通知」）．

信号の長さは，このストリームの全チャネルで同じにします．違うと，そのストリームへの設定は断られ，前の信号が残ります（`TX_SIGNAL_REJECTED`，メッセージは`Replay TX signals must have the same length on all channels: ...`．発生元は，デバイスインターフェイス名が`USRP_TX0`なら`USRP_TX0:TX:0`です）．

Replayが再生している間（開始してから止めるまで．開始が断られたときは再生していません．一時停止（`stopController`）中に送った設定は，再開して元の信号の再生が始まってから処理されるので，長さの違う信号は断られます．長さを変えるときは，一時停止ではなく送信を止めてください）は，再生中の信号と同じ長さへの差し替えだけを受けます．長さが違う設定は断られ（`TX_SIGNAL_REJECTED`，`cannot change the signal length while transmitting (playing N samples, got M); stop the transmission, set the signal, then start it again`），再生中の信号が続きます．長さを変えるには，止める → 設定 → 開始の順にします．同じ長さの差し替えは，書き込みの間は新旧の信号が混ざり，新しい信号は先頭からは始まりません．

## UHD_RFNoC：周波数と利得の変更

実行中に周波数と利得を変えるとき（`setParam`の`tx-freq`，`rx-gain`など．`docs/v3.md`の「実行中に周波数と利得を変える」），対象は`"for"`に，`"radios"`の`"for"`と同じ書き方でRadioのポートを書きます（`{"value": 2.45e9, "for": ["0/Radio#0:0"]}`）．数値だけなら，その向きに設定した全ポートに効きます．
変えられるのは，`"radios"`のうち，その向きの`"tx-freq"`（`"rx-freq"`）を書いた項目の`"for"`に入っているポートです．周波数は，起動時と同じくRadioの周波数だけを合わせます（DDC，DUCの周波数は触りません）．`getParam`のキーは，`"for"`に書いた文字列です．`USRP_TX_LoopDRAM`は，書き下した後の`"radios"`で同じになります．

## UHD_RFNoC：時刻合わせ

`UHD_RFNoC`の時刻合わせ（`set_time_unknown_pps_to_zero`）は，UHDの`set_time_unknown_pps`と同じ手順です．PPSの縁を待ち（最大1.1秒），全mboardの全timekeeperに次の縁で0になるよう書き，1秒待ってmboard間の時刻を比べます（比べるのはmboardのtimekeeperの時刻です．UHDはRadioブロックの時刻を読みます）．`set`はすぐ戻り，`wait_set_time_unknown_pps`が終わりまで待つので，`SimpleClient.sync()`は以前より平均0.5秒（最大1秒）長くかかります．PPSが来ないとき（`"timeref"`が`"external"`でPPSが無い，など）は，約1.1秒後に`DEVICE_EXCEPTION`を記録し，デバイスの時刻は変えません．mboard間の時刻のずれは`DEVICE_ERROR`に記録します．

## UHD_RFNoC：Replayブロックを使った受信

`UHD_RFNoC`デバイスでは，`"rx-streamers"`の`"type"`に`"replay"`を指定すると，受信した信号をいったんUSRP内部のDRAM（Replayブロック）に録ってから，PCへ読み出します．
PCとUSRPの間の帯域（10 GbEで約1.25 GB/s）を超えるサンプリングレートでも，途中が抜けずに受信できます．
`"tx-streamers"`と`"rx-streamers"`の`"type"`を省くと，`"default"`になります．
`UHD_RFNoC`デバイスの設定全体については`changelog/v3.0.17.md`を，設定例は`config_examples/RFNoC_x310_rx_replay.json`を参照してください．

```json
"connections": [
    "0/Replay#0:0 => 0/Radio#0:0",
    "0/Radio#1:0 => 0/Replay#0:1"
],
"tx-streamers": [
    { "type": "replay", "connect_to": ["0/Replay#0:0"] }
],
"rx-streamers": [
    { "type": "replay", "connect_from": ["0/Replay#0:1"] }
]
```

* `"connections"`に，Radioブロックから録音に使うReplayブロックのポートへの接続を書きます．DDCは自動で間に入ります．
* `"connect_from"`には，Radioブロックではなく，録音に使うReplayブロックのポートを指定します．
* `"CyclicRX"`コントローラにはこのストリーマを一つだけ紐づけます．コマンドとクライアントの使い方は`"default"`と同じです．

### 受信の動作

`"default"`では受信し続けている信号から切り出しますが，`"replay"`では受信要求が来るたびにその都度録ります．

1. `N`サンプルの受信要求が来ると，受信開始の時刻（`startReceiveLoop(onTime(t))`の`t`，時刻の指定がなければ0．`t`は0以上の秒数で，負の値は`ValueError`になります）から`alignSize`サンプルの倍数だけ後の時刻のうち，0.1秒以上先で最も早い時刻を選びます．
2. その時刻から`N`サンプルをDRAMに録り，録り終えたらPCへ読み出して返します．

このため，受信した信号の先頭は`"default"`と同じく`alignSize`のグリッドに揃います．
一方で，要求と要求の間の信号は録っていないので，続けて要求しても受信信号はつながりません．また，1回の受信に少なくとも0.1秒と，録る時間および読み出す時間がかかります．

### alignSizeの変更（`"default"`と`"replay"`に共通）

`changeAlignSize`（`CyclicReceiver.changeAlignSize`，`SimpleClient.changeRxAlignSize`）は，受信中にも使えます．

* 受信要求は，サーバーがその要求を受け付けた時点のalignSizeで受けます．変更より前に送った要求は，古いalignSizeで受け（ストリームが続いている間は途切れません．受信を止めて開始し直すと，途中までの要求の残りは再開後のサンプルで埋まります），変更より後に送った要求は新しいalignSizeで受けます．変更の直後に待たずに送っても同じです．
* 変更した後の受信の先頭は，受信開始の時刻から新しいalignSizeの倍数だけ後のグリッドに揃います．そのため，変更の直後の要求は，最大で「古いalignSize＋新しいalignSize」サンプルだけ始まりが遅れます（`"default"`の場合で，先に送った要求がないとき．`"replay"`は旧枠の捨て読みはありませんが，録音の先頭が新しいグリッドへ切り上がるので，やはり遅れることがあります）．
* 受信を止めている間に変更し，そのあとで要求を積んで開始すると，`"default"`では開始の最初の枠から新しいalignSizeで受けます．止めている間に「受信要求，変更，開始」の順に送った場合は，その要求は変更より前に受け付けたものなので古いalignSizeで受けますが，先頭は今までどおり開始時刻t0からです（その次の要求から新しいalignSizeになります）．
* 0は断ります．`COMMAND_REJECTED`（`alignSize of 0; alignSize not changed`）を記録し，alignSizeは前の値のままです（設定JSONの`"alignSize": 0`は，今までどおり4096になります）．
* alignSizeの上限は2^32（4,294,967,296）サンプルです．`"default"`ではさらに，枠のバッファー（チャネル数×alignSize×1サンプルのバイト数）が，メモリーの上限（設定JSONの`"maxReceiveBytes"`．省略時はサーバーを動かしているPCの物理メモリーの半分）以下でなければなりません．超える値は断り，`COMMAND_REJECTED`（`alignSize of N exceeds the limit L; alignSize not changed`）を記録して，前の値を残します．設定JSONの`alignSize`が超えていると，起動時にエラーで止まります．

### 受信要求の大きさの上限

* 受信要求のバッファーは，要求を受け付けた時点でサーバーが確保し，結果を取り出すまで持ち続けます．受け付けてまだ取り出していない要求の合計（全コントローラのチャネル数×サンプル数×1サンプルのバイト数）は，設定JSONの`"maxReceiveBytes"`（省略時はサーバーを動かしているPCの物理メモリーの半分）までです．超える要求は断られます（`'F'`が返り，`COMMAND_REJECTED`の`Receive request too large`を記録します）．結果を取り出すと，その分は空きます．
* 上限（`"maxReceiveBytes"`）は，プロセス全体の，受け付けてまだ取り出していない要求に掛かります．通常の受信の枠のバッファーはコントローラごとに別に確保され，それぞれが上限以下であればよいので，要求と枠の合計は上限を超えることがあります．コンテナのメモリー制限に合わせるときは，その分の余裕を見て`"maxReceiveBytes"`を決めてください．
* 長さ0の受信要求は断られます（`'F'`）．以前は，通常の受信では長さ0の結果が返っていました．
* コンテナのメモリー制限（`docker run --memory`）は見ません．制限を付けて動かすときは，`"maxReceiveBytes"`をその範囲に収めてください．
* 受信結果の取得（`0b00010101`）で，最大数が最小数より小さいとき，または最小数が1024を超えるときは，待たずに結果の数0を返します（`COMMAND_REJECTED`の`Invalid result count`を記録します）．

### 受信結果の取得で永久に待たない

受信結果の取得は，結果がそろうまでサーバーが待ちます（最小数0の取得，Pythonの`tryReceive()`は待たずに返します．`docs/v3.md`の「TCPの接続の決まり」）．次の場合は待つのをやめます．

* 最小数が，受け付けてまだ返していない受信要求の数より多いとき（例：受信要求を送らずに`rx.receiveResponseOnly()`）：待たずに結果の数0を返します．何も取り出しません．`COMMAND_REJECTED`（`Result count exceeds outstanding requests`）を記録します．Pythonクライアントは`RuntimeError`にします（以前は`AssertionError`で，`python -O`では待ち続けていました）．
* 受信が動いていないとき（`initStreaming: false`のまま，または`stopReceiveLoop()`のあと）：すぐに，待っていた要求を各チャネル長さ0の結果で返し，その要求は捨てます．`COMMAND_REJECTED`（`Receive loop is not running`）を記録します．あとで開始しても，捨てた要求の結果は出ません（次の`receive()`は，新しい要求の結果を受け取ります）．開始の命令がまだ実行されていないときは，この場合に当たりません．
* 結果の足りないデバイススレッドに，サンプルが60秒続けて1つも届かないとき（デバイスが応答しない，一時停止中，デバイススレッドの終了など）：60秒で，待っていた要求を長さ0の結果で返し，その要求は捨てます．`RX_ERROR`（`No samples for 60 s while waiting for a receive result`）を記録します．60秒は取得を呼んでから数え，サンプルが届くたびに数え直します．Replayの受信では，録音の間は進んでいると数えます．
* 長さ0の結果は，Pythonクライアントでは形が`(チャネル数, 0)`の配列で，`errors`の方針（`"warn"`は警告，`"raise"`は`EzSDRError`）に従います．60秒は固定で，設定JSONでは変えられません．
* 最小数が2以上で一部だけそろっているときは，そろっている分は中身つきで返し，残りを長さ0で返します（結果の数は最小数）．
* 捨てた要求のバッファーは，デバイススレッドが次に回ったときに手放し，`"maxReceiveBytes"`の合計から引かれます．一時停止中や終了したスレッドでは，再開まで（または最後まで）残ります．
* 受信要求がメモリーの上限（`"maxReceiveBytes"`）で断られそうなときは，ほかのCyclicRXコントローラの捨てた要求の分も先に手放してから判定します．

### 制限

* 録れる長さ`N`は，Replayブロックのメモリ（USRP X310では1 GiB）を，使っているポートの数で等分した大きさから，DDCのpre-roll（下記）を引き，Replayの語（X310では8 byte，sc16で2サンプル）の単位に切り下げた値までです．たとえば送信と受信でポートを一つずつ使うと領域は512 MiB，つまり134,217,728サンプルなので，DDCがつながっていれば受信できるのは134,216,704サンプル，DDCが無ければ134,217,728サンプルです．これを超える受信要求は断られます（`'F'`が返ります）．
* `N`が語の倍数でなくてもかまいません．サーバーは語の倍数に切り上げて録り，余りは捨てるので，返るのは要求どおり`N`サンプルです．
* DDCがつながっているときは，DDCがバーストの終わりごとにリセットされて録り始めに過渡応答が出るので，グリッドの時刻より1024サンプル（DDCの出力側）早く録り始め，その分は捨てます．返る信号の先頭はグリッドの時刻のままです．この分だけ，録る時間と領域を使います．
* Replayを使った送信（`"tx-streamers"`の`"replay"`）の信号の長さは，全チャネルで同じにします．違うと，そのストリーマへの設定は断られ，前の信号が残ります（`TX_SIGNAL_REJECTED`，メッセージは`Replay TX signals must have the same length on all channels: ...`）．Replayが再生している間（止めるまで．一時停止中に送った設定も，再開のあとで断られます）は，再生中の信号と同じ長さへの差し替えだけを受けます．長さが違う設定は断られ（`TX_SIGNAL_REJECTED`，`cannot change the signal length while transmitting (playing N samples, got M); stop the transmission, set the signal, then start it again`），再生中の信号が続きます．長さを変えるには，止める → 設定 → 開始の順にします．同じ長さの差し替えは，書き込みの間は新旧の信号が混ざり，新しい信号は先頭からは始まりません．書き込みが終わったあとは新しい信号だけになります（Pythonクライアントの既定`errors="warn"`では，命令は書き込みが終わるまで戻ります．`errors="ignore"`では待たずに戻ります）．送信の停止が失敗したときは，再生が残っているかもしれないので，長さの違う設定は断られ続けます．もう一度「開始 → 停止」を送り，停止が成功してから設定し直してください（コントローラは停止が失敗しても止まった扱いにするので，停止だけを送り直してもデバイスに届きません）．また，長さは，Replayの語の倍数にします（X310では8 byte，sc16で2サンプルの倍数）．倍数でない信号は，繰り返しの周期が変わらないよう詰め物をせず，断られます（理由はサーバーの標準出力に表示されます）．断られたり失敗したりしたことは，種類`TX_SIGNAL_REJECTED`でエラーエラーログに記録され，Pythonクライアントで確かめられます（下記「エラーの記録」）．ただし，断られ方は二通りあります．(a) 長さの不揃いと，再生中の長さの違う設定は，デバイスに渡す前にサーバーが断るので，前の信号が残り，止めて開始すればその信号がまた送られます．(b) 領域より大きい，語の倍数でない，DRAMへの書き込みの失敗は，デバイスの側で前の信号を無効にするので，次の送信開始では何も送信しません（このときも`TX_SIGNAL_REJECTED`が記録されます）．前に設定した信号も送信されません．(b)のとき，すでに始まっている送信は止まりません（次の開始だけが何もしません）．元に戻すには，送信を止めてから正しい信号を設定し，開始し直します（送信中は，再生中の信号と同じ長さの信号だけをその場で書き換えます．長さが違う設定は断られます）．また，信号をDRAMに録る処理は，録音バッファを空にするのに合計5秒より長くかかったとき，または録音が5秒間まったく進まないときに失敗します．
* Replayを使うストリーマー（送信と受信）では，`"srvfmt"`は`"ComplexFloat32"`（既定），`"devfmt"`は`"ComplexInt16"`（既定）に限ります．それ以外を指定すると，起動時に断られます．
* 録音や読み出しに失敗した場合（radioのoverrun，タイムアウトなど），その受信結果は各チャネルとも長さ0で返ります．理由はEz-SDRサーバーの標準出力に表示され，同じ理由が種類`CAPTURE_FAILED`（発生元はストリーマ名，例：`USRP0:RX:0`）でエラーのエラーログにも記録されます．（受信が動いていない，またはサンプルが届かないために取得を諦めたときも，同じ長さ0の結果で返りますが，これは`CAPTURE_FAILED`ではなく，上の「受信結果の取得で永久に待たない」に書いた記録（発生元はコントローラ名）になります．）
* Replayブロックを使った送信（`"tx-streamers"`の`"replay"`）と，同じReplayブロックで併用できます．ただし，USRP X310のReplayブロックのポートは2つなので，送信と受信で合わせて2チャネルまでです．

## 受信の開始に間に合わなかったとき

`startReceiveLoop(onTime(t0))`の命令が`t0`に間に合わなかったとき（late command），`UHD_RFNoC`の`"default"`受信と`MultiUSRP`の受信は，受信を自動で始め直します．

* 始まる時刻は`t1 = t0 + k × alignSize サンプル`です（`k`は1以上の整数）．`t1`以降に返る受信結果の先頭は，`t0`を原点とする`alignSize`のグリッドに乗ります．`t0`から周期`alignSize`で始めた送信との位置関係は，間に合った場合と同じです．ただし，`t0`ちょうどからのサンプルは得られません．
* `startReceiveLoop()`を呼び直す必要はありません．`t1`より前に出した受信要求は捨てられず，`t1`以降のデータで満たされます．ただし，`t1`までが60秒より長いとき（`alignSize`÷サンプルレートが長い設定など）は，`t1`より前に「受信結果の取得で永久に待たない」の60秒の期限が来て，その取得は長さ0で返ります（`onTime`で60秒より先の時刻を指定して開始し，すぐ取得したときと同じです）．このときは，コントローラ名を発生元に`RX_ERROR`（`No samples for 60 s while waiting for a receive result`）が記録されます．
* 始め直す余裕は0.1秒から始め，再び間に合わなかったときは2倍にします．設定項目はありません．
* `t1`までの時間は，検出に0.1秒以内，止めて捨てるのにストリーマー1本あたり0.1〜0.2秒，余裕0.1秒，グリッドへの切り上げ（最大`alignSize`÷サンプルレート秒）を足したものです．`alignSize`÷サンプルレートが長い設定では，切り上げの分が支配的になります．
* 受信が実際に始まったとき（そのコントローラのスレッドの全ストリーマーが，同じ試行で最初のサンプルを受け取ったとき）に，種類`RX_LATE_COMMAND`を1件記録します（発生元はコントローラ名）．実測の最初のサンプルの時刻が予約した時刻と違うときは，文面の最後に`; the first sample was at tick N, not the reserved tick M`が付きます．文面の例：`late command: could not start at t0=0.500000000 s; started at t1=2.731520000 s (t0 + 108961 x 4096 samples, attempt 1)`．途中で再び間に合わなかった試行は，記録せずサーバーの標準出力にだけ出します．エラーエラーログは，種類・発生元・メッセージ（文面．`reportf`で作った文面は先頭1023バイトまで，C++の例外のように直接記録される文面は全文）が全部同じものだけを1件にまとめるので，成功の記録と諦めた記録は別の記録として読めます．
* 5回予約し直しても始まらない，または予約し直す処理が失敗したときは，受信を止めたままにして，`RX_LATE_COMMAND`を発生元＝コントローラ名で記録します．待っている受信要求と，その後の受信要求には，長さ0の結果を返します．`stopReceiveLoop()`の後に`startReceiveLoop(...)`を呼べば元に戻ります．止めずに`startReceiveLoop()`だけを呼んでも何も起きません．諦めた時点で待っていた受信要求は，その後に`stopReceiveLoop()`と`startReceiveLoop()`を呼んでも，長さ0で返ります（新しい受信のデータでは満たされません）．諦めるときは，同じコントローラのスレッドの全ストリーマーを止めます（止められなかったときは，記録の文面がそう書きます．`HackRF`のように停止の結果を返さない受信器が同じスレッドにあるときは，「stop requested (result unknown ...)」と書き，停止したとは断言しません）．
* 一つのコントローラに複数のストリーマーがあるとき：
    * `"singleThread": true`なら，一つでも間に合わなかった時点で，そのコントローラの全ストリーマーを同じ`t1`に始め直します．同じ受信結果の中の全チャネルは同じ時刻から始まります．
    * 既定（ストリーマーごとにスレッド）では，間に合わなかったストリーマーだけが`t1`に移ります．どのストリーマーもグリッドは保ちますが，同じ受信結果の中のストリーマー間で枠が一致するとは限りません（もともとこの構成には，その保証がありません）．枠を揃えたいときは`"singleThread": true`にしてください．
* 始め直せるのは，同じコントローラのスレッドの全ストリーマーが，`UHD_RFNoC`の`"default"`受信か`MultiUSRP`の受信で，刻みのレートと，`alignSize`サンプルあたりの刻みの数（刻みのレートが出力のサンプルレートの整数倍であること）が等しいときだけです．サンプルレートの違うストリーマーを一つの`"singleThread": true`のコントローラに入れた場合，`HackRF`など始め直せない受信器が同じスレッドにある場合，`MultiUSRP`で刻みのレートが出力のレートの整数倍でない場合は，共通の時刻を決められないので，予約し直さず，上の「5回予約し直しても始まらない」のときと同じ形で諦めます．`MultiUSRP`の刻みのレートと時刻は，そのチャネルのマザーボードのものを使います．
* 共通の時刻の確認の限界：
    * 複数台のデバイスのストリーマーを一つの`"singleThread": true`のコントローラに入れるときは，デバイスの時刻の原点が共通である必要があります（PPSで時刻を同期してください）．原点が違うと，同じ`k`でも実際の開始時刻は揃いません．
    * `UHD_RFNoC`は，時刻をマザーボード0のtimekeeper 0から読みます．
    * `MultiUSRP`は，デュアルレートのX440などでは，UHDが先頭のRadioのレートを返すので，別のレートのRadioを使うチャネルは，整数比でないとして諦めるか，（推測ですが）誤った`t1`を計算することがあります．デュアルレートには対応しません．
    * 予約し直しは，コードを読んで確かめたもので，単一レートのX310クラスのデバイスだけが対象です．実機で動かしたものではありません．ほかのデバイスでは，諦めるか，（推測ですが）誤った`t1`を計算することがあります．
* 諦めたときの失敗は，受信要求ごとに全スレッドで共有します．諦めたスレッドが失敗にした要求は，ほかのスレッドが成功で完了していても，全チャネルを長さ0で返します．諦めるのと同時に届いた受信要求は，失敗になることも成功になることもあります（どちらになっても，一つの応答の中では全チャネルが揃います）．
* 再予約のために止めるとき，旧データの捨て読みは，本当のタイムアウトまで読みますが，経過時間1秒と10000回を上限にします．上限で抜けると旧データが残るので，予約し直さずに諦めます（記録の文面にその旨が入ります）．利用者の`stopReceiveLoop()`，一時停止，終了のときの捨て読みは，経過時間の上限を付けず，本当のタイムアウトまで読みます（10000回の上限だけ）．サーバーの標準出力の`stop completed ...`の行には，終わった理由が`ended by timeout`／`count limit`／`time limit`で出ます（`time limit`が出るのは再予約のための停止だけです）．
* `stopReceiveLoop()`と`startReceiveLoop()`をまたいだ受信要求は，前後のデータが混ざることがあります（従来どおり）．
* 時刻なしの`startReceiveLoop()`は影響を受けません．
* 前の`startReceiveLoop`のlate通知が遅れて届いても，その時点のデバイスの時刻が今の予約の時刻より前なら無視します．
* Pythonクライアントの`errors="warn"`（既定）では，次の自動の確認で`EzSDRWarning`が出ますが，受信結果はそのまま返ります．`errors="raise"`では，次の自動の確認をした呼び出しが`EzSDRError`を出します．それが`receive()`なら，その回の受信結果は捨てられます（`RX_OVERFLOW`と同じ挙動です）．受信はグリッドの上で続いているので，例外を受けてから`receive()`を呼び直してください．
* overflowの後のグリッドのずれは，この仕組みでは直しません．

## エラーの記録

`UHD_RFNoC`と`MultiUSRP`のエラーは，サーバーの標準出力に加えて，サーバーのエラーエラーログに記録されます．Pythonクライアントでは，`EzSDRClient(..., errors="raise")`で例外にでき，`fetchErrors()`で記録を読めます．記録の発生元（source）は，デバイス全体のエラーではデバイス名（例：`USRP0`），ストリーマーのエラーでは`USRP0:TX:0`の形のストリーマー名です．

| 種類 | 記録される場面 |
|---|---|
| `DEVICE_EXCEPTION` | UHDの例外などをサーバーが止めたとき（`setParam`，`getParam`，PPSによる時刻合わせ，`default`の送受信，時刻の設定など）．サーバーは落ちず，その操作だけが失敗します |
| `TX_SIGNAL_REJECTED` | `UHD_RFNoC`のReplay送信で信号が断られた，またはDRAMへの書き込みに失敗した |
| `TX_SEND_FAILED` | `default`の送信で`send`が0サンプルを返した |
| `TX_UNDERFLOW`，`TX_SEQ_ERROR`，`TX_TIME_ERROR` | `UHD_RFNoC`のReplay送信の非同期の通知，および`UHD_RFNoC`と`MultiUSRP`の`default`送信の非同期の通知（待たずに，前に読んでから10 ms以上たったときと，burstの終わりに読みます．通知は最大10 ms程度遅れて記録されます．1回に読むのは1024件までで，最後に読んだあとの通知は次に読むときまで記録されません）．発生元は，RFNoCのデバイスではストリーマー名です．RFNoCでない`MultiUSRP`のデバイス（B2xxなど）は，キューをデバイスの全TXストリーマーが共有するので，発生元がデバイス単位の`USRP0:TX`で，文面に`(channel N)`（デバイスのチャネル番号）が付きます |
| `RX_OVERFLOW` | `default`の受信でoverflowが起きた．連続して起きたときは1件にまとめ，件数を増やします |
| `RX_LATE_COMMAND` | 受信の開始時刻に間に合わなかったが，グリッドの上の別の時刻から受信が始まった（始まったときに1件）．または，5回予約し直しても始まらない，予約し直せない構成だった，予約し直す処理が失敗したために受信を止めた（受信要求には長さ0の結果を返す）．どちらも発生元はコントローラ名．下記「受信の開始に間に合わなかったとき」 |
| `DEVICE_ERROR` | `UHD_RFNoC`のReplay送信，および`default`送信で，想定外の非同期の送信イベントが届いた（`default`送信の文面は`unexpected asynchronous transmit event`） |
| `RX_ERROR` | 上記以外の受信エラー（timeoutは記録しません） |
| `CAPTURE_FAILED` | `UHD_RFNoC`のReplay受信で，録音や読み出しに失敗した，または要求（サンプル数，alignSize）が断られた．理由はメッセージに入り，発生元はストリーマー名です |
| `COMMAND_REJECTED` | デバイスが対応していない問い合わせ（`query`）を受けた．応答は返りません |
