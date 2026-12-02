-- DAC samples of one channel: in each slot, the first WIDTH samples take the level of the slot's symbol in the
-- channel's table, the others the idle level. Idle level when nothing plays, 0 when the channel is disabled.
-- Each channel registers its own copy of the outputs of the slot engine, so that they do not fan out to all channels.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.player_pkg.all;

entity channel_mapper is
    port (
        clk        : in  std_logic;

        table_we   : in  std_logic;
        table_addr : in  symbol_t;
        table_data : in  level_t;
        enable     : in  std_logic;
        idle       : in  level_t;
        width      : in  unsigned(15 downto 0);

        playing    : in  std_logic;
        symbols    : in  symbol_window;
        valid      : in  std_logic_vector(WINDOW - 1 downto 0);
        index      : in  lane_index;
        position   : in  lane_position;

        samples    : out sample_word
    );
end entity;

architecture rtl of channel_mapper is
    type table_t is array (0 to 255) of level_t;
    type level_window is array (0 to WINDOW - 1) of level_t;

    signal table      : table_t := (others => (others => '0'));
    signal we_r       : std_logic := '0';
    signal waddr_r    : symbol_t := (others => '0');
    signal wdata_r    : level_t := (others => '0');

    signal playing_r  : std_logic := '0';
    signal symbols_r  : symbol_window := (others => (others => '0'));
    signal valid_r    : std_logic_vector(WINDOW - 1 downto 0) := (others => '0');
    signal index_r    : lane_index := (others => 0);
    signal position_r : lane_position := (others => (others => '0'));

    signal levels     : level_window := (others => (others => '0'));
    signal slot       : lane_index := (others => 0);
    signal lit        : std_logic_vector(LANES - 1 downto 0) := (others => '0');

    attribute ram_style : string;
    attribute ram_style of table : signal is "distributed";
    attribute max_fanout : integer;
    attribute max_fanout of we_r, waddr_r, wdata_r : signal is 64;
    -- Synthesis would merge these copies, identical in every channel, back into one driving all eight
    attribute dont_touch : string;
    attribute dont_touch of playing_r, symbols_r, valid_r, index_r, position_r, slot : signal is "true";
begin

    process (clk)
    begin
        if rising_edge(clk) then
            we_r    <= table_we;
            waddr_r <= table_addr;
            wdata_r <= table_data;
            if we_r = '1' then
                table(to_integer(unsigned(waddr_r))) <= wdata_r;
            end if;

            playing_r  <= playing;
            symbols_r  <= symbols;
            valid_r    <= valid;
            index_r    <= index;
            position_r <= position;

            for k in 0 to WINDOW - 1 loop
                levels(k) <= table(to_integer(unsigned(symbols_r(k))));
            end loop;
            for l in 0 to LANES - 1 loop
                slot(l) <= index_r(l);
                if playing_r = '1' and valid_r(index_r(l)) = '1' and position_r(l) < width then
                    lit(l) <= '1';
                else
                    lit(l) <= '0';
                end if;
            end loop;

            for l in 0 to LANES - 1 loop
                if enable = '0' then
                    samples(16 * l + 15 downto 16 * l) <= (others => '0');
                elsif lit(l) = '1' then
                    samples(16 * l + 15 downto 16 * l) <= levels(slot(l));
                else
                    samples(16 * l + 15 downto 16 * l) <= idle;
                end if;
            end loop;
        end if;
    end process;

end architecture;
