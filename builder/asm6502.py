"""Clean-room two-pass 6502 assembler for generating binary .nes conformance & game cartridges."""
from __future__ import annotations

from dataclasses import dataclass


IMPLIED = {
    "brk": 0x00, "php": 0x08, "asl_a": 0x0A, "clc": 0x18,
    "plp": 0x28, "rol_a": 0x2A, "sec": 0x38, "rti": 0x40,
    "pha": 0x48, "lsr_a": 0x4A, "cli": 0x58, "rts": 0x60,
    "pla": 0x68, "ror_a": 0x6A, "sei": 0x78, "dey": 0x88,
    "txa": 0x8A, "tya": 0x98, "txs": 0x9A, "tay": 0xA8,
    "tax": 0xAA, "clv": 0xB8, "tsx": 0xBA, "iny": 0xC8,
    "dex": 0xCA, "cld": 0xD8, "inx": 0xE8, "nop": 0xEA,
    "sed": 0xF8,
}

BRANCHES = {
    "bpl": 0x10, "bmi": 0x30, "bvc": 0x50, "bvs": 0x70,
    "bcc": 0x90, "bcs": 0xB0, "bne": 0xD0, "beq": 0xF0,
}

IMM = {
    "ora": 0x09, "and": 0x29, "eor": 0x49, "adc": 0x69,
    "ldy": 0xA0, "ldx": 0xA2, "lda": 0xA9, "cpy": 0xC0,
    "cmp": 0xC9, "cpx": 0xE0, "sbc": 0xE9,
    "anc": 0x0B, "alr": 0x4B, "arr": 0x6B, "axs": 0xCB,
}

ZP = {
    "ora": 0x05, "asl": 0x06, "bit": 0x24, "and": 0x25, "rol": 0x26,
    "eor": 0x45, "lsr": 0x46, "adc": 0x65, "ror": 0x66,
    "sty": 0x84, "sta": 0x85, "stx": 0x86, "ldy": 0xA4, "lda": 0xA5, "ldx": 0xA6,
    "cpy": 0xC4, "cmp": 0xC5, "dec": 0xC6, "cpx": 0xE4, "sbc": 0xE5, "inc": 0xE6,
    "lax": 0xA7, "sax": 0x87, "dcp": 0xC7, "isb": 0xE7,
    "slo": 0x07, "rla": 0x27, "sre": 0x47, "rra": 0x67,
}

ZPX = {
    "ora": 0x15, "asl": 0x16, "and": 0x35, "rol": 0x36,
    "eor": 0x55, "lsr": 0x56, "adc": 0x75, "ror": 0x76,
    "sty": 0x94, "sta": 0x95, "ldy": 0xB4, "lda": 0xB5,
    "cmp": 0xD5, "dec": 0xD6, "sbc": 0xF5, "inc": 0xF6,
}

ZPY = {"stx": 0x96, "ldx": 0xB6, "lax": 0xB7, "sax": 0x97}

ABS = {
    "ora": 0x0D, "asl": 0x0E, "jsr": 0x20, "bit": 0x2C, "and": 0x2D, "rol": 0x2E,
    "eor": 0x4D, "lsr": 0x4E, "jmp": 0x4C, "adc": 0x6D, "ror": 0x6E,
    "sty": 0x8C, "sta": 0x8D, "stx": 0x8E, "ldy": 0xAC, "lda": 0xAD, "ldx": 0xAE,
    "cpy": 0xCC, "cmp": 0xCD, "dec": 0xCE, "cpx": 0xEC, "sbc": 0xED, "inc": 0xEE,
    "lax": 0xAF, "sax": 0x8F, "dcp": 0xCF, "isb": 0xEF,
    "slo": 0x0F, "rla": 0x2F, "sre": 0x4F, "rra": 0x6F,
}

ABSX = {
    "ora": 0x1D, "asl": 0x1E, "and": 0x3D, "rol": 0x3E,
    "eor": 0x5D, "lsr": 0x5E, "adc": 0x7D, "ror": 0x7E,
    "sta": 0x9D, "ldy": 0xBC, "lda": 0xBD,
    "cmp": 0xDD, "dec": 0xDE, "sbc": 0xFD, "inc": 0xFE,
    "shy": 0x9C, "dcp": 0xDF, "isb": 0xFF, "slo": 0x1F, "rla": 0x3F, "sre": 0x5F, "rra": 0x7F,
}

ABSY = {
    "ora": 0x19, "and": 0x39, "eor": 0x59, "adc": 0x79,
    "sta": 0x99, "lda": 0xB9, "ldx": 0xBE, "cmp": 0xD9, "sbc": 0xF9,
    "lax": 0xBF, "shx": 0x9E, "sha": 0x9F, "tas": 0x9B,
    "dcp": 0xDB, "isb": 0xFB, "slo": 0x1B, "rla": 0x3B, "sre": 0x5B, "rra": 0x7B,
}

INDX = {
    "ora": 0x01, "and": 0x21, "eor": 0x41, "adc": 0x61,
    "sta": 0x81, "lda": 0xA1, "cmp": 0xC1, "sbc": 0xE1,
    "lax": 0xA3, "sax": 0x83, "dcp": 0xC3, "isb": 0xE3,
}

INDY = {
    "ora": 0x11, "and": 0x31, "eor": 0x51, "adc": 0x71,
    "sta": 0x91, "lda": 0xB1, "cmp": 0xD1, "sbc": 0xF1,
    "lax": 0xB3, "sha": 0x93, "dcp": 0xD3, "isb": 0xF3,
}


@dataclass
class _Fixup:
    buf_offset: int
    pc_after: int
    target: str
    kind: str  # "rel8", "abs16", "lo8", "hi8"


class Asm6502:
    """Two-pass 6502 buffer assembler mapped at `base_addr` (e.g. 0x8000 or 0xC000)."""

    def __init__(self, size: int = 0x4000, base_addr: int = 0xC000, fill: int = 0xEA) -> None:
        self.buf = bytearray([fill & 0xFF] * size)
        self.base = base_addr
        self.pos = 0
        self.labels: dict[str, int] = {}
        self.fixups: list[_Fixup] = []

    @property
    def pc(self) -> int:
        return self.base + self.pos

    def org(self, addr: int) -> "Asm6502":
        off = addr - self.base
        assert 0 <= off <= len(self.buf), f"org {addr:#06x} outside segment {self.base:#06x}+{len(self.buf):#x}"
        self.pos = off
        return self

    def label(self, name: str) -> "Asm6502":
        assert name not in self.labels, f"duplicate label {name}"
        self.labels[name] = self.pc
        return self

    def raw(self, *vals: int) -> "Asm6502":
        for v in vals:
            self.buf[self.pos] = v & 0xFF
            self.pos += 1
        return self

    def bytes_(self, data: bytes | list[int]) -> "Asm6502":
        n = len(data)
        self.buf[self.pos:self.pos + n] = bytes(b & 0xFF for b in data)
        self.pos += n
        return self

    def word(self, val: int | str) -> "Asm6502":
        if isinstance(val, str):
            self.fixups.append(_Fixup(self.pos, self.pc + 2, val, "abs16"))
            self.raw(0, 0)
        else:
            self.raw(val & 0xFF, (val >> 8) & 0xFF)
        return self

    def imp(self, mnem: str) -> "Asm6502":
        return self.raw(IMPLIED[mnem])

    def imm(self, mnem: str, val: int) -> "Asm6502":
        return self.raw(IMM[mnem], val & 0xFF)

    def imm_lo(self, mnem: str, label: str) -> "Asm6502":
        self.raw(IMM[mnem])
        self.fixups.append(_Fixup(self.pos, self.pc + 1, label, "lo8"))
        return self.raw(0)

    def imm_hi(self, mnem: str, label: str) -> "Asm6502":
        self.raw(IMM[mnem])
        self.fixups.append(_Fixup(self.pos, self.pc + 1, label, "hi8"))
        return self.raw(0)

    def zp(self, mnem: str, addr: int) -> "Asm6502":
        assert 0 <= addr <= 0xFF
        return self.raw(ZP[mnem], addr)

    def zpx(self, mnem: str, addr: int) -> "Asm6502":
        assert 0 <= addr <= 0xFF
        return self.raw(ZPX[mnem], addr)

    def zpy(self, mnem: str, addr: int) -> "Asm6502":
        assert 0 <= addr <= 0xFF
        return self.raw(ZPY[mnem], addr)

    def abs(self, mnem: str, addr: int | str) -> "Asm6502":
        self.raw(ABS[mnem])
        return self.word(addr)

    def absx(self, mnem: str, addr: int | str) -> "Asm6502":
        self.raw(ABSX[mnem])
        return self.word(addr)

    def absy(self, mnem: str, addr: int | str) -> "Asm6502":
        self.raw(ABSY[mnem])
        return self.word(addr)

    def jmp_ind(self, addr: int) -> "Asm6502":
        return self.raw(0x6C, addr & 0xFF, (addr >> 8) & 0xFF)

    def indx(self, mnem: str, zp_addr: int) -> "Asm6502":
        return self.raw(INDX[mnem], zp_addr & 0xFF)

    def indy(self, mnem: str, zp_addr: int) -> "Asm6502":
        return self.raw(INDY[mnem], zp_addr & 0xFF)

    def br(self, mnem: str, target: str | int) -> "Asm6502":
        self.raw(BRANCHES[mnem])
        if isinstance(target, str):
            self.fixups.append(_Fixup(self.pos, self.pc + 1, target, "rel8"))
            return self.raw(0)
        rel = target - (self.pc + 1)
        assert -128 <= rel <= 127, f"branch out of range: {rel}"
        return self.raw(rel & 0xFF)

    def vectors(self, nmi: str | int, reset: str | int, irq: str | int) -> "Asm6502":
        self.org(self.base + len(self.buf) - 6)
        self.word(nmi)
        self.word(reset)
        self.word(irq)
        return self

    def finalize(self) -> bytes:
        for fx in self.fixups:
            assert fx.target in self.labels, f"unresolved label {fx.target!r}"
            tgt = self.labels[fx.target]
            if fx.kind == "rel8":
                rel = tgt - fx.pc_after
                assert -128 <= rel <= 127, f"branch to {fx.target!r} out of range ({rel})"
                self.buf[fx.buf_offset] = rel & 0xFF
            elif fx.kind == "abs16":
                self.buf[fx.buf_offset] = tgt & 0xFF
                self.buf[fx.buf_offset + 1] = (tgt >> 8) & 0xFF
            elif fx.kind == "lo8":
                self.buf[fx.buf_offset] = tgt & 0xFF
            elif fx.kind == "hi8":
                self.buf[fx.buf_offset] = (tgt >> 8) & 0xFF
        return bytes(self.buf)


def ines1_rom(prg: bytes, chr_rom: bytes = b"", mapper: int = 0, vertical_mirror: bool = True) -> bytes:
    assert len(prg) % 0x4000 == 0 and len(prg) > 0
    assert len(chr_rom) % 0x2000 == 0
    prg_units = len(prg) // 0x4000
    chr_units = len(chr_rom) // 0x2000
    f6 = ((mapper & 0x0F) << 4) | (1 if vertical_mirror else 0)
    f7 = mapper & 0xF0
    hdr = bytes([ord("N"), ord("E"), ord("S"), 0x1A, prg_units, chr_units, f6, f7] + [0] * 8)
    return hdr + prg + chr_rom


def nes2_rom(
    prg: bytes,
    chr_rom: bytes = b"",
    mapper: int = 0,
    vertical_mirror: bool = True,
    prg_ram_shift: int = 7,   # 64 << 7 = 8192 B (shift 9 = 32768 B, shift 10 = 65536 B)
    chr_ram_shift: int = 0,   # when chr_rom == b"", 64 << shift
) -> bytes:
    assert len(prg) % 0x4000 == 0 and len(prg) > 0
    prg_units = len(prg) // 0x4000
    chr_units = len(chr_rom) // 0x2000
    f6 = ((mapper & 0x0F) << 4) | (1 if vertical_mirror else 0)
    f7 = (mapper & 0xF0) | 0x08
    f8 = (mapper >> 8) & 0x0F
    f9 = ((prg_units >> 8) & 0x0F) | (((chr_units >> 8) & 0x0F) << 4)
    f10 = prg_ram_shift & 0x0F
    f11 = (chr_ram_shift & 0x0F) if len(chr_rom) == 0 else 0
    hdr = bytes([ord("N"), ord("E"), ord("S"), 0x1A, prg_units & 0xFF, chr_units & 0xFF, f6, f7, f8, f9, f10, f11, 0, 0, 0, 0])
    return hdr + prg + chr_rom
