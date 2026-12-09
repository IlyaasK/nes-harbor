pub mod expansion;
pub mod mmc1;
pub mod mmc2;
pub mod mmc3;

use mmc1::Mmc1State;
use mmc3::Mmc3State;
use nes_types::{fnv1a64, Mirroring, PpuBusEvent, PpuBusEventKind};

#[derive(Clone)]
pub enum MapperKind {
    Nrom,
    Mmc1(Mmc1State),
    Uxrom(u8),
    Cnrom(u8),
    Mmc3(Mmc3State),
}

pub struct Cart {
    pub prg: Vec<u8>,
    pub chr: Vec<u8>,
    pub chr_is_ram: bool,
    pub prg_ram: Vec<u8>,
    pub prg_map: [usize; 4],
    pub chr_map: [usize; 8],
    pub mirroring: Mirroring,
    pub four_screen: bool,
    pub mapper: MapperKind,
    pub mapper_num: u16,
    pub rom_digest: u64,
    pub a12_high: bool,
    pub a12_low_since: u64,
    pub a12_clocks: u64,
    pub mmc3_irqs: u64,
    pub latch_switches: u64,
    pub trace_limit: usize,
    pub events: Vec<PpuBusEvent>,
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
        let mut offset = 16 + if f6 & 0x04 != 0 { 512 } else { 0 };
        let prg_len = prg_units * 0x4000;
        let chr_len = chr_units * 0x2000;
        if prg_len == 0 || rom.len() < offset + prg_len {
            return None;
        }
        let prg = rom[offset..offset + prg_len].to_vec();
        offset += prg_len;
        let chr_is_ram = chr_len == 0;
        let chr = if chr_is_ram {
            vec![0; 0x2000]
        } else {
            let end = (offset + chr_len).min(rom.len());
            let mut c = rom[offset..end].to_vec();
            c.resize(chr_len, 0);
            c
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
            0 => MapperKind::Nrom,
            1 => MapperKind::Mmc1(Mmc1State::power_on()),
            2 => MapperKind::Uxrom(0),
            3 => MapperKind::Cnrom(0),
            4 => MapperKind::Mmc3(Mmc3State::default()),
            _ => return None,
        };
        let rom_digest = fnv1a64(&prg);
        let mut cart = Cart {
            prg,
            chr,
            chr_is_ram,
            prg_ram: vec![0; 0x2000],
            prg_map: [0; 4],
            chr_map: [0; 8],
            mirroring,
            four_screen,
            mapper,
            mapper_num,
            rom_digest,
            a12_high: false,
            a12_low_since: 0,
            a12_clocks: 0,
            mmc3_irqs: 0,
            latch_switches: 0,
            trace_limit: 0,
            events: Vec::new(),
        };
        cart.sync_banks();
        Some(cart)
    }

    pub fn mapper_number(&self) -> u16 { self.mapper_num }
    pub fn rom_hash(&self) -> u64 { self.rom_digest }

    fn prg_banks_8k(&self) -> usize { (self.prg.len() / 0x2000).max(1) }
    fn chr_banks_1k(&self) -> usize { (self.chr.len() / 0x400).max(1) }
    fn set_prg_8k(&mut self, slot: usize, bank: usize) { self.prg_map[slot] = (bank % self.prg_banks_8k()) * 0x2000; }
    fn set_prg_16k(&mut self, slot: usize, bank: usize) {
        let b16 = (self.prg.len() / 0x4000).max(1);
        let bk = bank % b16;
        self.set_prg_8k(slot * 2, bk * 2);
        self.set_prg_8k(slot * 2 + 1, bk * 2 + 1);
    }
    fn set_chr_1k(&mut self, slot: usize, bank: usize) { self.chr_map[slot] = (bank % self.chr_banks_1k()) * 0x400; }
    fn set_chr_4k(&mut self, slot: usize, bank: usize) { for i in 0..4 { self.set_chr_1k(slot * 4 + i, bank * 4 + i); } }
    fn set_chr_8k(&mut self, bank: usize) { for i in 0..8 { self.set_chr_1k(i, bank * 8 + i); } }

    pub fn sync_banks(&mut self) {
        let last16 = (self.prg.len() / 0x4000).saturating_sub(1);
        let last8 = self.prg_banks_8k().saturating_sub(1);
        match self.mapper {
            MapperKind::Nrom => { self.set_prg_16k(0, 0); self.set_prg_16k(1, last16); self.set_chr_8k(0); }
            MapperKind::Uxrom(b) => { self.set_prg_16k(0, b as usize); self.set_prg_16k(1, last16); self.set_chr_8k(0); }
            MapperKind::Cnrom(b) => { self.set_prg_16k(0, 0); self.set_prg_16k(1, last16); self.set_chr_8k(b as usize); }
            MapperKind::Mmc1(m) => {
                if !self.four_screen {
                    self.mirroring = match m.control & 3 {
                        0 => Mirroring::SingleLow, 1 => Mirroring::SingleHigh, 2 => Mirroring::Vertical, _ => Mirroring::Horizontal,
                    };
                }
                let bank = m.prg as usize & 0x0F;
                match (m.control >> 2) & 3 {
                    0 | 1 => { self.set_prg_16k(0, bank & !1); self.set_prg_16k(1, bank | 1); }
                    2 => { self.set_prg_16k(0, 0); self.set_prg_16k(1, bank); }
                    _ => { self.set_prg_16k(0, bank); self.set_prg_16k(1, last16); }
                }
                if m.control & 0x10 == 0 { self.set_chr_8k(m.chr0 as usize >> 1); }
                else { self.set_chr_4k(0, m.chr0 as usize); self.set_chr_4k(1, m.chr1 as usize); }
            }
            MapperKind::Mmc3(m) => {
                let second_last = self.prg_banks_8k().saturating_sub(2);
                if m.select & 0x40 != 0 { self.set_prg_8k(0, second_last); self.set_prg_8k(2, m.regs[6] as usize); }
                else { self.set_prg_8k(0, m.regs[6] as usize); self.set_prg_8k(2, second_last); }
                self.set_prg_8k(1, m.regs[7] as usize);
                self.set_prg_8k(3, last8);
                let (two_k, one_k) = if m.select & 0x80 != 0 { (4, 0) } else { (0, 4) };
                self.set_chr_1k(two_k, m.regs[0] as usize & 0xFE); self.set_chr_1k(two_k + 1, m.regs[0] as usize | 1);
                self.set_chr_1k(two_k + 2, m.regs[1] as usize & 0xFE); self.set_chr_1k(two_k + 3, m.regs[1] as usize | 1);
                for i in 0..4 { self.set_chr_1k(one_k + i, m.regs[2 + i] as usize); }
            }
        }
    }

    pub fn cpu_peek(&self, addr: u16) -> Option<u8> {
        match addr {
            0x8000..=0xFFFF => Some(self.prg[self.prg_map[(addr as usize >> 13) & 3] + (addr as usize & 0x1FFF)]),
            0x6000..=0x7FFF => Some(self.prg_ram[(addr as usize - 0x6000) % self.prg_ram.len()]),
            _ => None,
        }
    }

    pub fn cpu_read(&mut self, addr: u16) -> Option<u8> { self.cpu_peek(addr) }

    pub fn cpu_write(&mut self, addr: u16, val: u8, cycle: u64) {
        if (0x6000..0x8000).contains(&addr) {
            let len = self.prg_ram.len();
            self.prg_ram[(addr as usize - 0x6000) % len] = val;
            return;
        }
        if addr < 0x8000 { return; }
        match &mut self.mapper {
            MapperKind::Nrom => return,
            MapperKind::Uxrom(b) | MapperKind::Cnrom(b) => *b = val,
            MapperKind::Mmc1(m) => {
                m.last_write_cycle = cycle;
                if val & 0x80 != 0 { m.shift = 0; m.count = 0; m.control |= 0x0C; }
                else {
                    m.shift |= (val & 1) << m.count;
                    m.count += 1;
                    if m.count == 5 {
                        let v = m.shift;
                        match (addr >> 13) & 3 { 0 => m.control = v, 1 => m.chr0 = v, 2 => m.chr1 = v, _ => m.prg = v }
                        m.shift = 0; m.count = 0;
                    }
                }
            }
            MapperKind::Mmc3(m) => match ((addr >> 13) & 3, addr & 1) {
                (0, 0) => m.select = val,
                (0, _) => m.regs[(m.select & 7) as usize] = val,
                (1, 0) => if !self.four_screen { self.mirroring = if val & 1 == 0 { Mirroring::Vertical } else { Mirroring::Horizontal }; },
                (1, _) => {}
                (2, 0) => m.irq_latch = val,
                (2, _) => { m.irq_counter = 0; m.irq_reload = true; }
                (_, 0) => { m.irq_enabled = false; m.irq_pending = false; }
                _ => m.irq_enabled = true,
            },
        }
        self.sync_banks();
    }

    pub fn clock_cpu(&mut self, _cycle: u64) -> f32 { 0.0 }
    pub fn chr_read(&self, addr: u16) -> u8 { let a = addr as usize & 0x1FFF; self.chr[(self.chr_map[a >> 10] + (a & 0x3FF)) % self.chr.len()] }
    pub fn chr_read_bg(&self, addr: u16, _sprite_8x16: bool) -> u8 { self.chr_read(addr) }
    pub fn chr_write(&mut self, addr: u16, val: u8) { if self.chr_is_ram { let a = addr as usize & 0x1FFF; let l = self.chr.len(); self.chr[(self.chr_map[a >> 10] + (a & 0x3FF)) % l] = val; } }
    pub fn read_nametable(&self, addr: u16, vram: &[u8; 4096]) -> u8 { vram[self.nt_index(addr)] }
    pub fn write_nametable(&mut self, addr: u16, val: u8, vram: &mut [u8; 4096]) { vram[self.nt_index(addr)] = val; }
    pub fn nt_index(&self, addr: u16) -> usize {
        let a = addr as usize & 0x0FFF;
        let (table, off) = (a >> 10, a & 0x3FF);
        let page = match self.mirroring { Mirroring::Horizontal => table >> 1, Mirroring::Vertical => table & 1, Mirroring::SingleLow => 0, Mirroring::SingleHigh => 1, Mirroring::FourScreen => table };
        page * 0x400 + off
    }
    pub fn notify_ppu_bus(&mut self, addr: u16, ppu_clock: u64, _scanline: u16, _dot: u16) {
        let a12 = (addr & 0x1000) != 0;
        if a12 && !self.a12_high {
            self.a12_clocks += 1;
            if let MapperKind::Mmc3(m) = &mut self.mapper {
                if m.clock_a12_edge() { self.mmc3_irqs += 1; }
            }
            self.a12_high = true;
        } else if !a12 && self.a12_high {
            self.a12_high = false;
            self.a12_low_since = ppu_clock;
        }
        let _ = PpuBusEventKind::A12Clock;
    }
    pub fn after_ppu_chr_read(&mut self, _addr: u16, _ppu_clock: u64, _scanline: u16, _dot: u16) {}
    pub fn notify_mmc5_scanline(&mut self, _scanline: u16, _rendering: bool) {}
    pub fn irq(&self) -> bool { matches!(&self.mapper, MapperKind::Mmc3(m) if m.irq_pending) }
}
