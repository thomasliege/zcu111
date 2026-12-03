-- Symbols drawn from a key, without end. Block n, the number n encrypted with the key (AES-128 in counter mode), gives
-- the 8 symbols 8 n to 8 n + 7: each takes 16 of its 128 bits, a number whose symbol is read in a table of 65536. The
-- probability of a symbol is thus its share of the table, and any symbol can be computed from the key alone.
--
-- The generator answers bursts as a memory does, one at a time, with words of 64 symbols. The blocks of a burst go
-- through the cipher and the table into a buffer, which never overflows: a block is only drawn if it has a place there.
-- START takes a key and goes back to symbol 0; the burst before must be over. The table is written in order, 8 symbols
-- in two writes, while nothing is drawn.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity symbol_generator is
    port (
        clk         : in  std_logic;
        rst         : in  std_logic;

        table_we    : in  std_logic;
        table_addr  : in  unsigned(13 downto 0);                 -- first of the four numbers, divided by 4
        table_data  : in  std_logic_vector(31 downto 0);         -- their symbols, the first in the lowest byte

        start       : in  std_logic;
        key         : in  std_logic_vector(127 downto 0);

        burst_valid : in  std_logic;
        burst_ready : out std_logic;
        burst_len   : in  unsigned(7 downto 0);                  -- words of the burst, less one

        m_tdata     : out std_logic_vector(511 downto 0);        -- 64 symbols, the first in the lowest byte
        m_tlast     : out std_logic;                             -- last word of the burst
        m_tvalid    : out std_logic;
        m_tready    : in  std_logic
    );
end entity;

architecture rtl of symbol_generator is
    constant SYMBOLS      : integer := 8;    -- per block
    constant WORD_BLOCKS  : integer := 8;    -- blocks per word
    constant BUFFER_DEPTH : integer := 64;   -- blocks, more than the cipher and the table hold (a power of 2)
    constant TABLE_DELAY  : integer := 4;    -- clocks from a block to its symbols

    subtype group_t is std_logic_vector(8 * SYMBOLS - 1 downto 0);   -- 8 symbols
    type select_array is array (1 to TABLE_DELAY - 1) of unsigned(2 downto 0);
    type buffer_t is array (0 to BUFFER_DEPTH - 1) of group_t;
    type table_t is array (0 to 8191) of group_t;

    -- Blocks to draw
    signal number       : unsigned(63 downto 0) := (others => '0');
    signal blocks_left  : unsigned(11 downto 0) := (others => '0');
    signal reserved     : unsigned(6 downto 0) := (others => '0');   -- blocks drawn and not yet in a word
    signal draw         : std_logic;
    signal block_in     : std_logic_vector(127 downto 0);
    signal cipher_ready : std_logic;
    signal drawn_valid  : std_logic;
    signal drawn        : std_logic_vector(127 downto 0);

    -- Table
    signal low_half     : std_logic_vector(31 downto 0) := (others => '0');
    signal write_en     : std_logic := '0';
    signal write_addr   : unsigned(12 downto 0) := (others => '0');
    signal write_data   : group_t := (others => '0');
    signal symbols_out  : group_t := (others => '0');
    signal valid        : std_logic_vector(TABLE_DELAY - 1 downto 0) := (others => '0');

    -- Buffer, its pointers counted modulo twice its depth, then the word being filled
    signal fifo         : buffer_t := (others => (others => '0'));
    signal written      : unsigned(6 downto 0) := (others => '0');
    signal taken        : unsigned(6 downto 0) := (others => '0');
    signal take         : std_logic;
    signal filled       : unsigned(3 downto 0) := (others => '0');
    signal word         : std_logic_vector(511 downto 0) := (others => '0');
    signal words_left   : unsigned(8 downto 0) := (others => '0');

    attribute ram_style : string;
    attribute ram_style of fifo : signal is "distributed";
begin

    -- Draw: one block per clock, while the burst asks for some and the buffer has a place for them
    draw        <= '1' when blocks_left /= 0 and reserved(6) = '0' else '0';
    block_in    <= x"0000000000000000" & std_logic_vector(number);
    burst_ready <= '1' when words_left = 0 and cipher_ready = '1' else '0';

    cipher : entity work.aes128
        port map (
            clk     => clk,
            rst     => rst,
            load    => start,
            key     => key,
            ready   => cipher_ready,
            s_valid => draw,
            s_block => block_in,
            m_valid => drawn_valid,
            m_block => drawn
        );

    -- Table: the same one for each of the 8 symbols of a block. A row holds the symbols of 8 numbers in a row
    process (clk)
    begin
        if rising_edge(clk) then
            write_en <= '0';
            if table_we = '1' then
                if table_addr(0) = '0' then
                    low_half <= table_data;
                else
                    write_en   <= '1';
                    write_addr <= table_addr(13 downto 1);
                    write_data <= table_data & low_half;
                end if;
            end if;

            valid <= valid(TABLE_DELAY - 2 downto 0) & drawn_valid;
            if rst = '1' then
                valid <= (others => '0');
            end if;
        end if;
    end process;

    lookup : for j in 0 to SYMBOLS - 1 generate
        signal rows    : table_t := (others => (others => '0'));
        signal address : unsigned(12 downto 0) := (others => '0');
        signal row_mem : group_t := (others => '0');
        signal row     : group_t := (others => '0');
        signal column  : select_array := (others => (others => '0'));
        attribute ram_style of rows : signal is "ultra";
    begin
        process (clk)
            variable random : unsigned(15 downto 0);
        begin
            if rising_edge(clk) then
                -- Bytes 2 j and 2 j + 1 of the block, the first one the lowest
                random(7 downto 0)  := unsigned(drawn(127 - 16 * j downto 120 - 16 * j));
                random(15 downto 8) := unsigned(drawn(119 - 16 * j downto 112 - 16 * j));
                address   <= random(15 downto 3);
                column(1) <= random(2 downto 0);

                if write_en = '1' then
                    rows(to_integer(write_addr)) <= write_data;
                end if;
                row_mem   <= rows(to_integer(address));
                column(2) <= column(1);

                row       <= row_mem;
                column(3) <= column(2);

                for i in 0 to 7 loop
                    if column(3) = i then
                        symbols_out(8 * j + 7 downto 8 * j) <= row(8 * i + 7 downto 8 * i);
                    end if;
                end loop;
            end if;
        end process;
    end generate;

    -- Buffer, and words of 8 blocks
    take     <= '1' when written /= taken and filled < WORD_BLOCKS else '0';
    m_tdata  <= word;
    m_tvalid <= '1' when filled = WORD_BLOCKS else '0';
    m_tlast  <= '1' when words_left = 1 else '0';

    process (clk)
        variable words : unsigned(8 downto 0);
    begin
        if rising_edge(clk) then
            if valid(TABLE_DELAY - 1) = '1' then
                fifo(to_integer(written(5 downto 0))) <= symbols_out;
            end if;
            for i in 0 to WORD_BLOCKS - 1 loop
                if take = '1' and filled = i then
                    word(64 * i + 63 downto 64 * i) <= fifo(to_integer(taken(5 downto 0)));
                end if;
            end loop;

            if rst = '1' then
                number      <= (others => '0');
                blocks_left <= (others => '0');
                reserved    <= (others => '0');
                written     <= (others => '0');
                taken       <= (others => '0');
                filled      <= (others => '0');
                words_left  <= (others => '0');
            else
                if start = '1' then
                    number <= (others => '0');
                elsif draw = '1' then
                    number <= number + 1;
                end if;

                if burst_valid = '1' and words_left = 0 and cipher_ready = '1' then
                    words       := resize(burst_len, 9) + 1;
                    words_left  <= words;
                    blocks_left <= words & "000";
                else
                    if draw = '1' then
                        blocks_left <= blocks_left - 1;
                    end if;
                    if filled = WORD_BLOCKS and m_tready = '1' then
                        words_left <= words_left - 1;
                    end if;
                end if;

                if draw = '1' and take = '0' then
                    reserved <= reserved + 1;
                elsif draw = '0' and take = '1' then
                    reserved <= reserved - 1;
                end if;
                if valid(TABLE_DELAY - 1) = '1' then
                    written <= written + 1;
                end if;
                if take = '1' then
                    taken  <= taken + 1;
                    filled <= filled + 1;
                elsif filled = WORD_BLOCKS and m_tready = '1' then
                    filled <= (others => '0');
                end if;
            end if;
        end if;
    end process;

end architecture;
