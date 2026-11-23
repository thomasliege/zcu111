-- Cuts the time into slots of PERIOD samples, one symbol of the stream per slot. Each clock covers LANES samples: for
-- each lane it gives the slot the sample falls in (an index in a window of the next WINDOW symbols) and the position
-- of the sample in that slot.
--
-- The symbols wait in a ring buffer, written one word at a time and read through a pointer, so nothing is ever
-- shifted. The slot timing is computed one clock ahead of the buffer, so that every feedback loop goes from a register
-- through one adder or one small comparison back to a register. Playing starts once the buffer is full, or the stream
-- has ended, and stops after the last symbol of the stream (done) or when the stream runs dry (underflow).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.player_pkg.all;

entity slot_engine is
    port (
        clk       : in  std_logic;
        rst       : in  std_logic;
        run       : in  std_logic;
        period    : in  unsigned(15 downto 0);   -- at least WINDOW - 1

        s_tdata   : in  std_logic_vector(8 * WORD_BYTES - 1 downto 0);
        s_tlast   : in  std_logic;
        s_tvalid  : in  std_logic;
        s_tready  : out std_logic;

        playing   : out std_logic;
        symbols   : out symbol_window;
        valid     : out std_logic_vector(WINDOW - 1 downto 0);
        index     : out lane_index;
        position  : out lane_position;

        done      : out std_logic;
        underflow : out std_logic;
        slots     : out unsigned(63 downto 0)
    );
end entity;

architecture rtl of slot_engine is
    constant BUFFER_WORDS : integer := 4;   -- the write slot is bits 4 downto 3 of the symbol count
    constant BUFFER_BYTES : integer := BUFFER_WORDS * WORD_BYTES;

    type byte_buffer is array (0 to BUFFER_BYTES - 1) of symbol_t;
    type offset_array is array (0 to WINDOW - 1) of signed(19 downto 0);

    -- Timing of the next clock
    signal minus_kp    : offset_array := (others => (others => '0'));   -- -k * period
    signal pos_next    : unsigned(15 downto 0) := (others => '0');
    signal timing_on   : std_logic := '0';

    -- Timing of this clock: position of lane 0 in its slot, slots that end in this clock, slot of the last lane
    signal pos         : unsigned(15 downto 0) := (others => '0');
    signal advance     : window_index := 0;
    signal last_slot   : window_index := 0;

    -- Ring buffer; symbols written and symbol of the slot at lane 0, both counted modulo 64
    signal buf         : byte_buffer := (others => (others => '0'));
    signal written     : unsigned(5 downto 0) := (others => '0');
    signal base        : unsigned(5 downto 0) := (others => '0');
    signal fill        : unsigned(5 downto 0);
    signal ready       : std_logic;

    signal active      : std_logic := '0';
    signal eos         : std_logic := '0';
    signal run_d       : std_logic := '0';
    signal consumed    : window_index := 0;
    signal done_r      : std_logic := '0';
    signal underflow_r : std_logic := '0';
    signal slots_r     : unsigned(63 downto 0) := (others => '0');
begin

    fill     <= written - base;
    ready    <= '1' when run = '1' and eos = '0' and fill <= BUFFER_BYTES - WORD_BYTES else '0';
    s_tready <= ready;

    done      <= done_r;
    underflow <= underflow_r;
    slots     <= slots_r;

    -- Slot timing, one clock ahead: sums(k) is the position of lane 0 at the next clock if k slots end in this one
    timing : process (clk)
        type sum_array is array (0 to WINDOW - 1) of signed(19 downto 0);
        variable sums : sum_array;
        variable k    : window_index;
        variable k1   : window_index;
    begin
        if rising_edge(clk) then
            for j in 0 to WINDOW - 1 loop
                minus_kp(j) <= -signed(resize(period * to_unsigned(j, 3), 20));
            end loop;

            for j in 0 to WINDOW - 1 loop
                sums(j) := signed(resize(pos_next, 20)) + LANES + minus_kp(j);
            end loop;
            k  := 0;
            k1 := 0;
            for j in 1 to WINDOW - 1 loop
                if sums(j) >= 0 then
                    k := j;
                end if;
                if sums(j) > 0 then
                    k1 := j;
                end if;
            end loop;

            if timing_on = '1' then
                pos_next <= unsigned(sums(k)(15 downto 0));
            else
                pos_next <= (others => '0');
            end if;
            pos       <= pos_next;
            advance   <= k;
            last_slot <= k1;
        end if;
    end process;

    control : process (clk)
        variable k : window_index;
        variable d : signed(19 downto 0);
    begin
        if rising_edge(clk) then
            run_d <= run;

            -- Samples of this clock: slot and position of each lane, symbols of the window
            for l in 0 to LANES - 1 loop
                k := 0;
                d := signed(resize(pos, 20)) + l;
                for j in 1 to WINDOW - 1 loop
                    if signed(resize(pos, 20)) + l + minus_kp(j) >= 0 then
                        k := j;
                        d := signed(resize(pos, 20)) + l + minus_kp(j);
                    end if;
                end loop;
                index(l)    <= k;
                position(l) <= unsigned(d(15 downto 0));
            end loop;
            for i in 0 to WINDOW - 1 loop
                symbols(i) <= buf(to_integer(base(4 downto 0) + i));
                if fill > i then
                    valid(i) <= '1';
                else
                    valid(i) <= '0';
                end if;
            end loop;
            playing <= active;

            consumed <= 0;
            if rst = '1' or run = '0' then
                written   <= (others => '0');
                base      <= (others => '0');
                eos       <= '0';
                active    <= '0';
                timing_on <= '0';
                if rst = '1' then
                    done_r      <= '0';
                    underflow_r <= '0';
                    slots_r     <= (others => '0');
                end if;
            else
                if ready = '1' and s_tvalid = '1' then
                    for w in 0 to BUFFER_WORDS - 1 loop
                        if to_integer(written(4 downto 3)) = w then
                            for j in 0 to WORD_BYTES - 1 loop
                                buf(WORD_BYTES * w + j) <= s_tdata(8 * j + 7 downto 8 * j);
                            end loop;
                        end if;
                    end loop;
                    written <= written + WORD_BYTES;
                    eos     <= s_tlast;
                end if;

                slots_r <= slots_r + consumed;
                if active = '1' then
                    base <= base + advance;
                    if fill > advance then
                        consumed <= advance;
                    else
                        consumed <= to_integer(fill);
                    end if;
                    if eos = '0' and fill <= last_slot then
                        active      <= '0';
                        timing_on   <= '0';
                        underflow_r <= '1';
                    elsif eos = '1' and fill <= advance then
                        active    <= '0';
                        timing_on <= '0';
                        done_r    <= '1';
                    end if;
                elsif timing_on = '1' then
                    active <= '1';
                elsif run_d = '1' and done_r = '0' and underflow_r = '0' and
                      (fill = BUFFER_BYTES or (eos = '1' and fill /= 0)) then
                    timing_on <= '1';
                end if;

                if run_d = '0' then
                    done_r      <= '0';
                    underflow_r <= '0';
                    slots_r     <= (others => '0');
                end if;
            end if;
        end if;
    end process;

end architecture;
