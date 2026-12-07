# HANDOFF：現状と次の作業

このファイルには、今どこまでできていて、次に何をするかだけを書く。終わった作業の詳しい記録は、issue とコミットに残す。作業の決まりは [AGENTS.md](AGENTS.md) にある。

最終更新：2026-12-08

## 1. 今の作業：Replay ブロックによる受信（issue #9）

USRP X3xx の Replay ブロック（装置の DRAM）を使った受信を、`UHD_RFNoC` デバイスに入れた。設計の経緯と決定は [issue #9](https://github.com/k3komatsu/Ez-SDR/issues/9) にある。

### できていること

- **実装：** `rx-streamers` の `"type": "replay"`。
  - 受信要求ごとに、受信開始の時刻を原点とする alignSize の格子の時刻から、N サンプルを DRAM に録り、PC へ読み出す。
  - DRAM を回し続ける ring にはしない。Replay ブロックは、録音の先頭への巻き戻しを時刻つき命令で予約できず、host からの巻き戻しは間に合わないためである（issue #9 に根拠）。
- **利用者から見た形：**
  - 設定 JSON への追加は `"type": "replay"` だけである。TCP のコマンドと Python クライアントは変えていない。
  - 文書：`docs/v3/usrp.md` の「UHD_RFNoC：Replayブロックを使った受信」。
  - 設定例：`config_examples/RFNoC_x310_rx_replay.json`。
- **コード：**

  | 場所 | 中身 |
  |---|---|
  | `cpp/uhd_usrp/uhd_rfnoc.cpp` | `RxReplayStreamer`。setupGraph の rx の `"replay"` 分岐。`getReplayRegion`（DRAM の等分。送信の Replay と共通） |
  | `source/device/uhd_rfnoc.d` | `RxReplayStreamerImpl` |
  | `source/device/package.d` | `IAlignedCaptureReceiver` |
  | `source/controller/cyclicrx.d` | 録る受信器のときの分岐（`_captureTick`）、領域を超える要求への `'F'`、失敗した受信を長さ 0 で返す処理、unittest |

- **細部：**
  - N は Replay の語（X310 では 2 サンプル）の倍数に切り上げて録り、余りは捨てる。
  - DDC があるときは、過渡応答を避けるため、格子の時刻より 1024 サンプル早く録り始めて、その分を捨てる。
  - 録れる最大の N は、送信と受信で Replay を分け合うとき、DDC があれば 134,216,704 サンプル、なければ 134,217,728 サンプルである。
  - UHD の例外は C++ 側ですべて止める。D 側へは出さない。
- **送信の Replay の修正：** 同じ作業の中で、次の二つを直した。
  - 領域を超える信号を断る。
  - 語の倍数でない長さ（奇数サンプル）の信号を断る。以前はサーバが落ちていた。
- **確認済みのこと：**
  - UHD 4.7〜4.11 の 5 つの組で、Docker でのビルドと `dub test` が通る。
  - 独立したレビュー（Opus）を受け、指摘を直した。重大な指摘は 2 件で、どちらも直した箇所を再確認した。
- **まだ確かめていないこと：** 実機では一度も動かしていない。

### 次の作業：2026-12-07 の実機試験

手順、合否の基準、残すものは `client/examples/rx_replay_bench/README.md` にある。要点は次のとおり。

1. **送信の前に毎回、オーナーにアッテネータを確認する。**
2. 試験するコミットから、X310 の FPGA image に合う UHD の版で、サーバのイメージを手元で作る。ghcr.io の配布版は使わない。
3. 設定ファイルの `addr0` と利得を、実機に合わせる。今は仮の値である。
4. 次の試験を行う。
   - T1：受信の先頭の時刻が `default` と一致するか（200、50、10 MS/s）
   - T2：繰り返しても先頭が同じか
   - T3：最大の長さまで欠落なく録れるか。最大を超える要求が断られるか
   - T4：2 channel × 200 MS/s で録り切れるか
   - T5：送信の Replay と同時に使えるか
   - T6：2 channel の読み出しでチャネル間がずれないか
   - 余裕があれば、UHD 4.7 系の FPGA image でも T1 と T2 を行う。
5. 結果（`results/*.json` とサーバのログ）の合否を issue #9 にまとめる。

### 試験の結果で決まること

- **全部通った場合：** リリースの準備（`changelog/v3.0.N.md`、タグ、Release）をする。いずれもオーナーが頼んだときだけ行う（AGENTS.md §5）。
- **T1 または T2 で先頭がずれた場合：** ずれ方（一定のずれか、毎回変わるか、DDC の有無で変わるか）を見て原因を調べる。調べる箇所は、時刻の計算（`RxReplayStreamer::capture`）と、DDC の pre-roll である。
- **T3 または T4 で失敗した場合：** サーバのログ（`Replay capture failed: ...`）を見て、overrun か、タイムアウトか、読み出しのエラーかを分ける。

## 2. 次の作業：エラーをクライアントへ伝える（issue #15）

方針は Q1〜Q8 まで決まっている（#15 の本文とコメント）。設計の段階 1〜4c を、AGENTS.md §9 の流れで順に実装する。

1. 記録簿（`source/errlog.d`、`cpp/errlog.hpp`）。挙動は変えない。**済み**（a6be6d0）
2. 問い合わせのコマンド、接続時の版数（`"3.0.11+err1"`）、デバイススレッドの処理を待つ処理。**済み**（Sol のレビューを 5 回通した。TCP の仕様は `docs/v3.md` の「エラーの通知（TCPの仕様）」）
3. Python クライアント（`errors="warn"` が既定。接続を切られたら `ConnectionError`）。**済み**（Sol のレビューを 4 回通した。自己試験は `client/test_ezsdr_errors.py`。実行は `docker run --rm -v "$PWD":/w -w /w python:3.12-slim sh -c 'pip install -q numpy scipy matplotlib soundfile && python3 client/test_ezsdr_errors.py'`）。実際に記録が入る場合は偽のサーバでしか確かめていない。段階 4 の後に本物のサーバで確かめる
4. 記録する側。
   - 4a（コントローラ、ディスパッチャ、TCP。チャネル数の足りない送信信号を断る Q8）：**済み**（Sol のレビューを 2 回通した）。
   - 4b（UHD_RFNoC）と 4c（MultiUSRP）：**ブランチ `work/err-uhd`（worktree `~/local_work/Ez-SDR-err-uhd`、push しない）にコミット済み（5bf4862。Opus のレビューを通した）。** 録音の失敗の 2 重の記録と `docs/v3/usrp.md` の食い違いは、master へ載せ直したときに片づけた。実機で確かめてから master に取り込む（オーナー決定）。試験の手順は、そのブランチの `client/examples/err_bench/README.md`（E1〜E5）。
   - 4d（HackRF と USRP_TX_LoopDRAM）：**`work/err-uhd` にコミット済み（e7219a2。Sol のレビューと Opus の確かめ直しを通した）。** HackRF の `setParam` は記録しない（オーナー決定。`sync()` の一斉送信で毎回警告が出るため）。実機の手順は err_bench の E7、E8。
5. 受信の late command の後、alignSize の格子の上で受信を予約し直す（Q5 を改めた。設計と Q-1〜Q-6 の決定は #15 のコメント 7433597086）。MultiUSRP の捨て読みのバグ #17 を含む。**`work/err-uhd` にコミット済み（bfef8e8。Sol のレビューを 7 回、Opus の確かめ直しを通した）。** 実機は未確認。試験の手順は、そのブランチの `client/examples/err_bench/README.md`（E2a〜E2g）。記録簿がまとめる条件に文面の一致を加えた（段階 1 で決めた挙動の変更）。
   - 採らなかった指摘：stop/start をまたいだ要求でデータが混ざること（master と同じ）、止まった受信で要求を待ち続けること（#16）。

**12/7 の試験の決定（2026-12-06、オーナー決定）：** master のイメージは、当日の朝に master の最新から作り直す（`ezsdr-rxreplay:uhd4.11` は 5e624c4 の古いもの）。#16 の H1〜H7 は、#9 の T1〜T6 と E1〜E5 のあと、余裕があれば行う。さらに余裕があれば、#27 の B1、B3、B6 の「変更前」（置き換え前の LoopDRAM）の結果を、master のイメージで取っておく（手順は #27 のコメント）。master の未確認の直し（#38、#16、#20、#21、#25、#31、#33、#18）の手順書は `client/examples/master_bench/`（README の M1〜M12 と、台本 `master_bench.py`）。#26（M1）、#19（M7）、#23（M11）は 12/7 に確かめて閉じた。試す順番は README の冒頭にある（M1 の #26、M2 の #38 と #22、M3 の #16 を先に）。

**実機試験はこの PC（usrp-lnx03）で、Claude が回す**（2026-12-06、オーナー決定）。使える台は X310 ではなく、v4 と共用の X300 2 台（#1 347D545、192.168.40.36、slot A に OBX。#2 347D541、192.168.47.37、slot A に UBX-160 v2。どちらも slot B は空、FPGA 39.3、UHD 4.10。OctoClock-G が REF と PPS に入っている）。PC の UHD は FPGA と合わないので、UHD のコマンドは `ezsdr-v4-dev:uhd4.10` の中で打ち、サーバのイメージも UHD 4.10 で作る（`ezsdr-master:uhd4.10` が 238cb6a、`ezsdr-err:uhd4.10` が 5bf4862、`ezsdr-slim:uhd4.10` が 9cb7d33）。台の決まり、道具、順番は、リポジトリの外の `~/local_work/bench-2026-12-07/RUNBOOK.md`、結果は同じ場所の `results/RESULTS.md` にある。

**12/7 に済んだもの（#2 の slot A の折り返し。結果は各 issue のコメント）：** M4、M6a、M6c、M11、M7a〜c、M3-H6、M1、E4a、#39 の受信だけの確認は合格。E1b は負荷なしでは overflow が起きず、判定なし（共用の PC に負荷をかけるには了承が要る）。M12 は 2 台が開けることだけ確かめた（#18 の修正の効果は、PLL のロック失敗を起こさずには見られない）。

**残り（#9 T1〜T6、E1a、E4b、E5、#39 の T2、M3-H1〜H5・H7、M5、M6b、M8〜M10、#27 の B1〜B7、M2、E3、M13）：** どれも slot A で送り slot B で受ける RFNoC の設定か、2 チャネルか、外の受信器が要る。#2 の UBX を #1 の slot B に移してから行う（12/7、オーナー決定：子基板は今日は移さない。移す日はオーナーが決める）。移すと #2 に子基板が無くなるので、外の受信器が要るもの（M2、E3、#27、M10c）は、その時に HackRF・アナライザ・子基板を戻すのどれにするかをオーナーに聞く。**`work/err-uhd` は 12/7 の夜に master 9262eb3 の上へ載せ直した（ブランチの上だけ。先頭 648df84、7 コミット。オーナー了承）。** 衝突は #16 の設計 §5.6 と #20 の §6.3 に沿って解き、Sol のレビューを通した（予約し直した `t1` が 60 秒より先だと、#16 の取得の期限が先に来て長さ 0 で返る。#16 の決まりどおりとして、`docs/v3/usrp.md` に書いた）。載せ直す前の位置はローカルのブランチ `work/err-uhd-pre-rebase`（bdce3bf）。

**その上に、ローカルのブランチ `work/next`（worktree `~/local_work/Ez-SDR-next`、push しない。12/7、オーナー了承）を重ね、載せ直したあとの作業を進めている。** どれもレビューを通し、UHD 4.7〜4.11 で `dub test` が通っている。実機では未確認。
- 5d344d7 #28（形の壊れたオプションと知らないタグを断り、接続を切る）
- dbd6a5e #31 段階 3（装置を開いたあとの C++ の例外を `devices.<名前>: ...` と終了コード 1 にする。実機の手順は master_bench の M13）
- 874b253 #27（`USRP_TX_LoopDRAM` を起動時に `UHD_RFNoC` へ書き下し、コードを消す。B1 が通るまでリリースしない）
- 372bd0c #30 の一部（Replay の停止をチャネルごとに最後まで行い、`destroyDevice` で落ちない）
- 00eb278 #34（Replay の再生中は同じ長さの差し替えだけ受け、違う長さは `TX_SIGNAL_REJECTED` で断る。停止が失敗したら断り続ける。実機の手順は master_bench の M14a〜e）
- dd3b587 #40（`setParam`・`getParam` の `tx-freq`・`rx-freq`・`tx-gain`・`rx-gain` で、実行中に周波数と利得を変える。範囲外は装置を呼ぶ前に断る。LO を共有する B210・N310 では同じ LO の他のチャネルも変わる（文書に書いた）。実機の手順は `client/examples/setparam_bench/` の P1〜P10）

**#10〜#14 の確かめ（12/7、コードを読んだ）：** 5 件とも `work/next` では起きない。直しは master にまだ無いので、取り込んだときに閉じる。実機で見ること：#10・#12 は再生中に設定が失敗したとき（DRAM が書きかけのまま再生が続く。文書には書いた）、#11 は 5 秒の期限、#13 は `default` の fc64・sc16・sc8、#14 は `setParam` に `"["` を送っても落ちないこと。

**実機の日：** 段取りは `~/local_work/bench-slotB/`（`RUNBOOK.md` が当日の順番、`REPORT.md` が手順書の間の食い違い 15 件、`cfg/` が #1 の slot A・B を使う設定 32 個。装置なしで設定の検査を通ることは確かめた。イメージ `ezsdr-next:uhd4.10` は dd3b587）。子基板を移した #1 で、`work/next` の先頭から作ったイメージを使う（E の試験、M13、#27 の B1〜B7 の「変更後」）。#27 の「変更前」は `ezsdr-master:uhd4.10`（238cb6a。LoopDRAM のコードがある）。確かめたら、master を `work/err-uhd`、続けて `work/next` まで進めて取り込み（その後 master が進んでいれば載せ直す。master だけが触ったファイルは HANDOFF.md だけ）、worktree と 3 つのブランチを消す。取り込むときに、`changelog/unreleased.md` の「`work/err-uhd` は未取り込み」の節（#15 段階 4〜6、#17、#24）を本体の Summary と「以前と動きが変わる点」へ移し、この HANDOFF の `uhd_loop_tx_dram.d` への言及を直す（12/7 の `work/next` 全体のレビュー。重い指摘は無く、軽い指摘の文書の直しは a120380）。

段階 5（`default` 送信の underflow、seq error、time error）：**`work/err-uhd` にコミット済み（cbfac6c。Sol のレビューと Opus の確かめ直しを通した）。** 通知は 10 ms 以上の間隔で読む（B2xx では空の読み取りも重いため）。RFNoC でない装置は待ち行列を共有するので、出どころを装置（`USRP0:TX`）とチャネル番号にする。実機の手順は err_bench の E9（送信の速さは master のイメージと `U` の数で比べる）。

段階 6（文書）：**`work/err-uhd` にコミット済み（11f913c）。** `docs/v3.md` の TCP の例が版数を送らず、長さを big-endian で書いていたのを直した（Python クライアントと同じバイト列になることを確かめた）。`changelog/v3.0.N.md` はリリースのときに書く。

#15 のコードと文書は、すべて `work/err-uhd` にある。次は実機での確認（E1〜E9）と、master への取り込み。実機のイメージは上の UHD 4.10 のもの。

後に回すもの：受信が流れてこないときの待ち方（#16）。

**v3 の欠陥の調査（2026-12-05）：** Sonnet の調査役 4 つで洗い出し、#18〜#30 にした。#18（MultiUSRP の 2 台目以降に clockref などが効かない）は master で直した（c0c9854。2 台の実機では未確認）。直す順の候補（重いもの）：#19（ループ送信の 0 での割り算と範囲外）、#23（Python の typeConvert が信号を壊す）、#20（alignSize の変更）、#21（受信の命令の値の検査）、#24（HackRF の送信にゼロが入る）。#26 の 1（v2・v1 の設定の変換）は master で直した（起動時に自動で変換し、`SimpleClient` の名前 `TX{i}`・`RX{i}`・`USRP{n}` に合わせる。決定は #26 のコメント。`SimpleClient.sync()` が全デバイスの時刻合わせを待つ直し（#29 の 2）を含む）。実機では未確認で、最初に確かめるのは、同じ USRP を 2 つのデバイスとして開けるか（`config_examples/old/x310_UBX_TXRX.json`）である。開けなければ、リリース前に「1 つの TRX にまとめる」に改める。

#19（ループ送信の 0 での割り算と範囲外）は master で直し、12/7 に実機で確かめて閉じた。

#23（Python の `typeConvert` の飽和・丸め・int8⇔int16 のスケール）は master で直し、12/7 に M11 で確かめて閉じた（自己試験は `client/test_typeconvert.py`）。

#20（受信の alignSize の変更。0 を断る、受信中の変更を格子に揃える）は master で直した（方針は #20 のコメント。実機では未確認）。`work/err-uhd` の載せ直し（12/7）で、#20 の設計の 6.3 にある `_regrid()` の 2 行（`_blockPos = k * _alignSize; _filler = false;`）と、それを守る unittest を足した。

#24（HackRF の送信のゼロ、bufferSize、onTime）は `work/err-uhd` にコミットした（bdce3bf。Sol のレビューと Opus の確かめ直しを通した。push しない）。実機の手順は err_bench の H0〜H4。changelog の項目は master の `changelog/unreleased.md` のブランチの節にある。

#33（Replay 送信と LoopDRAM で、チャネルによって長さの違う信号を断る）は master で直した（方針と実機の手順は #33 のコメント。Python クライアントは長さの違う信号を送れないので、試験は生の TCP で行う）。

#25（TCP の受け口：命令の大きさの上限、送信の時間切れ、`tryCount`、`SO_REUSEADDR`、受信結果の取得の途中で失敗したときの混ざり）は master で直した（方針は #25 のコメント。Sol のレビューと Opus の確かめ直しを通した）。

#21（受信の命令の値の検査。取得の最大数と最小数、長さ 0 の要求、受信要求の合計の上限 `"maxReceiveBytes"`、alignSize の上限）は master で直した（方針は #21 のコメント。Sol のレビューと Opus の確かめ直しを通した）。`work/err-uhd` を載せ直すときは `pushReceiveRequest` が衝突する。合計の減算が `if(req.buffer !is null)` の中にあることを確かめる（設計書 `design_21` の §5.5）。

**次の作業：`work/next` の上の作業は済んだ（#40 まで）。子基板を移した日に実機で確かめ、master に取り込む。オーナーの依頼で、#36（HackRF Pro を `"type": "HackRF"` のまま使う）も `work/next` にコミットした（37d48e7。Sol のレビューと Opus の確かめ直しを通した。実機の手順は `setparam_bench` の README の T0〜T7）。#37（bladeRF 2.0 micro xA4。型 `"BladeRF"`）は、段階 A（libbladeRF 2025.10。b4a7e47）と B1（受信と setParam。8209613）を `work/next` にコミットした（Sol のレビューと Opus の確かめ直しを通した。実機の手順は `client/examples/bladerf_bench/README.md` の T0〜T4）。B2（送信。6dae2de）もコミットした（Sol のレビューと Opus の確かめ直しを通した。実機の手順は同じ README の T5〜T9。bladeRF の自己ループを含め、送信の前に毎回オーナーに配線とアッテネータを確かめる）。#36 と #37 の実機の確認は、ボードを用意できた日に行う。確かめ直しで見つかった前からある不整合（受信の停止に時刻のオプションを付けると assert に当たる）は #41 にした（急がない）。 master で、方針の決まった issue は片付いた。#16（受信の取得で永久に待たない）、#32（msgqueue）、#29（Python クライアント）、#22 と #38（サーバの終わらせ方）、#31 の段階 2（型ごとのキーの表）は master に入れた。#31 の段階 2 の `MultiUSRP` の `"mode"` とストリーマーの向きの食い違いは、断ることにした（Q5 の 5 件目。2026-12-06、オーナー決定）。#16 の実機の手順は #16 のコメント（H1〜H7。受信だけ）。#38 の実機の確認（Replay の送信中に `docker stop` して止まるか）は未確認で、`master_bench` の M2 で行う。載せ直したあとにすること：#31 の段階 3（C++ の例外）、#27（`USRP_TX_LoopDRAM` を `UHD_RFNoC` に書き下し、LoopDRAM のコードを消す）、そのあとに #34（再生中は同じ長さの差し替えだけ受ける。検査は `uhd_rfnoc.d` の 1 か所になる）、#28（形の壊れたオプションと知らないタグを、記録して断り、接続を切る）、#30 の C++ の終了時の例外、#10〜#14 の確かめ、#40（`setParam`・`getParam` で周波数や利得を実行中に変える。設計と方針は決まっている。方針は #40 のコメント）。#27 と #28 は、設計と方針が決まっている（2026-12-06、オーナー決定。方針と実機試験は各 issue のコメント）。#27 は、実機の比較 B1 が通るまでリリースしない。#16 を載せ直すときにぶつかる箇所は `design_16` の §5.6 にある。#30 の残りは、頼まれたときか、近くを直すときに扱う。

その後に立てた issue：#31（不備のある設定に場所の分かるエラーを出す。#26 の 2〜4 を含む）、#32（msgqueue の `TaskImpl` の危うさ。今の使い方では起きない）、#33・#34（Replay 送信と LoopDRAM の、チャネル長の範囲外と、再生中の差し替え）。

## 3. 未解決のこと

| 内容 | 状態 |
|---|---|
| 送信の Replay の待ちの 5 秒（#11）は推測の値である | 12/7 の試験で、DRAM への書き込みにかかる時間をサーバのログで見る |
| 送信の Replay が信号を断っても、クライアントに伝わらない | 次の送信開始は何もしない（#10、#12）。クライアントへの通知は #15 |
| 起動時の関数（`setupDevice` など）は例外を止めない | 落ちるときに例外のメッセージは出るので、そのままにする（#14） |
| 二つのコントローラが同じ送信の Replay を使うと競合する | 以前からある。普通は使わない設定なので、範囲外として残した |
| 録り始めの時刻が遅れたとき（late command）の自動再試行が無い | オーナーに伝えたうえで入れていない。late command の予約し直し（bfef8e8）は連続受信（RxDefaultStreamer と MultiUSRP）だけが対象で、Replay の録音は含まない |
| 録音中は、受信の停止や alignSize の変更が、録り終わりまで待たされる | 一回の録音を途中で打ち切らない設計のため、そのままにしている |
| pre-roll の 1024 サンプルで、DDC の過渡応答を避けきれるか | 推測。T1 と T2 の 50e6 と 10e6 で確かめる |
| 200e6 で DDC がグラフにつながるか | 試験でサーバのログの `DDC Decim` 行を見て確かめる |
| Python クライアントのソケットの読み出しが遅い（4 KiB ずつ読む） | 推測。T3 で時間を測る |

## 4. リポジトリの状態

- `master` の最新のコミットは、このファイルを入れたコミットである。push の状態は `git status` で見る。
- 作業の進め方は、AGENTS.md §9 による。設計は Fable、実装は Sonnet、独立したレビューは Opus か Sol（effort high、`< /dev/null`）、コミットと `master` への push はメインセッションが行う。tag と Release はオーナーが頼んだときだけ。
- サブエージェントの並列は二つまで（AGENTS.md §8）。
