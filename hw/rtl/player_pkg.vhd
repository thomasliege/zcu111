library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package player_pkg is

    constant LANES       : integer := 16;   -- DAC samples per fabric clock (6 GS/s at 375 MHz)
    constant CHANNELS    : integer := 8;
    constant WORD_BYTES  : integer := 8;    -- symbols per word of the symbol stream
    constant WINDOW      : integer := 5;    -- slots one fabric clock can touch, for a period of at least 4 samples
    constant DELAY_WORDS : integer := 256;  -- depth of the delay line of a channel, in fabric clocks

    subtype symbol_t is std_logic_vector(7 downto 0);
    subtype level_t is std_logic_vector(15 downto 0);
    subtype sample_word is std_logic_vector(16 * LANES - 1 downto 0);
    subtype window_index is integer range 0 to WINDOW - 1;

    type symbol_window is array (0 to WINDOW - 1) of symbol_t;
    type lane_index is array (0 to LANES - 1) of window_index;
    type lane_position is array (0 to LANES - 1) of unsigned(15 downto 0);

end package;
