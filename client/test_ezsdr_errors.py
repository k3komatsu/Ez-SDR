"""ezsdr.py の挨拶，命令と応答の枠，記録の読み出しの自己試験．実機もサーバも要らない．

    python3 client/test_ezsdr_errors.py

127.0.0.1 でスレッドとして動く偽のサーバに対して確かめる．
"""
import os
import signal
import socket
import struct
import sys
import threading

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ezsdr

signal.alarm(60)   # どこかが止まったら，ハングせずに落とす

MAGIC = b"EZSDR\0\0\0"


def recvn(c, n):
    b = b''
    while len(b) < n:
        d = c.recv(n - len(b))
        if not d:
            raise EOFError
        b += d
    return b


def string(s):
    return struct.pack("<Q", len(s.encode())) + s.encode()


def hello(result, text):
    return MAGIC + struct.pack("<IIII", result, 1, 0, 0) + string(text)


def record(seq, typ, count, cmdSeq, source, message, dev=-2**63):
    return struct.pack("<QIIQqqqq", seq, typ, count, cmdSeq, 10, 20, dev, dev) + string(source) + string(message)


def response(cmd, status, records=(), body=b"", flags=0, cmdSeq=1, latest=0):
    f = struct.pack("<IIIIQQQ", cmd, status, flags, 0, cmdSeq, latest, len(records)) + b"".join(records)
    f += struct.pack("<Q", len(body)) + body
    return struct.pack("<Q", len(f)) + f


class FakeServer(threading.Thread):
    """接続を一つ受け，挨拶に greeting を返し，命令ごとに replies を順に返して閉じる．"""

    def __init__(self, greeting, replies=()):
        super().__init__(daemon=True)
        self.greeting = greeting
        self.replies = list(replies)
        self.hello = None
        self.requests = []      # (cmd, flags, target, payload)
        self.srv = socket.socket()
        self.srv.bind(("127.0.0.1", 0))
        self.srv.listen(1)
        self.port = self.srv.getsockname()[1]
        self.start()

    def run(self):
        c, _ = self.srv.accept()
        with c:
            self.hello = recvn(c, 24)
            c.sendall(self.greeting)
            try:
                for r in self.replies:
                    (n,) = struct.unpack("<Q", recvn(c, 8))
                    f = recvn(c, n)
                    cmd, flags, tlen = struct.unpack_from("<IIQ", f, 0)
                    self.requests.append((cmd, flags, f[16:16 + tlen].decode(), f[16 + tlen:]))
                    c.sendall(r)
                c.recv(1)       # クライアントが閉じるのを待つ
            except (EOFError, ConnectionError):
                pass


def raises(exc, f, text):
    try:
        f()
    except exc as e:
        assert text in str(e), str(e)
        return
    raise AssertionError(f"{exc.__name__} was not raised")


# 挨拶と命令の枠，応答と記録の読み取り
recs = [record(5, 1, 2, 7, "TX0", "断りました"), record(6, 99, 1, 0, "@server", "x", dev=123)]
log = struct.pack("<QIIQ", 6, 1, 0, 2) + b"".join(recs)
srv = FakeServer(hello(0, "Ez-SDR 3.1.0"), [
    response(0x21, 1, recs, flags=1, cmdSeq=7, latest=6),
    response(0x02, 0, body=log),
])
with ezsdr.EzSDRClient("127.0.0.1", srv.port) as client:
    assert client.serverVersion == "Ez-SDR 3.1.0"
    status, records, body, cmdSeq, latest, flags = client.call(0x21, "TX0")
    assert (status, body, cmdSeq, latest, flags) == (ezsdr.ERROR, b"", 7, 6, 1)
    r = client.call(0x02, payload=struct.pack("<Q", 4))
    assert r.status == ezsdr.OK and r.records == []
    assert ezsdr.parseLog(r.body) == (6, True, records)
srv.join(5)
assert srv.hello == MAGIC + struct.pack("<IIQ", 1, 0, 0)
assert srv.requests == [(0x21, 0, "TX0", b""), (0x02, 0, "", struct.pack("<Q", 4))]
assert records[0] == ezsdr.ErrorRecord(5, "COMMAND_REJECTED", 2, 7, 10, 20, None, None, "TX0", "断りました")
assert records[1].type == 99 and records[1].devFirstNs == 123
srv = FakeServer(hello(0, "v"))
with ezsdr.EzSDRClient("127.0.0.1", srv.port, stopOnDisconnect=True):
    pass
srv.join(5)
assert srv.hello == MAGIC + struct.pack("<IIQ", 1, 0, 1)

# batch：NOWAIT の ACCEPTED と，WAIT の Entry の読み取り
def entry(cmdSeq, cmd, status, flags, target, body=b""):
    return struct.pack("<QIIII", cmdSeq, cmd, status, flags, 0) + string(target) + struct.pack("<Q", len(body)) + body


waited = struct.pack("<Q", 2) + entry(3, 0x20, 0, 0, "TX0") + entry(4, 0x21, 1, 1, "RX0", b"ab")
srv = FakeServer(hello(0, "v"), [
    response(0x20, 3, cmdSeq=3),
    response(0x05, 1, [record(9, 1, 1, 4, "RX0", "x")], body=waited),
])
with ezsdr.EzSDRClient("127.0.0.1", srv.port) as client:
    r = client.call(0x20, "TX0", flags=ezsdr.NOWAIT)
    assert (r.status, r.cmdSeq, r.records, r.body) == (ezsdr.ACCEPTED, 3, [], b"")
    r = client.call(0x05)
    assert r.status == ezsdr.ERROR and r.records[0].cmdSeq == 4
    assert ezsdr.parseWait(r.body) == [ezsdr.WaitEntry(3, 0x20, ezsdr.OK, 0, "TX0", b""),
                                       ezsdr.WaitEntry(4, 0x21, ezsdr.ERROR, 1, "RX0", b"ab")]
srv.join(5)
assert srv.requests == [(0x20, ezsdr.NOWAIT, "TX0", b""), (0x05, 0, "", b"")]
for bad, text in ((waited[:-1], "entry body"), (waited[:20], "truncated WAIT body"), (b"", "truncated WAIT body"),
                  (waited + b"\0", "trailing")):
    raises(ConnectionError, lambda: ezsdr.parseWait(bad), text)

# 断りの返事と，挨拶の無い古いサーバ
srv = FakeServer(hello(1, "no old clients"))
raises(ConnectionError, ezsdr.EzSDRClient("127.0.0.1", srv.port).__enter__, "no old clients")
srv.join(5)
srv = FakeServer(b"S")      # v3.0 のサーバは，挨拶を返さない
old = ezsdr.EzSDRClient("127.0.0.1", srv.port)
threading.Timer(0.5, lambda: old.sock and old.sock.shutdown(socket.SHUT_RD)).start()
raises(ConnectionError, old.__enter__, "v3.0 server")
assert old.sock is None and old.enterCount == 0

# 応答の途中で切れた接続は閉じる
srv = FakeServer(hello(0, "v"), [response(0x21, 0)[:20]])
client = ezsdr.EzSDRClient("127.0.0.1", srv.port)
client.__enter__()
threading.Timer(0.5, lambda: client.sock.shutdown(socket.SHUT_RD)).start()
raises(ConnectionError, lambda: client.call(0x21, "TX0"), "closed")
assert client.sock is None and client.enterCount == 0

# 命令の番号の違う応答，本体の長さの合わない応答，短すぎる応答
good = response(0x21, 0, body=b"abc")
for bad, text in ((response(0x20, 0), "sent 0x21"), (struct.pack("<Q", len(good) - 9) + good[8:-1], "body length"),
                  (struct.pack("<Q", 4) + b"\0" * 4, "too short")):
    srv = FakeServer(hello(0, "v"), [bad])
    client = ezsdr.EzSDRClient("127.0.0.1", srv.port)
    client.__enter__()
    raises(ConnectionError, lambda: client.call(0x21, "TX0"), text)
    assert client.sock is None

print("all passed")
