# Ez-SDRにおけるUSRPについて

現在のEz-SDRでは，USRPを制御するために以下の`MultiUSRP`と`USRP_TX_LoopDRAM`という二つのデバイスインターフェイスを定義しています．
`MultiUSRP`は一般的な送受信用途であり，`USRP_TX_LoopDRAM`は高速に同じ信号をループして送信する用途に利用できます．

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

`"MultiUSRP"`デバイスインターフェイスで作成されるストリームは複数ありますので，これをコントローラに紐づける際には`"<DeviceName>:<TX or RX>:<Streamer Index>"`というように指定します．
たとえば，デバイスインターフェイス名が`USRP0`であり，`"tx-streamers"`で設定した先頭のストリームをコントローラに紐づけたい場合は`"USRP0:TX:0"`とします．

## USRP_TX_LoopDRAM

USRP X系では，内部のFPGAに実装されているRFNoCのReplayBlockを用いて高速に信号を送受信できます．
`"USRP_TX_LoopDRAM"`デバイスインターフェイスでは，このReplayBlockを利用して信号を繰り返し送信します．

設定用JSONの記述は以下の通りです．

```json
{
    "type": "USRP_TX_LoopDRAM",
    "args": "addr0=192.168.44.34",
    "rate": 200e6,
    "freq": 2.4e9,
    "gain": 30,
    "ant": "TX/RX"
}
```

* `"type": "..."`：このデバイスインターフェイスが`USRP_TX_LoopDRAM`であることを表します．
* `"args": "..."`：記述方法は`uhd::multi_usrp::make`に従いますので，詳細は[https://files.ettus.com/manual/page_multiple.html#multiple_setup](https://files.ettus.com/manual/page_multiple.html#multiple_setup)や[https://files.ettus.com/manual/page_configuration.html#config_devaddr](https://files.ettus.com/manual/page_configuration.html#config_devaddr)を参照してください．
* `"rate"`, `"freq"`, `"gain"`, `"ant"`：それぞれサンプリングレート，周波数，利得，ポートを表します．

`"tx-streamers"`の要素ごとに一つのストリームが作られます．これをコントローラに紐づける際には，`"<デバイスインターフェイス名>:<番号>"`の形で指定します（例：`"USRP_TX0:0"`）．番号は`"tx-streamers"`の何番目かです．名前だけ（`"USRP_TX0"`）の指定は，起動時に`use 'USRP_TX0:0'`と直し方を添えて断られます．

信号の長さは，このストリームの全チャネルで同じにします．違うと，そのストリームへの設定は断られ，前の信号が残ります（`TX_SIGNAL_REJECTED`，メッセージは`Replay TX signals must have the same length on all channels: ...`．出どころは，デバイスインターフェイス名が`USRP_TX0`なら`USRP_TX0:TX:0`です）．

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

このため，受信した信号の先頭は`"default"`と同じく`alignSize`の格子に揃います．
一方で，要求と要求の間の信号は録っていないので，続けて要求しても受信信号はつながりません．また，1回の受信に少なくとも0.1秒と，録る時間および読み出す時間がかかります．

### alignSizeの変更（`"default"`と`"replay"`に共通）

`changeAlignSize`（`CyclicReceiver.changeAlignSize`，`SimpleClient.changeRxAlignSize`）は，受信中にも使えます．

* 受信要求は，サーバがその要求を受け付けた時点のalignSizeで受けます．変更より前に送った要求は，古いalignSizeで受け（ストリームが続いている間は途切れません．受信を止めて開始し直すと，途中までの要求の残りは再開後のサンプルで埋まります），変更より後に送った要求は新しいalignSizeで受けます．変更の直後に待たずに送っても同じです．
* 変更した後の受信の先頭は，受信開始の時刻から新しいalignSizeの倍数だけ後の格子に揃います．そのため，変更の直後の要求は，最大で「古いalignSize＋新しいalignSize」サンプルだけ始まりが遅れます（`"default"`の場合で，先に送った要求がないとき．`"replay"`は旧枠の捨て読みはありませんが，録音の先頭が新しい格子へ切り上がるので，やはり遅れることがあります）．
* 受信を止めている間に変更し，そのあとで要求を積んで開始すると，`"default"`では開始の最初の枠から新しいalignSizeで受けます．止めている間に「受信要求，変更，開始」の順に送った場合は，その要求は変更より前に受け付けたものなので古いalignSizeで受けますが，先頭は今までどおり開始時刻t0からです（その次の要求から新しいalignSizeになります）．
* 0は断ります．`COMMAND_REJECTED`（`alignSize of 0; alignSize not changed`）を記録し，alignSizeは前の値のままです（設定JSONの`"alignSize": 0`は，今までどおり4096になります）．
* alignSizeの上限は2^32（4,294,967,296）サンプルです．`"default"`ではさらに，枠のバッファー（チャネル数×alignSize×1サンプルのバイト数）が，メモリーの上限（設定JSONの`"maxReceiveBytes"`．省略時はサーバを動かしているPCの物理メモリーの半分）以下でなければなりません．超える値は断り，`COMMAND_REJECTED`（`alignSize of N exceeds the limit L; alignSize not changed`）を記録して，前の値を残します．設定JSONの`alignSize`が超えていると，起動時にエラーで止まります．

### 受信要求の大きさの上限

* 受信要求のバッファーは，要求を受け付けた時点でサーバが確保し，結果を取り出すまで持ち続けます．受け付けてまだ取り出していない要求の合計（全コントローラのチャネル数×サンプル数×1サンプルのバイト数）は，設定JSONの`"maxReceiveBytes"`（省略時はサーバを動かしているPCの物理メモリーの半分）までです．超える要求は断られます（`'F'`が返り，`COMMAND_REJECTED`の`Receive request too large`を記録します）．結果を取り出すと，その分は空きます．
* 上限（`"maxReceiveBytes"`）は，プロセス全体の，受け付けてまだ取り出していない要求に掛かります．通常の受信の枠のバッファーはコントローラごとに別に確保され，それぞれが上限以下であればよいので，要求と枠の合計は上限を超えることがあります．コンテナのメモリー制限に合わせるときは，その分の余裕を見て`"maxReceiveBytes"`を決めてください．
* 長さ0の受信要求は断られます（`'F'`）．以前は，通常の受信では長さ0の結果が返っていました．
* コンテナのメモリー制限（`docker run --memory`）は見ません．制限を付けて動かすときは，`"maxReceiveBytes"`をその範囲に収めてください．
* 受信結果の取得（`0b00010101`）で，最大数が最小数より小さいとき，または最小数が1024を超えるときは，待たずに結果の数0を返します（`COMMAND_REJECTED`の`Invalid result count`を記録します）．

### 受信結果の取得で永久に待たない

受信結果の取得は，結果がそろうまでサーバが待ちます．次の場合は待つのをやめます．

* 最小数が，受け付けてまだ返していない受信要求の数より多いとき（例：受信要求を送らずに`rx.receiveResponseOnly()`）：待たずに結果の数0を返します．何も取り出しません．`COMMAND_REJECTED`（`Result count exceeds outstanding requests`）を記録します．Pythonクライアントは`RuntimeError`にします（以前は`AssertionError`で，`python -O`では待ち続けていました）．
* 受信が動いていないとき（`initStreaming: false`のまま，または`stopReceiveLoop()`のあと）：すぐに，待っていた要求を各チャネル長さ0の結果で返し，その要求は捨てます．`COMMAND_REJECTED`（`Receive loop is not running`）を記録します．あとで開始しても，捨てた要求の結果は出ません（次の`receive()`は，新しい要求の結果を受け取ります）．開始の命令がまだ実行されていないときは，この場合に当たりません．
* 結果の足りないデバイススレッドに，サンプルが60秒続けて1つも届かないとき（装置が応答しない，一時停止中，デバイススレッドの終了など）：60秒で，待っていた要求を長さ0の結果で返し，その要求は捨てます．`RX_ERROR`（`No samples for 60 s while waiting for a receive result`）を記録します．60秒は取得を呼んでから数え，サンプルが届くたびに数え直します．Replayの受信では，録音の間は進んでいると数えます．
* 長さ0の結果は，Pythonクライアントでは形が`(チャネル数, 0)`の配列で，`errors`の方針（`"warn"`は警告，`"raise"`は`EzSDRError`）に従います．60秒は固定で，設定JSONでは変えられません．
* 最小数が2以上で一部だけそろっているときは，そろっている分は中身つきで返し，残りを長さ0で返します（結果の数は最小数）．
* 捨てた要求のバッファーは，デバイススレッドが次に回ったときに手放し，`"maxReceiveBytes"`の合計から引かれます．一時停止中や終了したスレッドでは，再開まで（または最後まで）残ります．
* 受信要求がメモリーの上限（`"maxReceiveBytes"`）で断られそうなときは，ほかのCyclicRXコントローラの捨てた要求の分も先に手放してから判定します．

### 制限

* 録れる長さ`N`は，Replayブロックのメモリ（USRP X310では1 GiB）を，使っているポートの数で等分した大きさから，DDCのpre-roll（下記）を引き，Replayの語（X310では8 byte，sc16で2サンプル）の単位に切り下げた値までです．たとえば送信と受信でポートを一つずつ使うと領域は512 MiB，つまり134,217,728サンプルなので，DDCがつながっていれば受信できるのは134,216,704サンプル，DDCが無ければ134,217,728サンプルです．これを超える受信要求は断られます（`'F'`が返ります）．
* `N`が語の倍数でなくてもかまいません．サーバは語の倍数に切り上げて録り，余りは捨てるので，返るのは要求どおり`N`サンプルです．
* DDCがつながっているときは，DDCがバーストの終わりごとにリセットされて録り始めに過渡応答が出るので，格子の時刻より1024サンプル（DDCの出力側）早く録り始め，その分は捨てます．返る信号の先頭は格子の時刻のままです．この分だけ，録る時間と領域を使います．
* Replayを使った送信（`"tx-streamers"`の`"replay"`）の信号の長さは，全チャネルで同じにします．違うと，そのストリーマへの設定は断られ，前の信号が残ります（`TX_SIGNAL_REJECTED`，メッセージは`Replay TX signals must have the same length on all channels: ...`）．また，長さは，Replayの語の倍数にします（X310では8 byte，sc16で2サンプルの倍数）．倍数でない信号は，繰り返しの周期が変わらないよう詰め物をせず，断られます（理由はサーバの標準出力に表示されます）．断られたり失敗したりしたことは，種類`TX_SIGNAL_REJECTED`でエラー記録簿に記録され，Pythonクライアントで確かめられます（下記「エラーの記録」）．次の送信開始では何も送信しません（このときも`TX_SIGNAL_REJECTED`が記録されます）．この場合は，前に設定した信号も送信されません（長さの不揃いで断られたときと違います）．すでに始まっている送信は，断られても止まりません（次の開始だけが何もしません）．元に戻すには，送信を止めてから正しい信号を設定し，開始し直します（送信中に信号を設定すると，再生中のDRAMを書き換えます）．また，信号をDRAMに録る処理は，録音バッファを空にするのに合計5秒より長くかかったとき，または録音が5秒間まったく進まないときに失敗します．
* Replayを使うストリーマー（送信と受信）では，`"srvfmt"`は`"ComplexFloat32"`（既定），`"devfmt"`は`"ComplexInt16"`（既定）に限ります．それ以外を指定すると，起動時に断られます．
* 録音や読み出しに失敗した場合（radioのoverrun，タイムアウトなど），その受信結果は各チャネルとも長さ0で返ります．理由はEz-SDRサーバの標準出力に表示され，同じ理由が種類`CAPTURE_FAILED`（出どころはストリーマ名，例：`USRP0:RX:0`）でエラーの記録簿にも記録されます．（受信が動いていない，またはサンプルが届かないために取得を諦めたときも，同じ長さ0の結果で返りますが，これは`CAPTURE_FAILED`ではなく，上の「受信結果の取得で永久に待たない」に書いた記録（出どころはコントローラ名）になります．）
* Replayブロックを使った送信（`"tx-streamers"`の`"replay"`）と，同じReplayブロックで併用できます．ただし，USRP X310のReplayブロックのポートは2つなので，送信と受信で合わせて2チャネルまでです．

## エラーの記録

`UHD_RFNoC`と`MultiUSRP`のエラーは，サーバの標準出力に加えて，サーバのエラー記録簿に記録されます．Pythonクライアントでは，`EzSDRClient(..., errors="raise")`で例外にでき，`fetchErrors()`で記録を読めます．記録の出どころ（source）は，デバイス全体のエラーではデバイス名（例：`USRP0`），ストリーマーのエラーでは`USRP0:TX:0`の形のストリーマー名です．

| 種類 | 記録される場面 |
|---|---|
| `DEVICE_EXCEPTION` | UHDの例外などをサーバが止めたとき（`setParam`，`getParam`，PPSによる時刻合わせ，`default`の送受信，時刻の設定など）．サーバは落ちず，その操作だけが失敗します |
| `TX_SIGNAL_REJECTED` | `UHD_RFNoC`のReplay送信で信号が断られた，またはDRAMへの書き込みに失敗した |
| `TX_SEND_FAILED` | `default`の送信で`send`が0サンプルを返した |
| `TX_UNDERFLOW`，`TX_SEQ_ERROR`，`TX_TIME_ERROR` | `UHD_RFNoC`のReplay送信の非同期の通知（`default`の送信では読んでいません） |
| `RX_OVERFLOW` | `default`の受信でoverflowが起きた．連続して起きたときは1件にまとめ，件数を増やします |
| `RX_LATE_COMMAND` | 受信の開始時刻に間に合わなかった．`UHD_RFNoC`は時刻なしで受信を始め直します（指定した開始時刻は捨てられます）．`MultiUSRP`は始め直さないので，受信を止めて始め直すまでサンプルが流れてきません．この挙動は変わる予定です（issue #15のコメント7433597086） |
| `DEVICE_ERROR` | `UHD_RFNoC`のReplay送信で，想定外の非同期の送信イベントが届いた |
| `RX_ERROR` | 上記以外の受信エラー（timeoutは記録しません） |
| `CAPTURE_FAILED` | `UHD_RFNoC`のReplay受信で，録音や読み出しに失敗した，または要求（サンプル数，alignSize）が断られた．理由はメッセージに入り，出どころはストリーマー名です |
| `COMMAND_REJECTED` | デバイスが対応していない問い合わせ（`query`）を受けた．応答は返りません |
