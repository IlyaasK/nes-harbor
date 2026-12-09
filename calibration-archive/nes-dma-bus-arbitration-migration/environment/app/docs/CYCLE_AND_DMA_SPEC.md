# 2A03 Single-Cycle Execution & Bus-Arbitration Specification

This document defines the exact cycle-level execution, controller I/O, unstable indexed-store, and unified OAM/DMC DMA arbitration rules for the `nes_rt` runtime in `/app`.

## 1. Power-On Alignment & `get`/`put` Bus Parity

- `Nes::new(rom)` initializes `bus.ppu.scanline = 0`, `bus.ppu.dot = 25`, and `bus.cycles = 8`, with `cpu.pc` read from `$FFFC/$FFFD`, `a = 0`, `x = 0`, `y = 0`, `s = 0xFD`, `p = 0x24`.
- Let `c` be the value of `bus.cycles` **at the start** of a CPU cycle (so the first executed cycle after power-on has `c = 8`).
- Parity is determined strictly by `c`:
  - `c % 2 == 0`: **`get` cycle** (`is_put = false`)
  - `c % 2 == 1`: **`put` cycle** (`is_put = true`)
- During each single CPU cycle `c`:
  1. Pending Load-DMA delay counters update before bus arbitration.
  2. Subsystem clocks advance **once**: `nmi_poll = nmi_pending`, `irq_poll = apu.irq() || cart.irq()`, `bus.cycles` increments from `c` to `c + 1`, the PPU ticks **3 dots** (checking rising edges of `ppu.nmi_line()` after each dot), and the APU clocks **1 CPU cycle** (`apu.clock(bus.cycles)`).
  3. Exactly **one** bus action executes (either a DMA halt/dummy/align/transfer cycle or a single CPU read/write cycle).

## 2. Public Rust API & Cycle Trace Types

`nes_rt` (`src/lib.rs`) must export `HEIGHT`, `WIDTH`, `PIXELS`, `Nes`, and the following cycle-trace types:

```rust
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
```

Required methods on `Nes` (preserving all existing methods and field visibility `pub cpu: Cpu`, `pub bus: Bus`):
- `pub fn set_keys(&mut self, keys: u8)` — sets Player 1 (`$4016`) button state without modifying Player 2.
- `pub fn set_controllers(&mut self, port1: u8, port2: u8)` — sets Player 1 (`$4016`) and Player 2 (`$4017`) button states.
- `pub fn step_cycle(&mut self) -> CycleTrace` — non-reentrantly executes **exactly 1 CPU cycle** (`bus.cycles` increases by 1). `trace.cycle`, `trace.pc`, `trace.scanline`, and `trace.dot` reflect the state at the **start** of that cycle before advancing clocks.
- `pub fn at_instruction_boundary(&self) -> bool` — returns `true` iff the CPU is between instructions (prior to fetching the next opcode or starting a pending hardware interrupt sequence) **and** no DMA halt/transfer is currently active.
- `pub fn step_instruction(&mut self)` — calls `step_cycle()` until `at_instruction_boundary()` returns `true`.
- `pub fn run_frame(&mut self)` — clears `bus.ppu.frame_done = false` and calls `step_instruction()` in a loop until `bus.ppu.frame_done` is `true` (preserving exact instruction-aligned frame end cycle counts).

## 3. Two-Player Controller Ports (`$4016` and `$4017`)

- Writing `$4016` sets `strobe = (val & 1) != 0`. Whenever `strobe` is `true` (including on a `1 -> 0` falling-edge write to `$4016`), both shift registers latch the current button state (`pad_shift[0] = keys[0]`, `pad_shift[1] = keys[1]`).
- Reading `$4016` reads Player 1 (`port 0`); reading `$4017` reads Player 2 (`port 1`):
  - If `strobe` is `true`, reload `pad_shift[port] = keys[port]` first.
  - Return `(pad_shift[port] & 1) | (open_bus & 0xE0)` and shift `pad_shift[port] = (pad_shift[port] >> 1) | 0x80` (so bits 8+ read back as `1` on standard controllers).
  - Update `open_bus` to the returned byte.
- Writing `$4017` continues to configure the APU frame counter (never controller state).

## 4. CPU Micro-Cycle Fidelity & Unstable Indexed Stores

All 256 opcodes (official and unofficial), addressing-mode dummy reads, RMW dummy writes (read old -> write old -> write new), branch taken/page-cross dummy reads, `CLI`/`SEI`/`PLP` one-instruction interrupt-poll latency, and 7-cycle `NMI`/`IRQ`/`BRK` entry sequences (including NMI hijacking `IRQ`/`BRK` if `nmi_pending` is set by the end of cycle 4 of 7, i.e., right after pushing `PCL` and before pushing status flags) must execute one bus cycle per `step_cycle()` call.

For the unstable indexed-store opcodes (`SHY $9C Abs,X`, `SHX $9E Abs,Y`, `SHA $9F Abs,Y`, `SHA $93 (Ind),Y`, and `TAS $9B Abs,Y`):
- Let `base_hi` be the un-carried high byte of the base address (from the operand high byte for `Abs,X`/`Abs,Y`, or from `(ptr + 1)` in zero page for `(Ind),Y`), `addr = base.wrapping_add(index)`, and `crossed = (addr & 0xFF00) != (base & 0xFF00)`.
- Perform the mandatory indexed write dummy read at `((base_hi as u16) << 8) | (addr & 0x00FF)` before the write cycle.
- For `TAS` (`$9B`), set `S = A & X` before computing the stored value.
- Compute `val = reg & base_hi.wrapping_add(1)` (where `reg` is `Y` for `$9C`, `X` for `$9E`, and `A & X` for `$93`/`$9F`/`$9B`).
- If `crossed` is `true`, the high byte of the target write address is corrupted to `val`: write `val` to `((val as u16) << 8) | (addr & 0x00FF)`. Otherwise write `val` to `addr`.

## 5. Unified 2A03 `get`/`put` OAM & DMC DMA Arbitrator

Both `$4014` OAM DMA and APU DMC sample DMA share one halt latch (`dma_halted` / `need_halt`):

1. **Scheduling OAM DMA (`$4014` write of `page`):**
   - On the CPU write cycle to `$4014`, set `oam_page = page`, `oam_index = 0`, `oam_has_byte = false`, `oam_active = true`, and if `!dma_halted`, set `need_halt = true`. Increment `oam_dma_count` by 1.
2. **Scheduling DMC Sample DMA (Load vs. Reload):**
   - **Load DMA (`$4015` write):**
     - If bit 4 is clear (`val & 0x10 == 0`): `dmc.remaining = 0`, cancel any pending Load countdown (`dmc_load_delay = 0`), and if `dmc_active && (need_halt || dmc_need_dummy)` (i.e., DMC has not yet reached its `DmcRead` cycle), abort `dmc_active = false; dmc_need_dummy = false` (and clear `need_halt = false` if `!oam_active`).
     - If bit 4 is set (`val & 0x10 != 0`) and `dmc.remaining` was `0` prior to the write: `dmc.restart()` sets `addr = sample_addr` and `remaining = sample_len`. If the sample buffer is empty (`dmc.buffer.is_none()`) and `!dmc_active`, schedule a Load DMA countdown so the halt attempt begins on the second following `put` cycle:
       - If the `$4015` write executed on a `get` cycle (`c % 2 == 0`), two normal cycles elapse (`c + 1` and `c + 2`), and DMC arms (`dmc_active = true`, `dmc_need_dummy = true`, plus `need_halt = true` if `!dma_halted`) at the **start of cycle `c + 3` (`put`)**.
       - If the `$4015` write executed on a `put` cycle (`c % 2 == 1`), three normal cycles elapse (`c + 1`, `c + 2`, `c + 3`), and DMC arms at the **start of cycle `c + 4` (`put`)**.
   - **Reload DMA (`dmc.clock_timer()`):**
     - During `apu.clock()` on cycle `c`, when the DMC output unit finishes an 8-bit output cycle (`bits` wraps to `8`), consumes `dmc.buffer` (or enters silence), and leaves `dmc.buffer.is_none() && dmc.remaining > 0`, if `!dmc_active && dmc_load_delay == 0`, DMC arms immediately so it is active at the **start of cycle `c + 1`**.
   - Whenever `arm_dmc_dma()` runs while `oam_active || dma_halted` is already true, increment `overlap_events` by 1.
3. **Write-Cycle Deferral & Shared `DmaHalt` Cycle:**
   - If `need_halt` is `true` at the start of cycle `c`:
     - Inspect the CPU's planned bus operation for cycle `c`.
     - If it is `CpuWrite`, **defer the halt**: execute the normal `CpuWrite` cycle (`need_halt` stays `true` for `c + 1`).
     - If it is `CpuRead(raddr)`, clear `need_halt = false`, set `dma_halted = true`, record `halted_read_addr = raddr`, advance clocks, increment `dma_stall_cycles`, and emit `CycleKind::DmaHalt` (`addr = raddr`, `master = DmcDma` if `dmc_active && !oam_active` else `OamDma`). Note that `dmc_need_dummy` remains `true` through `DmaHalt` so a standalone DMC DMA still performs its `DmaDummy` cycle on `c + 1`.
4. **Halted Bus Arbitration (`dma_halted == true` on subsequent cycles):**
   - Record `was_dummy = dmc_active && dmc_need_dummy` **before** advancing clocks (so a Reload DMA armed *during* cycle `c`'s `apu.clock()` still keeps `dmc_need_dummy = true` until the end of cycle `c + 1`), then advance clocks and increment `dma_stall_cycles`.
   - Select the bus action for cycle `c`:
     - **`DmcRead` (highest priority on `get` once dummy elapsed):** If `dmc_active && !dmc_need_dummy && !is_put`: read `byte = cart.cpu_read(dmc_addr).unwrap_or(open_bus)`, set `open_bus = byte`, call `apu.dmc_fill(byte)`, clear `dmc_active = false`, increment `dmc_dma_count`, and emit `(DmcDma, DmcRead, dmc_addr, byte)`.
     - **Otherwise, if `oam_active`:**
       - If `!is_put && !oam_has_byte`: read `b` from `(oam_page << 8) | oam_index` via the CPU memory map, latch `oam_latch = b`, set `oam_has_byte = true`, emit `(OamDma, OamRead, oaddr, b)`.
       - Else if `is_put && oam_has_byte`: set `open_bus = oam_latch`, write `oam_latch` to PPU `$2004`, set `oam_has_byte = false`; if `oam_index == 255` set `oam_active = false` else `oam_index += 1`; emit `(OamDma, OamWrite, 0x2004, oam_latch)`.
       - Else: emit `(OamDma, DmaAlign, halted_read_addr, open_bus)`.
     - **Otherwise, if `dmc_active && dmc_need_dummy`:** emit `(DmcDma, DmaDummy, halted_read_addr, open_bus)`.
     - **Otherwise:** emit `(DmcDma, DmaAlign, halted_read_addr, open_bus)`.
   - After selecting the bus action: if `was_dummy` was `true`, clear `dmc_need_dummy = false`. If `!oam_active && !dmc_active`, clear `dma_halted = false` (so the CPU executes its previously halted `CpuRead(halted_read_addr)` on the next cycle).

## 6. Phantom Bus-Conflict Reads During DMC DMA

When DMC DMA interrupts a CPU read whose `halted_read_addr` targets a read-sensitive register:
- Read-sensitive addresses are:
  - `$2002` and `$2007` (including mirrors across `$2000..=$3FFF`, i.e., `addr & 7 == 2` or `addr & 7 == 7`),
  - `$4015`, `$4016`, and `$4017`.
- Exactly **once per DMC DMA transfer** that runs while the CPU is halted on `halted_read_addr` (performed on `DmaHalt` if `dmc_active` was already true at halt time, or on the first `DmaDummy`/`DmcRead` cycle if DMC overlapped an already-halted OAM DMA), perform one side-effecting read of `halted_read_addr` (`cpu_read_data(halted_read_addr)`), increment `phantom_reads` by 1, and report `Some(halted_read_addr)` in `CycleTrace.phantom_read` for that cycle (`None` on all other cycles).
- When DMA finishes (`!oam_active && !dmc_active`), the CPU resumes and performs its normal `CpuRead(halted_read_addr)`, observing the post-phantom state (for example, skipping a VRAM byte and incrementing `v` a second time on `$2007`, shifting an extra bit out of `$4016`/`$4017`, or seeing `frame_irq` already cleared on `$4015`).

## 7. `nesctl` CLI Contract (`src/bin/nesctl.rs`)

Build binary `nesctl` (`cargo build --release`) supporting three subcommands:
1. `nesctl info <rom.nes>` -> prints single-line JSON `{"rom_bytes":...,"initial_pc":...,"initial_cycles":...}`.
2. `nesctl run <rom.nes> [--frames N] [--output PATH]` -> runs `N` frames (default `60`) via `run_frame()`, draining audio each frame, and writes/prints JSON:
   `{"frames":N,"cycles":...,"audio_samples":...,"frame_hash":"<16-char lowercase hex FNV-1a 64-bit over little-endian u16 pixels>","audio_hash":"<16-char lowercase hex FNV-1a 64-bit over little-endian i16 samples>"}`.
3. `nesctl dma-trace <rom.nes> [--frames N] [--max-events M] [--output PATH]` -> runs `N` frames (default `60`) cycle-by-cycle (`while !ppu.frame_done { step_cycle(); }`), recording up to `M` (default `64`) non-CPU (`master != BusMaster::Cpu`) `CycleTrace` entries, and writes/prints JSON with exact keys:
   ```json
   {
     "frames": 60,
     "total_cpu_cycles": 1786822,
     "oam_dma_count": 0,
     "dmc_dma_count": 11,
     "dma_stall_cycles": 35,
     "overlap_events": 0,
     "phantom_reads": 1,
     "events": [
       {
         "cycle": 62055,
         "is_put": true,
         "master": "dmc_dma",
         "kind": "dma_halt",
         "addr": 8194,
         "data": 31,
         "pc": 49435,
         "scanline": 21,
         "dot": 321,
         "phantom_read": 8194
       }
     ]
   }
   ```
   where `master` is `"oam_dma"` or `"dmc_dma"`, and `kind` is `"dma_halt"`, `"dma_dummy"`, `"dma_align"`, `"oam_read"`, `"oam_write"`, or `"dmc_read"`.
