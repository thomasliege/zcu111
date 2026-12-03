# zcu111 — symbol streams on the RF DACs

A ZCU111 overlay that plays long, non-repeating waveforms on the 8 RF DACs (6 GS/s). Instead of DAC samples, it plays
one 8-bit **symbol per slot**, which the FPGA turns into a pulse on every channel. The symbols are read from the PL
DDR4 (at 1 GHz slots this is 1 GB/s, so its 4 GB hold about 4 s), or **drawn from a key** by the FPGA itself, without
preparation and without end. A stream plays once or in a loop, and the next one can follow it without a gap, keeping
the timing of the slots.

## How a stream plays

```
 PS ──HPM1_FPD──► PL DDR4 (4 GB) ──► reader ─► slice ─► 64→8 bytes ─► FIFO ─► slice ─► player ──► 8 DACs
     (writes the                    (DDR4 clock,                     (64 KB,          (375 MHz,   tiles 228, 229
      symbols)                       with the generator)              clock            16 samples  6 GS/s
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

**Symbols drawn from a key.** Instead of reading a stream from the DDR4, the reader can draw it from a 128-bit key.
The generator encrypts the numbers 0, 1, 2, ... with AES-128 (counter mode); each result of 16 bytes gives 8 symbols,
two bytes each. Two bytes are a random number from 0 to 65535, and a table gives the symbol of each number: the
probability of a symbol is its share of the table. With the key and the table, a PC finds any symbol again:
`drawn_symbols(key, table, count, start)`, which needs the `cryptography` package.

Queued in a loop, a drawn stream never repeats: it goes on with new symbols until another one is queued, a second key
for example, and the new one takes over at the end of the current block (`LENGTH` symbols). At each change of key the
generator stops for about 0.15 µs, which the FIFO hides. It draws 2 symbols per ns in blocks of 1024, the shortest
to use. The table is written before the stream plays, not during it.

Limits: `period` from 4 to 65535 samples (1.5 GHz to 91.6 kHz slots); streams start on a 4 KB boundary of the
DDR4. The FIFO holds 65 536 symbols, and the reader refills it far faster than the player empties it (up to 1.5 GB/s
at a period of 4). If the player ever runs out of symbols, it stops and sets `underflow`.

## Layout

| Path | Content |
|---|---|
| `hw/rtl/` | VHDL of the two custom blocks, used as module references in the block design |
| `hw/rtl/symbol_player.vhd` | player (DAC clock): registers, `slot_engine`, 8 × (`channel_mapper` → `sample_delay`) |
| `hw/rtl/symbol_reader.vhd` | reader (DDR4 clock): bursts from the DDR4 or the generator to an AXI-Stream, region after region |
| `hw/rtl/symbol_generator.vhd`, `aes128.vhd` | generator inside the reader: cipher, table, buffer |
| `hw/rtl/axil_slave.vhd`, `player_pkg.vhd` | AXI4-Lite register bus, shared constants and types |
| `hw/bd/symbol_dac.tcl` | block design: PS, RF data converter, clocks, PL DDR4, interconnects, the two blocks |
| `hw/constraints/` | `timing.xdc` (the three clock domains are asynchronous), `bitstream.xdc` (compression) |
| `hw/scripts/` | `create_project.tcl`, `build.tcl` (bitstream into `sw/`), `simulate.tcl` |
| `hw/sim/` | self-checking testbenches of the player, the generator, the reader and the whole chain; `symbol_model.vhd`, what the generator must draw |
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

To play symbols drawn from a key after the synchronisation frame, instead of a frame written in the DDR4:

```python
import secrets
import numpy as np
from symbol_dac import drawn_symbols

probabilities = [0.51, 0.19, 0.30]   # of symbols 0, 1 and 2
table = np.searchsorted(np.cumsum(probabilities), (np.arange(65536) + 0.5) / 65536).astype(np.uint8)
dac.write_table(table)               # about 16000 register writes
key = secrets.token_bytes(16)
dac.play(sync)
slot = dac.switch(dac.draw(key))     # new symbols without end, until the next switch() or stop()

sent = drawn_symbols(key, table, count=1_000_000)   # on a PC: the symbols of slots slot, slot + 1, ...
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
| 0x14 | MODE | RW | bit 0: the region loops; bit 1: it is drawn from KEY instead of read from ADDRESS |
| 0x18 | QUEUE | W | queue the region of ADDRESS, LENGTH, MODE and KEY |
| 0x1C, 0x20 | SWITCH_LO, SWITCH_HI | R | slot, from the start of the run, where the last queued region started |
| 0x24 to 0x30 | KEY0 to KEY3 | W | key of a drawn region, its first byte in the highest bits of KEY0 |
| 0x34 | TABLE_ADDRESS | W | number whose symbol is written next, a multiple of 8 |
| 0x38 | TABLE_DATA | W | symbols of the next 4 numbers, the first in the lowest byte; an even number of writes |
| 0x3C | VERSION | R | 2, or 0 for the first bitstream, without generator |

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

The generator runs on the clock of the DDR4 (333 MHz, 3 ns). It is a pipeline without feedback: it only draws the
blocks that have a place in its buffer, so nothing has to stop it.

## Status

The bitstream in `sw/symbol_dac/bitstream` was built on 2026-12-03 **with the generator** and is **not tested on a board
yet**: timing met, with 29 ps of margin in the 375 MHz DAC domain and 95 ps in the 333 MHz DDR4 domain. The reader with
its generator takes about 3000 LUTs, 77 half block RAMs and 16 UltraRAMs. The four testbenches pass, and the one of the
generator also passes on the circuit synthesised by Vivado.

The version before, without the generator (commit 57f0257), was tested on a board with a scope on 2026-11-24. The
driver works with both, but `draw()` refuses a bitstream without generator.

## Origin

The DAC and clock settings (tiles, 300 MHz reference, 375 MHz fabric clock from tile 229, LMK04208/LMX2594 files)
are those of the current `rfsoc_qfate` bitstream of MP-QKD, read from its `.hwh`. Its two 10 MHz outputs
(`clk_10_0`, `clk_10_1`) are left out: nothing uses them, the boards lock on the White Rabbit 10 MHz through their
clock input, which the LMK04208 and LMX2594 files handle as before. The PL DDR4 setup and the clock
groups follow the ZCU111 projects of [QICK](https://github.com/openquantumhardware/qick) (MIT).
