# Ez-SDRにおけるUSRPについて

現在のEz-SDRでは，USRPを制御するために以下の`MultiUSRP`と`UHD_RFNoC`という2つのデバイスインターフェイスを定義しています．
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
`"USRP_TX_LoopDRAM"`は，このReplayBlockで信号を繰り返し送信するための設定形式です．
**起動すると，`UHD_RFNoC`の送信Replay（`"tx-streamers"`の`"replay"`）の設定に書き換えられ，`UHD_RFNoC`として動作します．** 設定JSONはそのまま使えます．コントローラの`"streamers"`も`"<デバイス名>:<番号>"`のままで動作します（書き換え時に`"<デバイス名>:TX:<番号>"`に変換されます）．
起動時には，書き換え後の`UHD_RFNoC`の設定が標準出力に出力されます．`UHD_RFNoC`の設定に移行したいときは，その出力を保存してください．

設定JSONの記述は以下の通りです（全体は`config_examples/x310_UBX_DRAM_TX2x1_v3.json`と`config_examples/x310_UBX_DRAM_TX1x2_v3.json`）．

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
* `"tx-streamers"`：要素ごとに一つのストリームが作られます．要素内の配列はチャネルごとの値で，`"radio_id"`と同じ長さにします（`"tx_args"`以外を省略した場合は，`"radio_id"`が1要素のときだけ既定値になります）．
  * `"radio_id"`，`"radio_ch"`，`"replay_id"`，`"replay_ch"`：このチャネルを`0/Replay#<replay_id>:<replay_ch>`から`0/Radio#<radio_id>:<radio_ch>`へ接続します（既定値は0）．
  * `"tx_args"`，`"freq"`，`"rate"`，`"gain"`，`"ant"`，`"bw"`：それぞれ`UHD_RFNoC`の`"radios"`の`"tx-args"`，`"tx-freq"`，`"tx-rate"`，`"tx-gain"`，`"tx-ant"`，`"tx-bw"`に対応します．`"freq"`がないか負のチャネルと，同じストリーム内でそれより後ろのチャネルには，Radioの設定を行いません（起動時に警告が出力されます）．

これをコントローラに紐づけるときは，`"<デバイスインターフェイス名>:<番号>"`の形式で指定します（例：`"USRP_TX0:0"`）．番号は`"tx-streamers"`の何番目かを表します．名前だけ（`"USRP_TX0"`）や`"USRP_TX0:TX:0"`の形式で指定すると，起動時に拒否されます（`use 'USRP_TX0:0'`など）．

上の設定を書き換えると，次の`UHD_RFNoC`の設定になります（`"tx-streamers"`が1要素，2チャネルの場合）．新しく記述するときは，こちらの形式で書いても同じです．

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

`UHD_RFNoC`として動作するため，以下の点は`UHD_RFNoC`の送信Replayと同じです．

* `"rate"`は，Radioの隣のDUCに設定されます（以前の`USRP_TX_LoopDRAM`は，X310ではDUCを設定していませんでした）．
* 時刻付きの開始（`onTime(t)`）はその時刻に開始します（以前は時刻を無視してすぐに開始していました）．`SimpleClient.sync()`も使えます．
* サーバーが終了すると再生を停止します．
* 領域（DRAMを使っているポート数で割った大きさ）より大きい信号や，Replayのワードの倍数でない長さの信号は拒否されます．DRAMへの書き込みが5秒進まないときも拒否されます（`TX_SIGNAL_REJECTED`）．
* 存在しない`"replay_id"`や`"radio_id"`を指定すると，起動時に`[EzSDR] Invalid config: devices.<名前>: `で始まるUHDの例外メッセージを出力して，終了コード1で終了します．
* ログの接頭辞は`[uhd_rfnoc.cpp]`になります．記録されるエラーの種類とメッセージは，`UHD_RFNoC`のReplay送信のものです（`docs/v3.md`の「エラーの通知」）．

信号の長さは，このストリームの全チャネルで同じにします．長さが異なる場合，そのストリームへの設定は拒否され，前の信号が残ります（`TX_SIGNAL_REJECTED`，メッセージは`Replay TX signals must have the same length on all channels: ...`）．発生元は，デバイスインターフェイス名が`USRP_TX0`であれば`USRP_TX0:TX:0`です．

Replayの再生中（開始してから停止するまで）は，再生中の信号と同じ長さへの差し替えだけを受け付けます．開始が拒否されたときは再生していません．長さが違う設定は拒否され（`TX_SIGNAL_REJECTED`，`cannot change the signal length while transmitting (playing N samples, got M); stop the transmission, set the signal, then start it again`），再生中の信号が続きます．長さを変えるには，停止 → 設定 → 開始の順で行います．一時停止（`stopController`）中に送った設定は，再開して元の信号の再生が始まってから処理されるため，長さの違う信号は拒否されます．長さを変えるときは，一時停止ではなく送信を停止してください．同じ長さの差し替えでは，書き込みの間は新旧の信号が混ざり，新しい信号は先頭からは始まりません．

## UHD_RFNoC：周波数と利得の変更

実行中に周波数と利得を変更するとき（`setParam`の`tx-freq`，`rx-gain`など．`docs/v3.md`の「実行中に周波数と利得を変える」），対象のRadioのポートは，`"radios"`の`"for"`と同じ書き方で`"for"`に指定します（`{"value": 2.45e9, "for": ["0/Radio#0:0"]}`）．数値だけを指定した場合は，その向きに設定した全ポートに適用されます．
変更できるのは，`"radios"`のうち，その向きの`"tx-freq"`（`"rx-freq"`）を指定した項目の`"for"`に含まれるポートです．周波数は，起動時と同じくRadioの周波数だけを設定します（DDC，DUCの周波数は変更しません）．`getParam`のキーは，`"for"`に指定した文字列です．`USRP_TX_LoopDRAM`でも，書き換え後の`"radios"`について同じです．

## UHD_RFNoC：時刻合わせ

`UHD_RFNoC`の時刻合わせ（`set_time_unknown_pps_to_zero`）は，UHDの`set_time_unknown_pps`と同じ手順で行われます．PPSのエッジを待ち（最大1.1秒），全mboardの全timekeeperに次のエッジで0になるよう書き込み，1秒待ってからmboard間の時刻を比較します（比較するのはmboardのtimekeeperの時刻です．UHDはRadioブロックの時刻を読みます）．`set`はすぐに戻り，`wait_set_time_unknown_pps`が完了まで待つため，`SimpleClient.sync()`は以前より平均0.5秒（最大1秒）長くかかります．PPSが来ないとき（`"timeref"`が`"external"`でPPSがない場合など）は，約1.1秒後に`DEVICE_EXCEPTION`を記録し，デバイスの時刻は変更しません．mboard間の時刻のずれは`DEVICE_ERROR`に記録します．

## UHD_RFNoC：Replayブロックを使った受信

`UHD_RFNoC`デバイスで`"rx-streamers"`の`"type"`に`"replay"`を指定すると，受信信号をいったんUSRP内部のDRAM（Replayブロック）にキャプチャしてからPCへ読み出します．
PCとUSRPの間の帯域（10 GbEで約1.25 GB/s）を超えるサンプリングレートでも，途中が抜けずに受信できます．
`"tx-streamers"`と`"rx-streamers"`の`"type"`を省略すると，`"default"`になります．
`UHD_RFNoC`デバイスの設定全体は`changelog/v3.0.17.md`，設定例は`config_examples/RFNoC_x310_rx_replay.json`を参照してください．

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

* `"connections"`には，Radioブロックからキャプチャに使うReplayブロックのポートへの接続を記述します．DDCは自動で間に挿入されます．
* `"connect_from"`には，Radioブロックではなく，キャプチャに使うReplayブロックのポートを指定します．
* `"CyclicRX"`コントローラには，このストリーマを一つだけ紐づけます．コマンドとクライアントの使い方は`"default"`と同じです．

### 受信の動作

`"default"`では連続受信している信号から切り出しますが，`"replay"`では受信要求が来るたびにその都度キャプチャします．

1. `N`サンプルの受信要求が来ると，受信開始時刻から`alignSize`サンプルの倍数だけ後の時刻のうち，0.1秒以上先で最も早い時刻を選びます．受信開始時刻は`startReceiveLoop(onTime(t))`の`t`（時刻の指定がなければ0）であり，`t`は0以上の秒数です（負の値は`ValueError`になります）．
2. その時刻から`N`サンプルをDRAMにキャプチャし，キャプチャし終えてからPCへ読み出して返します．

このため，受信信号の先頭は`"default"`と同様に`alignSize`のグリッドに揃います．
一方で，要求と要求の間の信号はキャプチャしていないため，続けて要求しても受信信号はつながりません．また，1回の受信に少なくとも0.1秒と，キャプチャする時間および読み出す時間がかかります．

### alignSizeの変更（`"default"`と`"replay"`に共通）

`changeAlignSize`（`CyclicReceiver.changeAlignSize`，`SimpleClient.changeRxAlignSize`）は，受信中にも使えます．

* 受信要求は，サーバーがその要求を受け付けた時点のalignSizeで受信します．変更より前に送った要求は古いalignSizeで，変更より後に送った要求は新しいalignSizeで受信します（変更の直後に待たずに送っても同じです）．変更より前に送った要求は，ストリームが続いている間は途切れません．受信を停止して開始し直すと，途中までの要求の残りは再開後のサンプルで埋まります．
* 変更後の受信の先頭は，受信開始時刻から新しいalignSizeの倍数だけ後のグリッドに揃います．そのため，変更直後の要求は開始が遅れることがあります．`"default"`で先に送った要求がない場合，遅れは最大で「古いalignSize＋新しいalignSize」サンプルです．`"replay"`では旧枠の捨て読みはありませんが，キャプチャの先頭が新しいグリッドへ切り上がるため，やはり遅れることがあります．
* 受信を停止している間にalignSizeを変更し，その後で受信要求を送ってから開始すると，`"default"`では開始の最初の枠から新しいalignSizeで受信します．一方，停止中に「受信要求，変更，開始」の順に送った場合は，変更より前に受け付けた要求なので古いalignSizeで受信しますが，先頭は従来どおり開始時刻t0からです（その次の要求から新しいalignSizeになります）．
* 0は拒否され，`COMMAND_REJECTED`（`alignSize of 0; alignSize not changed`）が記録されます．alignSizeは前の値のままです（設定JSONの`"alignSize": 0`は，従来どおり4096になります）．
* alignSizeの上限は2^32（4,294,967,296）サンプルです．`"default"`ではさらに，枠のバッファ（チャネル数×alignSize×1サンプルのバイト数）がメモリ上限以下でなければなりません（設定JSONの`"maxReceiveBytes"`．省略時はサーバーを動かしているPCの物理メモリの半分）．上限を超える値は拒否され，`COMMAND_REJECTED`（`alignSize of N exceeds the limit L; alignSize not changed`）が記録されて前の値が維持されます．設定JSONの`alignSize`が上限を超えている場合は，起動時にエラーで停止します．

### 受信要求の大きさの上限

* 受信要求のバッファは，要求を受け付けた時点でサーバーが確保し，結果を取り出すまで保持します．受付済みで未取得の要求の合計（全コントローラのチャネル数×サンプル数×1サンプルのバイト数）は，設定JSONの`"maxReceiveBytes"`（省略時はサーバーを動かしているPCの物理メモリの半分）までです．これを超える要求は拒否されます（`'F'`が返り，`COMMAND_REJECTED`の`Receive request too large`が記録されます）．結果を取り出すと，その分が空きます．
* 上限（`"maxReceiveBytes"`）は，プロセス全体の受付済みで未取得の要求に適用されます．通常受信の枠のバッファはコントローラごとに別個に確保され，それぞれが上限以下であればよいため，要求と枠の合計は上限を超えることがあります．コンテナのメモリ制限に合わせるときは，その分の余裕を見込んで`"maxReceiveBytes"`を設定してください．
* 長さ0の受信要求は拒否されます（`'F'`）．以前は，通常受信では長さ0の結果が返っていました．
* コンテナのメモリ制限（`docker run --memory`）は参照しません．制限を付けて動かすときは，`"maxReceiveBytes"`をその範囲に収めてください．
* 受信結果の取得（`0b00010101`）で，最大数が最小数より小さいとき，または最小数が1024を超えるときは，待たずに結果数0を返します（`COMMAND_REJECTED`の`Invalid result count`が記録されます）．

### 受信結果の取得で永久に待たない

受信結果の取得では，結果がそろうまでサーバーが待ちます（最小数0の取得，Pythonの`tryReceive()`は待たずに返ります．`docs/v3.md`の「TCPの接続の決まり」）．ただし，次の場合は待機を打ち切ります．

* 最小数が受付済みで未返却の受信要求数より多いとき（例：受信要求を送らずに`rx.receiveResponseOnly()`）：待たずに結果数0を返し，何も取り出しません．`COMMAND_REJECTED`（`Result count exceeds outstanding requests`）が記録され，Pythonクライアントでは`RuntimeError`になります（以前は`AssertionError`で，`python -O`では待ち続けていました）．
* 受信が動作していないとき（`initStreaming: false`のまま，または`stopReceiveLoop()`の後）：直ちに，待機中の要求に対して各チャネル長さ0の結果を返し，その要求を破棄します．`COMMAND_REJECTED`（`Receive loop is not running`）が記録されます．後から開始しても，破棄した要求の結果は返りません（次の`receive()`は新しい要求の結果を受け取ります）．なお，開始の命令がまだ実行されていないときは，このケースに該当しません．
* 結果が足りないデバイススレッドにサンプルが60秒続けて1つも届かないとき（デバイスの無応答，一時停止中，デバイススレッドの終了など）：60秒経過した時点で，待機中の要求に対して長さ0の結果を返し，その要求を破棄します．`RX_ERROR`（`No samples for 60 s while waiting for a receive result`）が記録されます．60秒の計測は取得を呼んでから始まり，サンプルが届くたびにリセットされます．Replayの受信では，キャプチャの間は進んでいるとみなします．
* 長さ0の結果は，Pythonクライアントでは形状が`(チャネル数, 0)`の配列となり，`errors`の方針（`"warn"`は警告，`"raise"`は`EzSDRError`）に従います．60秒は固定で，設定JSONでは変更できません．
* 最小数が2以上で一部だけそろっているときは，そろっている分はデータ付きで，残りは長さ0で返します（結果数は最小数）．
* 破棄した要求のバッファは，デバイススレッドの次の処理タイミングで解放され，`"maxReceiveBytes"`の合計から差し引かれます．一時停止中や終了したスレッドでは，再開まで（または最後まで）残ります．
* 受信要求がメモリ上限（`"maxReceiveBytes"`）で拒否されそうなときは，ほかのCyclicRXコントローラで破棄した要求の分も先に解放してから判定します．

### 制限

* キャプチャできる長さ`N`は，Replayブロックのメモリ（USRP X310では1 GiB）を使用中のポート数で等分した容量からDDCのpre-roll（下記）を引き，Replayのワード（X310では8 byte，sc16で2サンプル）単位に切り下げた値までです．たとえば送信と受信でポートを一つずつ使うと領域は512 MiB（134,217,728サンプル）になるため，受信できるのはDDCがつながっていれば134,216,704サンプル，DDCがなければ134,217,728サンプルです．これを超える受信要求は拒否されます（`'F'`が返ります）．
* `N`がワードの倍数でなくてもかまいません．サーバーはワードの倍数に切り上げてキャプチャし，余りは破棄するため，返ってくるのは要求どおり`N`サンプルです．
* DDCがつながっているときは，バースト終了ごとにDDCがリセットされてキャプチャの始めに過渡応答が出るため，グリッド時刻より1024サンプル（DDCの出力側）早くキャプチャを始め，その分を破棄します．返る信号の先頭はグリッド時刻のままです．この分だけキャプチャする時間と領域を使います．
* Replayを使った送信（`"tx-streamers"`の`"replay"`）では，信号の長さを全チャネルで同じにし，さらにReplayのワードの倍数にします（X310では8 byte，sc16で2サンプルの倍数）．チャネル間で長さが異なると，そのストリーマへの設定は拒否されて前の信号が残ります（`TX_SIGNAL_REJECTED`，メッセージは`Replay TX signals must have the same length on all channels: ...`）．ワードの倍数でない信号は，繰り返し周期が変わらないようパディングせず拒否されます（理由はサーバーの標準出力に表示されます）．Replayが再生している間（停止するまで．一時停止中に送った設定も再開後に拒否されます）は，再生中の信号と同じ長さへの差し替えだけを受け付けます．長さが違う設定は拒否され（`TX_SIGNAL_REJECTED`，`cannot change the signal length while transmitting (playing N samples, got M); stop the transmission, set the signal, then start it again`），再生中の信号が続きます．長さを変えるには，停止 → 設定 → 開始の順で行います．同じ長さへの差し替えでは，書き込み中は新旧の信号が混ざり，新しい信号は先頭からは始まりません．書き込みが終わった後は新しい信号だけになります（Pythonクライアントの既定`errors="warn"`では，命令は書き込みが終わるまで戻りません．`errors="ignore"`では待たずに戻ります）．送信の停止に失敗したときは再生が残っている可能性があるため，長さが違う設定は拒否され続けます．その場合は，もう一度「開始 → 停止」を送り，停止が成功してから設定し直してください（コントローラは停止に失敗しても停止した扱いにするため，停止だけを送り直してもデバイスに届きません）．設定の拒否や失敗は種類`TX_SIGNAL_REJECTED`でエラーログに記録され，Pythonクライアントから確認できます（下記「エラーの記録」）．ただし，拒否されたときの挙動は二通りあります．(a) チャネル間の長さの不揃いと，再生中の長さが違う設定は，デバイスに渡す前にサーバーが拒否するため，前の信号が残り，停止して開始すればその信号がまた送信されます．(b) 領域より大きい，ワードの倍数でない，またはDRAMへの書き込みに失敗した場合は，デバイス側で前の信号を無効にするため，次の送信開始では何も送信しません（このときも`TX_SIGNAL_REJECTED`が記録されます）．前に設定した信号も送信されません．(b)の場合でも，すでに始まっている送信は止まりません（次の開始だけが何もしません）．元に戻すには，送信を停止してから正しい信号を設定し，開始し直します（送信中は再生中の信号と同じ長さの信号だけをその場で書き換え，長さが違う設定は拒否されます）．また，信号をDRAMにキャプチャする処理は，キャプチャ用のバッファを空にするのに合計5秒より長くかかったとき，またはキャプチャが5秒間まったく進まないときに失敗します．
* Replayを使うストリーマ（送信と受信）では，`"srvfmt"`は`"ComplexFloat32"`（既定），`"devfmt"`は`"ComplexInt16"`（既定）に限ります．それ以外を指定すると，起動時に拒否されます．
* キャプチャや読み出しに失敗した場合（radioのoverrun，タイムアウトなど），その受信結果は各チャネルとも長さ0で返ります．理由はEz-SDRサーバーの標準出力に表示され，同じ理由が種類`CAPTURE_FAILED`（発生元はストリーマ名，例：`USRP0:RX:0`）でエラーログにも記録されます．なお，受信が動作していない，またはサンプルが届かないために取得を打ち切ったときも同じ長さ0の結果が返りますが，これは`CAPTURE_FAILED`ではなく，上の「受信結果の取得で永久に待たない」に記載した記録（発生元はコントローラ名）になります．
* Replayブロックを使った送信（`"tx-streamers"`の`"replay"`）と，同じReplayブロック上で併用できます．ただし，USRP X310のReplayブロックのポートは2つなので，送信と受信で合わせて2チャネルまでです．

## 受信の開始に間に合わなかったとき

`startReceiveLoop(onTime(t0))`の命令が`t0`に間に合わなかったとき（late command），`UHD_RFNoC`の`"default"`受信と`MultiUSRP`の受信では，受信を自動で開始し直します．

* 始まる時刻は`t1 = t0 + k × alignSize サンプル`（`k`は1以上の整数）です．`t1`以降に返る受信結果の先頭は，`t0`を原点とする`alignSize`のグリッドに乗ります．`t0`から周期`alignSize`で始めた送信との位置関係は，間に合った場合と同じです．ただし，`t0`ちょうどからのサンプルは得られません．
* `startReceiveLoop()`を呼び直す必要はありません．`t1`より前に出した受信要求は破棄されず，`t1`以降のデータで満たされます．ただし，`alignSize`÷サンプルレートが長い設定などで`t1`までが60秒より長いときは，`t1`より前に「受信結果の取得で永久に待たない」の60秒の期限が来て，その取得は長さ0で返ります．これは`onTime`で60秒より先の時刻を指定して開始し，すぐ取得したときと同じです．このとき，コントローラ名を発生元として`RX_ERROR`（`No samples for 60 s while waiting for a receive result`）が記録されます．
* 予約し直した試行で，実測の最初のサンプルの刻みが予約の刻みより遅れていたとき（`UHD_RFNoC`の`"default"`受信で，1本のストリーマーに複数のチャネルをまとめ，開始に遅刻させたときに起きることがあります），次のグリッドの点（`t0 + k × alignSize サンプル`）まで読み捨ててから受信結果に入れます．遅れは刻み÷1サンプルあたりの刻みでサンプル数に直し，そのスレッドの全ストリーマーの遅れの最大値以上で最小の`alignSize`の倍数を共通の新しい開始とします．各ストリーマーは，その開始までのサンプルを最初のサンプルから捨てます．共通の開始は，最も遅く届いたストリーマーの最初のサンプルから，さらに`alignSize`サンプル未満の範囲でグリッドにそろえた位置です（予約した開始からの遅れ`M`は，`alignSize`を超えることがあります）．捨てたときは，上の`RX_LATE_COMMAND`の記録の末尾に`; moved to tick X (+M samples)`が付きます（`M`は予約した開始から新しい開始までのサンプル数，`X`はその刻み）．実際に捨てるストリーマーが一つも無いとき（遅れがちょうど`alignSize`の倍数）は付きません．遅れが1サンプルあたりの刻みで割り切れないとき，または負のときは，捨てずに，記録の末尾の`the first sample was at tick ...`だけを付けます．間に合った開始，時刻なしの開始，ずれが無かった予約し直しでは何も変わりません．
* 開始し直す際の余裕は0.1秒から始め，再び間に合わなかったときは2倍にします．設定項目はありません．
* `t1`までの時間は，検出（0.1秒以内），停止して捨てる処理（ストリーマー1本あたり0.1〜0.2秒），余裕（0.1秒），グリッドへの切り上げ（最大`alignSize`÷サンプルレート秒）の合計です．`alignSize`÷サンプルレートが長い設定では，切り上げの分が支配的になります．
* 受信が実際に始まったとき（そのコントローラのスレッドの全ストリーマーが同じ試行で最初のサンプルを受け取ったとき），コントローラ名を発生元として種類`RX_LATE_COMMAND`を1件記録します．実測の最初のサンプルの時刻が予約した時刻と異なる場合は，メッセージの末尾に`; the first sample was at tick N, not the reserved tick M`が付きます（読み捨てたときは，さらに上の`; moved to tick ...`が付きます）．メッセージの例：`late command: could not start at t0=0.500000000 s; started at t1=2.731520000 s (t0 + 108961 x 4096 samples, attempt 1)`．途中で再び間に合わなかった試行は記録せず，サーバーの標準出力にだけ出力します．エラーログは，種類・発生元・メッセージ（`reportf`で作ったメッセージは先頭1023バイトまで，C++の例外のように直接記録されるメッセージは全文）がすべて同じものだけを1件にまとめます．そのため，成功の記録と諦めた記録は別の記録として読めます．
* 5回予約し直しても始まらない場合，または再予約の処理が失敗した場合は，受信を停止したままにして，コントローラ名を発生元として`RX_LATE_COMMAND`を記録します．待機中の受信要求とそれ以降の受信要求には，長さ0の結果を返します．`stopReceiveLoop()`の後に`startReceiveLoop(...)`を呼べば元に戻ります．停止せずに`startReceiveLoop()`だけを呼んでも何も起きません．諦めた時点で待機中だった受信要求は，その後に`stopReceiveLoop()`と`startReceiveLoop()`を呼んでも長さ0で返り，新しい受信のデータでは満たされません．諦めるときは，同じコントローラのスレッドにある全ストリーマーを停止します．停止できなかった場合はその旨をメッセージに書き，`HackRF`のように停止の結果を返さない受信器が同じスレッドにある場合は「stop requested (result unknown ...)」と書いて，停止したとは断言しません．
* 一つのコントローラに複数のストリーマーがある場合：
    * `"singleThread": true`のときは，一つでも間に合わなかった時点で，そのコントローラの全ストリーマーを同じ`t1`で開始し直します．同じ受信結果に含まれる全チャネルは同じ時刻から始まります．
    * 既定（ストリーマーごとにスレッド）では，間に合わなかったストリーマーだけが`t1`に移ります．どのストリーマーもグリッドは保ちますが，同じ受信結果の中のストリーマー間で枠が一致するとは限りません（もともとこの構成では保証されていません）．枠を揃えたいときは`"singleThread": true`にしてください．
* 開始し直せるのは，同じコントローラのスレッドにある全ストリーマーが`UHD_RFNoC`の`"default"`受信か`MultiUSRP`の受信であり，かつ刻みのレートと`alignSize`サンプルあたりの刻みの数（刻みのレートが出力のサンプルレートの整数倍であること）がすべて等しいときだけです．サンプルレートが異なるストリーマーを一つの`"singleThread": true`のコントローラに入れた場合，`HackRF`など開始し直せない受信器が同じスレッドにある場合，`MultiUSRP`で刻みのレートが出力のレートの整数倍でない場合は，共通の時刻を決められません．そのため再予約はせず，上の「5回予約し直しても始まらない」のときと同じ形で諦めます．`MultiUSRP`の刻みのレートと時刻には，そのチャネルのマザーボードのものを使います．
* 共通の時刻の確認の限界：
    * 複数台のデバイスのストリーマーを一つの`"singleThread": true`のコントローラに入れるときは，デバイス間で時刻の原点が共通である必要があります（PPSで時刻を同期してください）．原点が異なると，同じ`k`でも実際の開始時刻は揃いません．
    * `UHD_RFNoC`は，時刻をマザーボード0のtimekeeper 0から読み取ります．
    * `MultiUSRP`はデュアルレートに対応していません．デュアルレートのX440などではUHDが先頭のRadioのレートを返すため，別のレートのRadioを使うチャネルは，整数比でないと判断して諦めるか，（推測ですが）誤った`t1`を計算することがあります．
    * 再予約は単一レートのX310クラスのデバイスだけが対象です．なお，コードを読んで確かめたものであり，実機で動かしたものではありません．ほかのデバイスでは，諦めるか，（推測ですが）誤った`t1`を計算することがあります．
* 諦めたときの失敗は，受信要求ごとに全スレッドで共有されます．諦めたスレッドが失敗にした要求は，ほかのスレッドが成功して完了していても，全チャネルを長さ0で返します．諦めるのと同時に届いた受信要求は，失敗になることも成功になることもありますが，どちらになっても一つの応答の中では全チャネルが揃います．
* 再予約のために停止するときの旧データの捨て読みは，本当のタイムアウトまで読み続けますが，経過時間1秒と10000回を上限とします．上限に達して抜けると旧データが残るため，再予約せずに諦めます（記録のメッセージにその旨が入ります）．一方，利用者の`stopReceiveLoop()`，一時停止，終了のときの捨て読みには経過時間の上限を付けず，10000回の上限のみで本当のタイムアウトまで読み続けます．サーバーの標準出力の`stop completed ...`の行には，終了理由が`ended by timeout`／`count limit`／`time limit`で出力されます（`time limit`が出るのは再予約のための停止だけです）．
* `stopReceiveLoop()`と`startReceiveLoop()`をまたいだ受信要求では，前後のデータが混ざることがあります（従来どおり）．
* 時刻指定なしの`startReceiveLoop()`は影響を受けません．
* 前の`startReceiveLoop`に対するlate通知が遅れて届いても，その時点のデバイス時刻が現在の予約時刻より前であれば無視します．
* Pythonクライアントの`errors="warn"`（既定）では，次の自動確認で`EzSDRWarning`が出ますが，受信結果はそのまま返ります．`errors="raise"`では，次の自動確認を行った呼び出しが`EzSDRError`を送出します．その呼び出しが`receive()`だった場合，その回の受信結果は破棄されます（`RX_OVERFLOW`と同じ挙動です）．受信自体はグリッド上で続いているため，例外を受け取ったら`receive()`を呼び直してください．
* overflowの後のグリッドのずれは，この仕組みでは修正されません．

## エラーの記録

`UHD_RFNoC`と`MultiUSRP`のエラーは，サーバーの標準出力に加えて，サーバーのエラーログにも記録されます．Pythonクライアントでは，`EzSDRClient(..., errors="raise")`で例外を発生させることができ，`fetchErrors()`で記録を読み出せます．記録の発生元（source）は，デバイス全体のエラーではデバイス名（例：`USRP0`），ストリーマーのエラーでは`USRP0:TX:0`の形式のストリーマー名です．

| 種類 | 記録される場面 |
|---|---|
| `DEVICE_EXCEPTION` | UHDの例外などをサーバーが捕捉したとき（`setParam`，`getParam`，PPSによる時刻合わせ，`default`の送受信，時刻の設定など）．サーバーは落ちず，その操作だけが失敗します |
| `TX_SIGNAL_REJECTED` | `UHD_RFNoC`のReplay送信で信号が拒否された，またはDRAMへの書き込みに失敗した |
| `TX_SEND_FAILED` | `default`の送信で`send`が0サンプルを返した |
| `TX_UNDERFLOW`，`TX_SEQ_ERROR`，`TX_TIME_ERROR` | `UHD_RFNoC`のReplay送信，および`UHD_RFNoC`と`MultiUSRP`の`default`送信における非同期通知．通知の読み出しは待機せず，前回読んでから10 ms以上経過したときとburstの終わりに行います．通知は最大10 ms程度遅れて記録されます．1回に読むのは1024件までで，最後に読んだあとの通知は次に読むときまで記録されません．発生元は，RFNoCデバイスではストリーマー名です．RFNoCでない`MultiUSRP`デバイス（B2xxなど）はデバイスの全TXストリーマーがキューを共有するため，発生元がデバイス単位の`USRP0:TX`となり，メッセージに`(channel N)`（デバイスのチャネル番号）が付きます |
| `RX_OVERFLOW` | `default`の受信でoverflowが発生した．連続して発生したときは1件にまとめ，件数を増やします |
| `RX_LATE_COMMAND` | 受信の開始時刻に間に合わなかったが，グリッド上の別の時刻から受信が始まった（始まったときに1件）．または，5回予約し直しても始まらない，再予約できない構成だった，再予約の処理が失敗した，のいずれかにより受信を停止した（受信要求には長さ0の結果を返す）．どちらも発生元はコントローラ名．下記「受信の開始に間に合わなかったとき」 |
| `DEVICE_ERROR` | `UHD_RFNoC`のReplay送信および`default`送信で，想定外の非同期送信イベントが届いた（`default`送信のメッセージは`unexpected asynchronous transmit event`） |
| `RX_ERROR` | 上記以外の受信エラー（timeoutは記録しません） |
| `CAPTURE_FAILED` | `UHD_RFNoC`のReplay受信で，キャプチャや読み出しに失敗した，または要求（サンプル数，alignSize）が拒否された．理由はメッセージに含まれ，発生元はストリーマー名です |
| `COMMAND_REJECTED` | デバイスが対応していない問い合わせ（`query`）を受けた．応答は返りません |
