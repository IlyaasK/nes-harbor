pub mod apu;
pub mod bus;
pub mod cart;
pub mod cpu;
pub mod ppu;

use bus::Bus;
use cart::Cart;
use cpu::Cpu;
pub use ppu::{HEIGHT, PIXELS, WIDTH};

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

    pub fn run_frame(&mut self) {
        self.bus.ppu.frame_done = false;
        while !self.bus.ppu.frame_done {
            self.cpu.step(&mut self.bus);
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
