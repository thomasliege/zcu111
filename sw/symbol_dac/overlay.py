"""
The symbol_dac overlay on the ZCU111: loads the bitstream and brings the board up for the symbol player, in order:
the LMK04208 and LMX2594 clocks, the DAC tiles at 6 GS/s with the 375 MHz fabric clock, the calibration of the PL
DDR4.
"""
import os
import time

import xrfclk
import xrfdc  # noqa: F401  (registers the driver of the RF data converter before the overlay is loaded)
from pynq import MMIO, Overlay

from symbol_dac.dac import DDR_BASE, DDR_BYTES, SymbolDac

HERE = os.path.dirname(os.path.realpath(__file__))
BITSTREAM = os.path.join(HERE, "bitstream", "symbol_dac.bit")
LMK_FILE = os.path.join(HERE, "clocks", "LMK04208_122.88.txt")
LMX_FILE = os.path.join(HERE, "clocks", "LMX2594_300.0.txt")

DAC_REFCLK_MHZ = 300.0
DAC_RATE_MHZ = 6000.0
CLOCK_LOCKED, DDR_CALIBRATED = 1, 2   # bits of channel 2 of clock_ctrl


def tics_registers(path: str) -> list:
    """Register values of a TICS Pro export: one register per line, its value in hexadecimal at the end."""
    with open(path) as file:
        return [int(line.split("\t")[-1], 16) for line in file if line.strip()]


def program_clocks() -> None:
    """Program the LMK04208 (122.88 MHz) and the LMX2594 (300 MHz reference of the DAC tiles)."""
    if not xrfclk.lmk_devices and not xrfclk.lmx_devices:
        xrfclk.xrfclk._find_devices()
    for lmk in xrfclk.lmk_devices:
        xrfclk.xrfclk._write_LMK_regs(tics_registers(LMK_FILE), lmk)
    for lmx in xrfclk.lmx_devices:
        xrfclk.xrfclk._write_LMX_regs(tics_registers(LMX_FILE), lmx)


class SymbolDacOverlay(Overlay):
    """
    Overlay of the symbol player.

    Attributes:
        dac (SymbolDac): the driver of the player, for configure(), write(), play() and stop().
    """

    def __init__(self, bitfile_name: str = BITSTREAM, timeout: float = 5.0, **kwargs):
        super().__init__(bitfile_name, **kwargs)

        # A DAC tile only finishes starting once the reset of its sample stream is released, which follows the lock of
        # the 375 MHz clock, made from the output clock of tile 229: release that clock, start tile 229 first, and
        # reset the clock if it did not lock by itself on the output clock that has just appeared
        self.clock_ctrl.channel1.write(0, 1)
        program_clocks()
        try:
            self.rfdc.dac_tiles[1].DynamicPLLConfig(1, DAC_REFCLK_MHZ, DAC_RATE_MHZ)
        except RuntimeError:
            self.clock_ctrl.channel1.write(1, 1)
            time.sleep(1e-3)
            self.clock_ctrl.channel1.write(0, 1)
        self._wait_for(CLOCK_LOCKED, "The 375 MHz DAC clock does not lock.", timeout)
        self.rfdc.dac_tiles[0].DynamicPLLConfig(1, DAC_REFCLK_MHZ, DAC_RATE_MHZ)
        for index in (0, 1):
            state = self.rfdc.IPStatus["DACTileStatus"][index].get("TileState")
            if state != 15:
                raise RuntimeError(f"DAC tile {228 + index} has not finished starting (state {state}).")
        self._wait_for(DDR_CALIBRATED, "The PL DDR4 is not calibrated.", timeout)

        self.dac = SymbolDac(self.player, self.reader, MMIO(DDR_BASE, DDR_BYTES))

    def _wait_for(self, bit: int, message: str, timeout: float) -> None:
        deadline = time.monotonic() + timeout
        while not self.clock_ctrl.channel2.read() & bit:
            if time.monotonic() > deadline:
                raise RuntimeError(message)
            time.sleep(1e-3)
