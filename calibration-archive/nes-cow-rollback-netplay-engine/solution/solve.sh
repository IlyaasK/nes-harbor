#!/bin/bash
set -euo pipefail
cd /app

cat <<'EOF_CPU_RS' > /app/src/cpu.rs
//! Ricoh 2A03 CPU core (6502 without decimal mode).
//!
//! Instructions are executed one at a time, but every bus access (including
//! the dummy reads and writes real hardware performs) costs one cycle, so
//! cycle counts and page-crossing penalties match the hardware.

use crate::bus::Bus;

const C: u8 = 0x01;
const Z: u8 = 0x02;
const I: u8 = 0x04;
const D: u8 = 0x08;
const B: u8 = 0x10;
const U: u8 = 0x20;
const V: u8 = 0x40;
const N: u8 = 0x80;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Mode {
    Imm,
    Zp,
    Zpx,
    Zpy,
    Abs,
    Absx,
    Absy,
    Indx,
    Indy,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Access {
    Read,
    Write,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Interrupt {
    None,
    Nmi,
    Irq,
}

pub struct Cpu {
    pub a: u8,
    pub x: u8,
    pub y: u8,
    pub s: u8,
    pub p: u8,
    pub pc: u16,
    pub(crate) pending: Interrupt,
    pub(crate) jammed: bool,
}

impl Cpu {
    pub fn new(bus: &Bus) -> Cpu {
        let pc = bus.peek(0xFFFC) as u16 | (bus.peek(0xFFFD) as u16) << 8;
        Cpu { a: 0, x: 0, y: 0, s: 0xFD, p: 0x24, pc, pending: Interrupt::None, jammed: false }
    }

    // ── Helpers ─────────────────────────────────────────────────────────

    fn set_zn(&mut self, v: u8) {
        self.p &= !(Z | N);
        if v == 0 {
            self.p |= Z;
        }
        self.p |= v & N;
    }

    fn set_flag(&mut self, flag: u8, on: bool) {
        if on {
            self.p |= flag;
        } else {
            self.p &= !flag;
        }
    }

    fn fetch(&mut self, bus: &mut Bus) -> u8 {
        let v = bus.read(self.pc);
        self.pc = self.pc.wrapping_add(1);
        v
    }

    fn fetch16(&mut self, bus: &mut Bus) -> u16 {
        let lo = self.fetch(bus) as u16;
        let hi = self.fetch(bus) as u16;
        hi << 8 | lo
    }

    fn push(&mut self, bus: &mut Bus, v: u8) {
        bus.write(0x100 | self.s as u16, v);
        self.s = self.s.wrapping_sub(1);
    }

    fn pull(&mut self, bus: &mut Bus) -> u8 {
        self.s = self.s.wrapping_add(1);
        bus.read(0x100 | self.s as u16)
    }

    /// Dummy read of the next opcode byte (implied / accumulator ops).
    fn idle(&mut self, bus: &mut Bus) {
        bus.read(self.pc);
    }

    /// Computes an effective address. Indexed modes perform the dummy read
    /// at the un-carried address when the index crosses a page, and always
    /// for writes and read-modify-writes.
    fn addr(&mut self, bus: &mut Bus, mode: Mode, access: Access) -> u16 {
        match mode {
            Mode::Imm => {
                let a = self.pc;
                self.pc = self.pc.wrapping_add(1);
                a
            }
            Mode::Zp => self.fetch(bus) as u16,
            Mode::Zpx | Mode::Zpy => {
                let base = self.fetch(bus);
                bus.read(base as u16);
                let idx = if mode == Mode::Zpx { self.x } else { self.y };
                base.wrapping_add(idx) as u16
            }
            Mode::Abs => self.fetch16(bus),
            Mode::Absx | Mode::Absy => {
                let base = self.fetch16(bus);
                let idx = if mode == Mode::Absx { self.x } else { self.y };
                self.indexed(bus, base, idx, access)
            }
            Mode::Indx => {
                let ptr = self.fetch(bus);
                bus.read(ptr as u16);
                let p = ptr.wrapping_add(self.x);
                let lo = bus.read(p as u16) as u16;
                let hi = bus.read(p.wrapping_add(1) as u16) as u16;
                hi << 8 | lo
            }
            Mode::Indy => {
                let ptr = self.fetch(bus);
                let lo = bus.read(ptr as u16) as u16;
                let hi = bus.read(ptr.wrapping_add(1) as u16) as u16;
                self.indexed(bus, hi << 8 | lo, self.y, access)
            }
        }
    }

    fn indexed(&mut self, bus: &mut Bus, base: u16, idx: u8, access: Access) -> u16 {
        let addr = base.wrapping_add(idx as u16);
        if addr & 0xFF00 != base & 0xFF00 || access == Access::Write {
            bus.read((base & 0xFF00) | (addr & 0x00FF));
        }
        addr
    }

    fn load(&mut self, bus: &mut Bus, mode: Mode) -> u8 {
        let a = self.addr(bus, mode, Access::Read);
        bus.read(a)
    }

    fn store(&mut self, bus: &mut Bus, mode: Mode, v: u8) {
        let a = self.addr(bus, mode, Access::Write);
        bus.write(a, v);
    }

    /// Read-modify-write: read, write the old value back, write the result.
    fn rmw(&mut self, bus: &mut Bus, mode: Mode, f: fn(&mut Cpu, u8) -> u8) -> u8 {
        let a = self.addr(bus, mode, Access::Write);
        let v = bus.read(a);
        bus.write(a, v);
        let r = f(self, v);
        bus.write(a, r);
        r
    }

    // ── ALU ─────────────────────────────────────────────────────────────

    fn adc(&mut self, v: u8) {
        let sum = self.a as u16 + v as u16 + (self.p & C) as u16;
        let r = sum as u8;
        self.set_flag(C, sum > 0xFF);
        self.set_flag(V, (self.a ^ r) & (v ^ r) & 0x80 != 0);
        self.a = r;
        self.set_zn(r);
    }

    fn sbc(&mut self, v: u8) {
        self.adc(!v);
    }

    fn compare(&mut self, reg: u8, v: u8) {
        self.set_flag(C, reg >= v);
        self.set_zn(reg.wrapping_sub(v));
    }

    fn asl(&mut self, v: u8) -> u8 {
        self.set_flag(C, v & 0x80 != 0);
        let r = v << 1;
        self.set_zn(r);
        r
    }

    fn lsr(&mut self, v: u8) -> u8 {
        self.set_flag(C, v & 1 != 0);
        let r = v >> 1;
        self.set_zn(r);
        r
    }

    fn rol(&mut self, v: u8) -> u8 {
        let r = (v << 1) | (self.p & C);
        self.set_flag(C, v & 0x80 != 0);
        self.set_zn(r);
        r
    }

    fn ror(&mut self, v: u8) -> u8 {
        let r = (v >> 1) | ((self.p & C) << 7);
        self.set_flag(C, v & 1 != 0);
        self.set_zn(r);
        r
    }

    fn inc(&mut self, v: u8) -> u8 {
        let r = v.wrapping_add(1);
        self.set_zn(r);
        r
    }

    fn dec(&mut self, v: u8) -> u8 {
        let r = v.wrapping_sub(1);
        self.set_zn(r);
        r
    }

    fn branch(&mut self, bus: &mut Bus, cond: bool) {
        let off = self.fetch(bus) as i8;
        if !cond {
            return;
        }
        bus.read(self.pc);
        let target = self.pc.wrapping_add(off as u16);
        if target & 0xFF00 != self.pc & 0xFF00 {
            bus.read((self.pc & 0xFF00) | (target & 0x00FF));
        }
        self.pc = target;
    }

    // ── Interrupts ──────────────────────────────────────────────────────

    /// Pushes PC and P and jumps through a vector. An NMI that is pending
    /// by the end of the fourth cycle hijacks IRQ and BRK sequences.
    fn interrupt(&mut self, bus: &mut Bus, brk: bool, nmi: bool) {
        self.push(bus, (self.pc >> 8) as u8);
        self.push(bus, self.pc as u8);
        let use_nmi = nmi || bus.nmi_pending;
        if use_nmi {
            bus.nmi_pending = false;
        }
        let flags = if brk { self.p | B | U } else { (self.p & !B) | U };
        self.push(bus, flags);
        let vector = if use_nmi { 0xFFFA } else { 0xFFFE };
        self.p |= I;
        let lo = bus.read(vector) as u16;
        let hi = bus.read(vector + 1) as u16;
        self.pc = hi << 8 | lo;
    }

    /// Executes one instruction (or one interrupt entry sequence).
    pub fn step(&mut self, bus: &mut Bus) {
        match self.pending {
            Interrupt::Nmi | Interrupt::Irq => {
                let nmi = self.pending == Interrupt::Nmi;
                if nmi {
                    bus.nmi_pending = false;
                }
                self.pending = Interrupt::None;
                bus.read(self.pc);
                bus.read(self.pc);
                self.interrupt(bus, false, nmi);
                return;
            }
            Interrupt::None => {}
        }

        if self.jammed {
            bus.read(0xFFFF);
            return;
        }

        let i_before = self.p & I;
        let op = self.fetch(bus);
        self.execute(bus, op);
        if op == 0x00 {
            // BRK is an interrupt sequence: no poll at its end.
            return;
        }

        // CLI, SEI and PLP change I after the interrupt poll, so the poll
        // sees the old value.
        let i_flag = match op {
            0x58 | 0x78 | 0x28 => i_before,
            _ => self.p & I,
        };
        if bus.nmi_poll && bus.nmi_pending {
            self.pending = Interrupt::Nmi;
        } else if bus.irq_poll && i_flag == 0 {
            self.pending = Interrupt::Irq;
        }
    }

    fn execute(&mut self, bus: &mut Bus, op: u8) {
        match op {
            // ── Control flow and implied ops ────────────────────────────
            0x00 => {
                self.fetch(bus);
                self.interrupt(bus, true, false);
            }
            0x20 => {
                let lo = self.fetch(bus) as u16;
                bus.read(0x100 | self.s as u16);
                self.push(bus, (self.pc >> 8) as u8);
                self.push(bus, self.pc as u8);
                let hi = bus.read(self.pc) as u16;
                self.pc = hi << 8 | lo;
            }
            0x40 => {
                self.idle(bus);
                bus.read(0x100 | self.s as u16);
                let p = self.pull(bus);
                self.p = (p & !B) | U;
                let lo = self.pull(bus) as u16;
                let hi = self.pull(bus) as u16;
                self.pc = hi << 8 | lo;
            }
            0x60 => {
                self.idle(bus);
                bus.read(0x100 | self.s as u16);
                let lo = self.pull(bus) as u16;
                let hi = self.pull(bus) as u16;
                self.pc = hi << 8 | lo;
                self.fetch(bus);
            }
            0x4C => self.pc = self.fetch16(bus),
            0x6C => {
                let ptr = self.fetch16(bus);
                let lo = bus.read(ptr) as u16;
                // The pointer's high byte doesn't carry across a page.
                let hi = bus.read((ptr & 0xFF00) | (ptr.wrapping_add(1) & 0x00FF)) as u16;
                self.pc = hi << 8 | lo;
            }
            0x08 => {
                self.idle(bus);
                self.push(bus, self.p | B | U);
            }
            0x28 => {
                self.idle(bus);
                bus.read(0x100 | self.s as u16);
                let p = self.pull(bus);
                self.p = (p & !B) | U;
            }
            0x48 => {
                self.idle(bus);
                self.push(bus, self.a);
            }
            0x68 => {
                self.idle(bus);
                bus.read(0x100 | self.s as u16);
                self.a = self.pull(bus);
                self.set_zn(self.a);
            }

            0x10 => self.branch(bus, self.p & N == 0),
            0x30 => self.branch(bus, self.p & N != 0),
            0x50 => self.branch(bus, self.p & V == 0),
            0x70 => self.branch(bus, self.p & V != 0),
            0x90 => self.branch(bus, self.p & C == 0),
            0xB0 => self.branch(bus, self.p & C != 0),
            0xD0 => self.branch(bus, self.p & Z == 0),
            0xF0 => self.branch(bus, self.p & Z != 0),

            0x18 | 0x38 | 0x58 | 0x78 | 0xB8 | 0xD8 | 0xF8 => {
                self.idle(bus);
                match op {
                    0x18 => self.p &= !C,
                    0x38 => self.p |= C,
                    0x58 => self.p &= !I,
                    0x78 => self.p |= I,
                    0xB8 => self.p &= !V,
                    0xD8 => self.p &= !D,
                    _ => self.p |= D,
                }
            }
            0x88 | 0xA8 | 0xC8 | 0xE8 | 0x98 | 0x8A | 0x9A | 0xAA | 0xBA | 0xCA => {
                self.idle(bus);
                match op {
                    0x88 => self.y = self.dec(self.y),
                    0xC8 => self.y = self.inc(self.y),
                    0xCA => self.x = self.dec(self.x),
                    0xE8 => self.x = self.inc(self.x),
                    0xA8 => {
                        self.y = self.a;
                        self.set_zn(self.y);
                    }
                    0x98 => {
                        self.a = self.y;
                        self.set_zn(self.a);
                    }
                    0x8A => {
                        self.a = self.x;
                        self.set_zn(self.a);
                    }
                    0xAA => {
                        self.x = self.a;
                        self.set_zn(self.x);
                    }
                    0xBA => {
                        self.x = self.s;
                        self.set_zn(self.x);
                    }
                    _ => self.s = self.x, // TXS
                }
            }
            // NOP, including the unofficial single-byte ones.
            0xEA | 0x1A | 0x3A | 0x5A | 0x7A | 0xDA | 0xFA => self.idle(bus),

            // Accumulator shifts.
            0x0A => {
                self.idle(bus);
                self.a = self.asl(self.a);
            }
            0x2A => {
                self.idle(bus);
                self.a = self.rol(self.a);
            }
            0x4A => {
                self.idle(bus);
                self.a = self.lsr(self.a);
            }
            0x6A => {
                self.idle(bus);
                self.a = self.ror(self.a);
            }

            // ── Group-encoded instructions ──────────────────────────────
            _ => self.execute_grouped(bus, op),
        }
    }

    /// Instructions following the regular aaabbbcc encoding.
    fn execute_grouped(&mut self, bus: &mut Bus, op: u8) {
        use Mode::*;
        let aaa = op >> 5;
        let bbb = (op >> 2) & 7;
        match op & 3 {
            // ORA AND EOR ADC STA LDA CMP SBC
            1 => {
                let mode = [Indx, Zp, Imm, Abs, Indy, Zpx, Absy, Absx][bbb as usize];
                match aaa {
                    0 => {
                        let v = self.load(bus, mode);
                        self.a |= v;
                        self.set_zn(self.a);
                    }
                    1 => {
                        let v = self.load(bus, mode);
                        self.a &= v;
                        self.set_zn(self.a);
                    }
                    2 => {
                        let v = self.load(bus, mode);
                        self.a ^= v;
                        self.set_zn(self.a);
                    }
                    3 => {
                        let v = self.load(bus, mode);
                        self.adc(v);
                    }
                    4 => {
                        if mode == Imm {
                            self.fetch(bus); // $89: unofficial NOP #imm
                        } else {
                            self.store(bus, mode, self.a);
                        }
                    }
                    5 => {
                        self.a = self.load(bus, mode);
                        self.set_zn(self.a);
                    }
                    6 => {
                        let v = self.load(bus, mode);
                        self.compare(self.a, v);
                    }
                    _ => {
                        let v = self.load(bus, mode);
                        self.sbc(v);
                    }
                }
            }
            // ASL ROL LSR ROR STX LDX DEC INC
            2 => {
                let xy_swap = aaa == 4 || aaa == 5;
                let mode = match bbb {
                    0 => Imm,
                    1 => Zp,
                    3 => Abs,
                    5 if xy_swap => Zpy,
                    5 => Zpx,
                    7 if xy_swap => Absy,
                    7 => Absx,
                    _ => {
                        self.jam_or_nop(bus, op);
                        return;
                    }
                };
                if mode == Imm && aaa != 5 {
                    // $82/$C2/$E2: NOP #imm; $02/$22/$42/$62: jam.
                    if aaa >= 4 {
                        self.fetch(bus);
                    } else {
                        self.jammed = true;
                    }
                    return;
                }
                match aaa {
                    0 => {
                        self.rmw(bus, mode, Cpu::asl);
                    }
                    1 => {
                        self.rmw(bus, mode, Cpu::rol);
                    }
                    2 => {
                        self.rmw(bus, mode, Cpu::lsr);
                    }
                    3 => {
                        self.rmw(bus, mode, Cpu::ror);
                    }
                    4 => {
                        if mode == Absy {
                            // $9E SHX
                            let a = self.addr(bus, mode, Access::Write);
                            self.store_unstable(bus, a, self.x);
                        } else {
                            self.store(bus, mode, self.x);
                        }
                    }
                    5 => {
                        self.x = self.load(bus, mode);
                        self.set_zn(self.x);
                    }
                    6 => {
                        self.rmw(bus, mode, Cpu::dec);
                    }
                    _ => {
                        self.rmw(bus, mode, Cpu::inc);
                    }
                }
            }
            // BIT STY LDY CPY CPX, plus unofficial NOPs
            0 => {
                let mode = match bbb {
                    0 => Imm,
                    1 => Zp,
                    3 => Abs,
                    5 => Zpx,
                    7 => Absx,
                    _ => {
                        self.jam_or_nop(bus, op);
                        return;
                    }
                };
                match (aaa, mode) {
                    (1, Zp) | (1, Abs) => {
                        let v = self.load(bus, mode);
                        self.set_flag(Z, self.a & v == 0);
                        self.set_flag(V, v & 0x40 != 0);
                        self.set_flag(N, v & 0x80 != 0);
                    }
                    (4, Absx) => {
                        // $9C SHY
                        let a = self.addr(bus, mode, Access::Write);
                        self.store_unstable(bus, a, self.y);
                    }
                    (4, Imm) => {
                        self.fetch(bus);
                    }
                    (4, _) => self.store(bus, mode, self.y),
                    (5, _) => {
                        self.y = self.load(bus, mode);
                        self.set_zn(self.y);
                    }
                    (6, Imm) | (6, Zp) | (6, Abs) => {
                        let v = self.load(bus, mode);
                        self.compare(self.y, v);
                    }
                    (7, Imm) | (7, Zp) | (7, Abs) => {
                        let v = self.load(bus, mode);
                        self.compare(self.x, v);
                    }
                    _ => {
                        // Unofficial NOPs with an operand: they still read it.
                        self.load(bus, mode);
                    }
                }
            }
            // Unofficial combined ops.
            _ => self.execute_unofficial(bus, op, aaa, bbb),
        }
    }

    fn jam_or_nop(&mut self, bus: &mut Bus, op: u8) {
        if op & 0x1F == 0x12 || op & 0x1F == 0x02 {
            self.jammed = true;
        } else {
            self.idle(bus);
        }
    }

    /// Value written by SHX/SHY/SHA/TAS: reg & (high byte of address + 1).
    fn store_unstable(&mut self, bus: &mut Bus, addr: u16, reg: u8) {
        let v = reg & ((addr >> 8) as u8).wrapping_add(1);
        bus.write(addr, v);
    }

    fn execute_unofficial(&mut self, bus: &mut Bus, op: u8, aaa: u8, bbb: u8) {
        use Mode::*;
        let xy_swap = aaa == 4 || aaa == 5;
        if bbb == 2 {
            // Immediate-mode oddities.
            let v = self.fetch(bus);
            match op {
                0x0B | 0x2B => {
                    self.a &= v;
                    self.set_zn(self.a);
                    self.set_flag(C, self.a & 0x80 != 0);
                }
                0x4B => {
                    self.a &= v;
                    self.a = self.lsr(self.a);
                }
                0x6B => {
                    self.a &= v;
                    self.a = (self.a >> 1) | ((self.p & C) << 7);
                    self.set_zn(self.a);
                    self.set_flag(C, self.a & 0x40 != 0);
                    self.set_flag(V, ((self.a >> 6) ^ (self.a >> 5)) & 1 != 0);
                }
                0x8B => {
                    self.a = (self.a | 0xEE) & self.x & v;
                    self.set_zn(self.a);
                }
                0xAB => {
                    self.a = (self.a | 0xEE) & v;
                    self.x = self.a;
                    self.set_zn(self.a);
                }
                0xCB => {
                    let ax = self.a & self.x;
                    self.set_flag(C, ax >= v);
                    self.x = ax.wrapping_sub(v);
                    self.set_zn(self.x);
                }
                _ => self.sbc(v), // $EB
            }
            return;
        }
        let mode = match bbb {
            0 => Indx,
            1 => Zp,
            3 => Abs,
            4 => Indy,
            5 if xy_swap => Zpy,
            5 => Zpx,
            6 => Absy,
            7 if xy_swap => Absy,
            _ => Absx,
        };
        match aaa {
            0 => {
                let r = self.rmw(bus, mode, Cpu::asl);
                self.a |= r;
                self.set_zn(self.a);
            }
            1 => {
                let r = self.rmw(bus, mode, Cpu::rol);
                self.a &= r;
                self.set_zn(self.a);
            }
            2 => {
                let r = self.rmw(bus, mode, Cpu::lsr);
                self.a ^= r;
                self.set_zn(self.a);
            }
            3 => {
                let r = self.rmw(bus, mode, Cpu::ror);
                self.adc(r);
            }
            4 => match op {
                0x93 | 0x9F => {
                    let a = self.addr(bus, mode, Access::Write);
                    self.store_unstable(bus, a, self.a & self.x);
                }
                0x9B => {
                    self.s = self.a & self.x;
                    let a = self.addr(bus, mode, Access::Write);
                    self.store_unstable(bus, a, self.s);
                }
                _ => self.store(bus, mode, self.a & self.x),
            },
            5 => {
                let v = self.load(bus, mode);
                if op == 0xBB {
                    let r = v & self.s;
                    self.a = r;
                    self.x = r;
                    self.s = r;
                } else {
                    self.a = v;
                    self.x = v;
                }
                self.set_zn(self.a);
            }
            6 => {
                let r = self.rmw(bus, mode, |_, v| v.wrapping_sub(1));
                self.compare(self.a, r);
            }
            _ => {
                let r = self.rmw(bus, mode, |_, v| v.wrapping_add(1));
                self.sbc(r);
            }
        }
    }
}
EOF_CPU_RS

cat <<'EOF_PPU_RS' > /app/src/ppu.rs
//! 2C02 PPU, stepped one dot at a time.
//!
//! The background uses the hardware's fetch pipeline (nametable,
//! attribute, two pattern bytes every 8 dots into 16-bit shift registers)
//! and the loopy v/t/x/w scroll registers. Sprites are evaluated in one go
//! at dot 257 of each line for the next line and their patterns fetched at
//! the same moment; the per-dot sprite evaluation state machine and its
//! overflow bug are not modelled.

use crate::cart::Cart;

pub const WIDTH: usize = 256;
pub const HEIGHT: usize = 240;
pub const PIXELS: usize = WIDTH * HEIGHT;

const PRE_RENDER: u16 = 261;

pub struct Ppu {
    pub(crate) ctrl: u8,
    pub(crate) mask: u8,
    pub(crate) status: u8,
    pub(crate) oam_addr: u8,
    pub oam: [u8; 256],
    pub(crate) vram: [u8; 4096],
    pub(crate) palette: [u8; 32],

    pub(crate) v: u16,
    pub(crate) t: u16,
    pub(crate) x: u8,
    pub(crate) w: bool,
    pub(crate) read_buffer: u8,
    pub(crate) io_latch: u8,

    pub scanline: u16,
    pub dot: u16,
    pub(crate) odd_frame: bool,
    pub(crate) suppress_vbl: bool,
    pub(crate) nmi_cancel: bool,
    pub frame_done: bool,

    pub(crate) nt_byte: u8,
    pub(crate) at_bits: u8,
    pub(crate) pat_lo: u8,
    pub(crate) pat_hi: u8,
    pub(crate) bg_lo: u16,
    pub(crate) bg_hi: u16,
    pub(crate) at_lo: u16,
    pub(crate) at_hi: u16,

    pub(crate) sp_count: usize,
    pub(crate) sp_lo: [u8; 8],
    pub(crate) sp_hi: [u8; 8],
    pub(crate) sp_attr: [u8; 8],
    pub(crate) sp_x: [u8; 8],
    pub(crate) sp_zero_in_line: bool,

    pub(crate) frame: Box<[u16; PIXELS]>,
    pub output: Box<[u16; PIXELS]>,
}

impl Ppu {
    pub fn new() -> Ppu {
        Ppu {
            ctrl: 0,
            mask: 0,
            status: 0,
            oam_addr: 0,
            oam: [0; 256],
            vram: [0; 4096],
            palette: [0; 32],
            v: 0,
            t: 0,
            x: 0,
            w: false,
            read_buffer: 0,
            io_latch: 0,
            scanline: 0,
            dot: 0,
            odd_frame: false,
            suppress_vbl: false,
            nmi_cancel: false,
            frame_done: false,
            nt_byte: 0,
            at_bits: 0,
            pat_lo: 0,
            pat_hi: 0,
            bg_lo: 0,
            bg_hi: 0,
            at_lo: 0,
            at_hi: 0,
            sp_count: 0,
            sp_lo: [0; 8],
            sp_hi: [0; 8],
            sp_attr: [0; 8],
            sp_x: [0; 8],
            sp_zero_in_line: false,
            frame: Box::new([0; PIXELS]),
            output: Box::new([0; PIXELS]),
        }
    }

    /// State of the /NMI output (active = true).
    pub fn nmi_line(&self) -> bool {
        self.status & 0x80 != 0 && self.ctrl & 0x80 != 0
    }

    /// True once after a $2002 read that should cancel an already-raised NMI.
    pub fn take_nmi_cancel(&mut self) -> bool {
        std::mem::take(&mut self.nmi_cancel)
    }

    fn rendering(&self) -> bool {
        self.mask & 0x18 != 0
    }

    fn sprite_height(&self) -> u16 {
        if self.ctrl & 0x20 != 0 { 16 } else { 8 }
    }

    fn palette_index(addr: u16) -> usize {
        let a = addr as usize & 0x1F;
        if a & 0x13 == 0x10 { a & 0x0F } else { a }
    }

    fn mem_read(&self, addr: u16, cart: &Cart) -> u8 {
        let addr = addr & 0x3FFF;
        match addr {
            0x0000..=0x1FFF => cart.chr_read(addr),
            0x2000..=0x3EFF => self.vram[cart.nt_index(addr)],
            _ => self.palette[Self::palette_index(addr)],
        }
    }

    fn mem_write(&mut self, addr: u16, val: u8, cart: &mut Cart) {
        let addr = addr & 0x3FFF;
        match addr {
            0x0000..=0x1FFF => cart.chr_write(addr, val),
            0x2000..=0x3EFF => self.vram[cart.nt_index(addr)] = val,
            _ => self.palette[Self::palette_index(addr)] = val & 0x3F,
        }
    }

    // ── CPU interface ───────────────────────────────────────────────────

    pub fn read_reg(&mut self, reg: u16, cart: &Cart) -> u8 {
        let val = match reg & 7 {
            2 => {
                // Reading one dot before VBlank is set returns it clear and
                // suppresses it for this frame; reading just after it was
                // set returns it set but cancels the NMI.
                if self.scanline == 241 && self.dot == 1 {
                    self.suppress_vbl = true;
                }
                if self.scanline == 241 && (2..=3).contains(&self.dot) {
                    self.nmi_cancel = true;
                }
                let v = (self.status & 0xE0) | (self.io_latch & 0x1F);
                self.status &= !0x80;
                self.w = false;
                v
            }
            4 => {
                let b = self.oam[self.oam_addr as usize];
                if self.oam_addr & 3 == 2 { b & 0xE3 } else { b }
            }
            7 => {
                let addr = self.v & 0x3FFF;
                let v = if addr >= 0x3F00 {
                    // Palette reads are immediate; the buffer gets the
                    // nametable byte underneath.
                    self.read_buffer = self.mem_read(addr - 0x1000, cart);
                    (self.mem_read(addr, cart) & 0x3F) | (self.io_latch & 0xC0)
                } else {
                    let b = self.read_buffer;
                    self.read_buffer = self.mem_read(addr, cart);
                    b
                };
                self.increment_v();
                v
            }
            _ => self.io_latch,
        };
        self.io_latch = val;
        val
    }

    pub fn write_reg(&mut self, reg: u16, val: u8, cart: &mut Cart) {
        self.io_latch = val;
        match reg & 7 {
            0 => {
                self.ctrl = val;
                self.t = (self.t & 0xF3FF) | ((val as u16 & 3) << 10);
            }
            1 => self.mask = val,
            3 => self.oam_addr = val,
            4 => {
                self.oam[self.oam_addr as usize] = val;
                self.oam_addr = self.oam_addr.wrapping_add(1);
            }
            5 => {
                if !self.w {
                    self.t = (self.t & 0xFFE0) | (val as u16 >> 3);
                    self.x = val & 7;
                } else {
                    self.t = (self.t & 0x8C1F) | ((val as u16 & 7) << 12) | ((val as u16 & 0xF8) << 2);
                }
                self.w = !self.w;
            }
            6 => {
                if !self.w {
                    self.t = (self.t & 0x80FF) | ((val as u16 & 0x3F) << 8);
                } else {
                    self.t = (self.t & 0xFF00) | val as u16;
                    self.v = self.t;
                }
                self.w = !self.w;
            }
            7 => {
                self.mem_write(self.v, val, cart);
                self.increment_v();
            }
            _ => {}
        }
    }

    fn increment_v(&mut self) {
        let step = if self.ctrl & 0x04 != 0 { 32 } else { 1 };
        self.v = self.v.wrapping_add(step) & 0x7FFF;
    }

    // ── Scroll helpers (loopy) ──────────────────────────────────────────

    fn inc_coarse_x(&mut self) {
        if self.v & 0x001F == 31 {
            self.v &= !0x001F;
            self.v ^= 0x0400;
        } else {
            self.v += 1;
        }
    }

    fn inc_y(&mut self) {
        if self.v & 0x7000 != 0x7000 {
            self.v += 0x1000;
        } else {
            self.v &= !0x7000;
            let mut y = (self.v & 0x03E0) >> 5;
            if y == 29 {
                y = 0;
                self.v ^= 0x0800;
            } else if y == 31 {
                y = 0;
            } else {
                y += 1;
            }
            self.v = (self.v & !0x03E0) | (y << 5);
        }
    }

    fn copy_x(&mut self) {
        self.v = (self.v & !0x041F) | (self.t & 0x041F);
    }

    fn copy_y(&mut self) {
        self.v = (self.v & !0x7BE0) | (self.t & 0x7BE0);
    }

    // ── Rendering ───────────────────────────────────────────────────────

    fn load_bg_shifters(&mut self) {
        self.bg_lo = (self.bg_lo & 0xFF00) | self.pat_lo as u16;
        self.bg_hi = (self.bg_hi & 0xFF00) | self.pat_hi as u16;
        self.at_lo = (self.at_lo & 0xFF00) | if self.at_bits & 1 != 0 { 0xFF } else { 0 };
        self.at_hi = (self.at_hi & 0xFF00) | if self.at_bits & 2 != 0 { 0xFF } else { 0 };
    }

    fn shift_bg(&mut self) {
        self.bg_lo <<= 1;
        self.bg_hi <<= 1;
        self.at_lo <<= 1;
        self.at_hi <<= 1;
    }

    fn bg_fetch(&mut self, cart: &Cart) {
        match (self.dot - 1) % 8 {
            0 => {
                self.load_bg_shifters();
                self.nt_byte = self.mem_read(0x2000 | (self.v & 0x0FFF), cart);
            }
            2 => {
                let v = self.v;
                let addr = 0x23C0 | (v & 0x0C00) | ((v >> 4) & 0x38) | ((v >> 2) & 0x07);
                let shift = ((v >> 4) & 4) | (v & 2);
                self.at_bits = (self.mem_read(addr, cart) >> shift) & 3;
            }
            4 => {
                let addr = self.bg_pattern_addr();
                self.pat_lo = self.mem_read(addr, cart);
            }
            6 => {
                let addr = self.bg_pattern_addr() + 8;
                self.pat_hi = self.mem_read(addr, cart);
            }
            7 => self.inc_coarse_x(),
            _ => {}
        }
    }

    fn bg_pattern_addr(&self) -> u16 {
        ((self.ctrl as u16 & 0x10) << 8) + self.nt_byte as u16 * 16 + ((self.v >> 12) & 7)
    }

    /// Selects the (up to eight) sprites on the next line and fetches
    /// their pattern bytes.
    fn evaluate_sprites(&mut self, cart: &Cart) {
        let line = self.scanline;
        let height = self.sprite_height();
        let mut count = 0;
        self.sp_zero_in_line = false;
        for i in 0..64 {
            let y = self.oam[i * 4] as u16;
            if line < y || line - y >= height {
                continue;
            }
            if count == 8 {
                self.status |= 0x20;
                break;
            }
            let tile = self.oam[i * 4 + 1] as u16;
            let attr = self.oam[i * 4 + 2];
            let mut row = line - y;
            if attr & 0x80 != 0 {
                row = height - 1 - row;
            }
            let addr = if height == 16 {
                let table = (tile & 1) * 0x1000;
                let mut t = tile & 0xFE;
                if row >= 8 {
                    t += 1;
                    row -= 8;
                }
                table + t * 16 + row
            } else {
                ((self.ctrl as u16 & 0x08) << 9) + tile * 16 + row
            };
            let mut lo = self.mem_read(addr, cart);
            let mut hi = self.mem_read(addr + 8, cart);
            if attr & 0x40 != 0 {
                lo = lo.reverse_bits();
                hi = hi.reverse_bits();
            }
            if i == 0 {
                self.sp_zero_in_line = true;
            }
            self.sp_lo[count] = lo;
            self.sp_hi[count] = hi;
            self.sp_attr[count] = attr;
            self.sp_x[count] = self.oam[i * 4 + 3];
            count += 1;
        }
        self.sp_count = count;
    }

    fn render_pixel(&mut self) {
        let x = (self.dot - 1) as usize;
        let mask = self.mask;

        let mut bg = 0u8;
        let mut bg_pal = 0u8;
        if mask & 0x08 != 0 && (x >= 8 || mask & 0x02 != 0) {
            let bit = 15 - self.x as u16;
            bg = (((self.bg_hi >> bit) & 1) << 1 | ((self.bg_lo >> bit) & 1)) as u8;
            bg_pal = (((self.at_hi >> bit) & 1) << 1 | ((self.at_lo >> bit) & 1)) as u8;
        }

        let mut sp = 0u8;
        let mut sp_pal = 0u8;
        let mut sp_behind = false;
        if mask & 0x10 != 0 && (x >= 8 || mask & 0x04 != 0) {
            for i in 0..self.sp_count {
                let off = x as i32 - self.sp_x[i] as i32;
                if !(0..8).contains(&off) {
                    continue;
                }
                let bit = 7 - off;
                let p = ((self.sp_hi[i] >> bit) & 1) << 1 | ((self.sp_lo[i] >> bit) & 1);
                if p == 0 {
                    continue;
                }
                if i == 0 && self.sp_zero_in_line && bg != 0 && x != 255 {
                    self.status |= 0x40;
                }
                sp = p;
                sp_pal = (self.sp_attr[i] & 3) + 4;
                sp_behind = self.sp_attr[i] & 0x20 != 0;
                break;
            }
        }

        let addr = match (bg, sp) {
            (0, 0) => 0,
            (0, _) => sp_pal * 4 + sp,
            (_, 0) => bg_pal * 4 + bg,
            _ if sp_behind => bg_pal * 4 + bg,
            _ => sp_pal * 4 + sp,
        };
        let colour = self.palette[Self::palette_index(addr as u16)];
        self.put_pixel(x, colour);
    }

    fn put_pixel(&mut self, x: usize, colour: u8) {
        let colour = if self.mask & 0x01 != 0 { colour & 0x30 } else { colour & 0x3F };
        let emphasis = (self.mask >> 5) as u16;
        self.frame[self.scanline as usize * WIDTH + x] = (emphasis << 6) | colour as u16;
    }

    /// Advances one PPU dot.
    pub fn tick(&mut self, cart: &mut Cart) {
        let line = self.scanline;
        let dot = self.dot;
        let visible = line < 240;
        let pre = line == PRE_RENDER;

        if self.rendering() && (visible || pre) {
            if (2..=257).contains(&dot) || (322..=337).contains(&dot) {
                self.shift_bg();
            }
            if (1..=256).contains(&dot) || (321..=336).contains(&dot) {
                self.bg_fetch(cart);
            }
            if dot == 256 {
                self.inc_y();
            }
            if dot == 257 {
                self.load_bg_shifters();
                self.copy_x();
                if visible {
                    self.evaluate_sprites(cart);
                } else {
                    self.sp_count = 0;
                    self.sp_zero_in_line = false;
                }
            }
            if pre && (280..=304).contains(&dot) {
                self.copy_y();
            }
            if dot == 260 {
                cart.scanline_clock();
            }
        } else if visible && dot == 257 {
            self.sp_count = 0;
            self.sp_zero_in_line = false;
        }

        if visible && (1..=256).contains(&dot) {
            if self.rendering() {
                self.render_pixel();
            } else {
                // With rendering off the PPU outputs the backdrop, or the
                // palette entry v points at if v is inside palette RAM.
                let addr = if self.v & 0x3F00 == 0x3F00 { self.v } else { 0x3F00 };
                let colour = self.palette[Self::palette_index(addr)];
                self.put_pixel((dot - 1) as usize, colour);
            }
        }

        if line == 241 && dot == 1 {
            if !self.suppress_vbl {
                self.status |= 0x80;
            }
            self.suppress_vbl = false;
        }
        if pre && dot == 1 {
            self.status &= !0xE0;
        }

        // Advance; on odd frames with rendering on, the pre-render line
        // skips its last dot.
        self.dot += 1;
        if pre && self.dot == 340 && self.odd_frame && self.rendering() {
            self.dot = 341;
        }
        if self.dot > 340 {
            self.dot = 0;
            self.scanline += 1;
            if self.scanline > PRE_RENDER {
                self.scanline = 0;
                self.odd_frame = !self.odd_frame;
                self.frame_done = true;
                self.output.copy_from_slice(&self.frame[..]);
            }
        }
    }
}
EOF_PPU_RS

cat <<'EOF_APU_RS' > /app/src/apu.rs
//! 2A03 APU: two pulse channels, triangle, noise, DMC, frame counter, the
//! nonlinear mixer, and a box-filter resampler to 44.1 kHz.

const LENGTH_TABLE: [u8; 32] = [
    10, 254, 20, 2, 40, 4, 80, 6, 160, 8, 60, 10, 14, 12, 26, 14, 12, 16, 24, 18, 48, 20, 96, 22,
    192, 24, 72, 26, 16, 28, 32, 30,
];

const DUTY: [[u8; 8]; 4] = [
    [0, 1, 0, 0, 0, 0, 0, 0],
    [0, 1, 1, 0, 0, 0, 0, 0],
    [0, 1, 1, 1, 1, 0, 0, 0],
    [1, 0, 0, 1, 1, 1, 1, 1],
];

const TRIANGLE: [u8; 32] = [
    15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11,
    12, 13, 14, 15,
];

/// Noise timer periods in CPU cycles (NTSC).
pub(crate) const NOISE_PERIOD: [u16; 16] =
    [4, 8, 16, 32, 64, 96, 128, 160, 202, 254, 380, 508, 762, 1016, 2034, 4068];

/// DMC output periods in CPU cycles (NTSC).
pub(crate) const DMC_RATE: [u16; 16] =
    [428, 380, 340, 320, 286, 254, 226, 214, 190, 160, 142, 128, 106, 84, 72, 54];

/// CPU clock is 236.25 MHz / 11 / 12 = 39375000 / 22 Hz. The resampler
/// steps a fixed-point phase by `SAMPLE_RATE * 22` per CPU cycle and emits
/// a sample each time it passes 39375000, which is exact.
pub const SAMPLE_RATE: u32 = 44_100;
const PHASE_STEP: u32 = SAMPLE_RATE * 22;
const PHASE_WRAP: u32 = 39_375_000;

#[derive(Clone, Copy, Default)]
pub(crate) struct Envelope {
    pub(crate) start: bool,
    pub(crate) looping: bool,
    pub(crate) constant: bool,
    pub(crate) volume: u8,
    pub(crate) divider: u8,
    pub(crate) decay: u8,
}

impl Envelope {
    fn write(&mut self, val: u8) {
        self.looping = val & 0x20 != 0;
        self.constant = val & 0x10 != 0;
        self.volume = val & 0x0F;
    }

    fn clock(&mut self) {
        if self.start {
            self.start = false;
            self.decay = 15;
            self.divider = self.volume;
        } else if self.divider == 0 {
            self.divider = self.volume;
            if self.decay > 0 {
                self.decay -= 1;
            } else if self.looping {
                self.decay = 15;
            }
        } else {
            self.divider -= 1;
        }
    }

    fn output(&self) -> u8 {
        if self.constant { self.volume } else { self.decay }
    }
}

#[derive(Clone, Copy, Default)]
pub(crate) struct Pulse {
    pub(crate) ones_complement: bool,
    pub(crate) enabled: bool,
    pub(crate) duty: u8,
    pub(crate) halt: bool,
    pub(crate) env: Envelope,
    pub(crate) sweep_enabled: bool,
    pub(crate) sweep_period: u8,
    pub(crate) sweep_negate: bool,
    pub(crate) sweep_shift: u8,
    pub(crate) sweep_reload: bool,
    pub(crate) sweep_divider: u8,
    pub(crate) period: u16,
    pub(crate) timer: u16,
    pub(crate) seq: u8,
    pub(crate) length: u8,
}

impl Pulse {
    fn write(&mut self, reg: u16, val: u8) {
        match reg & 3 {
            0 => {
                self.duty = val >> 6;
                self.halt = val & 0x20 != 0;
                self.env.write(val);
            }
            1 => {
                self.sweep_enabled = val & 0x80 != 0;
                self.sweep_period = (val >> 4) & 7;
                self.sweep_negate = val & 0x08 != 0;
                self.sweep_shift = val & 7;
                self.sweep_reload = true;
            }
            2 => self.period = (self.period & 0x700) | val as u16,
            _ => {
                self.period = (self.period & 0xFF) | ((val as u16 & 7) << 8);
                if self.enabled {
                    self.length = LENGTH_TABLE[(val >> 3) as usize];
                }
                self.seq = 0;
                self.env.start = true;
            }
        }
    }

    fn sweep_target(&self) -> u16 {
        let change = self.period >> self.sweep_shift;
        if self.sweep_negate {
            let sub = change + self.ones_complement as u16;
            self.period.saturating_sub(sub)
        } else {
            self.period + change
        }
    }

    fn muted(&self) -> bool {
        self.period < 8 || (!self.sweep_negate && self.sweep_target() > 0x7FF)
    }

    fn clock_timer(&mut self) {
        if self.timer == 0 {
            self.timer = self.period;
            self.seq = (self.seq + 1) & 7;
        } else {
            self.timer -= 1;
        }
    }

    fn clock_sweep(&mut self) {
        if self.sweep_divider == 0 && self.sweep_enabled && self.sweep_shift > 0 && !self.muted() {
            self.period = self.sweep_target();
        }
        if self.sweep_divider == 0 || self.sweep_reload {
            self.sweep_divider = self.sweep_period;
            self.sweep_reload = false;
        } else {
            self.sweep_divider -= 1;
        }
    }

    fn clock_length(&mut self) {
        if !self.halt && self.length > 0 {
            self.length -= 1;
        }
    }

    fn output(&self) -> u8 {
        if self.length == 0 || self.muted() || DUTY[self.duty as usize][self.seq as usize] == 0 {
            0
        } else {
            self.env.output()
        }
    }
}

#[derive(Clone, Copy, Default)]
pub(crate) struct Triangle {
    pub(crate) enabled: bool,
    pub(crate) control: bool,
    pub(crate) linear_load: u8,
    pub(crate) linear: u8,
    pub(crate) linear_reload: bool,
    pub(crate) period: u16,
    pub(crate) timer: u16,
    pub(crate) seq: u8,
    pub(crate) length: u8,
}

impl Triangle {
    fn write(&mut self, reg: u16, val: u8) {
        match reg & 3 {
            0 => {
                self.control = val & 0x80 != 0;
                self.linear_load = val & 0x7F;
            }
            1 => {}
            2 => self.period = (self.period & 0x700) | val as u16,
            _ => {
                self.period = (self.period & 0xFF) | ((val as u16 & 7) << 8);
                if self.enabled {
                    self.length = LENGTH_TABLE[(val >> 3) as usize];
                }
                self.linear_reload = true;
            }
        }
    }

    fn clock_timer(&mut self) {
        if self.timer == 0 {
            self.timer = self.period;
            if self.length > 0 && self.linear > 0 {
                self.seq = (self.seq + 1) & 31;
            }
        } else {
            self.timer -= 1;
        }
    }

    fn clock_linear(&mut self) {
        if self.linear_reload {
            self.linear = self.linear_load;
        } else if self.linear > 0 {
            self.linear -= 1;
        }
        if !self.control {
            self.linear_reload = false;
        }
    }

    fn clock_length(&mut self) {
        if !self.control && self.length > 0 {
            self.length -= 1;
        }
    }

    fn output(&self) -> u8 {
        TRIANGLE[self.seq as usize]
    }
}

#[derive(Clone, Copy)]
pub(crate) struct Noise {
    pub(crate) enabled: bool,
    pub(crate) halt: bool,
    pub(crate) env: Envelope,
    pub(crate) mode: bool,
    pub(crate) period: u16,
    pub(crate) timer: u16,
    pub(crate) lfsr: u16,
    pub(crate) length: u8,
}

impl Noise {
    fn write(&mut self, reg: u16, val: u8) {
        match reg & 3 {
            0 => {
                self.halt = val & 0x20 != 0;
                self.env.write(val);
            }
            1 => {}
            2 => {
                self.mode = val & 0x80 != 0;
                self.period = NOISE_PERIOD[(val & 0x0F) as usize];
            }
            _ => {
                if self.enabled {
                    self.length = LENGTH_TABLE[(val >> 3) as usize];
                }
                self.env.start = true;
            }
        }
    }

    fn clock_timer(&mut self) {
        if self.timer == 0 {
            self.timer = self.period - 1;
            let tap = if self.mode { 6 } else { 1 };
            let feedback = (self.lfsr ^ (self.lfsr >> tap)) & 1;
            self.lfsr = (self.lfsr >> 1) | (feedback << 14);
        } else {
            self.timer -= 1;
        }
    }

    fn clock_length(&mut self) {
        if !self.halt && self.length > 0 {
            self.length -= 1;
        }
    }

    fn output(&self) -> u8 {
        if self.length == 0 || self.lfsr & 1 != 0 { 0 } else { self.env.output() }
    }
}

#[derive(Clone, Copy)]
pub(crate) struct Dmc {
    pub(crate) irq_enabled: bool,
    pub(crate) looping: bool,
    pub(crate) period: u16,
    pub(crate) timer: u16,
    pub(crate) level: u8,
    pub(crate) sample_addr: u16,
    pub(crate) sample_len: u16,
    pub(crate) addr: u16,
    pub(crate) remaining: u16,
    pub(crate) shift: u8,
    pub(crate) bits: u8,
    pub(crate) silence: bool,
    pub(crate) buffer: Option<u8>,
    pub(crate) irq: bool,
}

impl Dmc {
    fn write(&mut self, reg: u16, val: u8) {
        match reg & 3 {
            0 => {
                self.irq_enabled = val & 0x80 != 0;
                if !self.irq_enabled {
                    self.irq = false;
                }
                self.looping = val & 0x40 != 0;
                self.period = DMC_RATE[(val & 0x0F) as usize];
            }
            1 => self.level = val & 0x7F,
            2 => self.sample_addr = 0xC000 | ((val as u16) << 6),
            _ => self.sample_len = ((val as u16) << 4) | 1,
        }
    }

    fn restart(&mut self) {
        self.addr = self.sample_addr;
        self.remaining = self.sample_len;
    }

    fn clock_timer(&mut self) {
        if self.timer > 0 {
            self.timer -= 1;
            return;
        }
        self.timer = self.period - 1;
        if !self.silence {
            if self.shift & 1 != 0 {
                if self.level <= 125 {
                    self.level += 2;
                }
            } else if self.level >= 2 {
                self.level -= 2;
            }
        }
        self.shift >>= 1;
        self.bits -= 1;
        if self.bits == 0 {
            self.bits = 8;
            match self.buffer.take() {
                Some(b) => {
                    self.silence = false;
                    self.shift = b;
                }
                None => self.silence = true,
            }
        }
    }
}

pub struct Apu {
    pub(crate) pulse1: Pulse,
    pub(crate) pulse2: Pulse,
    pub(crate) triangle: Triangle,
    pub(crate) noise: Noise,
    pub(crate) dmc: Dmc,

    pub(crate) five_step: bool,
    pub(crate) irq_inhibit: bool,
    pub(crate) frame_irq: bool,
    pub(crate) frame_cycle: u32,
    pub(crate) pending_reset: u8,

    pulse_table: [f32; 31],
    tnd_table: [f32; 203],
    pub(crate) phase: u32,
    pub(crate) acc: f32,
    pub(crate) acc_n: u32,
    pub(crate) hp_prev_in: f32,
    pub(crate) hp_prev_out: f32,
    pub samples: Vec<i16>,
}

impl Apu {
    pub fn new() -> Apu {
        let mut pulse_table = [0f32; 31];
        for (n, v) in pulse_table.iter_mut().enumerate().skip(1) {
            *v = 95.52 / (8128.0 / n as f32 + 100.0);
        }
        let mut tnd_table = [0f32; 203];
        for (n, v) in tnd_table.iter_mut().enumerate().skip(1) {
            *v = 163.67 / (24329.0 / n as f32 + 100.0);
        }
        Apu {
            pulse1: Pulse { ones_complement: true, ..Default::default() },
            pulse2: Pulse::default(),
            triangle: Triangle::default(),
            noise: Noise {
                enabled: false,
                halt: false,
                env: Envelope::default(),
                mode: false,
                period: NOISE_PERIOD[0],
                timer: 0,
                lfsr: 1,
                length: 0,
            },
            dmc: Dmc {
                irq_enabled: false,
                looping: false,
                period: DMC_RATE[0],
                timer: DMC_RATE[0] - 1,
                level: 0,
                sample_addr: 0xC000,
                sample_len: 1,
                addr: 0xC000,
                remaining: 0,
                shift: 0,
                bits: 8,
                silence: true,
                buffer: None,
                irq: false,
            },
            five_step: false,
            irq_inhibit: false,
            frame_irq: false,
            // Power-on behaves as if $4017 = $00 was written ~10 cycles
            // before the first instruction.
            frame_cycle: 10,
            pending_reset: 0,
            pulse_table,
            tnd_table,
            phase: 0,
            acc: 0.0,
            acc_n: 0,
            hp_prev_in: 0.0,
            hp_prev_out: 0.0,
            samples: Vec::with_capacity(4096),
        }
    }

    pub fn irq(&self) -> bool {
        self.frame_irq || self.dmc.irq
    }

    pub fn read_status(&mut self) -> u8 {
        let mut v = 0;
        if self.pulse1.length > 0 {
            v |= 0x01;
        }
        if self.pulse2.length > 0 {
            v |= 0x02;
        }
        if self.triangle.length > 0 {
            v |= 0x04;
        }
        if self.noise.length > 0 {
            v |= 0x08;
        }
        if self.dmc.remaining > 0 {
            v |= 0x10;
        }
        if self.frame_irq {
            v |= 0x40;
        }
        if self.dmc.irq {
            v |= 0x80;
        }
        self.frame_irq = false;
        v
    }

    pub fn write(&mut self, addr: u16, val: u8, cycle: u64) {
        match addr {
            0x4000..=0x4003 => self.pulse1.write(addr, val),
            0x4004..=0x4007 => self.pulse2.write(addr, val),
            0x4008..=0x400B => self.triangle.write(addr, val),
            0x400C..=0x400F => self.noise.write(addr, val),
            0x4010..=0x4013 => self.dmc.write(addr, val),
            0x4015 => {
                self.pulse1.enabled = val & 0x01 != 0;
                self.pulse2.enabled = val & 0x02 != 0;
                self.triangle.enabled = val & 0x04 != 0;
                self.noise.enabled = val & 0x08 != 0;
                if !self.pulse1.enabled {
                    self.pulse1.length = 0;
                }
                if !self.pulse2.enabled {
                    self.pulse2.length = 0;
                }
                if !self.triangle.enabled {
                    self.triangle.length = 0;
                }
                if !self.noise.enabled {
                    self.noise.length = 0;
                }
                self.dmc.irq = false;
                if val & 0x10 == 0 {
                    self.dmc.remaining = 0;
                } else if self.dmc.remaining == 0 {
                    self.dmc.restart();
                }
            }
            0x4017 => {
                self.five_step = val & 0x80 != 0;
                self.irq_inhibit = val & 0x40 != 0;
                if self.irq_inhibit {
                    self.frame_irq = false;
                }
                // The sequencer restarts 3 or 4 CPU cycles later depending
                // on which half of the APU cycle the write lands in.
                self.pending_reset = if cycle & 1 == 1 { 4 } else { 3 };
            }
            _ => {}
        }
    }

    /// Address the DMC wants to read, if its sample buffer is empty and
    /// bytes remain. The bus performs the read and stalls the CPU.
    pub fn dmc_fetch_addr(&self) -> Option<u16> {
        if self.dmc.buffer.is_none() && self.dmc.remaining > 0 { Some(self.dmc.addr) } else { None }
    }

    pub fn dmc_fill(&mut self, byte: u8) {
        let d = &mut self.dmc;
        d.buffer = Some(byte);
        d.addr = if d.addr == 0xFFFF { 0x8000 } else { d.addr + 1 };
        d.remaining -= 1;
        if d.remaining == 0 {
            if d.looping {
                d.restart();
            } else if d.irq_enabled {
                d.irq = true;
            }
        }
    }

    fn quarter_frame(&mut self) {
        self.pulse1.env.clock();
        self.pulse2.env.clock();
        self.noise.env.clock();
        self.triangle.clock_linear();
    }

    fn half_frame(&mut self) {
        self.pulse1.clock_length();
        self.pulse2.clock_length();
        self.triangle.clock_length();
        self.noise.clock_length();
        self.pulse1.clock_sweep();
        self.pulse2.clock_sweep();
    }

    fn clock_frame_counter(&mut self) {
        if self.pending_reset > 0 {
            self.pending_reset -= 1;
            if self.pending_reset == 0 {
                self.frame_cycle = 0;
                if self.five_step {
                    self.quarter_frame();
                    self.half_frame();
                }
                return;
            }
        }
        self.frame_cycle += 1;
        let irq_allowed = !self.five_step && !self.irq_inhibit;
        match self.frame_cycle {
            7457 | 22371 => self.quarter_frame(),
            14913 => {
                self.quarter_frame();
                self.half_frame();
            }
            29828 if irq_allowed => self.frame_irq = true,
            29829 if !self.five_step => {
                self.quarter_frame();
                self.half_frame();
                if irq_allowed {
                    self.frame_irq = true;
                }
            }
            29830 if !self.five_step => {
                if irq_allowed {
                    self.frame_irq = true;
                }
                self.frame_cycle = 0;
            }
            37281 => {
                self.quarter_frame();
                self.half_frame();
            }
            37282 => self.frame_cycle = 0,
            _ => {}
        }
    }

    /// Advances one CPU cycle. `cycle` is the CPU cycle count.
    pub fn clock(&mut self, cycle: u64) {
        self.clock_frame_counter();
        self.triangle.clock_timer();
        self.noise.clock_timer();
        self.dmc.clock_timer();
        if cycle & 1 == 0 {
            self.pulse1.clock_timer();
            self.pulse2.clock_timer();
        }
        self.mix();
    }

    fn mix(&mut self) {
        let p = (self.pulse1.output() + self.pulse2.output()) as usize;
        let tnd = 3 * self.triangle.output() as usize
            + 2 * self.noise.output() as usize
            + self.dmc.level as usize;
        self.acc += self.pulse_table[p] + self.tnd_table[tnd];
        self.acc_n += 1;

        self.phase += PHASE_STEP;
        if self.phase >= PHASE_WRAP {
            self.phase -= PHASE_WRAP;
            let x = self.acc / self.acc_n as f32;
            self.acc = 0.0;
            self.acc_n = 0;
            // First-order high-pass at ~90 Hz, as on the console's output.
            let y = x - self.hp_prev_in + 0.987_26 * self.hp_prev_out;
            self.hp_prev_in = x;
            self.hp_prev_out = y;
            let s = (y * 32767.0).clamp(-32768.0, 32767.0) as i16;
            if self.samples.len() < self.samples.capacity() {
                self.samples.push(s);
            }
        }
    }
}
EOF_APU_RS

cat <<'EOF_BUS_RS' > /app/src/bus.rs
use crate::apu::Apu;
use crate::cart::Cart;
use crate::ppu::Ppu;

pub struct Bus {
    pub(crate) ram: [u8; 2048],
    pub ppu: Ppu,
    pub apu: Apu,
    pub cart: Cart,
    pub cycles: u64,
    pub(crate) open_bus: u8,

    pub(crate) keys_p1: u8,
    pub(crate) keys_p2: u8,
    pub(crate) pad1_shift: u8,
    pub(crate) pad2_shift: u8,
    pub(crate) strobe: bool,

    pub(crate) nmi_line_prev: bool,
    pub nmi_pending: bool,
    pub nmi_poll: bool,
    pub irq_poll: bool,
}

impl Bus {
    pub fn new(cart: Cart) -> Bus {
        Bus {
            ram: [0; 2048],
            ppu: Ppu::new(),
            apu: Apu::new(),
            cart,
            cycles: 0,
            open_bus: 0,
            keys_p1: 0,
            keys_p2: 0,
            pad1_shift: 0,
            pad2_shift: 0,
            strobe: false,
            nmi_line_prev: false,
            nmi_pending: false,
            nmi_poll: false,
            irq_poll: false,
        }
    }

    pub fn set_keys(&mut self, keys: u8) {
        self.keys_p1 = keys;
        if self.strobe {
            self.pad1_shift = keys;
        }
    }

    pub fn set_keys_p2(&mut self, keys: u8) {
        self.keys_p2 = keys;
        if self.strobe {
            self.pad2_shift = keys;
        }
    }

    pub fn set_pads(&mut self, p1: u8, p2: u8) {
        self.keys_p1 = p1;
        self.keys_p2 = p2;
        if self.strobe {
            self.pad1_shift = p1;
            self.pad2_shift = p2;
        }
    }

    fn irq_line(&self) -> bool {
        self.apu.irq() || self.cart.irq()
    }

    fn clock(&mut self) {
        self.cycles += 1;
        for _ in 0..3 {
            self.ppu.tick(&mut self.cart);
            let line = self.ppu.nmi_line();
            if line && !self.nmi_line_prev {
                self.nmi_pending = true;
            }
            self.nmi_line_prev = line;
        }
        self.apu.clock(self.cycles);
    }

    pub fn tick(&mut self) {
        self.nmi_poll = self.nmi_pending;
        self.irq_poll = self.irq_line();
        self.clock();
        if let Some(addr) = self.apu.dmc_fetch_addr() {
            for _ in 0..3 {
                self.clock();
            }
            let byte = self.cart.cpu_read(addr).unwrap_or(self.open_bus);
            self.clock();
            self.apu.dmc_fill(byte);
        }
    }

    pub fn peek(&self, addr: u16) -> u8 {
        match addr {
            0x0000..=0x1FFF => self.ram[addr as usize & 0x7FF],
            0x4020..=0xFFFF => self.cart.cpu_read(addr).unwrap_or(0),
            _ => 0,
        }
    }

    pub fn read(&mut self, addr: u16) -> u8 {
        self.tick();
        let val = match addr {
            0x0000..=0x1FFF => self.ram[addr as usize & 0x7FF],
            0x2000..=0x3FFF => {
                let v = self.ppu.read_reg(addr, &self.cart);
                if self.ppu.take_nmi_cancel() {
                    self.nmi_pending = false;
                }
                v
            }
            0x4015 => self.apu.read_status() | (self.open_bus & 0x20),
            0x4016 => {
                if self.strobe {
                    self.pad1_shift = self.keys_p1;
                }
                let bit = self.pad1_shift & 1;
                if !self.strobe {
                    self.pad1_shift = (self.pad1_shift >> 1) | 0x80;
                }
                bit | (self.open_bus & 0xE0)
            }
            0x4017 => {
                if self.strobe {
                    self.pad2_shift = self.keys_p2;
                }
                let bit = self.pad2_shift & 1;
                if !self.strobe {
                    self.pad2_shift = (self.pad2_shift >> 1) | 0x80;
                }
                bit | (self.open_bus & 0xE0)
            }
            0x4000..=0x401F => self.open_bus,
            _ => self.cart.cpu_read(addr).unwrap_or(self.open_bus),
        };
        if addr != 0x4015 {
            self.open_bus = val;
        }
        val
    }

    pub fn write(&mut self, addr: u16, val: u8) {
        self.tick();
        self.open_bus = val;
        match addr {
            0x0000..=0x1FFF => self.ram[addr as usize & 0x7FF] = val,
            0x2000..=0x3FFF => self.ppu.write_reg(addr, val, &mut self.cart),
            0x4014 => self.oam_dma(val),
            0x4016 => {
                let prev = self.strobe;
                self.strobe = val & 1 != 0;
                if self.strobe || prev {
                    self.pad1_shift = self.keys_p1;
                    self.pad2_shift = self.keys_p2;
                }
            }
            0x4000..=0x4017 => self.apu.write(addr, val, self.cycles),
            0x4018..=0x401F => {}
            _ => self.cart.cpu_write(addr, val, self.cycles),
        }
    }

    fn oam_dma(&mut self, page: u8) {
        self.tick();
        if self.cycles & 1 == 1 {
            self.tick();
        }
        let base = (page as u16) << 8;
        for i in 0..256 {
            let b = self.read(base + i);
            self.write(0x2004, b);
        }
    }
}
EOF_BUS_RS

cat <<'EOF_CART_RS' > /app/src/cart.rs
//! Cartridge: iNES / NES 2.0 parsing and mappers 0-4.
//!
//! Every mapper is expressed as a set of bank offsets: four 8 KiB PRG
//! windows at $8000/$A000/$C000/$E000 and eight 1 KiB CHR windows across
//! PPU $0000-$1FFF. Register writes recompute the offsets, so reads are a
//! table lookup no matter the mapper.

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mirroring {
    Horizontal,
    Vertical,
    SingleLow,
    SingleHigh,
    FourScreen,
}

#[derive(Clone, Copy, Default)]
pub(crate) struct Mmc1 {
    pub(crate) shift: u8,
    pub(crate) count: u8,
    pub(crate) control: u8,
    pub(crate) chr0: u8,
    pub(crate) chr1: u8,
    pub(crate) prg: u8,
    pub(crate) last_write_cycle: u64,
}

#[derive(Clone, Copy, Default)]
pub(crate) struct Mmc3 {
    pub(crate) select: u8,
    pub(crate) regs: [u8; 8],
    pub(crate) irq_latch: u8,
    pub(crate) irq_counter: u8,
    pub(crate) irq_reload: bool,
    pub(crate) irq_enabled: bool,
    pub(crate) irq_pending: bool,
}

#[derive(Clone, Copy)]
pub(crate) enum Mapper {
    Nrom,
    Mmc1(Mmc1),
    Uxrom,
    Cnrom,
    Mmc3(Mmc3),
}

pub struct Cart {
    pub(crate) prg: Vec<u8>,
    pub(crate) chr: Vec<u8>,
    pub(crate) chr_is_ram: bool,
    pub(crate) prg_ram: Vec<u8>,
    pub(crate) prg_map: [usize; 4],
    pub(crate) chr_map: [usize; 8],
    pub(crate) mirroring: Mirroring,
    pub(crate) four_screen: bool,
    pub(crate) mapper: Mapper,
    pub(crate) rom_digest: u64,
}

impl Cart {
    /// Parses an iNES or NES 2.0 image. Returns `None` for malformed images
    /// and unsupported mappers.
    pub fn new(rom: &[u8]) -> Option<Cart> {
        if rom.len() < 16 || &rom[0..4] != b"NES\x1A" {
            return None;
        }
        let f6 = rom[6];
        let f7 = rom[7];
        let nes2 = f7 & 0x0C == 0x08;

        let (prg_units, chr_units, mapper_num) = if nes2 {
            let prg = rom[4] as usize | ((rom[9] as usize & 0x0F) << 8);
            let chr = rom[5] as usize | ((rom[9] as usize & 0xF0) << 4);
            let m = (f6 >> 4) as u16 | (f7 & 0xF0) as u16 | ((rom[8] as u16 & 0x0F) << 8);
            (prg, chr, m)
        } else {
            // Old dumps sometimes carry junk ("DiskDude!") in bytes 7-15;
            // ignore the upper mapper nibble when bytes 12-15 are not zero.
            let junk = rom[12..16].iter().any(|&b| b != 0);
            let hi = if junk { 0 } else { f7 & 0xF0 };
            (rom[4] as usize, rom[5] as usize, ((f6 >> 4) | hi) as u16)
        };

        let mut offset = 16;
        if f6 & 0x04 != 0 {
            offset += 512; // trainer
        }
        let prg_len = prg_units * 0x4000;
        let chr_len = chr_units * 0x2000;
        if prg_len == 0 || rom.len() < offset + prg_len {
            return None;
        }
        let prg = rom[offset..offset + prg_len].to_vec();
        offset += prg_len;
        let chr_is_ram = chr_len == 0;
        let chr = if chr_is_ram {
            let size = if nes2 {
                let shifts = [rom[11] & 0x0F, rom[11] >> 4];
                let total: usize = shifts
                    .iter()
                    .filter(|&&s| s != 0)
                    .map(|&s| 64usize << s)
                    .sum();
                if total == 0 { 0x2000 } else { total.max(0x2000) }
            } else {
                0x2000
            };
            vec![0; size]
        } else {
            let end = (offset + chr_len).min(rom.len());
            let mut c = rom[offset..end].to_vec();
            c.resize(chr_len, 0);
            c
        };

        // PRG RAM: NES 2.0 states its size; iNES 1.0 can't, so give 8 KiB.
        let prg_ram_len = if nes2 {
            [rom[10] & 0x0F, rom[10] >> 4]
                .iter()
                .filter(|&&s| s != 0)
                .map(|&s| 64usize << s)
                .sum()
        } else {
            0x2000
        };

        let four_screen = f6 & 0x08 != 0;
        let mirroring = if four_screen {
            Mirroring::FourScreen
        } else if f6 & 0x01 != 0 {
            Mirroring::Vertical
        } else {
            Mirroring::Horizontal
        };

        let mapper = match mapper_num {
            0 => Mapper::Nrom,
            1 => Mapper::Mmc1(Mmc1 { control: 0x0C, ..Default::default() }),
            2 => Mapper::Uxrom,
            3 => Mapper::Cnrom,
            4 => Mapper::Mmc3(Mmc3::default()),
            _ => return None,
        };

        let mut h: u64 = 0xcbf29ce484222325;
        for &b in &prg {
            h ^= b as u64;
            h = h.wrapping_mul(0x100000001b3);
        }
        if !chr_is_ram {
            for &b in &chr {
                h ^= b as u64;
                h = h.wrapping_mul(0x100000001b3);
            }
        }
        for &meta in &[
            mapper_num as u64,
            prg_ram_len as u64,
            chr.len() as u64,
            chr_is_ram as u64,
            four_screen as u64,
        ] {
            for b in meta.to_le_bytes() {
                h ^= b as u64;
                h = h.wrapping_mul(0x100000001b3);
            }
        }
        let mut cart = Cart {
            prg,
            chr,
            chr_is_ram,
            prg_ram: vec![0; prg_ram_len],
            prg_map: [0; 4],
            chr_map: [0; 8],
            mirroring,
            four_screen,
            mapper,
            rom_digest: h,
        };
        // Discrete boards power on with every bank register at zero.
        cart.update_banks(0);
        Some(cart)
    }

    fn prg_banks_8k(&self) -> usize {
        self.prg.len() / 0x2000
    }

    fn chr_banks_1k(&self) -> usize {
        (self.chr.len() / 0x400).max(1)
    }

    fn set_prg_8k(&mut self, slot: usize, bank: usize) {
        self.prg_map[slot] = (bank % self.prg_banks_8k()) * 0x2000;
    }

    fn set_prg_16k(&mut self, slot: usize, bank: usize) {
        self.set_prg_8k(slot * 2, bank * 2);
        self.set_prg_8k(slot * 2 + 1, bank * 2 + 1);
    }

    fn set_chr_1k(&mut self, slot: usize, bank: usize) {
        self.chr_map[slot] = (bank % self.chr_banks_1k()) * 0x400;
    }

    fn set_chr_4k(&mut self, slot: usize, bank: usize) {
        for i in 0..4 {
            self.set_chr_1k(slot * 4 + i, bank * 4 + i);
        }
    }

    fn set_chr_8k(&mut self, bank: usize) {
        for i in 0..8 {
            self.set_chr_1k(i, bank * 8 + i);
        }
    }

    /// Recomputes bank offsets from the mapper's registers. `discrete` is
    /// the last value latched by a discrete-logic board (UxROM, CNROM).
    fn update_banks(&mut self, discrete: u8) {
        let last16 = self.prg.len() / 0x4000 - 1;
        match &self.mapper {
            Mapper::Nrom => {
                self.set_prg_16k(0, 0);
                self.set_prg_16k(1, 1);
                self.set_chr_8k(0);
            }
            Mapper::Uxrom => {
                self.set_prg_16k(0, discrete as usize);
                self.set_prg_16k(1, last16);
                self.set_chr_8k(0);
            }
            Mapper::Cnrom => {
                self.set_prg_16k(0, 0);
                self.set_prg_16k(1, 1);
                self.set_chr_8k(discrete as usize);
            }
            Mapper::Mmc1(m) => {
                let (control, chr0, chr1, prg) = (m.control, m.chr0, m.chr1, m.prg);
                self.mirroring = match control & 3 {
                    0 => Mirroring::SingleLow,
                    1 => Mirroring::SingleHigh,
                    2 => Mirroring::Vertical,
                    _ => Mirroring::Horizontal,
                };
                // SUROM: CHR register bit 4 selects the 256 KiB PRG half.
                let outer = if self.prg.len() > 0x40000 { chr0 as usize & 0x10 } else { 0 };
                let bank = (prg as usize & 0x0F) | outer;
                match (control >> 2) & 3 {
                    0 | 1 => {
                        self.set_prg_16k(0, bank & !1);
                        self.set_prg_16k(1, bank | 1);
                    }
                    2 => {
                        self.set_prg_16k(0, outer);
                        self.set_prg_16k(1, bank);
                    }
                    _ => {
                        self.set_prg_16k(0, bank);
                        self.set_prg_16k(1, (last16 & 0x0F) | outer);
                    }
                }
                if control & 0x10 == 0 {
                    self.set_chr_8k(chr0 as usize >> 1);
                } else {
                    self.set_chr_4k(0, chr0 as usize);
                    self.set_chr_4k(1, chr1 as usize);
                }
            }
            Mapper::Mmc3(m) => {
                let r = m.regs;
                let prg_mode = m.select & 0x40 != 0;
                let chr_inv = m.select & 0x80 != 0;
                let second_last = self.prg_banks_8k() - 2;
                let last = self.prg_banks_8k() - 1;
                if prg_mode {
                    self.set_prg_8k(0, second_last);
                    self.set_prg_8k(2, r[6] as usize);
                } else {
                    self.set_prg_8k(0, r[6] as usize);
                    self.set_prg_8k(2, second_last);
                }
                self.set_prg_8k(1, r[7] as usize);
                self.set_prg_8k(3, last);
                let (two_k, one_k) = if chr_inv { (4, 0) } else { (0, 4) };
                self.set_chr_1k(two_k, r[0] as usize & 0xFE);
                self.set_chr_1k(two_k + 1, r[0] as usize | 1);
                self.set_chr_1k(two_k + 2, r[1] as usize & 0xFE);
                self.set_chr_1k(two_k + 3, r[1] as usize | 1);
                for i in 0..4 {
                    self.set_chr_1k(one_k + i, r[2 + i] as usize);
                }
            }
        }
    }

    /// CPU read from $4020-$FFFF. `None` means nothing drives the bus.
    pub fn cpu_read(&self, addr: u16) -> Option<u8> {
        match addr {
            0x8000..=0xFFFF => {
                let slot = (addr as usize >> 13) & 3;
                Some(self.prg[self.prg_map[slot] + (addr as usize & 0x1FFF)])
            }
            0x6000..=0x7FFF if !self.prg_ram.is_empty() => {
                Some(self.prg_ram[self.prg_ram_offset(addr)])
            }
            _ => None,
        }
    }

    /// CPU write to $4020-$FFFF. `cycle` is the CPU cycle count, used by
    /// MMC1 to ignore writes on consecutive cycles.
    pub fn cpu_write(&mut self, addr: u16, val: u8, cycle: u64) {
        if (0x6000..0x8000).contains(&addr) {
            if !self.prg_ram.is_empty() {
                let off = self.prg_ram_offset(addr);
                self.prg_ram[off] = val;
            }
            return;
        }
        if addr < 0x8000 {
            return;
        }
        let mut discrete = 0;
        match &mut self.mapper {
            Mapper::Nrom => return,
            Mapper::Uxrom | Mapper::Cnrom => discrete = val,
            Mapper::Mmc1(m) => {
                let consecutive = cycle == m.last_write_cycle + 1;
                m.last_write_cycle = cycle;
                if consecutive {
                    return;
                }
                if val & 0x80 != 0 {
                    m.shift = 0;
                    m.count = 0;
                    m.control |= 0x0C;
                } else {
                    m.shift |= (val & 1) << m.count;
                    m.count += 1;
                    if m.count == 5 {
                        let v = m.shift;
                        match (addr >> 13) & 3 {
                            0 => m.control = v,
                            1 => m.chr0 = v,
                            2 => m.chr1 = v,
                            _ => m.prg = v,
                        }
                        m.shift = 0;
                        m.count = 0;
                    }
                }
            }
            Mapper::Mmc3(m) => match (addr >> 13 & 3, addr & 1) {
                (0, 0) => m.select = val,
                (0, _) => m.regs[(m.select & 7) as usize] = val,
                (1, 0) => {
                    if !self.four_screen {
                        self.mirroring =
                            if val & 1 == 0 { Mirroring::Vertical } else { Mirroring::Horizontal };
                    }
                }
                (1, _) => {} // PRG RAM protect: not emulated, RAM always enabled
                (2, 0) => m.irq_latch = val,
                (2, _) => {
                    m.irq_counter = 0;
                    m.irq_reload = true;
                }
                (_, 0) => {
                    m.irq_enabled = false;
                    m.irq_pending = false;
                }
                _ => m.irq_enabled = true,
            },
        }
        self.update_banks(discrete);
    }

    pub fn chr_read(&self, addr: u16) -> u8 {
        let a = addr as usize & 0x1FFF;
        self.chr[(self.chr_map[a >> 10] + (a & 0x3FF)) % self.chr.len()]
    }

    pub fn chr_write(&mut self, addr: u16, val: u8) {
        if self.chr_is_ram {
            let a = addr as usize & 0x1FFF;
            let len = self.chr.len();
            self.chr[(self.chr_map[a >> 10] + (a & 0x3FF)) % len] = val;
        }
    }

    /// Maps a PPU nametable address ($2000-$3EFF) to an offset in the
    /// PPU's 4 KiB nametable memory (the upper 2 KiB is only used by
    /// four-screen boards).
    pub fn nt_index(&self, addr: u16) -> usize {
        let a = addr as usize & 0x0FFF;
        let table = a >> 10;
        let off = a & 0x3FF;
        let page = match self.mirroring {
            Mirroring::Horizontal => table >> 1,
            Mirroring::Vertical => table & 1,
            Mirroring::SingleLow => 0,
            Mirroring::SingleHigh => 1,
            Mirroring::FourScreen => table,
        };
        page * 0x400 + off
    }

    /// Called once per rendered scanline (dot 260) while rendering is on.
    /// Approximates the MMC3's PPU A12 edge counter.
    pub fn scanline_clock(&mut self) {
        if let Mapper::Mmc3(m) = &mut self.mapper {
            if m.irq_counter == 0 || m.irq_reload {
                m.irq_counter = m.irq_latch;
                m.irq_reload = false;
            } else {
                m.irq_counter -= 1;
            }
            if m.irq_counter == 0 && m.irq_enabled {
                m.irq_pending = true;
            }
        }
    }

    pub fn irq(&self) -> bool {
        matches!(&self.mapper, Mapper::Mmc3(m) if m.irq_pending)
    }

    pub fn mapper_number(&self) -> u16 {
        match &self.mapper {
            Mapper::Nrom => 0,
            Mapper::Mmc1(_) => 1,
            Mapper::Uxrom => 2,
            Mapper::Cnrom => 3,
            Mapper::Mmc3(_) => 4,
        }
    }

    pub fn rom_hash(&self) -> u64 {
        self.rom_digest
    }

    fn prg_ram_offset(&self, addr: u16) -> usize {
        let within = (addr as usize - 0x6000) & 0x1FFF;
        if let Mapper::Mmc1(m) = &self.mapper {
            if self.prg_ram.len() >= 0x8000 && self.prg.len() <= 0x40000 {
                let chr_b = if m.control & 0x10 == 0 { m.chr0 & !1 } else { m.chr0 };
                let bank = ((chr_b >> 2) & 3) as usize;
                return (bank * 0x2000 + within) % self.prg_ram.len();
            }
        }
        within % self.prg_ram.len()
    }
}
EOF_CART_RS

cat <<'EOF_STATE_RS' > /app/src/state.rs
use crate::apu::{Apu, Dmc, Envelope, Noise, Pulse, Triangle, DMC_RATE, NOISE_PERIOD};
use crate::cart::{Mapper, Mirroring, Mmc1, Mmc3};
use crate::cpu::Interrupt;
use crate::{Nes, PIXELS};

const MAGIC: &[u8; 4] = b"NSST";
const VERSION: u16 = 1;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum StateError {
    BadMagic,
    UnsupportedVersion,
    Truncated,
    ChecksumMismatch,
    RomMismatch,
    InvalidState,
}

pub(crate) fn crc32_ieee(bytes: &[u8]) -> u32 {
    let mut crc: u32 = 0xFFFF_FFFF;
    for &b in bytes {
        crc ^= b as u32;
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    !crc
}

struct Writer {
    buf: Vec<u8>,
}

impl Writer {
    fn u8(&mut self, v: u8) {
        self.buf.push(v);
    }
    fn bool(&mut self, v: bool) {
        self.buf.push(v as u8);
    }
    fn u16(&mut self, v: u16) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }
    fn u32(&mut self, v: u32) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }
    fn u64(&mut self, v: u64) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }
    fn f32(&mut self, v: f32) {
        self.buf.extend_from_slice(&v.to_bits().to_le_bytes());
    }
    fn bytes(&mut self, b: &[u8]) {
        self.buf.extend_from_slice(b);
    }
}

struct Reader<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self { data, pos: 0 }
    }
    fn u8(&mut self) -> Result<u8, StateError> {
        if self.pos >= self.data.len() {
            return Err(StateError::InvalidState);
        }
        let v = self.data[self.pos];
        self.pos += 1;
        Ok(v)
    }
    fn bool(&mut self) -> Result<bool, StateError> {
        match self.u8()? {
            0 => Ok(false),
            1 => Ok(true),
            _ => Err(StateError::InvalidState),
        }
    }
    fn u16(&mut self) -> Result<u16, StateError> {
        if self.pos + 2 > self.data.len() {
            return Err(StateError::InvalidState);
        }
        let v = u16::from_le_bytes([self.data[self.pos], self.data[self.pos + 1]]);
        self.pos += 2;
        Ok(v)
    }
    fn u32(&mut self) -> Result<u32, StateError> {
        if self.pos + 4 > self.data.len() {
            return Err(StateError::InvalidState);
        }
        let b = &self.data[self.pos..self.pos + 4];
        self.pos += 4;
        Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }
    fn u64(&mut self) -> Result<u64, StateError> {
        if self.pos + 8 > self.data.len() {
            return Err(StateError::InvalidState);
        }
        let b = &self.data[self.pos..self.pos + 8];
        self.pos += 8;
        Ok(u64::from_le_bytes([b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]]))
    }
    fn f32(&mut self) -> Result<f32, StateError> {
        let bits = self.u32()?;
        let v = f32::from_bits(bits);
        if !v.is_finite() {
            return Err(StateError::InvalidState);
        }
        Ok(v)
    }
    fn slice(&mut self, len: usize) -> Result<&'a [u8], StateError> {
        if self.pos + len > self.data.len() {
            return Err(StateError::InvalidState);
        }
        let s = &self.data[self.pos..self.pos + len];
        self.pos += len;
        Ok(s)
    }
}

fn write_env(w: &mut Writer, e: &Envelope) {
    w.bool(e.start);
    w.bool(e.looping);
    w.bool(e.constant);
    w.u8(e.volume);
    w.u8(e.divider);
    w.u8(e.decay);
}

fn read_env(r: &mut Reader) -> Result<Envelope, StateError> {
    let e = Envelope {
        start: r.bool()?,
        looping: r.bool()?,
        constant: r.bool()?,
        volume: r.u8()?,
        divider: r.u8()?,
        decay: r.u8()?,
    };
    if e.volume > 15 || e.decay > 15 || e.divider > 15 {
        return Err(StateError::InvalidState);
    }
    Ok(e)
}

fn write_pulse(w: &mut Writer, p: &Pulse) {
    w.bool(p.ones_complement);
    w.bool(p.enabled);
    w.u8(p.duty);
    w.bool(p.halt);
    write_env(w, &p.env);
    w.bool(p.sweep_enabled);
    w.u8(p.sweep_period);
    w.bool(p.sweep_negate);
    w.u8(p.sweep_shift);
    w.bool(p.sweep_reload);
    w.u8(p.sweep_divider);
    w.u16(p.period);
    w.u16(p.timer);
    w.u8(p.seq);
    w.u8(p.length);
}

fn read_pulse(r: &mut Reader, expected_ones_comp: bool) -> Result<Pulse, StateError> {
    let p = Pulse {
        ones_complement: r.bool()?,
        enabled: r.bool()?,
        duty: r.u8()?,
        halt: r.bool()?,
        env: read_env(r)?,
        sweep_enabled: r.bool()?,
        sweep_period: r.u8()?,
        sweep_negate: r.bool()?,
        sweep_shift: r.u8()?,
        sweep_reload: r.bool()?,
        sweep_divider: r.u8()?,
        period: r.u16()?,
        timer: r.u16()?,
        seq: r.u8()?,
        length: r.u8()?,
    };
    if p.ones_complement != expected_ones_comp
        || p.duty > 3
        || p.sweep_period > 7
        || p.sweep_shift > 7
        || p.sweep_divider > 7
        || p.period > 0x7FF
        || p.timer > 0x7FF
        || p.seq > 7
    {
        return Err(StateError::InvalidState);
    }
    Ok(p)
}

pub(crate) fn encode_core_into(nes: &Nes, buf: &mut Vec<u8>) {
    buf.clear();
    let mut w = Writer { buf: std::mem::take(buf) };

    // CPU
    w.u8(nes.cpu.a);
    w.u8(nes.cpu.x);
    w.u8(nes.cpu.y);
    w.u8(nes.cpu.s);
    w.u8(nes.cpu.p);
    w.u16(nes.cpu.pc);
    w.u8(match nes.cpu.pending {
        Interrupt::None => 0,
        Interrupt::Nmi => 1,
        Interrupt::Irq => 2,
    });
    w.bool(nes.cpu.jammed);

    // Bus
    w.bytes(&nes.bus.ram);
    w.u64(nes.bus.cycles);
    w.u8(nes.bus.open_bus);
    w.u8(nes.bus.keys_p1);
    w.u8(nes.bus.keys_p2);
    w.u8(nes.bus.pad1_shift);
    w.u8(nes.bus.pad2_shift);
    w.bool(nes.bus.strobe);
    w.bool(nes.bus.nmi_line_prev);
    w.bool(nes.bus.nmi_pending);
    w.bool(nes.bus.nmi_poll);
    w.bool(nes.bus.irq_poll);

    // PPU registers + RAM (no 120K pixel buffers)
    let ppu = &nes.bus.ppu;
    w.u8(ppu.ctrl);
    w.u8(ppu.mask);
    w.u8(ppu.status);
    w.u8(ppu.oam_addr);
    w.bytes(&ppu.oam);
    w.bytes(&ppu.vram);
    w.bytes(&ppu.palette);
    w.u16(ppu.v);
    w.u16(ppu.t);
    w.u8(ppu.x);
    w.bool(ppu.w);
    w.u8(ppu.read_buffer);
    w.u8(ppu.io_latch);
    w.u16(ppu.scanline);
    w.u16(ppu.dot);
    w.bool(ppu.odd_frame);
    w.bool(ppu.suppress_vbl);
    w.bool(ppu.nmi_cancel);
    w.bool(ppu.frame_done);
    w.u8(ppu.nt_byte);
    w.u8(ppu.at_bits);
    w.u8(ppu.pat_lo);
    w.u8(ppu.pat_hi);
    w.u16(ppu.bg_lo);
    w.u16(ppu.bg_hi);
    w.u16(ppu.at_lo);
    w.u16(ppu.at_hi);
    w.u8(ppu.sp_count as u8);
    w.bytes(&ppu.sp_lo);
    w.bytes(&ppu.sp_hi);
    w.bytes(&ppu.sp_attr);
    w.bytes(&ppu.sp_x);
    w.bool(ppu.sp_zero_in_line);

    // APU
    let apu: &Apu = &nes.bus.apu;
    write_pulse(&mut w, &apu.pulse1);
    write_pulse(&mut w, &apu.pulse2);

    let tri = &apu.triangle;
    w.bool(tri.enabled);
    w.bool(tri.control);
    w.u8(tri.linear_load);
    w.u8(tri.linear);
    w.bool(tri.linear_reload);
    w.u16(tri.period);
    w.u16(tri.timer);
    w.u8(tri.seq);
    w.u8(tri.length);

    let nz = &apu.noise;
    w.bool(nz.enabled);
    w.bool(nz.halt);
    write_env(&mut w, &nz.env);
    w.bool(nz.mode);
    w.u16(nz.period);
    w.u16(nz.timer);
    w.u16(nz.lfsr);
    w.u8(nz.length);

    let dmc = &apu.dmc;
    w.bool(dmc.irq_enabled);
    w.bool(dmc.looping);
    w.u16(dmc.period);
    w.u16(dmc.timer);
    w.u8(dmc.level);
    w.u16(dmc.sample_addr);
    w.u16(dmc.sample_len);
    w.u16(dmc.addr);
    w.u16(dmc.remaining);
    w.u8(dmc.shift);
    w.u8(dmc.bits);
    w.bool(dmc.silence);
    match dmc.buffer {
        Some(b) => {
            w.bool(true);
            w.u8(b);
        }
        None => {
            w.bool(false);
            w.u8(0);
        }
    }
    w.bool(dmc.irq);

    w.bool(apu.five_step);
    w.bool(apu.irq_inhibit);
    w.bool(apu.frame_irq);
    w.u32(apu.frame_cycle);
    w.u8(apu.pending_reset);
    w.u32(apu.phase);
    w.f32(apu.acc);
    w.u32(apu.acc_n);
    w.f32(apu.hp_prev_in);
    w.f32(apu.hp_prev_out);

    // Cart
    let cart = &nes.bus.cart;
    w.u8(match cart.mirroring {
        Mirroring::Horizontal => 0,
        Mirroring::Vertical => 1,
        Mirroring::SingleLow => 2,
        Mirroring::SingleHigh => 3,
        Mirroring::FourScreen => 4,
    });
    for &m in &cart.prg_map {
        w.u32(m as u32);
    }
    for &c in &cart.chr_map {
        w.u32(c as u32);
    }
    match &cart.mapper {
        Mapper::Nrom => w.u8(0),
        Mapper::Mmc1(m) => {
            w.u8(1);
            w.u8(m.shift);
            w.u8(m.count);
            w.u8(m.control);
            w.u8(m.chr0);
            w.u8(m.chr1);
            w.u8(m.prg);
            w.u64(m.last_write_cycle);
        }
        Mapper::Uxrom => w.u8(2),
        Mapper::Cnrom => w.u8(3),
        Mapper::Mmc3(m) => {
            w.u8(4);
            w.u8(m.select);
            w.bytes(&m.regs);
            w.u8(m.irq_latch);
            w.u8(m.irq_counter);
            w.bool(m.irq_reload);
            w.bool(m.irq_enabled);
            w.bool(m.irq_pending);
        }
    }
    w.u32(cart.prg_ram.len() as u32);
    w.bytes(&cart.prg_ram);
    if cart.chr_is_ram {
        w.u32(cart.chr.len() as u32);
        w.bytes(&cart.chr);
    } else {
        w.u32(0);
    }

    *buf = w.buf;
}

pub(crate) fn decode_core_checked(
    nes: &mut Nes,
    bytes: &[u8],
    expect_exact_end: bool,
) -> Result<usize, StateError> {
    let mut r = Reader::new(bytes);

    let cpu_a = r.u8()?;
    let cpu_x = r.u8()?;
    let cpu_y = r.u8()?;
    let cpu_s = r.u8()?;
    let cpu_p = r.u8()?;
    let cpu_pc = r.u16()?;
    let cpu_pending = match r.u8()? {
        0 => Interrupt::None,
        1 => Interrupt::Nmi,
        2 => Interrupt::Irq,
        _ => return Err(StateError::InvalidState),
    };
    let cpu_jammed = r.bool()?;

    let mut bus_ram = [0u8; 2048];
    bus_ram.copy_from_slice(r.slice(2048)?);
    let bus_cycles = r.u64()?;
    let bus_open = r.u8()?;
    let keys_p1 = r.u8()?;
    let keys_p2 = r.u8()?;
    let pad1_shift = r.u8()?;
    let pad2_shift = r.u8()?;
    let strobe = r.bool()?;
    let nmi_line_prev = r.bool()?;
    let nmi_pending = r.bool()?;
    let nmi_poll = r.bool()?;
    let irq_poll = r.bool()?;

    let ppu_ctrl = r.u8()?;
    let ppu_mask = r.u8()?;
    let ppu_status = r.u8()?;
    let ppu_oam_addr = r.u8()?;
    let mut ppu_oam = [0u8; 256];
    ppu_oam.copy_from_slice(r.slice(256)?);
    let mut ppu_vram = [0u8; 4096];
    ppu_vram.copy_from_slice(r.slice(4096)?);
    let mut ppu_pal = [0u8; 32];
    ppu_pal.copy_from_slice(r.slice(32)?);
    let ppu_v = r.u16()?;
    let ppu_t = r.u16()?;
    let ppu_x = r.u8()?;
    let ppu_w = r.bool()?;
    let ppu_rbuf = r.u8()?;
    let ppu_iol = r.u8()?;
    let ppu_scanline = r.u16()?;
    let ppu_dot = r.u16()?;
    let ppu_odd = r.bool()?;
    let ppu_sup = r.bool()?;
    let ppu_ncan = r.bool()?;
    let ppu_fdone = r.bool()?;
    let ppu_nt = r.u8()?;
    let ppu_at = r.u8()?;
    let ppu_plo = r.u8()?;
    let ppu_phi = r.u8()?;
    let ppu_bg_lo = r.u16()?;
    let ppu_bg_hi = r.u16()?;
    let ppu_at_lo = r.u16()?;
    let ppu_at_hi = r.u16()?;
    let ppu_sp_cnt = r.u8()? as usize;
    if ppu_scanline > 261 || ppu_dot > 340 || ppu_x > 7 || ppu_v > 0x7FFF || ppu_t > 0x7FFF || ppu_sp_cnt > 8 {
        return Err(StateError::InvalidState);
    }
    let mut sp_lo = [0u8; 8];
    sp_lo.copy_from_slice(r.slice(8)?);
    let mut sp_hi = [0u8; 8];
    sp_hi.copy_from_slice(r.slice(8)?);
    let mut sp_attr = [0u8; 8];
    sp_attr.copy_from_slice(r.slice(8)?);
    let mut sp_x = [0u8; 8];
    sp_x.copy_from_slice(r.slice(8)?);
    let sp_zero = r.bool()?;

    let pulse1 = read_pulse(&mut r, true)?;
    let pulse2 = read_pulse(&mut r, false)?;

    let tri = Triangle {
        enabled: r.bool()?,
        control: r.bool()?,
        linear_load: r.u8()?,
        linear: r.u8()?,
        linear_reload: r.bool()?,
        period: r.u16()?,
        timer: r.u16()?,
        seq: r.u8()?,
        length: r.u8()?,
    };
    if tri.linear_load > 0x7F || tri.linear > 0x7F || tri.period > 0x7FF || tri.timer > 0x7FF || tri.seq > 31 {
        return Err(StateError::InvalidState);
    }

    let nz = Noise {
        enabled: r.bool()?,
        halt: r.bool()?,
        env: read_env(&mut r)?,
        mode: r.bool()?,
        period: r.u16()?,
        timer: r.u16()?,
        lfsr: r.u16()?,
        length: r.u8()?,
    };
    if !NOISE_PERIOD.contains(&nz.period) || nz.timer > nz.period || nz.lfsr == 0 || nz.lfsr > 0x7FFF {
        return Err(StateError::InvalidState);
    }

    let dmc_irq_en = r.bool()?;
    let dmc_loop = r.bool()?;
    let dmc_period = r.u16()?;
    let dmc_timer = r.u16()?;
    let dmc_level = r.u8()?;
    let dmc_saddr = r.u16()?;
    let dmc_slen = r.u16()?;
    let dmc_addr = r.u16()?;
    let dmc_rem = r.u16()?;
    let dmc_shift = r.u8()?;
    let dmc_bits = r.u8()?;
    let dmc_sil = r.bool()?;
    let has_buf = r.bool()?;
    let buf_val = r.u8()?;
    let dmc_irq = r.bool()?;
    if !DMC_RATE.contains(&dmc_period)
        || dmc_timer > dmc_period
        || dmc_level > 127
        || dmc_saddr < 0xC000
        || dmc_addr < 0x8000
        || !(1..=8).contains(&dmc_bits)
    {
        return Err(StateError::InvalidState);
    }
    let dmc = Dmc {
        irq_enabled: dmc_irq_en,
        looping: dmc_loop,
        period: dmc_period,
        timer: dmc_timer,
        level: dmc_level,
        sample_addr: dmc_saddr,
        sample_len: dmc_slen,
        addr: dmc_addr,
        remaining: dmc_rem,
        shift: dmc_shift,
        bits: dmc_bits,
        silence: dmc_sil,
        buffer: if has_buf { Some(buf_val) } else { None },
        irq: dmc_irq,
    };

    let five_step = r.bool()?;
    let irq_inhibit = r.bool()?;
    let frame_irq = r.bool()?;
    let frame_cycle = r.u32()?;
    let pending_reset = r.u8()?;
    let phase = r.u32()?;
    let acc = r.f32()?;
    let acc_n = r.u32()?;
    let hp_prev_in = r.f32()?;
    let hp_prev_out = r.f32()?;
    if phase >= 39_375_000 || pending_reset > 8 {
        return Err(StateError::InvalidState);
    }

    let mirroring = match r.u8()? {
        0 => Mirroring::Horizontal,
        1 => Mirroring::Vertical,
        2 => Mirroring::SingleLow,
        3 => Mirroring::SingleHigh,
        4 => Mirroring::FourScreen,
        _ => return Err(StateError::InvalidState),
    };
    if nes.bus.cart.four_screen && mirroring != Mirroring::FourScreen {
        return Err(StateError::InvalidState);
    }

    let prg_len = nes.bus.cart.prg.len();
    let chr_len = nes.bus.cart.chr.len();
    let mut prg_map = [0usize; 4];
    for slot in &mut prg_map {
        let off = r.u32()? as usize;
        if off % 0x2000 != 0 || off + 0x2000 > prg_len {
            return Err(StateError::InvalidState);
        }
        *slot = off;
    }
    let mut chr_map = [0usize; 8];
    for slot in &mut chr_map {
        let off = r.u32()? as usize;
        if off % 0x400 != 0 || off + 0x400 > chr_len {
            return Err(StateError::InvalidState);
        }
        *slot = off;
    }

    let mtag = r.u8()?;
    if mtag as u16 != nes.bus.cart.mapper_number() {
        return Err(StateError::InvalidState);
    }
    let new_mapper = match mtag {
        0 => Mapper::Nrom,
        1 => {
            let m = Mmc1 {
                shift: r.u8()?,
                count: r.u8()?,
                control: r.u8()?,
                chr0: r.u8()?,
                chr1: r.u8()?,
                prg: r.u8()?,
                last_write_cycle: r.u64()?,
            };
            if m.count > 5 || m.shift > 0x1F {
                return Err(StateError::InvalidState);
            }
            Mapper::Mmc1(m)
        }
        2 => Mapper::Uxrom,
        3 => Mapper::Cnrom,
        4 => {
            let select = r.u8()?;
            let mut regs = [0u8; 8];
            regs.copy_from_slice(r.slice(8)?);
            Mapper::Mmc3(Mmc3 {
                select,
                regs,
                irq_latch: r.u8()?,
                irq_counter: r.u8()?,
                irq_reload: r.bool()?,
                irq_enabled: r.bool()?,
                irq_pending: r.bool()?,
            })
        }
        _ => return Err(StateError::InvalidState),
    };

    let prg_ram_len = r.u32()? as usize;
    if prg_ram_len != nes.bus.cart.prg_ram.len() {
        return Err(StateError::InvalidState);
    }
    let prg_ram_slice = r.slice(prg_ram_len)?;

    let chr_ram_len = r.u32()? as usize;
    let chr_ram_slice = if nes.bus.cart.chr_is_ram {
        if chr_ram_len != nes.bus.cart.chr.len() {
            return Err(StateError::InvalidState);
        }
        Some(r.slice(chr_ram_len)?)
    } else {
        if chr_ram_len != 0 {
            return Err(StateError::InvalidState);
        }
        None
    };

    if expect_exact_end && r.pos != bytes.len() {
        return Err(StateError::InvalidState);
    }

    // Commit atomically after all validations have succeeded!
    nes.cpu.a = cpu_a;
    nes.cpu.x = cpu_x;
    nes.cpu.y = cpu_y;
    nes.cpu.s = cpu_s;
    nes.cpu.p = cpu_p;
    nes.cpu.pc = cpu_pc;
    nes.cpu.pending = cpu_pending;
    nes.cpu.jammed = cpu_jammed;

    nes.bus.ram = bus_ram;
    nes.bus.cycles = bus_cycles;
    nes.bus.open_bus = bus_open;
    nes.bus.keys_p1 = keys_p1;
    nes.bus.keys_p2 = keys_p2;
    nes.bus.pad1_shift = pad1_shift;
    nes.bus.pad2_shift = pad2_shift;
    nes.bus.strobe = strobe;
    nes.bus.nmi_line_prev = nmi_line_prev;
    nes.bus.nmi_pending = nmi_pending;
    nes.bus.nmi_poll = nmi_poll;
    nes.bus.irq_poll = irq_poll;

    let ppu = &mut nes.bus.ppu;
    ppu.ctrl = ppu_ctrl;
    ppu.mask = ppu_mask;
    ppu.status = ppu_status;
    ppu.oam_addr = ppu_oam_addr;
    ppu.oam = ppu_oam;
    ppu.vram = ppu_vram;
    ppu.palette = ppu_pal;
    ppu.v = ppu_v;
    ppu.t = ppu_t;
    ppu.x = ppu_x;
    ppu.w = ppu_w;
    ppu.read_buffer = ppu_rbuf;
    ppu.io_latch = ppu_iol;
    ppu.scanline = ppu_scanline;
    ppu.dot = ppu_dot;
    ppu.odd_frame = ppu_odd;
    ppu.suppress_vbl = ppu_sup;
    ppu.nmi_cancel = ppu_ncan;
    ppu.frame_done = ppu_fdone;
    ppu.nt_byte = ppu_nt;
    ppu.at_bits = ppu_at;
    ppu.pat_lo = ppu_plo;
    ppu.pat_hi = ppu_phi;
    ppu.bg_lo = ppu_bg_lo;
    ppu.bg_hi = ppu_bg_hi;
    ppu.at_lo = ppu_at_lo;
    ppu.at_hi = ppu_at_hi;
    ppu.sp_count = ppu_sp_cnt;
    ppu.sp_lo = sp_lo;
    ppu.sp_hi = sp_hi;
    ppu.sp_attr = sp_attr;
    ppu.sp_x = sp_x;
    ppu.sp_zero_in_line = sp_zero;

    let apu = &mut nes.bus.apu;
    apu.pulse1 = pulse1;
    apu.pulse2 = pulse2;
    apu.triangle = tri;
    apu.noise = nz;
    apu.dmc = dmc;
    apu.five_step = five_step;
    apu.irq_inhibit = irq_inhibit;
    apu.frame_irq = frame_irq;
    apu.frame_cycle = frame_cycle;
    apu.pending_reset = pending_reset;
    apu.phase = phase;
    apu.acc = acc;
    apu.acc_n = acc_n;
    apu.hp_prev_in = hp_prev_in;
    apu.hp_prev_out = hp_prev_out;
    apu.samples.clear();

    let cart = &mut nes.bus.cart;
    cart.mirroring = mirroring;
    cart.prg_map = prg_map;
    cart.chr_map = chr_map;
    cart.mapper = new_mapper;
    cart.prg_ram.copy_from_slice(prg_ram_slice);
    if let Some(cs) = chr_ram_slice {
        cart.chr.copy_from_slice(cs);
    }

    Ok(r.pos)
}

fn encode_u16_rle(words: &[u16; PIXELS], out: &mut Vec<u8>) {
    let mut i = 0usize;
    while i < PIXELS {
        let val = words[i];
        let mut run = 1usize;
        while i + run < PIXELS && words[i + run] == val && run < 0xFFFF {
            run += 1;
        }
        out.extend_from_slice(&(run as u16).to_le_bytes());
        out.extend_from_slice(&val.to_le_bytes());
        i += run;
    }
}

fn decode_u16_rle(r: &mut Reader) -> Result<Box<[u16; PIXELS]>, StateError> {
    let mut buf = vec![0u16; PIXELS];
    let mut idx = 0usize;
    while idx < PIXELS {
        let run = r.u16()? as usize;
        if run == 0 || idx + run > PIXELS {
            return Err(StateError::InvalidState);
        }
        let val = r.u16()?;
        if val > 0x1FF {
            return Err(StateError::InvalidState);
        }
        buf[idx..idx + run].fill(val);
        idx += run;
    }
    let boxed: Box<[u16; PIXELS]> = buf.into_boxed_slice().try_into().map_err(|_| StateError::InvalidState)?;
    Ok(boxed)
}

pub fn save_nes_state(nes: &Nes) -> Vec<u8> {
    let mut payload = Vec::with_capacity(96 * 1024);
    encode_core_into(nes, &mut payload);
    encode_u16_rle(&nes.bus.ppu.frame, &mut payload);
    encode_u16_rle(&nes.bus.ppu.output, &mut payload);

    let payload_len = payload.len() as u32;
    let mut out = Vec::with_capacity(24 + payload.len());
    out.extend_from_slice(MAGIC);
    out.extend_from_slice(&VERSION.to_le_bytes());
    out.extend_from_slice(&payload_len.to_le_bytes());
    out.extend_from_slice(&[0u8; 4]); // placeholder for CRC32
    out.extend_from_slice(&nes.bus.cart.rom_hash().to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&payload);

    let crc = crc32_ieee(&out[14..]);
    out[10..14].copy_from_slice(&crc.to_le_bytes());
    out
}

pub fn load_nes_state(nes: &mut Nes, data: &[u8]) -> Result<(), StateError> {
    if data.len() < 4 || &data[0..4] != MAGIC {
        return Err(StateError::BadMagic);
    }
    if data.len() < 6 {
        return Err(StateError::Truncated);
    }
    let version = u16::from_le_bytes([data[4], data[5]]);
    if version != VERSION {
        return Err(StateError::UnsupportedVersion);
    }
    if data.len() < 24 {
        return Err(StateError::Truncated);
    }
    let payload_len = u32::from_le_bytes([data[6], data[7], data[8], data[9]]) as usize;
    let expected_crc = u32::from_le_bytes([data[10], data[11], data[12], data[13]]);
    if data.len() != 24 + payload_len {
        return Err(StateError::Truncated);
    }
    let actual_crc = crc32_ieee(&data[14..]);
    if actual_crc != expected_crc {
        return Err(StateError::ChecksumMismatch);
    }
    let rom_hash = u64::from_le_bytes([
        data[14], data[15], data[16], data[17], data[18], data[19], data[20], data[21],
    ]);
    if rom_hash != nes.bus.cart.rom_hash() {
        return Err(StateError::RomMismatch);
    }
    let flags = u16::from_le_bytes([data[22], data[23]]);
    if flags != 0 {
        return Err(StateError::InvalidState);
    }

    let payload = &data[24..];
    let mut backup = Vec::new();
    encode_core_into(nes, &mut backup);

    let consumed = decode_core_checked(nes, payload, false)?;
    let mut r = Reader::new(&payload[consumed..]);
    let (new_frame, new_output) = match (decode_u16_rle(&mut r), decode_u16_rle(&mut r)) {
        (Ok(f), Ok(o)) if r.pos == payload.len() - consumed => (f, o),
        _ => {
            let _ = decode_core_checked(nes, &backup, true);
            return Err(StateError::InvalidState);
        }
    };
    nes.bus.ppu.frame = new_frame;
    nes.bus.ppu.output = new_output;
    Ok(())
}
EOF_STATE_RS

cat <<'EOF_ROLLBACK_RS' > /app/src/rollback.rs
use std::collections::{BTreeMap, VecDeque};
use std::rc::Rc;

use crate::state::{decode_core_checked, encode_core_into};
use crate::Nes;

const PAGE_SIZE: usize = 512;
const KEYFRAME_STRIDE: u32 = 32;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum RollbackError {
    FrameOutOfWindow,
    RollbackLimitExceeded,
    FutureFrame,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub struct RollbackStats {
    pub current_frame: u32,
    pub rollbacks: u64,
    pub resimulated_frames: u64,
    pub max_depth_seen: u32,
    pub mispredictions: u64,
    pub ring_memory_bytes: usize,
}

struct PagePool {
    pages: Vec<[u8; PAGE_SIZE]>,
    refcounts: Vec<u16>,
    free: Vec<u16>,
}

impl PagePool {
    fn new() -> Self {
        Self {
            pages: Vec::new(),
            refcounts: Vec::new(),
            free: Vec::new(),
        }
    }

    fn alloc_or_share(&mut self, chunk: &[u8], prev_page: Option<u16>) -> u16 {
        let mut padded = [0u8; PAGE_SIZE];
        padded[..chunk.len()].copy_from_slice(chunk);
        if let Some(pid) = prev_page {
            let idx = pid as usize;
            if self.refcounts[idx] > 0 && self.pages[idx] == padded && self.refcounts[idx] < u16::MAX {
                self.refcounts[idx] += 1;
                return pid;
            }
        }
        if let Some(pid) = self.free.pop() {
            let idx = pid as usize;
            self.pages[idx] = padded;
            self.refcounts[idx] = 1;
            pid
        } else {
            let idx = self.pages.len();
            self.pages.push(padded);
            self.refcounts.push(1);
            idx as u16
        }
    }

    fn release_table(&mut self, table: &[u16]) {
        for &pid in table {
            let idx = pid as usize;
            self.refcounts[idx] -= 1;
            if self.refcounts[idx] == 0 {
                self.free.push(pid);
            }
        }
    }

    fn active_bytes(&self) -> usize {
        let live_pages = self.pages.len().saturating_sub(self.free.len());
        live_pages * PAGE_SIZE
    }
}

struct KeyframeRef {
    pages: Box<[u16]>,
    core_len: usize,
}

struct FrameSlot {
    frame: u32,
    p1: u8,
    used_p2: u8,
    confirmed_p2: Option<u8>,
    kf: Rc<KeyframeRef>,
    patch: Box<[u8]>,
}

fn build_sparse_patch(base: &[u8], target: &[u8]) -> Box<[u8]> {
    let n = target.len();
    let mut out = Vec::new();
    let mut i = 0usize;
    while i < n {
        // Fast skip 8 unchanged bytes at a time
        while i + 8 <= n && base[i..i + 8] == target[i..i + 8] {
            i += 8;
        }
        while i < n && base[i] == target[i] {
            i += 1;
        }
        if i >= n {
            break;
        }
        let start = i;
        while i < n && (i - start) < 0xFFFF {
            // Coalesce tiny gaps <= 5 bytes so header overhead stays minimal
            if base[i] == target[i] {
                let gap_start = i;
                while i < n && base[i] == target[i] && (i - gap_start) < 6 {
                    i += 1;
                }
                if i >= n || base[i] == target[i] {
                    i = gap_start;
                    break;
                }
            } else {
                i += 1;
            }
        }
        let len = i - start;
        out.push((start & 0xFF) as u8);
        out.push(((start >> 8) & 0xFF) as u8);
        out.push(((start >> 16) & 0xFF) as u8);
        out.extend_from_slice(&(len as u16).to_le_bytes());
        out.extend_from_slice(&target[start..start + len]);
    }
    out.into_boxed_slice()
}

fn materialize_slot(pool: &PagePool, slot: &FrameSlot, out: &mut Vec<u8>) {
    let len = slot.kf.core_len;
    out.resize(len, 0);
    for (idx, &pid) in slot.kf.pages.iter().enumerate() {
        let dst_start = idx * PAGE_SIZE;
        let copy_len = (len - dst_start).min(PAGE_SIZE);
        out[dst_start..dst_start + copy_len].copy_from_slice(&pool.pages[pid as usize][..copy_len]);
    }
    let p = &slot.patch;
    let mut pos = 0usize;
    while pos < p.len() {
        let start = (p[pos] as usize) | ((p[pos + 1] as usize) << 8) | ((p[pos + 2] as usize) << 16);
        let run_len = u16::from_le_bytes([p[pos + 3], p[pos + 4]]) as usize;
        pos += 5;
        out[start..start + run_len].copy_from_slice(&p[pos..pos + run_len]);
        pos += run_len;
    }
}

pub struct RollbackSession {
    nes: Nes,
    history_frames: usize,
    max_rollback: usize,
    current_frame: u32,

    pool: PagePool,
    ring: VecDeque<FrameSlot>,
    future_p2: BTreeMap<u32, u8>,

    scratch_core: Vec<u8>,
    scratch_kf: Vec<u8>,

    rollbacks: u64,
    resimulated_frames: u64,
    max_depth_seen: u32,
    mispredictions: u64,
}

impl RollbackSession {
    pub fn new(nes: Nes, history_frames: usize, max_rollback: usize) -> Self {
        let history_frames = history_frames.max(1);
        let mut s = Self {
            nes,
            history_frames,
            max_rollback,
            current_frame: 0,
            pool: PagePool::new(),
            ring: VecDeque::with_capacity(history_frames + 3),
            future_p2: BTreeMap::new(),
            scratch_core: Vec::with_capacity(80 * 1024),
            scratch_kf: Vec::with_capacity(80 * 1024),
            rollbacks: 0,
            resimulated_frames: 0,
            max_depth_seen: 0,
            mispredictions: 0,
        };
        let slot0 = s.make_slot_from_current(0, 0, 0, Some(0));
        s.ring.push_back(slot0);
        s
    }

    pub fn nes(&self) -> &Nes {
        &self.nes
    }

    pub fn nes_mut(&mut self) -> &mut Nes {
        &mut self.nes
    }

    pub fn current_frame(&self) -> u32 {
        self.current_frame
    }

    pub fn ring_memory_bytes(&self) -> usize {
        let mut patch_bytes = 0usize;
        let mut kf_ptrs: Vec<*const KeyframeRef> = Vec::new();
        let mut kf_table_bytes = 0usize;
        for slot in &self.ring {
            patch_bytes += slot.patch.len();
            let ptr = Rc::as_ptr(&slot.kf);
            if !kf_ptrs.contains(&ptr) {
                kf_ptrs.push(ptr);
                kf_table_bytes += slot.kf.pages.len() * std::mem::size_of::<u16>();
            }
        }
        let slot_meta = self.ring.len() * std::mem::size_of::<FrameSlot>();
        let future_bytes = self.future_p2.len() * 8;
        self.pool.active_bytes() + kf_table_bytes + patch_bytes + slot_meta + future_bytes
    }

    pub fn stats(&self) -> RollbackStats {
        RollbackStats {
            current_frame: self.current_frame,
            rollbacks: self.rollbacks,
            resimulated_frames: self.resimulated_frames,
            max_depth_seen: self.max_depth_seen,
            mispredictions: self.mispredictions,
            ring_memory_bytes: self.ring_memory_bytes(),
        }
    }

    fn latest_kf(&self) -> Option<&Rc<KeyframeRef>> {
        self.ring.back().map(|s| &s.kf)
    }

    fn make_slot_from_current(
        &mut self,
        frame: u32,
        p1: u8,
        used_p2: u8,
        confirmed_p2: Option<u8>,
    ) -> FrameSlot {
        encode_core_into(&self.nes, &mut self.scratch_core);
        let core_len = self.scratch_core.len();
        let need_keyframe = frame == 0 || frame % KEYFRAME_STRIDE == 0 || self.ring.is_empty();

        if need_keyframe {
            let prev_kf = self.latest_kf().cloned();
            let num_pages = (core_len + PAGE_SIZE - 1) / PAGE_SIZE;
            let mut table = Vec::with_capacity(num_pages);
            for i in 0..num_pages {
                let start = i * PAGE_SIZE;
                let end = (start + PAGE_SIZE).min(core_len);
                let prev_pid = prev_kf
                    .as_ref()
                    .and_then(|k| k.pages.get(i).copied());
                let pid = self.pool.alloc_or_share(&self.scratch_core[start..end], prev_pid);
                table.push(pid);
            }
            let kf = Rc::new(KeyframeRef {
                pages: table.into_boxed_slice(),
                core_len,
            });
            FrameSlot {
                frame,
                p1,
                used_p2,
                confirmed_p2,
                kf,
                patch: Box::new([]),
            }
        } else {
            let kf = Rc::clone(&self.ring.back().unwrap().kf);
            self.scratch_kf.resize(kf.core_len, 0);
            for (idx, &pid) in kf.pages.iter().enumerate() {
                let dst_start = idx * PAGE_SIZE;
                let copy_len = (kf.core_len - dst_start).min(PAGE_SIZE);
                self.scratch_kf[dst_start..dst_start + copy_len]
                    .copy_from_slice(&self.pool.pages[pid as usize][..copy_len]);
            }
            let patch = build_sparse_patch(&self.scratch_kf, &self.scratch_core);
            FrameSlot {
                frame,
                p1,
                used_p2,
                confirmed_p2,
                kf,
                patch,
            }
        }
    }

    fn release_slot(&mut self, slot: FrameSlot) {
        if let Ok(kf) = Rc::try_unwrap(slot.kf) {
            self.pool.release_table(&kf.pages);
        }
    }

    fn evict_old(&mut self) {
        // Keep history_frames + 2 slots (so target_frame - 1 is present for every target in window)
        let max_len = self.history_frames + 2;
        while self.ring.len() > max_len {
            if let Some(old) = self.ring.pop_front() {
                self.release_slot(old);
            }
        }
    }

    fn slot_index(&self, frame: u32) -> Option<usize> {
        let first = self.ring.front()?.frame;
        if frame < first {
            return None;
        }
        let idx = (frame - first) as usize;
        if idx < self.ring.len() && self.ring[idx].frame == frame {
            Some(idx)
        } else {
            None
        }
    }

    pub fn advance_frame(&mut self, local_p1: u8, remote_p2: Option<u8>) -> Vec<i16> {
        let next_f = self.current_frame + 1;
        let pre_confirmed = remote_p2.or_else(|| self.future_p2.remove(&next_f));
        let prev_used_p2 = self.ring.back().map(|s| s.used_p2).unwrap_or(0);
        let used_p2 = pre_confirmed.unwrap_or(prev_used_p2);

        self.nes.set_pads(local_p1, used_p2);
        self.nes.audio().clear();
        self.nes.run_frame();
        let samples = self.nes.audio().clone();
        self.nes.audio().clear();

        self.current_frame = next_f;
        let slot = self.make_slot_from_current(next_f, local_p1, used_p2, pre_confirmed);
        self.ring.push_back(slot);
        self.evict_old();
        samples
    }

    pub fn apply_remote_input(&mut self, frame: u32, actual_p2: u8) -> Result<u32, RollbackError> {
        if frame == 0 {
            return Err(RollbackError::FrameOutOfWindow);
        }
        if frame > self.current_frame {
            if frame > self.current_frame + self.history_frames as u32 {
                return Err(RollbackError::FutureFrame);
            }
            self.future_p2.insert(frame, actual_p2);
            return Ok(0);
        }

        let oldest_target = self.current_frame.saturating_sub(self.history_frames as u32);
        if frame < oldest_target || self.slot_index(frame - 1).is_none() || self.slot_index(frame).is_none() {
            return Err(RollbackError::FrameOutOfWindow);
        }
        let depth = self.current_frame - frame + 1;
        if depth as usize > self.max_rollback {
            return Err(RollbackError::RollbackLimitExceeded);
        }

        let f_idx = self.slot_index(frame).unwrap();
        self.ring[f_idx].confirmed_p2 = Some(actual_p2);
        if self.ring[f_idx].used_p2 == actual_p2 {
            return Ok(0);
        }

        self.mispredictions += 1;
        self.rollbacks += 1;
        if depth > self.max_depth_seen {
            self.max_depth_seen = depth;
        }

        // Collect (p1, confirmed_p2) for frames `frame..=current_frame` and pop those stale slots
        let mut replay_inputs: Vec<(u32, u8, Option<u8>)> = Vec::with_capacity(depth as usize);
        for k in frame..=self.current_frame {
            let idx = self.slot_index(k).unwrap();
            replay_inputs.push((k, self.ring[idx].p1, self.ring[idx].confirmed_p2));
        }
        while self.ring.back().map(|s| s.frame >= frame).unwrap_or(false) {
            let popped = self.ring.pop_back().unwrap();
            self.release_slot(popped);
        }

        // Restore core state at `frame - 1`
        let base_idx = self.slot_index(frame - 1).unwrap();
        materialize_slot(&self.pool, &self.ring[base_idx], &mut self.scratch_core);
        decode_core_checked(&mut self.nes, &self.scratch_core, true)
            .expect("internal ring state must be valid");

        // Re-simulate `frame..=current_frame`
        let target_end = self.current_frame;
        for (k, p1, conf_p2) in replay_inputs {
            let prev_p2 = self.ring.back().map(|s| s.used_p2).unwrap_or(0);
            let used_p2 = conf_p2.unwrap_or(prev_p2);
            self.nes.set_pads(p1, used_p2);
            self.nes.audio().clear();
            self.nes.run_frame();
            if k < target_end {
                self.nes.audio().clear();
            }
            let new_slot = self.make_slot_from_current(k, p1, used_p2, conf_p2);
            self.ring.push_back(new_slot);
        }
        self.resimulated_frames += depth as u64;
        Ok(depth)
    }

    pub fn rewind_to(&mut self, target_frame: u32) -> Result<(), RollbackError> {
        if target_frame > self.current_frame {
            return Err(RollbackError::FutureFrame);
        }
        let oldest = self.current_frame.saturating_sub(self.history_frames as u32);
        if target_frame < oldest {
            return Err(RollbackError::FrameOutOfWindow);
        }

        if target_frame == 0 {
            let idx0 = self.slot_index(0).ok_or(RollbackError::FrameOutOfWindow)?;
            materialize_slot(&self.pool, &self.ring[idx0], &mut self.scratch_core);
            decode_core_checked(&mut self.nes, &self.scratch_core, true)
                .expect("internal ring state must be valid");
            self.nes.bus.ppu.frame.fill(0);
            self.nes.bus.ppu.output.fill(0);
            while self.ring.back().map(|s| s.frame > 0).unwrap_or(false) {
                let popped = self.ring.pop_back().unwrap();
                self.release_slot(popped);
            }
            self.future_p2.clear();
            self.current_frame = 0;
            return Ok(());
        }

        let prev_idx = self.slot_index(target_frame - 1).ok_or(RollbackError::FrameOutOfWindow)?;
        let tgt_idx = self.slot_index(target_frame).ok_or(RollbackError::FrameOutOfWindow)?;
        let (p1, used_p2, conf_p2) = (
            self.ring[tgt_idx].p1,
            self.ring[tgt_idx].used_p2,
            self.ring[tgt_idx].confirmed_p2,
        );

        materialize_slot(&self.pool, &self.ring[prev_idx], &mut self.scratch_core);
        decode_core_checked(&mut self.nes, &self.scratch_core, true)
            .expect("internal ring state must be valid");

        while self.ring.back().map(|s| s.frame >= target_frame).unwrap_or(false) {
            let popped = self.ring.pop_back().unwrap();
            self.release_slot(popped);
        }

        // Re-run `target_frame` once from `target_frame - 1` so `ppu.frame` and `ppu.output` match bit-for-bit!
        self.nes.set_pads(p1, used_p2);
        self.nes.audio().clear();
        self.nes.run_frame();
        let rebuilt = self.make_slot_from_current(target_frame, p1, used_p2, conf_p2);
        self.ring.push_back(rebuilt);

        self.future_p2.retain(|&f, _| f > target_frame);
        self.current_frame = target_frame;
        Ok(())
    }
}
EOF_ROLLBACK_RS

cat <<'EOF_LIB_RS' > /app/src/lib.rs
pub mod apu;
pub mod bus;
pub mod cart;
pub mod cpu;
pub mod ppu;
pub mod rollback;
pub mod state;

use bus::Bus;
use cart::Cart;
use cpu::Cpu;
pub use ppu::{HEIGHT, PIXELS, WIDTH};
pub use rollback::{RollbackError, RollbackSession, RollbackStats};
pub use state::StateError;

pub struct Nes {
    pub cpu: Cpu,
    pub bus: Bus,
}

impl Nes {
    pub fn new(rom: &[u8]) -> Option<Nes> {
        let cart = Cart::new(rom)?;
        let mut bus = Bus::new(cart);
        bus.ppu.scanline = 0;
        bus.ppu.dot = 25;
        bus.cycles = 8;
        let cpu = Cpu::new(&bus);
        Some(Nes { cpu, bus })
    }

    pub fn set_keys(&mut self, keys: u8) {
        self.bus.set_keys(keys);
    }

    pub fn set_keys_p2(&mut self, keys: u8) {
        self.bus.set_keys_p2(keys);
    }

    pub fn set_pads(&mut self, p1: u8, p2: u8) {
        self.bus.set_pads(p1, p2);
    }

    pub fn save_state(&self) -> Vec<u8> {
        state::save_nes_state(self)
    }

    pub fn load_state(&mut self, data: &[u8]) -> Result<(), StateError> {
        state::load_nes_state(self, data)
    }

    pub fn run_frame(&mut self) {
        self.bus.ppu.frame_done = false;
        while !self.bus.ppu.frame_done {
            self.cpu.step(&mut self.bus);
        }
    }

    pub fn step_cpu(&mut self) {
        self.cpu.step(&mut self.bus);
    }

    pub fn frame(&self) -> &[u16; PIXELS] {
        &self.bus.ppu.output
    }

    pub fn audio(&mut self) -> &mut Vec<i16> {
        &mut self.bus.apu.samples
    }

    pub fn peek(&self, addr: u16) -> u8 {
        self.bus.peek(addr)
    }
}
EOF_LIB_RS

cat <<'EOF_NESCTL_RS' > /app/src/bin/nesctl.rs
use std::env;
use std::fs;
use std::process;
use std::time::Instant;

use nes_rt::{Nes, RollbackSession};

fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

fn frame_hash(frame: &[u16]) -> u64 {
    let mut buf = Vec::with_capacity(frame.len() * 2);
    for &px in frame {
        buf.extend_from_slice(&px.to_le_bytes());
    }
    fnv1a64(&buf)
}

fn audio_hash(samples: &[i16]) -> u64 {
    let mut buf = Vec::with_capacity(samples.len() * 2);
    for &s in samples {
        buf.extend_from_slice(&s.to_le_bytes());
    }
    fnv1a64(&buf)
}

// Minimal dependency-free JSON parser strictly sufficient for netplay-sim trace files!
#[derive(Debug, Clone)]
enum JVal {
    Null,
    Num(i64),
    Arr(Vec<JVal>),
    Obj(Vec<(String, JVal)>),
}

struct JParser<'a> {
    s: &'a [u8],
    i: usize,
}

impl<'a> JParser<'a> {
    fn skip_ws(&mut self) {
        while self.i < self.s.len() && matches!(self.s[self.i], b' ' | b'\n' | b'\r' | b'\t') {
            self.i += 1;
        }
    }
    fn expect(&mut self, c: u8) {
        self.skip_ws();
        assert!(self.i < self.s.len() && self.s[self.i] == c, "expected char {}", c as char);
        self.i += 1;
    }
    fn parse_str(&mut self) -> String {
        self.expect(b'"');
        let mut out = Vec::new();
        while self.i < self.s.len() && self.s[self.i] != b'"' {
            if self.s[self.i] == b'\\' {
                self.i += 1;
            }
            out.push(self.s[self.i]);
            self.i += 1;
        }
        self.expect(b'"');
        String::from_utf8(out).unwrap()
    }
    fn parse_val(&mut self) -> JVal {
        self.skip_ws();
        match self.s[self.i] {
            b'n' => {
                assert!(&self.s[self.i..self.i + 4] == b"null");
                self.i += 4;
                JVal::Null
            }
            b'[' => {
                self.i += 1;
                let mut v = Vec::new();
                self.skip_ws();
                if self.s[self.i] == b']' {
                    self.i += 1;
                    return JVal::Arr(v);
                }
                loop {
                    v.push(self.parse_val());
                    self.skip_ws();
                    if self.s[self.i] == b',' {
                        self.i += 1;
                    } else {
                        self.expect(b']');
                        break;
                    }
                }
                JVal::Arr(v)
            }
            b'{' => {
                self.i += 1;
                let mut m = Vec::new();
                self.skip_ws();
                if self.s[self.i] == b'}' {
                    self.i += 1;
                    return JVal::Obj(m);
                }
                loop {
                    let k = self.parse_str();
                    self.expect(b':');
                    let val = self.parse_val();
                    m.push((k, val));
                    self.skip_ws();
                    if self.s[self.i] == b',' {
                        self.i += 1;
                    } else {
                        self.expect(b'}');
                        break;
                    }
                }
                JVal::Obj(m)
            }
            _ => {
                let start = self.i;
                if self.s[self.i] == b'-' {
                    self.i += 1;
                }
                while self.i < self.s.len() && self.s[self.i].is_ascii_digit() {
                    self.i += 1;
                }
                let num: i64 = std::str::from_utf8(&self.s[start..self.i]).unwrap().parse().unwrap();
                JVal::Num(num)
            }
        }
    }
}

impl JVal {
    fn get(&self, key: &str) -> Option<&JVal> {
        if let JVal::Obj(entries) = self {
            for (k, v) in entries {
                if k == key {
                    return Some(v);
                }
            }
        }
        None
    }
    fn as_i64(&self) -> Option<i64> {
        if let JVal::Num(n) = self { Some(*n) } else { None }
    }
    fn as_arr(&self) -> Option<&[JVal]> {
        if let JVal::Arr(a) = self { Some(a) } else { None }
    }
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.len() < 2 {
        eprintln!("usage: nesctl <info|run|netplay-sim> <rom.nes> [--frames N] [--trace trace.json] [--output out.json]");
        process::exit(2);
    }
    let cmd = args[0].as_str();
    let rom_path = &args[1];
    let mut frames: usize = 60;
    let mut trace_path: Option<String> = None;
    let mut out_path: Option<String> = None;

    let mut i = 2;
    while i < args.len() {
        match args[i].as_str() {
            "--frames" => {
                i += 1;
                frames = args.get(i).and_then(|s| s.parse().ok()).unwrap_or(60);
            }
            "--trace" => {
                i += 1;
                trace_path = args.get(i).cloned();
            }
            "--output" => {
                i += 1;
                out_path = args.get(i).cloned();
            }
            other => {
                eprintln!("unknown argument: {other}");
                process::exit(2);
            }
        }
        i += 1;
    }

    let rom = fs::read(rom_path).unwrap_or_else(|e| {
        eprintln!("failed to read {rom_path}: {e}");
        process::exit(1);
    });
    let mut nes = Nes::new(&rom).unwrap_or_else(|| {
        eprintln!("unsupported or invalid iNES image: {rom_path}");
        process::exit(1);
    });

    match cmd {
        "info" => {
            println!(
                "{{\"rom_bytes\":{},\"initial_pc\":{},\"initial_cycles\":{}}}",
                rom.len(),
                nes.cpu.pc,
                nes.bus.cycles
            );
        }
        "run" => {
            let mut total_samples: usize = 0;
            let mut all_audio: Vec<i16> = Vec::new();
            for _ in 0..frames {
                nes.run_frame();
                total_samples += nes.audio().len();
                all_audio.extend_from_slice(nes.audio());
                nes.audio().clear();
            }
            let json = format!(
                "{{\"frames\":{},\"cycles\":{},\"audio_samples\":{},\"frame_hash\":\"{:016x}\",\"audio_hash\":\"{:016x}\"}}\n",
                frames,
                nes.bus.cycles,
                total_samples,
                frame_hash(nes.frame()),
                audio_hash(&all_audio)
            );
            if let Some(p) = out_path {
                fs::write(p, &json).expect("write output json");
            } else {
                print!("{json}");
            }
        }
        "netplay-sim" => {
            let tp = trace_path.unwrap_or_else(|| {
                eprintln!("netplay-sim requires --trace <trace.json>");
                process::exit(2);
            });
            let trace_raw = fs::read_to_string(&tp).unwrap_or_else(|e| {
                eprintln!("failed to read trace {tp}: {e}");
                process::exit(1);
            });
            let mut parser = JParser { s: trace_raw.as_bytes(), i: 0 };
            let root = parser.parse_val();
            let history_frames = root.get("history_frames").and_then(|v| v.as_i64()).unwrap_or(600) as usize;
            let max_rollback = root.get("max_rollback").and_then(|v| v.as_i64()).unwrap_or(120) as usize;
            let steps = root.get("frames").and_then(|v| v.as_arr()).expect("frames array");

            let mut session = RollbackSession::new(nes, history_frames, max_rollback);
            let t0 = Instant::now();
            for step in steps {
                let p1 = step.get("p1").and_then(|v| v.as_i64()).unwrap_or(0) as u8;
                let p2_direct = match step.get("p2_direct") {
                    Some(JVal::Num(n)) => Some(*n as u8),
                    _ => None,
                };
                session.advance_frame(p1, p2_direct);
                if let Some(pkts) = step.get("packets").and_then(|v| v.as_arr()) {
                    for pkt in pkts {
                        let arr = pkt.as_arr().expect("packet [frame, p2]");
                        let pf = arr[0].as_i64().unwrap() as u32;
                        let pv = arr[1].as_i64().unwrap() as u8;
                        session.apply_remote_input(pf, pv).expect("apply_remote_input failed");
                    }
                }
            }
            let elapsed_s = t0.elapsed().as_secs_f64().max(1e-9);
            let st = session.stats();
            let total_sim = st.current_frame as f64 + st.resimulated_frames as f64;
            let eff_fps = total_sim / elapsed_s;
            let final_state = session.nes().save_state();
            let json = format!(
                "{{\n  \"frames\": {},\n  \"rollbacks\": {},\n  \"resimulated_frames\": {},\n  \"mispredictions\": {},\n  \"max_depth_seen\": {},\n  \"ring_memory_bytes\": {},\n  \"state_bytes\": {},\n  \"elapsed_ms\": {:.3},\n  \"effective_fps\": {:.2},\n  \"frame_hash\": \"{:016x}\",\n  \"state_hash\": \"{:016x}\"\n}}\n",
                st.current_frame,
                st.rollbacks,
                st.resimulated_frames,
                st.mispredictions,
                st.max_depth_seen,
                st.ring_memory_bytes,
                final_state.len(),
                elapsed_s * 1000.0,
                eff_fps,
                frame_hash(session.nes().frame()),
                fnv1a64(&final_state)
            );
            if let Some(p) = out_path {
                fs::write(p, &json).expect("write netplay-sim json");
            } else {
                print!("{json}");
            }
        }
        other => {
            eprintln!("unknown subcommand: {other}");
            process::exit(2);
        }
    }
}
EOF_NESCTL_RS

cargo test
cargo build --release
