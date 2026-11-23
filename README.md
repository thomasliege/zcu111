# zcu111 — symbol streams on the RF DACs

A ZCU111 overlay that plays long, non-repeating waveforms on the 8 RF DACs (6 GS/s). Instead of DAC samples, the
PL DDR4 holds one 8-bit **symbol per slot**; the FPGA turns each symbol into a pulse on every channel. At 1 GHz
slots this is 1 GB/s, so the 4 GB of the DDR4 hold about 4 s of symbols. A stream plays once or in a loop, and the
next one can follow it without a gap, keeping the timing of the slots.

## How a stream plays

```
 PS ──HPM1_FPD──► PL DDR4 (4 GB) ──► reader ─► slice ─► 64→8 bytes ─► FIFO ─► slice ─► player ──► 8 DACs
     (writes the                    (DDR4 clock)                     (64 KB,          (375 MHz,   tiles 228, 229
      symbols)                                                        clock            16 samples  6 GS/s
 PS ──HPM0_LPD──► registers of the player, reader, RF converter, clocks               crossing)    per clock)
```

- Time is cut into **slots** of `period` DAC samples (6 for 1 GHz), all channels in step. Slot *k* plays symbol *k*.
- Each channel has a **table** of 256 DAC levels. In each slot, its first `width` samples take the level of the
  symbol and the others the channel's `idle` level; `width = period` holds the level over the whole slot.
- Each channel has its own **delay**, 0 to 4079 samples, applied after the mapping: the channels share the slot
  timing, so their relative alignment depends only on the delays, and stays the same from one run to the next.
- Before a stream, after it and while stopped, the enabled channels play their idle level; disabled channels play 0.
- Symbols 0–254 are free. Symbol 255 pads a stream played once to a whole DDR4 word (64 bytes) and plays the idle level
  on every channel. A stream played in a loop is instead repeated up to a whole number of DDR4 words.

**Switching.** While a stream plays, another one can be queued: it starts right after the last symbol of the stream
if that plays once, or at the end of its current iteration if it loops, with no gap and no change in the slot
timing. The reader gives the slot where the new stream started. This is how a synchronisation frame played in a loop
hands over to the QKD frame without losing the alignment measured on it.

Limits: `period` from 4 to 65535 samples (1.5 GHz to 91.6 kHz slots); streams start on a 4 KB boundary of the
DDR4. The FIFO holds 65 536 symbols, and the reader refills it far faster than the player empties it (up to 1.5 GB/s
at a period of 4). If the player ever runs out of symbols, it stops and sets `underflow`.

## Layout

| Path | Content |
|---|---|
| `hw/rtl/` | VHDL of the two custom blocks, used as module references in the block design |
| `hw/rtl/symbol_player.vhd` | player (DAC clock): registers, `slot_engine`, 8 × (`channel_mapper` → `sample_delay`) |
| `hw/rtl/symbol_reader.vhd` | reader (DDR4 clock): AXI4 bursts from the DDR4 to an AXI-Stream, region after region |
| `hw/rtl/axil_slave.vhd`, `player_pkg.vhd` | AXI4-Lite register bus, shared constants and types |
| `hw/bd/symbol_dac.tcl` | block design: PS, RF data converter, clocks, PL DDR4, interconnects, the two blocks |
| `hw/constraints/` | `timing.xdc` (the three clock domains are asynchronous), `bitstream.xdc` (compression) |
| `hw/scripts/` | `create_project.tcl`, `build.tcl` (bitstream into `sw/`), `simulate.tcl` |
| `hw/sim/` | self-checking testbenches of the player and the reader |
| `sw/symbol_dac/` | Python package for the board: `overlay.py` (bring-up), `dac.py` (driver), clock files, bitstream |
| `sw/tests/` | tests of the driver, without the board |
| `sw/examples/smoke_test.py` | first test on the board |

## Build

Vivado 2022.2, the version of the current bitstreams (PYNQ 3.0 on the boards), from the root of the repository:

```
vivado -mode batch -source hw/scripts/simulate.tcl   # testbenches, each prints PASS
vivado -mode batch -source hw/scripts/build.tcl      # project in build/, then symbol_dac.bit/.hwh in sw/symbol_dac/bitstream
```

The project uses the `Flow_PerfOptimized_high` synthesis and `Performance_ExplorePostRoutePhysOpt` implementation
strategies. `build.tcl` stops without copying the bitstream if timing is not met. `create_project.tcl` alone gives a
project to open in the GUI (`build/symbol_dac/symbol_dac.xpr`).

## On the board

Copy `sw/` to the board, then as root:

```
pip3 install -e sw/
python3 sw/examples/smoke_test.py
```

```python
from symbol_dac import Channel
from symbol_dac.overlay import SymbolDacOverlay

dac = SymbolDacOverlay().dac
dac.configure(period=6, channels={0: Channel(levels=[-32767, 32767], width=2, idle=-32767)})
sync = dac.write(sync_symbols, address=0, loop=True)
frame = dac.write(qkd_symbols, address=1 << 20)
dac.play(sync)                    # the synchronisation frame, in a loop
slot = dac.switch(frame)          # the QKD frame from the end of an iteration; slot where it starts
dac.wait(timeout=10)
```

The driver tests run anywhere: `cd sw && python -m pytest`.

## Registers

Player (`player`, DAC clock), byte offsets; all registers 32-bit, levels are 16-bit two's complement.

| Offset | Name | Access | Content |
|---|---|---|---|
| 0x0000 | ID | R | 0x53594D50 ("SYMP") |
| 0x0004 | CTRL | RW | bit 0 `run`: 1 plays the stream once the buffer is full, 0 stops (idle levels) |
| 0x0008 | STATUS | R | bit 0 playing, bit 1 done (last symbol played), bit 2 underflow (stopped, out of symbols); cleared at the start of a run |
| 0x000C | PERIOD | RW | samples per slot, 4 to 65535 (smaller values play 4) |
| 0x0010 | ENABLE | RW | bit *c*: channel *c* plays, else 0 |
| 0x0014, 0x0018 | SLOTS_LO, SLOTS_HI | R | slots played since the start of the run |
| 0x0100 + 0x10 *c* | WIDTH | RW | samples of the pulse at the start of each slot |
| 0x0104 + 0x10 *c* | IDLE | RW | idle level |
| 0x0108 + 0x10 *c* | DELAY | RW | delay in samples, 0 to 4079 |
| 0x2000 + 0x400 *c* + 4 *s* | TABLE | W | level of symbol *s* on channel *c* |

Reader (`reader`, DDR4 clock).

| Offset | Name | Access | Content |
|---|---|---|---|
| 0x00 | ID | R | 0x53594D52 ("SYMR") |
| 0x04 | CTRL | RW | bit 0 `run`: 1 starts with the queued region, 0 stops and drops a queued region |
| 0x08 | STATUS | R | bit 0 busy, bit 1 done (last word of the stream read), bit 2 read error, bit 3 a region is queued |
| 0x0C | ADDRESS | RW | offset of a region in the DDR4, a multiple of 4096 |
| 0x10 | LENGTH | RW | bytes, a multiple of 64 |
| 0x14 | MODE | RW | bit 0: the region loops |
| 0x18 | QUEUE | W | queue the region of ADDRESS, LENGTH and MODE |
| 0x1C, 0x20 | SWITCH_LO, SWITCH_HI | R | slot, from the start of the run, where the last queued region started |

`clock_ctrl` (AXI GPIO): channel 1 bit 0 holds the reset of the 375 MHz clock (set at power-up, released by the
overlay once the DAC tiles run); channel 2 bit 0 is its lock, bit 1 the calibration of the DDR4. The DDR4 is at
0x5_0000_0000 for the PS.

A run: the driver stops both blocks, queues the region, starts the reader (it fills the FIFO), then the player.
Stopping the reader drains its bursts and holds its side of the stream in reset, the player holds the register
slice in front of it in reset, so each run starts from an empty stream.

## Timing

Every clock of the player carries 16 samples at 375 MHz, which leaves about 2.3 ns per register-to-register path.
The design keeps every feedback loop to one adder or one small comparison between two registers:

- the slot engine computes the slot timing one clock ahead, and keeps the symbols in a ring buffer read through a
  pointer (nothing is shifted); its `tready` comes almost straight from registers;
- each channel registers its own copy of the outputs of the engine, and its table write port is replicated
  (`max_fanout`), so that no signal drives all eight channels at once;
- register slices sit at both ends of the stream, so that no handshake runs through two blocks in one clock;
- the samples get one more register on their way to the DAC tiles, at the edge of the die.

## Status

Written, not yet simulated or built. The first steps are `simulate.tcl`, then `build.tcl`, then the smoke test with
a scope. Points to check on the first build:

- the board interface names of the DDR4 (`ddr4_sdram_075`, `default_sysclk1_300mhz`, from QICK on board file 1.4)
  in the ZCU111 board file of Vivado 2022.2;
- the speed of `write()`: it goes through the PS mapping of the DDR4, probably a few hundred MB/s.

## Origin

The DAC and clock settings (tiles, 300 MHz reference, 375 MHz fabric clock from tile 229, LMK04208/LMX2594 files)
are those of the current `rfsoc_qfate` bitstream of MP-QKD, read from its `.hwh`. Its two 10 MHz outputs
(`clk_10_0`, `clk_10_1`) are left out: nothing uses them, the boards lock on the White Rabbit 10 MHz through their
clock input, which the LMK04208 and LMX2594 files handle as before. The PL DDR4 setup and the clock
groups follow the ZCU111 projects of [QICK](https://github.com/openquantumhardware/qick) (MIT).
