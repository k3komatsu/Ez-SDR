import socket
import numpy as np
import scipy
from collections import namedtuple
import sigdatafmt
import matplotlib.pyplot as plt
import multiprocessing as mp
import time
import struct
import warnings
import contextlib


complex_int8 = np.dtype([('real', np.int8), ('imag', np.int8)])
complex_int16 = np.dtype([('real', np.int16), ('imag', np.int16)])


_ERR_TYPES = {1: "COMMAND_REJECTED", 2: "DEVICE_EXCEPTION", 3: "TX_SIGNAL_REJECTED", 4: "TX_SEND_FAILED",
              5: "TX_UNDERFLOW", 6: "TX_SEQ_ERROR", 7: "TX_TIME_ERROR", 8: "RX_OVERFLOW", 9: "RX_LATE_COMMAND",
              10: "RX_ERROR", 11: "CAPTURE_FAILED", 12: "DEVICE_ERROR"}

# type は ErrType の名前．未知の値のときは番号（int）のまま
ErrorRecord = namedtuple("ErrorRecord", "seq firstTimeUs lastTimeUs type count source message")


class EzSDRError(RuntimeError):
    def __init__(self, message, records=()):
        super().__init__(message)
        self.records = list(records)


class EzSDRWarning(UserWarning):
    pass


warnings.simplefilter("always", EzSDRWarning)


def _isMulti(target):
    return target.startswith(("@", "/"))


def _formatRecord(r):
    return f"[{r.source}] {r.type} (x{r.count}): {r.message}"


class EzSDRClient:
    def __init__(self, ipaddr, port, errors="warn"):
        if errors not in ("warn", "raise", "ignore"):
            raise ValueError(f'errors must be "warn", "raise" or "ignore", got {errors!r}')
        self.sock = None
        self.ipaddr = ipaddr
        self.port = port
        self.enterCount = 0
        self.ifaceVersion = "3.0.11"
        self.errors = errors
        self.lastErrorFlags = 0
        self._supports = False
        self._serverIsOld = False   # 古いサーバと分かったら True．以後は最初から "3.0.11" で接続する
        self._cursor = None         # 次の問い合わせの since．最初の接続で読み飛ばした位置
        self._warned = set()
        self._depth = 0
        self._ctrls = []            # 実行中のコマンドが触ったコントローラ名（順に，重複なし）
        self._unread = False        # 複数宛先の応答の読み残しがある接続では，自動の確認をしない

    @property
    def supportsErrors(self):
        return self._supports

    def _open(self, version):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.__enter__()
        self.sock.connect((self.ipaddr, self.port))
        sigdatafmt.writeStringToSock(self.sock, version)

    def __enter__(self):
        self.enterCount += 1
        if self.enterCount > 1:
            return self

        try:
            if self.sock is None:
                self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)

            if self.ipaddr is not None:
                if self.errors == "ignore" or self._serverIsOld:
                    self.sock.__enter__()
                    self.sock.connect((self.ipaddr, self.port))
                    sigdatafmt.writeStringToSock(self.sock, self.ifaceVersion)
                else:
                    self.sock.__enter__()
                    self.sock.connect((self.ipaddr, self.port))
                    sigdatafmt.writeStringToSock(self.sock, self.ifaceVersion + "+err1")
                    try:
                        ack = self.sock.recv(1)
                    except ConnectionError:
                        ack = b''
                    if ack == b'S':
                        self._supports = True
                    elif ack == b'':
                        # 古いサーバは版数の不一致で接続を切る．つなぎ直して以後は新しい命令を使わない
                        self._supports = False
                        self.sock.close()
                        self._open(self.ifaceVersion)
                        self._serverIsOld = True    # つなぎ直しが成功してから記録する
                    else:
                        raise ConnectionError(f"Unexpected handshake response: {ack!r}")

                self._unread = False
                if self._supports and self._cursor is None:
                    # 最初の接続では，それ以前の記録を読み飛ばす（サーバが since を最新の通し番号に切り詰める）
                    self._cursor = self._query(2**64 - 1, 0, "")[0]
        except Exception as e:
            self.enterCount = 0
            if self.sock is not None:
                self.sock.close()
                self.sock = None
            raise e

        return self

    def __exit__(self, *args):
        if self.enterCount == 0:
            return
        
        self.enterCount -= 1
        if self.enterCount == 0:
            try:
                self.sock.shutdown(socket.SHUT_RDWR)
            except OSError:     # 相手が切った後（ENOTCONN など）．本体の例外を隠さない
                pass
            self.sock.close()
            self.sock.__exit__(*args)
            self.sock = None

    # def connect(self):
    #     if self.ipaddr is not None:
    #         self.sock.connect((self.ipaddr, self.port))

    @contextlib.contextmanager
    def _cmd(self, ctrl="", multi=False):
        """コマンドの区切り．一番外側が応答を読み終えたあとに，一度だけ checkErrors する．
        ctrl はデバイススレッドで実行されるコマンドのコントローラ名（そのスレッドを待つ）．
        multi は，応答を読むコマンドを複数宛先（@allctrls，@alldevs，正規表現）へ送ること．
        応答が宛先の数だけ返り，読むのは一つなので，この接続ではそれ以後の自動の確認をしない．"""
        with self:
            self._depth += 1
            # 待つのは，一つのコントローラ名宛ての命令だけ（@allctrls や正規表現の宛先は待たない）
            if ctrl and not _isMulti(ctrl) and ctrl not in self._ctrls:
                self._ctrls.append(ctrl)
            if multi:
                self._unread = True
            ok = False
            try:
                yield
                ok = True
            finally:
                self._depth -= 1
                if self._depth == 0:
                    ctrls, self._ctrls = self._ctrls, []
                    if ok and not self._unread and self._supports and self.errors != "ignore":
                        self._checkMany([(c, 10000 if c else 0) for c in ctrls or [""]])

    def _query(self, since, waitMs, ctrl):
        """問い合わせを送り，(latest, flags, [ErrorRecord]) を返す．"""
        name = ctrl.encode("utf-8")
        msg = sigdatafmt.valueToBytes(0b00000101, np.uint8)
        msg += sigdatafmt.valueToBytes(since, np.uint64)
        msg += sigdatafmt.valueToBytes(waitMs, np.uint32)
        msg += sigdatafmt.valueToBytes(len(name), np.uint64) + name
        sigdatafmt.writeStringToSock(self.sock, "@server")
        sigdatafmt.writeIntToSock(self.sock, len(msg), np.uint64)
        self.sock.sendall(msg)

        bodyLen = sigdatafmt.readInt64FromSock(self.sock)
        body = bytes(sigdatafmt.recvExact(self.sock, bodyLen))
        latest, flags, n = struct.unpack_from("<QII", body, 0)
        pos = 16
        records = []
        for _ in range(n):
            seq, t0, t1, typ, count, slen = struct.unpack_from("<QQQIIH", body, pos)
            pos += 34
            source = body[pos:pos + slen].decode("utf-8", errors="replace")
            pos += slen
            (mlen,) = struct.unpack_from("<H", body, pos)
            pos += 2
            message = body[pos:pos + mlen].decode("utf-8", errors="replace")
            pos += mlen
            records.append(ErrorRecord(seq, t0, t1, _ERR_TYPES.get(typ, typ), count, source, message))
        self.lastErrorFlags = flags
        return latest, flags, records

    def _fetch(self, since, waitMs, ctrl):
        if self.errors == "ignore" or self._serverIsOld:
            return []
        with self:
            if not self._supports:
                return []
            sent = self._cursor if since is None else since
            latest, flags, records = self._query(sent, waitMs, ctrl)
            if since is None:
                if latest < sent:
                    # サーバが再起動して通し番号が巻き戻った．待たずに since=0 で一度だけ読み直し，最初の印を残す
                    latest, flags2, records = self._query(0, 0, "")
                    self.lastErrorFlags = flags | flags2    # 待った問い合わせの bit0/bit2 と，読み直しの bit1
                self._cursor = latest
            return records

    def fetchErrors(self, since=None):
        """サーバの記録簿の記録（ErrorRecord のリスト）を返す．警告も例外も出さない．
        since を省くと，前回の続きから読み，位置を進める．"""
        return self._fetch(since, 0, "")

    def checkErrors(self, ctrl="", waitMs=0):
        """fetchErrors して，errors の設定に従って警告か EzSDRError にする．"""
        return self._checkMany([(ctrl, waitMs)])

    def _checkMany(self, targets):
        """(コントローラ名, 待つ上限) を順にすべて問い合わせてから，印を警告し，記録を警告または一度の例外にする．"""
        if self.errors == "ignore":
            return []
        records = []
        flagList = []
        for ctrl, waitMs in targets:
            records += self._fetch(None, waitMs, ctrl)
            flagList.append((ctrl, self.lastErrorFlags if self._supports else 0))
        for ctrl, flags in flagList:
            if flags & 1:
                warnings.warn(EzSDRWarning(f"Waiting for controller {ctrl!r} hit its limit; errors from it may be missing."), stacklevel=4)
            if flags & 4:
                warnings.warn(EzSDRWarning(f"Controller {ctrl!r} was not found on the server; its errors were not waited for."), stacklevel=4)
            if flags & 2:
                warnings.warn(EzSDRWarning("Some error records were lost (the server's ring buffer overflowed)."), stacklevel=4)
        if self.errors == "raise":
            if records:
                raise EzSDRError("; ".join(_formatRecord(r) for r in records), records)
        else:
            for r in records:
                key = (r.source, r.type, r.message)
                if key in self._warned:
                    continue
                self._warned.add(key)
                warnings.warn(EzSDRWarning(_formatRecord(r)), stacklevel=4)
        return records

    def sendMsg(self, target, msg):
        with self:      # 送るだけ．応答は呼び出し側が読むので，ここでは確認しない
            sigdatafmt.writeStringToSock(self.sock, target)
            sigdatafmt.writeIntToSock(self.sock, len(msg), np.uint64)
            self.sock.sendall(msg)

    def resumeController(self, target):
        with self._cmd():
            msg = sigdatafmt.valueToBytes(0b00000001, np.uint8)
            msg += sigdatafmt.valueToBytes(len(target), np.uint64)
            msg += target.encode(encoding="utf-8")
            self.sendMsg("@server", msg)

    def stopController(self, target):
        with self._cmd():
            msg = sigdatafmt.valueToBytes(0b00000010, np.uint8)
            msg += sigdatafmt.valueToBytes(len(target), np.uint64)
            msg += target.encode(encoding="utf-8")
            self.sendMsg("@server", msg)

    def resumeAllController(self):
        with self._cmd():
            msg = sigdatafmt.valueToBytes(0b00000011, np.uint8)
            self.sendMsg("@server", msg)

    def stopAllController(self):
        with self._cmd():
            msg = sigdatafmt.valueToBytes(0b00000100, np.uint8)
            self.sendMsg("@server", msg)

    def setParamToDevice(self, target, key, value):
        with self._cmd():
            msg = sigdatafmt.valueToBytes(0b00000000, np.uint8)
            msg += sigdatafmt.valueToBytes(len(key), np.uint64)
            msg += key.encode(encoding="utf-8")
            msg += sigdatafmt.valueToBytes(len(value), np.uint64)
            msg += value.encode(encoding="utf-8")
            return self.sendMsg(target, msg)

    def setParamToAllDevice(self, key, value):
        with self._cmd():
            self.setParamToDevice("@alldevs", key, value)

    def getParamFromDevice(self, target, key):
        with self._cmd(multi=_isMulti(target)):
            msg = sigdatafmt.valueToBytes(0b00000001, np.uint8)
            msg += sigdatafmt.valueToBytes(len(key), np.uint64)
            msg += key.encode(encoding="utf-8")
            self.sendMsg(target, msg)

            # Read the response
            ret = sigdatafmt.readInt64FromSock(self.sock)
            if ret == 0:
                return None
            else:
                return sigdatafmt.readStringFromSock(self.sock, ret)


def onTime(t):
    nsec = int(t * 1000000000)
    tag = 0x16C002AF
    msg = sigdatafmt.valueToBytes(nsec, np.uint64)
    return sigdatafmt.valueToBytes(len(msg), np.uint64) + sigdatafmt.valueToBytes(tag, np.uint32) + msg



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
    



class CyclicTransmitter:
    def __init__(self, client, target, dtype_wire=np.complex64, dtype_cpu=np.complex64):
        self.client = client
        self.target = target

        if dtype_wire is None:
            dtype_wire = self.fetch_dtype_from_server()

        self.dtype_wire = dtype_wire
        self.dtype_cpu = dtype_cpu

    def sendMsgWQ(self, msg, qs):
        with self.client:
            self.client.sendMsg(self.target, sigdatafmt.valueToBytes(len(qs), np.uint64) + qs + msg)

    def setTransmitSignal(self, signals, qs=b''):
        signals = np.array(signals, dtype=self.dtype_cpu)
        signals = typeConvert(signals, self.dtype_cpu, self.dtype_wire)

        with self.client._cmd(self.target):
            msg = sigdatafmt.valueToBytes(0b00010000, np.uint8)
            for i in range(len(signals)):
                msg += sigdatafmt.valueToBytes(len(signals[i]), np.uint64)
                msg += sigdatafmt.arrayToBytes(signals[i], self.dtype_wire)
            
            self.sendMsgWQ(msg, qs)
    
    def startTransmitLoop(self, qs=b''):
        with self.client._cmd(self.target):
            msg = sigdatafmt.valueToBytes(0b00010001, np.uint8)
            self.sendMsgWQ(msg, qs)

    def stopTransmitLoop(self, qs=b''):
        with self.client._cmd(self.target):
            msg = sigdatafmt.valueToBytes(0b00010010, np.uint8)
            self.sendMsgWQ(msg, qs)
    
    def transmit(self, signals, qs1=b'', qs2=b''):
        with self.client._cmd(self.target):
            self.stopTransmitLoop()
            self.setTransmitSignal(signals, qs1)
            self.startTransmitLoop(qs2)

    def fetch_dtype_from_server(self):
        with self.client._cmd(multi=_isMulti(self.target)):
            msg = sigdatafmt.valueToBytes(0b00010110, np.uint8)
            self.sendMsgWQ(msg, b'')
            
            dtype_str_len = sigdatafmt.readInt64FromSock(self.client.sock)
            dtype_str = sigdatafmt.readStringFromSock(self.client.sock, dtype_str_len)
            if dtype_str == "ComplexFloat64":
                return np.complex128
            elif dtype_str == "ComplexFloat32":
                return np.complex64
            elif dtype_str == "ComplexInt16":
                return complex_int16
            elif dtype_str == "ComplexInt8":
                return complex_int8
            else:
                raise ValueError(f"Unsupported dtype string from server: {dtype_str}")




class CyclicReceiver:
    def __init__(self, client, target, dtype_wire=np.complex64, dtype_cpu=np.complex64):
        self.client = client
        self.target = target

        if dtype_wire is None:
            dtype_wire = self.fetch_dtype_from_server()

        self.dtype_wire = dtype_wire
        self.dtype_cpu = dtype_cpu

    def sendMsgWQ(self, msg, qs):
        with self.client:
            self.client.sendMsg(self.target, sigdatafmt.valueToBytes(len(qs), np.uint64) + qs + msg)
    
    def startReceiveLoop(self, qs=b''):
        with self.client._cmd(self.target):
            msg = sigdatafmt.valueToBytes(0b00010001, np.uint8)
            self.sendMsgWQ(msg, qs)

    def stopReceiveLoop(self, qs=b''):
        with self.client._cmd(self.target):
            msg = sigdatafmt.valueToBytes(0b00010010, np.uint8)
            self.sendMsgWQ(msg, qs)

    def receive(self, size, qs=b''):
        with self.client._cmd(multi=_isMulti(self.target)):
            self.receiveRequestOnly(size, qs)
            return self.receiveResponseOnly()

    def receiveRequestOnly(self, size, qs=b''):
        with self.client._cmd(multi=_isMulti(self.target)):
            msg = sigdatafmt.valueToBytes(0b00010100, np.uint8)
            msg += sigdatafmt.valueToBytes(size, np.uint64)
            self.sendMsgWQ(msg, qs)
            ack = sigdatafmt.readIntFromSock(self.client.sock, np.uint8)
            if ack != 83:  # 'S' in ASCII
                text = f"Unexpected response: {ack}. Expected 'S' for .receiveRequestOnly()."
                if self.client.supportsErrors and self.client.errors != "ignore" and not self.client._unread:
                    recs = self.client.fetchErrors()
                    if recs:
                        text += " Server errors: " + "; ".join(_formatRecord(r) for r in recs)
                raise RuntimeError(text)

    def receiveResponseOnly(self):
        with self.client._cmd(multi=_isMulti(self.target)):
            msg = sigdatafmt.valueToBytes(0b00010101, np.uint8)
            msg += sigdatafmt.valueToBytes(1, np.uint64)  # 最大でも1つだけ結果を取得
            msg += sigdatafmt.valueToBytes(1, np.uint64)  # 最小は1にする（必ず1つは結果を得る）
            self.sendMsgWQ(msg, b'')
            nresp = sigdatafmt.readIntFromSock(self.client.sock, np.uint64) # 結果の数を取得
            if nresp != 1:     # assert は python -O で消え，続きを読みに行って待ち続ける
                text = f"Expected 1 response, got {nresp} at .receiveResponseOnly()."
                if self.client.supportsErrors and self.client.errors != "ignore" and not self.client._unread:
                    recs = self.client.fetchErrors()
                    if recs:
                        text += " Server errors: " + "; ".join(_formatRecord(r) for r in recs)
                raise RuntimeError(text)

            nbuf = sigdatafmt.readInt64FromSock(self.client.sock)
            ret = []
            for i in range(nbuf):
                nsamples = sigdatafmt.readInt64FromSock(self.client.sock)
                ret.append(sigdatafmt.readSignalFromSock(self.client.sock, nsamples, dtype=self.dtype_wire))
            
            ret = np.array(ret, dtype=self.dtype_wire)
            return typeConvert(ret, self.dtype_wire, self.dtype_cpu)


    def changeAlignSize(self, value):
        with self.client._cmd(self.target):
            msg = sigdatafmt.valueToBytes(0b0010011, np.uint8)
            msg += sigdatafmt.valueToBytes(value, np.uint64)
            self.sendMsgWQ(msg, b'')

    def fetch_dtype_from_server(self):
        with self.client._cmd(multi=_isMulti(self.target)):
            msg = sigdatafmt.valueToBytes(0b00010110, np.uint8)
            self.sendMsgWQ(msg, b'')
            
            dtype_str_len = sigdatafmt.readInt64FromSock(self.client.sock)
            dtype_str = sigdatafmt.readStringFromSock(self.client.sock, dtype_str_len)
            if dtype_str == "ComplexFloat64":
                return np.complex128
            elif dtype_str == "ComplexFloat32":
                return np.complex64
            elif dtype_str == "ComplexInt16":
                return complex_int16
            elif dtype_str == "ComplexInt8":
                return complex_int8
            else:
                raise ValueError(f"Unsupported dtype string from server: {dtype_str}")


def syncUSRPLoopTXRX(client, devs, txlist, rxlist, loopStartTime=0.2, sleepTime=1):
    # すべての停止・開始を送ってから，触ったコントローラごとに一度確認する．
    # 別のクライアントが混ざるときは接続を開いたままにできない（サーバの TCP スレッドは一つ）ので，今までどおり一つずつ
    same = all(e.client is client for e in list(txlist) + list(rxlist))
    with client._cmd() if same else contextlib.nullcontext():
        for e in txlist:
            e.stopTransmitLoop()
    
        for e in rxlist:
            e.stopReceiveLoop()

        time.sleep(sleepTime)
        for e in devs:
            client.setParamToDevice(e, "set_time_unknown_pps_to_zero", "[]")

        time.sleep(sleepTime)
        client.getParamFromDevice(devs[0], "wait_set_time_unknown_pps")

        for e in txlist:
            e.startTransmitLoop(onTime(loopStartTime))

        for e in rxlist:
            e.startReceiveLoop(onTime(loopStartTime))


class SimpleClient:
    def __init__(self, ipaddr, port, nTXUSRPs, nRXUSRPs):
        if type(nTXUSRPs) is int:
            nTXUSRPs = [nTXUSRPs]
        else:
            nTXUSRPs = nTXUSRPs

        if type(nRXUSRPs) is int:
            nRXUSRPs = [nRXUSRPs]
        else:
            nRXUSRPs = nRXUSRPs

        self.client = EzSDRClient(ipaddr, port)
        self.txs = []
        self.rxs = []

        for i in range(len(nTXUSRPs)):
            self.txs.append(CyclicTransmitter(self.client, f"TX{i}"))

        for i in range(len(nRXUSRPs)):
            self.rxs.append(CyclicReceiver(self.client, f"RX{i}"))

    def __enter__(self):
        self.client.__enter__()
        return self

    def __exit__(self, *args):
        self.client.__exit__(*args)

    # def connect(self):
    #     self.client.connet()

    def transmit(self, signals, **kwargs):
        with self.client:
            tidx = kwargs.get("tidx", 0)
            self.txs[tidx].transmit(signals)

    def receive(self, nsamples, **kwargs):
        with self.client._cmd():
            ridx = kwargs.get("ridx", 0)

            if ('onlyResponse' not in kwargs) or (not kwargs['onlyResponse']):
                self.rxs[ridx].receiveRequestOnly(nsamples)

            if ('onlyRequest' not in kwargs) or (not kwargs['onlyRequest']):
                return self.rxs[ridx].receiveResponseOnly()
            else:
                return None

    def changeRxAlignSize(self, newAlign, **kwargs):
        with self.client:
            ridx = kwargs.get("ridx", 0)
            self.rxs[ridx].changeAlignSize(newAlign)

    def sync(self):
        with self.client._cmd():
            for e in self.txs:
                e.stopTransmitLoop()
            
            for e in self.rxs:
                e.stopReceiveLoop()

            time.sleep(1)
            self.client.setParamToAllDevice("set_time_unknown_pps_to_zero", "[]")
            time.sleep(1)
            self.client.setParamToAllDevice("wait_set_time_unknown_pps", "[]")
            if self.client.supportsErrors:
                # setParamは応答が無い．サーバは同じ接続の命令を順に処理するので，この往復の応答が返れば全デバイスの待ちが終わっている
                self.client._query(2**64 - 1, 0, "")
            else:
                self.client.getParamFromDevice("USRP0", "wait_set_time_unknown_pps")

            for e in self.txs:
                e.startTransmitLoop(onTime(0.2))

            for e in self.rxs:
                e.startReceiveLoop(onTime(0.2))

        # time.sleep(1)


    # def rxPowerThr(self, p, m):
    #     ridx = kwargs.get("ridx", 0)
    #     self.sock.sendall(b'p')
    #     sigdatafmt.writeInt32ToSock(self.sock, ridx)
    #     sigdatafmt.writeFloat32ToSock(self.sock, p)
    #     sigdatafmt.writeFloat32ToSock(self.sock, m)

    # def clearCmdQueue(self):
    #     self.sock.sendall(b'q')

    # def stopTxStreaming(self, idx):
    #     self.sock.sendall(b'\x81')
    #     sigdatafmt.writeInt32ToSock(self.sock, idx)
    
    # def startTxStreaming(self, idx):
    #     self.sock.sendall(b'\x82')
    #     sigdatafmt.writeInt32ToSock(self.sock, idx)

    # def stopRxStreaming(self, idx):
    #     self.sock.sendall(b'\x83')
    #     sigdatafmt.writeInt32ToSock(self.sock, idx)
    
    # def startRxStreaming(self, idx):
    #     self.sock.sendall(b'\x84')
    #     sigdatafmt.writeInt32ToSock(self.sock, idx)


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

    def skipRx(self, delay):
        D = delay % N
        for i in range(self.nTXUSRP):
            self.signals[i] = np.roll(self.signals[i], -D)

    def sync(self):
        self.sampleIndex = 0



class SimpleClientWithTimeSeriesPlot(SimpleClient):
    def __init__(self, ipaddr, port, nTXUSRPs, nRXUSRPs):
        super().__init__(ipaddr, port, nTXUSRPs, nRXUSRPs)
        self.txprocesslist = []
        self.txsenderlist = []
        for i, n in enumerate(self.nTXUSRPs):
            prx, ptx = mp.Pipe(duplex=False)
            pplot = mp.Process(target=plotTimeSeries, args=[prx, f"TX{i}"])
            self.txprocesslist.append(pplot)
            self.txsenderlist.append(ptx)

        self.rxprocesslist = []
        self.rxsenderlist = []
        for i, n in enumerate(self.nRXUSRPs):
            prx, ptx = mp.Pipe(duplex=False)
            pplot = mp.Process(target=plotTimeSeries, args=[prx, f"RX{i}"])
            self.rxprocesslist.append(pplot)
            self.rxsenderlist.append(ptx)


    def __enter__(self):
        super().__enter__()
        for p in [*self.txprocesslist, *self.rxprocesslist]:
            p.start()

        return self
    

    def __exit__(self, *args):
        super().__exit__()
        for p in [*self.txsenderlist, *self.rxsenderlist]:
            p.send([])


    def transmit(self, signals, **kwargs):
        super().transmit(signals, **kwargs)
        tidx = kwargs.get("tidx", 0)
        self.txsenderlist[tidx].send(signals)


    def receive(self, nsamples, **kwargs):
        ridx = kwargs.get("ridx", 0)
        ret = super().receive(nsamples, **kwargs)
        if ret is not None:
            self.rxsenderlist[ridx].send(ret)
        
        return ret
    
    def receiveNBResponse(self, **kwargs):
        ridx = kwargs.get("ridx", 0)
        ret = super().receiveNBResponse(**kwargs)
        if ret[0]:
            self.rxsenderlist[ridx].send(ret[1])
        
        return ret

    def receiveNBResponseToFn(self, fn, bufferSize=0, **kwargs):
        ridx = kwargs.get("ridx", 0)
        rxdata = [np.array([]) for _ in range(self.nRXUSRPs[ridx])]

        def proxyfunc(i, j, data):
            rxdata = np.hstack(rxdata[i], data)
            fn(i, j, data)
        
        ret = super().receiveNBResponseToFn(proxyfunc, bufferSize, **kwargs)
        if ret:
            self.rxsenderlist[ridx].send(rxdata)

        return ret




def plotTimeSeries(p, name):
    plt.ion()
    plt.figure(num=name)
    while True:
        if p.poll():
            data = p.recv()

            # データ長が0なら終了する
            if len(data) == 0:
                break

            # データをプロットする
            plt.clf()
            for i in range(len(data)):
                plt.plot(np.arange(len(data[i])), np.real(data[i]), label=f"Re,{i}")
                plt.plot(np.arange(len(data[i])), np.imag(data[i]), label=f"Im,{i}")
            plt.legend()
            plt.draw()

        plt.pause(0.05)