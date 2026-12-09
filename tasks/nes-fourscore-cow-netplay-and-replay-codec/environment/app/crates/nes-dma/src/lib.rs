use nes_apu::Apu;
use nes_cart::Cart;
use nes_ppu::Ppu;
use nes_types::{BusMaster, CpuBusOp, CpuDriver, CycleKind, CycleTrace};

#[derive(Clone, Debug, Default)]
pub struct DmaStats {
    pub oam_dma_count: u64,
    pub dmc_dma_count: u64,
    pub dma_stall_cycles: u64,
    pub overlap_events: u64,
    pub phantom_reads: u64,
}

pub struct Bus {
    pub ram: [u8; 2048],
    pub ppu: Ppu,
    pub apu: Apu,
    pub cart: Cart,
    pub cycles: u64,
    pub open_bus: u8,

    pub keys: [u8; 4],
    pub latched_keys: [u8; 4],
    pub pad_shift: [u8; 2],
    pub pad_bit_idx: [u8; 2],
    pub four_score: bool,
    pub strobe: bool,

    pub nmi_line_prev: bool,
    pub nmi_pending: bool,
    pub nmi_poll: bool,
    pub irq_poll: bool,

    // Unified 2A03 get/put DMA arbitrator state
    pub dma_halted: bool,
    pub need_halt: bool,
    pub halted_read_addr: u16,
    pub phantom_armed: bool,

    pub oam_active: bool,
    pub oam_page: u8,
    pub oam_index: u8,
    pub oam_has_byte: bool,
    pub oam_latch: u8,

    pub dmc_load_delay: u8,
    pub dmc_active: bool,
    pub dmc_need_dummy: bool,
    pub dmc_overlapped_oam: bool,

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
            keys: [0; 4],
            latched_keys: [0; 4],
            pad_shift: [0; 2],
            pad_bit_idx: [0; 2],
            four_score: false,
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

    pub fn set_four_score(&mut self, enabled: bool) {
        self.four_score = enabled;
        self.pad_bit_idx = [0; 2];
    }

    pub fn set_pads_4p(&mut self, pads: [u8; 4]) {
        self.keys = pads;
        if self.strobe {
            self.latched_keys = pads;
            self.pad_shift = [pads[0], pads[1]];
            self.pad_bit_idx = [0, 0];
        }
    }

    pub fn set_keys(&mut self, keys: u8) {
        self.keys[0] = keys;
        if self.strobe {
            self.latched_keys[0] = keys;
            self.pad_shift[0] = keys;
        }
    }

    pub fn set_keys_p2(&mut self, keys: u8) {
        self.keys[1] = keys;
        if self.strobe {
            self.latched_keys[1] = keys;
            self.pad_shift[1] = keys;
        }
    }

    pub fn set_pads(&mut self, port1: u8, port2: u8) {
        self.set_controllers(port1, port2);
    }

    pub fn set_controllers(&mut self, port1: u8, port2: u8) {
        self.keys[0] = port1;
        self.keys[1] = port2;
        if self.strobe {
            self.latched_keys[0] = port1;
            self.latched_keys[1] = port2;
            self.pad_shift = [port1, port2];
        }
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
            let vbl = (self.ppu.status & 0x80) != 0;
            if vbl && !self.nmi_line_prev && (self.ppu.ctrl & 0x80) != 0 {
                self.nmi_pending = true;
            }
            self.nmi_line_prev = vbl;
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
        let bit = self.pad_shift[port] & 1;
        self.pad_shift[port] >>= 1;
        bit
    }

    fn cpu_read_data(&mut self, addr: u16) -> u8 {
        let val = match addr {
            0x0000..=0x1FFF => self.ram[addr as usize & 0x7FF],
            0x2000..=0x3FFF => {
                let v = self.ppu.read_reg(addr, &mut self.cart);
                if self.ppu.take_nmi_cancel() {
                    self.nmi_pending = false;
                }
                v
            }
            0x4015 => self.apu.read_status(),
            0x4016 => self.read_joypad(0),
            0x4017 => self.read_joypad(1),
            0x4000..=0x401F => self.open_bus,
            _ => self.cart.cpu_read(addr).unwrap_or(self.open_bus),
        };
        self.open_bus = val;
        val
    }

    fn maybe_phantom_read(&mut self, _addr: u16) -> Option<u16> { None }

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
                if self.strobe && !prev {
                    self.latched_keys = self.keys;
                    self.pad_shift[0] = self.keys[0];
                    self.pad_shift[1] = self.keys[1];
                    self.pad_bit_idx = [0, 0];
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

    pub fn step_one_cycle<C: CpuDriver>(&mut self, cpu: &mut C) -> CycleTrace {
        let cycle_idx = self.cycles;
        let is_put = (cycle_idx & 1) == 1;
        let scanline = self.ppu.scanline;
        let dot = self.ppu.dot;
        let pc = cpu.pc();

        self.tick_load_delay_before_cycle();

        let planned = cpu.plan_bus_op(&mut self.nmi_pending, self.nmi_poll, self.irq_poll);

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
                if !self.oam_has_byte {
                    let oaddr = ((self.oam_page as u16) << 8) | (self.oam_index as u16);
                    let b = self.cpu_read_data(oaddr);
                    self.oam_latch = b;
                    self.oam_has_byte = true;
                    (BusMaster::OamDma, CycleKind::OamRead, oaddr, b)
                } else if self.oam_has_byte {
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
                cpu.complete_bus_op(&mut self.nmi_pending, self.nmi_poll, self.irq_poll, data);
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
                cpu.complete_bus_op(&mut self.nmi_pending, self.nmi_poll, self.irq_poll, val);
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
