import socket
import numpy as np
import scipy
from collections import namedtuple
import matplotlib.pyplot as plt
import multiprocessing as mp
import struct


complex_int8 = np.dtype([('real', np.int8), ('imag', np.int8)])
complex_int16 = np.dtype([('real', np.int16), ('imag', np.int16)])


_ERR_TYPES = {1: "COMMAND_REJECTED", 2: "DEVICE_EXCEPTION", 3: "TX_SIGNAL_REJECTED", 4: "TX_SEND_FAILED",
              5: "TX_UNDERFLOW", 6: "TX_SEQ_ERROR", 7: "TX_TIME_ERROR", 8: "RX_OVERFLOW", 9: "RX_LATE_COMMAND",
              10: "RX_ERROR", 11: "CAPTURE_FAILED", 12: "DEVICE_ERROR", 13: "TX_STOPPED_ON_DISCONNECT"}

# v3.1 のプロトコル（docs/design/v3.1-phase1.md §2）．数はすべて little-endian
_MAGIC = b"EZSDR\0\0\0"
_NO_TIME = -2**63

# 応答の状態
OK, ERROR, TIMEOUT, ACCEPTED = 0, 1, 2, 3

# call() の flags．START・STOP・送信信号の設定・alignSize の変更は，作業を積んだら ACCEPTED で返り，結果は WAIT で返る
NOWAIT = 1

# parseWait の一件．status は OK・ERROR・TIMEOUT，flags の bit0 は，この命令の記録の一部が記録簿から消えたこと
WaitEntry = namedtuple("WaitEntry", "cmdSeq cmd status flags target body")

# type は ErrType の名前．未知の値のときは番号（int）のまま．cmdSeq が 0 の記録は非同期の記録．装置の時刻が無ければ None
ErrorRecord = namedtuple("ErrorRecord", "seq type count cmdSeq firstTimeUs lastTimeUs devFirstNs devLastNs source message")

# flags の bit0 は，この命令の記録の一部が記録簿から消えたこと
Reply = namedtuple("Reply", "status records body cmdSeq logLatest flags")


def _readString(buf, pos):
    (n,) = struct.unpack_from("<Q", buf, pos)
    pos += 8
    if n > len(buf) - pos:
        raise ConnectionError("Malformed response: truncated string.")
    return buf[pos:pos + n].decode("utf-8", errors="replace"), pos + n


def _readRecords(buf, pos):
    """u64 件数と記録の並びを読み，(記録のリスト, 次の位置) を返す．"""
    (n,) = struct.unpack_from("<Q", buf, pos)
    pos += 8
    records = []
    for _ in range(n):
        seq, typ, count, cmdSeq, t0, t1, dev0, dev1 = struct.unpack_from("<QIIQqqqq", buf, pos)
        pos += 56
        source, pos = _readString(buf, pos)
        message, pos = _readString(buf, pos)
        records.append(ErrorRecord(seq, _ERR_TYPES.get(typ, typ), count, cmdSeq, t0, t1,
                                   None if dev0 == _NO_TIME else dev0, None if dev1 == _NO_TIME else dev1,
                                   source, message))
    return records, pos


def parseLog(body):
    """LOG_READ（0x02）の応答の本体を (latest, 一部が消えていたか, 記録のリスト) にする．"""
    latest, flags = struct.unpack_from("<QI", body, 0)
    records, _ = _readRecords(body, 16)
    return latest, bool(flags & 1), records


def parseWait(body):
    """WAIT（0x05）の応答の本体を WaitEntry のリストにする（受け付けた順）．記録は応答の records で，cmdSeq で対応する．"""
    entries = []
    try:
        (n,) = struct.unpack_from("<Q", body, 0)
        pos = 8
        for _ in range(n):
            cmdSeq, cmd, status, flags, _ = struct.unpack_from("<QIIII", body, pos)
            target, pos = _readString(body, pos + 24)
            (size,) = struct.unpack_from("<Q", body, pos)
            pos += 8
            if size > len(body) - pos:
                raise ConnectionError("Malformed response: truncated WAIT entry body.")
            entries.append(WaitEntry(cmdSeq, cmd, status, flags, target, body[pos:pos + size]))
            pos += size
    except struct.error as e:
        raise ConnectionError("Malformed response: truncated WAIT body.") from e
    if pos != len(body):
        raise ConnectionError("Malformed response: trailing bytes after the WAIT entries.")
    return entries


class EzSDRClient:
    def __init__(self, ipaddr, port, stopOnDisconnect=False):
        """stopOnDisconnect が真なら，接続が閉じたときに，その接続で始めた送信をサーバが止める．
        with の外の call() は命令ごとに接続を閉じるので，開始した送信もすぐ止まる．"""
        self.stopOnDisconnect = stopOnDisconnect
        self.sock = None
        self.ipaddr = ipaddr
        self.port = port
        self.enterCount = 0
        self.serverVersion = None

    def __enter__(self):
        if self.enterCount == 0:
            self._connect()
        self.enterCount += 1
        return self

    def __exit__(self, *args):
        if self.enterCount == 0:
            return

        self.enterCount -= 1
        if self.enterCount == 0:
            self._close()

    def _close(self):
        if self.sock is None:
            return
        try:
            self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:     # 相手が切った後（ENOTCONN など）．本体の例外を隠さない
            pass
        self.sock.close()
        self.sock = None

    def _recv(self, n):
        buf = bytearray(n)
        view = memoryview(buf)
        while len(view) != 0:
            got = self.sock.recv_into(view)
            if got == 0:
                raise ConnectionError("The server closed the connection.")
            view = view[got:]
        return bytes(buf)

    def _connect(self):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            self.sock.connect((self.ipaddr, self.port))
            self.sock.sendall(_MAGIC + struct.pack("<IIQ", 1, 0, 1 if self.stopOnDisconnect else 0))
            try:
                magic, result, _, _, _, n = struct.unpack("<8sIIIIQ", self._recv(32))
            except ConnectionError as e:
                raise ConnectionError("The server closed the connection during the handshake (is it an Ez-SDR v3.0 server?).") from e
            if magic != _MAGIC:
                raise ConnectionError(f"Unexpected handshake response: {magic!r}")
            text = self._recv(n).decode("utf-8", errors="replace")
            if result != 0:
                raise ConnectionError(f"The server refused the connection: {text}")
            self.serverVersion = text
        except BaseException:
            self._close()
            raise

    def call(self, cmd, target="", payload=b"", flags=0):
        """命令を一つ送り，応答（Reply）を返す．status が OK でなくても例外にしない．
        命令の番号と本体の形は docs/design/v3.1-phase1.md §2.4．"""
        with self:
            name = target.encode("utf-8")
            frame = struct.pack("<IIQ", cmd, flags, len(name)) + name
            try:
                self.sock.sendall(b"".join((struct.pack("<Q", len(frame) + len(payload)), frame, payload)))
                (n,) = struct.unpack("<Q", self._recv(8))
                buf = self._recv(n)
                try:
                    echo, status, rflags, _, cmdSeq, latest = struct.unpack_from("<IIIIQQ", buf, 0)
                    records, pos = _readRecords(buf, 32)
                    (bodyLen,) = struct.unpack_from("<Q", buf, pos)
                except struct.error as e:
                    raise ConnectionError("Malformed response: too short.") from e
                if echo != cmd or bodyLen != len(buf) - pos - 8:
                    raise ConnectionError(f"Malformed response: command 0x{echo:02X} (sent 0x{cmd:02X}), "
                                          f"body length {bodyLen} (received {len(buf) - pos - 8}).")
            except BaseException:
                # 応答の途中で止まった接続や，区切りの合わない接続は使わない
                self._close()
                self.enterCount = 0
                raise
            return Reply(status, records, buf[pos + 8:], cmdSeq, latest, rflags)


def _complexToInt(signals, dtype, itype, fullscale):
    # 最も近い整数（0.5は偶数へ）に丸め，型の範囲に飽和させる．NaNとinfは整数にできないので断る
    if not np.isfinite(signals).all():
        raise ValueError("Cannot convert NaN or inf to an integer sample type.")
    info = np.iinfo(itype)
    dst = np.zeros(signals.shape, dtype=dtype)
    with np.errstate(over='ignore'):   # 極端に大きい有限値は掛け算であふれてinfになるが，clipで飽和する
        dst['real'] = np.clip(np.rint(np.real(signals) * fullscale), info.min, info.max).astype(itype)
        dst['imag'] = np.clip(np.rint(np.imag(signals) * fullscale), info.min, info.max).astype(itype)
    return dst


def typeConvert(signals, dtype_in, dtype_out):
    if dtype_in == dtype_out:
        return signals

    if dtype_in == np.complex64 and dtype_out == np.complex128:
        return signals.astype(np.complex128)
    elif dtype_in == np.complex128 and dtype_out == np.complex64:
        return signals.astype(np.complex64)
    elif dtype_in == complex_int8:
        signals = signals['real'] / 127.0 + 1j * signals['imag'] / 127.0
        signals = signals.astype(np.complex128)
        return typeConvert(signals, np.complex128, dtype_out)
    elif dtype_in == complex_int16:
        signals = signals['real'] / 32767.0 + 1j * signals['imag'] / 32767.0
        signals = signals.astype(np.complex128)
        return typeConvert(signals, np.complex128, dtype_out)
    elif dtype_out == complex_int8:
        return _complexToInt(signals, complex_int8, np.int8, 127)
    elif dtype_out == complex_int16:
        return _complexToInt(signals, complex_int16, np.int16, 32767)
    else:
        raise ValueError(f"Unsupported type conversion from {dtype_in} to {dtype_out}.")


class SimpleMockClient:
    def __init__(self, nTXUSRP, nRXUSRP, impRespMatrix=np.array([[[1]]]), SIGMA2=0, delay=0):
        self.nTXUSRP = nTXUSRP
        self.nRXUSRP = nRXUSRP
        self.sampleIndex = 0
        self.alignSize = 4096
        self.txsignals = np.zeros((nTXUSRP, 4096), dtype=np.complex64)
        self.impRespMatrix = impRespMatrix
        self.rxsignals = np.zeros((nRXUSRP, 4096), dtype=np.complex64)
        self.SIGMA2 = SIGMA2
        self.delay = delay
    
    def __enter__(self):
        self.sampleIndex = 0
        self.alignSize = 4096
        return self

    def __exit__(self, *args):
        pass
    
    def connect(self):
        pass

    def makeRxSignals(self):
        self.rxsignals = np.zeros((self.nRXUSRP, len(self.txsignals[0])), dtype=np.complex64)
        N = len(self.txsignals[0])
        for i in range(self.nTXUSRP):
            for j in range(self.nRXUSRP):
                txFreq = np.fft.fft(self.txsignals[i])
                irFreq = np.fft.fft(np.hstack((np.zeros(self.delay), self.impRespMatrix[i, j], np.zeros(N)))[:N])
                rxFreq = txFreq * irFreq
                self.rxsignals[j,:] = self.rxsignals[j,:] + np.fft.ifft(rxFreq)
    
    def transmit(self, signals):
        self.txsignals = signals
        self.makeRxSignals()

    def receive(self, nsamples, **kwargs):
        if ('onlyRequest' not in kwargs) or (not kwargs['onlyRequest']):
            return self.receiveImpl(nsamples)
        else:
            return None
    
    def receiveImpl(self, nsamples):
        dst = np.zeros((self.nRXUSRP, nsamples), dtype=np.complex128)

        # 次のアライメント（受信バッファの先頭）を計算する
        self.sampleIndex += self.alignSize - (self.sampleIndex % self.alignSize)

        N = len(self.rxsignals[0])
        D = self.sampleIndex % N
        for i in range(self.nRXUSRP):
            dst[i,:] = np.tile(self.rxsignals[i], (D + nsamples)//N + 1)[D : D+nsamples]
            dst[i,:] += np.random.normal(0, np.sqrt(self.SIGMA2/2), size=nsamples) + np.random.normal(0, np.sqrt(self.SIGMA2/2), size=nsamples)*1j

        self.sampleIndex += nsamples
        return dst

    def shutdown(self):
        pass
    
    def changeRxAlignSize(self, newAlign):
        self.alignSize = newAlign

    def sync(self):
        self.sampleIndex = 0
