# EzSDR（未リリース．v3.1 の変更）

リリースするときに，このファイルを`v3.1.N.md`に改名し，バージョンに合わせて書き直します．

## Summary

* **通信の形を作り直しました（v3.1）．v3.0.x のクライアントはつながりません．** 接続の初めに挨拶を交わし，命令ごとに結果（`OK`・`ERROR`・`TIMEOUT`）と，その命令の記録が返ります．
* **`client/ezsdr.py`は，低い層の`call()`だけになりました．** `client/examples/`と利用者向けの文書は，この版のサーバにはまだ対応していません（第2段で書き換えます）．

## 通信の形と結果

* サーバは，実行し終えてから応答します（上限60秒．超えると`TIMEOUT`）．命令が失敗しても，接続は切れません．
* 応答には，応答の番号`cmdSeq`と，その命令で出た記録が載ります．非同期の記録（送信のアンダーフローなど）は，`LOG_READ`（0x02）で読みます．
* 一時停止・再開，複数宛て（`@allctrls`・`@alldevs`・正規表現），`query`，型の取得はなくなりました．
* 周波数・利得などのデバイスの設定は，仮の命令`0x1E`（`setParam`）・`0x1F`（`getParam`）で行います（後の段で置き換えます）．時刻合わせの失敗は応答に出ないので，時刻合わせのあとに`LOG_READ`を読んでください．

```python
import struct, ezsdr
# 前提：TX0 には送信信号を設定済み（0x30）

def s(x):
    return struct.pack("<Q", len(x.encode())) + x.encode()

with ezsdr.EzSDRClient("127.0.0.1", 8888) as client:
    client.call(0x1E, "USRP0", s("tx-freq") + s("2.45e9"))
    r = client.call(0x20, "TX0", struct.pack("<QQ", 0, 0))     # 開始（時刻指定なし）
    if r.status != ezsdr.OK:
        print(r.records)
```
