"""ezsdr.typeConvert の自己試験．サーバもハードウェアも要らない．

    python3 client/test_typeconvert.py
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import ezsdr
from ezsdr import typeConvert, complex_int8, complex_int16

c64, c128 = np.complex64, np.complex128


def ints(dt, re, im=None):
    a = np.zeros(len(re), dtype=dt)
    a['real'] = re
    a['imag'] = re if im is None else im
    return a


def check(out, re, im=None):
    im = re if im is None else im
    assert list(out['real']) == list(re), (list(out['real']), list(re))
    assert list(out['imag']) == list(im), (list(out['imag']), list(im))


# 飽和（実部と虚部に同じ値）
for c in (c64, c128):
    x = np.array([1.5 + 1.5j, -1.2 - 1.2j], dtype=c)
    check(typeConvert(x, c, complex_int8), [127, -128])
    check(typeConvert(x, c, complex_int16), [32767, -32768])

# 丸め
x = np.array([0.5, -0.5, 0.9999, 1.0, -1.0]) * (1 + 1j)
x = x.astype(c128)
check(typeConvert(x, c128, complex_int8), [64, -64, 127, 127, -127])
check(typeConvert(x, c128, complex_int16), [16384, -16384, 32764, 32767, -32767])
x = (np.array([2.5 / 127, 3.5 / 127]) * (1 + 1j)).astype(c128)
check(typeConvert(x, c128, complex_int8), [2, 4])

# NaN と inf
for c in (c64, c128):
    for bad in (np.nan, np.inf, -np.inf):
        for v in (complex(bad, 0), complex(0, bad)):
            for t in (complex_int8, complex_int16):
                try:
                    typeConvert(np.array([0.1, v], dtype=c), c, t)
                except ValueError:
                    pass
                else:
                    raise AssertionError((c, v, t))

# 極端に大きい有限値：警告なしで飽和する
import warnings
with warnings.catch_warnings():
    warnings.simplefilter("error")
    big = np.array([1e38 + 1e38j, -1e38 - 1e38j], dtype=c64)
    check(typeConvert(big, c64, complex_int8), [127, -128])
    check(typeConvert(big, c64, complex_int16), [32767, -32768])

# int8 <-> int16
check(typeConvert(ints(complex_int16, [20000, 32767, -32768, 100, 258]), complex_int16, complex_int8),
      [78, 127, -127, 0, 1])
check(typeConvert(ints(complex_int8, [127, -128, 1, 64]), complex_int8, complex_int16),
      [32767, -32768, 258, 16513])

# 往復
a8 = ints(complex_int8, np.arange(-128, 128))
a16 = ints(complex_int16, np.arange(-32768, 32768))
for c in (c64, c128):
    for a, t in ((a8, complex_int8), (a16, complex_int16)):
        assert (typeConvert(typeConvert(a, t, c), c, t) == a).all(), (c, t)
back = typeConvert(typeConvert(a8, complex_int8, complex_int16), complex_int16, complex_int8)
exp = np.arange(-128, 128)
exp[0] = -127
check(back, exp)

# 変えない挙動
x = np.zeros(3, dtype=c64)
assert typeConvert(x, c64, c64) is x
assert typeConvert(a8, complex_int8, complex_int8) is a8
assert typeConvert(x, c64, c128).dtype == c128
assert typeConvert(x.astype(c128), c128, c64).dtype == c64
v = typeConvert(ints(complex_int8, [127, -128]), complex_int8, c128)
assert v[0] == 1.0 + 1.0j and v[1] == complex(-128 / 127, -128 / 127)
two = np.full((2, 5), 0.5, dtype=c64)
o = typeConvert(two, c64, complex_int16)
assert o.shape == (2, 5) and o.dtype == complex_int16
try:
    typeConvert(x, c64, np.float32)
except ValueError:
    pass
else:
    raise AssertionError("unsupported pair")

print("ok")
