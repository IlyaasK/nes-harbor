pub const WIDTH: usize = 256;
pub const HEIGHT: usize = 240;
pub const PIXELS: usize = WIDTH * HEIGHT;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mirroring {
    Horizontal,
    Vertical,
    SingleLow,
    SingleHigh,
    FourScreen,
}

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

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CpuBusOp {
    Read(u16),
    Write(u16, u8),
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

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum StateError {
    BadMagic,
    UnsupportedVersion,
    Truncated,
    ChecksumMismatch,
    RomMismatch,
    InvalidState,
}

#[inline]
pub fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

#[inline]
pub fn fnv1a64_u16_le(words: &[u16]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for &w in words {
        h ^= (w & 0xFF) as u64;
        h = h.wrapping_mul(0x100000001b3);
        h ^= (w >> 8) as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

#[inline]
pub fn fnv1a64_i16_le(words: &[i16]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for &w in words {
        let u = w as u16;
        h ^= (u & 0xFF) as u64;
        h = h.wrapping_mul(0x100000001b3);
        h ^= (u >> 8) as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

const CRC32_TABLE: [u32; 256] = {
    let mut tbl = [0u32; 256];
    let mut i = 0usize;
    while i < 256 {
        let mut c = i as u32;
        let mut k = 0;
        while k < 8 {
            if c & 1 != 0 {
                c = (c >> 1) ^ 0xEDB8_8320;
            } else {
                c >>= 1;
            }
            k += 1;
        }
        tbl[i] = c;
        i += 1;
    }
    tbl
};

#[inline]
pub fn crc32_update(mut crc: u32, bytes: &[u8]) -> u32 {
    for &b in bytes {
        crc = CRC32_TABLE[((crc as u8) ^ b) as usize] ^ (crc >> 8);
    }
    crc
}

#[inline]
pub fn crc32_ieee(bytes: &[u8]) -> u32 {
    !crc32_update(0xFFFF_FFFF, bytes)
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum IpsError {
    BadMagic,
    Truncated,
    InvalidHunk,
    OutOfBounds,
    BudgetExceeded,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum MemSpace {
    CpuRam,
    PrgRam,
    PpuVram,
}

impl MemSpace {
    pub fn as_str(self) -> &'static str {
        match self {
            MemSpace::CpuRam => "cpu_ram",
            MemSpace::PrgRam => "prg_ram",
            MemSpace::PpuVram => "ppu_vram",
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum FaultKind {
    UnmappedExecution,
    KilOpcode,
    StackOverflow,
    ActiveRenderVramWrite,
    CartridgeAssert,
}

impl FaultKind {
    pub fn as_str(self) -> &'static str {
        match self {
            FaultKind::UnmappedExecution => "unmapped_execution",
            FaultKind::KilOpcode => "kil_opcode",
            FaultKind::StackOverflow => "stack_overflow",
            FaultKind::ActiveRenderVramWrite => "active_render_vram_write",
            FaultKind::CartridgeAssert => "cartridge_assert",
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct WriteProvenance {
    pub space: MemSpace,
    pub addr: u16,
    pub writer_frame: u32,
    pub writer_cycle: u64,
    pub writer_pc: u16,
    pub writer_prg_bank: u8,
    pub opcode: u8,
    pub value: u8,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct FaultReport {
    pub kind: FaultKind,
    pub fault_frame: u32,
    pub fault_cycle: u64,
    pub fault_pc: u16,
    pub fault_prg_bank: u8,
    pub assert_code: u8,
    pub corrupting_write: Option<WriteProvenance>,
}

pub trait CpuDriver {
    fn pc(&self) -> u16;
    fn plan_bus_op(&mut self, nmi_pending: &mut bool, nmi_poll: bool, irq_poll: bool) -> CpuBusOp;
    fn complete_bus_op(&mut self, nmi_pending: &mut bool, nmi_poll: bool, irq_poll: bool, data: u8);
}
