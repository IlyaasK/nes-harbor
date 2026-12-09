#!/bin/bash
set -euo pipefail
cd /app

cat <<'EOF_CART_RS' > /app/src/cart.rs
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mirroring {
    Horizontal,
    Vertical,
    SingleLow,
    SingleHigh,
    FourScreen,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PpuBusEventKind {
    A12Clock,
    Mmc3Irq,
    LatchSwitch,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PpuBusEvent {
    pub ppu_clock: u64,
    pub scanline: u16,
    pub dot: u16,
    pub addr: u16,
    pub kind: PpuBusEventKind,
}

#[derive(Clone, Debug, Default)]
pub struct PpuTraceStats {
    pub a12_clocks: u64,
    pub mmc3_irqs: u64,
    pub latch_switches: u64,
    pub sprite_overflow_frames: u64,
    pub max_events: usize,
    pub events: Vec<PpuBusEvent>,
}

#[derive(Default)]
struct Mmc1 {
    shift: u8,
    count: u8,
    control: u8,
    chr0: u8,
    chr1: u8,
    prg: u8,
    last_write_cycle: u64,
}

struct Mmc3 {
    select: u8,
    regs: [u8; 8],
    irq_latch: u8,
    irq_counter: u8,
    irq_reload: bool,
    irq_enabled: bool,
    irq_pending: bool,
    wram_enabled: bool,
    wram_write_protect: bool,
    a12_high: bool,
    a12_low_since: u64,
}

impl Default for Mmc3 {
    fn default() -> Self {
        Mmc3 {
            select: 0,
            regs: [0; 8],
            irq_latch: 0,
            irq_counter: 0,
            irq_reload: false,
            irq_enabled: false,
            irq_pending: false,
            wram_enabled: true,
            wram_write_protect: false,
            a12_high: false,
            a12_low_since: 0,
        }
    }
}

struct Mmc2Mmc4 {
    is_mmc4: bool,
    prg_bank: u8,
    fd0: u8,
    fe0: u8,
    fd1: u8,
    fe1: u8,
    latch0_fe: bool,
    latch1_fe: bool,
}

impl Mmc2Mmc4 {
    fn new(is_mmc4: bool) -> Self {
        Mmc2Mmc4 {
            is_mmc4,
            prg_bank: 0,
            fd0: 0,
            fe0: 0,
            fd1: 0,
            fe1: 0,
            latch0_fe: true,
            latch1_fe: true,
        }
    }
}

enum Mapper {
    Nrom,
    Mmc1(Mmc1),
    Uxrom,
    Cnrom,
    Mmc3(Mmc3),
    Mmc2Mmc4(Mmc2Mmc4),
}

pub struct Cart {
    prg: Vec<u8>,
    chr: Vec<u8>,
    chr_is_ram: bool,
    prg_ram: Vec<u8>,
    prg_map: [usize; 4],
    chr_map: [usize; 8],
    mirroring: Mirroring,
    four_screen: bool,
    mapper: Mapper,
    pub stats: PpuTraceStats,
}

impl Cart {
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
            let junk = rom[12..16].iter().any(|&b| b != 0);
            let hi = if junk { 0 } else { f7 & 0xF0 };
            (rom[4] as usize, rom[5] as usize, ((f6 >> 4) | hi) as u16)
        };

        let mut offset = 16;
        if f6 & 0x04 != 0 {
            offset += 512;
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
            9 => Mapper::Mmc2Mmc4(Mmc2Mmc4::new(false)),
            10 => Mapper::Mmc2Mmc4(Mmc2Mmc4::new(true)),
            _ => return None,
        };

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
            stats: PpuTraceStats::default(),
        };
        cart.update_banks(0);
        Some(cart)
    }

    fn prg_banks_8k(&self) -> usize {
        (self.prg.len() / 0x2000).max(1)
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

    fn update_banks(&mut self, discrete: u8) {
        let last16 = (self.prg.len() / 0x4000).saturating_sub(1);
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
                if !self.four_screen {
                    self.mirroring = match control & 3 {
                        0 => Mirroring::SingleLow,
                        1 => Mirroring::SingleHigh,
                        2 => Mirroring::Vertical,
                        _ => Mirroring::Horizontal,
                    };
                }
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
                let second_last = self.prg_banks_8k().saturating_sub(2);
                let last = self.prg_banks_8k().saturating_sub(1);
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
            Mapper::Mmc2Mmc4(m) => {
                let is_mmc4 = m.is_mmc4;
                let prg_bank = m.prg_bank as usize & 0x0F;
                let b0 = if m.latch0_fe { m.fe0 } else { m.fd0 } as usize;
                let b1 = if m.latch1_fe { m.fe1 } else { m.fd1 } as usize;
                let n8 = self.prg_banks_8k();
                if is_mmc4 {
                    self.set_prg_16k(0, prg_bank);
                    self.set_prg_16k(1, last16);
                } else {
                    self.set_prg_8k(0, prg_bank);
                    self.set_prg_8k(1, n8.saturating_sub(3));
                    self.set_prg_8k(2, n8.saturating_sub(2));
                    self.set_prg_8k(3, n8.saturating_sub(1));
                }
                self.set_chr_4k(0, b0);
                self.set_chr_4k(1, b1);
            }
        }
    }

    pub fn cpu_read(&self, addr: u16) -> Option<u8> {
        match addr {
            0x8000..=0xFFFF => {
                let slot = (addr as usize >> 13) & 3;
                Some(self.prg[self.prg_map[slot] + (addr as usize & 0x1FFF)])
            }
            0x6000..=0x7FFF if !self.prg_ram.is_empty() => {
                if let Mapper::Mmc3(m) = &self.mapper {
                    if !m.wram_enabled {
                        return None;
                    }
                }
                Some(self.prg_ram[(addr as usize - 0x6000) % self.prg_ram.len()])
            }
            _ => None,
        }
    }

    pub fn cpu_write(&mut self, addr: u16, val: u8, cycle: u64) {
        if (0x6000..0x8000).contains(&addr) {
            if let Mapper::Mmc3(m) = &self.mapper {
                if !m.wram_enabled || m.wram_write_protect {
                    return;
                }
            }
            if !self.prg_ram.is_empty() {
                let len = self.prg_ram.len();
                self.prg_ram[(addr as usize - 0x6000) % len] = val;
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
            Mapper::Mmc3(m) => match ((addr >> 13) & 3, addr & 1) {
                (0, 0) => m.select = val,
                (0, _) => m.regs[(m.select & 7) as usize] = val,
                (1, 0) => {
                    if !self.four_screen {
                        self.mirroring =
                            if val & 1 == 0 { Mirroring::Vertical } else { Mirroring::Horizontal };
                    }
                }
                (1, _) => {
                    m.wram_enabled = val & 0x80 != 0;
                    m.wram_write_protect = val & 0x40 != 0;
                }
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
            Mapper::Mmc2Mmc4(m) => match (addr >> 12) & 7 {
                2 => m.prg_bank = val & 0x0F,
                3 => m.fd0 = val & 0x1F,
                4 => m.fe0 = val & 0x1F,
                5 => m.fd1 = val & 0x1F,
                6 => m.fe1 = val & 0x1F,
                7 => {
                    if !self.four_screen {
                        self.mirroring =
                            if val & 1 == 0 { Mirroring::Vertical } else { Mirroring::Horizontal };
                    }
                }
                _ => {}
            },
        }
        self.update_banks(discrete);
    }

    fn record_event(&mut self, ev: PpuBusEvent) {
        if self.stats.max_events > 0 && self.stats.events.len() < self.stats.max_events {
            self.stats.events.push(ev);
        }
    }

    pub fn notify_ppu_addr(&mut self, addr: u16, ppu_clock: u64, scanline: u16, dot: u16) {
        let a12 = (addr & 0x1000) != 0;
        let mut clocked = false;
        let mut irq_fired = false;
        if let Mapper::Mmc3(m) = &mut self.mapper {
            if !a12 {
                if m.a12_high {
                    m.a12_high = false;
                    m.a12_low_since = ppu_clock;
                }
            } else if !m.a12_high {
                m.a12_high = true;
                if ppu_clock >= m.a12_low_since.saturating_add(12) {
                    clocked = true;
                    if m.irq_counter == 0 || m.irq_reload {
                        m.irq_counter = m.irq_latch;
                        m.irq_reload = false;
                    } else {
                        m.irq_counter -= 1;
                    }
                    if m.irq_counter == 0 && m.irq_enabled {
                        m.irq_pending = true;
                        irq_fired = true;
                    }
                }
            }
        }
        if clocked {
            self.stats.a12_clocks += 1;
            self.record_event(PpuBusEvent {
                ppu_clock,
                scanline,
                dot,
                addr: addr & 0x3FFF,
                kind: PpuBusEventKind::A12Clock,
            });
        }
        if irq_fired {
            self.stats.mmc3_irqs += 1;
            self.record_event(PpuBusEvent {
                ppu_clock,
                scanline,
                dot,
                addr: addr & 0x3FFF,
                kind: PpuBusEventKind::Mmc3Irq,
            });
        }
    }

    pub fn chr_read(&self, addr: u16) -> u8 {
        let a = addr as usize & 0x1FFF;
        self.chr[(self.chr_map[a >> 10] + (a & 0x3FF)) % self.chr.len()]
    }

    pub fn chr_fetch_pattern(
        &mut self,
        addr: u16,
        ppu_clock: u64,
        scanline: u16,
        dot: u16,
    ) -> u8 {
        self.notify_ppu_addr(addr, ppu_clock, scanline, dot);
        let a = addr & 0x1FFF;
        let val = self.chr_read(a);
        let mut switched = false;
        if let Mapper::Mmc2Mmc4(m) = &mut self.mapper {
            let old0 = m.latch0_fe;
            let old1 = m.latch1_fe;
            if m.is_mmc4 {
                match a {
                    0x0FD8..=0x0FDF => m.latch0_fe = false,
                    0x0FE8..=0x0FEF => m.latch0_fe = true,
                    0x1FD8..=0x1FDF => m.latch1_fe = false,
                    0x1FE8..=0x1FEF => m.latch1_fe = true,
                    _ => {}
                }
            } else {
                match a {
                    0x0FD8 => m.latch0_fe = false,
                    0x0FE8 => m.latch0_fe = true,
                    0x1FD8..=0x1FDF => m.latch1_fe = false,
                    0x1FE8..=0x1FEF => m.latch1_fe = true,
                    _ => {}
                }
            }
            if m.latch0_fe != old0 || m.latch1_fe != old1 {
                switched = true;
            }
        }
        if switched {
            self.update_banks(0);
            self.stats.latch_switches += 1;
            self.record_event(PpuBusEvent {
                ppu_clock,
                scanline,
                dot,
                addr: a,
                kind: PpuBusEventKind::LatchSwitch,
            });
        }
        val
    }

    pub fn chr_write(&mut self, addr: u16, val: u8) {
        if self.chr_is_ram {
            let a = addr as usize & 0x1FFF;
            let len = self.chr.len();
            self.chr[(self.chr_map[a >> 10] + (a & 0x3FF)) % len] = val;
        }
    }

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

    pub fn irq(&self) -> bool {
        matches!(&self.mapper, Mapper::Mmc3(m) if m.irq_pending)
    }
}
EOF_CART_RS

cat <<'EOF_PPU_RS' > /app/src/ppu.rs
use crate::cart::Cart;

pub const WIDTH: usize = 256;
pub const HEIGHT: usize = 240;
pub const PIXELS: usize = WIDTH * HEIGHT;

const PRE_RENDER: u16 = 261;

pub struct Ppu {
    ctrl: u8,
    mask: u8,
    status: u8,
    oam_addr: u8,
    pub oam: [u8; 256],
    pub soam: [u8; 32],
    vram: [u8; 4096],
    palette: [u8; 32],

    v: u16,
    t: u16,
    x: u8,
    w: bool,
    read_buffer: u8,
    io_latch: u8,

    pub scanline: u16,
    pub dot: u16,
    pub ppu_clock: u64,
    odd_frame: bool,
    suppress_vbl: bool,
    nmi_cancel: bool,
    pub frame_done: bool,
    overflow_this_frame: bool,

    // Background pipeline
    nt_byte: u8,
    at_bits: u8,
    pat_lo: u8,
    pat_hi: u8,
    bg_lo: u16,
    bg_hi: u16,
    at_lo: u16,
    at_hi: u16,

    // Per-dot sprite evaluation state (dots 1..=256)
    oam_eval_latch: u8,
    eval_n: u8,
    eval_m: u8,
    eval_copy_rem: u8,
    eval_overflow_rem: u8,
    eval_done: bool,
    eval_zero_next: bool,
    soam_count: usize,

    // Per-dot sprite fetch state (dots 257..=320)
    fetch_sp_count: usize,
    fetch_sp_zero: bool,
    cur_sp_pat_addr: u16,
    cur_sp_lo: u8,
    next_sp_lo: [u8; 8],
    next_sp_hi: [u8; 8],
    next_sp_attr: [u8; 8],
    next_sp_x: [u8; 8],

    // Active scanline sprite renderers (dots 1..=256)
    sp_count: usize,
    sp_lo: [u8; 8],
    sp_hi: [u8; 8],
    sp_attr: [u8; 8],
    sp_x: [u8; 8],
    sp_zero_in_line: bool,

    frame: Box<[u16; PIXELS]>,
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
            soam: [0xFF; 32],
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
            ppu_clock: 0,
            odd_frame: false,
            suppress_vbl: false,
            nmi_cancel: false,
            frame_done: false,
            overflow_this_frame: false,
            nt_byte: 0,
            at_bits: 0,
            pat_lo: 0,
            pat_hi: 0,
            bg_lo: 0,
            bg_hi: 0,
            at_lo: 0,
            at_hi: 0,
            oam_eval_latch: 0xFF,
            eval_n: 0,
            eval_m: 0,
            eval_copy_rem: 0,
            eval_overflow_rem: 0,
            eval_done: false,
            eval_zero_next: false,
            soam_count: 0,
            fetch_sp_count: 0,
            fetch_sp_zero: false,
            cur_sp_pat_addr: 0,
            cur_sp_lo: 0,
            next_sp_lo: [0; 8],
            next_sp_hi: [0; 8],
            next_sp_attr: [0; 8],
            next_sp_x: [0; 8],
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

    pub fn nmi_line(&self) -> bool {
        self.status & 0x80 != 0 && self.ctrl & 0x80 != 0
    }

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

    fn mem_read_bus(&mut self, addr: u16, cart: &mut Cart) -> u8 {
        let addr = addr & 0x3FFF;
        match addr {
            0x0000..=0x1FFF => cart.chr_fetch_pattern(addr, self.ppu_clock, self.scanline, self.dot),
            0x2000..=0x3EFF => {
                cart.notify_ppu_addr(addr, self.ppu_clock, self.scanline, self.dot);
                self.vram[cart.nt_index(addr)]
            }
            _ => self.palette[Self::palette_index(addr)],
        }
    }

    fn mem_write_bus(&mut self, addr: u16, val: u8, cart: &mut Cart) {
        let addr = addr & 0x3FFF;
        match addr {
            0x0000..=0x1FFF => {
                cart.notify_ppu_addr(addr, self.ppu_clock, self.scanline, self.dot);
                cart.chr_write(addr, val);
            }
            0x2000..=0x3EFF => {
                cart.notify_ppu_addr(addr, self.ppu_clock, self.scanline, self.dot);
                self.vram[cart.nt_index(addr)] = val;
            }
            _ => self.palette[Self::palette_index(addr)] = val & 0x3F,
        }
    }

    pub fn read_reg(&mut self, reg: u16, cart: &mut Cart) -> u8 {
        let val = match reg & 7 {
            2 => {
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
                if self.rendering() && self.scanline < 240 && (1..=340).contains(&self.dot) {
                    self.oam_eval_latch
                } else {
                    let b = self.oam[self.oam_addr as usize];
                    if self.oam_addr & 3 == 2 { b & 0xE3 } else { b }
                }
            }
            7 => {
                let addr = self.v & 0x3FFF;
                let v = if addr >= 0x3F00 {
                    let under = addr - 0x1000;
                    cart.notify_ppu_addr(under, self.ppu_clock, self.scanline, self.dot);
                    self.read_buffer = self.vram[cart.nt_index(under)];
                    (self.palette[Self::palette_index(addr)] & 0x3F) | (self.io_latch & 0xC0)
                } else {
                    let b = self.read_buffer;
                    // $2007 CPU reads notify A12 via mem_read_bus (NOTE: on MMC2/MMC4, $2007 pattern reads ALSO fetch CHR!)
                    self.read_buffer = self.mem_read_bus(addr, cart);
                    b
                };
                self.increment_v(cart);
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
                let idx = self.oam_addr as usize;
                self.oam[idx] = if idx & 3 == 2 { val & 0xE3 } else { val };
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
                    if !self.rendering() || (self.scanline >= 240 && self.scanline != PRE_RENDER) {
                        cart.notify_ppu_addr(self.v & 0x3FFF, self.ppu_clock, self.scanline, self.dot);
                    }
                }
                self.w = !self.w;
            }
            7 => {
                let addr = self.v;
                self.mem_write_bus(addr, val, cart);
                self.increment_v(cart);
            }
            _ => {}
        }
    }

    fn increment_v(&mut self, cart: &mut Cart) {
        let step = if self.ctrl & 0x04 != 0 { 32 } else { 1 };
        self.v = self.v.wrapping_add(step) & 0x7FFF;
        if !self.rendering() || (self.scanline >= 240 && self.scanline != PRE_RENDER) {
            cart.notify_ppu_addr(self.v & 0x3FFF, self.ppu_clock, self.scanline, self.dot);
        }
    }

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

    fn attr_addr(&self) -> u16 {
        let v = self.v;
        0x23C0 | (v & 0x0C00) | ((v >> 4) & 0x38) | ((v >> 2) & 0x07)
    }

    fn bg_pattern_addr(&self) -> u16 {
        ((self.ctrl as u16 & 0x10) << 8) + self.nt_byte as u16 * 16 + ((self.v >> 12) & 7)
    }

    fn bg_fetch(&mut self, cart: &mut Cart) {
        match (self.dot - 1) % 8 {
            0 => {
                self.load_bg_shifters();
                let addr = 0x2000 | (self.v & 0x0FFF);
                self.nt_byte = self.mem_read_bus(addr, cart);
            }
            2 => {
                let v = self.v;
                let addr = self.attr_addr();
                let shift = ((v >> 4) & 4) | (v & 2);
                self.at_bits = (self.mem_read_bus(addr, cart) >> shift) & 3;
            }
            4 => {
                let addr = self.bg_pattern_addr();
                self.pat_lo = self.mem_read_bus(addr, cart);
            }
            6 => {
                let addr = self.bg_pattern_addr() + 8;
                self.pat_hi = self.mem_read_bus(addr, cart);
            }
            7 => self.inc_coarse_x(),
            _ => {}
        }
    }

    fn sprite_eval_dot(&mut self) {
        let dot = self.dot;
        let line = self.scanline;
        let height = self.sprite_height();

        if (1..=64).contains(&dot) {
            self.oam_eval_latch = 0xFF;
            if dot & 1 == 0 {
                self.soam[((dot - 1) / 2) as usize] = 0xFF;
            }
            if dot == 64 {
                self.eval_n = (self.oam_addr >> 2) & 63;
                self.eval_m = self.oam_addr & 3;
                self.eval_copy_rem = 0;
                self.eval_overflow_rem = 0;
                self.eval_done = false;
                self.eval_zero_next = false;
                self.soam_count = 0;
            }
            return;
        }

        // Dots 65..=256
        if dot & 1 == 1 {
            let idx = ((self.eval_n * 4 + self.eval_m) & 0xFF) as usize;
            let raw = self.oam[idx];
            self.oam_eval_latch = if idx & 3 == 2 { raw & 0xE3 } else { raw };
        } else if !self.eval_done {
            if self.soam_count < 8 {
                if self.eval_copy_rem == 0 {
                    self.soam[self.soam_count * 4] = self.oam_eval_latch;
                    let y = self.oam_eval_latch as u16;
                    if line >= y && line - y < height {
                        if dot == 66 {
                            self.eval_zero_next = true;
                        }
                        self.eval_copy_rem = 3;
                        let next = (self.eval_n * 4 + self.eval_m).wrapping_add(1);
                        self.eval_n = (next >> 2) & 63;
                        self.eval_m = next & 3;
                    } else {
                        self.eval_n = (self.eval_n + 1) & 63;
                        if self.eval_n == 0 {
                            self.eval_done = true;
                        }
                    }
                } else {
                    let byte_slot = (4 - self.eval_copy_rem) as usize;
                    self.soam[self.soam_count * 4 + byte_slot] = self.oam_eval_latch;
                    self.eval_copy_rem -= 1;
                    let next = (self.eval_n * 4 + self.eval_m).wrapping_add(1);
                    self.eval_n = (next >> 2) & 63;
                    self.eval_m = next & 3;
                    if self.eval_copy_rem == 0 {
                        self.soam_count += 1;
                        if self.eval_n == 0 {
                            self.eval_done = true;
                        }
                    }
                }
            } else if self.eval_overflow_rem == 0 {
                let y = self.oam_eval_latch as u16;
                if line >= y && line - y < height {
                    if self.status & 0x20 == 0 {
                        self.overflow_this_frame = true;
                    }
                    self.status |= 0x20;
                    self.eval_overflow_rem = 3;
                    let next = (self.eval_n * 4 + self.eval_m).wrapping_add(1);
                    self.eval_n = (next >> 2) & 63;
                    self.eval_m = next & 3;
                } else {
                    // Hardware diagonal (n, m) increment bug!
                    self.eval_n = (self.eval_n + 1) & 63;
                    self.eval_m = (self.eval_m + 1) & 3;
                    if self.eval_n == 0 {
                        self.eval_done = true;
                    }
                }
            } else {
                self.eval_overflow_rem -= 1;
                let next = (self.eval_n * 4 + self.eval_m).wrapping_add(1);
                self.eval_n = (next >> 2) & 63;
                self.eval_m = next & 3;
                if self.eval_overflow_rem == 0 {
                    self.eval_done = true;
                }
            }
        }
    }

    fn compute_sprite_pattern_addr(&self, slot: usize, visible: bool) -> u16 {
        let height = self.sprite_height();
        if !visible || slot >= self.fetch_sp_count {
            return if height == 16 {
                0x1FF0
            } else {
                ((self.ctrl as u16 & 0x08) << 9) | 0x0FF0
            };
        }
        let y = self.soam[slot * 4] as u16;
        let tile = self.soam[slot * 4 + 1] as u16;
        let attr = self.soam[slot * 4 + 2];
        let mut row = self.scanline.saturating_sub(y);
        if row >= height {
            row = 0;
        }
        if attr & 0x80 != 0 {
            row = height - 1 - row;
        }
        if height == 16 {
            let table = (tile & 1) * 0x1000;
            let mut t = tile & 0xFE;
            if row >= 8 {
                t += 1;
                row -= 8;
            }
            table + t * 16 + row
        } else {
            ((self.ctrl as u16 & 0x08) << 9) + tile * 16 + row
        }
    }

    fn sprite_fetch_dot(&mut self, visible: bool, cart: &mut Cart) {
        let dot = self.dot;
        self.oam_addr = 0;
        if dot == 257 {
            self.fetch_sp_count = if visible { self.soam_count } else { 0 };
            self.fetch_sp_zero = visible && self.eval_zero_next;
        }
        let slot = ((dot - 257) / 8) as usize;
        let phase = (dot - 257) % 8;
        if visible {
            self.oam_eval_latch = self.soam[slot * 4 + (phase.min(3) as usize)];
        }
        match phase {
            0 => {
                let addr = 0x2000 | (self.v & 0x0FFF);
                let _ = self.mem_read_bus(addr, cart);
            }
            2 => {
                let addr = self.attr_addr();
                let _ = self.mem_read_bus(addr, cart);
            }
            4 => {
                let pat = self.compute_sprite_pattern_addr(slot, visible);
                self.cur_sp_pat_addr = pat;
                self.cur_sp_lo = self.mem_read_bus(pat, cart);
            }
            6 => {
                let pat = self.cur_sp_pat_addr + 8;
                let mut hi = self.mem_read_bus(pat, cart);
                let mut lo = self.cur_sp_lo;
                if slot < self.fetch_sp_count {
                    let attr = self.soam[slot * 4 + 2];
                    if attr & 0x40 != 0 {
                        lo = lo.reverse_bits();
                        hi = hi.reverse_bits();
                    }
                    self.next_sp_lo[slot] = lo;
                    self.next_sp_hi[slot] = hi;
                    self.next_sp_attr[slot] = attr;
                    self.next_sp_x[slot] = self.soam[slot * 4 + 3];
                }
            }
            7 if slot == 7 => {
                self.sp_count = self.fetch_sp_count;
                self.sp_zero_in_line = self.fetch_sp_zero;
                self.sp_lo = self.next_sp_lo;
                self.sp_hi = self.next_sp_hi;
                self.sp_attr = self.next_sp_attr;
                self.sp_x = self.next_sp_x;
            }
            _ => {}
        }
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

    pub fn tick(&mut self, cart: &mut Cart) {
        self.ppu_clock += 1;
        let line = self.scanline;
        let dot = self.dot;
        let visible = line < 240;
        let pre = line == PRE_RENDER;

        // Render pixel BEFORE shifting bg_lo/bg_hi for dot `dot`?
        // Wait: check original nes-core/src/ppu.rs order!
        // In nes-core/src/ppu.rs:
        //   if rendering && (visible || pre):
        //     if 2..=257 or 322..=337: shift_bg()
        //     if 1..=256 or 321..=336: bg_fetch()
        //     if dot == 256: inc_y()
        //     if dot == 257: load_bg_shifters(); copy_x(); ...
        //     if pre && 280..=304: copy_y()
        //   then if visible && 1..=256: render_pixel()!
        // NOTE: Keeping render_pixel() BEFORE sprite_fetch_dot (which only runs on 257..=320)
        // AND keeping bg_fetch BEFORE render_pixel preserves 100% pixel-exact parity with nes-core!
        // ONE SUBTLETY for MMC2/MMC4: bg_fetch runs at dot%8 == 4 (lo) and dot%8 == 6 (hi) for tile N+2
        // while shifters hold tiles N and N+1, which is EXACT real 2C02 fetch timing!
        if self.rendering() && (visible || pre) {
            if (2..=257).contains(&dot) || (322..=337).contains(&dot) {
                self.shift_bg();
            }
            if (1..=256).contains(&dot) || (321..=336).contains(&dot) {
                self.bg_fetch(cart);
            }
            if visible && (1..=256).contains(&dot) {
                self.sprite_eval_dot();
            }
            if dot == 256 {
                self.inc_y();
            }
            if dot == 257 {
                self.load_bg_shifters();
                self.copy_x();
            }
            if (257..=320).contains(&dot) {
                self.sprite_fetch_dot(visible, cart);
            }
            if visible && (321..=340).contains(&dot) {
                self.oam_eval_latch = self.soam[0];
            }
            if pre && (280..=304).contains(&dot) {
                self.copy_y();
            }
        } else if visible && dot == 257 {
            self.sp_count = 0;
            self.sp_zero_in_line = false;
        }

        if visible && (1..=256).contains(&dot) {
            if self.rendering() {
                self.render_pixel();
            } else {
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

        self.dot += 1;
        if pre && self.dot == 340 && self.odd_frame && self.rendering() {
            self.dot = 341;
        }
        if self.dot > 340 {
            self.dot = 0;
            self.scanline += 1;
            if self.scanline > PRE_RENDER {
                if self.overflow_this_frame {
                    cart.stats.sprite_overflow_frames += 1;
                    self.overflow_this_frame = false;
                }
                self.scanline = 0;
                self.odd_frame = !self.odd_frame;
                self.frame_done = true;
                self.output.copy_from_slice(&self.frame[..]);
            }
        }
    }
}
EOF_PPU_RS

cat <<'EOF_BUS_RS' > /app/src/bus.rs
//! CPU address space. Every CPU bus access goes through `read`/`write`,
//! which first advance the rest of the machine by one CPU cycle (three PPU
//! dots, one APU cycle). Instruction timing therefore falls out of the
//! number of bus accesses the CPU makes, dummy reads included.

use crate::apu::Apu;
use crate::cart::Cart;
use crate::ppu::Ppu;

pub struct Bus {
    ram: [u8; 2048],
    pub ppu: Ppu,
    pub apu: Apu,
    pub cart: Cart,
    pub cycles: u64,
    open_bus: u8,

    keys: u8,
    pad_shift: u8,
    strobe: bool,

    nmi_line_prev: bool,
    /// Latched NMI edge, cleared when the CPU services it.
    pub nmi_pending: bool,
    /// Interrupt inputs as sampled at the start of the latest cycle, i.e. at
    /// the end of the previous one. After an instruction's last cycle they
    /// hold the state the CPU polls (end of the second-to-last cycle).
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
            keys: 0,
            pad_shift: 0,
            strobe: false,
            nmi_line_prev: false,
            nmi_pending: false,
            nmi_poll: false,
            irq_poll: false,
        }
    }

    pub fn set_keys(&mut self, keys: u8) {
        self.keys = keys;
    }

    fn irq_line(&self) -> bool {
        self.apu.irq() || self.cart.irq()
    }

    /// Runs the PPU and APU for one CPU cycle.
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

    /// One CPU cycle, plus any DMC sample fetch it triggers (which stalls
    /// the CPU for four cycles).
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

    /// Side-effect-free read used for the reset vector.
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
                let v = self.ppu.read_reg(addr, &mut self.cart);
                if self.ppu.take_nmi_cancel() {
                    self.nmi_pending = false;
                }
                v
            }
            0x4015 => self.apu.read_status() | (self.open_bus & 0x20),
            0x4016 => {
                if self.strobe {
                    self.pad_shift = self.keys;
                }
                let bit = self.pad_shift & 1;
                self.pad_shift = (self.pad_shift >> 1) | 0x80;
                bit | (self.open_bus & 0xE0)
            }
            0x4017 => self.open_bus & 0xE0,
            0x4000..=0x401F => self.open_bus,
            _ => self.cart.cpu_read(addr).unwrap_or(self.open_bus),
        };
        // $4015 reads don't drive the external data bus.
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
                self.strobe = val & 1 != 0;
                if self.strobe {
                    self.pad_shift = self.keys;
                }
            }
            0x4000..=0x4017 => self.apu.write(addr, val, self.cycles),
            0x4018..=0x401F => {}
            _ => self.cart.cpu_write(addr, val, self.cycles),
        }
    }

    /// OAM DMA: one idle cycle (two if it starts on an odd cycle), then 256
    /// read/write pairs into $2004.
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

cat <<'EOF_NESCTL_RS' > /app/src/bin/nesctl.rs
use std::env;
use std::fs;
use std::process;

use nes_rt::cart::PpuBusEventKind;
use nes_rt::Nes;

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

fn event_kind_name(k: PpuBusEventKind) -> &'static str {
    match k {
        PpuBusEventKind::A12Clock => "a12_clock",
        PpuBusEventKind::Mmc3Irq => "mmc3_irq",
        PpuBusEventKind::LatchSwitch => "latch_switch",
    }
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.len() < 2 {
        eprintln!("usage: nesctl <info|run|ppu-trace> <rom.nes> [--frames N] [--max-events M] [--output out.json]");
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
        "ppu-trace" => {
            nes.bus.cart.stats.max_events = max_events;
            nes.bus.cart.stats.events.clear();
            let start_dots = nes.bus.ppu.ppu_clock;
            for _ in 0..frames {
                nes.run_frame();
                nes.audio().clear();
            }
            let elapsed_dots = nes.bus.ppu.ppu_clock - start_dots;
            let st = &nes.bus.cart.stats;
            let ev_json: Vec<String> = st
                .events
                .iter()
                .map(|ev| {
                    format!(
                        "{{\"ppu_clock\":{},\"scanline\":{},\"dot\":{},\"addr\":{},\"kind\":\"{}\"}}",
                        ev.ppu_clock,
                        ev.scanline,
                        ev.dot,
                        ev.addr,
                        event_kind_name(ev.kind)
                    )
                })
                .collect();
            let json = format!(
                "{{\n  \"frames\": {},\n  \"total_ppu_dots\": {},\n  \"a12_clocks\": {},\n  \"mmc3_irqs\": {},\n  \"sprite_overflow_frames\": {},\n  \"latch_switches\": {},\n  \"events\": [{}]\n}}\n",
                frames,
                elapsed_dots,
                st.a12_clocks,
                st.mmc3_irqs,
                st.sprite_overflow_frames,
                st.latch_switches,
                ev_json.join(",")
            );
            if let Some(p) = out_path {
                fs::write(p, &json).expect("write ppu-trace json");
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
/app/target/release/nesctl ppu-trace /app/fixtures/mmc3_split.nes --frames 10 --max-events 5
