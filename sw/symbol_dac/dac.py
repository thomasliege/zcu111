"""
Driver of the symbol player: what each channel plays for each symbol, symbol streams in the PL DDR4 or drawn from a
key by the FPGA, start, switch from one stream to the next without a gap, and stop.

A stream is a sequence of 8-bit symbols, one per slot of `period` DAC samples. Each channel maps a symbol to a DAC
level through its table, holds that level over the first `width` samples of the slot and its idle level over the
rest, delayed by `delay` samples. Symbols 0 to 254 are free; 255 pads a stream to a whole DDR4 word and plays the
idle level on every channel.
"""
import time
from dataclasses import dataclass, field
from math import gcd

import numpy as np

NUM_CHANNELS = 8
LANES = 16                  # DAC samples per fabric clock
MIN_PERIOD = 4
MAX_PERIOD = 65535
MAX_DELAY = 16 * 255 - 1    # samples
PAD_SYMBOL = 255
WORD_BYTES = 64             # a stream is a whole number of DDR4 words
ALIGN = 4096                # a stream starts on a 4 KB boundary
DDR_BASE = 0x5_0000_0000    # PL DDR4 seen from the PS (block design)
DDR_BYTES = 4 << 30
TABLE_SIZE = 65536          # numbers that the generator draws, each with its symbol
MIN_DRAWN = 1024            # symbols in the shortest drawn stream

PLAYER_ID = 0x53594D50
READER_ID = 0x53594D52

# Player registers
P_ID, P_CTRL, P_STATUS, P_PERIOD, P_ENABLE, P_SLOTS_LO, P_SLOTS_HI = 0x00, 0x04, 0x08, 0x0C, 0x10, 0x14, 0x18
P_CHANNEL, P_CHANNEL_STRIDE = 0x100, 0x10      # + WIDTH 0x0, IDLE 0x4, DELAY 0x8
P_TABLE, P_TABLE_STRIDE = 0x2000, 0x400
PLAYING, DONE, UNDERFLOW = 1, 2, 4

# Reader registers
R_ID, R_CTRL, R_STATUS, R_ADDRESS, R_LENGTH, R_MODE, R_QUEUE, R_SWITCH_LO, R_SWITCH_HI = (
    0x00, 0x04, 0x08, 0x0C, 0x10, 0x14, 0x18, 0x1C, 0x20)
R_KEY, R_TABLE_ADDRESS, R_TABLE_DATA, R_VERSION = 0x24, 0x34, 0x38, 0x3C
LOOP, DRAWN = 1, 2
BUSY, READ_ERROR, PENDING = 1, 4, 8


@dataclass
class Channel:
    """
    What one channel plays.

    Attributes:
        levels (list[int]): DAC level (int16) of symbols 0, 1, ...; at most 255 of them, the symbols left out play idle.
        width (int): samples at the start of each slot that take the level of the symbol; the period holds it over
            the whole slot.
        idle (int): DAC level between pulses, when nothing plays and for the padding symbol.
        delay (int): delay of the channel, in samples, up to MAX_DELAY.
    """
    levels: list
    width: int
    idle: int = 0
    delay: int = 0


@dataclass
class Region:
    """
    A stream written in the DDR4: its offset and length in bytes, and whether it plays in a loop. With a key, the FPGA
    draws its symbols instead, and the address is not used.
    """
    address: int
    length: int
    loop: bool
    key: bytes | None = field(default=None, repr=False)


def stream_bytes(symbols, loop: bool) -> np.ndarray:
    """
    The symbols of a stream as contiguous bytes, repeated to a whole number of DDR4 words if it loops. A stream of
    uint8 is checked in one pass and not copied; write() pads a stream played once with PAD_SYMBOL.

    Raises:
        ValueError: if the stream is empty or a symbol is outside 0 to 254.
    """
    symbols = np.asarray(symbols)
    if symbols.size == 0:
        raise ValueError("Empty stream.")
    if (symbols.dtype != np.uint8 and symbols.min() < 0) or symbols.max() >= PAD_SYMBOL:
        raise ValueError(f"Symbols must be in 0 to {PAD_SYMBOL - 1}, {PAD_SYMBOL} pads the streams.")
    symbols = np.ascontiguousarray(symbols, dtype=np.uint8).ravel()
    if loop:
        return np.tile(symbols, WORD_BYTES // gcd(symbols.size, WORD_BYTES))
    return symbols


def drawn_symbols(key: bytes, table, count: int, start: int = 0) -> np.ndarray:
    """
    The symbols that the FPGA draws from a key, calculated on a PC (needs the cryptography package).

    Args:
        key (bytes): the key given to draw(), 16 bytes.
        table: the table given to write_table().
        count (int): number of symbols.
        start (int): first symbol, counted from the start of the drawn stream.

    Returns:
        np.ndarray: symbols start to start + count - 1, uint8.
    """
    from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

    block, skipped = divmod(start, 8)   # 8 symbols per block of AES, 2 bytes each
    cipher = Cipher(algorithms.AES(key), modes.CTR(block.to_bytes(16, "big"))).encryptor()
    numbers = np.frombuffer(cipher.update(bytes(2 * (skipped + count))), dtype="<u2")
    return np.asarray(table, dtype=np.uint8)[numbers[skipped:]]


def _check_channels(channels: dict, period: int) -> None:
    """
    Raises:
        ValueError: if a channel does not exist, or its width, delay or number of levels is out of range.
    """
    for index, channel in channels.items():
        if not 0 <= index < NUM_CHANNELS:
            raise ValueError(f"No channel {index}.")
        if not 0 <= channel.width <= period:
            raise ValueError(f"Channel {index}: width {channel.width} outside 0 to the period, {period}.")
        if not 0 <= channel.delay <= MAX_DELAY:
            raise ValueError(f"Channel {index}: delay {channel.delay} outside 0 to {MAX_DELAY} samples.")
        if len(channel.levels) > PAD_SYMBOL:
            raise ValueError(f"Channel {index}: {len(channel.levels)} levels, at most {PAD_SYMBOL}.")


class SymbolDac:
    """
    The player and the reader of the overlay, and the DDR4 that holds the streams.

    Args:
        player, reader: register access (read(offset), write(offset, value)) to the symbol player and reader.
        ddr: the DDR4 window, an MMIO whose `array` covers DDR_BYTES.
    """

    def __init__(self, player, reader, ddr):
        self.player = player
        self.reader = reader
        self.ddr = ddr
        if player.read(P_ID) != PLAYER_ID or reader.read(R_ID) != READER_ID:
            raise RuntimeError("The overlay has no symbol player and reader.")

    def configure(self, period: int, channels: dict) -> None:
        """
        Set the period of the slots and what each channel plays; the channels left out are disabled (DAC at 0).
        Stops the stream first.

        Args:
            period (int): DAC samples per slot, MIN_PERIOD to MAX_PERIOD (6 for 1 GHz at 6 GS/s).
            channels (dict[int, Channel]): the enabled channels.

        Raises:
            ValueError: if the period or a channel is out of range.
        """
        if not MIN_PERIOD <= period <= MAX_PERIOD:
            raise ValueError(f"The period must be {MIN_PERIOD} to {MAX_PERIOD} samples, not {period}.")
        _check_channels(channels, period)
        self.stop()
        self.player.write(P_PERIOD, period)
        self._write_channels(channels)
        self.enable(channels)

    def update(self, channels: dict) -> None:
        """
        Change what channels play while the stream plays, at the same period: their tables, widths, idle levels and
        delays. Entries of a table that do not change keep playing as they were.

        Args:
            channels (dict[int, Channel]): the channels to change.

        Raises:
            ValueError: if a channel is out of range.
        """
        _check_channels(channels, self.player.read(P_PERIOD))
        self._write_channels(channels)

    def enable(self, channels) -> None:
        """
        Enable the given channels and disable the others (DAC at 0), without touching the stream.

        Args:
            channels: the indices of the channels to enable.
        """
        self.player.write(P_ENABLE, sum(1 << index for index in set(channels)))

    def _write_channels(self, channels: dict) -> None:
        for index, channel in channels.items():
            base = P_CHANNEL + P_CHANNEL_STRIDE * index
            self.player.write(base + 0x0, channel.width)
            self.player.write(base + 0x4, channel.idle & 0xFFFF)
            self.player.write(base + 0x8, channel.delay)
            table = np.full(256, channel.idle, dtype=np.int16)
            table[:len(channel.levels)] = channel.levels
            for symbol, level in enumerate(table):
                self.player.write(P_TABLE + P_TABLE_STRIDE * index + 4 * symbol, int(level) & 0xFFFF)

    def write(self, symbols, address: int = 0, loop: bool = False) -> Region:
        """
        Write a stream into the DDR4, also while another stream plays, as long as they do not overlap.

        Args:
            symbols: the symbols, one per slot, in 0 to 254.
            address (int): offset in the DDR4, in bytes, a multiple of ALIGN.
            loop (bool): the stream will play in a loop (it is repeated to a whole number of DDR4 words).

        Returns:
            Region: where the stream is, for play() and switch().
        """
        data = stream_bytes(symbols, loop)
        length = -(-data.size // WORD_BYTES) * WORD_BYTES
        if address % ALIGN or address < 0 or address + length > DDR_BYTES:
            raise ValueError(f"The stream ({length} bytes) must start on a multiple of {ALIGN} bytes and fit in "
                             f"the {DDR_BYTES >> 30} GB of the DDR4, not at {address:#x}.")
        # Whole DDR4 words straight from the symbols, then the last one through a small buffer with the padding
        words = self.ddr.array
        body = data.size - data.size % WORD_BYTES
        words[address // 4:(address + body) // 4] = data[:body].view(np.uint32)
        if body < length:
            last = np.full(WORD_BYTES, PAD_SYMBOL, dtype=np.uint8)
            last[:data.size - body] = data[body:]
            words[(address + body) // 4:(address + length) // 4] = last.view(np.uint32)
        return Region(address, length, loop)

    def write_table(self, table) -> None:
        """
        Set the symbols that the FPGA draws. It draws numbers from 0 to 65535, all as likely, and the table gives the
        symbol of each: the probability of a symbol is its share of the table.

        Args:
            table: the symbol of each of the TABLE_SIZE numbers, in 0 to 254.

        Raises:
            ValueError: if the table has another size or a symbol is out of range.
            RuntimeError: if a drawn stream plays.
        """
        table = stream_bytes(table, loop=False)
        if table.size != TABLE_SIZE:
            raise ValueError(f"The table must have {TABLE_SIZE} symbols, not {table.size}.")
        if self.reader.read(R_STATUS) & BUSY and self.reader.read(R_MODE) & DRAWN:
            raise RuntimeError("The table cannot change while a drawn stream plays.")
        self.reader.write(R_TABLE_ADDRESS, 0)
        for symbols in table.view("<u4"):
            self.reader.write(R_TABLE_DATA, int(symbols))

    def draw(self, key: bytes, length: int = MIN_DRAWN, loop: bool = True) -> Region:
        """
        A stream that the FPGA draws from a key with the table of write_table(). The same key always gives the same
        symbols, from the first one: take a new random key for each stream.

        Args:
            key (bytes): 16 bytes.
            length (int): number of symbols, a multiple of WORD_BYTES, at least MIN_DRAWN.
            loop (bool): go on with new symbols after length, without end; another stream can then follow at each
                multiple of length.

        Returns:
            Region: the stream, for play() and switch().

        Raises:
            ValueError: if the key or the length is not valid.
            RuntimeError: if the bitstream has no generator.
        """
        if self.reader.read(R_VERSION) < 2:
            raise RuntimeError("This bitstream cannot draw symbols from a key.")
        if len(key) != 16:
            raise ValueError(f"The key must have 16 bytes, not {len(key)}.")
        if length % WORD_BYTES or not MIN_DRAWN <= length < 1 << 32:
            raise ValueError(f"The length must be a multiple of {WORD_BYTES}, from {MIN_DRAWN} to 2^32 - {WORD_BYTES}, "
                             f"not {length}.")
        return Region(0, length, loop, bytes(key))

    def play(self, region: Region) -> None:
        """Play a stream from its start: the reader fills its FIFO, then the player starts at slot 0."""
        self.stop()
        self._queue(region)
        self.reader.write(R_CTRL, 1)
        time.sleep(1e-3)
        self.player.write(P_CTRL, 1)

    def switch(self, region: Region, timeout: float = 10.0) -> int:
        """
        Make a stream follow the one playing without a gap: at the end of its current iteration if it loops, after
        its last symbol if not. The slots keep their timing across the switch.

        Returns:
            int: the slot, counted from the start of play(), where the new stream starts.

        Raises:
            RuntimeError: if nothing plays, or the stream playing ends before the switch.
            TimeoutError: if the switch has not happened within timeout seconds.
        """
        if not self.reader.read(R_STATUS) & BUSY:
            raise RuntimeError("Nothing plays: start with play().")
        self._queue(region)
        deadline = time.monotonic() + timeout
        while self.reader.read(R_STATUS) & PENDING:
            if self.player.read(P_STATUS) & (DONE | UNDERFLOW):
                raise RuntimeError("The stream ended before the switch.")
            if time.monotonic() > deadline:
                raise TimeoutError("The switch has not happened.")
            time.sleep(1e-4)
        return self.reader.read(R_SWITCH_LO) | (self.reader.read(R_SWITCH_HI) << 32)

    def stop(self, timeout: float = 1.0) -> None:
        """Stop the stream: the channels play their idle level."""
        self.player.write(P_CTRL, 0)
        self.reader.write(R_CTRL, 0)
        deadline = time.monotonic() + timeout
        while self.reader.read(R_STATUS) & BUSY:
            if time.monotonic() > deadline:
                raise TimeoutError("The reader does not stop.")
            time.sleep(1e-4)

    def wait(self, timeout: float) -> None:
        """
        Wait for a stream played once to end.

        Raises:
            TimeoutError: if it has not ended within timeout seconds.
            RuntimeError: if the player ran out of symbols or the reader got a read error.
        """
        deadline = time.monotonic() + timeout
        while not self.player.read(P_STATUS) & (DONE | UNDERFLOW):
            if time.monotonic() > deadline:
                raise TimeoutError("The stream has not ended.")
            time.sleep(1e-3)
        status = self.status()
        if status["underflow"] or status["read_error"]:
            raise RuntimeError(f"The stream did not play correctly: {status}.")

    def status(self) -> dict:
        """State of the player and the reader, and the number of slots played since the start."""
        player = self.player.read(P_STATUS)
        reader = self.reader.read(R_STATUS)
        return {
            "playing":    bool(player & PLAYING),
            "done":       bool(player & DONE),
            "underflow":  bool(player & UNDERFLOW),
            "slots":      self.player.read(P_SLOTS_LO) | (self.player.read(P_SLOTS_HI) << 32),
            "reading":    bool(reader & BUSY),
            "read_error": bool(reader & READ_ERROR),
            "pending":    bool(reader & PENDING),
        }

    def _queue(self, region: Region) -> None:
        self.reader.write(R_ADDRESS, region.address)
        self.reader.write(R_LENGTH, region.length)
        if region.key is not None:
            for i in range(4):
                self.reader.write(R_KEY + 4 * i, int.from_bytes(region.key[4 * i:4 * i + 4], "big"))
        self.reader.write(R_MODE, LOOP * region.loop | DRAWN * (region.key is not None))
        self.reader.write(R_QUEUE, 1)
