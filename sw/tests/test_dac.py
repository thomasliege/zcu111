import numpy as np
import pytest

from symbol_dac.dac import (
    BUSY, DONE, P_CHANNEL, P_CTRL, P_ENABLE, P_PERIOD, P_STATUS, P_TABLE, P_TABLE_STRIDE, PAD_SYMBOL, PENDING,
    PLAYER_ID, R_ADDRESS, R_CTRL, R_KEY, R_LENGTH, R_MODE, R_QUEUE, R_STATUS, R_SWITCH_HI, R_SWITCH_LO,
    R_TABLE_ADDRESS, R_TABLE_DATA, R_VERSION, READER_ID, TABLE_SIZE, WORD_BYTES, Channel, Region, SymbolDac,
    drawn_symbols, stream_bytes,
)


class FakeRegisters:
    def __init__(self, ident):
        self.values = {0: ident}
        self.writes = []

    def read(self, offset):
        return self.values.get(offset, 0)

    def write(self, offset, value):
        self.values[offset] = value
        self.writes.append((offset, value))


class FakeMemory:
    def __init__(self, size):
        self.array = np.zeros(size // 4, dtype=np.uint32)


def make_dac():
    return SymbolDac(FakeRegisters(PLAYER_ID), FakeRegisters(READER_ID), FakeMemory(1 << 20))


def test_wrong_overlay():
    with pytest.raises(RuntimeError):
        SymbolDac(FakeRegisters(0), FakeRegisters(READER_ID), FakeMemory(4096))


def test_stream_padded_once():
    dac = make_dac()
    region = dac.write(np.arange(100, dtype=np.uint8), address=4096)
    written = dac.ddr.array.view(np.uint8)[4096:4096 + 192]
    assert region.length == 128
    assert np.array_equal(written[:100], np.arange(100))
    assert np.all(written[100:128] == PAD_SYMBOL)
    assert np.all(written[128:] == 0)


def test_stream_whole_words_not_copied():
    symbols = np.arange(128, dtype=np.uint8) % 7
    assert np.shares_memory(stream_bytes(symbols, loop=False), symbols)


def test_stream_repeated_in_loop():
    symbols = np.arange(24) % 7
    data = stream_bytes(symbols, loop=True)
    assert data.size % WORD_BYTES == 0
    assert np.array_equal(data, np.tile(symbols, data.size // symbols.size))


@pytest.mark.parametrize("symbols", [np.array([], dtype=int), np.array([0, 255]), np.array([-1, 3]),
                                     np.array([3, 255], dtype=np.uint8)])
def test_stream_invalid(symbols):
    with pytest.raises(ValueError):
        stream_bytes(symbols, loop=False)


def test_configure():
    dac = make_dac()
    dac.configure(6, {0: Channel(levels=[-8000, 8000], width=2, idle=-8000, delay=0),
                      3: Channel(levels=[100, 200, 300], width=6, idle=-1, delay=40)})
    player = dac.player.values
    assert player[P_PERIOD] == 6
    assert player[P_ENABLE] == 0b1001
    assert player[P_CHANNEL + 0x30 + 0x0] == 6
    assert player[P_CHANNEL + 0x30 + 0x4] == 0xFFFF
    assert player[P_CHANNEL + 0x30 + 0x8] == 40
    table = [player[P_TABLE + P_TABLE_STRIDE * 3 + 4 * s] for s in range(256)]
    assert table[:3] == [100, 200, 300]
    assert all(level == 0xFFFF for level in table[3:])
    assert player[P_TABLE + 4] == 8000


def test_update_while_playing():
    dac = make_dac()
    dac.player.values[P_PERIOD] = 6
    dac.player.writes.clear()
    dac.update({2: Channel(levels=[5], width=6, idle=-1, delay=3)})
    assert (P_CTRL, 0) not in dac.player.writes
    assert dac.player.values[P_CHANNEL + 0x28] == 3 and dac.player.values[P_TABLE + 2 * P_TABLE_STRIDE] == 5
    with pytest.raises(ValueError):
        dac.update({2: Channel(levels=[5], width=7)})


def test_enable():
    dac = make_dac()
    dac.enable([0, 3, 3])
    assert dac.player.values[P_ENABLE] == 0b1001


@pytest.mark.parametrize("period, channel", [
    (3, Channel(levels=[], width=1)),
    (6, Channel(levels=[], width=7)),
    (6, Channel(levels=[], width=1, delay=5000)),
    (6, Channel(levels=[0] * 256, width=1)),
])
def test_configure_invalid(period, channel):
    with pytest.raises(ValueError):
        make_dac().configure(period, {0: channel})


def test_write_and_play():
    dac = make_dac()
    region = dac.write(np.arange(70) % 5, address=8192, loop=False)
    assert region == Region(8192, 128, False)
    written = dac.ddr.array.view(np.uint8)[8192:8192 + 128]
    assert np.array_equal(written[:70], np.arange(70) % 5)

    dac.play(region)
    reader = dac.reader.values
    assert reader[R_ADDRESS] == 8192 and reader[R_LENGTH] == 128 and reader[R_MODE] == 0
    assert dac.reader.writes[-2:] == [(R_QUEUE, 1), (R_CTRL, 1)]
    assert dac.player.writes[-1] == (P_CTRL, 1)


def test_write_misaligned():
    with pytest.raises(ValueError):
        make_dac().write([1, 2, 3], address=100)


def test_switch():
    dac = make_dac()
    dac.reader.values.update({R_STATUS: BUSY, R_SWITCH_LO: 5120, R_SWITCH_HI: 1})
    slot = dac.switch(Region(1 << 20, 640, True))
    assert slot == (1 << 32) + 5120
    assert dac.reader.values[R_MODE] == 1
    assert dac.reader.writes[-1] == (R_QUEUE, 1)


def test_switch_without_stream():
    with pytest.raises(RuntimeError):
        make_dac().switch(Region(0, 64, False))


def test_switch_after_the_end():
    dac = make_dac()
    dac.reader.values[R_STATUS] = BUSY | PENDING
    dac.player.values[P_STATUS] = DONE
    with pytest.raises(RuntimeError):
        dac.switch(Region(0, 64, False))


KEY = bytes.fromhex("2b7e151628aed2a6abf7158809cf4f3c")


def test_write_table():
    dac = make_dac()
    table = np.arange(TABLE_SIZE) % 251
    dac.write_table(table)
    assert dac.reader.writes[0] == (R_TABLE_ADDRESS, 0)
    assert dac.reader.writes[1] == (R_TABLE_DATA, 0x03020100)   # the first symbol in the lowest byte
    data = [value for offset, value in dac.reader.writes if offset == R_TABLE_DATA]
    assert np.array_equal(np.array(data, dtype="<u4").view(np.uint8), table)


def test_write_table_invalid():
    dac = make_dac()
    with pytest.raises(ValueError):
        dac.write_table(np.zeros(100, dtype=np.uint8))
    with pytest.raises(ValueError):
        dac.write_table(np.full(TABLE_SIZE, PAD_SYMBOL))
    dac.reader.values.update({R_STATUS: BUSY, R_MODE: 3})
    with pytest.raises(RuntimeError):
        dac.write_table(np.zeros(TABLE_SIZE, dtype=np.uint8))
    dac.reader.values[R_MODE] = 1   # a stream of the DDR4 plays: the table is free
    dac.write_table(np.zeros(TABLE_SIZE, dtype=np.uint8))


def test_switch_to_a_key_and_back():
    dac = make_dac()
    dac.reader.values.update({R_VERSION: 2, R_STATUS: BUSY})
    dac.switch(dac.draw(KEY, length=4096))
    reader = dac.reader.values
    assert [reader[R_KEY + 4 * i] for i in range(4)] == [0x2b7e1516, 0x28aed2a6, 0xabf71588, 0x09cf4f3c]
    assert reader[R_LENGTH] == 4096 and reader[R_MODE] == 3
    assert dac.reader.writes[-1] == (R_QUEUE, 1)
    dac.switch(Region(0, 640, True))
    assert reader[R_MODE] == 1


def test_draw_invalid():
    dac = make_dac()
    with pytest.raises(RuntimeError):   # first bitstream, without generator
        dac.draw(KEY)
    dac.reader.values[R_VERSION] = 2
    for key, length in ((KEY[:8], 1024), (KEY, 512), (KEY, 1025), (KEY, 1 << 32)):
        with pytest.raises(ValueError):
            dac.draw(key, length)


def test_drawn_symbols():
    pytest.importorskip("cryptography")
    table = np.arange(TABLE_SIZE) // 256    # the symbol is the high byte of the number, the second of the two
    # AES-128 of the number 0 with this key (RFC 4493): 7df76b0c 1ab899b3 3e42f047 b91b546f
    assert drawn_symbols(KEY, table, 8).tobytes().hex() == "f70cb8b342471b6f"
    symbols = drawn_symbols(KEY, table, 5000)
    assert np.array_equal(drawn_symbols(KEY, table, 1000, start=2999), symbols[2999:3999])
