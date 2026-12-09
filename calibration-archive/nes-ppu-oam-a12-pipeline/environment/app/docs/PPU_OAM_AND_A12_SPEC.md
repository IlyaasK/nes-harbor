# 2C02 Per-Dot Secondary OAM, PPU Address-Bus A12 Filter & Latch Mappers Specification

This document specifies the per-dot sprite evaluation pipeline, real PPU address-bus `A12` rising-edge filter for MMC3, `$A001` PRG-RAM protection, MMC2/MMC4 CHR auto-latches, and `nesctl ppu-trace` schema for `nes_rt` in `/app`.

## 1. Monotonic PPU Dot Clock & Public Trace Types

- Add `pub ppu_clock: u64` (initialized to `0`) and `pub soam: [u8; 32]` (initialized to `[0xFF; 32]`) on `ppu::Ppu`. Increment `ppu_clock` by `1` at the start of every `Ppu::tick()` call.
- Export the following types from `cart` (`src/cart.rs`):
  ```rust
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
  ```
  with `pub stats: PpuTraceStats` on `Cart`. When `stats.max_events > 0` and `stats.events.len() < stats.max_events`, push each `PpuBusEvent` as it occurs. Increment `sprite_overflow_frames` by `1` at frame end (`scanline > 261`) on any frame in which PPU sprite-overflow flag (`status` bit 5, `0x20`) transitioned from `0` to `1`.

## 2. Per-Dot Secondary OAM Evaluation & Sprite Fetch Pipeline (`src/ppu.rs`)

Remove the instantaneous dot-257 `evaluate_sprites()` pass and replace it with the hardware 4-phase per-dot pipeline when `rendering()` (`mask & 0x18 != 0`):

1. **Primary OAM unimplemented attribute bits:** Writing `$2004` at an attribute byte (`oam_addr & 3 == 2`) masks bits 2..4 to zero (`val & 0xE3`). Reading `$2004` outside active visible scanlines (i.e., when `!rendering()` or `scanline >= 240` or `dot == 0`) returns `oam[oam_addr]` (with `& 0xE3` when `oam_addr & 3 == 2`).
2. **Dots `1..=64` on visible scanlines (`scanline < 240`):**
   - Set `oam_eval_latch = 0xFF`. Any CPU `$2004` read during dots `1..=64` on visible scanlines with rendering enabled returns `0xFF` without modifying `oam_addr`.
   - On even dots (`2, 4, ..., 64`), write `0xFF` to `soam[((dot - 1) / 2) as usize]`.
   - At `dot == 64`, initialize evaluation state starting from current `oam_addr`: `eval_n = (oam_addr >> 2) & 63`, `eval_m = oam_addr & 3`, `soam_count = 0`, `eval_copy_rem = 0`, `eval_overflow_rem = 0`, `eval_done = false`, `eval_zero_next = false`.
3. **Dots `65..=256` on visible scanlines (`scanline < 240`):**
   - **Odd dots (`dot & 1 == 1`):** Read `raw = oam[((eval_n * 4 + eval_m) & 0xFF) as usize]` and set `oam_eval_latch = if ((eval_n * 4 + eval_m) & 3) == 2 { raw & 0xE3 } else { raw }`.
   - **Even dots (`dot & 1 == 0`):** If `!eval_done`:
     - **While `soam_count < 8`:**
       - If `eval_copy_rem == 0`: write `soam[soam_count * 4] = oam_eval_latch`. Let `y = oam_eval_latch as u16`. If `scanline >= y && scanline - y < sprite_height()`: if `dot == 66`, set `eval_zero_next = true` (the sprite evaluated first at dot 65/66 acts as sprite-0 for hit detection on the next line); set `eval_copy_rem = 3`; advance byte pointer `next = (eval_n * 4 + eval_m).wrapping_add(1)`, `eval_n = (next >> 2) & 63`, `eval_m = next & 3`. Otherwise (out of range): increment `eval_n = (eval_n + 1) & 63` (leaving `eval_m` unchanged), and if `eval_n == 0` set `eval_done = true`.
       - Else (`eval_copy_rem` in `1..=3`): write `soam[soam_count * 4 + (4 - eval_copy_rem) as usize] = oam_eval_latch`, decrement `eval_copy_rem -= 1`, advance byte pointer `next = (eval_n * 4 + eval_m).wrapping_add(1)`, `eval_n = (next >> 2) & 63`, `eval_m = next & 3`. When `eval_copy_rem` reaches `0`, increment `soam_count += 1`, and if `eval_n == 0` set `eval_done = true`.
     - **When `soam_count == 8` (hardware diagonal `(n, m)` sprite-overflow evaluation):**
       - If `eval_overflow_rem == 0`: let `y = oam_eval_latch as u16`. If `scanline >= y && scanline - y < sprite_height()`: set `status |= 0x20` (recording overflow if previously clear), set `eval_overflow_rem = 3`, and advance byte pointer by 1 (`next = (eval_n * 4 + eval_m).wrapping_add(1)`). Otherwise (**diagonal bug**): increment **both** `eval_n = (eval_n + 1) & 63` **and** `eval_m = (eval_m + 1) & 3`, and if `eval_n == 0` set `eval_done = true`.
       - Else (`eval_overflow_rem > 0`): decrement `eval_overflow_rem -= 1`, advance byte pointer by 1, and when `eval_overflow_rem == 0` set `eval_done = true`.
   - Any CPU `$2004` read during dots `65..=256` on visible scanlines with rendering enabled returns `oam_eval_latch`.
4. **Dots `257..=320` on BOTH visible (`0..=239`) AND pre-render (`261`) scanlines:**
   - Force `oam_addr = 0` on every dot in `257..=320` while rendering is enabled.
   - At `dot == 257`, latch `fetch_sp_count = if visible { soam_count } else { 0 }` and `fetch_sp_zero = visible && eval_zero_next`.
   - Let `slot = ((dot - 257) / 8) as usize` (`0..8`) and `phase = (dot - 257) % 8` (`0..8`).
   - On visible scanlines, set `oam_eval_latch = soam[slot * 4 + (phase.min(3) as usize)]` (returned by `$2004` reads).
   - Perform the 4 bus reads per slot (each driving the PPU address bus!):
     - `phase == 0`: garbage nametable read at `0x2000 | (v & 0x0FFF)`.
     - `phase == 2`: garbage attribute read at `0x23C0 | (v & 0x0C00) | ((v >> 4) & 0x38) | ((v >> 2) & 0x07)`.
     - `phase == 4`: pattern low read! If `visible && slot < fetch_sp_count`, compute the sprite's 8x8 or 8x16 pattern address from `soam[slot * 4 .. slot * 4 + 4]`; **otherwise** (unused slot `slot >= fetch_sp_count` or pre-render scanline `261`), fetch dummy tile `$FF`: `0x1FF0` in 8x16 mode (`ctrl & 0x20 != 0`), or `((ctrl as u16 & 0x08) << 9) | 0x0FF0` in 8x8 mode (`ctrl & 0x20 == 0`).
     - `phase == 6`: pattern high read at `pat_addr + 8`. If `slot < fetch_sp_count`, store `(lo, hi, attr, x)` (horizontally flipping `lo`/`hi` if `attr & 0x40 != 0`).
     - `phase == 7` when `slot == 7` (`dot == 320`): commit the 8 fetched sprite shifters + `sp_count = fetch_sp_count` + `sp_zero_in_line = fetch_sp_zero` for the upcoming scanline.
5. **Dots `321..=340` on visible scanlines (`scanline < 240`):**
   - Set `oam_eval_latch = soam[0]` (returned by `$2004` reads).

## 3. Real PPU Address-Bus `A12` Rising-Edge Filter & MMC3 `$A001` WRAM Protection (`src/cart.rs`)

- **Remove `Cart::scanline_clock()` completely.** Do not clock MMC3 synthetically at dot 260.
- Route **every** PPU bus address access through `Cart`:
  1. Every PPU CHR read (`$0000..=$1FFF`) calls `cart.chr_fetch_pattern(addr, ppu_clock, scanline, dot)`.
  2. Every PPU nametable read/write (`$2000..=$3EFF`), CHR write (`$0000..=$1FFF`), and palette-underneath read (`addr - 0x1000` on `$2007` reads of `$3F00..=$3FFF`) calls `cart.notify_ppu_addr(addr, ppu_clock, scanline, dot)`.
  3. Second write to `$2006` (`v = t`) and post-`$2007` `increment_v()` also call `cart.notify_ppu_addr(v & 0x3FFF, ppu_clock, scanline, dot)` whenever `!rendering()` or `scanline >= 240 && scanline != 261` (so manual `$2006`/`$2007` A12 toggles during VBlank or with rendering disabled clock MMC3!).
- **MMC3 A12 Low-Pass Filter Rule:**
  - Track `a12_high: bool` (init `false`) and `a12_low_since: u64` (init `0`).
  - Let `a12 = (addr & 0x1000) != 0`.
  - When `!a12`: if `a12_high` was `true`, set `a12_high = false` and `a12_low_since = ppu_clock`.
  - When `a12`: if `!a12_high`, set `a12_high = true`; if `ppu_clock >= a12_low_since + 12`, increment `stats.a12_clocks`, record `PpuBusEventKind::A12Clock` (`addr = addr & 0x3FFF`), and clock the MMC3 Rev-B IRQ counter (`if irq_counter == 0 || irq_reload { irq_counter = irq_latch; irq_reload = false; } else { irq_counter -= 1; }`, and if `irq_counter == 0 && irq_enabled`, set `irq_pending = true`, increment `stats.mmc3_irqs`, and record `PpuBusEventKind::Mmc3Irq`).
- **MMC3 `$A001` PRG-RAM Protection:**
  - Initialize `wram_enabled = true`, `wram_write_protect = false`.
  - Odd writes in `$A000..=$BFFF` (`$A001`) set `wram_enabled = (val & 0x80) != 0` and `wram_write_protect = (val & 0x40) != 0`.
  - When `!wram_enabled`, `$6000..=$7FFF` reads return `None` (open bus) and writes are ignored. When `wram_enabled && wram_write_protect`, reads succeed and writes are ignored.

## 4. MMC2 (`Mapper 9`) & MMC4 (`Mapper 10`) CHR Auto-Latch Mappers (`src/cart.rs`)

Add iNES Mapper `9` (MMC2) and Mapper `10` (MMC4):
- **PRG Banking:**
  - Mapper `9` (MMC2): `$A000..=$AFFF` selects an 8 KiB PRG bank (`val & 0x0F`) at `$8000..=$9FFF`; `$A000..=$FFFF` are fixed to the last three 8 KiB PRG banks (`n8 - 3`, `n8 - 2`, `n8 - 1`).
  - Mapper `10` (MMC4): `$A000..=$AFFF` selects a 16 KiB PRG bank (`val & 0x0F`) at `$8000..=$BFFF`; `$C000..=$FFFF` is fixed to the last 16 KiB PRG bank. `$6000..=$7FFF` provides 8 KiB PRG-RAM.
- **CHR Banks & Dual Latches (`latch0`, `latch1`):**
  - Both latches initialize to `FE` (`true`).
  - `$B000..=$BFFF`: `fd0 = val & 0x1F` (4 KiB CHR bank at `$0000..=$0FFF` when `latch0 == FD`)
  - `$C000..=$CFFF`: `fe0 = val & 0x1F` (4 KiB CHR bank at `$0000..=$0FFF` when `latch0 == FE`)
  - `$D000..=$DFFF`: `fd1 = val & 0x1F` (4 KiB CHR bank at `$1000..=$1FFF` when `latch1 == FD`)
  - `$E000..=$EFFF`: `fe1 = val & 0x1F` (4 KiB CHR bank at `$1000..=$1FFF` when `latch1 == FE`)
  - `$F000..=$FFFF`: `val & 1 == 0` -> `Mirroring::Vertical`, `val & 1 != 0` -> `Mirroring::Horizontal` (unless `four_screen`).
- **Post-Fetch Latch Switching (`chr_fetch_pattern`):**
  - Read the CHR byte at `a = addr & 0x1FFF` using the **currently active** bank **first**, then update the latch:
    - **Mapper `9` (MMC2):** `0x0FD8` -> `latch0 = FD`; `0x0FE8` -> `latch0 = FE`; `0x1FD8..=0x1FDF` -> `latch1 = FD`; `0x1FE8..=0x1FEF` -> `latch1 = FE`.
    - **Mapper `10` (MMC4):** `0x0FD8..=0x0FDF` -> `latch0 = FD`; `0x0FE8..=0x0FEF` -> `latch0 = FE`; `0x1FD8..=0x1FDF` -> `latch1 = FD`; `0x1FE8..=0x1FEF` -> `latch1 = FE`.
  - Whenever either latch changes state (`FD <-> FE`), recompute `chr_map`, increment `stats.latch_switches`, and record `PpuBusEventKind::LatchSwitch` (`addr = a`). Note that CPU writes to `$2006` alone do **not** switch MMC2/MMC4 latches; only pattern reads (`chr_fetch_pattern`) trigger switches.

## 5. `nesctl ppu-trace` CLI Contract (`src/bin/nesctl.rs`)

Keep `nesctl info` and `nesctl run` unchanged and add:
`nesctl ppu-trace <rom.nes> [--frames N] [--max-events M] [--output PATH]`
running `N` frames (default `60`), capturing up to `M` (default `64`) `PpuBusEvent` entries, and printing/writing JSON with exact keys:
```json
{
  "frames": 30,
  "total_ppu_dots": 2680245,
  "a12_clocks": 7230,
  "mmc3_irqs": 30,
  "sprite_overflow_frames": 0,
  "latch_switches": 0,
  "events": [
    {"ppu_clock": 261, "scanline": 0, "dot": 261, "addr": 8176, "kind": "a12_clock"}
  ]
}
```
where `kind` is `"a12_clock"`, `"mmc3_irq"`, or `"latch_switch"`.
