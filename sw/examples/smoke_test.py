"""
First test on the board, to look at on a scope: 1 GHz slots (6 samples at 6 GS/s) on four channels, a short pattern
in a loop, then, without a gap, one second of random symbols played once. Run on the ZCU111 as root:
    python3 examples/smoke_test.py
"""
import numpy as np

from symbol_dac import Channel
from symbol_dac.overlay import SymbolDacOverlay

FULL_SCALE = 32767
SLOTS_PER_SECOND = 1_000_000_000

overlay = SymbolDacOverlay()
dac = overlay.dac

# Symbol k: intensity k % 3 (0 dark), phase k // 3 (0 to 3)
levels_0 = [-FULL_SCALE if k % 3 == 0 else FULL_SCALE for k in range(12)]
levels_1 = [[-FULL_SCALE, FULL_SCALE, 0][k % 3] for k in range(12)]
levels_2 = [(k // 3) * FULL_SCALE // 2 - FULL_SCALE for k in range(12)]
dac.configure(period=6, channels={
    0: Channel(levels=levels_0, width=2, idle=-FULL_SCALE),
    1: Channel(levels=levels_1, width=2, idle=-FULL_SCALE),
    2: Channel(levels=levels_2, width=6, idle=0, delay=30),
    3: Channel(levels=levels_2, width=6, idle=0, delay=30),
})

pattern = dac.write(np.arange(12, dtype=np.uint8), address=0, loop=True)
symbols = np.random.default_rng().integers(0, 12, size=SLOTS_PER_SECOND, dtype=np.uint8)
stream = dac.write(symbols, address=1 << 20)

dac.play(pattern)
print("Looping on 12 symbols:", dac.status())
slot = dac.switch(stream)
print(f"Random symbols from slot {slot}")
dac.wait(timeout=5.0)
print("Done:", dac.status())
