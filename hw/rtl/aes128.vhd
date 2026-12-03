-- AES-128 cipher (FIPS 197) as a pipeline: one block per clock, 21 clocks of latency. A round takes two clocks, first
-- its bytes (SubBytes, ShiftRows; Vivado puts these tables in block RAM) then its columns (MixColumns, AddRoundKey),
-- so that no path crosses more than a few levels of logic. LOAD takes a key, which is expanded in 10 clocks, then
-- READY; no block may be in the pipeline meanwhile. Byte 0 of a block or of a key is in its 8 most significant bits,
-- the order in which FIPS 197 writes them.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity aes128 is
    port (
        clk     : in  std_logic;
        rst     : in  std_logic;

        load    : in  std_logic;
        key     : in  std_logic_vector(127 downto 0);
        ready   : out std_logic;

        s_valid : in  std_logic;
        s_block : in  std_logic_vector(127 downto 0);
        m_valid : out std_logic;
        m_block : out std_logic_vector(127 downto 0)
    );
end entity;

architecture rtl of aes128 is
    constant ROUNDS  : integer := 10;
    constant LATENCY : integer := 2 * ROUNDS + 1;

    subtype byte_t is std_logic_vector(7 downto 0);
    subtype word_t is std_logic_vector(31 downto 0);
    subtype block_t is std_logic_vector(127 downto 0);
    type byte_table is array (0 to 255) of byte_t;
    type block_array is array (natural range <>) of block_t;

    constant SBOX : byte_table := (
        x"63", x"7c", x"77", x"7b", x"f2", x"6b", x"6f", x"c5", x"30", x"01", x"67", x"2b", x"fe", x"d7", x"ab", x"76",
        x"ca", x"82", x"c9", x"7d", x"fa", x"59", x"47", x"f0", x"ad", x"d4", x"a2", x"af", x"9c", x"a4", x"72", x"c0",
        x"b7", x"fd", x"93", x"26", x"36", x"3f", x"f7", x"cc", x"34", x"a5", x"e5", x"f1", x"71", x"d8", x"31", x"15",
        x"04", x"c7", x"23", x"c3", x"18", x"96", x"05", x"9a", x"07", x"12", x"80", x"e2", x"eb", x"27", x"b2", x"75",
        x"09", x"83", x"2c", x"1a", x"1b", x"6e", x"5a", x"a0", x"52", x"3b", x"d6", x"b3", x"29", x"e3", x"2f", x"84",
        x"53", x"d1", x"00", x"ed", x"20", x"fc", x"b1", x"5b", x"6a", x"cb", x"be", x"39", x"4a", x"4c", x"58", x"cf",
        x"d0", x"ef", x"aa", x"fb", x"43", x"4d", x"33", x"85", x"45", x"f9", x"02", x"7f", x"50", x"3c", x"9f", x"a8",
        x"51", x"a3", x"40", x"8f", x"92", x"9d", x"38", x"f5", x"bc", x"b6", x"da", x"21", x"10", x"ff", x"f3", x"d2",
        x"cd", x"0c", x"13", x"ec", x"5f", x"97", x"44", x"17", x"c4", x"a7", x"7e", x"3d", x"64", x"5d", x"19", x"73",
        x"60", x"81", x"4f", x"dc", x"22", x"2a", x"90", x"88", x"46", x"ee", x"b8", x"14", x"de", x"5e", x"0b", x"db",
        x"e0", x"32", x"3a", x"0a", x"49", x"06", x"24", x"5c", x"c2", x"d3", x"ac", x"62", x"91", x"95", x"e4", x"79",
        x"e7", x"c8", x"37", x"6d", x"8d", x"d5", x"4e", x"a9", x"6c", x"56", x"f4", x"ea", x"65", x"7a", x"ae", x"08",
        x"ba", x"78", x"25", x"2e", x"1c", x"a6", x"b4", x"c6", x"e8", x"dd", x"74", x"1f", x"4b", x"bd", x"8b", x"8a",
        x"70", x"3e", x"b5", x"66", x"48", x"03", x"f6", x"0e", x"61", x"35", x"57", x"b9", x"86", x"c1", x"1d", x"9e",
        x"e1", x"f8", x"98", x"11", x"69", x"d9", x"8e", x"94", x"9b", x"1e", x"87", x"e9", x"ce", x"55", x"28", x"df",
        x"8c", x"a1", x"89", x"0d", x"bf", x"e6", x"42", x"68", x"41", x"99", x"2d", x"0f", x"b0", x"54", x"bb", x"16"
    );

    function substitute(b : byte_t) return byte_t is
    begin
        return SBOX(to_integer(unsigned(b)));
    end function;

    -- Twice a byte, in the field of AES
    function double(b : byte_t) return byte_t is
    begin
        return (b(6 downto 0) & '0') xor ("000" & b(7) & b(7) & '0' & b(7) & b(7));
    end function;

    -- A block is 4 columns of 4 bytes: byte 4 c + r is in row r of column c
    function get(b : block_t; r : integer; c : integer) return byte_t is
        constant HIGH : integer := 127 - 8 * (4 * (c mod 4) + r mod 4);
    begin
        return b(HIGH downto HIGH - 7);
    end function;

    -- SubBytes, then ShiftRows: row r turned by r columns
    function sub_shift(b : block_t) return block_t is
        variable result : block_t;
    begin
        for c in 0 to 3 loop
            for r in 0 to 3 loop
                result(127 - 8 * (4 * c + r) downto 120 - 8 * (4 * c + r)) := substitute(get(b, r, c + r));
            end loop;
        end loop;
        return result;
    end function;

    function mix_columns(b : block_t) return block_t is
        variable result : block_t;
    begin
        for c in 0 to 3 loop
            for r in 0 to 3 loop
                result(127 - 8 * (4 * c + r) downto 120 - 8 * (4 * c + r)) :=
                    double(get(b, r, c) xor get(b, r + 1, c)) xor get(b, r + 1, c) xor get(b, r + 2, c) xor
                    get(b, r + 3, c);
            end loop;
        end loop;
        return result;
    end function;

    -- The key of a round from that of the round before
    function next_key(k : block_t; rcon : byte_t) return block_t is
        variable w0, w1, w2, w3 : word_t;
        variable result         : block_t;
    begin
        w0 := k(127 downto 96) xor ((substitute(k(23 downto 16)) xor rcon) & substitute(k(15 downto 8)) &
                                    substitute(k(7 downto 0)) & substitute(k(31 downto 24)));
        w1 := k(95 downto 64) xor w0;
        w2 := k(63 downto 32) xor w1;
        w3 := k(31 downto 0) xor w2;
        result := w0 & w1 & w2 & w3;
        return result;
    end function;

    -- Keys of the rounds, and their expansion: the last one found, and the next round (0 when there is none to find)
    signal round_keys : block_array(0 to ROUNDS) := (others => (others => '0'));
    signal last_key   : block_t := (others => '0');
    signal rcon       : byte_t := (others => '0');
    signal round      : integer range 0 to ROUNDS := 0;
    signal expanded   : std_logic := '0';

    -- Pipeline: blocks after the first and second half of each round
    signal bytes      : block_array(1 to ROUNDS) := (others => (others => '0'));
    signal columns    : block_array(0 to ROUNDS) := (others => (others => '0'));
    signal valid      : std_logic_vector(LATENCY - 1 downto 0) := (others => '0');
begin

    ready   <= expanded;
    m_valid <= valid(LATENCY - 1);
    m_block <= columns(ROUNDS);

    expansion : process (clk)
    begin
        if rising_edge(clk) then
            if load = '1' then
                round_keys(0) <= key;
                last_key      <= key;
                rcon          <= x"01";
                round         <= 1;
                expanded      <= '0';
            elsif round /= 0 then
                round_keys(round) <= next_key(last_key, rcon);
                last_key          <= next_key(last_key, rcon);
                rcon              <= double(rcon);
                if round = ROUNDS then
                    round    <= 0;
                    expanded <= '1';
                else
                    round <= round + 1;
                end if;
            end if;
            if rst = '1' then
                round    <= 0;
                expanded <= '0';
            end if;
        end if;
    end process;

    cipher : process (clk)
    begin
        if rising_edge(clk) then
            columns(0) <= s_block xor round_keys(0);
            for r in 1 to ROUNDS loop
                bytes(r) <= sub_shift(columns(r - 1));
                if r < ROUNDS then
                    columns(r) <= mix_columns(bytes(r)) xor round_keys(r);
                else
                    columns(r) <= bytes(r) xor round_keys(r);
                end if;
            end loop;

            valid <= valid(LATENCY - 2 downto 0) & s_valid;
            if rst = '1' then
                valid <= (others => '0');
            end if;
        end if;
    end process;

end architecture;
