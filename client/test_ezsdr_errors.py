"""ezsdr.py のエラー記録簿の読み出しの自己試験．実機もサーバも要らない．

    python3 client/test_ezsdr_errors.py

127.0.0.1 でスレッドとして動く偽のサーバ（古い：版数の不一致で切る．新しい："3.0.11+err1" に 'S' を返す）に対して確かめる．
"""
import os
import signal
import socket
import struct
import sys
import threading
import time
import warnings

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import ezsdr
import sigdatafmt

signal.alarm(120)   # どこかが止まったら，ハングせずに落とす


def recvn(c, n):
    b = b''
    while len(b) < n:
        d = c.recv(n - len(b))
        if not d:
            raise EOFError
        b += d
    return b


class FakeServer(threading.Thread):
    """new=False：古いサーバ．new=True：err1 に対応．log に受け取った (tag, body) を残す．"""

    def __init__(self, new, records=(), flags=0, cut=None, cut_from=0, reset=False, ext=False, raw_reply=None, multi=2, flags_seq=None):
        super().__init__(daemon=True)
        self.new = new
        self.records = list(records)    # (seq, t0, t1, type, count, source, message)
        self.flags = flags
        self.cut = cut                  # 応答を途中で切るバイト数
        self.cut_from = cut_from        # 何番目の問い合わせ（0 始まり）から切るか
        self.reset = reset              # 切るとき RST にする
        self.ext = ext                  # 応答の末尾に未知の項目を足す
        self.raw_reply = raw_reply      # @server 以外の命令への応答（bytes，順に返す list，または (tag, body) -> bytes|None）
        self.multi = multi              # @ か / で始まる宛先には，この数だけ応答を返す（宛先ごとに一つずつ）
        self.flags_seq = flags_seq      # 問い合わせごとの印（順に使う）
        self.events = []                # 受け取った順の ("c", msgtype) と "q"
        self.versions = []              # 接続ごとに受け取った版数
        self.log = []                   # (tag, body)
        self.queries = []               # (since, wait, name)
        self.srv = socket.socket()
        self.srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.srv.bind(("127.0.0.1", 0))
        self.srv.listen(5)
        self.srv.settimeout(0.2)
        self.port = self.srv.getsockname()[1]
        self.stop = False
        self.start()

    def latest(self):
        return max([r[0] for r in self.records], default=0)

    def run(self):
        while not self.stop:
            try:
                c, _ = self.srv.accept()
            except socket.timeout:
                continue
            c.settimeout(5)
            try:
                self.serve(c)
            except (EOFError, OSError):
                pass
            finally:
                c.close()
        self.srv.close()

    def serve(self, c):
        n = struct.unpack("<H", recvn(c, 2))[0]
        ver = recvn(c, n).decode()
        self.versions.append(ver)
        if ver == "3.0.11+err1" and self.new:
            c.sendall(b'S')
        elif ver != "3.0.11":
            return      # 版数の不一致：切る
        while True:
            n = struct.unpack("<H", recvn(c, 2))[0]
            tag = recvn(c, n).decode()
            blen = struct.unpack("<Q", recvn(c, 8))[0]
            body = recvn(c, blen)
            self.log.append((tag, body))
            if tag == "@server" and body[0] == 5 and self.new:
                since, wait, nl = struct.unpack_from("<QIQ", body, 1)
                name = body[21:21 + nl].decode()
                self.queries.append((since, wait, name))
                self.events.append("q")
                self.reply(c, since, name, len(self.queries) - 1)
            elif tag != "@server":
                try:
                    mt = body[8 + struct.unpack_from("<Q", body, 0)[0]]     # Cyclic* の形（qs の長さ + qs + 種類）のときだけ
                except (struct.error, IndexError):
                    mt = None
                self.events.append(("c", mt))
                r = self.raw_reply
                if callable(r):
                    r = r(tag, body)
                elif isinstance(r, list):
                    r = r.pop(0)
                if r is not None:
                    for _ in range(self.multi if tag.startswith(("@", "/")) else 1):
                        c.sendall(r)

    def wait_for(self, pred):
        for _ in range(300):
            if pred():
                return
            time.sleep(0.01)
        assert False, "the fake server did not get there"

    def reply(self, c, since, name="", idx=0):
        latest = self.latest()
        # dispatcher.d と同じ：bit0（待ちの上限）と bit2（名前なし）は，コントローラ名があるときだけ
        flags = self.flags_seq.pop(0) if self.flags_seq else self.flags
        if not name:
            flags &= 2
        since = min(since, latest)
        recs = [r for r in self.records if r[0] > since]
        b = struct.pack("<QII", latest, flags, len(recs))
        for seq, t0, t1, typ, cnt, src, msg in recs:
            s, m = src.encode(), msg.encode()
            b += struct.pack("<QQQIIH", seq, t0, t1, typ, cnt, len(s)) + s + struct.pack("<H", len(m)) + m
        if self.ext:
            b += b'\xAA\xBB'    # 未知の末尾の項目は読み飛ばせること
        out = struct.pack("<Q", len(b)) + b
        if self.cut is not None and idx >= self.cut_from:
            c.sendall(out[:self.cut])
            if self.reset:
                c.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            else:
                c.shutdown(socket.SHUT_RDWR)
            raise EOFError
        c.sendall(out)

    def close(self):
        self.stop = True
        self.join(3)


def rec(seq, typ=8, src="RX0", msg="overflow", cnt=1):
    return (seq, 1000 + seq, 2000 + seq, typ, cnt, src, msg)


def caught(fn):
    with warnings.catch_warnings(record=True) as w:
        warnings.simplefilter("always")
        fn()
    return [str(x.message) for x in w if issubclass(x.category, ezsdr.EzSDRWarning)]


def client(srv, **kw):
    return ezsdr.EzSDRClient("127.0.0.1", srv.port, **kw)


def test_old_fallback():
    srv = FakeServer(new=False)
    try:
        c = client(srv)
        assert c.supportsErrors is False
        with c:
            assert c.supportsErrors is False
            c.stopAllController()
            assert c.fetchErrors() == []
        with c:     # 二度目は最初から "3.0.11"
            c.stopAllController()
        srv.wait_for(lambda: len(srv.versions) == 3 and len(srv.log) == 2)
        assert c.checkErrors() == [] and c.fetchErrors() == []     # 接続を開かない
        # 接続は受け付けた順に処理される．探りの接続が処理されたとき，その前に余分な接続が無かったと言える
        probe = socket.create_connection(("127.0.0.1", srv.port))
        probe.sendall(struct.pack("<H", 5) + b"probe")
        srv.wait_for(lambda: "probe" in srv.versions)
        probe.close()
        assert srv.versions == ["3.0.11+err1", "3.0.11", "3.0.11", "probe"], srv.versions
        assert all(t != "@server" or b[0] != 5 for t, b in srv.log)
    finally:
        srv.close()


def test_ignore_and_bad_mode():
    srv = FakeServer(new=True, records=[rec(1)])
    try:
        c = client(srv, errors="ignore")
        with c:
            c.stopAllController()
            assert c.fetchErrors() == []
        srv.wait_for(lambda: len(srv.log) == 1)
        assert srv.versions == ["3.0.11"] and srv.queries == []
        try:
            client(srv, errors="loud")
            assert False
        except ValueError:
            pass
        assert ezsdr.EzSDRClient(None, 0).supportsErrors is False
    finally:
        srv.close()


def test_skip_and_cursor():
    srv = FakeServer(new=True, records=[rec(1), rec(2)])
    try:
        c = client(srv)
        with c:
            assert c.supportsErrors
            assert srv.queries[0] == (2**64 - 1, 0, "")
            assert c._cursor == 2
            assert c.fetchErrors() == []
            srv.records.append(rec(3, msg="new"))
            r = c.fetchErrors()
            assert [x.seq for x in r] == [3] and r[0].type == "RX_OVERFLOW" and r[0].source == "RX0"
            assert r[0].firstTimeUs == 1003 and r[0].lastTimeUs == 2003 and r[0].message == "new"
        n = len(srv.queries)
        srv.records.append(rec(4, typ=5, src="TX0", msg="u"))
        with c:     # 再接続では読み飛ばさない
            assert srv.queries[n:] == []
            r = c.fetchErrors()
            assert [x.seq for x in r] == [4] and r[0].type == "TX_UNDERFLOW"
            assert [x.seq for x in c.fetchErrors(since=0)] == [1, 2, 3, 4]
            assert c.fetchErrors() == []        # since 指定は位置を動かさない
    finally:
        srv.close()


def test_warn_and_suppression():
    srv = FakeServer(new=True)
    try:
        c = client(srv)
        with c:
            srv.records.append(rec(1))
            w = caught(c.stopAllController)
            assert len(w) == 1 and "overflow" in w[0] and "RX0" in w[0], w
            srv.records.append(rec(2))      # 同じ (source, type, message)
            assert caught(c.stopAllController) == []
            assert len(c.fetchErrors(since=0)) == 2     # 件数などは fetchErrors で読める
            srv.records.append(rec(3, msg="other"))
            assert len(caught(c.stopAllController)) == 1
            srv.flags = 2
            w = caught(c.stopAllController)
            assert len(w) == 1 and "lost" in w[0], w
            # 未知の種類は番号のまま
            srv.flags = 0
            srv.records.append(rec(4, typ=99, msg="x"))
            assert c.fetchErrors()[0].type == 99
    finally:
        srv.close()


def test_raise():
    srv = FakeServer(new=True)
    try:
        c = client(srv, errors="raise")
        with c:
            srv.records += [rec(1), rec(2, typ=3, src="TX0", msg="bad")]
            try:
                c.stopAllController()
                assert False
            except ezsdr.EzSDRError as e:
                assert isinstance(e, RuntimeError)
                assert [r.seq for r in e.records] == [1, 2] and "bad" in str(e)
            srv.records.append(rec(3))
            srv.flags = 1
            tx = ezsdr.CyclicTransmitter(c, "TX0")     # bit0 は名前を指定した問い合わせだけ
            w = caught(lambda: _expect_raise(tx.stopTransmitLoop))
            assert len(w) == 1 and "may be missing" in w[0], w
            # raise は抑制しない
            srv.flags = 0
            srv.records.append(rec(4))
            _expect_raise(c.stopAllController)
    finally:
        srv.close()


def _expect_raise(f):
    try:
        f()
        assert False
    except ezsdr.EzSDRError:
        pass


def test_device_thread_wait():
    srv = FakeServer(new=True)
    try:
        c = client(srv)
        tx = ezsdr.CyclicTransmitter(c, "TX0")
        rx = ezsdr.CyclicReceiver(c, "RX1")
        with c:
            n = len(srv.queries)
            tx.setTransmitSignal(np.ones((1, 8)))
            assert srv.queries[n:] == [(0, 10000, "TX0")], srv.queries[n:]
            n = len(srv.queries)
            tx.transmit(np.ones((1, 8)))     # 三つの命令で，問い合わせは一度
            assert srv.queries[n:] == [(0, 10000, "TX0")], srv.queries[n:]
            for f, nm in [(tx.startTransmitLoop, "TX0"), (tx.stopTransmitLoop, "TX0"),
                          (rx.startReceiveLoop, "RX1"), (rx.stopReceiveLoop, "RX1"),
                          (lambda: rx.changeAlignSize(4096), "RX1")]:
                n = len(srv.queries)
                f()
                assert srv.queries[n:] == [(0, 10000, nm)], (nm, srv.queries[n:])
            n = len(srv.queries)
            c.stopAllController()
            assert srv.queries[n:] == [(0, 0, "")]
    finally:
        srv.close()


def test_bit0_and_trailing_extension():
    srv = FakeServer(new=True, ext=True)
    try:
        c = client(srv)
        tx = ezsdr.CyclicTransmitter(c, "TX0")
        with c:
            srv.flags = 1
            srv.records.append(rec(1))
            w = caught(tx.stopTransmitLoop)
            assert len(w) == 2 and any("may be missing" in x for x in w), w   # 記録の警告と bit0 の警告
            assert c.lastErrorFlags == 1
            assert caught(c.stopAllController) == []        # 名前なしでは bit0 は立たない
            srv.flags = 4
            w = caught(lambda: ezsdr.CyclicTransmitter(c, "NOPE").stopTransmitLoop())
            assert len(w) == 1 and "not found" in w[0], w
    finally:
        srv.close()


def test_raw_sendMsg_no_check():
    srv = FakeServer(new=True, raw_reply=struct.pack("<Q", 3) + b"abc")
    try:
        c = client(srv)
        with c:
            n = len(srv.queries)
            c.sendMsg("RX0", b'\x16')
            assert srv.queries[n:] == []
            assert sigdatafmt.readStringFromSock(c.sock, sigdatafmt.readInt64FromSock(c.sock)) == "abc"
            rx = ezsdr.CyclicReceiver(c, "RX0")
            rx.sendMsgWQ(b'\x16', b'')
            assert srv.queries[n:] == []
            assert sigdatafmt.readInt64FromSock(c.sock) == 3
            sigdatafmt.readStringFromSock(c.sock, 3)
            srv.raw_reply = struct.pack("<Q", 0)
            assert c.getParamFromDevice("USRP0", "k") is None      # 単一デバイスは応答を読んでから一度確認する
            assert len(srv.queries) == n + 1
            n = len(srv.queries)
            # 単一でない宛先への getParam は，以後この接続で確認しない（応答を一つしか読まないため）
            assert c.getParamFromDevice("@alldevs", "k") is None
            assert c.getParamFromDevice("/dev.*", "k") is None
            assert srv.queries[n:] == []
    finally:
        srv.close()


def test_wait_only_for_single_controller():
    srv = FakeServer(new=True)
    try:
        c = client(srv)
        with c:
            for t in ("@allctrls", "/TX.*"):
                n = len(srv.queries)
                ezsdr.CyclicTransmitter(c, t).startTransmitLoop()
                assert srv.queries[n:] == [(0, 0, "")], (t, srv.queries[n:])
            assert caught(ezsdr.CyclicTransmitter(c, "@allctrls").startTransmitLoop) == []
    finally:
        srv.close()


def test_server_restart():
    srv = FakeServer(new=True, records=[rec(1), rec(2), rec(3)])
    try:
        c = client(srv)
        with c:
            assert c._cursor == 3
            srv.records = [rec(1, msg="after restart")]
            r = c.fetchErrors()
            assert [x.message for x in r] == ["after restart"], r
            assert [q[0] for q in srv.queries[-2:]] == [3, 0]
            assert c._cursor == 1
            assert c.fetchErrors() == []
    finally:
        srv.close()


def test_server_restart_keeps_first_flags():
    srv = FakeServer(new=True, records=[rec(1), rec(2), rec(3)])
    try:
        c = client(srv)
        tx = ezsdr.CyclicTransmitter(c, "TX0")
        with c:
            srv.records = [rec(1, msg="after restart")]
            srv.flags_seq = [1, 2]      # 待った問い合わせは bit0，読み直しは bit1
            w = caught(tx.stopTransmitLoop)
            assert any("may be missing" in x for x in w) and any("after restart" in x for x in w), w
            assert srv.queries[-2:] == [(3, 10000, "TX0"), (0, 0, "")], srv.queries[-2:]
            assert any("lost" in x for x in w), w     # 読み直しの bit1
    finally:
        srv.close()


def _sync_reply(tag, body):
    return struct.pack("<Q", 0) if tag == "USRP0" and body[0] == 1 else None     # getParam だけに応答


def test_sync_raise_queries_all_then_raises_once():
    srv = FakeServer(new=True)      # sync() は応答を読まない（setParam だけ）
    try:
        sc = ezsdr.SimpleClient("127.0.0.1", srv.port, 1, 1)
        sc.client.errors = "raise"
        with sc:
            n = len(srv.queries)
            srv.records.append(rec(1, typ=3, src="TX0", msg="bad"))
            try:
                sc.sync()
                assert False
            except ezsdr.EzSDRError as e:
                assert [r.seq for r in e.records] == [1]
            assert [q[1:] for q in srv.queries[n:]] == [(0, ""), (10000, "TX0"), (10000, "RX0")], srv.queries[n:]
    finally:
        srv.close()


def test_syncUSRPLoopTXRX_checks_after_all_starts():
    srv = FakeServer(new=True, raw_reply=_sync_reply)
    try:
        c = client(srv)
        tx = ezsdr.CyclicTransmitter(c, "TX0")
        rx = ezsdr.CyclicReceiver(c, "RX0")
        with c:
            n = len(srv.queries)
            m = len(srv.events)
            ezsdr.syncUSRPLoopTXRX(c, ["USRP0"], [tx], [rx], sleepTime=0.05)
            srv.wait_for(lambda: srv.events[m:].count("q") == 2)
            assert [q[1:] for q in srv.queries[n:]] == [(10000, "TX0"), (10000, "RX0")], srv.queries[n:]
            ev = [e for e in srv.events[m:] if e == "q" or (isinstance(e, tuple) and e[1] == 0x11)]
            assert ev == [("c", 0x11), ("c", 0x11), "q", "q"], ev
    finally:
        srv.close()


def test_syncUSRPLoopTXRX_waits_every_device():
    # 時刻合わせの終わりはデバイスごとに違う（#42）ので，先頭だけでなく全部を待ってから開始する
    srv = FakeServer(new=True, raw_reply=lambda tag, body: struct.pack("<Q", 0) if tag in ("USRP0", "HACKRF0") and body[0] == 1 else None)   # 両デバイスの getParam に応答
    try:
        c = client(srv)
        tx = ezsdr.CyclicTransmitter(c, "TX0")
        with c:
            m = len(srv.log)
            ezsdr.syncUSRPLoopTXRX(c, ["HACKRF0", "USRP0"], [tx], [], sleepTime=0.05)
            srv.wait_for(lambda: ("c", 0x11) in _labels(srv.log[m:]))
            ev = _labels(srv.log[m:])
            i1 = ev.index(("get", "HACKRF0", "wait_set_time_unknown_pps"))
            i2 = ev.index(("get", "USRP0", "wait_set_time_unknown_pps"))
            i3 = ev.index(("c", 0x11))
            assert i1 < i3 and i2 < i3, ev
    finally:
        srv.close()


def test_syncUSRPLoopTXRX_other_client_does_not_hang():
    # 同じサーバを指す別のクライアントの送信機を渡しても，接続が重ならず最後まで進む
    srv = FakeServer(new=True, raw_reply=_sync_reply)
    try:
        a = client(srv)
        b = client(srv)
        tx = ezsdr.CyclicTransmitter(b, "TX0")
        t = threading.Thread(target=ezsdr.syncUSRPLoopTXRX, args=(a, ["USRP0"], [tx], []), kwargs={"sleepTime": 0.05}, daemon=True)
        t.start()
        t.join(3)      # 偽のサーバは黙った接続を 5 秒で切るので，それより短く待つ
        assert not t.is_alive(), "syncUSRPLoopTXRX hung with two clients"
    finally:
        srv.close()


def test_reset_mid_response():
    srv = FakeServer(new=True, cut=5, cut_from=1, reset=True)
    try:
        c = client(srv)
        try:
            with c:
                c.stopAllController()       # 自動の確認の応答の途中で RST
            assert False
        except ConnectionError:
            pass
        assert c.sock is None and c.enterCount == 0
    finally:
        srv.close()


def test_simpleclient_one_check():
    samples = np.array([1 + 2j, 3 + 4j, 5 + 6j, 7 + 8j], dtype=np.complex64)

    def reply(tag, body):
        mt = body[8 + struct.unpack_from("<Q", body, 0)[0]]
        if mt == 0x14:
            return b'S'
        if mt == 0x15:     # 結果の数 1，バッファ 1 本，4 サンプル
            return struct.pack("<QQQ", 1, 1, 4) + samples.tobytes()

    srv = FakeServer(new=True, raw_reply=reply)
    try:
        sc = ezsdr.SimpleClient("127.0.0.1", srv.port, 1, 1)
        with sc:
            n = len(srv.events)
            out = sc.receive(4)
            assert np.array_equal(out[0], samples), out
            assert srv.events[n:] == [("c", 0x14), ("c", 0x15), "q"], srv.events[n:]    # 結果を読み切ってから問い合わせる
    finally:
        srv.close()


def test_multi_target_responses():
    # 宛先ごとに応答が返る（読むのは一つ）．残りがある接続では，自動の確認をしない
    dt = struct.pack("<Q", 14) + b"ComplexFloat32"
    srv = FakeServer(new=True, raw_reply=dt)
    try:
        c = client(srv)
        with c:
            n = len(srv.queries)
            rx = ezsdr.CyclicReceiver(c, "@allctrls", dtype_wire=None)
            assert rx.dtype_wire == np.complex64
            c.stopAllController()
            assert srv.queries[n:] == []
        with c:     # 新しい接続では再び確認する
            c.stopAllController()
            assert len(srv.queries) == n + 1
    finally:
        srv.close()
    srv = FakeServer(new=True, raw_reply=struct.pack("<Q", 0))
    try:
        c = client(srv)
        with c:
            n = len(srv.queries)
            assert c.getParamFromDevice("@alldevs", "k") is None
            c.stopAllController()
            assert c.getParamFromDevice("/dev.*", "k") is None
            assert srv.queries[n:] == []
        with c:
            c.stopAllController()
            assert len(srv.queries) == n + 1
    finally:
        srv.close()


def _labels(log):
    """偽サーバの受信記録を，順序を調べるための印の列にする．"""
    out = []
    for tag, body in log:
        if tag == "@server":
            if body[0] == 5:
                out.append(("q", struct.unpack_from("<Q", body, 1)[0]))
        elif tag == "@alldevs" and body[0] == 0:       # setParam：種別，キー長，キー，値長，値
            kl = struct.unpack_from("<Q", body, 1)[0]
            key = body[9:9 + kl].decode()
            vl = struct.unpack_from("<Q", body, 9 + kl)[0]
            out.append(("set", key, body[17 + kl:17 + kl + vl].decode()))
        elif tag in ("USRP0", "HACKRF0") and body[0] == 1:   # getParam
            out.append(("get", tag, body[9:].decode()))
        else:
            try:
                out.append(("c", body[8 + struct.unpack_from("<Q", body, 0)[0]]))
            except (struct.error, IndexError):
                pass
    return out


def test_sync_checks_each_controller():
    srv = FakeServer(new=True)
    try:
        sc = ezsdr.SimpleClient("127.0.0.1", srv.port, 1, 1)
        with sc:
            n = len(srv.queries)
            m = len(srv.log)
            sc.sync()
            # wait の後の往復の問い合わせ（since が最大）と，コントローラごとの確認
            assert [q[1:] for q in srv.queries[n:]] == [(0, ""), (10000, "TX0"), (10000, "RX0")], srv.queries[n:]
            srv.wait_for(lambda: srv.events[n:].count("q") == 3)
            ev = _labels(srv.log[m:])
            assert not any(e[0] == "get" for e in ev), ev
            i0 = ev.index(("set", "set_time_unknown_pps_to_zero", "[]"))
            i1 = ev.index(("set", "wait_set_time_unknown_pps", "[]"))
            i2 = next(i for i, e in enumerate(ev) if e[0] == "q")
            i3 = ev.index(("c", 0x11))
            assert i0 < i1 < i2 < i3, ev
            assert ev[i2] == ("q", 2**64 - 1), ev
            # 開始命令をすべて送ってから，コントローラごとに問い合わせる
            ev = [e for e in srv.events[n:] if e == "q" or (isinstance(e, tuple) and e[1] == 0x11)]
            assert ev == ["q", ("c", 0x11), ("c", 0x11), "q", "q"], ev
    finally:
        srv.close()


def test_sync_errors_ignore_waits_for_usrp0():
    srv = FakeServer(new=True, raw_reply=_sync_reply)
    try:
        sc = ezsdr.SimpleClient("127.0.0.1", srv.port, 1, 1)
        sc.client.errors = "ignore"
        with sc:
            m = len(srv.log)
            sc.sync()
            srv.wait_for(lambda: _labels(srv.log[m:]).count(("c", 0x11)) == 2)
            ev = _labels(srv.log[m:])
            i1 = ev.index(("set", "wait_set_time_unknown_pps", "[]"))
            i2 = ev.index(("get", "USRP0", "wait_set_time_unknown_pps"))
            i3 = ev.index(("c", 0x11))
            assert i1 < i2 < i3, ev
            assert not any(e[0] == "q" for e in ev), ev
    finally:
        srv.close()


def test_connection_closed():
    srv = FakeServer(new=True, cut=12)
    try:
        c = client(srv)
        try:
            with c:     # 最初の接続の読み飛ばしの問い合わせで切られる
                pass
            assert False
        except ConnectionError:
            pass
    finally:
        srv.close()
    a, b = socket.socketpair()
    b.close()
    for f in (sigdatafmt.readInt32FromSock, sigdatafmt.readInt64FromSock):
        try:
            f(a)
            assert False
        except ConnectionError:
            pass


def test_short_reads():
    a, b = socket.socketpair()
    b.sendall(struct.pack("<Q", 2**40 + 5)[:3])
    t = threading.Timer(0.2, lambda: b.sendall(struct.pack("<Q", 2**40 + 5)[3:]))
    t.start()
    assert sigdatafmt.readInt64FromSock(a) == 2**40 + 5
    b.sendall(b'\x01\x00')
    b.close()
    try:
        sigdatafmt.readInt32FromSock(a)     # 4 バイトに足りないまま閉じる
        assert False
    except ConnectionError:
        pass


def test_F_response_message():
    class Srv(FakeServer):
        def serve(self, c):
            n = struct.unpack("<H", recvn(c, 2))[0]
            recvn(c, n)
            c.sendall(b'S')
            while True:
                n = struct.unpack("<H", recvn(c, 2))[0]
                tag = recvn(c, n).decode()
                body = recvn(c, struct.unpack("<Q", recvn(c, 8))[0])
                if tag == "@server":
                    self.queries.append(1)
                    self.reply(c, struct.unpack_from("<Q", body, 1)[0])
                else:
                    c.sendall(b'F')
    srv = Srv(new=True)
    try:
        c = client(srv)
        rx = ezsdr.CyclicReceiver(c, "RX0")
        with c:
            srv.records.append(rec(1, typ=8, src="RX0", msg="queue full"))
            try:
                rx.receiveRequestOnly(100)
                assert False
            except RuntimeError as e:
                assert "queue full" in str(e) and not isinstance(e, ezsdr.EzSDRError)
    finally:
        srv.close()


def test_receive_response_count_not_one():
    """結果の数が 1 でないとき assert ではなく RuntimeError（python -O で待ち続けにならない）．サーバの記録の文を添える"""
    for new in (True, False):
        srv = FakeServer(new=new, raw_reply=lambda tag, body: struct.pack("<Q", 0))
        try:
            c = client(srv)
            rx = ezsdr.CyclicReceiver(c, "RX0")
            with c:
                if new:
                    srv.records.append(rec(1, typ=1, src="RX0", msg="Result count exceeds outstanding requests"))
                try:
                    rx.receiveResponseOnly()
                    assert False
                except RuntimeError as e:
                    assert not isinstance(e, (AssertionError, ezsdr.EzSDRError)), type(e)
                    assert "got 0" in str(e)
                    assert ("outstanding requests" in str(e)) == new, str(e)
        finally:
            srv.close()


def test_receive_zero_length_result():
    """長さ 0 の結果（サーバが諦めた受信）は (チャネル数, 0) の配列．記録は errors の方針に従う"""
    def reply(tag, body):
        mt = body[8 + struct.unpack_from("<Q", body, 0)[0]]
        if mt == 0x14:
            return b'S'
        return struct.pack("<QQQQ", 1, 2, 0, 0)     # 結果 1 件，バッファ 2 本，どちらも長さ 0

    for mode in ("warn", "raise", "ignore"):
        srv = FakeServer(new=True, raw_reply=reply)
        try:
            c = client(srv, errors=mode)
            rx = ezsdr.CyclicReceiver(c, "RX0")
            with c:
                srv.records.append(rec(1, typ=10, src="RX0", msg="No samples for 60 s"))
                if mode == "raise":
                    try:
                        rx.receive(100)
                        assert False
                    except ezsdr.EzSDRError as e:
                        assert "No samples" in str(e)
                else:
                    out = []
                    w = caught(lambda: out.append(rx.receive(100)))
                    assert out[0].shape == (2, 0), out[0].shape
                    assert (len(w) == 1 and "No samples" in w[0]) == (mode == "warn"), w
        finally:
            srv.close()


def test_try_receive():
    """tryReceive：最大 1・最小 0 を送り，0 件は None（記録なしなら警告も例外もなし），1 件は receiveResponseOnly と同じ配列，2 件は RuntimeError"""
    def reply(tag, body):
        return reply.out
    for n in (0, 1, 2):
        reply.out = struct.pack("<Q", n)
        if n == 1:      # バッファ 2 本，長さ 3 のサンプル（complex64）
            one = np.arange(3, dtype=np.complex64)
            reply.out += struct.pack("<Q", 2) + b"".join(struct.pack("<Q", 3) + one.tobytes() for _ in range(2))
        srv = FakeServer(new=True, raw_reply=reply)
        try:
            c = client(srv)
            rx = ezsdr.CyclicReceiver(c, "RX0")
            with c:
                out = []
                w = caught(lambda: out.append(_try_or_err(rx)))
                body = [b for t, b in srv.log if t == "RX0"][0]
                k = 8 + struct.unpack_from("<Q", body, 0)[0]
                assert body[k] == 0x15 and struct.unpack_from("<QQ", body, k + 1) == (1, 0), body
                if n == 0:
                    assert out[0] is None and not w, (out, w)
                elif n == 1:
                    assert out[0].shape == (2, 3) and out[0].dtype == np.complex64 and not w
                    assert np.array_equal(out[0], np.array([one, one]))
                    srv.raw_reply = reply
                    assert np.array_equal(rx.receiveResponseOnly(), out[0])     # 同じ形・型
                else:
                    assert isinstance(out[0], RuntimeError) and "got 2" in str(out[0]) and "tryReceive" in str(out[0]), out
        finally:
            srv.close()


def _try_or_err(rx):
    try:
        return rx.tryReceive()
    except RuntimeError as e:
        return e


def test_try_receive_auto_check():
    """記録があるとき，errors の設定が receiveResponseOnly と同じに働く"""
    for mode in ("warn", "raise", "ignore"):
        srv = FakeServer(new=True, raw_reply=struct.pack("<Q", 0))
        try:
            c = client(srv, errors=mode)
            rx = ezsdr.CyclicReceiver(c, "RX0")
            with c:
                srv.records.append(rec(1))
                if mode == "raise":
                    try:
                        rx.tryReceive()
                        assert False
                    except ezsdr.EzSDRError as e:
                        assert "overflow" in str(e)
                else:
                    out = []
                    w = caught(lambda: out.append(rx.tryReceive()))
                    assert out[0] is None
                    assert (len(w) == 1 and "overflow" in w[0]) == (mode == "warn"), w
        finally:
            srv.close()


def test_batch_checks_once_at_exit():
    srv = FakeServer(new=True)
    try:
        c = client(srv)
        tx0 = ezsdr.CyclicTransmitter(c, "TX0")
        tx1 = ezsdr.CyclicTransmitter(c, "TX1")
        with c:
            n = len(srv.queries)
            with c.batch():
                tx0.transmit(np.ones((1, 8)))
                tx1.transmit(np.ones((1, 8)))
                assert srv.queries[n:] == [], srv.queries[n:]     # 中では待たない
            assert srv.queries[n:] == [(0, 10000, "TX0"), (0, 10000, "TX1")], srv.queries[n:]
            n = len(srv.queries)
            tx0.startTransmitLoop()     # 抜けたあとは，今までどおり命令ごとに確認する
            assert srv.queries[n:] == [(0, 10000, "TX0")], srv.queries[n:]
    finally:
        srv.close()

def test_batch_raise_once_and_skip_on_exception():
    srv = FakeServer(new=True)
    try:
        c = client(srv, errors="raise")
        tx0 = ezsdr.CyclicTransmitter(c, "TX0")
        tx1 = ezsdr.CyclicTransmitter(c, "TX1")
        with c:
            n = len(srv.queries)
            try:
                with c.batch():
                    tx0.startTransmitLoop()
                    raise KeyError("user")
            except KeyError:
                pass
            assert srv.queries[n:] == [], srv.queries[n:]     # 例外で抜けたら確認しない
            srv.records.append(rec(1, typ=3, src="TX1", msg="bad"))
            n = len(srv.queries)
            with_err = None
            try:
                with c.batch():
                    tx0.startTransmitLoop()
                    tx1.startTransmitLoop()
            except ezsdr.EzSDRError as ex:
                with_err = ex
            assert with_err is not None and len(with_err.records) == 1, with_err    # 一度だけの例外
            assert [q[1:] for q in srv.queries[n:]] == [(10000, "TX0"), (10000, "TX1")], srv.queries[n:]
    finally:
        srv.close()

if __name__ == "__main__":
    for name, fn in sorted(globals().items()):
        if name.startswith("test_"):
            fn()
            print("ok", name)
    print("all passed")
