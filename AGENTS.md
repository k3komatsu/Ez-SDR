# AGENTS.md：Ez-SDR v3 リポジトリでの作業

作業を始める前に読むこと。

**安全のための原則**（すべてのエージェントとタスクに適用。詳細は括弧内の節）
- commit、push、tag の作成、GitHub Release の公開は、オーナーが頼んだときだけ行う。頼まれたところで止める（§6）。
- Release を公開すると CI が ghcr.io のイメージ（`:latest` を含む）を上書きする。公開は外部への公開として扱う（§5）。
- 実機で送信する前に、配線とアッテネータをオーナーに確認する。確認なしに送信するコマンドを実行しない（§4）。
- v4（`k3komatsu/Ez-SDRv4`）の履歴をこのリポジトリに入れない（§1）。
- ビルド成果物（`*.o`、`ezsdr`、`ezsdr-test-library`、`__pycache__`）はコミットしない（§3）。
- プロセスを止めるときは PID で指定する。名前のパターンでは止めない。

## 1. このリポジトリの位置づけ

Ez-SDR は複数の SDR を管理する実験用ランタイムで、系統が二つある。

| リポジトリ | 内容 | 状態 |
|---|---|---|
| **[k3komatsu/Ez-SDR](https://github.com/k3komatsu/Ez-SDR)**（このリポジトリ、`master`） | **v3**：D（dub/LDC）の本体、C++ の UHD ブリッジ、Python クライアント。タグは `v2.11` と `v3.0.0`〜`v3.0.28` | 保守 |
| [k3komatsu/Ez-SDRv4](https://github.com/k3komatsu/Ez-SDRv4)（`main`） | **v4**：Rust による作り直し。v3 とコードを共有しない | 開発中 |

- 二つの履歴は無関係である。merge、rebase、graft のどれでも混ぜない。v4 の作業は v4 のリポジトリで行う。
- v4 の設計文書は、v3 の挙動の根拠として `v3/<path>` の形でこのリポジトリのファイルを引用している。ファイルの移動や改名は、その引用を壊すことを承知のうえで行い、移動した場合は報告する。
- v3 はユーザーがいる保守系統である。v4 とは逆に、互換性を優先する。設定 JSON の書式（`"version": 3`、v2 からの変換を含む）、TCP のコマンド体系、Python クライアントの API を変えるときは、事前にオーナーに確認する。

## 2. 構成

| パス | 内容 |
|---|---|
| `source/app.d` | エントリポイント。設定 JSON を読み込み、`version` 2 → 3 の変換を行う |
| `source/controller/` | コントローラ（`cyclictx.d`、`cyclicrx.d`） |
| `source/device/` | デバイス（`uhd_usrp.d`、`uhd_rfnoc.d`、`uhd_loop_tx_dram.d`、`uhd_rx.d`、`hackrf.d`） |
| `source/*.d` | TCP インタフェース、ディスパッチャ、メッセージキュー、設定ファイル、共通処理 |
| `cpp/` | UHD の C++ 側。`dub.json` の `preBuildCommands` が `cpp/sources.cpp` を `sources.o` にコンパイルする（`clang++ -std=c++20`） |
| `client/ezsdr.py`、`client/sigdatafmt.py` | Python クライアント（Docker イメージの `/bundle` にも同梱される） |
| `client/examples/` | 使用例。`client/old_v1v2/` は v1/v2 時代のもので、変更しない |
| `config_examples/` | v3 の設定例。`config_examples/old/` は v2 以前の設定例 |
| `docs/v3.md`、`docs/v3/` | v3 の利用者向け文書（日本語）。`docs/v2.md` は v2 の文書 |
| `changelog/v3.0.N.md` | 利用者に見える機能を追加したリリースの説明（日本語） |
| `docker/v3_prebuild/` | 配布イメージの Dockerfile（CI が使う） |
| `docker/devenv_uhd4.7/`、`docker/v2_ubuntu1804/` | 開発環境のイメージと、v2 のイメージ |

## 3. ビルドとテスト

- 作業用マシンには dub と LDC が入っていない。ビルドとテストは Docker で行う。
  ```sh
  docker build -f docker/v3_prebuild/Dockerfile \
    --build-arg UHD_VERSION=v4.7 --build-arg RUNTIME_IMAGE=ubuntu:24.04 --build-arg LDC_VERSION=1.39.0 .
  ```
  ビルダー段の中で `dub test` と `dub build --build=release` が走る。どちらかが失敗すると、イメージのビルドも失敗する。
- `UHD_VERSION`、`RUNTIME_IMAGE`、`LDC_VERSION` の組み合わせは `.github/workflows/ezsdr-build.yml` の matrix に従う。ランタイム段の Ubuntu は UHD イメージの Ubuntu と揃える（`ldd` で集めた共有ライブラリをそのまま使うため）。UHD 4.10 以降は Ubuntu 26.04 と LDC 1.41.0 を使う。
- UHD、Ubuntu、LDC の組み合わせに関わる変更は、matrix のすべての組み合わせでビルドが通ることを確かめてから報告する。確かめていない組み合わせがあれば、そのことを報告に書く。
- テストは D の `unittest` ブロックだけである。ハードウェアが必要な挙動は自動テストで確かめられないため、何を確かめていないかを報告に書く。
- ルートにある `*.o`、`ezsdr`、`ezsdr-test-library` はローカルのビルド成果物で、`.gitignore` の対象である。`git add -A` や `git add .` を使うときは、これらが入らないことを確かめる。

## 4. 実機

- 対応デバイスは USRP（UHD。MultiUSRP、RFNoC、DRAM を使ったループ送信）と HackRF である。bladeRF は Docker イメージに入っているが、まだ実装中である。
- 実機を使った動作確認は、オーナーが用意した環境で、オーナーの了承を得てから行う。送信するコマンドを実行する前には、毎回、ループバックにアッテネータが入っていることをオーナーに確認する。

## 5. リリースと CI

- `.github/workflows/ezsdr-build.yml` は、GitHub Release の公開（または手動実行）をきっかけに、UHD のバージョンごとのイメージをビルドし、`ghcr.io/k3komatsu/ezsdr` に push する。タグは `uhd<X>`、`<tag>_uhd<X>` で、`DEFAULT_UHD`（現在は 4.7）のイメージは `:latest` と `:<tag>` にもなる。
- リリースの単位はタグ `v3.0.N` である。バージョン番号を上げる、タグを作る、Release を公開する、の三つはオーナーが頼んだときだけ行う。
- 利用者に見える機能を追加したリリースには、`changelog/v3.0.N.md` を既存のファイルと同じ形（Summary と、設定例を添えた説明）で書く。
- 利用者に見える挙動を変えたときは、同じコミットで `docs/v3.md`（または `docs/v3/`）と `config_examples/` を更新する。

## 6. Git の習慣

- `git add` は commit ではなく、commit は push ではない。オーナーが頼んだところで止める。
- コミットの件名は Conventional Commits の形式にする（`feat:`、`fix:`、`docs:`、`chore:`）。本文には差分ではなく、その判断の理由を書く。
- `master` で直接作業する。ブランチを切るのは、オーナーが頼んだときだけである。

## 7. 作業の進め方

- 主張はリポジトリと一次資料（UHD のドキュメントやソースコード）で確かめる。確かめられなかったことは推測であると明記する。
- 頼まれていない機能の追加やリファクタリングは、機能の不足と同じく欠陥として扱う。
- 選択肢を並べるのではなく、一つの推奨案と、採らなかった案とその理由を示す。
- 文書は日本語で書く（既存の文書に合わせる）。コードのコメントは、周囲のコードに合わせる。

## 8. サブエージェントの使い方（Claude のみ）

Claude Code で作業する場合だけ適用する。Codex など他のエージェントは対象外である。

- 委任するのは、答えが事実で終わる、読む量の多い調査（例：ある関数の呼び出し元をすべて洗い出す）と、独立性に価値があるレビューだけにする。判断や、オーナーと相談しながら決めることは、メインセッションで行う。
- 委任した調査には、すべての指摘に `path:line` か URL を付けて返させる。「見つからなかった」という結果には、実行した検索をそのまま添えさせる。
- サブエージェントは一度に一つだけ動かす。並列に動かす場合は、毎回、事前にオーナーの許可を得る。
