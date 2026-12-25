# HANDOFF：現状と次の作業

このファイルには、今どこまでできていて、次に何をするかだけを書く。終わった作業の詳しい記録は、issue とコミットに残す。作業の決まりは [AGENTS.md](AGENTS.md) にある。

最終更新：2026-12-22

## 1. 今の状態

- **v3.0.30 をリリースした**（2026-12-22）。CI は UHD 4.7〜4.11 の 5 つの組で通った。実機の試験（#24・#36・#37・#42・#43）の結果は、各 issue のコメントにある。
- **ブランチ：** `v3.0`（`v3.0.30` から切った保守用。push 済み）と `master`（v3.1 の開発）。決まりは AGENTS.md §1・§5・§6。
- 開いている issue は #45（v3.1）と #30（小さな欠陥の残り。仕分けは #30 の最後のコメント。v3.1 の第 1 段のあとで直す）。

## 2. 次の作業

- **v3.1 の第 1 段**（プロトコルとサーバ）：設計は `docs/design/v3.1-phase1.md`、オーナーの決定は `docs/design/v3.1-decisions.md` と #45。段は設計の §7（S1 から）。S1 を入れると、`master` の今のクライアントと例は動かなくなる。
- S1（枠と結果）は実装した（2026-12-22。実装は Sonnet、レビューは agy の `gemini-4-neon-high`、確かめ直しは Opus）。実機では未確認で、確認の手順は設計の §6 の S1 の行。S1b（`batch`）も実装した（実機では未確認）。S2（開始・構成・時刻）も実装した（実機では未確認）。S3（`SET_PARAM`・`GET_PARAM`）も実装した（実機では未確認）。S1〜S3 がそろったので、次は実機の確認。台本と手順は `client/examples/v31_bench/`（作成とレビューは済み、実機では未実行）。2026-12-24：X310 #1（A1〜A5、外部 PPS と LoopDRAM の送信を除く）は実施した。S1〜S3 の項目は合格。見つかった不具合：2 チャネルを 1 本で受けるストリーマは、受信を一度動かしたあとに時刻合わせをして時刻つきで開始すると、最初の 1 パケット（10 MS/s で 1996 サンプル）遅れて録り始め、グリッドからずれる（RFNoC と MultiUSRP の両方。v3.0.30 の `sync()` でも 2 回目以降に毎回起きる。#46）。2026-12-24 に直した（`v3.0` の 9106092、`master` の acc750d。実機で確認済み）。2026-12-24 に v3.0.31 としてリリースし、#46 を閉じた。X310 #1 は電源を落としてよいとオーナーに伝えた。S4（`SYNC`・`TIME_SYNC`）も実装した（実機では未確認）。S5（受信の抜けと時刻の欄。0 埋めの上限は 10 秒）も実装した（実機では未確認）。S6（`stopOnDisconnect`）も実装し、第 1 段の実装は終わった。2026-12-25 に X310 #1（Replay と MultiUSRP、内部と外部 PPS）で S4〜S6 の確認（`client/examples/v31_bench` の `sync`・`synctx`・`disconnect`）が通った。残り：PPS IN を抜くと `SYNC` が `failedStage` 3 の `ERROR` になり送信しないこと（オーナーの手が空いたとき）、2 台（#2 にドーターボードを移す）、overflow 前後の位相、LoopDRAM、HackRF、bladeRF。このマシンの負荷が高いと受信の始まりが遅れるので、実機の確認の前に `uptime` を見る。S6 の実機の確認項目：`stopOnDisconnect=True` で始めて `kill -9` すると送信が止まり記録 13 が出ること（default、Replay、HackRF）、指定しなければ送信が続くこと、取得の待ちの最中や `SYNC`・`NOWAIT` の直後の kill、後始末の最中の `docker stop`。S5 の実機の確認項目：overflow の前後で位相が ±0.5 サンプルでつながること（X310、B2xx）、時刻つきの開始の `firstTick`、遅刻する開始の `LATE_START`、#43 の条件（RFNoC `default` の 2 チャネル）で先頭が抜けになり後ろの位相が正しいこと、Replay 受信、HackRF と bladeRF の抜け、送信通知の装置時刻。S4 の実機の確認項目：`SYNC` を繰り返して立ち上がりが毎回同じか、外部 PPS が無いときに `failedStage` 3 の `ERROR` になるか、2 チャネル受信で #46 の欠けが出ない `marginNs`、2 台（PPS・10 MHz）と `MultiUSRP` の 2 マザーボード、`args` の `time_source=external`、bladeRF 単体と USRP との混在。残り：A4 の送信（アナライザで目視）、HackRF（B）、bladeRF（C）。S3 の確認項目：コントローラのチャネル番号を指定した `freq`・`gain` の変更（X310 の Replay・LoopDRAM・default 受信、MultiUSRP の送受信中）、範囲外の値で値が変わらないこと、HackRF Pro の開始前の周波数変更、bladeRF の停止中の利得。S2 の実機でしか確かめられない項目：`DESCRIBE` のレート（MultiUSRP・RFNoC・Replay・LoopDRAM が null でないこと）、動いている送受信への時刻つきの開始（遅刻なし）、`DEV_TIME_GET` の進み方と `timeref` ごとの時刻の基準、bladeRF の時刻（時刻つきの開始の前は無効）、HackRF の時刻つきの開始の `timeUse` 3、HackRF の USB を抜いたあとの `STOP`、RFNoC の `timeref: ""`。S1 のレビューは、オーナーの指定で Astra ではなく agy の Neon（effort high）にした。
- 第 2 段（Python の API）の設計はまだ。移行の文書は v3.0.28 を起点に書く（設計の §9）。
- v3.1 をリリースしたあとに v3.0.x をリリースするときは、`:latest` の扱いを直す（AGENTS.md §5）。

## 3. 実機の台（usrp-lnx03。v4 と共用）

- **X300 #1**（347D545、192.168.40.36）には slot A に OBX、slot B に UBX-160 v2 が挿してある。UBX は #2 から移したもので、#2 に戻すかはオーナーが決める。**X300 #2**（347D541、192.168.47.37）は子基板なし。どちらも FPGA 39.3。
- 今の配線（2026-12-22）：bladeRF の `TX1` → 30 dB → `RX1`（自己ループ）。X300 #1 は slot A の `TX/RX`・`RX2` の分配器を外してある。HackRF Pro 2 台は外してよい（P2 → P1 の SMA を含む）。
- **#1 は内部の基準で PLL がロックしないことがある。** `Reference Clock PLL failed to lock to internal source` が出る。原因はマザーボードの LMK で、UHD `x300_mb_controller.cpp:243-261` による。2026-12-08 の実機の日は、`clockref: external`（OctoClock）で試験した。失敗したら再試行せず、オーナーに電源を入れ直してもらう。
- UHD のコマンドは `ezsdr-v4-dev:uhd4.10` の中で打つ。PC の UHD は FPGA と合わない。サーバのイメージも UHD 4.10 で作る。
- 送信の前には、毎回オーナーに配線とアッテネータを確かめる（AGENTS.md §4）。

## 4. 未確認のこと

- E9c（通知を読むことが送信を遅くしないか）の master との比較。UHD 4.10 と X300 では `U` が出ず、比べられなかった（手順書を直した）。
- UHD 4.7 系の FPGA image での #9 の試験と、`setparam_bench` の P10。FPGA を書き換えない決まりのため、行っていない。
- M12（#18、2 台目以降の `clockref`）の効果。PLL のロック失敗を起こさずには見られない。
- #10〜#13 の実機での挙動。#14 は E4b で確かめた。#11 の 5 秒の期限が妥当かは、推測のままである。

## 5. リポジトリの状態

- `master` の最新のコミットは、このファイルを入れたコミットである。push の状態は `git status` で見る。作業用のブランチと worktree は無い。
- 作業の進め方は AGENTS.md §9 による。設計は Fable、実装は Sonnet、独立したレビューは Opus か Astra（`gpt-6.3-astra`、effort medium、`< /dev/null`）が行う。コミットと `master` への push はメインセッションが行う。tag と Release はオーナーが頼んだときだけ。
- サブエージェントの並列は二つまで（AGENTS.md §8）。
