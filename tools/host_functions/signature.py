"""What identifies a guest function, the same as masked() in asbestos/host_functions.c."""
M64 = (1 << 64) - 1
START_WORDS = 8


def _signed(value, bits):
    return value - (1 << bits) if value >> (bits - 1) & 1 else value


def masked(words, count):
    pages, out = 0, []
    for at, w in enumerate(words):
        rd, rn = w & 31, w >> 5 & 31
        field = 0
        if w & 0x1F000000 == 0x10000000:
            if w >> 31:
                pages |= 1 << rd
            out.append(w & 0x9F00001F)
            continue
        if w & 0xFC000000 == 0x94000000:
            out.append(0x94000000)
            continue
        if w & 0xFC000000 == 0x14000000:
            field, distance = 0x03FFFFFF, _signed(w & 0x3FFFFFF, 26)
        elif w & 0xFF000000 == 0x54000000 or w & 0x7E000000 == 0x34000000:
            field, distance = 0x00FFFFE0, _signed(w >> 5 & 0x7FFFF, 19)
        elif w & 0x7E000000 == 0x36000000:
            field, distance = 0x0007FFE0, _signed(w >> 5 & 0x3FFF, 14)
        if field:
            out.append(w if 0 <= at + distance < count else w & ~field)
            continue
        if rn != 31 and pages >> rn & 1:
            if w & 0xFFC00000 == 0x91000000:
                if rd == rn:
                    pages &= ~(1 << rn)
                w &= ~0x003FFC00
            elif w & 0x3B000000 == 0x39000000:
                if rd == rn and not w >> 26 & 1 and w >> 22 & 3:
                    pages &= ~(1 << rn)
                w &= ~0x003FFC00
        out.append(w)
    return out


def _mix(words):
    h = 0
    for w in words:
        h = (h ^ w) * 0x9E3779B97F4A7C15 & M64
        h ^= h >> 29
    return h


def signature(words):
    """(start, first two, number of words, hash) as in host_functions_table.h"""
    start = masked(words[:START_WORDS], START_WORDS)
    return _mix(start) >> 32, _mix(start[:2]) >> 52, len(words), _mix(masked(words, len(words)))
