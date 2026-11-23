-- Delays the samples of one channel by DELAY samples, up to 16 * (DELAY_WORDS - 1) - 1: whole clocks in a block RAM,
-- then a shift across two consecutive words. The latency is the same for every delay, so only differences matter.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.player_pkg.all;

entity sample_delay is
    port (
        clk   : in  std_logic;
        delay : in  unsigned(11 downto 0);
        din   : in  sample_word;
        dout  : out sample_word
    );
end entity;

architecture rtl of sample_delay is
    type ram_t is array (0 to DELAY_WORDS - 1) of sample_word;

    signal ram     : ram_t := (others => (others => '0'));
    signal wptr    : unsigned(7 downto 0) := (others => '0');
    signal raddr   : unsigned(7 downto 0) := (others => '0');
    signal rd      : sample_word;
    signal current : sample_word;
    signal before  : sample_word;
    signal fine    : integer range 0 to LANES - 1 := 0;

    attribute ram_style : string;
    attribute ram_style of ram : signal is "block";
    attribute max_fanout : integer;
    attribute max_fanout of fine : signal is 64;
begin

    process (clk)
    begin
        if rising_edge(clk) then
            ram(to_integer(wptr)) <= din;
            wptr  <= wptr + 1;
            raddr <= wptr - delay(11 downto 4) - 1;
            rd    <= ram(to_integer(raddr));

            current <= rd;
            before  <= current;
            fine    <= to_integer(delay(3 downto 0));

            for l in 0 to LANES - 1 loop
                for s in 0 to LANES - 1 loop
                    if s = fine then
                        if l >= s then
                            dout(16 * l + 15 downto 16 * l) <= current(16 * (l - s) + 15 downto 16 * (l - s));
                        else
                            dout(16 * l + 15 downto 16 * l) <=
                                before(16 * (LANES + l - s) + 15 downto 16 * (LANES + l - s));
                        end if;
                    end if;
                end loop;
            end loop;
        end if;
    end process;

end architecture;
