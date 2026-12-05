"""onTime，sigdatafmt.compress，消した旧クラス，docs/v3.md の例の自己試験．サーバもハードウェアも要らない．

    python3 client/test_client_misc.py
"""
import os
import socket
import sys
import zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import ezsdr
import sigdatafmt


def raises(exc, fn, *a, text=None):
    try:
        fn(*a)
    except exc as e:
        assert text is None or text in str(e), str(e)
        return
    raise AssertionError(f"{fn.__name__}{a} did not raise {exc.__name__}")


# onTime
assert ezsdr.onTime(0.2).hex() == "0800000000000000" "af02c016" "00c2eb0b00000000"
assert ezsdr.onTime(0) == ezsdr.onTime(-1e-10)
raises(ValueError, ezsdr.onTime, -0.1, text="must not be negative")
raises(ValueError, ezsdr.onTime, -1, text="must not be negative")
raises(ValueError, ezsdr.onTime, float("nan"))
raises(OverflowError, ezsdr.onTime, float("inf"))

# compress / decompress
rng = np.random.default_rng(0)
k = rng.integers(-1000, 1000, 500)
cases = {
    "zeros": (np.zeros(64, np.complex64), None),
    "empty": (np.zeros(0, np.complex64), None),
    "imag only": ((1j * k / 32767.5).astype(np.complex64), 32767.5),
    "random": ((rng.uniform(-1, 1, 500) + 1j * rng.uniform(-1, 1, 500)).astype(np.complex64), 32767),
}
tol = 0.5 / 32767 + 1e-6
for name, (sig, scale) in cases.items():
    data = sigdatafmt.compress(sig)
    out = sigdatafmt.decompress(data)
    assert out.shape == sig.shape and np.all(np.abs(out.real - sig.real) <= tol) and np.all(np.abs(out.imag - sig.imag) <= tol), name
    if scale is not None:
        got = np.frombuffer(zlib.decompress(data)[:4], np.float32)[0]
        assert got == np.float32(scale), (name, got)
    if len(sig):    # 長さ0の FLAC は対象外
        out = sigdatafmt.decompress_flac(sigdatafmt.compress_flac(sig))
        assert np.all(np.abs(out.real - sig.real) <= tol) and np.all(np.abs(out.imag - sig.imag) <= tol), name + " flac"
# scale を明示したときは変わらない．期待値は，変更前（HEAD）の sigdatafmt.py が作ったバイト列
small = (np.array([0.5, -0.25, 0.125, 0, 1.0]) + 1j * np.array([0, 0.75, -0.5, 0.3, -1.0])).astype(np.complex64)
# zlib の実装で圧縮後のバイト列は変わりうるので，解いた中身（目盛り 4 バイト＋データ）で比べる
assert zlib.decompress(sigdatafmt.compress(small, scale=1000)).hex() == "00007a447486fd8068806e8cac9802ff0000040003fe01fc"
fl = sigdatafmt.compress_flac(small, scale=1000)
assert fl[:4].hex() == "00007a44"    # 目盛り 1000．FLAC 本体は libsndfile の版で変わりうるので，中身は復号して比べる
assert np.allclose(sigdatafmt.decompress_flac(fl), small, atol=1e-3)

# SimpleMockClient と消したもの
m = ezsdr.SimpleMockClient(1, 1)
m.transmit(np.ones((1, 4096), np.complex64))
m.sync()
m.changeRxAlignSize(1024)
assert m.receive(100).shape == (1, 100)
assert not hasattr(ezsdr.SimpleMockClient, "skipRx")
assert not hasattr(ezsdr, "SimpleClientWithTimeSeriesPlot")
assert not hasattr(ezsdr, "plotTimeSeries")


# docs/v3.md の「生のソケットで送る」例と同じ
def sendVersion(sock):
    sock.sendall(len(b"3.0.11").to_bytes(2, 'little'))
    sock.sendall(b"3.0.11")


def sendMessage(sock, target, message):
    target = target.encode(encoding="utf-8")
    sock.sendall(len(target).to_bytes(2, 'little'))
    sock.sendall(target)
    sock.sendall(len(message).to_bytes(8, 'little'))
    sock.sendall(message)


def sendCommand(sock, target, cmdid, cmdbin, options):
    msg = len(options).to_bytes(8, 'little')
    msg += options
    msg += cmdid.to_bytes(1, 'little')
    msg += cmdbin
    sendMessage(sock, target, msg)


def recvAll(sock, peer):
    peer.shutdown(socket.SHUT_WR)
    buf = b""
    while True:
        d = sock.recv(65536)
        if not d:
            return buf
        buf += d


txsignal = np.ones(1024)
a, b = socket.socketpair()
sendVersion(a)
sendCommand(a, "TX0", 0b00010000, len(txsignal).to_bytes(8, 'little') + txsignal.astype(np.complex64).tobytes(), b'')
sendCommand(a, "TX0", 0b00010001, b'', b'')
raw = recvAll(b, a)
a.close()
b.close()

# ezsdr.py が同じ命令で作るバイト列
a, b = socket.socketpair()
client = ezsdr.EzSDRClient(None, 0, errors="ignore")
client.sock = a
sigdatafmt.writeStringToSock(a, client.ifaceVersion)   # EzSDRClient.__enter__ が接続の直後に送るもの（errors="ignore" の経路）
tx = ezsdr.CyclicTransmitter(client, "TX0")
with client:    # 外側で入っておき，命令ごとに接続が閉じないようにする
    tx.setTransmitSignal(txsignal.reshape(1, -1))
    tx.startTransmitLoop()
expected = b""    # with を出るとクライアントが接続を閉じるので，EOF まで読める
while True:
    d = b.recv(65536)
    if not d:
        break
    expected += d
# docs/v3.md のバイト列の説明と一致する
head = bytes([0x06, 0x00, 0x33, 0x2e, 0x30, 0x2e, 0x31, 0x31, 0x03, 0x00, 0x54, 0x58, 0x30,
              0x11, 0x20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x10, 0x00, 0x04, 0, 0, 0, 0, 0, 0])
assert raw.startswith(head), raw[:45].hex()
assert raw == expected, (raw[:40].hex(), expected[:40].hex())

print("all passed")
