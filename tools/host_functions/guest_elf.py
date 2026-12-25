"""Run single functions of an AArch64 ELF file under Unicorn."""
import bisect
import io
import struct

import numpy as np
from elftools.elf.elffile import ELFFile
from elftools.elf.relocation import RelocationSection
from unicorn import (UC_ARCH_ARM64, UC_HOOK_BLOCK, UC_HOOK_CODE, UC_MODE_ARM, Uc, UcError)
from unicorn.arm64_const import (UC_ARM64_REG_CPACR_EL1, UC_ARM64_REG_PC, UC_ARM64_REG_SP, UC_ARM64_REG_TPIDR_EL0,
                                 UC_ARM64_REG_X0, UC_ARM64_REG_X29, UC_ARM64_REG_X30)

BASE, HEAP, STACK, TLS, STUBS, RETURN = 0x10000000, 0x50000000, 0x60000000, 0x68000000, 0x70000000, 0x7FF00000
RET, NOP = 0xD65F03C0, 0xD503201F
X = [UC_ARM64_REG_X0 + i for i in range(29)] + [UC_ARM64_REG_X29, UC_ARM64_REG_X30]
R_ABS64, R_GLOB_DAT, R_JUMP_SLOT, R_RELATIVE = 257, 1025, 1026, 1027


class Fail(Exception):
    """The function did not run to its end."""


class Image:
    def __init__(self, path):
        with open(path, 'rb') as f:
            self.raw = f.read()
        self.elf = ELFFile(io.BytesIO(self.raw))
        self.uc = uc = Uc(UC_ARCH_ARM64, UC_MODE_ARM)
        uc.ctl_set_cpu_model(3)  # every extension
        load = list(self.elf.iter_segments('PT_LOAD'))
        uc.mem_map(BASE, max(p['p_vaddr'] + p['p_memsz'] for p in load) + 0x1FFFF & ~0xFFFF)
        for p in load:
            uc.mem_write(BASE + p['p_vaddr'], self.raw[p['p_offset']:p['p_offset'] + p['p_filesz']])
        self.code = [(p['p_vaddr'], p['p_filesz'], p['p_offset']) for p in load if p['p_flags'] & 1]
        for start, size in (STACK, 0x200000), (HEAP, 0x200000), (TLS, 0x10000), (STUBS, 0x100000), (RETURN, 0x1000):
            uc.mem_map(start, size)
        uc.mem_write(STUBS, struct.pack('<I', RET) * 0x40000)
        uc.mem_write(RETURN, struct.pack('<I', RET))
        self.stubs, self.pointers, self.bad = {}, [], None
        self._relocate()
        self.data = [(p['p_vaddr'], bytes(uc.mem_read(BASE + p['p_vaddr'], p['p_memsz']))) for p in load if p['p_flags'] & 2]
        uc.hook_add(UC_HOOK_CODE, self._imported, begin=STUBS, end=STUBS + 0xFFFFF)
        uc.reg_write(UC_ARM64_REG_TPIDR_EL0, TLS + 0x8000)
        uc.reg_write(UC_ARM64_REG_CPACR_EL1, 3 << 20)

    def _relocate(self):
        uc, names, symbols = self.uc, {}, self.elf.get_section_by_name('.dynsym')

        def write(at, value):
            uc.mem_write(BASE + at, struct.pack('<Q', value & (1 << 64) - 1))
        for section in self.elf.iter_sections():
            if not isinstance(section, RelocationSection):
                continue
            for r in section.iter_relocations():
                kind, addend = r['r_info_type'], r['r_addend'] if r.is_RELA() else 0
                if kind == R_RELATIVE:
                    self.pointers.append(addend)
                    write(r['r_offset'], BASE + addend)
                elif kind in (R_ABS64, R_GLOB_DAT, R_JUMP_SLOT):
                    symbol = symbols.get_symbol(r['r_info_sym'])
                    if symbol['st_shndx'] != 'SHN_UNDEF':
                        write(r['r_offset'], BASE + symbol['st_value'] + addend)
                    else:
                        at = names.setdefault(symbol.name, STUBS + 16 * len(names))
                        self.stubs[at] = symbol.name
                        write(r['r_offset'], at)
        relr = self.elf.get_section_by_name('.relr.dyn')
        at = 0
        for word, in struct.iter_unpack('<Q', relr.data() if relr else b''):
            places = [word] if not word & 1 else [at + 8 * i for i in range(63) if word >> i + 1 & 1]
            at = word + 8 if not word & 1 else at + 63 * 8
            for place in places:
                value, = struct.unpack('<Q', uc.mem_read(BASE + place, 8))
                self.pointers.append(value)
                write(place, BASE + value)

    def _imported(self, uc, at, _size, _data):
        name = self.stubs.get(at, '?')
        a, b, c = (uc.reg_read(X[i]) for i in range(3))
        plain = name.removeprefix('__').removesuffix('_chk')
        size = b if 'bzero' in name else c
        if plain not in ('memset', 'explicit_bzero', 'memcpy', 'memmove') or size > 0x100000:
            self.bad = name
            uc.emu_stop()
        elif plain in ('memcpy', 'memmove'):
            uc.mem_write(a, bytes(uc.mem_read(b, size)))
        else:
            uc.mem_write(a, bytes([b & 255 if plain == 'memset' else 0]) * size)

    def functions(self):
        """[(address, size)]: from unwind tables and symbols, and whatever is called or pointed to."""
        found, dwarf = {}, self.elf.get_dwarf_info()
        for entry in dwarf.EH_CFI_entries() if dwarf.has_EH_CFI() else []:
            if type(entry).__name__ == 'FDE':
                found[entry['initial_location']] = entry['address_range']
        for name in '.dynsym', '.symtab':
            table = self.elf.get_section_by_name(name)
            for s in table.iter_symbols() if table else []:
                if s['st_info']['type'] in ('STT_FUNC', 'STT_LOOS') and s['st_size']:
                    found[s['st_value']] = max(found.get(s['st_value'], 0), s['st_size'])
        found = {a: n for a, n in found.items() if self._in_code(a)}
        more = {a for a in self.pointers if not a & 3}
        for start, size, offset in self.code:
            w = np.frombuffer(self.raw, '<u4', size // 4, offset)
            at = np.nonzero(w & 0xFC000000 == 0x94000000)[0]
            distance = (w[at] & 0x3FFFFFF).astype(np.int64)
            more |= set((start + 4 * (at + np.where(distance >> 25, distance - (1 << 26), distance))).tolist())
            for i in np.nonzero(w & 0x9F000000 == 0x90000000)[0].tolist():  # adrp and add
                adrp = int(w[i])
                pages = (adrp >> 5 & 0x7FFFF) << 2 | adrp >> 29 & 3
                pages -= (pages >> 20) << 21
                for add in w[i + 1:i + 4].tolist():
                    if add & 0xFFC003FF == 0x91000000 | (adrp & 31) * 33:
                        more.add((start + 4 * i & ~0xFFF) + (pages << 12) + (add >> 10 & 0xFFF))
                        break
        known = sorted(found.items())
        starts = [a for a, _ in known]
        for a in more:
            i = bisect.bisect(starts, a) - 1
            if not a & 3 and self._in_code(a) and (i < 0 or a >= sum(known[i])):
                found[a] = 0
        starts = sorted(found)
        for i, a in enumerate(starts):
            if not found[a]:
                start, size, _ = self._in_code(a)
                words = self.words(a, min((starts[i + 1] if i + 1 < len(starts) else start + size) - a, 16384))
                while words and words[-1] in (0, NOP):
                    words = words[:-1]
                found[a] = 4 * len(words)
        return sorted((a, n) for a, n in found.items() if n)

    def _in_code(self, a):
        return next((c for c in self.code if c[0] <= a < c[0] + c[1]), None)

    def words(self, a, size):
        start, _, offset = self._in_code(a)
        return struct.unpack_from('<%dI' % (size // 4), self.raw, offset + a - start)

    def reset(self):
        for a, data in self.data:
            self.uc.mem_write(BASE + a, data)

    def start(self, args):
        for i in range(31):
            self.uc.reg_write(X[i], args[i] & (1 << 64) - 1 if i < len(args) else 0)
        self.uc.reg_write(UC_ARM64_REG_SP, STACK + 0x1F0000)
        self.uc.reg_write(X[30], RETURN)

    def call(self, a, args, ms=40):
        self.bad = None
        self.start(args)
        try:
            self.uc.emu_start(BASE + a, RETURN, timeout=ms * 1000)
        except (UcError, OverflowError) as e:
            raise Fail(str(e)) from e
        if self.bad or self.uc.reg_read(UC_ARM64_REG_PC) != RETURN:
            raise Fail(self.bad or 'too long')
        return self.uc.reg_read(X[0])

    def blocks(self, a, args):
        """Addresses at which a call starts a basic block, in order."""
        seen = {}
        self.uc.ctl_flush_tb()
        hook = self.uc.hook_add(UC_HOOK_BLOCK, lambda _uc, at, _size, _data: seen.setdefault(at - BASE))
        try:
            self.call(a, args)
        except Fail:
            pass
        self.uc.hook_del(hook)
        return list(seen)

    def arguments_at(self, a, stop, args):
        """x0, x1, x2 when a call first reaches stop, or None if its stack is not as at the start."""
        self.uc.ctl_flush_tb()
        self.start(args)
        try:
            self.uc.emu_start(BASE + a, BASE + stop, timeout=60000)
        except UcError:
            return None
        state = [self.uc.reg_read(r) for r in (UC_ARM64_REG_PC, X[30], UC_ARM64_REG_SP)]
        return [self.uc.reg_read(X[i]) for i in range(3)] if state == [BASE + stop, RETURN, STACK + 0x1F0000] else None
