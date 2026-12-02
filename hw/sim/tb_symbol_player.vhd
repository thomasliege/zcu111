-- Plays random symbol streams, with random gaps in the stream, for several periods, widths and delays, and checks
-- every sample of channels 0 to 3 against the expected waveform; channel 4, disabled, must stay at 0. The last case
-- is shorter than the buffer of the player, which then starts at the end of the stream.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

entity tb_symbol_player is
end entity;

architecture sim of tb_symbol_player is
    constant T          : time := 2.667 ns;
    constant N_CHECKED  : integer := 4;
    constant MAX_COUNT  : integer := 200;
    constant MAX_SAMPLE : integer := 32768;

    type int_array is array (natural range <>) of integer;
    type case_t is record
        period : integer;
        count  : integer;   -- symbols, a multiple of 8
        widths : int_array(0 to N_CHECKED - 1);
        delays : int_array(0 to N_CHECKED - 1);
    end record;
    type case_array is array (natural range <>) of case_t;
    constant CASES : case_array := (
        (6,  200, (2, 6, 1, 3),   (0, 3, 17, 40)),
        (4,  200, (1, 4, 2, 3),   (0, 1, 16, 33)),
        (37, 200, (5, 37, 20, 1), (0, 100, 15, 4079)),
        (5,  24,  (1, 5, 2, 4),   (0, 2, 7, 64))
    );

    function level(c : integer; s : integer) return integer is
    begin
        return 1000 * (c + 1) + s;
    end function;

    function idle(c : integer) return integer is
    begin
        return -100 * (c + 1);
    end function;

    signal clk     : std_logic := '0';
    signal aresetn : std_logic := '0';

    signal awaddr  : std_logic_vector(13 downto 0) := (others => '0');
    signal awvalid : std_logic := '0';
    signal awready : std_logic;
    signal wdata   : std_logic_vector(31 downto 0) := (others => '0');
    signal wvalid  : std_logic := '0';
    signal wready  : std_logic;
    signal bvalid  : std_logic;
    signal araddr  : std_logic_vector(13 downto 0) := (others => '0');
    signal arvalid : std_logic := '0';
    signal arready : std_logic;
    signal rdata   : std_logic_vector(31 downto 0);
    signal rvalid  : std_logic;

    signal tdata   : std_logic_vector(63 downto 0) := (others => '0');
    signal tlast   : std_logic := '0';
    signal tvalid  : std_logic := '0';
    signal tready  : std_logic;

    type word_array is array (0 to 7) of std_logic_vector(255 downto 0);
    signal dac     : word_array;

    signal symbols   : int_array(0 to MAX_COUNT - 1) := (others => 0);
    signal n_symbols : integer := 0;
    signal stream_go : std_logic := '0';
begin

    clk <= not clk after T / 2;

    dut : entity work.symbol_player
        port map (
            aclk => clk, aresetn => aresetn,
            s_axi_awaddr => awaddr, s_axi_awvalid => awvalid, s_axi_awready => awready,
            s_axi_wdata => wdata, s_axi_wstrb => "1111", s_axi_wvalid => wvalid, s_axi_wready => wready,
            s_axi_bresp => open, s_axi_bvalid => bvalid, s_axi_bready => '1',
            s_axi_araddr => araddr, s_axi_arvalid => arvalid, s_axi_arready => arready,
            s_axi_rdata => rdata, s_axi_rresp => open, s_axi_rvalid => rvalid, s_axi_rready => '1',
            s_axis_tdata => tdata, s_axis_tlast => tlast, s_axis_tvalid => tvalid, s_axis_tready => tready,
            stream_aresetn => open,
            m00_axis_tdata => dac(0), m00_axis_tvalid => open, m00_axis_tready => '1',
            m01_axis_tdata => dac(1), m01_axis_tvalid => open, m01_axis_tready => '1',
            m02_axis_tdata => dac(2), m02_axis_tvalid => open, m02_axis_tready => '1',
            m03_axis_tdata => dac(3), m03_axis_tvalid => open, m03_axis_tready => '1',
            m04_axis_tdata => dac(4), m04_axis_tvalid => open, m04_axis_tready => '1',
            m05_axis_tdata => dac(5), m05_axis_tvalid => open, m05_axis_tready => '1',
            m06_axis_tdata => dac(6), m06_axis_tvalid => open, m06_axis_tready => '1',
            m07_axis_tdata => dac(7), m07_axis_tvalid => open, m07_axis_tready => '1'
        );

    -- Symbol stream, 8 symbols per word, valid about 3 clocks out of 4 but never 3 clocks in a row without (the
    -- player needs 4 symbols per clock at a period of 4 samples, the hardware FIFO has no gaps)
    stream : process
        variable seed1, seed2 : positive := 7;
        variable r            : real;
        variable w            : integer;
        variable gaps         : integer;
    begin
        wait until stream_go = '1';
        w    := 0;
        gaps := 0;
        while w < n_symbols / 8 loop
            uniform(seed1, seed2, r);
            if r < 0.75 or gaps = 2 then
                gaps := 0;
                for j in 0 to 7 loop
                    tdata(8 * j + 7 downto 8 * j) <= std_logic_vector(to_unsigned(symbols(8 * w + j), 8));
                end loop;
                if w = n_symbols / 8 - 1 then
                    tlast <= '1';
                else
                    tlast <= '0';
                end if;
                tvalid <= '1';
                wait until rising_edge(clk) and tready = '1';
                w := w + 1;
            else
                gaps   := gaps + 1;
                tvalid <= '0';
                wait until rising_edge(clk);
            end if;
        end loop;
        tvalid <= '0';
        tlast  <= '0';
        wait until stream_go = '0';
    end process;

    main : process
        type sample_array is array (0 to MAX_SAMPLE - 1) of integer;
        type capture_t is array (0 to N_CHECKED) of sample_array;
        variable captured : capture_t;
        variable seed1, seed2 : positive := 3;
        variable r        : real;
        variable value    : std_logic_vector(31 downto 0);
        variable n0, m    : integer;
        variable expected : integer;
        variable errors   : integer := 0;
        variable cycles   : integer;
        variable p, count : integer;

        procedure write_reg(addr : integer; data : integer) is
        begin
            awaddr  <= std_logic_vector(to_unsigned(addr, 14));
            wdata   <= std_logic_vector(to_signed(data, 32));
            awvalid <= '1';
            wvalid  <= '1';
            wait until rising_edge(clk) and awready = '1';
            awvalid <= '0';
            wvalid  <= '0';
            wait until rising_edge(clk) and bvalid = '1';
        end procedure;

        procedure read_reg(addr : integer; data : out std_logic_vector(31 downto 0)) is
        begin
            araddr  <= std_logic_vector(to_unsigned(addr, 14));
            arvalid <= '1';
            wait until rising_edge(clk) and arready = '1';
            arvalid <= '0';
            wait until rising_edge(clk) and rvalid = '1';
            data := rdata;
        end procedure;
    begin
        wait for 10 * T;
        wait until rising_edge(clk);
        aresetn <= '1';
        wait for 10 * T;

        read_reg(16#0000#, value);
        assert value = x"53594D50" report "wrong ID register" severity failure;

        for tc in CASES'range loop
            p     := CASES(tc).period;
            count := CASES(tc).count;
            write_reg(16#000C#, p);
            write_reg(16#0010#, 2 ** N_CHECKED - 1);
            for c in 0 to N_CHECKED loop
                if c < N_CHECKED then
                    write_reg(16#0100# + 16 * c, CASES(tc).widths(c));
                    write_reg(16#0104# + 16 * c, idle(c));
                    write_reg(16#0108# + 16 * c, CASES(tc).delays(c));
                end if;
                for s in 0 to 255 loop
                    write_reg(16#2000# + 16#400# * c + 4 * s, level(c, s));
                end loop;
            end loop;
            for i in 0 to MAX_COUNT - 1 loop
                uniform(seed1, seed2, r);
                symbols(i) <= integer(floor(r * 255.0));
            end loop;
            n_symbols <= count;
            wait for 300 * T;   -- delay lines full of idle levels

            stream_go <= '1';
            write_reg(16#0004#, 1);
            cycles := (count * p + 4096) / 16 + 200;
            for i in 0 to cycles - 1 loop
                wait until rising_edge(clk);
                for c in 0 to N_CHECKED loop
                    for l in 0 to 15 loop
                        captured(c)(16 * i + l) := to_integer(signed(dac(c)(16 * l + 15 downto 16 * l)));
                    end loop;
                end loop;
            end loop;

            read_reg(16#0008#, value);
            assert value(1) = '1' report "case " & integer'image(tc) & ": not done" severity failure;
            assert value(2) = '0' report "case " & integer'image(tc) & ": underflow" severity failure;
            read_reg(16#0014#, value);
            assert to_integer(unsigned(value)) = count
                report "case " & integer'image(tc) & ": " & integer'image(to_integer(unsigned(value))) &
                       " slots played" severity failure;
            write_reg(16#0004#, 0);
            stream_go <= '0';

            n0 := -1;
            for n in 0 to 16 * cycles - 1 loop
                if n0 < 0 and captured(0)(n) /= idle(0) then
                    n0 := n;
                end if;
            end loop;
            assert n0 >= 0 report "case " & integer'image(tc) & ": channel 0 never plays" severity failure;

            for c in 0 to N_CHECKED - 1 loop
                for n in 0 to 16 * cycles - 1 loop
                    m := n - n0 - CASES(tc).delays(c);
                    expected := idle(c);
                    if m >= 0 and m < count * p then
                        if m mod p < CASES(tc).widths(c) then
                            expected := level(c, symbols(m / p));
                        end if;
                    end if;
                    if captured(c)(n) /= expected then
                        if errors < 10 then
                            report "case " & integer'image(tc) & ", channel " & integer'image(c) & ", sample " &
                                   integer'image(n - n0) & ": " & integer'image(captured(c)(n)) & " instead of " &
                                   integer'image(expected) severity error;
                        end if;
                        errors := errors + 1;
                    end if;
                end loop;
            end loop;
            for n in 0 to 16 * cycles - 1 loop
                if captured(N_CHECKED)(n) /= 0 then
                    errors := errors + 1;
                end if;
            end loop;
            wait for 20 * T;
        end loop;

        assert errors = 0 report "tb_symbol_player: " & integer'image(errors) & " wrong samples" severity failure;
        report "tb_symbol_player: PASS";
        std.env.finish;
    end process;

end architecture;
