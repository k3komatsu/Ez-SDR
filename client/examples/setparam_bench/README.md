# setParam・getParam で周波数と利得を変える機能の実機試験（#40）

`setParam`・`getParam`の`tx-freq`，`rx-freq`，`tx-gain`，`rx-gain`（`MultiUSRP`，`UHD_RFNoC`，`HackRF`）を実機で確かめる手順です．ハードウェアなしで確かめたのは，値の読み取り（D言語の`unittest`），`HackRF`の断る経路，`dub test`（UHD 4.7〜4.11の5組）だけです．**UHDを呼ぶ経路（対象の引き当て，範囲の検査，周波数と利得の設定），送受信の最中の切り替えが安全であること，`HackRF`の設定は，この試験で初めて動きます．**

**送信する手順と，送信の利得を上げる手順の前には，毎回，配線とアッテネータをオーナーに確認します．** 利得を上げる`setParam`も，送信する命令として扱います．利得は，アッテネータの先の受信器が壊れない値から上げません．**利得を上げる操作は，どの手順でも，1回ごとに確認します**（台本は`tx-*`の`set`で毎回確認を求めます．`--yes`は使わないか，使うときも手順の区切りでオーナーに確認します）．台本（`setparam_bench.py`）は，送信しうる命令の前に確認を求めます（`--yes`で省略）．

**台本が途中で止まったら，送信が続いていることがあります．** `python3 setparam_bench.py tx stop`を実行します（止まっていても害はありません）．サーバが落ちた，ログに`terminate`が出た，ときはX300の電源を入れ直します．

## 構成（2026-12-07）

X300が2台です．#1（192.168.40.36）はOBX，#2（192.168.47.37）はUBX-160で，各台の自己ループ（`TX/RX` → 30 dBのアッテネータ → 同じ台の`RX2`）に30 dBのアッテネータが入っています．

設計の「X310（送る側）」「X300（受ける側）」は，次のように読み替えます．

- **送る側のX300**：試験の対象のサーバを開く台．
- **受ける側のX300**：送信を見る台．自己ループの配線では，**送る側と同じ台の`RX2`で受ける**（同じサーバの`RX0`を台本の`rx`で読む）．送る台から別の台へ`TX/RX` → アッテネータ → `RX2`とつなぐ場合は，別のEz-SDRサーバ（ポート8889）で受信器として開く．どちらの配線にするかは，オーナーが決めます．別の台で受ける場合，10 MHzを揃えられないときは，周波数の合否の幅を±20 kHzにします．
- 使わないポートには終端器を付けます．

台本の`rx`は，受信のスペクトルのピーク周波数（中心からの差）と平均電力を出します．電力の差（P2，P3）は，同じ条件の`rx`の出力の差で見ます．

## 用意するもの

- サーバの設定（`"args"`の`addr0=...`と，周波数，レート，利得を実機に合わせる）．
  - `MultiUSRP`：`../master_bench/cfg_multiusrp.json`（TRX，10 MS/s）．
  - `UHD_RFNoC`：`../rx_replay_bench/cfg_default_1ch.json`（送信replay，受信default．10 MS/sにするには`"RATE"`を書き換える）．送信を`"default"`にするものは，`../../../config_examples/RFNoC_x310.json`を元にする．**この設定は，`"radios"`の`"for"`に`0/Radio#0:0`と`0/Radio#1:0`が入るので，数値だけの`setParam`は2つのポートに効きます**（`getParam`も2つ返します）．1つだけ変えるときは`"for"`で絞る．
  - `HackRF`：`../../../config_examples/hackrf_one_tx_rx.json`（TX1台とRX1台．`"serial"`を合わせる．`useRFAmp`は`false`にし，アッテネータはオーナーが決める）．
- サーバは，`master`ではなく，この機能を含むブランチ（`work/next`を`master`に載せ直したあと）から，X300のFPGA imageに合うUHDの版でイメージを作って起動する（`../master_bench/README.md`の「サーバの起動」と同じ）．
- OBX（#1）とUBX-160（#2）の周波数と利得の範囲は，UHDが答えます．範囲は台本で確かめません（`p7`の範囲外は，範囲の外であることが確実な値だけ．`tx-gain`の100，`HackRF`の`tx-gain`の48と`tx-freq`の7.3e9）．`p7`は，断られずに値が変わった項目が出たら，そこで止まります．
- PC側のPythonには`numpy`などが要ります（`client/ezsdr.py`が読み込みます）．

```sh
cd client/examples/setparam_bench
python3 setparam_bench.py --help
```

## 試験

台本の例では`USRP0`を装置名，`TX0`，`RX0`をコントローラ名としています．周波数f0は設定の`"freq"`（例：2.4 GHz）です．`tx start`は，中心から+1 MHzの正弦波を送ります．**`tx start`の前に確認します．**

| # | 試験 | 台本 | 合格の基準 |
|---|---|---|---|
| P1 | `MultiUSRP`で，中心f0に+1 MHzの正弦波をループ送信する．受信はf0で続ける．`tx-freq`をf0 + 2 MHzにする | `tx start` → `rx`（ピークが+1 MHz）→ `set tx-freq 2.402e9`（確認）→ `rx`（ピークが+3 MHz．受信の中心はf0のまま） | 受信のスペクトルの山が+1 MHzから+3 MHzへ移る．送信は止まらない．`get tx-freq`が`{"0": 2402000000.0}`に近い値を返す．記録簿は空 |
| P2 | P1のまま，`tx-gain`を10 dB下げる．次に元へ戻す（**戻す前にオーナーに確認する**） | `rx`で電力を測る → `set tx-gain <現在値-10>` → `rx` → `set tx-gain <元の値>`（確認）→ `rx` | 受信の平均電力が10 ± 1.5 dB下がり，戻る．`get tx-gain`が設定した値を返す |
| P3 | 送受信にして，受信を続けながら`rx-freq`をf0 + 2 MHzにする．次に`rx-gain`を10 dB下げる | `tx start` → `rx` → `set rx-freq 2.402e9` → `rx` → `set rx-gain <現在値-10>` → `rx` | 受信の山が+1 MHzから-1 MHzへ移る．受信電力が10 ± 1.5 dB下がる．受信の要求は返り続ける |
| P4 | `UHD_RFNoC`で，P1〜P3を行う．送信は`"default"`と`"replay"`の両方．`../../../config_examples/RFNoC_x310.json`では，replayが`TX0`（`USRP0:TX:0`，`0/Radio#0:0`），defaultが`TX1`（`USRP0:TX:1`，`0/Radio#1:0`）で，受信はdefaultの`RX0`（Radio#0:0）と`RX1`（Radio#1:0）．子基板が1枚のX300にはRadio#1が無いので，defaultの試験は，設定を書き換えて`TX1`の`"connect_to"`を`0/Radio#0:0`にし（`"connections"`のReplayを外す），`RX0`で測る（replayとdefaultを同時には使わない） | replayは`tx start --ctrl TX0`，defaultは`tx start --ctrl TX1`．`set`の値を`{"value": 2.402e9, "for": ["0/Radio#0:0"]}`にする（default側を書き換えたときも同じ）．測定は`rx --ctrl RX0`（Radio#1を使える台は`RX1`） | 同じ基準．Replayの再生が止まらない．`get tx-freq`のキーが`"for"`に書いた文字列．`"for"`を省くと，設定の`"radios"`に書いた全ポートに効く |
| P5 | 2チャネルの`MultiUSRP`で，`{"value": …, "for-channels": [1]}`を送る．2台のX300を`addr0=…,addr1=…`で開き，チャネル0をOBX（#1），チャネル1をUBX-160（#2）にする（チャネル1の周波数・利得は，各台の自己ループで`rx`を読む） | `set tx-freq '{"value": 2.402e9, "for-channels": [1]}'`（確認）．前後に`get tx-freq` | チャネル1だけが変わる．`get tx-freq`のチャネル0の値は変わらない |
| P6 | 送受信を続けながら，`tx-freq`と`rx-freq`を10 msおきに100回，2つの値の間で切り替える．**サーバは一度に一つの接続しか処理しないので，別の端末からは受信を確かめられない．台本は同じ接続で，切り替えと受信の要求を交互に送る** | `tx start`（確認）→ `p6 --key tx-freq --a 2.4e9 --b 2.401e9`（確認）→ `p6 --key rx-freq --a 2.4e9 --b 2.401e9`．`p6`は周波数のキーだけを受ける（利得は，1回ごとの確認の`set`で行う） | サーバが落ちない．`DEVICE_EXCEPTION`が無い（台本が出す）．受信の要求が毎回返る（台本が`N/N receives returned`を出す）．underflow・overflowの数を記録に残す（合否には使わない） |
| P7 | 断られる命令を送る．`tx-gain`に100，知らないキー，`"mode": "TX"`の装置に`rx-freq`，設定に無いチャネル，`{"value": 1e9, "time": 1}`，JSONでない値，生のNULを含む値，`UHD_RFNoC`のポート番号が不正（`0/Radio#0:4294967296`，`0/Radio#0:0oops`），`HackRF`の範囲外（`tx-gain` 48，`tx-freq` 7.3e9） | `p7 --kind multi`（`UHD_RFNoC`は`--kind rfnoc`，`HackRF`は`--kind hackrf`．送信だけの装置は`--tx-only`を付ける）．**確認する** | どれも`COMMAND_REJECTED`で，`docs/v3.md`のエラーの表の文面（台本が種類と文面でPASS/FAILを出す）．各命令の直後に`get`の値が変わっていない（台本が確かめる）．受信電力が変わらない．接続が切れない |
| P8 | `setParam`の直前と直後に`SimpleClient.sync()`を呼ぶ．**`sync()`は，信号が設定されたTXコントローラの送信を開始する．呼ぶ直前に，毎回，配線とアッテネータをオーナーに確認する** | `sync --key rx-gain`（`sync()`の前に確認 → 同じ値の`setParam` → 2回目の`sync()`の前に確認） | 止まらずに戻る．時刻合わせが今までどおり効く（`RX_LATE_COMMAND`と`DEVICE_EXCEPTION`が記録されない．台本が出す） |
| P9 | `HackRF`（TX）で正弦波を送り，`tx-freq`と`tx-gain`を変える．`HackRF`（RX）で`rx-freq`と`rx-gain`を変える．`tx-gain`に48を送る．`sync()`を呼ぶ．**台本は`--rate 20e6`（設定例のレート）で使い，サーバの型（`ComplexInt8`）に合わせて送受信する** | `--rate 20e6 --dev HackRF_0 tx start`（確認），`set tx-freq`，`set tx-gain`（**毎回確認**）．`--dev HackRF_1 set rx-freq`，`set rx-gain`．`--dev HackRF_0 p7 --kind hackrf --tx-only`．`--dev HackRF_0 sync`（確認） | 山の移動と電力の変化が，受信側（X300，または`HackRF_1`）で見える．`tx-gain`の48は`COMMAND_REJECTED`（`setParam tx-gain: 48 is out of range [0, 47] for channel 0`．libhackrfは呼ばれない）．`sync()`では記録が増えない．`get rx-gain`は8の倍数に切り下げた値 |
| P10 | X300のFPGAに合うUHDの版で行う．余裕があれば，UHD 4.7系でも，P1とP6を行う．**4.7系の比較には，UBX-160の台（#2）を使う（OBXに対応するのはUHD 4.9から）** | P1，P6 | 同じ基準 |

## 確かめていないこと

- UBX-160とOBX以外のドーターボード（CBX，B2xxなど）．範囲外の検査は，UHDの`get_*_range`が返す区間のどれかに入るかで行います．OBXやUBXが実際に返す区間は確かめていません．`HackRF`の周波数の上限（7250.999999 MHz）は，ファームウェアv2024.02.1のソース（`firmware/common/tuning.c`）を読んで決めたもので，6 GHzを超える範囲の動作は確かめていません．
- 送受信の最中の切り替えが安全であること（UHDの文書とソースからの判断．P6が確認）．切り替えの間に信号が乱れる長さ（P1の受信に残る）．
- libusbの同期の転送が，イベントを回すスレッドと並べて使えること（`HackRF`．P9が確認）．
