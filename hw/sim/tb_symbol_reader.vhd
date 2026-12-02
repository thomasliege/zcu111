-- Streams regions out of a memory model whose words hold their own address, with random delays on both sides: one
-- region once; a region in a loop, then a switch to a region played once; a loop stopped in the middle. Checks the
-- order of the words, the switch at the end of an iteration and its position, TLAST, the status, the DDR4 window
-- and the 4 KB rule of the bursts, and the reset of the stream after a stop.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

entity tb_symbol_reader is
end entity;

architecture sim of tb_symbol_reader is
    constant T         : time := 3.0 ns;
    constant MAX_WORDS : integer := 2048;

    type int_array is array (0 to MAX_WORDS - 1) of integer;

    signal clk       : std_logic := '0';
    signal aresetn   : std_logic := '0';

    signal awaddr    : std_logic_vector(5 downto 0) := (others => '0');
    signal awvalid   : std_logic := '0';
    signal awready   : std_logic;
    signal wdata     : std_logic_vector(31 downto 0) := (others => '0');
    signal wvalid    : std_logic := '0';
    signal wready    : std_logic;
    signal bvalid    : std_logic;
    signal araddr_l  : std_logic_vector(5 downto 0) := (others => '0');
    signal arvalid_l : std_logic := '0';
    signal arready_l : std_logic;
    signal rdata_l   : std_logic_vector(31 downto 0);
    signal rvalid_l  : std_logic;

    signal araddr    : std_logic_vector(39 downto 0);
    signal arlen     : std_logic_vector(7 downto 0);
    signal arvalid   : std_logic;
    signal arready   : std_logic := '0';
    signal rdata     : std_logic_vector(511 downto 0) := (others => '0');
    signal rlast     : std_logic := '0';
    signal rvalid    : std_logic := '0';
    signal rready    : std_logic;

    signal tdata     : std_logic_vector(511 downto 0);
    signal tlast     : std_logic;
    signal tvalid    : std_logic;
    signal tready    : std_logic := '0';
    signal sresetn   : std_logic;

    -- Words received: the address each holds, and TLAST
    signal clear     : std_logic := '1';
    signal received  : integer := 0;
    signal addresses : int_array := (others => 0);
    signal lasts     : std_logic_vector(0 to MAX_WORDS - 1) := (others => '0');
begin

    clk <= not clk after T / 2;

    dut : entity work.symbol_reader
        port map (
            aclk => clk, aresetn => aresetn,
            s_axi_awaddr => awaddr, s_axi_awvalid => awvalid, s_axi_awready => awready,
            s_axi_wdata => wdata, s_axi_wstrb => "1111", s_axi_wvalid => wvalid, s_axi_wready => wready,
            s_axi_bresp => open, s_axi_bvalid => bvalid, s_axi_bready => '1',
            s_axi_araddr => araddr_l, s_axi_arvalid => arvalid_l, s_axi_arready => arready_l,
            s_axi_rdata => rdata_l, s_axi_rresp => open, s_axi_rvalid => rvalid_l, s_axi_rready => '1',
            m_axi_araddr => araddr, m_axi_arlen => arlen, m_axi_arsize => open, m_axi_arburst => open,
            m_axi_arcache => open, m_axi_arprot => open, m_axi_arvalid => arvalid, m_axi_arready => arready,
            m_axi_rdata => rdata, m_axi_rresp => "00", m_axi_rlast => rlast, m_axi_rvalid => rvalid,
            m_axi_rready => rready,
            m_axis_tdata => tdata, m_axis_tlast => tlast, m_axis_tvalid => tvalid, m_axis_tready => tready,
            stream_aresetn => sresetn
        );

    -- Memory: accepts up to 15 bursts, returns them in order; each 64-bit lane of a word holds its byte address
    memory : process (clk)
        type addr_queue is array (0 to 15) of unsigned(31 downto 0);
        type len_queue is array (0 to 15) of integer;
        variable q_addr       : addr_queue;
        variable q_len        : len_queue;
        variable head, tail   : integer := 0;
        variable beat         : integer := 0;
        variable seed1, seed2 : positive := 11;
        variable r            : real;
        variable a            : unsigned(31 downto 0);
    begin
        if rising_edge(clk) then
            if arvalid = '1' and arready = '1' then
                assert araddr(39 downto 32) = x"05" report "burst outside the DDR4 window" severity failure;
                a := unsigned(araddr(31 downto 0));
                assert to_integer(a(11 downto 0)) + 64 * (to_integer(unsigned(arlen)) + 1) <= 4096
                    report "burst across a 4 KB boundary" severity failure;
                q_addr(tail) := a;
                q_len(tail)  := to_integer(unsigned(arlen)) + 1;
                tail := (tail + 1) mod 16;
            end if;
            if rvalid = '1' and rready = '1' then
                beat := beat + 1;
                if beat = q_len(head) then
                    beat := 0;
                    head := (head + 1) mod 16;
                end if;
            end if;

            uniform(seed1, seed2, r);
            if r < 0.7 and (tail + 1) mod 16 /= head then
                arready <= '1';
            else
                arready <= '0';
            end if;

            uniform(seed1, seed2, r);
            if head /= tail and (rvalid = '0' or rready = '1') and r < 0.8 then
                a := q_addr(head) + to_unsigned(64 * beat, 32);
                for i in 0 to 7 loop
                    rdata(64 * i + 63 downto 64 * i) <= std_logic_vector(resize(a + 8 * i, 64));
                end loop;
                if beat = q_len(head) - 1 then
                    rlast <= '1';
                else
                    rlast <= '0';
                end if;
                rvalid <= '1';
            elsif rvalid = '1' and rready = '1' then
                rvalid <= '0';
            end if;
        end if;
    end process;

    -- Stream sink, ready about 2 clocks out of 3, recording each word
    sink : process (clk)
        variable seed1, seed2 : positive := 5;
        variable r            : real;
        variable a            : unsigned(31 downto 0);
    begin
        if rising_edge(clk) then
            uniform(seed1, seed2, r);
            if r < 0.66 then
                tready <= '1';
            else
                tready <= '0';
            end if;

            if clear = '1' then
                received <= 0;
            elsif tvalid = '1' and tready = '1' then
                a := unsigned(tdata(31 downto 0));
                for i in 1 to 7 loop
                    assert unsigned(tdata(64 * i + 31 downto 64 * i)) = a + 8 * i
                        report "word with inconsistent lanes" severity failure;
                end loop;
                addresses(received) <= to_integer(a);
                lasts(received)     <= tlast;
                received            <= received + 1;
            end if;
        end if;
    end process;

    main : process
        variable value : std_logic_vector(31 downto 0);
        variable s     : integer;
        variable n     : integer;

        procedure write_reg(addr : integer; data : integer) is
        begin
            awaddr  <= std_logic_vector(to_unsigned(addr, 6));
            wdata   <= std_logic_vector(to_unsigned(data, 32));
            awvalid <= '1';
            wvalid  <= '1';
            wait until rising_edge(clk) and awready = '1';
            awvalid <= '0';
            wvalid  <= '0';
            wait until rising_edge(clk) and bvalid = '1';
        end procedure;

        procedure read_reg(addr : integer; data : out std_logic_vector(31 downto 0)) is
        begin
            araddr_l  <= std_logic_vector(to_unsigned(addr, 6));
            arvalid_l <= '1';
            wait until rising_edge(clk) and arready_l = '1';
            arvalid_l <= '0';
            wait until rising_edge(clk) and rvalid_l = '1';
            data := rdata_l;
        end procedure;

        procedure queue(address : integer; words : integer; repeat : integer) is
        begin
            write_reg(16#0C#, address);
            write_reg(16#10#, 64 * words);
            write_reg(16#14#, repeat);
            write_reg(16#18#, 1);
        end procedure;

        procedure wait_for_last is
        begin
            loop
                wait until rising_edge(clk);
                exit when received > 0 and lasts(received - 1) = '1';
            end loop;
        end procedure;

        procedure stop_reader is
        begin
            write_reg(16#04#, 0);
            wait for 1000 * T;
            read_reg(16#08#, value);
            assert value(0) = '0' report "still busy after a stop" severity failure;
            assert sresetn = '0' report "stream not in reset after a stop" severity failure;
        end procedure;
    begin
        wait for 10 * T;
        wait until rising_edge(clk);
        aresetn <= '1';
        wait for 50 * T;

        read_reg(16#00#, value);
        assert value = x"53594D52" report "wrong ID register" severity failure;
        assert sresetn = '0' report "stream not in reset before a run" severity failure;

        -- 1. Once: 150 words (two full bursts and one of 22)
        clear <= '0';
        queue(16#3000#, 150, 0);
        write_reg(16#04#, 1);
        wait_for_last;
        wait for 200 * T;
        assert received = 150 report "test 1: " & integer'image(received) & " words" severity failure;
        for k in 0 to 149 loop
            assert addresses(k) = 16#3000# + 64 * k report "test 1: wrong word " & integer'image(k) severity failure;
            assert (lasts(k) = '1') = (k = 149) report "test 1: wrong TLAST" severity failure;
        end loop;
        read_reg(16#08#, value);
        assert value(3 downto 1) = "001" report "test 1: status not done" severity failure;
        stop_reader;

        -- 2. A loop of 70 words, then a switch to 30 words played once, at the end of an iteration
        clear <= '1';
        wait until rising_edge(clk);
        clear <= '0';
        queue(16#10000#, 70, 1);
        write_reg(16#04#, 1);
        wait until received >= 100;
        queue(16#40000#, 30, 0);
        wait_for_last;
        wait for 200 * T;
        read_reg(16#1C#, value);
        s := to_integer(unsigned(value)) / 64;
        read_reg(16#20#, value);
        assert value = x"00000000" report "test 2: switch position too large" severity failure;
        assert s >= 100 and s mod 70 = 0 report "test 2: switch at word " & integer'image(s) severity failure;
        assert received = s + 30 report "test 2: " & integer'image(received) & " words" severity failure;
        for k in 0 to s + 29 loop
            if k < s then
                assert addresses(k) = 16#10000# + 64 * (k mod 70)
                    report "test 2: wrong word " & integer'image(k) severity failure;
            else
                assert addresses(k) = 16#40000# + 64 * (k - s)
                    report "test 2: wrong word " & integer'image(k) severity failure;
            end if;
            assert (lasts(k) = '1') = (k = s + 29) report "test 2: wrong TLAST" severity failure;
        end loop;
        read_reg(16#08#, value);
        assert value(3 downto 1) = "001" report "test 2: status not done or still pending" severity failure;
        stop_reader;

        -- 3. A loop of 70 words stopped in the middle
        clear <= '1';
        wait until rising_edge(clk);
        clear <= '0';
        queue(16#20000#, 70, 1);
        write_reg(16#04#, 1);
        wait until received >= 210;
        stop_reader;
        n := received;
        for k in 0 to n - 1 loop
            assert addresses(k) = 16#20000# + 64 * (k mod 70)
                report "test 3: wrong word " & integer'image(k) severity failure;
            assert lasts(k) = '0' report "test 3: TLAST in a loop" severity failure;
        end loop;

        report "tb_symbol_reader: PASS";
        std.env.finish;
    end process;

end architecture;
