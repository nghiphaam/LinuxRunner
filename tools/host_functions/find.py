#!/usr/bin/env python3
"""Find guest functions that asbestos/host_functions.c can stand in for.

usage: find.py HARNESS [--write] ROOTFS_OR_FILE...

HARNESS is harness.c of this directory, built for ARM64 (run through
QEMU_AARCH64 when that is set). For every function of OpenSSH, libcrypto, libc
and the dynamic loader in a root filesystem, the program calls it under Unicorn
with prepared arguments. It counts as found only if it leaves exactly what the
engine's version leaves, everywhere in memory; its name plays no part. --write
adds what was found to asbestos/host_functions_table.h.

A distribution's update usually rebuilds a library with the same compiler, and
the functions are then the same: distances to other code do not count
(signature.py). After a new release of a distribution, run this once on it.

Needs: pip install unicorn pyelftools numpy
"""
import collections
import glob
import os
import random
import re
import struct
import subprocess
import sys

from guest_elf import HEAP, Fail, Image
from signature import signature

P = 2**255 - 19
SIZE = 65536
TABLE = os.path.join(os.path.dirname(os.path.abspath(__file__)), '../../asbestos/host_functions_table.h')
FILES = ('usr/bin/ssh', 'usr/bin/ssh-keygen', 'usr/sbin/sshd', 'usr/lib*/*/sshd-*', 'usr/lib*/openssh/sshd-*',
         'usr/lib*/libcrypto.so.*', 'usr/lib/*/libcrypto.so.*', 'usr/lib*/libc.so.6', 'usr/lib/*/libc.so.6',
         'usr/lib*/ld-linux-aarch64.so.1', 'usr/lib/*/ld-linux-aarch64.so.1', 'lib/ld-musl-aarch64.so.1')
CRYPTO = ('x25519 fe25519_mul fe25519_square fe25519_add fe25519_sub fe25519_carry ge25519_dbl_p1p1 ge25519_add_p1p1 '
          'ge25519_pack ge25519_scalarmult_base poly1305_auth keccak').split()
LIBCRYPTO = 'chacha20_ctr32 chacha20_cipher chacha20_cipher2 keccak'.split()
SLOW = {'x25519': 600, 'ge25519_scalarmult_base': 900, 'ge25519_pack': 300}


class Case:
    """Registers and memory for one call, and where its results go."""
    def __init__(self, name, i, r):
        self.name, self.mem, self.regs, self.out, self.limit = name, bytearray(r.randbytes(SIZE)), [0] * 9, [], 1023
        a, b, c, d = (0x400 + 0x1800 * k + 4 * r.randrange(64) for k in range(4))

        def limbs(v):
            return struct.pack('<32I', *v.to_bytes(32, 'little'))

        def element():   # as the guest has them: bytes, now and then not carried through; top byte below 255
            if i % 4 == 3:
                return struct.pack('<32I', *[r.randrange(300) for _ in range(31)], r.randrange(200))
            return limbs(r.choice([r.randrange(P), r.randrange(P), 0, 1, P - 1, P, 19]) if i else r.randrange(P))
        count = {'ge25519_dbl_p1p1': 4, 'ge25519_add_p1p1': 4}.get(name, 1)
        args = [a, b, c]
        if name == 'fe25519_carry':
            self._put(a, struct.pack('<32I', *[r.choice((r.randrange(256, 300), r.randrange(20000))) for _ in range(32)]))
            args, self.out, self.limit = [a], [(a, 'fe')], 300
        elif name.startswith('fe25519') or count > 1:
            for at in b, c:
                self._put(at, b''.join(element() for _ in range(count)))
            self.out = [(a + 128 * k, 'fe') for k in range(count)]
        elif name == 'ge25519_pack':
            self._put(b, b''.join(limbs(r.randrange(P)) for _ in range(4)))
            self.out = [(a, 32)]
        elif name == 'ge25519_scalarmult_base':
            self._put(b, limbs(r.randrange(2**252) if i else 5))
            self.out = [(a, 'ge')]
        elif name == 'x25519':
            self.out = [(a, 32)]
        elif name == 'poly1305_auth':
            args = [a, b, [63, 0, 16, 1, 1027, 200, 4096][i % 7], c]
            if i % 7 == 6:
                self._put(b, b'\xff' * 4096)
            self.out = [(a, 16)]
        elif name == 'chacha20_ctr32':
            args = [a, b if i % 2 else a, [64, 1, 300, 1024, 1027, 3000, 512, 255][i % 8], c, d]
            self._put(d, struct.pack('<I', r.getrandbits(31)))
        elif name.startswith('chacha20_cipher'):
            args = [c, a, b, [5, 64, 700, 1, 1500, 4000, 63][i % 7]]
            self._put(c, bytes(400))
            self._put(c + 192, r.randbytes(32) + struct.pack('<I', r.getrandbits(31)) + r.randbytes(76)
                      + struct.pack('<I', [0, 64, 13, 63, 0, 40, 2][i % 7]))
        elif name == 'keccak':
            args = [a]
        else:
            raise KeyError(name)
        for k, v in enumerate(args):
            self.regs[k] = v + HEAP if v in (a, b, c, d) else v

    def _put(self, at, data):
        self.mem[at:at + len(data)] = data

    def result(self, memory):
        """Everything in memory, with field elements reduced and points made affine. None: not in range."""
        memory, values = bytearray(memory), []

        def element(at):
            return sum(x << 8 * i for i, x in enumerate(struct.unpack_from('<32I', memory, at))) % P
        for at, kind in self.out:
            if kind == 'fe':
                if max(struct.unpack_from('<32I', memory, at)) > self.limit:
                    return None
                values.append(element(at))
                memory[at:at + 128] = bytes(128)
            elif kind == 'ge':
                x, y, z, t = (element(at + 128 * k) for k in range(4))
                if not z or (x * y - t * z) % P:
                    return None
                values += [x * pow(z, P - 2, P) % P, y * pow(z, P - 2, P) % P]
                memory[at:at + 512] = bytes(512)
        return values, bytes(memory)


def prepare(harness, names, count=4, seed=7):
    """{name: [cases]}, each with the result the engine's version gives."""
    prepared = {}
    for name in names:
        r = random.Random(seed)
        cases = [Case(name, i, r) for i in range(count)]
        output = subprocess.run(harness, stdout=subprocess.PIPE, check=True, input=b''.join(
            name.encode().ljust(32, b'\0') + struct.pack('<9Q', *c.regs) + c.mem for c in cases)).stdout
        for i, c in enumerate(cases):
            done = output[i * (73 + SIZE):(i + 1) * (73 + SIZE)]
            if not done or not done[0]:
                sys.exit(f'{name}: the engine\'s version declined case {i}')
            c.want = c.result(done[73:])
        prepared[name] = cases
    return prepared


def same(image, at, cases, ms):
    for c in cases:
        image.uc.mem_write(HEAP, bytes(c.mem))
        try:
            image.call(at, c.regs, ms)
        except Fail:
            return False
        if c.result(image.uc.mem_read(HEAP, SIZE)) != c.want:
            return False
    return True


SMALL, BIG = [0, 1, 8, 17, 33, 64, 90], [129, 200, 500, 1000, 5000]
TO, FROM = HEAP + 0x4003, HEAP + 0x1001


def long_paths(image, at, size):
    """Copying and filling a few bytes is quickest in the guest's own code. The place its function goes
    to for more than about a hundred, with the arguments still in x0 to x2, is where the engine steps in."""
    memory = random.Random(5).randbytes(SIZE)
    for kind, starts in ('memmove', [[TO, FROM]]), ('memset', [[TO, 0x1AB], [TO, 0]]):
        def right(n):
            image.uc.mem_write(HEAP, memory)
            data = memory[0x1001:0x1001 + n] if kind == 'memmove' else b'\xab' * n
            try:
                ok = image.call(at, starts[0] + [n]) == TO
            except Fail:
                return False
            return ok and bytes(image.uc.mem_read(HEAP, SIZE)) == memory[:0x4003] + data + memory[0x4003 + n:]
        if not all(right(n) for n in (0, 64, 129, 700, 5000)):
            image.reset()
            continue
        near = [[TO, TO - 50], [TO, TO + 50]] if kind == 'memmove' else []
        few = {b for s in starts + near for n in SMALL for b in image.blocks(at, s + [n])}
        found = []
        for s in starts + near:
            for n in BIG:
                path = image.blocks(at, s + [n])
                if set(found) & set(path):
                    continue
                for b in path:
                    if b in few or not at <= b < at + size:
                        continue
                    states = [(t, m, image.arguments_at(at, b, t + [m])) for t in starts for m in BIG
                              if b in image.blocks(at, t + [m])]
                    if states and all(x and x[0] == t[0] and x[2] == m and not (x[1] ^ t[1]) & (255 if kind == 'memset' else -1)
                                      for t, m, x in states):
                        found.append(b)
                        break
        image.reset()
        return [(kind, b, at + size - b) for b in found]
    return []


# The loader's symbol lookup walks its own structures. What it reads of them, at these offsets in this
# order, has to be what the engine's version expects (struct link_map in host_functions.c).
LINK_MAP = [828, 112, 870, 104, 840, 832, 836, 40, 868, 870, 870, None, 48, None, 856, 848]


def loader_lookup(image, functions):
    sizes = dict(functions)

    def offsets(at):
        for w in image.words(at, min(sizes[at], 140 * 4)):
            if w & 0x3B400000 == 0x39400000 and w >> 5 & 31 != 31:   # load, unsigned offset
                offset = (w >> 10 & 0xFFF) << (w >> 30)
                if offset >= 40:
                    yield offset
    for at, size in functions:
        words = image.words(at, size)
        if not 1500 < size < 4000 or not any(w & 0xFFFFFFE0 == 0x5282A0A0 for w in words):   # mov w, #5381
            continue
        calls = collections.Counter(at + 4 * i + 4 * ((w & 0x3FFFFFF) - ((w >> 25 & 1) << 26))
                                    for i, w in enumerate(words) if w & 0xFC000000 == 0x94000000)
        for callee, _ in calls.most_common():
            if 2000 < sizes.get(callee, 0) < 4000:
                read = list(offsets(callee))
                if len(read) >= len(LINK_MAP) and all(b in (None, a) for a, b in zip(read, LINK_MAP)):
                    return [('dl_lookup_symbol', at, size)]
                print('   symbol lookup with another layout:', hex(at), read)
    return []


def scan(path, harness, prepared):
    image, found = Image(path), []
    functions = image.functions()
    name = os.path.basename(path)
    if name.startswith('ld-linux'):
        return image, loader_lookup(image, functions)
    libc = name.startswith(('libc.so', 'ld-musl'))
    for at, size in functions:
        if libc:
            if 100 <= size <= 1200:
                found += long_paths(image, at, size)
            continue
        for kind in LIBCRYPTO if 'crypto' in name else CRYPTO:
            if 60 <= size <= 16384:
                if kind not in prepared:
                    prepared.update(prepare(harness, [kind]))
                ok = same(image, at, prepared[kind], SLOW.get(kind, 40))
                image.reset()
                if ok:
                    found.append((kind, at, size))
                    break
    return image, found


def main():
    args = [a for a in sys.argv[1:] if a != '--write']
    if len(args) < 2:
        sys.exit(__doc__)
    harness = ([os.environ['QEMU_AARCH64']] if 'QEMU_AARCH64' in os.environ else []) + [os.path.abspath(args[0])]
    files = {}
    for place in args[1:]:
        for f in [place] if os.path.isfile(place) else sorted(f for p in FILES for f in glob.glob(os.path.join(place, p))):
            with open(f, 'rb') as opened:
                if opened.read(4) == b'\x7fELF':
                    files.setdefault(os.path.realpath(f), f)
    with open(TABLE) as f:
        header, *lines = f.read().splitlines()
    table = {re.sub(r', \w+\)$', '', line): line for line in lines}
    before, prepared = len(table), {}
    for f in files:
        image, found = scan(f, harness, prepared)
        print(f)
        for kind, at, size in found:
            start, two, words, digest = signature(image.words(at, size))
            line = 'F(0x%08x, 0x%03x, %d, 0x%016x, %s)' % (start, two, words, digest, kind)
            known = table.setdefault(re.sub(r', \w+\)$', '', line), line)
            print('   %-24s %#9x %5d %s' % (kind, at, size, '' if known == line else 'BUT IN THE TABLE AS ' + known))
    print(len(table) - before, 'new')
    if '--write' in sys.argv:
        with open(TABLE, 'w') as f:
            f.write('\n'.join([header] + sorted(table.values())) + '\n')


if __name__ == '__main__':
    main()
