-- Checks the cipher, and its model, on the test values of NIST, with blocks in consecutive clocks and a change of key;
-- then the generator: the symbols of two keys in bursts of several lengths, taken with random pauses, against the
-- model and against numbers computed with the Python package cryptography; its speed when nothing holds it back; and
-- the shares of the symbols with the probabilities of an exchange.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;
use work.symbol_model.all;

entity tb_symbol_generator is
end entity;

architecture sim of tb_symbol_generator is
    constant T         : time := 3.0 ns;
    constant MAX_WORDS : integer := 2048;

    type block_list is array (natural range <>) of block_t;
    type int_list is array (natural range <>) of integer;
    type word_list is array (0 to MAX_WORDS - 1) of std_logic_vector(511 downto 0);

    -- SP 800-38A, F.5.1 (AES-128 in counter mode), and FIPS 197, C.1
    constant KEY_A   : block_t := x"2b7e151628aed2a6abf7158809cf4f3c";
    constant PLAIN_A : block_list(0 to 3) := (
        x"f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff", x"f0f1f2f3f4f5f6f7f8f9fafbfcfdff00",
        x"f0f1f2f3f4f5f6f7f8f9fafbfcfdff01", x"f0f1f2f3f4f5f6f7f8f9fafbfcfdff02");
    constant CIPHER_A : block_list(0 to 3) := (
        x"ec8cdf7398607cb0f2d21675ea9ea1e4", x"362b7c3c6773516318a077d7fc5073ae",
        x"6a2cc3787889374fbeb4c81b17ba6c44", x"e89c399ff0f198c6d40a31db156cabfe");
    constant KEY_B    : block_t := x"000102030405060708090a0b0c0d0e0f";
    constant PLAIN_B  : block_t := x"00112233445566778899aabbccddeeff";
    constant CIPHER_B : block_t := x"69c4e0d86a7b0430d8cdb78070b4c55a";

    -- First numbers of KEY_A: np.frombuffer(AES-CTR from 0, "<u2"), with the package cryptography
    constant NUMBERS_A : int_list(0 to 15) := (
        63357, 3179, 47130, 45977, 16958, 18416, 7097, 28500, 4695, 16509, 45364, 49086, 62638, 47462, 29383, 50799);

    constant BURSTS : int_list(0 to 4) := (64, 16, 1, 5, 64);   -- words

    signal clk         : std_logic := '0';
    signal rst         : std_logic := '1';

    signal c_load      : std_logic := '0';
    signal c_key       : block_t := (others => '0');
    signal c_ready     : std_logic;
    signal c_s_valid   : std_logic := '0';
    signal c_s_block   : block_t := (others => '0');
    signal c_m_valid   : std_logic;
    signal c_m_block   : block_t;

    signal table_we    : std_logic := '0';
    signal table_addr  : unsigned(13 downto 0) := (others => '0');
    signal table_data  : std_logic_vector(31 downto 0) := (others => '0');
    signal start       : std_logic := '0';
    signal key         : block_t := (others => '0');
    signal burst_valid : std_logic := '0';
    signal burst_ready : std_logic;
    signal burst_len   : unsigned(7 downto 0) := (others => '0');
    signal tdata       : std_logic_vector(511 downto 0);
    signal tlast       : std_logic;
    signal tvalid      : std_logic;
    signal tready      : std_logic := '0';

    signal always_take : std_logic := '0';
    signal clear       : std_logic := '1';
    signal received    : integer := 0;
    signal words       : word_list := (others => (others => '0'));
    signal lasts       : std_logic_vector(0 to MAX_WORDS - 1) := (others => '0');
begin

    clk <= not clk after T / 2;

    -- A word that never comes fails the simulation instead of hanging it
    watchdog : process
    begin
        wait for 300 us;
        report "still waiting after 300 us" severity failure;
    end process;

    cipher : entity work.aes128
        port map (
            clk => clk, rst => rst, load => c_load, key => c_key, ready => c_ready,
            s_valid => c_s_valid, s_block => c_s_block, m_valid => c_m_valid, m_block => c_m_block
        );

    dut : entity work.symbol_generator
        port map (
            clk => clk, rst => rst, table_we => table_we, table_addr => table_addr, table_data => table_data,
            start => start, key => key, burst_valid => burst_valid, burst_ready => burst_ready, burst_len => burst_len,
            m_tdata => tdata, m_tlast => tlast, m_tvalid => tvalid, m_tready => tready
        );

    -- Sink, ready about 1 clock out of 8 (slower than the generator) or always, recording each word
    sink : process (clk)
        variable seed1, seed2 : positive := 5;
        variable r            : real;
    begin
        if rising_edge(clk) then
            uniform(seed1, seed2, r);
            if always_take = '1' or r < 0.12 then
                tready <= '1';
            else
                tready <= '0';
            end if;
            if clear = '1' then
                received <= 0;
            elsif tvalid = '1' and tready = '1' then
                words(received) <= tdata;
                lasts(received) <= tlast;
                received        <= received + 1;
            end if;
        end if;
    end process;

    main : process
        variable numbers : number_array;
        variable total   : integer;
        variable clocks  : integer;
        variable counts  : int_list(0 to 47);
        variable s       : integer;
        variable share   : real;
        variable sigma   : real;

        procedure write_table(exchange : boolean) is
            variable number : integer;
            variable symbol : integer;
        begin
            for a in 0 to 16383 loop
                for i in 0 to 3 loop
                    number := 4 * a + i;
                    if exchange then
                        symbol := exchange_symbol(number);
                    else
                        symbol := scrambled_symbol(number);
                    end if;
                    table_data(8 * i + 7 downto 8 * i) <= std_logic_vector(to_unsigned(symbol, 8));
                end loop;
                table_addr <= to_unsigned(a, 14);
                table_we   <= '1';
                wait until rising_edge(clk);
            end loop;
            table_we <= '0';
            wait for 5 * T;
            wait until rising_edge(clk);
        end procedure;

        procedure take_key(new_key : block_t) is
        begin
            key   <= new_key;
            start <= '1';
            clear <= '1';
            wait until rising_edge(clk);
            start <= '0';
            clear <= '0';
        end procedure;

        procedure ask(count : integer) is
        begin
            burst_len   <= to_unsigned(count - 1, 8);
            burst_valid <= '1';
            wait until rising_edge(clk) and burst_ready = '1';
            burst_valid <= '0';
        end procedure;

        procedure check_symbols(name : string; from_key : block_t; count : integer) is
        begin
            for w in 0 to count - 1 loop
                for b in 0 to 7 loop
                    numbers := numbers_of_key(from_key, 8 * w + b);
                    for j in 0 to 7 loop
                        assert to_integer(unsigned(words(w)(64 * b + 8 * j + 7 downto 64 * b + 8 * j))) =
                               scrambled_symbol(numbers(j))
                            report name & ": wrong symbol " & integer'image(64 * w + 8 * b + j) severity failure;
                    end loop;
                end loop;
            end loop;
        end procedure;
    begin
        -- 1. The model, then the cipher: 4 blocks in a row with one key, then one block with another
        for i in 0 to 3 loop
            assert encrypt(KEY_A, PLAIN_A(i)) = CIPHER_A(i) report "model: wrong block" severity failure;
        end loop;
        assert encrypt(KEY_B, PLAIN_B) = CIPHER_B report "model: wrong block" severity failure;
        for i in 0 to 15 loop
            numbers := numbers_of_key(KEY_A, i / 8);
            assert numbers(i mod 8) = NUMBERS_A(i) report "model: numbers other than in Python" severity failure;
        end loop;

        wait for 10 * T;
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);
        assert c_ready = '0' report "cipher: ready without a key" severity failure;
        c_key  <= KEY_A;
        c_load <= '1';
        wait until rising_edge(clk);
        c_load <= '0';
        wait until rising_edge(clk) and c_ready = '1';
        for i in 0 to 3 loop
            c_s_block <= PLAIN_A(i);
            c_s_valid <= '1';
            wait until rising_edge(clk);
        end loop;
        c_s_valid <= '0';
        wait until rising_edge(clk) and c_m_valid = '1';
        for i in 0 to 3 loop
            assert c_m_valid = '1' and c_m_block = CIPHER_A(i) report "cipher: wrong block, key A" severity failure;
            wait until rising_edge(clk);
        end loop;
        assert c_m_valid = '0' report "cipher: too many blocks" severity failure;
        c_key  <= KEY_B;
        c_load <= '1';
        wait until rising_edge(clk);
        c_load <= '0';
        wait until rising_edge(clk);
        assert c_ready = '0' report "cipher: ready while the key is expanded" severity failure;
        wait until rising_edge(clk) and c_ready = '1';
        c_s_block <= PLAIN_B;
        c_s_valid <= '1';
        wait until rising_edge(clk);
        c_s_valid <= '0';
        wait until rising_edge(clk) and c_m_valid = '1';
        assert c_m_block = CIPHER_B report "cipher: wrong block, key B" severity failure;

        -- 2. The symbols of two keys, the second from its first symbol again
        assert burst_ready = '0' report "generator: ready without a key" severity failure;
        write_table(exchange => false);
        take_key(KEY_A);
        total := 0;
        for i in BURSTS'range loop
            ask(BURSTS(i));
            total := total + BURSTS(i);
            wait until rising_edge(clk) and received = total;
            assert lasts(total - 1) = '1' report "key A: no TLAST at the end of a burst" severity failure;
            for w in total - BURSTS(i) to total - 2 loop
                assert lasts(w) = '0' report "key A: TLAST within a burst" severity failure;
            end loop;
        end loop;
        check_symbols("key A", KEY_A, total);
        take_key(KEY_B);
        ask(20);
        wait until rising_edge(clk) and received = 20;
        check_symbols("key B", KEY_B, 20);

        -- 3. Speed: at least 1.5 symbols per ns, even with bursts of 16 words, when nothing holds the generator back
        always_take <= '1';
        take_key(KEY_A);
        clocks := 0;
        for i in 1 to 4 loop
            ask(16);
            while received < 16 * i loop
                wait until rising_edge(clk);
                clocks := clocks + 1;
            end loop;
        end loop;
        report "64 words in bursts of 16: " & integer'image(clocks) & " clocks, " &
               real'image(4096.0 / (3.0 * real(clocks))) & " symbols per ns";
        assert 4096.0 / (3.0 * real(clocks)) > 1.5 report "generator: too slow" severity failure;

        -- 4. Shares of the symbols with the table of an exchange, over 1280 words (81920 symbols)
        write_table(exchange => true);
        take_key(KEY_B);
        for i in 1 to 20 loop
            ask(64);
            wait until rising_edge(clk) and received = 64 * i;
        end loop;
        counts := (others => 0);
        for w in 0 to 64 * 20 - 1 loop
            for i in 0 to 63 loop
                s := to_integer(unsigned(words(w)(8 * i + 7 downto 8 * i)));
                assert s < 48 report "exchange: no such symbol" severity failure;
                counts(s) := counts(s) + 1;
            end loop;
        end loop;
        for group_of in 0 to 2 loop
            total := 0;
            for k in 0 to 15 loop
                total := total + counts(16 * group_of + k);
            end loop;
            case group_of is
                when 0      => share := 0.51;
                when 1      => share := 0.19;
                when others => share := 0.30;
            end case;
            sigma := sqrt(share * (1.0 - share) / real(64 * 64 * 20));
            report "exchange: " & real'image(real(total) / real(64 * 64 * 20)) & " for " & real'image(share);
            assert abs (real(total) / real(64 * 64 * 20) - share) < 5.0 * sigma
                report "exchange: wrong probability" severity failure;
            for k in 0 to 15 loop
                assert abs (real(counts(16 * group_of + k)) / real(64 * 64 * 20) - share / 16.0) <
                       5.0 * sqrt(share / 16.0 / real(64 * 64 * 20))
                    report "exchange: wrong probability of a phase" severity failure;
            end loop;
        end loop;

        report "tb_symbol_generator: PASS";
        std.env.finish;
    end process;

end architecture;
