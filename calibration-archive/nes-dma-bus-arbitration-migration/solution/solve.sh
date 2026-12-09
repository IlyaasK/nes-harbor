#!/bin/bash
set -euo pipefail
cd /app

cat <<'EOF_LIB_RS' > /app/src/lib.rs
pub mod apu;
pub mod bus;
pub mod cart;
pub mod cpu;
pub mod ppu;

use bus::Bus;
use cart::Cart;
use cpu::Cpu;
pub use ppu::{HEIGHT, PIXELS, WIDTH};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BusMaster {
    Cpu,
    OamDma,
    DmcDma,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CycleKind {
    CpuRead,
    CpuWrite,
    DmaHalt,
    DmaDummy,
    DmaAlign,
    OamRead,
    OamWrite,
    DmcRead,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CycleTrace {
    pub cycle: u64,
    pub is_put: bool,
    pub master: BusMaster,
    pub kind: CycleKind,
    pub addr: u16,
    pub data: u8,
    pub pc: u16,
    pub scanline: u16,
    pub dot: u16,
    pub phantom_read: Option<u16>,
}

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

    pub fn set_controllers(&mut self, port1: u8, port2: u8) {
        self.bus.set_controllers(port1, port2);
    }

    pub fn at_instruction_boundary(&self) -> bool {
        self.cpu.is_at_boundary() && !self.bus.dma_in_progress()
    }

    pub fn step_cycle(&mut self) -> CycleTrace {
        self.bus.step_one_cycle(&mut self.cpu)
    }

    pub fn step_instruction(&mut self) {
        loop {
            self.step_cycle();
            if self.at_instruction_boundary() {
                break;
            }
        }
    }

    pub fn run_frame(&mut self) {
        self.bus.ppu.frame_done = false;
        while !self.bus.ppu.frame_done {
            self.step_instruction();
        }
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

cat <<'EOF_BUS_RS' > /app/src/bus.rs
use crate::apu::Apu;
use crate::cart::Cart;
use crate::cpu::{Cpu, CpuBusOp};
use crate::ppu::Ppu;
use crate::{BusMaster, CycleKind, CycleTrace};

#[derive(Clone, Debug, Default)]
pub struct DmaStats {
    pub oam_dma_count: u64,
    pub dmc_dma_count: u64,
    pub dma_stall_cycles: u64,
    pub overlap_events: u64,
    pub phantom_reads: u64,
}

pub struct Bus {
    ram: [u8; 2048],
    pub ppu: Ppu,
    pub apu: Apu,
    pub cart: Cart,
    pub cycles: u64,
    pub open_bus: u8,

    keys: [u8; 2],
    pad_shift: [u8; 2],
    strobe: bool,

    nmi_line_prev: bool,
    pub nmi_pending: bool,
    pub nmi_poll: bool,
    pub irq_poll: bool,

    // Unified 2A03 get/put DMA arbitrator state
    dma_halted: bool,
    need_halt: bool,
    halted_read_addr: u16,
    phantom_armed: bool,

    oam_active: bool,
    oam_page: u8,
    oam_index: u8,
    oam_has_byte: bool,
    oam_latch: u8,

    dmc_load_delay: u8,
    dmc_active: bool,
    dmc_need_dummy: bool,
    dmc_overlapped_oam: bool,

    pub dma_stats: DmaStats,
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
            keys: [0; 2],
            pad_shift: [0; 2],
            strobe: false,
            nmi_line_prev: false,
            nmi_pending: false,
            nmi_poll: false,
            irq_poll: false,
            dma_halted: false,
            need_halt: false,
            halted_read_addr: 0,
            phantom_armed: false,
            oam_active: false,
            oam_page: 0,
            oam_index: 0,
            oam_has_byte: false,
            oam_latch: 0,
            dmc_load_delay: 0,
            dmc_active: false,
            dmc_need_dummy: false,
            dmc_overlapped_oam: false,
            dma_stats: DmaStats::default(),
        }
    }

    pub fn set_keys(&mut self, keys: u8) {
        self.keys[0] = keys;
    }

    pub fn set_controllers(&mut self, port1: u8, port2: u8) {
        self.keys[0] = port1;
        self.keys[1] = port2;
    }

    pub fn dma_in_progress(&self) -> bool {
        self.dma_halted || self.need_halt || self.oam_active || self.dmc_active
    }

    fn irq_line(&self) -> bool {
        self.apu.irq() || self.cart.irq()
    }

    fn clock_subsystems(&mut self) {
        self.nmi_poll = self.nmi_pending;
        self.irq_poll = self.irq_line();
        self.cycles += 1;
        for _ in 0..3 {
            self.ppu.tick(&mut self.cart);
            let line = self.ppu.nmi_line();
            if line && !self.nmi_line_prev {
                self.nmi_pending = true;
            }
            self.nmi_line_prev = line;
        }
        let reload_req = self.apu.clock(self.cycles);
        if reload_req && !self.dmc_active && self.dmc_load_delay == 0 {
            self.arm_dmc_dma();
        }
    }

    fn arm_dmc_dma(&mut self) {
        if self.apu.dmc_fetch_addr().is_none() {
            return;
        }
        self.dmc_active = true;
        self.dmc_need_dummy = true;
        if self.oam_active || self.dma_halted {
            self.dmc_overlapped_oam = true;
            self.dma_stats.overlap_events += 1;
        }
        if !self.dma_halted {
            self.need_halt = true;
        }
    }

    fn tick_load_delay_before_cycle(&mut self) {
        if self.dmc_load_delay > 0 {
            self.dmc_load_delay -= 1;
            if self.dmc_load_delay == 0 && !self.dmc_active && self.apu.dmc_fetch_addr().is_some() {
                self.arm_dmc_dma();
            }
        }
    }

    pub fn peek(&self, addr: u16) -> u8 {
        match addr {
            0x0000..=0x1FFF => self.ram[addr as usize & 0x7FF],
            0x4020..=0xFFFF => self.cart.cpu_read(addr).unwrap_or(0),
            _ => 0,
        }
    }

    fn read_joypad(&mut self, port: usize) -> u8 {
        if self.strobe {
            self.pad_shift[port] = self.keys[port];
        }
        let bit = self.pad_shift[port] & 1;
        self.pad_shift[port] = (self.pad_shift[port] >> 1) | 0x80;
        bit | (self.open_bus & 0xE0)
    }

    fn cpu_read_data(&mut self, addr: u16) -> u8 {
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
            0x4016 => self.read_joypad(0),
            0x4017 => self.read_joypad(1),
            0x4000..=0x401F => self.open_bus,
            _ => self.cart.cpu_read(addr).unwrap_or(self.open_bus),
        };
        if addr != 0x4015 {
            self.open_bus = val;
        }
        val
    }

    fn maybe_phantom_read(&mut self, addr: u16) -> Option<u16> {
        let is_sensitive = match addr {
            0x2000..=0x3FFF => matches!(addr & 7, 2 | 7),
            0x4015 | 0x4016 | 0x4017 => true,
            _ => false,
        };
        if is_sensitive {
            let _ = self.cpu_read_data(addr);
            self.dma_stats.phantom_reads += 1;
            Some(addr)
        } else {
            None
        }
    }

    fn cpu_write_data(&mut self, addr: u16, val: u8, cycle_idx: u64) {
        self.open_bus = val;
        match addr {
            0x0000..=0x1FFF => self.ram[addr as usize & 0x7FF] = val,
            0x2000..=0x3FFF => self.ppu.write_reg(addr, val, &mut self.cart),
            0x4014 => {
                self.oam_page = val;
                self.oam_index = 0;
                self.oam_has_byte = false;
                self.oam_active = true;
                if !self.dma_halted {
                    self.need_halt = true;
                }
                self.dma_stats.oam_dma_count += 1;
            }
            0x4016 => {
                let prev = self.strobe;
                self.strobe = val & 1 != 0;
                if self.strobe || prev {
                    self.pad_shift[0] = self.keys[0];
                    self.pad_shift[1] = self.keys[1];
                }
            }
            0x4015 => {
                let was_zero = self.apu.dmc_remaining() == 0;
                self.apu.write(addr, val, self.cycles);
                if val & 0x10 == 0 {
                    self.dmc_load_delay = 0;
                    if self.dmc_active && (self.need_halt || self.dmc_need_dummy) {
                        self.dmc_active = false;
                        self.dmc_need_dummy = false;
                        if !self.oam_active {
                            self.need_halt = false;
                        }
                    }
                } else if was_zero && self.apu.dmc_fetch_addr().is_some() && !self.dmc_active {
                    // Load DMA: 2 cycles after a get write (so halt falls on put at c_w + 3),
                    // or 3 cycles after a put write (so halt falls on put at c_w + 4).
                    // Because tick_load_delay_before_cycle decrements once at the start of each
                    // subsequent cycle and arms when it hits 0, setting 3 for get and 4 for put
                    // arms at start of c_w + 3 (put) and c_w + 4 (put) respectively!
                    self.dmc_load_delay = if cycle_idx & 1 == 0 { 3 } else { 4 };
                }
            }
            0x4000..=0x4017 => self.apu.write(addr, val, self.cycles),
            0x4018..=0x401F => {}
            _ => self.cart.cpu_write(addr, val, self.cycles),
        }
    }

    pub fn step_one_cycle(&mut self, cpu: &mut Cpu) -> CycleTrace {
        let cycle_idx = self.cycles;
        let is_put = (cycle_idx & 1) == 1;
        let scanline = self.ppu.scanline;
        let dot = self.ppu.dot;
        let pc = cpu.pc;

        self.tick_load_delay_before_cycle();

        let planned = cpu.plan_next_bus_op(self);

        // 1. If DMA wants to halt, check write-cycle deferral
        if self.need_halt {
            if let CpuBusOp::Read(raddr) = planned {
                self.need_halt = false;
                self.dma_halted = true;
                self.halted_read_addr = raddr;
                self.phantom_armed = true;

                self.clock_subsystems();
                let master = if self.dmc_active && !self.oam_active {
                    BusMaster::DmcDma
                } else {
                    BusMaster::OamDma
                };
                let phantom = if self.dmc_active {
                    self.phantom_armed = false;
                    self.maybe_phantom_read(raddr)
                } else {
                    None
                };
                self.dma_stats.dma_stall_cycles += 1;
                if !self.oam_active && !self.dmc_active {
                    self.dma_halted = false;
                }
                return CycleTrace {
                    cycle: cycle_idx,
                    is_put,
                    master,
                    kind: CycleKind::DmaHalt,
                    addr: raddr,
                    data: self.open_bus,
                    pc,
                    scanline,
                    dot,
                    phantom_read: phantom,
                };
            }
            // CpuWrite: defer DMA halt to the next cycle!
        }

        // 2. Active halted DMA cycle
        if self.dma_halted {
            let clear_dummy_after = self.dmc_active && self.dmc_need_dummy;
            self.dma_stats.dma_stall_cycles += 1;
            self.clock_subsystems();

            let mut phantom: Option<u16> = None;
            let (master, kind, addr, data) = if self.dmc_active && !self.dmc_need_dummy && !is_put {
                // DMC wins priority on get cycle once its dummy cycle has elapsed!
                let daddr = self.apu.dmc_fetch_addr().unwrap_or(0xC000);
                if self.phantom_armed {
                    self.phantom_armed = false;
                    phantom = self.maybe_phantom_read(self.halted_read_addr);
                }
                let byte = self.cart.cpu_read(daddr).unwrap_or(self.open_bus);
                self.open_bus = byte;
                self.apu.dmc_fill(byte);
                self.dmc_active = false;
                self.dmc_overlapped_oam = false;
                self.dma_stats.dmc_dma_count += 1;
                // Re-arm phantom read in case ANOTHER DMC DMA fires before CPU unhalts!
                self.phantom_armed = true;
                (BusMaster::DmcDma, CycleKind::DmcRead, daddr, byte)
            } else if self.oam_active {
                if !is_put && !self.oam_has_byte {
                    let oaddr = ((self.oam_page as u16) << 8) | (self.oam_index as u16);
                    let b = self.cpu_read_data(oaddr);
                    self.oam_latch = b;
                    self.oam_has_byte = true;
                    (BusMaster::OamDma, CycleKind::OamRead, oaddr, b)
                } else if is_put && self.oam_has_byte {
                    let b = self.oam_latch;
                    self.open_bus = b;
                    self.ppu.write_reg(0x2004, b, &mut self.cart);
                    self.oam_has_byte = false;
                    if self.oam_index == 255 {
                        self.oam_active = false;
                    } else {
                        self.oam_index = self.oam_index.wrapping_add(1);
                    }
                    (BusMaster::OamDma, CycleKind::OamWrite, 0x2004, b)
                } else {
                    (BusMaster::OamDma, CycleKind::DmaAlign, self.halted_read_addr, self.open_bus)
                }
            } else if self.dmc_active && self.dmc_need_dummy {
                if self.phantom_armed {
                    self.phantom_armed = false;
                    phantom = self.maybe_phantom_read(self.halted_read_addr);
                }
                (BusMaster::DmcDma, CycleKind::DmaDummy, self.halted_read_addr, self.open_bus)
            } else {
                (BusMaster::DmcDma, CycleKind::DmaAlign, self.halted_read_addr, self.open_bus)
            };

            if clear_dummy_after {
                self.dmc_need_dummy = false;
            }
            if !self.oam_active && !self.dmc_active {
                self.dma_halted = false;
                self.phantom_armed = false;
            }

            return CycleTrace {
                cycle: cycle_idx,
                is_put,
                master,
                kind,
                addr,
                data,
                pc,
                scanline,
                dot,
                phantom_read: phantom,
            };
        }

        // 3. Normal CPU bus cycle
        self.clock_subsystems();
        match planned {
            CpuBusOp::Read(addr) => {
                let data = self.cpu_read_data(addr);
                cpu.complete_bus_op(self, data);
                CycleTrace {
                    cycle: cycle_idx,
                    is_put,
                    master: BusMaster::Cpu,
                    kind: CycleKind::CpuRead,
                    addr,
                    data,
                    pc,
                    scanline,
                    dot,
                    phantom_read: None,
                }
            }
            CpuBusOp::Write(addr, val) => {
                self.cpu_write_data(addr, val, cycle_idx);
                cpu.complete_bus_op(self, val);
                CycleTrace {
                    cycle: cycle_idx,
                    is_put,
                    master: BusMaster::Cpu,
                    kind: CycleKind::CpuWrite,
                    addr,
                    data: val,
                    pc,
                    scanline,
                    dot,
                    phantom_read: None,
                }
            }
        }
    }
}
EOF_BUS_RS

cat <<'EOF_CPU_RS' > /app/src/cpu.rs
use crate::bus::Bus;

const C: u8 = 0x01;
const Z: u8 = 0x02;
const I: u8 = 0x04;
const D: u8 = 0x08;
const B: u8 = 0x10;
const U: u8 = 0x20;
const V: u8 = 0x40;
const N: u8 = 0x80;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CpuBusOp {
    Read(u16),
    Write(u16, u8),
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum AddrMode {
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
enum LoadKind {
    Ora,
    And,
    Eor,
    Adc,
    Sbc,
    Lda,
    Ldx,
    Ldy,
    Cmp,
    Cpx,
    Cpy,
    Bit,
    Nop,
    Lax,
    Las,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum RmwKind {
    Asl,
    Rol,
    Lsr,
    Ror,
    Dec,
    Inc,
    Slo,
    Rla,
    Sre,
    Rra,
    Dcp,
    Isb,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum TargetOp {
    Load(LoadKind),
    StoreA,
    StoreX,
    StoreY,
    StoreAx,
    Unstable { reg: u8, set_s: bool },
    Rmw(RmwKind),
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Interrupt {
    None,
    Nmi,
    Irq,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Seq {
    Boundary,
    Implied(u8),
    Imm(u8),
    Branch { cond: bool, step: u8, target: u16 },
    Int { brk: bool, use_nmi: bool, step: u8 },
    Jsr { step: u8, lo: u8 },
    Rti { step: u8, lo: u8 },
    Rts { step: u8, lo: u8 },
    Push { val: u8 },
    Pull { is_plp: bool, step: u8 },
    JmpAbs { step: u8, lo: u8 },
    JmpInd { step: u8, ptr: u16, lo: u8 },
    Addr {
        mode: AddrMode,
        step: u8,
        ptr: u8,
        lo: u8,
        hi: u8,
        target: TargetOp,
    },
    ExecLoad { addr: u16, kind: LoadKind },
    ExecStore { addr: u16, val: u8 },
    ExecRmw { addr: u16, kind: RmwKind, step: u8, val: u8, res: u8 },
}

pub struct Cpu {
    pub a: u8,
    pub x: u8,
    pub y: u8,
    pub s: u8,
    pub p: u8,
    pub pc: u16,
    pending: Interrupt,
    jammed: bool,
    seq: Seq,
    cur_op: u8,
    i_before: u8,
}

impl Cpu {
    pub fn new(bus: &Bus) -> Cpu {
        let pc = bus.peek(0xFFFC) as u16 | (bus.peek(0xFFFD) as u16) << 8;
        Cpu {
            a: 0,
            x: 0,
            y: 0,
            s: 0xFD,
            p: 0x24,
            pc,
            pending: Interrupt::None,
            jammed: false,
            seq: Seq::Boundary,
            cur_op: 0,
            i_before: I,
        }
    }

    pub fn is_at_boundary(&self) -> bool {
        self.seq == Seq::Boundary
    }

    pub fn step(&mut self, bus: &mut Bus) {
        loop {
            bus.step_one_cycle(self);
            if self.is_at_boundary() && !bus.dma_in_progress() {
                break;
            }
        }
    }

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

    fn asl_val(&mut self, v: u8) -> u8 {
        self.set_flag(C, v & 0x80 != 0);
        let r = v << 1;
        self.set_zn(r);
        r
    }

    fn lsr_val(&mut self, v: u8) -> u8 {
        self.set_flag(C, v & 1 != 0);
        let r = v >> 1;
        self.set_zn(r);
        r
    }

    fn rol_val(&mut self, v: u8) -> u8 {
        let r = (v << 1) | (self.p & C);
        self.set_flag(C, v & 0x80 != 0);
        self.set_zn(r);
        r
    }

    fn ror_val(&mut self, v: u8) -> u8 {
        let r = (v >> 1) | ((self.p & C) << 7);
        self.set_flag(C, v & 1 != 0);
        self.set_zn(r);
        r
    }

    fn finish_instruction(&mut self, bus: &Bus) {
        self.seq = Seq::Boundary;
        let i_flag = match self.cur_op {
            0x58 | 0x78 | 0x28 => self.i_before,
            _ => self.p & I,
        };
        if bus.nmi_poll && bus.nmi_pending {
            self.pending = Interrupt::Nmi;
        } else if bus.irq_poll && i_flag == 0 {
            self.pending = Interrupt::Irq;
        }
    }

    pub fn plan_next_bus_op(&self, _bus: &Bus) -> CpuBusOp {
        match self.seq {
            Seq::Boundary => {
                if self.pending != Interrupt::None {
                    CpuBusOp::Read(self.pc)
                } else if self.jammed {
                    CpuBusOp::Read(0xFFFF)
                } else {
                    CpuBusOp::Read(self.pc)
                }
            }
            Seq::Implied(_) | Seq::Imm(_) => CpuBusOp::Read(self.pc),
            Seq::Branch { step, target, .. } => match step {
                1 | 2 => CpuBusOp::Read(self.pc),
                _ => CpuBusOp::Read((self.pc & 0xFF00) | (target & 0x00FF)),
            },
            Seq::Int { brk, use_nmi, step } => match step {
                1 => CpuBusOp::Read(self.pc),
                2 => CpuBusOp::Write(0x0100 | self.s as u16, (self.pc >> 8) as u8),
                3 => CpuBusOp::Write(0x0100 | self.s as u16, self.pc as u8),
                4 => {
                    let flags = if brk { self.p | B | U } else { (self.p & !B) | U };
                    CpuBusOp::Write(0x0100 | self.s as u16, flags)
                }
                5 => CpuBusOp::Read(if use_nmi { 0xFFFA } else { 0xFFFE }),
                _ => CpuBusOp::Read(if use_nmi { 0xFFFB } else { 0xFFFF }),
            },
            Seq::Jsr { step, .. } => match step {
                1 | 5 => CpuBusOp::Read(self.pc),
                2 => CpuBusOp::Read(0x0100 | self.s as u16),
                3 => CpuBusOp::Write(0x0100 | self.s as u16, (self.pc >> 8) as u8),
                _ => CpuBusOp::Write(0x0100 | self.s as u16, self.pc as u8),
            },
            Seq::Rti { step, .. } => match step {
                1 => CpuBusOp::Read(self.pc),
                2 => CpuBusOp::Read(0x0100 | self.s as u16),
                _ => CpuBusOp::Read(0x0100 | self.s.wrapping_add(1) as u16),
            },
            Seq::Rts { step, .. } => match step {
                1 | 5 => CpuBusOp::Read(self.pc),
                2 => CpuBusOp::Read(0x0100 | self.s as u16),
                _ => CpuBusOp::Read(0x0100 | self.s.wrapping_add(1) as u16),
            },
            Seq::Push { val } => CpuBusOp::Write(0x0100 | self.s as u16, val),
            Seq::Pull { step, .. } => match step {
                1 => CpuBusOp::Read(self.pc),
                2 => CpuBusOp::Read(0x0100 | self.s as u16),
                _ => CpuBusOp::Read(0x0100 | self.s.wrapping_add(1) as u16),
            },
            Seq::JmpAbs { .. } => CpuBusOp::Read(self.pc),
            Seq::JmpInd { step, ptr, .. } => match step {
                1 | 2 => CpuBusOp::Read(self.pc),
                3 => CpuBusOp::Read(ptr),
                _ => CpuBusOp::Read((ptr & 0xFF00) | (ptr.wrapping_add(1) & 0x00FF)),
            },
            Seq::Addr { mode, step, ptr, lo, hi, .. } => match mode {
                AddrMode::Zp => CpuBusOp::Read(self.pc),
                AddrMode::Zpx | AddrMode::Zpy => match step {
                    1 => CpuBusOp::Read(self.pc),
                    _ => CpuBusOp::Read(ptr as u16),
                },
                AddrMode::Abs => CpuBusOp::Read(self.pc),
                AddrMode::Absx | AddrMode::Absy => match step {
                    1 | 2 => CpuBusOp::Read(self.pc),
                    _ => {
                        let idx = if mode == AddrMode::Absx { self.x } else { self.y };
                        CpuBusOp::Read(((hi as u16) << 8) | (lo.wrapping_add(idx) as u16))
                    }
                },
                AddrMode::Indx => match step {
                    1 => CpuBusOp::Read(self.pc),
                    2 => CpuBusOp::Read(ptr as u16),
                    3 => CpuBusOp::Read(ptr.wrapping_add(self.x) as u16),
                    _ => CpuBusOp::Read(ptr.wrapping_add(self.x).wrapping_add(1) as u16),
                },
                AddrMode::Indy => match step {
                    1 => CpuBusOp::Read(self.pc),
                    2 => CpuBusOp::Read(ptr as u16),
                    3 => CpuBusOp::Read(ptr.wrapping_add(1) as u16),
                    _ => CpuBusOp::Read(((hi as u16) << 8) | (lo.wrapping_add(self.y) as u16)),
                },
            },
            Seq::ExecLoad { addr, .. } => CpuBusOp::Read(addr),
            Seq::ExecStore { addr, val } => CpuBusOp::Write(addr, val),
            Seq::ExecRmw { addr, step, val, res, .. } => match step {
                0 => CpuBusOp::Read(addr),
                1 => CpuBusOp::Write(addr, val),
                _ => CpuBusOp::Write(addr, res),
            },
        }
    }

    fn resolve_target(&mut self, base_hi: u8, addr: u16, crossed: bool, target: TargetOp) -> Seq {
        match target {
            TargetOp::Load(kind) => Seq::ExecLoad { addr, kind },
            TargetOp::StoreA => Seq::ExecStore { addr, val: self.a },
            TargetOp::StoreX => Seq::ExecStore { addr, val: self.x },
            TargetOp::StoreY => Seq::ExecStore { addr, val: self.y },
            TargetOp::StoreAx => Seq::ExecStore { addr, val: self.a & self.x },
            TargetOp::Unstable { reg, set_s } => {
                if set_s {
                    self.s = reg;
                }
                let val = reg & base_hi.wrapping_add(1);
                let eff = if crossed {
                    ((val as u16) << 8) | (addr & 0x00FF)
                } else {
                    addr
                };
                Seq::ExecStore { addr: eff, val }
            }
            TargetOp::Rmw(kind) => Seq::ExecRmw { addr, kind, step: 0, val: 0, res: 0 },
        }
    }

    fn is_write_target(target: TargetOp) -> bool {
        !matches!(target, TargetOp::Load(_))
    }

    pub fn complete_bus_op(&mut self, bus: &mut Bus, data: u8) {
        match self.seq {
            Seq::Boundary => {
                if self.pending != Interrupt::None {
                    let nmi = self.pending == Interrupt::Nmi;
                    if nmi {
                        bus.nmi_pending = false;
                    }
                    self.pending = Interrupt::None;
                    self.seq = Seq::Int { brk: false, use_nmi: nmi, step: 1 };
                } else if self.jammed {
                    self.seq = Seq::Boundary;
                } else {
                    self.i_before = self.p & I;
                    self.cur_op = data;
                    self.pc = self.pc.wrapping_add(1);
                    self.seq = self.decode_opcode(data);
                }
            }
            Seq::Implied(op) => {
                match op {
                    0x08 => {
                        self.seq = Seq::Push { val: self.p | B | U };
                        return;
                    }
                    0x48 => {
                        self.seq = Seq::Push { val: self.a };
                        return;
                    }
                    0x18 => self.p &= !C,
                    0x38 => self.p |= C,
                    0x58 => self.p &= !I,
                    0x78 => self.p |= I,
                    0xB8 => self.p &= !V,
                    0xD8 => self.p &= !D,
                    0xF8 => self.p |= D,
                    0x88 => {
                        self.y = self.y.wrapping_sub(1);
                        self.set_zn(self.y);
                    }
                    0xC8 => {
                        self.y = self.y.wrapping_add(1);
                        self.set_zn(self.y);
                    }
                    0xCA => {
                        self.x = self.x.wrapping_sub(1);
                        self.set_zn(self.x);
                    }
                    0xE8 => {
                        self.x = self.x.wrapping_add(1);
                        self.set_zn(self.x);
                    }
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
                    0x9A => self.s = self.x,
                    0x0A => self.a = self.asl_val(self.a),
                    0x2A => self.a = self.rol_val(self.a),
                    0x4A => self.a = self.lsr_val(self.a),
                    0x6A => self.a = self.ror_val(self.a),
                    _ => {} // NOPs
                }
                self.finish_instruction(bus);
            }
            Seq::Imm(op) => {
                self.pc = self.pc.wrapping_add(1);
                match op {
                    0x09 => {
                        self.a |= data;
                        self.set_zn(self.a);
                    }
                    0x29 => {
                        self.a &= data;
                        self.set_zn(self.a);
                    }
                    0x49 => {
                        self.a ^= data;
                        self.set_zn(self.a);
                    }
                    0x69 => self.adc(data),
                    0xE9 | 0xEB => self.sbc(data),
                    0xA9 => {
                        self.a = data;
                        self.set_zn(self.a);
                    }
                    0xA2 => {
                        self.x = data;
                        self.set_zn(self.x);
                    }
                    0xA0 => {
                        self.y = data;
                        self.set_zn(self.y);
                    }
                    0xC9 => self.compare(self.a, data),
                    0xE0 => self.compare(self.x, data),
                    0xC0 => self.compare(self.y, data),
                    0x0B | 0x2B => {
                        self.a &= data;
                        self.set_zn(self.a);
                        self.set_flag(C, self.a & 0x80 != 0);
                    }
                    0x4B => {
                        self.a &= data;
                        self.a = self.lsr_val(self.a);
                    }
                    0x6B => {
                        self.a &= data;
                        self.a = (self.a >> 1) | ((self.p & C) << 7);
                        self.set_zn(self.a);
                        self.set_flag(C, self.a & 0x40 != 0);
                        self.set_flag(V, ((self.a >> 6) ^ (self.a >> 5)) & 1 != 0);
                    }
                    0x8B => {
                        self.a = (self.a | 0xEE) & self.x & data;
                        self.set_zn(self.a);
                    }
                    0xAB => {
                        self.a = (self.a | 0xEE) & data;
                        self.x = self.a;
                        self.set_zn(self.a);
                    }
                    0xCB => {
                        let ax = self.a & self.x;
                        self.set_flag(C, ax >= data);
                        self.x = ax.wrapping_sub(data);
                        self.set_zn(self.x);
                    }
                    _ => {} // Unofficial immediate NOPs ($80, $82, $89, $C2, $E2, ...)
                }
                self.finish_instruction(bus);
            }
            Seq::Branch { cond, step, target } => match step {
                1 => {
                    self.pc = self.pc.wrapping_add(1);
                    if !cond {
                        self.finish_instruction(bus);
                    } else {
                        let off = data as i8;
                        let tgt = self.pc.wrapping_add(off as u16);
                        self.seq = Seq::Branch { cond, step: 2, target: tgt };
                    }
                }
                2 => {
                    if (target & 0xFF00) == (self.pc & 0xFF00) {
                        self.pc = target;
                        self.finish_instruction(bus);
                    } else {
                        self.seq = Seq::Branch { cond, step: 3, target };
                    }
                }
                _ => {
                    self.pc = target;
                    self.finish_instruction(bus);
                }
            },
            Seq::Int { brk, mut use_nmi, step } => match step {
                1 => {
                    if brk {
                        self.pc = self.pc.wrapping_add(1);
                    }
                    self.seq = Seq::Int { brk, use_nmi, step: 2 };
                }
                2 => {
                    self.s = self.s.wrapping_sub(1);
                    self.seq = Seq::Int { brk, use_nmi, step: 3 };
                }
                3 => {
                    self.s = self.s.wrapping_sub(1);
                    if bus.nmi_pending {
                        use_nmi = true;
                        bus.nmi_pending = false;
                    }
                    self.seq = Seq::Int { brk, use_nmi, step: 4 };
                }
                4 => {
                    self.s = self.s.wrapping_sub(1);
                    self.p |= I;
                    self.seq = Seq::Int { brk, use_nmi, step: 5 };
                }
                5 => {
                    self.pc = (self.pc & 0xFF00) | data as u16;
                    self.seq = Seq::Int { brk, use_nmi, step: 6 };
                }
                _ => {
                    self.pc = (self.pc & 0x00FF) | ((data as u16) << 8);
                    self.seq = Seq::Boundary;
                }
            },
            Seq::Jsr { step, lo } => match step {
                1 => {
                    self.pc = self.pc.wrapping_add(1);
                    self.seq = Seq::Jsr { step: 2, lo: data };
                }
                2 => self.seq = Seq::Jsr { step: 3, lo },
                3 => {
                    self.s = self.s.wrapping_sub(1);
                    self.seq = Seq::Jsr { step: 4, lo };
                }
                4 => {
                    self.s = self.s.wrapping_sub(1);
                    self.seq = Seq::Jsr { step: 5, lo };
                }
                _ => {
                    self.pc = ((data as u16) << 8) | lo as u16;
                    self.finish_instruction(bus);
                }
            },
            Seq::Rti { step, lo } => match step {
                1 => self.seq = Seq::Rti { step: 2, lo },
                2 => self.seq = Seq::Rti { step: 3, lo },
                3 => {
                    self.s = self.s.wrapping_add(1);
                    self.p = (data & !B) | U;
                    self.seq = Seq::Rti { step: 4, lo };
                }
                4 => {
                    self.s = self.s.wrapping_add(1);
                    self.seq = Seq::Rti { step: 5, lo: data };
                }
                _ => {
                    self.s = self.s.wrapping_add(1);
                    self.pc = ((data as u16) << 8) | lo as u16;
                    self.finish_instruction(bus);
                }
            },
            Seq::Rts { step, lo } => match step {
                1 => self.seq = Seq::Rts { step: 2, lo },
                2 => self.seq = Seq::Rts { step: 3, lo },
                3 => {
                    self.s = self.s.wrapping_add(1);
                    self.seq = Seq::Rts { step: 4, lo: data };
                }
                4 => {
                    self.s = self.s.wrapping_add(1);
                    self.pc = ((data as u16) << 8) | lo as u16;
                    self.seq = Seq::Rts { step: 5, lo };
                }
                _ => {
                    self.pc = self.pc.wrapping_add(1);
                    self.finish_instruction(bus);
                }
            },
            Seq::Push { .. } => {
                self.s = self.s.wrapping_sub(1);
                self.finish_instruction(bus);
            }
            Seq::Pull { is_plp, step } => match step {
                1 => self.seq = Seq::Pull { is_plp, step: 2 },
                2 => self.seq = Seq::Pull { is_plp, step: 3 },
                _ => {
                    self.s = self.s.wrapping_add(1);
                    if is_plp {
                        self.p = (data & !B) | U;
                    } else {
                        self.a = data;
                        self.set_zn(self.a);
                    }
                    self.finish_instruction(bus);
                }
            },
            Seq::JmpAbs { step, lo } => match step {
                1 => {
                    self.pc = self.pc.wrapping_add(1);
                    self.seq = Seq::JmpAbs { step: 2, lo: data };
                }
                _ => {
                    self.pc = ((data as u16) << 8) | lo as u16;
                    self.finish_instruction(bus);
                }
            },
            Seq::JmpInd { step, ptr, lo } => match step {
                1 => {
                    self.pc = self.pc.wrapping_add(1);
                    self.seq = Seq::JmpInd { step: 2, ptr: data as u16, lo };
                }
                2 => {
                    self.pc = self.pc.wrapping_add(1);
                    self.seq = Seq::JmpInd { step: 3, ptr: ((data as u16) << 8) | ptr, lo };
                }
                3 => self.seq = Seq::JmpInd { step: 4, ptr, lo: data },
                _ => {
                    self.pc = ((data as u16) << 8) | lo as u16;
                    self.finish_instruction(bus);
                }
            },
            Seq::Addr { mode, step, ptr, lo, hi, target } => match mode {
                AddrMode::Zp => {
                    self.pc = self.pc.wrapping_add(1);
                    self.seq = self.resolve_target(0, data as u16, false, target);
                }
                AddrMode::Zpx | AddrMode::Zpy => match step {
                    1 => {
                        self.pc = self.pc.wrapping_add(1);
                        self.seq = Seq::Addr { mode, step: 2, ptr: data, lo, hi, target };
                    }
                    _ => {
                        let idx = if mode == AddrMode::Zpx { self.x } else { self.y };
                        let addr = ptr.wrapping_add(idx) as u16;
                        self.seq = self.resolve_target(0, addr, false, target);
                    }
                },
                AddrMode::Abs => match step {
                    1 => {
                        self.pc = self.pc.wrapping_add(1);
                        self.seq = Seq::Addr { mode, step: 2, ptr, lo: data, hi, target };
                    }
                    _ => {
                        self.pc = self.pc.wrapping_add(1);
                        let addr = ((data as u16) << 8) | lo as u16;
                        self.seq = self.resolve_target(data, addr, false, target);
                    }
                },
                AddrMode::Absx | AddrMode::Absy => match step {
                    1 => {
                        self.pc = self.pc.wrapping_add(1);
                        self.seq = Seq::Addr { mode, step: 2, ptr, lo: data, hi, target };
                    }
                    2 => {
                        self.pc = self.pc.wrapping_add(1);
                        let idx = if mode == AddrMode::Absx { self.x } else { self.y };
                        let base = ((data as u16) << 8) | lo as u16;
                        let addr = base.wrapping_add(idx as u16);
                        let crossed = (addr & 0xFF00) != (base & 0xFF00);
                        if crossed || Self::is_write_target(target) {
                            self.seq = Seq::Addr { mode, step: 3, ptr, lo, hi: data, target };
                        } else {
                            self.seq = self.resolve_target(data, addr, false, target);
                        }
                    }
                    _ => {
                        let idx = if mode == AddrMode::Absx { self.x } else { self.y };
                        let base = ((hi as u16) << 8) | lo as u16;
                        let addr = base.wrapping_add(idx as u16);
                        let crossed = (addr & 0xFF00) != (base & 0xFF00);
                        self.seq = self.resolve_target(hi, addr, crossed, target);
                    }
                },
                AddrMode::Indx => match step {
                    1 => {
                        self.pc = self.pc.wrapping_add(1);
                        self.seq = Seq::Addr { mode, step: 2, ptr: data, lo, hi, target };
                    }
                    2 => self.seq = Seq::Addr { mode, step: 3, ptr, lo, hi, target },
                    3 => self.seq = Seq::Addr { mode, step: 4, ptr, lo: data, hi, target },
                    _ => {
                        let addr = ((data as u16) << 8) | lo as u16;
                        self.seq = self.resolve_target(data, addr, false, target);
                    }
                },
                AddrMode::Indy => match step {
                    1 => {
                        self.pc = self.pc.wrapping_add(1);
                        self.seq = Seq::Addr { mode, step: 2, ptr: data, lo, hi, target };
                    }
                    2 => self.seq = Seq::Addr { mode, step: 3, ptr, lo: data, hi, target },
                    3 => {
                        let base = ((data as u16) << 8) | lo as u16;
                        let addr = base.wrapping_add(self.y as u16);
                        let crossed = (addr & 0xFF00) != (base & 0xFF00);
                        if crossed || Self::is_write_target(target) {
                            self.seq = Seq::Addr { mode, step: 4, ptr, lo, hi: data, target };
                        } else {
                            self.seq = self.resolve_target(data, addr, false, target);
                        }
                    }
                    _ => {
                        let base = ((hi as u16) << 8) | lo as u16;
                        let addr = base.wrapping_add(self.y as u16);
                        let crossed = (addr & 0xFF00) != (base & 0xFF00);
                        self.seq = self.resolve_target(hi, addr, crossed, target);
                    }
                },
            },
            Seq::ExecLoad { kind, .. } => {
                match kind {
                    LoadKind::Ora => {
                        self.a |= data;
                        self.set_zn(self.a);
                    }
                    LoadKind::And => {
                        self.a &= data;
                        self.set_zn(self.a);
                    }
                    LoadKind::Eor => {
                        self.a ^= data;
                        self.set_zn(self.a);
                    }
                    LoadKind::Adc => self.adc(data),
                    LoadKind::Sbc => self.sbc(data),
                    LoadKind::Lda => {
                        self.a = data;
                        self.set_zn(self.a);
                    }
                    LoadKind::Ldx => {
                        self.x = data;
                        self.set_zn(self.x);
                    }
                    LoadKind::Ldy => {
                        self.y = data;
                        self.set_zn(self.y);
                    }
                    LoadKind::Cmp => self.compare(self.a, data),
                    LoadKind::Cpx => self.compare(self.x, data),
                    LoadKind::Cpy => self.compare(self.y, data),
                    LoadKind::Bit => {
                        self.set_flag(Z, self.a & data == 0);
                        self.set_flag(V, data & 0x40 != 0);
                        self.set_flag(N, data & 0x80 != 0);
                    }
                    LoadKind::Nop => {}
                    LoadKind::Lax => {
                        self.a = data;
                        self.x = data;
                        self.set_zn(self.a);
                    }
                    LoadKind::Las => {
                        let r = data & self.s;
                        self.a = r;
                        self.x = r;
                        self.s = r;
                        self.set_zn(r);
                    }
                }
                self.finish_instruction(bus);
            }
            Seq::ExecStore { .. } => {
                self.finish_instruction(bus);
            }
            Seq::ExecRmw { addr, kind, step, val, res } => match step {
                0 => {
                    self.seq = Seq::ExecRmw { addr, kind, step: 1, val: data, res: 0 };
                }
                1 => {
                    let r = match kind {
                        RmwKind::Asl | RmwKind::Slo => self.asl_val(val),
                        RmwKind::Rol | RmwKind::Rla => self.rol_val(val),
                        RmwKind::Lsr | RmwKind::Sre => self.lsr_val(val),
                        RmwKind::Ror | RmwKind::Rra => self.ror_val(val),
                        RmwKind::Dec => {
                            let r = val.wrapping_sub(1);
                            self.set_zn(r);
                            r
                        }
                        RmwKind::Inc => {
                            let r = val.wrapping_add(1);
                            self.set_zn(r);
                            r
                        }
                        RmwKind::Dcp => val.wrapping_sub(1),
                        RmwKind::Isb => val.wrapping_add(1),
                    };
                    self.seq = Seq::ExecRmw { addr, kind, step: 2, val, res: r };
                }
                _ => {
                    match kind {
                        RmwKind::Slo => {
                            self.a |= res;
                            self.set_zn(self.a);
                        }
                        RmwKind::Rla => {
                            self.a &= res;
                            self.set_zn(self.a);
                        }
                        RmwKind::Sre => {
                            self.a ^= res;
                            self.set_zn(self.a);
                        }
                        RmwKind::Rra => self.adc(res),
                        RmwKind::Dcp => self.compare(self.a, res),
                        RmwKind::Isb => self.sbc(res),
                        _ => {}
                    }
                    self.finish_instruction(bus);
                }
            },
        }
    }

    fn addr_seq(mode: AddrMode, target: TargetOp) -> Seq {
        Seq::Addr { mode, step: 1, ptr: 0, lo: 0, hi: 0, target }
    }

    fn decode_opcode(&mut self, op: u8) -> Seq {
        match op {
            0x00 => Seq::Int { brk: true, use_nmi: false, step: 1 },
            0x20 => Seq::Jsr { step: 1, lo: 0 },
            0x40 => Seq::Rti { step: 1, lo: 0 },
            0x60 => Seq::Rts { step: 1, lo: 0 },
            0x4C => Seq::JmpAbs { step: 1, lo: 0 },
            0x6C => Seq::JmpInd { step: 1, ptr: 0, lo: 0 },
            0x08 | 0x48 => Seq::Implied(op),
            0x28 => Seq::Pull { is_plp: true, step: 1 },
            0x68 => Seq::Pull { is_plp: false, step: 1 },
            0x10 => Seq::Branch { cond: self.p & N == 0, step: 1, target: 0 },
            0x30 => Seq::Branch { cond: self.p & N != 0, step: 1, target: 0 },
            0x50 => Seq::Branch { cond: self.p & V == 0, step: 1, target: 0 },
            0x70 => Seq::Branch { cond: self.p & V != 0, step: 1, target: 0 },
            0x90 => Seq::Branch { cond: self.p & C == 0, step: 1, target: 0 },
            0xB0 => Seq::Branch { cond: self.p & C != 0, step: 1, target: 0 },
            0xD0 => Seq::Branch { cond: self.p & Z == 0, step: 1, target: 0 },
            0xF0 => Seq::Branch { cond: self.p & Z != 0, step: 1, target: 0 },
            0x18 | 0x38 | 0x58 | 0x78 | 0xB8 | 0xD8 | 0xF8
            | 0x88 | 0xA8 | 0xC8 | 0xE8 | 0x98 | 0x8A | 0x9A | 0xAA | 0xBA | 0xCA
            | 0xEA | 0x1A | 0x3A | 0x5A | 0x7A | 0xDA | 0xFA
            | 0x0A | 0x2A | 0x4A | 0x6A => Seq::Implied(op),
            _ => self.decode_grouped(op),
        }
    }

    fn decode_jam_or_nop(&mut self, op: u8) -> Seq {
        if op & 0x1F == 0x12 || op & 0x1F == 0x02 {
            self.jammed = true;
            Seq::Boundary
        } else {
            Seq::Implied(0xEA)
        }
    }

    fn decode_grouped(&mut self, op: u8) -> Seq {
        use AddrMode::*;
        let aaa = op >> 5;
        let bbb = (op >> 2) & 7;
        match op & 3 {
            1 => {
                if bbb == 2 {
                    return Seq::Imm(op);
                }
                let mode = [Indx, Zp, Zp, Abs, Indy, Zpx, Absy, Absx][bbb as usize];
                let target = match aaa {
                    0 => TargetOp::Load(LoadKind::Ora),
                    1 => TargetOp::Load(LoadKind::And),
                    2 => TargetOp::Load(LoadKind::Eor),
                    3 => TargetOp::Load(LoadKind::Adc),
                    4 => TargetOp::StoreA,
                    5 => TargetOp::Load(LoadKind::Lda),
                    6 => TargetOp::Load(LoadKind::Cmp),
                    _ => TargetOp::Load(LoadKind::Sbc),
                };
                Self::addr_seq(mode, target)
            }
            2 => {
                let xy_swap = aaa == 4 || aaa == 5;
                if bbb == 0 {
                    if aaa == 5 || aaa >= 4 {
                        return Seq::Imm(op);
                    } else {
                        self.jammed = true;
                        return Seq::Boundary;
                    }
                }
                let mode = match bbb {
                    1 => Zp,
                    3 => Abs,
                    5 if xy_swap => Zpy,
                    5 => Zpx,
                    7 if xy_swap => Absy,
                    7 => Absx,
                    _ => return self.decode_jam_or_nop(op),
                };
                let target = match aaa {
                    0 => TargetOp::Rmw(RmwKind::Asl),
                    1 => TargetOp::Rmw(RmwKind::Rol),
                    2 => TargetOp::Rmw(RmwKind::Lsr),
                    3 => TargetOp::Rmw(RmwKind::Ror),
                    4 if mode == Absy => TargetOp::Unstable { reg: self.x, set_s: false },
                    4 => TargetOp::StoreX,
                    5 => TargetOp::Load(LoadKind::Ldx),
                    6 => TargetOp::Rmw(RmwKind::Dec),
                    _ => TargetOp::Rmw(RmwKind::Inc),
                };
                Self::addr_seq(mode, target)
            }
            0 => {
                if bbb == 0 {
                    if matches!(aaa, 4 | 5 | 6 | 7 | 0 | 1 | 2 | 3) {
                        return Seq::Imm(op);
                    }
                }
                let mode = match bbb {
                    1 => Zp,
                    3 => Abs,
                    5 => Zpx,
                    7 => Absx,
                    _ => return self.decode_jam_or_nop(op),
                };
                let target = match (aaa, mode) {
                    (1, Zp) | (1, Abs) => TargetOp::Load(LoadKind::Bit),
                    (4, Absx) => TargetOp::Unstable { reg: self.y, set_s: false },
                    (4, _) => TargetOp::StoreY,
                    (5, _) => TargetOp::Load(LoadKind::Ldy),
                    (6, Zp) | (6, Abs) => TargetOp::Load(LoadKind::Cpy),
                    (7, Zp) | (7, Abs) => TargetOp::Load(LoadKind::Cpx),
                    _ => TargetOp::Load(LoadKind::Nop),
                };
                Self::addr_seq(mode, target)
            }
            _ => {
                if bbb == 2 {
                    return Seq::Imm(op);
                }
                let xy_swap = aaa == 4 || aaa == 5;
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
                let target = match aaa {
                    0 => TargetOp::Rmw(RmwKind::Slo),
                    1 => TargetOp::Rmw(RmwKind::Rla),
                    2 => TargetOp::Rmw(RmwKind::Sre),
                    3 => TargetOp::Rmw(RmwKind::Rra),
                    4 => match op {
                        0x93 | 0x9F => TargetOp::Unstable { reg: self.a & self.x, set_s: false },
                        0x9B => TargetOp::Unstable { reg: self.a & self.x, set_s: true },
                        _ => TargetOp::StoreAx,
                    },
                    5 if op == 0xBB => TargetOp::Load(LoadKind::Las),
                    5 => TargetOp::Load(LoadKind::Lax),
                    6 => TargetOp::Rmw(RmwKind::Dcp),
                    _ => TargetOp::Rmw(RmwKind::Isb),
                };
                Self::addr_seq(mode, target)
            }
        }
    }
}
EOF_CPU_RS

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
const NOISE_PERIOD: [u16; 16] =
    [4, 8, 16, 32, 64, 96, 128, 160, 202, 254, 380, 508, 762, 1016, 2034, 4068];

/// DMC output periods in CPU cycles (NTSC).
const DMC_RATE: [u16; 16] =
    [428, 380, 340, 320, 286, 254, 226, 214, 190, 160, 142, 128, 106, 84, 72, 54];

/// CPU clock is 236.25 MHz / 11 / 12 = 39375000 / 22 Hz. The resampler
/// steps a fixed-point phase by `SAMPLE_RATE * 22` per CPU cycle and emits
/// a sample each time it passes 39375000, which is exact.
pub const SAMPLE_RATE: u32 = 44_100;
const PHASE_STEP: u32 = SAMPLE_RATE * 22;
const PHASE_WRAP: u32 = 39_375_000;

#[derive(Default)]
struct Envelope {
    start: bool,
    looping: bool,
    constant: bool,
    volume: u8,
    divider: u8,
    decay: u8,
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

#[derive(Default)]
struct Pulse {
    ones_complement: bool,
    enabled: bool,
    duty: u8,
    halt: bool,
    env: Envelope,
    sweep_enabled: bool,
    sweep_period: u8,
    sweep_negate: bool,
    sweep_shift: u8,
    sweep_reload: bool,
    sweep_divider: u8,
    period: u16,
    timer: u16,
    seq: u8,
    length: u8,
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

#[derive(Default)]
struct Triangle {
    enabled: bool,
    control: bool,
    linear_load: u8,
    linear: u8,
    linear_reload: bool,
    period: u16,
    timer: u16,
    seq: u8,
    length: u8,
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

struct Noise {
    enabled: bool,
    halt: bool,
    env: Envelope,
    mode: bool,
    period: u16,
    timer: u16,
    lfsr: u16,
    length: u8,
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

struct Dmc {
    irq_enabled: bool,
    looping: bool,
    period: u16,
    timer: u16,
    level: u8,
    sample_addr: u16,
    sample_len: u16,
    addr: u16,
    remaining: u16,
    shift: u8,
    bits: u8,
    silence: bool,
    buffer: Option<u8>,
    irq: bool,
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

    fn clock_timer(&mut self) -> bool {
        if self.timer > 0 {
            self.timer -= 1;
            return false;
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
            return self.buffer.is_none() && self.remaining > 0;
        }
        false
    }
}

pub struct Apu {
    pulse1: Pulse,
    pulse2: Pulse,
    triangle: Triangle,
    noise: Noise,
    dmc: Dmc,

    five_step: bool,
    irq_inhibit: bool,
    frame_irq: bool,
    frame_cycle: u32,
    pending_reset: u8,

    pulse_table: [f32; 31],
    tnd_table: [f32; 203],
    phase: u32,
    acc: f32,
    acc_n: u32,
    hp_prev_in: f32,
    hp_prev_out: f32,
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

    pub fn dmc_remaining(&self) -> u16 {
        self.dmc.remaining
    }

    /// Address the DMC wants to read, if its sample buffer is empty and
    /// bytes remain.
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
    pub fn clock(&mut self, cycle: u64) -> bool {
        self.clock_frame_counter();
        self.triangle.clock_timer();
        self.noise.clock_timer();
        let reload_req = self.dmc.clock_timer();
        if cycle & 1 == 0 {
            self.pulse1.clock_timer();
            self.pulse2.clock_timer();
        }
        self.mix();
        reload_req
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

cat <<'EOF_NESCTL_RS' > /app/src/bin/nesctl.rs
use std::env;
use std::fs;
use std::process;

use nes_rt::{BusMaster, CycleKind, Nes};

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

fn kind_name(k: CycleKind) -> &'static str {
    match k {
        CycleKind::CpuRead => "cpu_read",
        CycleKind::CpuWrite => "cpu_write",
        CycleKind::DmaHalt => "dma_halt",
        CycleKind::DmaDummy => "dma_dummy",
        CycleKind::DmaAlign => "dma_align",
        CycleKind::OamRead => "oam_read",
        CycleKind::OamWrite => "oam_write",
        CycleKind::DmcRead => "dmc_read",
    }
}

fn master_name(m: BusMaster) -> &'static str {
    match m {
        BusMaster::Cpu => "cpu",
        BusMaster::OamDma => "oam_dma",
        BusMaster::DmcDma => "dmc_dma",
    }
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.len() < 2 {
        eprintln!("usage: nesctl <info|run|dma-trace> <rom.nes> [--frames N] [--max-events M] [--output out.json]");
        process::exit(2);
    }
    let cmd = args[0].as_str();
    let rom_path = &args[1];
    let mut frames: usize = 60;
    let mut max_events: usize = 64;
    let mut out_path: Option<String> = None;

    let mut i = 2;
    while i < args.len() {
        match args[i].as_str() {
            "--frames" => {
                i += 1;
                frames = args.get(i).and_then(|s| s.parse().ok()).unwrap_or(60);
            }
            "--max-events" => {
                i += 1;
                max_events = args.get(i).and_then(|s| s.parse().ok()).unwrap_or(64);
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
            let fhash = frame_hash(nes.frame());
            let ahash = audio_hash(&all_audio);
            let json = format!(
                "{{\"frames\":{},\"cycles\":{},\"audio_samples\":{},\"frame_hash\":\"{:016x}\",\"audio_hash\":\"{:016x}\"}}\n",
                frames, nes.bus.cycles, total_samples, fhash, ahash
            );
            if let Some(p) = out_path {
                fs::write(p, &json).expect("write output json");
            } else {
                print!("{json}");
            }
        }
        "dma-trace" => {
            let start_cycles = nes.bus.cycles;
            let mut events_json = Vec::new();
            for _ in 0..frames {
                nes.bus.ppu.frame_done = false;
                while !nes.bus.ppu.frame_done {
                    let tr = nes.step_cycle();
                    if tr.master != BusMaster::Cpu && events_json.len() < max_events {
                        let ph = match tr.phantom_read {
                            Some(a) => format!("{a}"),
                            None => "null".to_string(),
                        };
                        events_json.push(format!(
                            "{{\"cycle\":{},\"is_put\":{},\"master\":\"{}\",\"kind\":\"{}\",\"addr\":{},\"data\":{},\"pc\":{},\"scanline\":{},\"dot\":{},\"phantom_read\":{}}}",
                            tr.cycle,
                            tr.is_put,
                            master_name(tr.master),
                            kind_name(tr.kind),
                            tr.addr,
                            tr.data,
                            tr.pc,
                            tr.scanline,
                            tr.dot,
                            ph
                        ));
                    }
                }
                nes.audio().clear();
            }
            let elapsed = nes.bus.cycles - start_cycles;
            let st = &nes.bus.dma_stats;
            let json = format!(
                "{{\n  \"frames\": {},\n  \"total_cpu_cycles\": {},\n  \"oam_dma_count\": {},\n  \"dmc_dma_count\": {},\n  \"dma_stall_cycles\": {},\n  \"overlap_events\": {},\n  \"phantom_reads\": {},\n  \"events\": [{}]\n}}\n",
                frames,
                elapsed,
                st.oam_dma_count,
                st.dmc_dma_count,
                st.dma_stall_cycles,
                st.overlap_events,
                st.phantom_reads,
                events_json.join(",")
            );
            if let Some(p) = out_path {
                fs::write(p, &json).expect("write dma-trace json");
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
/app/target/release/nesctl run /app/fixtures/boot_nrom.nes --frames 60
