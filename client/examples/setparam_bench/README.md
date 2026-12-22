# setParam・getParam で周波数と利得を変える機能の実機試験（#40）

`setParam`・`getParam`の`tx-freq`，`rx-freq`，`tx-gain`，`rx-gain`（`MultiUSRP`，`UHD_RFNoC`，`HackRF`）を実機で確かめる手順です．ハードウェアなしで確かめたのは，値の読み取り（D言語の`unittest`），`HackRF`の断る経路，`dub test`（UHD 4.7〜4.11の5組）だけです．**UHDを呼ぶ経路（対象の引き当て，範囲の検査，周波数と利得の設定），送受信の最中の切り替えが安全であること，`HackRF`の設定は，この試験で初めて動きます．**

**送信する手順と，送信の利得を上げる手順の前には，毎回，配線とアッテネータをオーナーに確認します．** 利得を上げる`setParam`も，送信する命令として扱います．利得は，アッテネータの先の受信器が壊れない値から上げません．**利得を上げる操作は，どの手順でも，1回ごとに確認します**（台本は`tx-*`の`set`で毎回確認を求めます．`--yes`は使わないか，使うときも手順の区切りでオーナーに確認します）．台本（`setparam_bench.py`）は，送信しうる命令の前に確認を求めます（`--yes`で省略）．

**台本が途中で止まったら，送信が続いていることがあります．** `python3 setparam_bench.py tx stop`を実行します（止まっていても害はありません）．サーバーが落ちた，ログに`terminate`が出た，ときはX300の電源を入れ直します．

## 構成（2026-12-07）

X300が2台です．#1（192.168.40.36）はOBX，#2（192.168.47.37）はUBX-160で，各台の自己ループ（`TX/RX` → 30 dBのアッテネータ → 同じ台の`RX2`）に30 dBのアッテネータが入っています．

設計の「X310（送る側）」「X300（受ける側）」は，次のように読み替えます．

- **送る側のX300**：試験の対象のサーバーを開く台．
- **受ける側のX300**：送信を見る台．自己ループの配線では，**送る側と同じ台の`RX2`で受ける**（同じサーバーの`RX0`を台本の`rx`で読む）．送る台から別の台へ`TX/RX` → アッテネータ → `RX2`とつなぐ場合は，別のEz-SDRサーバー（ポート8889）で受信器として開く．どちらの配線にするかは，オーナーが決めます．別の台で受ける場合，10 MHzを揃えられないときは，周波数の合否の幅を±20 kHzにします．
- 使わないポートには終端器を付けます．

台本の`rx`は，受信のスペクトルのピーク周波数（中心からの差）と平均電力を出します．電力の差（P2，P3）は，同じ条件の`rx`の出力の差で見ます．

## 用意するもの

- サーバーの設定（`"args"`の`addr0=...`と，周波数，レート，利得を実機に合わせる）．
  - `MultiUSRP`：`../master_bench/cfg_multiusrp.json`（TRX，10 MS/s）．
  - `UHD_RFNoC`：`../rx_replay_bench/cfg_default_1ch.json`（送信replay，受信default．10 MS/sにするには`"RATE"`を書き換える）．送信を`"default"`にするものは，`../../../config_examples/RFNoC_x310.json`を元にする．**この設定は，`"radios"`の`"for"`に`0/Radio#0:0`と`0/Radio#1:0`が入るので，数値だけの`setParam`は2つのポートに効きます**（`getParam`も2つ返します）．1つだけ変えるときは`"for"`で絞る．
  - `HackRF`：`../../../config_examples/hackrf_one_tx_rx.json`（TX1台とRX1台．`"serial"`を合わせる．`useRFAmp`は`false`にし，アッテネータはオーナーが決める）．
- サーバーは，`master`ではなく，この機能を含むブランチ（`work/next`を`master`に載せ直したあと）から，X300のFPGA imageに合うUHDの版でイメージを作って起動する（`../master_bench/README.md`の「サーバーの起動」と同じ）．
- OBX（#1）とUBX-160（#2）の周波数と利得の範囲は，UHDが答えます．範囲は台本で確かめません（`p7`の範囲外は，範囲の外であることが確実な値だけ．`tx-gain`の100，`HackRF`の`tx-gain`の48と`tx-freq`の7.3e9）．`p7`は，断られずに値が変わった項目が出たら，そこで止まります．
- PC側のPythonには`numpy`などが要ります（`client/ezsdr.py`が読み込みます）．

```sh
cd client/examples/setparam_bench
python3 setparam_bench.py --help
```

## 試験

台本の例では`USRP0`をデバイス名，`TX0`，`RX0`をコントローラ名としています．周波数f0は設定の`"freq"`（例：2.4 GHz）です．`tx start`は，中心から+1 MHzの正弦波を送ります．**`tx start`の前に確認します．**

| # | 試験 | 台本 | 合格の基準 |
|---|---|---|---|
| P1 | `MultiUSRP`で，中心f0に+1 MHzの正弦波をループ送信する．受信はf0で続ける．`tx-freq`をf0 + 2 MHzにする | `tx start` → `rx`（ピークが+1 MHz）→ `set tx-freq 2.402e9`（確認）→ `rx`（ピークが+3 MHz．受信の中心はf0のまま） | 受信のスペクトルの山が+1 MHzから+3 MHzへ移る．送信は止まらない．`get tx-freq`が`{"0": 2402000000.0}`に近い値を返す．エラーログは空 |
| P2 | P1のまま，`tx-gain`を10 dB下げる．次に元へ戻す（**戻す前にオーナーに確認する**） | `rx`で電力を測る → `set tx-gain <現在値-10>` → `rx` → `set tx-gain <元の値>`（確認）→ `rx` | 受信の平均電力が10 ± 1.5 dB下がり，戻る．`get tx-gain`が設定した値を返す |
| P3 | 送受信にして，受信を続けながら`rx-freq`をf0 + 2 MHzにする．次に`rx-gain`を10 dB下げる | `tx start` → `rx` → `set rx-freq 2.402e9` → `rx` → `set rx-gain <現在値-10>` → `rx` | 受信の山が+1 MHzから-1 MHzへ移る．受信電力が10 ± 1.5 dB下がる．受信の要求は返り続ける |
| P4 | `UHD_RFNoC`で，P1〜P3を行う．送信は`"default"`と`"replay"`の両方．`../../../config_examples/RFNoC_x310.json`では，replayが`TX0`（`USRP0:TX:0`，`0/Radio#0:0`），defaultが`TX1`（`USRP0:TX:1`，`0/Radio#1:0`）で，受信はdefaultの`RX0`（Radio#0:0）と`RX1`（Radio#1:0）．子基板が1枚のX300にはRadio#1が無いので，defaultの試験は，設定を書き換えて`TX1`の`"connect_to"`を`0/Radio#0:0`にし（`"connections"`のReplayを外す），`RX0`で測る（replayとdefaultを同時には使わない） | replayは`tx start --ctrl TX0`，defaultは`tx start --ctrl TX1`．`set`の値を`{"value": 2.402e9, "for": ["0/Radio#0:0"]}`にする（default側を書き換えたときも同じ）．測定は`rx --ctrl RX0`（Radio#1を使える台は`RX1`） | 同じ基準．Replayの再生が止まらない．`get tx-freq`のキーが`"for"`に書いた文字列．`"for"`を省くと，設定の`"radios"`に書いた全ポートに効く |
| P5 | 2チャネルの`MultiUSRP`で，`{"value": …, "for-channels": [1]}`を送る．2台のX300を`addr0=…,addr1=…`で開き，チャネル0をOBX（#1），チャネル1をUBX-160（#2）にする（チャネル1の周波数・利得は，各台の自己ループで`rx`を読む） | `set tx-freq '{"value": 2.402e9, "for-channels": [1]}'`（確認）．前後に`get tx-freq` | チャネル1だけが変わる．`get tx-freq`のチャネル0の値は変わらない |
| P6 | 送受信を続けながら，`tx-freq`と`rx-freq`を10 msおきに100回，2つの値の間で切り替える．**サーバーは一度に一つの接続しか処理しないので，別の端末からは受信を確かめられない．台本は同じ接続で，切り替えと受信の要求を交互に送る** | `tx start`（確認）→ `p6 --key tx-freq --a 2.4e9 --b 2.401e9`（確認）→ `p6 --key rx-freq --a 2.4e9 --b 2.401e9`．`p6`は周波数のキーだけを受ける（利得は，1回ごとの確認の`set`で行う） | サーバーが落ちない．`DEVICE_EXCEPTION`が無い（台本が出す）．受信の要求が毎回返る（台本が`N/N receives returned`を出す）．underflow・overflowの数を記録に残す（合否には使わない） |
| P7 | 断られる命令を送る．`tx-gain`に100，知らないキー，`"mode": "TX"`のデバイスに`rx-freq`，設定に無いチャネル，`{"value": 1e9, "time": 1}`，JSONでない値，生のNULを含む値，`UHD_RFNoC`のポート番号が不正（`0/Radio#0:4294967296`，`0/Radio#0:0oops`），`HackRF`の範囲外（`tx-gain` 48，`tx-freq` 7.3e9） | `p7 --kind multi`（`UHD_RFNoC`は`--kind rfnoc`，`HackRF`は`--kind hackrf`．送信だけのデバイスは`--tx-only`を付ける）．**確認する** | どれも`COMMAND_REJECTED`で，`docs/v3.md`のエラーの表の文面（台本が種類と文面でPASS/FAILを出す）．各命令の直後に`get`の値が変わっていない（台本が確かめる）．受信電力が変わらない．接続が切れない |
| P8 | `setParam`の直前と直後に`SimpleClient.sync()`を呼ぶ．**`sync()`は，信号が設定されたTXコントローラの送信を開始する．呼ぶ直前に，毎回，配線とアッテネータをオーナーに確認する** | `sync --key rx-gain`（`sync()`の前に確認 → 同じ値の`setParam` → 2回目の`sync()`の前に確認） | 止まらずに戻る．時刻合わせが今までどおり効く（`RX_LATE_COMMAND`と`DEVICE_EXCEPTION`が記録されない．台本が出す） |
| P9 | `HackRF`（TX）で正弦波を送り，`tx-freq`と`tx-gain`を変える．`HackRF`（RX）で`rx-freq`と`rx-gain`を変える．`tx-gain`に48を送る．`sync()`を呼ぶ．**台本は`--rate 20e6`（設定例のレート）で使い，サーバーの型（`ComplexInt8`）に合わせて送受信する** | `--rate 20e6 --dev HackRF_0 tx start`（確認），`set tx-freq`，`set tx-gain`（**毎回確認**）．`--dev HackRF_1 set rx-freq`，`set rx-gain`．`--dev HackRF_0 p7 --kind hackrf --tx-only`．`--dev HackRF_0 sync`（確認） | 山の移動と電力の変化が，受信側（X300，または`HackRF_1`）で見える．`tx-gain`の48は`COMMAND_REJECTED`（`setParam tx-gain: 48 is out of range [0, 47] for channel 0`．libhackrfは呼ばれない）．`sync()`では記録が増えない．`get rx-gain`は8の倍数に切り下げた値 |
| P10 | X300のFPGAに合うUHDの版で行う．余裕があれば，UHD 4.7系でも，P1とP6を行う．**4.7系の比較には，UBX-160の台（#2）を使う（OBXに対応するのはUHD 4.9から）** | P1，P6 | 同じ基準 |

## HackRF Pro（#36）

HackRF Proに対応したこと（`"type": "HackRF"`のまま，起動時にboard idで見分ける，周波数の範囲，起動時の警告，libhackrf v2026.01.3）を実機で確かめる手順です．**実機では何も確かめていません**（ハードウェアなしで確かめたのは，範囲と警告の判定の`unittest`，台本の`py_compile`と`dub test`だけです）．機材は，HackRF Pro 2台（P-A，P-B），HackRF One 1台以上，アッテネータ，SMAケーブルです．受信にX300を使ってもよい（アッテネータの値はX300の入力の許容に合わせて，オーナーが決めます）．設定は`../../../config_examples/hackrf_pro_tx_rx.json`（`"serial"`を合わせる．`"useRFAmp": false`，`"useANTPwr": false`のまま）です．

**送信する手順（T3〜T6）の前には，毎回，配線とアッテネータと利得（`"useRFAmp"`，`"gain"`）をオーナーに確認します．確認が取れるまで，送信するコマンドを実行しません．** 送信しない手順でも，アンテナ端子には何もつながないか，アッテネータを入れます．Proは`"useANTPwr"`でRF端子に3.3 Vを出せるので，`false`のままにします（ただし，次のT0の設定の確認を先に行う）．

**リセットの規則（HackRF ProとOne）：サーバーを起動する前には，T6の(d)(e)の2回目の起動を除いて，毎回，使うデバイスのすべて（送信側，受信側）を`HT hackrf_spiflash -R -d <シリアル>`でリセットします**（USBの抜き差しでもよい．`HT`は下を見る）．v2026.01.3のファームウェアは，適用済みの中心周波数を覚えていて，同じ値への設定では再同調を省くので（`firmware/common/radio.c`の`applied_freq`），Proを受信の役の2.4 GHzのあと，リセットせずに送信の役の2.4 GHzで開くと，送信が10 MHz低く出た（直す前の実機の測定．2.4 GHzだけで確認）．サーバーは，Proの起動時に受信で一度切り替えて，この記憶を目的の周波数と違う値にする（#36）ので，T6(d)(e)の2回目の起動の前の手でのリセットは要らない．サーバーを通さないツール（T0，T7）のため，またOneのために，この規則は残す．リセットすると，この記憶とBias-Tの設定が既定に戻ります．以降の各試験は，この規則に従うものとします（試験の前に，使うデバイスをリセットし，数秒待って`HT hackrf_info`で見えることを確かめる）．

**送信を止めて配線を替える順序（T3，T4，T5，T6のすべての試験と，T6のすべての配線）：**

1. 送信側のサーバーに`python3 setparam_bench.py --dev HackRF_0 tx stop`を送る（新しい接続で送る．台本が戻っても，ループ送信は，この`tx stop`かサーバーの停止まで続く）．
2. **止まったことを確かめる．** 受け手で`python3 setparam_bench.py --rate 20e6 --dev HackRF_1 rx`を実行し，ピークが消える（平均電力が送信中より20 dB以上下がる）ことを見る．消えなければ，サーバーを止め（Ctrl-C），送信側のProを`hackrf_spiflash -R -d <シリアル>`でリセットするか，USBを抜いてから，次へ進む．
3. 配線を替える．
4. **オーナーが，配線，アッテネータ，利得（`"useRFAmp"`，`"gain"`）を確かめる．**
5. `tx start`（台本も確認を求める）で送信を始める．

サーバーのイメージは，この機能を含むブランチから，UHD 4.10で作ります（`docker build ... --build-arg UHD_VERSION=v4.10 --build-arg LDC_VERSION=1.41.0 -t ezsdr-pro:uhd4.10 .`）．**配布イメージの実行段（busybox）には`hackrf_info`が入っていません．** 版の確認と，T0・T7のツールには，同じDockerfileのビルダー段（`--target builder`，タグは`ezsdr-pro-builder:uhd4.10`など）のイメージの`hackrf_info`，`hackrf_biast`，`hackrf_spiflash`，`hackrf_clock`を使います（この段のlibhackrfとhackrf-toolsはv2026.01.3です）．どちらのコンテナも`--privileged -v /dev/bus/usb:/dev/bus/usb`でUSBを渡します（USBをコンテナへ渡す標準的な書き方．未確認）．以下，`HT`は`docker run --rm --privileged -v /dev/bus/usb:/dev/bus/usb ezsdr-pro-builder:uhd4.10`の略です．

**台本（`setparam_bench.py`）：** `tx start --len 1337`で，256の倍数でない長さの信号を送れます．`rx --n 1048576 --save results/t3_rx.npy --hold 10`は，受信のピークと平均電力を出し，**短い窓（64サンプル）のパワーの移動平均の，最小と中央値の比**（`dip`，dB．送信側に入ったゼロや欠けは，受信では雑音が乗って厳密な0にならないので，これで見る）と，0が続く最長の長さ（参考．合否には使わない）を出し，IQを保存し，最初の受信のあと10秒間受信を続けて，**受信開始の時点から終了後までのエラーログ**（`TX_UNDERFLOW`・`RX_OVERFLOW`・`DEVICE_ERROR`・`DEVICE_EXCEPTION`が増えていないこと）をPASS/FAILで出します．**送信（`tx start`）にも受信（`rx`）にも`--rate 20e6`を付けます**（省くと，送信の正弦波の周波数と受信のピークの周波数が10 MS/sで計算されます）．`--save`の保存先のディレクトリは，台本が作ります．**`dip`の合否の値（最小が中央値から6 dB以内）は仮の値です．実機の結果を見て見直します．**

| # | 試験 | 送信 | 手順 | 合格の基準 |
|---|---|---|---|---|
| **T0** | **RFケーブルをつなぐ前の設定の確認，版とboard idを読むだけ**（最初に行う．サーバーは起動しない） | しない | **(a) アンテナ端子には何もつながず，**Pro 2台とOneのそれぞれで，`HT hackrf_spiflash -R -d <シリアル>`でデバイスをリセットする（USBの抜き差しでもよい）．Proのファームウェア（v2026.01.x）は，モード切り替えのたびに，別のツールが設定した「RX・TX・OFFに入るときのBias-T（RF端子の給電）の設定」を適用し，`"useANTPwr": false`を上書きしうる．この設定はファームウェアのRAMにだけあり（`firmware/common/user_config.c`の静的変数），リセットかUSBの抜き差しで既定（RX・TXでは変えず，OFFで切る）に戻る．**hackrf-toolsに，この設定を読むコマンドは無い**（`hackrf_biast`は書くだけ）．そのため，読まずにリセットで既定に戻す．念のため`HT hackrf_biast -R -d <シリアル>`（全部を既定に戻す）も実行してよい．(b) 1台ずつUSBにつなぎ，`HT hackrf_info`を実行する．Pro 2台とOneのすべての出力を記録する | リセットのコマンドが成功する．Pro：`Board ID Number: 5 (HackRF Pro)`，`Firmware Version`と`API`，`Hardware Revision`，シリアルが読める．One：board idが2か4．**Proのファームウェアがv2026.01.3より古いときだけ，ここで止めて，上げるかをその場でオーナーに聞く**（上げるのは`hackrf_spiflash -w hackrf_pro_usb.bin`で，オーナーが決めたときだけ．Oneは書き換えない）．v2026.01.3以上ならそのまま進む．`hackrf_info`がProを見つけない，または`Firmware does not support hardware platform`と出たら不合格（原因を調べるまで先へ進まない） |
| T1 | Proが起動時に見分けられる | しない | P-Aを`"mode": "RX"`，`"rate": 20e6`，`"freq": 2.4e9`，`"gain": 16`で起動する（アンテナ端子は終端か開放）．`rx --rate 20e6`で1回受信する | 起動の出力に`board: HackRF Pro (board id 5), firmware: <T0と同じバージョン>`．受信が返り，サンプルがすべて0ではない．エラーログに`DEVICE_ERROR`が無い |
| T2 | 範囲の検査と警告 | しない | (a) P-Aの`"freq"`を`7250000001`，`99999`にして起動する．(b) `100000`と`7250000000`で起動する．(c) T1の構成で受信しながら，`rx-freq`に`7250000001`，`99999`，`100000`，`7250000000`を送り，`getParam`を読む．(d) `"HW_sync": true`で起動する．(e) Oneで`"freq": 7250999999`を起動し，`rx-freq`に`7250999999`と`999999`を送る．**あわせて，Oneを`"freq": 999999`で起動する．** (f) Proに`"bw": 20e6`と，`"mode": "TX"`で`"gain": 47`，`"mode": "RX"`で`"gain": 24`を書いて起動する．さらに`"mode": "TX"`で`"gain": 48`，`"mode": "RX"`で`"gain": 41`を書いて起動する．(g) Oneに(f)の最初の設定で起動する | (a) 終了コード1，`devices.<名前>.freq: ... out of range [100000, 7250000000] for HackRF Pro`．(b) 起動する．(c) 範囲外の2つは`COMMAND_REJECTED`で値が変わらない．範囲内の2つは`DEVICE_ERROR`なしで`getParam`が変わる（**`DEVICE_ERROR`が出たら，範囲がファームウェアと合っていない．不合格**）．(d) 終了コード1，`devices.<名前>.HW_sync`．(e) Oneは起動し，`7250999999`を受け，`999999`を断る．**`"freq": 999999`の起動は，終了コード1で，`devices.<名前>.freq: 999999 is out of range [1000000, 7250999999] for HackRF One`で断られる（Q4）．** (f) 起動し，`[EzSDR] WARNING: devices.<名前>.bw: ignored on HackRF Pro ...`，`gain: 47 has the same effect as 31 ...`，`gain: 24 has the same effect as 16 ...`が出る．`bw`の行は`baseband filter bandwidth requested: ... (ignored on HackRF Pro)`で，設定したようには読めない．`gain: 48`と`gain: 41`は互換の警告を出さず，`hackrf_set_txvga_gain failed`などで起動が止まる．(g) 警告は出ない（`bw`の行は`baseband filter bandwidth set: ...`） |
| T3 | Pro → Proの送受信 | **する（事前にオーナーへ確認）** | P-Aのアンテナ端子 → アッテネータ → P-Bのアンテナ端子．`hackrf_pro_tx_rx.json`（`"useRFAmp": false`，送信の`"gain"`はオーナーが決めた値）．**上の「送信を止めて配線を替える順序」の4まで（オーナーの確認）を済ませてから**，`python3 setparam_bench.py --rate 20e6 --dev HackRF_0 tx start --len 1337`（確認．中心から約1 MHzの正弦波を，256の倍数でない1337サンプルで送る．台本が実際の周波数を出す）．続けて`python3 setparam_bench.py --rate 20e6 --dev HackRF_1 rx --n 1048576 --save results/t3_rx.npy --hold 10`．終わったら，上の順序の1，2で送信を止める | 受信のピークが，`tx start`が出した周波数（約+1 MHz）にある（鏡像の-1 MHzではない．スペクトルの反転が無い）．**受信の平均電力が雑音より20 dB以上高いとき，`dip`が-6 dB以内（最小が中央値より6 dBより下がらない）**（周期的なゼロや欠けが無い．保存した`results/t3_rx.npy`でも確かめられる．6 dBは仮の値）．`--hold 10`の観測区間のPASS（`TX_UNDERFLOW`・`RX_OVERFLOW`・`DEVICE_ERROR`・`DEVICE_EXCEPTION`が増えない）．止めたあと，ピークが消える |
| T4 | Proの受信の周波数（上流#1825） | **する（T3と同じ確認）．CWを送るので，送信ありの試験です** | T3の配線のまま，送信を止めて（上の順序の1，2），オーナーが確認し，P-Aで`--rate 20e6 --dev HackRF_0 tx start --tone 1e6`のあとに`set tx-freq 2.5795e9`（確認）して，CWを2580.5 MHzに出す．P-Bの`rx-freq`を2579e6，2580e6，2581e6に変え，そのつど`--rate 20e6`の`rx`で見る．終わったら送信を止める | 3つとも，CWが「2580.5e6 - 中心周波数」の位置（+1.5，+0.5，-0.5 MHz）に見える．2580e6だけ見えない（約220 MHzずれている）なら，上流#1825がこのファームウェアにもある．**不合格にはせず，文書の既知の制限に書く** |
| T5 | 実行中の利得と周波数（Pro） | **する（事前にオーナーへ確認．利得を上げる手順を含む）** | T3の構成（順序の4まで済ませる）で，`tx-gain`を0 → 16 → 31 → 47，`rx-gain`を0 → 8 → 16 → 24 → 32 → 40，`tx-freq`と`rx-freq`を2.4e9 → 2.45e9に変え，そのつど`--rate 20e6`の`rx`で受信の電力を記録する．**`tx-gain`を上げる前に毎回確認する**（台本の`set`が求める）．終わったら送信を止める | `tx-gain`は0 < 16 < 31で電力が上がり，31と47は同じ（±1 dB）．`rx-gain`は3段（0 = 8 < 16 = 24 < 32 = 40）．周波数を両方変えたあとも峰が+1 MHzにある．どれも`DEVICE_ERROR`なし |
| T6 | Oneが今までどおり動く（libhackrfを上げた影響が無い）．役を替える切り替え | **する（配線を替えるたびに，上の順序で停止 → 確認 → 開始）** | **通常：** (a) One → Pro，(b) Pro → Oneを，T3と同じ手順で（`hackrf_pro_tx_rx.json`の`"serial"`をOneとProに合わせる）．Oneのファームウェアは書き換えない．Oneが2台あれば(c) One → Oneを`hackrf_one_tx_rx.json`で（`"useRFAmp"`と`"gain"`はオーナーが決める）．**各配線の前に，そのデバイスを`HT hackrf_spiflash -R -d <シリアル>`でリセット（またはUSBの抜き差し）してから，サーバーを起動する．** **別記（リセット無しの役替え）：** (d) **P-AとP-Bをリセットしてから**，P-AをRXの役で2.4 GHzで起動し，`rx`を1回実行する → サーバーを止める（P-Aはリセットせず，USB給電も保つ）→ **リセットせず**，同じP-Aを`"mode": "TX"`，`"freq": 2.4e9`で起動し直し，P-BをRX（2.4 GHz）にして，T3と同じ手順で送受信を確かめる（配線の順序は同じ）．(e) 同様に，TXの役のあとRXの役にも替える．**(e)の前に，(d)で使ったP-BとP-Aをリセットする**（P-Bは(d)でRXの2.4 GHzに入っているため）．そのうえで，P-AをTXの2.4 GHzで起動して送受信を確かめ，送信を止めて（順序の1，2）サーバーを止め，リセットせずにP-AをRXの2.4 GHzで起動し直す（P-BはTXの役にし，P-Bもリセットせずに，(d)の逆の向きで確かめる）．(d)(e)の結果は，通常の(a)〜(c)とは**別に**記録する．**サーバーが起動時にProの同調の状態を初期化するようになったので（#36），(d)(e)の2回目の起動の前に手でリセットしなくても，Proは正しく出るはず（それを確かめる）** | (a)(b)(c)ともT3の基準を満たす．Oneの起動の出力に`board: HackRF One (board id 2または4), firmware: <T0と同じバージョン>`．**(d)(e)（合格の基準．サーバーは起動時にProの同調の状態を初期化する．#36）：** 2回目の起動の前に，手でのリセットも，USBの抜き差しもしない．(1) サーバーの標準出力に`HackRF Pro: warmed up the tuning state (RX at <経由の周波数> Hz, then back to <周波数> Hz)`が出る．(2) 受信の山が約+1 MHzにあり，10 MHzずれない．(3) T3のそのほかの基準（電力など）を満たす．満たさなければ，手でリセットしてからやり直し，通るかどうかで切り分ける（通るなら初期化が効いていない）．**(f) 初期化のあと，開始の前の`setParam`：** P-AをTXの2.4 GHzで起動し（起動の出力に`warmed up the tuning state (RX at 2401000000 Hz, ...)`），送信を始める前に，`set tx-freq 2.401e9`（経由の周波数と同じ値．確認のため）に変えてから，T3と同じ手順で+1.002 MHzの正弦波を送る．受け手（P-B）を2.401 GHzにして，山が+1.002 MHzにあり，10 MHzずれない（直す前の実装では，この操作で同調が省かれうる．#36）．標準出力に`HackRF Pro: warmed up the tuning state again (RX at 2402000000 Hz, then back to 2401000000 Hz) because the new frequency equals the previous detour`が出る（やり直した印）．エラーログに`DEVICE_ERROR`が無い．**直す前の実機の結果（2026-12-21．直す前は，同調表の省略が実害になることを確かめた）：(d)は，P-AをRXの2.4 GHzのあと，リセットせずにTXの2.4 GHzで開くと，+1.002 MHzの正弦波が受け手で−8.9975 MHzに出た（10 MHz低い．強さは正常）．(e)の向き（TXのあとRX）はずれず，リセットすれば正しく出た．直した後は，起動時の初期化でずれないことを確かめる**（上流の挙動はHackRF One（2024.02.1）には無い） |
| T7 | Proのclkoutと外部クロック（任意） | しない | **P-Bはサーバーから開かない**（設定にP-Aだけを書き，P-Bの送受信もしない）．P-Aに`"clkout": true`で起動．P-AのP2 → P-BのP1をSMAでつなぐ．`HT hackrf_clock -i -d <P-Bのシリアル>`でP-BのCLKINの検出を見る（シリアルを指定しないと別の機体を読む．サーバーが開いているP-Aは開けない） | P-Bが外部クロックを検出する．確かめられなければ「未確認」と記録する．**実機の結果（v2026.01.3）：P-Bは，CLKINがP1のときだけ検出する（起動時はP22．`hackrf_debug -C 0 -d <P-Bのシリアル>`でP1にすると検出し，リセットするとP22に戻る）．Ez-SDRはProを開くときにP1にするようになった（#36）．確かめるには，次の順で行う（この順なら，Ez-SDRがP1にしなければ合格しない）．(1) P-Aのclkoutを出したまま，P-Bをリセットする．(2) `HT hackrf_clock -i -d <P-Bのシリアル>`で検出**しない**ことを見る．(3) P-Bを受信の役だけのEz-SDRのサーバーで開き，`CLKIN set to P1`の行を確かめて，止める．(4) P-Bをリセットせずに(2)をもう一度行い，検出することを見る．これは検出の確認で，外部クロックを基準に送受信したことまでは確かめない** |

X300で受けるときは，T3とT5の受信側をX300（`MultiUSRP`のRX）に替えます．合否の基準は同じです．**このとき，`--hold`が読むエラーログはX300側のサーバーのものだけで，送信側（HackRF）のサーバーの`TX_UNDERFLOW`・`DEVICE_ERROR`は含まれません．** 送信側のサーバー（別のポート）に，観測区間の前後で`python3 setparam_bench.py --port <送信側のポート> --dev HackRF_0 get tx-freq`を実行し（`get`は記録を表示します），区間中に増えた記録が無いことを見ます．Proが送信しないとき（T3で何も受からない）は，上流#1782（Proで送信できない）がopenです．そこで止めて，オーナーに知らせます．結果はissue #36に残します．

## 確かめていないこと

- UBX-160とOBX以外のドーターボード（CBX，B2xxなど）．範囲外の検査は，UHDの`get_*_range`が返す区間のどれかに入るかで行います．OBXやUBXが実際に返す区間は確かめていません．`HackRF`の周波数の上限（7250.999999 MHz）は，ファームウェアv2024.02.1のソース（`firmware/common/tuning.c`）を読んで決めたもので，6 GHzを超える範囲の動作は確かめていません．
- 送受信の最中の切り替えが安全であること（UHDの文書とソースからの判断．P6が確認）．切り替えの間に信号が乱れる長さ（P1の受信に残る）．
- libusbの同期の転送が，イベントを回すスレッドと並べて使えること（`HackRF`．P9が確認）．
