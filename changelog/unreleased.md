# EzSDR（未リリース．v3.0.28 からの変更）

リリースするときに，このファイルを`v3.0.N.md`に改名し，版数に合わせて書き直します．

## Summary

* `UHD_RFNoC`に，ReplayブロックのDRAMに録ってから読み出す受信（`"rx-streamers"`の`"replay"`）を追加（#9）
* `UHD_RFNoC`の送信Replayと設定の入口で，黙って失敗する・サーバが落ちる不具合を修正（#10〜#14）
* `USRP_TX_LoopDRAM`は，起動時に`UHD_RFNoC`の送信Replayの設定に書き換えて動かすようにした（#27）．設定JSONはそのまま使えます．`"rate"`がDUCに効く，時刻つきの開始が効く，サーバの終了で再生を止める，など動きが変わる点があります（下の「以前と動きが変わる点」）．
* `MultiUSRP`で，`"clockref"`，`"timeref"`，`"tx-subdev"`，`"rx-subdev"`が2台目以降のUSRPに効かなかった不具合を修正（#18）
* ループ送信で，信号を設定する前の開始と長さ0の信号によるサーバの停止，送信中の差し替えでの範囲外の読み出しを修正（#19）
* v2・v1形式の設定JSONを，起動時にv3の設定へ自動で変換するようにした（#26）．あわせて`SimpleClient.sync()`が全デバイスの時刻合わせを待ってから戻るようにした（#29）
* Pythonクライアントの`typeConvert`が，整数型（`complex_int8`，`complex_int16`）への変換で，値が範囲を超えると回り込んだり切り捨てで1ずれたりしていたのを，丸めと飽和に直した．NaN・infは`ValueError`，int8とint16の間はスケール付きにした（#23）
* `CyclicRX`の`changeAlignSize`で，0を指定すると受信要求が終わらなくなる不具合と，受信中に変えると範囲外の読み出しやNaNが出る不具合を修正（#20）
* `UHD_RFNoC`のReplay送信と`USRP_TX_LoopDRAM`で，チャネルによって長さの違う信号を設定すると，短いチャネルでホストのメモリーの範囲外を読んでいた不具合を修正．今は断る（#33）
* TCPの受け口で，巨大な命令長によるサーバの停止（10秒の休み）と，読まないクライアントによる送信の停止を防ぎ，待ち受けの再試行の回数を「続けて10回」の意味にした．接続の決まりを`docs/v3.md`に明記（#25）
* `CyclicRX`の受信で，値の誤りでサーバが止まったりメモリーを使い尽くしたりしないよう，取得の最大数・最小数，受信要求の大きさ，alignSizeを検査するようにした．メモリーの上限は設定JSONの`"maxReceiveBytes"`で変えられる．長さ0の受信要求は断る（#21）
* 設定JSONの不備（`"devices"`・`"port"`の欠落，`"type"`の綴りの誤り，`streamers`の参照先がないなど）を，装置を開く前に検査し，場所つきの文面を標準エラーに出して終了コード1で終わるようにした．以前は何も出さずに落ちる（終了コード139）ことがあった．あわせて`--port`が32767より大きい値を受けなかった不具合を直した（#31 段階1）
* 設定JSONのキーごとの型・必須・値の検査と，読まれないキー（綴りの誤りなど）の警告を加えた．以前は動いていた5種類の設定（`MultiUSRP`・`HackRF`の不正な`"mode"`，`CyclicTX`の`"alignSize"`，`"streamers": []`，`MultiUSRP`の`"mode"`と逆向きのストリーマー）と，32を超えるチャネル数は断る．設定例と`docs/v3.md`から，読まれない`"syncmode"`を消した（#31 段階2）
* 装置を開いたあとのUHDの失敗（装置が見つからない，`"clockref"`などの名前が無い，チャネルが範囲外，レートを受けない，RFNoCのブロック名が無い，ストリーマーの作成の失敗）を，`terminate called after throwing an instance of ...`で落ちずに，場所つきのエラー（`[EzSDR] Invalid config: devices.<名前>: `で始まり，UHDの文面が続く）と終了コード1にした．`MultiUSRP`と`UHD_RFNoC`が対象（#31 段階3）
* `UHD_RFNoC`の送信Replayの停止で，あるチャネルの停止が失敗しても，残りのチャネルに停止を試すようにした．サーバの終了時（起動に失敗したあとの片付けを含む）に停止が失敗しても，`std::terminate`で落ちずに，残りのストリーマーの停止と装置の破棄まで進む（#30）
* `UHD_RFNoC`のReplay送信と`USRP_TX_LoopDRAM`で，再生中に長さの違う信号を設定すると，前の信号の残りが続いたり新しい信号の先頭だけが送られたりしていたのを，断るようにした．再生中は同じ長さへの差し替えだけを受ける．長さを変えるには，止める → 設定 → 開始（#34）
* `CyclicRX`の受信結果の取得が，受信が始まっていない，装置からサンプルが届かない，などのときに永久に待ってサーバが止まる不具合を修正．今は，すぐ，または60秒で諦めて長さ0の結果を返す．Pythonクライアントの`receiveResponseOnly`の`assert`は`RuntimeError`にした（#16）
* Pythonクライアントと使用例の不具合を修正（#29）．`test_jupyter_TX1_RX1.ipynb`の`dtype=`，`onTime`の負の時刻，`sigdatafmt.compress`の全部0の信号，`docs/v3.md`の生のソケットの例とバイト列の説明．使えなかった`SimpleClientWithTimeSeriesPlot`などを削除
* サーバの終わらせ方を修正（#22，#38）．`docker stop`（SIGTERM）でも終了の処理が走る．一時停止中・起動前のスレッドも止まる．終わらないスレッドの装置は破棄しない
* 配布イメージの土台をUbuntuからbusyboxにして小さくした（UHD 4.7で173MB→52MB，4.11で256MB→92MB）．`bash`と`apt`は無くなった（#39）
* 命令のコマンドオプションの形を検査するようにした（#28）．長さの合わない時刻のオプションでサーバが落ちる，長さに`2^64-12`を書いたオプションでデバイススレッドが止まらなくなる，不具合を修正．形が壊れている，または知らないタグのオプションの付いた命令は，記録（`COMMAND_REJECTED`）して断り，接続を切る
* `setParam`・`getParam`で，`MultiUSRP`，`UHD_RFNoC`，`HackRF`の中心周波数と利得を，サーバを起動し直さずに，実行中に変えたり読んだりできるようにした（#40）．キーは`tx-freq`，`rx-freq`，`tx-gain`，`rx-gain`
* HackRF Proに対応した（#36）．設定は`"type": "HackRF"`のままで，装置を開いた直後にboard idで見分ける．Dockerのlibhackrfをv2026.01.3に上げた．あわせて，HackRFの起動時の`"freq"`の範囲を検査するようにした（One・Pro）
* bladeRF 2.0 micro（xA4）に`"type": "BladeRF"`で対応した（#37．受信，ループ送信，`setParam`・`getParam`）．DockerのlibbladeRFを2025.10（2.6.0）に上げた．FPGAの画像はイメージに入れない
* サーバで起きたエラーを記録し，Pythonクライアントから読めるようにした（#15）
* 受信の開始時刻に間に合わなかったとき（late command），`UHD_RFNoC`の`"default"`受信と`MultiUSRP`の受信は，`alignSize`の格子の先の時刻へ自動で予約し直すようにした（#15）
* `MultiUSRP`の受信の停止時の捨て読みが，2チャネル以上かfc32より大きい型でバッファの外へ書いていたのを修正（#17）
* `HackRF`の送信で，ループ信号の途中と開始の直後にゼロが入る不具合を修正し，`"bufferSize"`が効くようにした（#24）

## 以前と動きが変わる点

v3.0.28で動いていたプログラムや設定のうち，このリリースで動きが変わるものです．以前から落ちる・止まる・範囲外を読むなどで動いていなかったものは，ここには含めません（各節を参照してください）．

**影響の大きいもの**

* **`HackRF`の起動時の`"freq"`が範囲外だと断られる（#36）．** Oneは1 MHz〜7250.999999 MHz，Proは100 kHz〜7250 MHzの外です．**Oneで`"freq"`が1 MHz未満の設定は，以前は起動しましたが，今は断られます**（`[EzSDR] Invalid config: devices.<名前>.freq: ... is out of range [1000000, 7250999999] for HackRF One.`，終了コード1）．上限を超える値は，古いファームウェア（v2024.02.1まで）では以前も`hackrf_set_freq failed.`で起動が止まりました（例外：Oneの旧版で，`4294969696000000` Hzのように32ビットに収まらない値は，旧libhackrfが32ビットに切り詰めて，別の周波数（この例は2.4 GHz）で起動していました．今は範囲外として断ります）．ファームウェアv2026.01.xでは，以前は起動し，送受信が黙って動きませんでした（ソースからの判断．未確認）．`setParam`は#40で同じ範囲を検査しています．

* **Replay送信の再生中に，長さの違う信号を設定すると断られる（#34）．** 以前は断られず，前の信号の残りが続く，または新しい信号の先頭だけが送られていました．今は`TX_SIGNAL_REJECTED`（`cannot change the signal length while transmitting (playing N samples, got M); ...`）で断り，再生中の信号が続きます．長さを変えるときは，送信を止める → 設定 → 開始の順にしてください（Pythonの`transmit()`はこの順です）．同じ長さの差し替えは今までどおり受けます．書き込みの間は新旧の信号が混ざり，先頭からは始まりません（書き込みが終わったあとは新しい信号だけです）．この断りでは前の信号が残り，止めて開始すればまた送られます（領域超過などでデバイスが断ったときの「次の開始は何もしない」とは違います）．送信の停止が失敗したときは，長さの違う設定は断られ続けます．もう一度「開始 → 停止」を送り，停止が成功してから設定し直してください．対象は`UHD_RFNoC`のReplay送信と`USRP_TX_LoopDRAM`で，`MultiUSRP`などの`default`送信とHackRFは変わりません．

* **受信の開始に間に合わなかったときの動き（#15）．** `UHD_RFNoC`の`"default"`受信で開始時刻に間に合わなかったとき，以前は時刻なしですぐに始め直していたので，データは返るものの`alignSize`の格子からずれていました．今は格子の先の時刻へ予約し直し，5回で諦めたら長さ0の結果を返します．予約し直したことは`RX_LATE_COMMAND`として記録されます．2チャネルの受信では，予約し直した開始の先頭が1パケット遅れることがあります（#43．記録の文面に`the first sample was at tick ...`が付きます）．
* **時刻を指定した受信の待ちは60秒まで（#16）．** 受信結果の取得を呼んでから受信の開始時刻まで60秒より長いと，60秒で諦めて長さ0の結果を返し，その受信要求を捨てます．以前は開始まで待ってデータを返していました．60秒は固定です．開始時刻の直前に取得を呼んでください．
* **Pythonクライアントの命令の戻りが遅くなる（#15）．** 宛先が1つのコントローラの命令は，デバイススレッドがその命令を処理し終えるまで（最大10秒）待ち，記録を読んでから戻ります．送信Replayの`setTransmitSignal`は，DRAMへの書き込みが終わるまで戻りません．時刻つきの開始を1つずつ送るスクリプトは，開始時刻に余裕を持たせてください．以前と同じ通信にするには`EzSDRClient(..., errors="ignore")`を使います．
* **Pythonクライアントは，サーバのエラーを警告として表示する（#15）．** 既定の`errors="warn"`で，サーバが記録したエラー（受信のoverflow，送信のunderflowなどを含む）が`EzSDRWarning`として出ます（`errors="raise"`では例外）．
* **`dtype_cpu`と`dtype_wire`が違うときの値（#23）．** 整数への変換は，丸めと飽和になりました（以前は切り捨てと回り込み）．int8とint16の間は目盛りを合わせて換算します（以前はそのままの値）．NaN・infを整数へ変えると`ValueError`です（以前は0）．受信の向きも同じで，たとえば`dtype_wire=complex_int8, dtype_cpu=complex_int16`の受信は，以前の約258倍の値を返します．
* **今まで起動していた設定を断る（#31）．** `MultiUSRP`の`"mode"`が`"TX"`・`"RX"`・`"TRX"`以外，`HackRF`の`"mode"`が`"TX"`・`"RX"`以外，`CyclicTX`の`"alignSize"`，`MultiUSRP`の`"mode"`と逆向きのストリーマー，`"streamers": []`，`"port"`が0か65536以上．どれも起動せず，場所つきのエラーを出して終了コード1で終わります．
* **送信ReplayのDRAMへの書き込みに5秒の期限（#11）．** 大きな信号を遅い回線（1 GbEなど）で書くと，以前は時間がかかっても成功していたものが，失敗することがあります．

**そのほか**

* `HackRF`の送信の`"bufferSize"`（#24）：効くようになります（下限1024）．以前は無視されていました．送信の`onTime`は，指定の時刻を待たずに，待ち行列が満ちたら開始します．

* `HackRF`（#36）：起動時の標準出力に`board: ...`の1行が増えます．`hackrf_board_id_read`が失敗する装置は起動しません．Dockerイメージのlibhackrfがv2024.02.1からv2026.01.3になります（Ez-SDRが呼ぶ関数の動きは変わりません．One，Proの実機では未確認）．

* 送信中の信号の差し替え（#19）：`MultiUSRP`，`UHD_RFNoC`の`"default"`，`HackRF`では，差し替えた信号を必ず先頭から送ります．以前は，同じか長い信号なら，その時の位置から続けていました．
* 長さ0の信号（#19）：`UHD_RFNoC`のReplayと`USRP_TX_LoopDRAM`で，長さ0の信号を設定して前の信号を無効にすることはできなくなりました．今は断られ，前の信号が残ります．
* 送信Replayの信号の設定に失敗したとき（#12）：次の送信開始では何も送りません．以前は前の信号を送り続けていました．
* 長さ0の受信要求（#21）：断られ，Pythonクライアントでは`RuntimeError`になります．以前は長さ0の結果が返っていました．
* 受信要求の大きさ（#21）：受け付けてまだ取り出していない要求の合計が，既定で物理メモリーの半分までになりました．それより大きく使うときは，設定の`"maxReceiveBytes"`を指定してください．alignSizeの上限（2^32サンプル）も加えました．
* `MultiUSRP`の複数台（#18）：`"clockref"`，`"timeref"`，`"tx-subdev"`，`"rx-subdev"`が2台目以降にも効きます．以前は2台目以降が内部クロック・内部時刻・既定のsubdevのままでした．2台目に`"external"`を書いていると，その装置に外部の基準を入れていなければ起動に失敗することがあります．
* `SimpleClient.sync()`（#29）：`USRP0`だけでなく，全デバイスの時刻合わせを待ってから戻ります．
* `sigdatafmt.compress`（#29）：目盛りの決め方が変わり，圧縮したバイト列が以前と一致しないことがあります．`decompress`の結果は正しく，以前のデータも読めます．
* `receiveResponseOnly`（#16）：結果の数が1でないときの例外が，`AssertionError`から`RuntimeError`になりました．
* 応答の送信の時間切れ（#25）：応答を読まずに60秒以上止まるクライアントは，接続を切られます．以前はサーバが待ち続けていました．
* v1形式の設定（#26）：`tx-args`，`rx-args`，`timesync`，`recv_align`を変換後の設定へ写すようになりました．以前は捨てていました．
* 読まれないキー（#31）：`"syncmode"`など，読まれないキーがあると警告の行が出ます（起動はします）．
* `USRP_TX_LoopDRAM`（#27）：`UHD_RFNoC`として動くようになったので，次が変わります（詳しくは「`USRP_TX_LoopDRAM`を`UHD_RFNoC`として動かす」）．
  * `"rate"`が，Radioの隣のDUCに設定されます．X310では，以前は設定されず，Radioのレートで再生されていたと読めます（推測．実機で確かめます）．設定例の`200e6`では同じです．`"rate"`にRadioのレートと違う値を書いていた設定は，信号の帯域と周期が変わります．
  * 時刻つきの開始（`onTime(t)`）が効きます．以前は時刻を捨てて，すぐ始めていました．装置の時刻を合わせずに小さい`t`を渡していた設定は，late commandになり，送信が始まらないことがあります．`SimpleClient.sync()`でサーバが落ちなくなりました．ただし，`UHD_RFNoC`の時刻合わせはPPSの縁を待たないので，`sync()`の直後の時刻つきの開始が遅刻になり，`TX_TIME_ERROR`が記録されることがあります（#42．`UHD_RFNoC`に前からある問題です）．
  * サーバの終了で再生を止めます．以前は止めなかったと読めます（推測）．
  * 領域より大きい信号とReplayの語の倍数でない長さの信号は断られます（以前は，隣のポートの領域に書き込む，または`uhd::value_error`で落ちていました）．DRAMへの書き込みが5秒進まないときも断ります（以前は永久に待っていました）．
  * 存在しない`"replay_id"`で，何も出さずに落ちることが無くなりました．`UHD_RFNoC`と同じに，UHDの例外の文を出して終了コード1で終わります．
  * ログの文面が変わります（接頭辞が`[uhd_rfnoc.cpp]`，`Lookup: UHD_RFNoC`など）．
* 装置を開いたあとの失敗（#31 段階3）：`MultiUSRP`と`UHD_RFNoC`で，装置が見つからない，`"clockref"`などの名前が無い，チャネルが範囲外，レートを受けない，などのとき，以前は`terminate called after throwing an instance of 'uhd::key_error'`などを出して落ちていました（SIGABRT）．今は標準エラーに`[EzSDR] Invalid config: devices.<名前>: `で始まる行を出し，UHDの文面が続いて（複数行のことがあります），終了コード1で終わります．RFNoCの`"connect_from"`などで，UHDに静的な接続が無いブロックとポートを書いたときも，同じ形で断ります（以前は未定義動作でした）．ストリーマーの作成の失敗は`devices.<名前>.tx-streamers[<番号>]`（受信は`rx-streamers`）の場所になります．2台目以降の装置が失敗したときも，先に開いた装置は閉じてから終わります．`USRP_TX_LoopDRAM`は`UHD_RFNoC`として動くので，同じ形になります（#27）．
* 形の壊れた・知らないタグのコマンドオプション（#28）：命令全体が断られ，接続が切れます．以前は，時刻のタグで値の長さが8バイトでないとサーバが落ち，知らないタグは黙って無視されていました（時刻のタグを書き間違えると，黙って「今すぐ」始まっていました）．書式は`docs/v3.md`の「コマンドオプションの書式」．`onTime`が作る正しい形のオプションは今までどおりです．
* 知らないキーの`setParam`・`getParam`（#40）：`MultiUSRP`と`UHD_RFNoC`は，以前は黙って無視していました．今は`COMMAND_REJECTED`（`setParam: unknown key '<キー>'`）を記録します（`getParam`は`null`を返します）．`HackRF`は，以前はどのキーも黙って無視していましたが，時刻合わせの2つのキー（`set_time_unknown_pps_to_zero`，`wait_set_time_unknown_pps`）を除いて，知らないキーを記録します．キーを書き間違えていた命令は，Pythonクライアントの既定（`errors="warn"`）で`EzSDRWarning`が出ます．古いクライアント（記録を読まないもの）には見えません．
* 値がJSONでない`setParam`（#40）：`MultiUSRP`と`UHD_RFNoC`で，以前は`DEVICE_EXCEPTION`（`setParam failed: [json.exception...]`）でした．今は`COMMAND_REJECTED`です．時刻合わせの2つのキーでも同じです（どちらも何もしないのは変わりません）．
* `docker stop`（#22，#38）：終了の処理が走り，ループ送信も止まります．以前は10秒後にSIGKILLで落ち，送信が続くことがありました．`docker stop -t 40`を勧めます．
* 配布イメージ（#39）：`bash`と`apt`が無くなりました．このイメージを`FROM`にして`apt-get`する使い方と，`docker exec ... bash`はできません．`/exported`に配るのは`ezsdr.py`と`sigdatafmt.py`だけです．

## Pythonクライアントと使用例の修正（#29）

* `client/examples/test_jupyter_TX1_RX1.ipynb`が`dtype=complex_int8`を渡して`TypeError`になっていたのを，`dtype_wire=complex_int8, dtype_cpu=complex_int8`に直しました．
* `onTime(t)`に負の時刻を渡すと`ValueError`になります．以前は，numpy 2では`OverflowError`，numpy 1では約584年先の時刻がサーバに送られていました．
* `sigdatafmt.compress`と`compress_flac`が，全部0の信号と，実部が全部0の信号で`ValueError`になっていたのを直しました．目盛りを実部と虚部の両方から決めるので，圧縮したバイト列が以前と一致しないことがありますが，`decompress`の結果は正しく，以前のデータも今までどおり読めます．
* `docs/v3.md`の「生のソケットで送る」Pythonの例を直しました．接続の直後に版数（`"3.0.11"`）を送っておらず，サーバに接続を切られていました．ほかに，`0b''`（構文エラー）を`b''`にし，`to_bytes`をリトルエンディアンにしました．例のすぐ上のバイト列の説明にも，版数，命令の長さ，オプションの長さが抜けていて，宛先も`TX0`と合っていなかったので，直して欄ごとの説明を添えました．
* `SimpleClientWithTimeSeriesPlot`，`plotTimeSeries`，`SimpleMockClient.skipRx`を削除しました．どれも以前から必ず例外になっていました．

## 設定の不備を場所つきのエラーにする（#31 段階1）

装置を開く前に，設定JSON全体の骨組みと参照先を検査します．不備はすべて集めて標準エラーに出し，終了コード1で終わります．
```
[EzSDR] Invalid config (config.json): 3 errors
[EzSDR]   devices.A.type: unknown device type 'MultiUSPR'. Did you mean 'MultiUSRP'? Available: 'MultiUSRP', 'UHD_RFNoC', 'USRP_TX_LoopDRAM', 'HackRF'.
[EzSDR]   controllers.C.type: unknown controller type 'CyclicTx'. Did you mean 'CyclicTX'? Available: 'CyclicTX', 'CyclicRX', each optionally followed by ':ComplexFloat32', ':ComplexFloat64', ':ComplexInt16' or ':ComplexInt8'.
[EzSDR]   controllers.C.streamers[1]: device 'B' is not defined. Defined devices: 'A'.
```
* 以前は，`"devices"`や`"port"`が無い，`"type"`の綴りが違う，参照先のデバイスが無い，のどれも何も出さずに終了コード139で落ちました．`"port"`が文字列だと，例外を標準出力に出して終了コード0で終わっていました．
* v2形式から変換した設定は，変換後のv3の設定の場所で示します．
* `USRP_TX_LoopDRAM`のストリーマーを名前だけ（`"USRP_TX0"`）で指定すると，`use 'USRP_TX0:0'`と添えて断ります（以前は範囲外を読んでいました）．`"USRP_TX0:0"`の形は変わりません．
* `UHD_RFNoC`のストリーマーで`"type"`を省くと，C++側と同じく`"default"`として読みます（以前はD側で落ちていました）．
* 設定の`"port"`が1〜65535の範囲外のとき（0番（OSが選ぶ番号），負の番号，65536以上の番号）は断ります．以前は65536以上が`cast(short)`で下位16ビットに切られ，別の番号（70000なら4464）で起動していました．
* 起動の引数`--port`が32767より大きい値を受けなかったのを直し，設定の`"port"`と同じく1〜65535を受けます．範囲外は上の形のエラーで断ります．
* `"maxReceiveBytes"`と`CyclicRX`の`"alignSize"`の上限のエラーも，同じ形（`maxReceiveBytes: ...`，`controllers.<名前>.alignSize: ...`）にそろえました．
* `CyclicTX`・`CyclicRX`に，サンプルの型の合わないストリーマーをつなぐと，コントローラ名とストリーマー名つきの文面で断ります．文面には，設定に書く型名（`"type": "CyclicTX:ComplexInt8"`の形）で直し方を添えます．
* 装置を開いたあとのUHDの失敗の整形は，段階3（下記）で行いました．

## 設定のキーごとの検査と，未知のキーの警告（#31 段階2）

デバイスとコントローラが読むキーの表（型，必須かどうか）に照らして，装置を開く前に検査します．型の違いには直し方を添えます．
```
[EzSDR] Invalid config (config.json): 2 errors
[EzSDR]   devices.USRP0.tx-channels[1].freq: must be a number, got string "2.4e9". Write it without quotes: 2.4e9.
[EzSDR]   devices.USRP0.clockref: must be an array of strings, got string "external". Write ["external"].
```
* 必須のキーの欠落（`MultiUSRP`のチャネルの`"for-channels"`・`"rate"`・`"freq"`，`HackRF`の`"mode"`・`"serial"`・`"rate"`・`"freq"`，`MultiUSRP`の`"mode"`に応じた`"tx-channels"`・`"rx-channels"`など），`"srvfmt"`・`"devfmt"`の値，`UHD_RFNoC`のストリーマーの`"type"`の値，`"alignSize"`が0以上の整数であること，コントローラの型とストリーマーの向き（`CyclicTX`に`:RX:`のストリーマーなど），`HackRF`の`"mode"`との食い違いを，場所つきで断ります．`MultiUSRP`の`"mode"`と逆向きのストリーマー（下の一覧）も断ります．`"!COMPUTE(...)"`で書いたチャネル番号（実数になる）は，C++が受けるので断りません．`"__"`で始まるキーは，連想配列の形の`"devices"`・`"controllers"`の直下でも読み飛ばし，値の定数も展開しません．
* **今まで起動していた設定を断るようになりました．** 次の設定は，以前は起動していました（別の値として動いたものと，設定が足りないまま動いたもの）．
  * `MultiUSRP`の`"mode"`が`"TX"`・`"RX"`・`"TRX"`以外（以前は`"TRX"`として動きました）
  * `HackRF`の`"mode"`が`"TX"`・`"RX"`以外（以前は`"RX"`として動きました）
  * `CyclicTX`に書いた`"alignSize"`（以前は無視されました）
  * `MultiUSRP`の`"mode"`と逆向きのストリーマー（`"mode": "RX"`の装置の`"U:TX:0"`を`CyclicTX`から使う場合など）．以前は，その向きのチャネル（`rate`，`freq`）が設定されないまま起動しました．`"mode": "TRX"`（省略も同じ）にするか，その向きに合う`"mode"`（`"TX"`か`"TRX"`）の装置を使ってください
  * `"streamers": []`（以前は，ストリーマーのないコントローラとして起動しました）
  * 1つのストリーマーのチャネル数が32を超えるもの（`MultiUSRP`の`"channels"`，`USRP_TX_LoopDRAM`の`"radio_id"`の長さ．以前はリリースビルドでスタックを壊していました（#30））
* 使われないキーは警告を標準出力に出して起動します．近いキーがあれば`Did you mean ...?`を添えます．
  ```
  [EzSDR] WARNING: controllers.RX0: unknown key 'alignsize' is ignored. Did you mean 'alignSize'?
  ```
  `"__"`で始まるキーはコメントとして，どの階層でも黙って読み飛ばします．
* `"syncmode"`はどこでも読まれていなかったので，ほかの未知のキーと同じく警告の対象です．`config_examples/x310_UBX_TXRX_v3.json`，`config_examples/x310_CBX_TX2_RX2.json`，`docs/v3.md`の例から消しました．手元の設定に残っていれば消してください（残っていても，警告が出るだけで動きます）．
* 定義のない定数を使ったときのエラーにも場所が付きます（`devices.H.mode: undefined constant 'FOO' (not in "CONSTANTS").`）．
* 値の範囲は，今のコードが断っているものだけを検査します（`rate`・`freq`が負でない）．`MultiUSRP`の`"tx-streamers"`・`"rx-streamers"`の要素と，32チャネルの上限は，コントローラから参照された要素だけを検査します（使われない要素は今までどおり動きます）．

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

## `USRP_TX_LoopDRAM`を`UHD_RFNoC`として動かす（#27）

`USRP_TX_LoopDRAM`の専用のコード（C++の`looptx_rfnoc_replay_block.cpp`とDの`uhd_loop_tx_dram.d`）を無くしました．起動時に，事前検査（#31）を通ったあとで，設定を同じ意味の`UHD_RFNoC`の設定に書き換えます．設定JSON，コントローラの`"streamers"`（`"USRP_TX0:0"`），デバイス名は変えなくてかまいません．`config_examples/x310_UBX_DRAM_TX*_v3.json`もそのまま動きます．

起動すると，標準出力に次の文と，書き換えた後の設定の全体が出ます．移りたいときは，それを保存してください．「非推奨」ではありません．これからも書けます．

```
[EzSDR] devices.USRP_TX0: "USRP_TX_LoopDRAM" now runs on the UHD_RFNoC device. Your config keeps working. Equivalent UHD_RFNoC config (save it to migrate):
```

書き換えでは，`"tx-streamers"`の各チャネルが，`"connections"`の`"0/Replay#<replay_id>:<replay_ch> => 0/Radio#<radio_id>:<radio_ch>"`，`"radios"`の要素（`"tx-freq"`など），`"tx-streamers"`の`"replay"`の`"connect_to"`になります．コントローラの`"USRP_TX0:0"`は`"USRP_TX0:TX:0"`になります．`"freq"`が無い，または負のチャネルと，同じストリームの後ろのチャネルは，Radioの設定をしません（警告を出します）．以前のLoopDRAMも同じチャネルでRadioの設定を打ち切っていましたが，打ち切るチャネルでも先に`"tx_args"`を適用していました．書き換えた後は，そのチャネルの`"tx_args"`も適用しません．書き下した例は`docs/v3/usrp.md`の`USRP_TX_LoopDRAM`の節にあります．

`UHD_RFNoC`の送信Replayでできることは，`USRP_TX_LoopDRAM`でもできます．

* `"rate"`がDUCに効きます．時刻つきの開始が効きます．`SimpleClient.sync()`でサーバが落ちません．
* サーバの終了で再生を止めます．
* 領域より大きい信号，語の倍数でない信号を断ります．DRAMへの書き込みの待ちに5秒の期限が付きます（#27 の1）．
* 存在しない`"replay_id"`で，何も出さずに落ちることが無くなりました（#27 の3）．存在しないブロックを書くと，`UHD_RFNoC`と同じに，`[EzSDR] Invalid config: devices.<名前>: `で始まるUHDの例外の文を出して，終了コード1で終わります．
* ログの文面が変わります．エラーの記録は`UHD_RFNoC`のReplay送信のもの（`docs/v3.md`の「エラーの通知」）になります．

実機の比較（同じ設定から同じ信号が出るか）は，次の実機の機会に行います．通るまでリリースしません．

## Replay送信とLoopDRAMで長さの違う信号を断る（#33）

`UHD_RFNoC`のReplay（`"tx-streamers"`の`"replay"`）と`USRP_TX_LoopDRAM`は，信号をチャネル0の長さで全チャネル分送っていました．チャネルによって長さが違うと，短いチャネルではホストのメモリーの範囲外を読み，長いチャネルでは先頭だけが送られていました．
今は，全チャネルの長さが揃っていない信号は，そのストリーマへの設定が断られます．デバイス（C++）には渡さないので，前の信号が残り，再生中なら再生は続きます．断ったことは`TX_SIGNAL_REJECTED`（出どころはストリーマー名，メッセージは`Replay TX signals must have the same length on all channels: channel 0 has N samples, channel k has M`）として記録されます．
`MultiUSRP`，`UHD_RFNoC`の`"default"`，`HackRF`は，これまでどおりチャネルごとに長さが違ってかまいません．

## TCPの受け口の不具合の修正（#25）

* 命令の本体が16 GiBを超えるときは，本体を読まずに`COMMAND_REJECTED`（出どころは宛先，`Message too large: N bytes (limit 17179869184)`）を記録して接続を切ります．以前は巨大な長さを受けるとメモリー確保の`Error`で待ち受けが閉じ，10秒の休みに入っていました．本体のバッファはGCではなく`malloc`で取り，取れなければ`Out of memory for a message of N bytes`を記録して切ります．
* 応答を送っている間に，サーバの送信が60秒以上1バイトも進まないと，`Send to the client timed out (no progress for 60 s)`を`COMMAND_REJECTED`として記録して接続を切ります．以前は読まないクライアントがいると，サーバは永久に止まっていました．少しずつでも進んでいれば切られません．
* 受信結果の取得で，応答の送信が途中で失敗しても，その1件分は全スレッドから取り除きます．以前は一部のスレッドの結果だけが捨てられ，次の取得で別々の受信要求のデータが混ざることがありました．
* 待ち受けのソケットに`SO_REUSEADDR`を付けました．エラーのあとで待ち受けを開き直すとき，直前の接続の`TIME_WAIT`でbindが失敗し続けることがなくなります（待ち受け中のポートへの二重のbindは，これまでどおりできません）．
* 待ち受けの再試行の回数は，接続を一つ受け付けるたびに0に戻ります．以前は，Errorが何度か起きると（長く動かしていると），接続が正常でもサーバが終了することがありました．
* サーバが処理する接続は一度に一つで，ほかのクライアントは待たされます．この決まりは変えず，`docs/v3.md`の「TCPの接続の決まり」に明記しました．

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

記録するもの：

* コントローラ・ディスパッチャ・TCPでの命令の拒否．送信信号の設定命令で，信号の本数がチャネル数より少ないときは，命令全体を断ります（`TX_SIGNAL_REJECTED`）．
* `UHD_RFNoC`と`MultiUSRP`のエラー（受信のoverflow，録音の失敗，C++の例外など）．
* `UHD_RFNoC`と`MultiUSRP`の`"default"`送信のunderflow・seq error・time error（最大10 ms程度遅れて記録されます）．
* `HackRF`のエラー（`USRP_TX_LoopDRAM`は`UHD_RFNoC`として動くので，`UHD_RFNoC`のReplay送信と同じ記録になります）．

受信の開始時刻に間に合わなかったとき（late command），`UHD_RFNoC`の`"default"`受信と`MultiUSRP`の受信は，`alignSize`の格子の先の時刻へ自動で予約し直します．5回で諦め，そのとき抱えていた受信要求は長さ0で返し，`RX_LATE_COMMAND`を記録します（`docs/v3/usrp.md`の「受信の開始に間に合わなかったとき」）．

`docs/v3.md`の「まずは使ってみる」のTCPの例が，版数を送らず，長さをbig-endianで書いていたのを直しました．

## MultiUSRPの受信の停止時の捨て読み（#17）

`MultiUSRP`の受信の停止時の捨て読みが，2チャネル以上かfc32より大きい型でバッファの外へ書いていたのを直しました．

## HackRFの送信のゼロ（#24）

`HackRF`の送信で，ループ信号の途中（長さが256の倍数でないとき）と開始の直後に，ゼロが入っていたのを直しました．送信の待ち行列の長さは`bufferSize`に従います（下限1024）．`"mode"`は`"TX"`か`"RX"`だけを受け付けます．送信の`onTime`は，指定の時刻を待たずに，待ち行列が満ちたら開始します．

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

## 受信の命令の値の検査（#21）

`CyclicRX`の受信の命令に，次の検査を足しました．すべてTCPスレッドで，タスクや待ち行列に積む前に行い，断ったときは`COMMAND_REJECTED`をコントローラ名で記録します．正しい値の命令のバイト列と応答は変わりません．

* 受信結果の取得で，最大数が最小数より小さい，または最小数が1024（完了の待ち行列の長さ）を超えると，以前はサーバのTCPスレッドが結果を待ち続けて止まっていました．今は待たずに結果の数0を返し，結果は取り出しません（`Invalid result count`）．
* 受信要求の大きさに上限を設けました．受け付けてまだ取り出していない要求のバッファーの合計（プロセス全体）が上限を超える要求と，確保に失敗した要求は，`F`を返して断ります．以前は，確保に失敗しても`S`を返して長さ0の結果を返したり，メモリーを使い尽くしたりしました．複数のスレッドがあるときは，全スレッドの分を確保してから積みます．
* 長さ0の受信要求は断ります（`F`，`Receive request of 0 samples`）．**挙動が変わります**．以前は，通常の受信では`S`を返して長さ0の結果を返し，Replayの受信では録音の失敗として記録していました．
* alignSizeの上限を，2^32サンプル，かつ通常の受信では枠のバッファーが上限以下としました．`changeAlignSize`で超えると，記録して前の値を残します（`alignSize of N exceeds the limit L; alignSize not changed`）．設定JSONの`alignSize`が超えると，起動時にエラーで止まります．
* メモリーの上限は，設定JSONのトップレベルの`"maxReceiveBytes"`（バイト）で指定します．省略すると，物理メモリーの半分です．コンテナのメモリー制限（cgroup）は見ません．

```json
{
    "devices": { ... },
    "controllers": { ... },
    "port": 8888,
    "maxReceiveBytes": 16e9
}
```

* TCPの命令の番号，引数，正しい値のときの応答，Pythonクライアントの関数は変わりません．実機では未確認です．

## 受信結果の取得で永久に待たない（#16）

`CyclicRX`の受信結果の取得は，結果がそろうまでサーバのTCPスレッドが待ちます．以前は，受信が始まっていない，装置からサンプルが届かない，受信要求を送っていない，のどれでも永久に待ち，サーバを再起動するしかありませんでした．今は次のとおりです．TCPの命令の番号とバイト列，Pythonクライアントの関数の形，設定JSONは変わりません．

* 最小数が，受け付けてまだ返していない受信要求の数より多い（例：受信要求を送らずに`rx.receiveResponseOnly()`）：待たずに結果の数0を返します（`COMMAND_REJECTED`，`Result count exceeds outstanding requests`）．
* 受信が動いていない（`initStreaming: false`のまま，または`stopReceiveLoop()`のあと）：すぐに，待っていた要求を各チャネル長さ0の結果で返し，その要求は捨てます（`COMMAND_REJECTED`，`Receive loop is not running`）．
* 結果の足りないデバイススレッドに，サンプルが60秒続けて1つも届かない：60秒で，同じく長さ0の結果で返し，要求を捨てます（`RX_ERROR`，`No samples for 60 s while waiting for a receive result`）．サンプルが届いているかぎり，長い受信でも待ちます．60秒は固定です．時刻を指定した開始は，取得を呼んでから開始まで60秒以内なら待ちます．
* 捨てた要求の結果は，あとで受信を始めても出ません．次の`receive()`は，新しい要求の結果を受け取ります．
* Pythonクライアントの`receiveResponseOnly`は，結果の数が1でないとき，`assert`ではなく`RuntimeError`（サーバの記録の文つき）にします．**例外の型が変わります**（`AssertionError`から`RuntimeError`）．長さ0の結果は`(チャネル数, 0)`の配列で，`errors`の方針（`"warn"`は警告，`"raise"`は`EzSDRError`）に従います．
* 待っている間は，サーバは接続の次の命令を読みません．クライアントのソケットには時間切れを付けていません．古いサーバにつないだ新しいクライアントは，今までどおり待ち続けます．
* 実機では未確認です．詳しくは`docs/v3/usrp.md`の「受信結果の取得で永久に待たない」を参照してください．

## サーバの終わらせ方（#22，#38）

TCPのバイト列，命令，設定JSONは変わりません．
* SIGTERMをSIGINTと同じに扱います．以前は`docker stop`のSIGTERMを受けても終了の処理が走らず（PID 1では無視され），10秒後にSIGKILLで落ちて，ループ送信が止まらないことがありました．`--init`を付けた場合も同じです．今は`SIGTERM received. Stopping the server...`と表示して終了の処理に入ります．
* 一時停止中や，起動時に止めた状態のデバイススレッドを止めるとき，以前は待ちから抜けませんでした．今は`onResume`・`onStart`を呼ばずに終わります．
* 終了の処理は，すべてのコントローラを先に止めてから，一つの期限（15秒）でまとめて待ちます．以前は，コントローラごとに最長10秒ずつ待ちが重なっていました．
* 期限までに終わらないスレッドがあれば，そのスレッドの装置は破棄せず（使用中の装置を壊さないため），標準出力と記録（`DEVICE_ERROR`，出どころ`shutdown`）に残します．ほかの装置は今までどおり破棄します．終了コードは変わりません．
* 受信結果の取得を待っている間に終了の合図が来たら，待ちを切り上げて長さ0の結果を返します（`COMMAND_REJECTED`，`server is shutting down`）．
* シグナルハンドラは標準出力を使わず，旗とシグナル番号を書くだけにしました．表示は通常の経路で一度だけ出します．
* 一時停止中にkillされたスレッドは，後ろに積まれたタスク（開始など）と`onRunTick`も実行せずに終わります．kill後に積まれたタスクは実行されません．
* 応答の送信は，送れない時間を1秒単位で合計します．通常の60秒の時間切れ（#25）は変わりませんが，終了の合図が立っていれば，クライアントが読まなくても1単位で打ち切ります（`COMMAND_REJECTED`，`Send aborted: server is shutting down`）．
* デバイススレッドはdaemonにしました．期限（15秒）までに終わらないスレッドがあっても，プロセスは終了します．
* `docker stop`は既定で10秒しか待たないので，`docker stop -t 40`を勧めます（`docs/v3.md`）．
* 実機では未確認です（Replayの送信中に`docker stop`して止まることの確認が残っています）．

## 配布イメージの土台をbusyboxに（#39）

配布イメージ（`ghcr.io/k3komatsu/ezsdr`）の土台を，Ubuntuから`busybox:1.37-musl`に替えました．Ez-SDRが使う共有ライブラリ（libcを含む）は今までどおり`/bundle`に入れ，glibcのローダはビルダー段のものを`/lib64`に置きます．`/bundle`のライブラリとezsdrは，シンボルを落として小さくしています．イメージの大きさは次のとおりです．

| UHD | 以前 | 今回 |
|---|---|---|
| 4.7 | 173MB | 52.4MB |
| 4.8 | 173MB | 52.6MB |
| 4.9 | 174MB | 53.1MB |
| 4.10 | 218MB | 57.7MB |
| 4.11 | 256MB | 92.2MB |

* `docker run`の使い方（`cat settings.json | docker run -i --rm --init --net=host <image>`，`--port`などの引数）は変わりません．
* イメージに`bash`と`apt`は無くなりました．このイメージを`FROM`にして`apt-get`する使い方はできません．中に入るときは`docker run -it --rm --entrypoint sh <image>`を使います．
* `/exported`に配るのは`ezsdr.py`と`sigdatafmt.py`だけになりました．以前は`test_*.py`も入っていました．

## 実行中に周波数と利得を変える（#40）

`setParam`・`getParam`で，装置の中心周波数と利得を，サーバを起動し直さずに変えたり読んだりできます．対応する装置は`MultiUSRP`，`UHD_RFNoC`（`USRP_TX_LoopDRAM`は`UHD_RFNoC`として動くので同じです），`HackRF`です．TCPの命令の番号とバイト列，Pythonの関数は変わりません．

```python
import json
c = ezsdr.EzSDRClient(ip, port)

c.setParamToDevice("USRP0", "tx-freq", "2.452e9")                  # USRP0の送信の全チャネル
c.setParamToDevice("USRP0", "rx-gain", json.dumps({"value": 20, "for-channels": [1]}))   # MultiUSRPの受信チャネル1だけ
c.setParamToDevice("USRP1", "tx-gain", json.dumps({"value": 10, "for": ["0/Radio#0:0"]}))  # UHD_RFNoCのRadioのポート
print(json.loads(c.getParamFromDevice("USRP0", "tx-freq")))        # {"0": 2452000000.0}
```

* キーは`tx-freq`，`rx-freq`（Hz）と`tx-gain`，`rx-gain`（dB．`HackRF`は送信がTX VGA，受信がLNA）です．レート，アンテナ，帯域幅，`"lo_offset"`は変えられません．
* 変えられるのは，設定でその向きに設定したチャネル（Radioのポート）だけです．対象を絞る書き方は`"for-channels"`（`MultiUSRP`），`"for"`（`UHD_RFNoC`）で，`HackRF`は数値だけです．
* 時刻を指定した変更はできません．値に`"time"`など知らない項目があると断ります．
* 範囲外の値は，UHDのように丸めずに断ります（`COMMAND_REJECTED`）．何も変わりません．`HackRF`も，libhackrfを呼ぶ前に断ります（周波数は1 MHz〜7250.999999 MHz，送信の利得は0〜47，受信の利得は0〜40の整数）．UHDが範囲を複数の区間で返すときは，区間の間の値も断ります．
* 送受信の最中でも変えられ，送受信は止まりません．切り替えの間は信号が乱れます．
* `getParam`は，対象をキーにしたJSON（`{"0": 2450000000.0}`）で，実際に設定されている値を返します．`HackRF`は最後に設定した値です．
* **送信の利得を上げると，送信の電力が上がります．** サーバは，範囲の検査のほかには止めません．
* 古いサーバ（v3.0.28まで）は，黙って無視します．`getParamFromDevice`は`"null"`（`HackRF`は空の応答でPythonでは`None`）を返しますが，新しいサーバも断ったときは`"null"`を返すので，戻り値では見分けられません．知らないキーを送って，記録簿に`unknown key`が記録されるかで見分けます．
* 限界：LOを複数のチャネルで共有する装置（B210，N310など）では，`"for-channels"`で1つだけ変えても，同じLOの他のチャネルも変わることがあります（UHDの文書に基づく．未確認）．`getParam`で確かめてください．X300・X310のUBX・OBXでは起きないと読めます（推測）．
* 実機（X300，HackRF）で確かめる手順は`client/examples/setparam_bench/README.md`にあります．**未確認です．**

## HackRF Proに対応（#36）

HackRF Proを，HackRF Oneと同じ`"type": "HackRF"`で使えます．装置を開いた直後に`hackrf_board_id_read`で種類を見分けます（Proはboard id 5）．TCPの命令，Pythonクライアント，設定のキーは変わりません．**実機では未確認です**（`client/examples/setparam_bench/README.md`の「HackRF Pro」）．

```json
"HackRF_0": {"type": "HackRF", "mode": "TX", "serial": "<ProのシリアルNo.>", "rate": 20e6, "freq": 2.4e9, "useRFAmp": false, "gain": 31}
```

設定例は`config_examples/hackrf_pro_tx_rx.json`です．起動すると，次の1行が出ます．

```
	board: HackRF Pro (board id 5), firmware: 2026.01.3
```

* **libhackrfをv2026.01.3に上げた**（配布イメージ`docker/v3_prebuild/Dockerfile`と開発用の`docker/devenv_uhd4.7/Dockerfile`）．上流がProに求める版です．v2024.02.1からの差で，Ez-SDRが呼ぶ関数のコードは変わっていません（ソースの差分を読んだ）．Oneのファームウェアを上げる必要はありません．Proのファームウェアはv2026.01.3を勧めます（v2026.01.1より前はProに対応しません）．
* **周波数の範囲**：Oneは1 MHz〜7250.999999 MHz（今までどおり），Proは100 kHz〜7250 MHz．周波数は整数Hzに丸めて装置へ渡し，上限は「装置へ渡す整数Hzの上限」です（Proの`7250000000.5`は`7250000000` Hzになります）．Proの公称の動作範囲は100 kHz〜6 GHzで，6 GHzより上はファームウェアが受けるだけです．起動時の`"freq"`と`setParam`の`tx-freq`・`rx-freq`の両方に使い，外れると断ります（起動は`devices.<名前>.freq`，`setParam`は`COMMAND_REJECTED`）．Proの`COMMAND_REJECTED`は`setParam tx-freq: 7250000001 is out of range [100000, 7250000000] for channel 0`の形です．
* **Proで`"HW_sync": true`は起動時に断ります**（`devices.<名前>.HW_sync: not supported on HackRF Pro in this version ...`）．Proのトリガーは，P1・P2の端子に割り当てないと入らず，この版にはその設定が無いためです．`false`は通ります．
* **One用の設定はProでも受けますが，効かない値には起動時に警告を出します**（起動は止めません．Oneでは出ません）．
  * `"bw"`：Proでは無視されます（フィルタ幅は`"rate"`から決まります）．
  * 送信の`"gain"`が32〜47：31と同じです（TX gainは31で頭打ち）．
  * 受信の`"gain"`（LNA）が8，24，40（8の倍数に切り下げた値）：それぞれ0，16，32と同じです（LNAは3段で，0と8，16と24，32と40が同じ）．
  * 実行中の`setParam`で`tx-gain`に32〜47を送るのは，今までどおり受けます（警告も記録もありません）．`getParam`は最後に設定した値を返します．
  ```
  [EzSDR] WARNING: devices.HackRF_0.gain: 47 has the same effect as 31 on HackRF Pro (the TX gain stops rising at 31).
  ```
* **給電と向きの切り替え（ソースで確かめた．実機で未確認）**：v2024.02.1以降のファームウェア（One・Pro．`user_config.c`はv2024.02.1にもあります）は，別のツールが設定した「モード切り替え時のBias-T」を適用し，`"useANTPwr": false`を上書きしうるので，RF機器をつなぐ前に装置をリセットしてください．また，サーバを起動する前に，毎回，装置をリセットしてください．v2026.01.3のファームウェアは同じ中心周波数への設定で再同調を省くため，リセットせずに同じ周波数のまま向き（RXからTX，TXからRX）を替えると，前の同調が残りうるためです．
* **対応していないもの**：拡張精度・半精度（libhackrfにAPIが無い），P1・P2の割り当て，clkinの切り替え，狭帯域フィルタ，FPGAの差し替え．
* 既知の問題（上流）：Proの受信をちょうど2580 MHzに合わせると約220 MHz低くなる報告（上流#1825）は，v2026.01.3に入っているか未確認です．Proで送信できない報告（上流#1782）も未確認です．

## bladeRF 2.0 microに対応（#37．受信，ループ送信，`setParam`）

bladeRF 2.0 micro（xA4）を`"type": "BladeRF"`で使えます．**できるのは受信（`<名前>:RX:0`），ループ送信（`<名前>:TX:0`），`setParam`・`getParam`です．****実機では未確認です**（`client/examples/bladerf_bench/README.md`の手順）．設定・時刻の意味・FPGAの与え方・制限は`docs/v3/bladerf.md`です．

```json
"BLADE0": {"type": "BladeRF", "serial": "f12ce1037830a1b27f3ceeba1f521413", "rate": 10e6,
           "tx-freq": 2.45e9, "tx-gain": 30, "tx-bw": 10e6,
           "rx-freq": 2.45e9, "rx-gain": 30, "rx-bw": 10e6, "srvfmt": "ComplexFloat32"}
```

設定例は`config_examples/bladerf2_micro_trx.json`です．

* **`"mode"`は無く**，`tx-freq`・`rx-freq`を書いたほうの向きを使えます．利得（`tx-gain`・`rx-gain`）は必須で，受信は必ず手動（AGCにしない）です．`serial`は省けますが，省いて二台以上つながっているときは断ります．サーバ側の型は`ComplexFloat32`（既定）と`ComplexInt16`（満尺32767）です．
* **時刻の原点は，最初に届いた時刻つきの開始の命令の時点です**（起動後，または`set_time_unknown_pps_to_zero`の後）．PPS・UTC・複数の装置の間の時刻は合いません．遅れた受信の始め直し（`RX_LATE_COMMAND`）は`MultiUSRP`と同じ流れです．
* **FPGAの画像（`hostedxA4.rbf`）はイメージに入れません．** `BLADERF_SEARCH_DIR`でマウントするか，装置のフラッシュに書いておきます．FPGAが読み込まれていなければ起動時に断ります．ファームウェアとFPGAの書き換えはサーバからは行いません．
* **DockerのlibbladeRFを2023.02から2025.10（2.6.0）に上げた**（配布イメージと開発用の`docker/devenv_uhd4.7/Dockerfile`）．ファームウェアv2.5.0以降の装置は，2023.02では使えないためです．`bladeRF-cli`は，ビルダー段に残します（実機の確かめの最初に版とFPGAを読むのに使います）．
* **送信は，開始から停止までだけ送信側を有効にします**（受信側は開いている間ずっと有効のままで，時刻のカウンタを止めません）．開始時刻が過ぎていたら，`MultiUSRP`のように遅れた間のサンプルを捨てて続けるのではなく，`TX_TIME_ERROR`を記録してすぐ（今から50 ms先に）始めます（信号は先頭から送りますが，時刻は揃いません）．**送信のunderrunは，libbladeRFもFPGAも知らせないので，ホストの側で装置の時刻と書いた位置を0.1秒に一度比べて`TX_UNDERFLOW`を記録します．溜まり（およそ34〜250 ms分）の中に収まる遅れは記録されません**（`docs/v3/bladerf.md`）．`TX_SEND_FAILED`は`bladerf_sync_tx`の失敗で，失敗したバーストは再送せず，停止して開始し直すと復帰します．underrunを検出した送信の停止は，古い波形がFPGAのFIFOに残らないよう，ホストのバッファーとFIFOの分だけ待ってから無効にします．
* `setParam`・`getParam`は`tx-freq`，`rx-freq`，`tx-gain`，`rx-gain`．利得は整数だけで，範囲は装置に聞きます．
* 同じ`BladeRF`のストリーマー（`<名前>:RX:0`，`<名前>:TX:0`）を二つ以上のコントローラが参照する設定，`serial`の前方一致が二台以上に当たる設定は，起動時に断ります．
* 型の名前の誤りの文面の`Available:`に`'BladeRF'`が加わりました．
