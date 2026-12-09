pub use nes_apu::Apu;
pub use nes_blep::BlepSynth;
pub use nes_cart::{Cart, MapperKind};
pub use nes_cpu::{Cpu, Interrupt, Seq};
pub use nes_dma::{Bus, DmaStats};
pub use nes_ppu::Ppu;
pub use nes_types::{
    crc32_ieee, fnv1a64, BusMaster, CpuBusOp, CycleKind, CycleTrace, Mirroring, PpuBusEvent,
    PpuBusEventKind, HEIGHT, PIXELS, WIDTH,
};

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

    pub fn set_controllers(&mut self, p1: u8, p2: u8) {
        self.bus.set_controllers(p1, p2);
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

    pub fn cpu_state_hash(&self) -> u64 {
        let b = [
            self.cpu.a,
            self.cpu.x,
            self.cpu.y,
            self.cpu.s,
            self.cpu.p,
            (self.cpu.pc & 0xFF) as u8,
            (self.cpu.pc >> 8) as u8,
            self.bus.open_bus,
        ];
        fnv1a64(&b)
    }
}

#[derive(Clone, Copy, Default, Debug)]
pub struct JitStats {
    pub compiled_blocks: u64,
    pub block_executions: u64,
    pub fast_instructions: u64,
    pub slow_fallbacks: u64,
    pub invalidations: u64,
}

pub struct JitEngine {
    pub nes: Nes,
    pub stats: JitStats,
}

impl JitEngine {
    pub fn new(rom: &[u8]) -> Option<Self> {
        Some(Self {
            nes: Nes::new(rom)?,
            stats: JitStats::default(),
        })
    }

    pub fn set_controllers(&mut self, p1: u8, p2: u8) {
        self.nes.set_controllers(p1, p2);
    }

    pub fn frame(&self) -> &[u16; PIXELS] {
        self.nes.frame()
    }

    pub fn audio(&mut self) -> &mut Vec<i16> {
        self.nes.audio()
    }

    pub fn peek(&self, addr: u16) -> u8 {
        self.nes.peek(addr)
    }

    pub fn cycles(&self) -> u64 {
        self.nes.bus.cycles
    }

    pub fn cpu_state_hash(&self) -> u64 {
        self.nes.cpu_state_hash()
    }

    pub fn run_frame(&mut self) {
        self.stats.slow_fallbacks += 1;
        self.nes.run_frame();
    }
}
