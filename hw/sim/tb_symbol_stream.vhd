-- The whole chain, from the reader to the samples of a DAC channel, with models of the memory, of the width converter and
-- of the FIFO between the two clocks (a FIFO 8 times smaller than the real one, to be more severe). At 1 GHz then at
-- 1.5 GHz, the player plays a loop of 5120 symbols of the memory, then symbols drawn from a key, from a second key, and
-- the loop again, each queued while the one before plays. Every slot played must hold the symbol expected from the
-- positions of the switches, and nothing else: no slot missing, repeated or late at a switch. The lowest level of the
-- FIFO once it has been full tells how much of its reserve the switches take.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.symbol_model.all;

entity tb_symbol_stream is
end entity;

architecture sim of tb_symbol_stream is
    constant T_DDR      : time := 3.0 ns;
    constant T_DAC      : time := 2.667 ns;
    constant FIFO_DEPTH : integer := 1024;      -- words of 8 symbols
    constant LOOP_SLOTS : integer := 5120;
    constant LOOP_FROM  : integer := 16#10000#;
    constant MAX_SLOTS  : integer := 131072;
    constant IDLE_LEVEL : integer := -1000;
    constant KEY_A      : block_t := x"2b7e151628aed2a6abf7158809cf4f3c";
    constant KEY_B      : block_t := x"000102030405060708090a0b0c0d0e0f";

    type int_list is array (natural range <>) of integer;
    constant PERIODS    : int_list(0 to 1) := (6, 4);   -- samples per slot, at 6 GS/s

    function loop_symbol(slot : integer) return integer is
    begin
        return (7 * (slot mod LOOP_SLOTS) + 3) mod 251;
    end function;

    signal clk_ddr   : std_logic := '0';
    signal clk_dac   : std_logic := '0';
    signal dac_on    : std_logic := '0';      -- the clock of the DACs waits for the table, to shorten the simulation
    signal aresetn   : std_logic := '0';

    -- Registers of the reader (r_) and of the player (p_)
    signal r_awaddr  : std_logic_vector(5 downto 0) := (others => '0');
    signal r_awvalid : std_logic := '0';
    signal r_awready : std_logic;
    signal r_wdata   : std_logic_vector(31 downto 0) := (others => '0');
    signal r_wvalid  : std_logic := '0';
    signal r_bvalid  : std_logic;
    signal r_araddr  : std_logic_vector(5 downto 0) := (others => '0');
    signal r_arvalid : std_logic := '0';
    signal r_arready : std_logic;
    signal r_rdata   : std_logic_vector(31 downto 0);
    signal r_rvalid  : std_logic;
    signal p_awaddr  : std_logic_vector(13 downto 0) := (others => '0');
    signal p_awvalid : std_logic := '0';
    signal p_awready : std_logic;
    signal p_wdata   : std_logic_vector(31 downto 0) := (others => '0');
    signal p_wvalid  : std_logic := '0';
    signal p_bvalid  : std_logic;
    signal p_araddr  : std_logic_vector(13 downto 0) := (others => '0');
    signal p_arvalid : std_logic := '0';
    signal p_arready : std_logic;
    signal p_rdata   : std_logic_vector(31 downto 0);
    signal p_rvalid  : std_logic;

    -- Memory
    signal araddr    : std_logic_vector(39 downto 0);
    signal arlen     : std_logic_vector(7 downto 0);
    signal arvalid   : std_logic;
    signal arready   : std_logic := '0';
    signal rdata     : std_logic_vector(511 downto 0) := (others => '0');
    signal rlast     : std_logic := '0';
    signal rvalid    : std_logic := '0';
    signal rready    : std_logic;

    -- Stream out of the reader, FIFO (its words written and read since the start), stream into the player
    type fifo_t is array (0 to FIFO_DEPTH - 1) of std_logic_vector(64 downto 0);
    signal w_tdata   : std_logic_vector(511 downto 0);
    signal w_tlast   : std_logic;
    signal w_tvalid  : std_logic;
    signal w_tready  : std_logic;
    signal w_resetn  : std_logic;
    signal fifo      : fifo_t := (others => (others => '0'));
    signal written   : integer := 0;
    signal taken     : integer := 0;
    signal beats     : integer range 0 to 8 := 0;
    signal held      : std_logic_vector(512 downto 0) := (others => '0');
    signal lowest    : integer := FIFO_DEPTH;
    signal was_full  : std_logic := '0';
    signal s_tdata   : std_logic_vector(63 downto 0);
    signal s_tlast   : std_logic;
    signal s_tvalid  : std_logic;
    signal s_tready  : std_logic;

    -- Samples of channel 0, and the slots decoded from them
    signal dac       : std_logic_vector(255 downto 0);
    signal period    : integer := 6;
    signal clear     : std_logic := '1';
    signal played    : int_list(0 to MAX_SLOTS - 1) := (others => 0);
    signal slots     : integer := 0;
begin

    clk_ddr <= not clk_ddr after T_DDR / 2;
    clk_dac <= dac_on and not clk_dac after T_DAC / 2;

    -- A slot that never comes fails the simulation instead of hanging it
    watchdog : process
    begin
        wait for 500 us;
        report "still waiting after 500 us" severity failure;
    end process;

    reader : entity work.symbol_reader
        port map (
            aclk => clk_ddr, aresetn => aresetn,
            s_axi_awaddr => r_awaddr, s_axi_awvalid => r_awvalid, s_axi_awready => r_awready,
            s_axi_wdata => r_wdata, s_axi_wstrb => "1111", s_axi_wvalid => r_wvalid, s_axi_wready => open,
            s_axi_bresp => open, s_axi_bvalid => r_bvalid, s_axi_bready => '1',
            s_axi_araddr => r_araddr, s_axi_arvalid => r_arvalid, s_axi_arready => r_arready,
            s_axi_rdata => r_rdata, s_axi_rresp => open, s_axi_rvalid => r_rvalid, s_axi_rready => '1',
            m_axi_araddr => araddr, m_axi_arlen => arlen, m_axi_arsize => open, m_axi_arburst => open,
            m_axi_arcache => open, m_axi_arprot => open, m_axi_arvalid => arvalid, m_axi_arready => arready,
            m_axi_rdata => rdata, m_axi_rresp => "00", m_axi_rlast => rlast, m_axi_rvalid => rvalid,
            m_axi_rready => rready,
            m_axis_tdata => w_tdata, m_axis_tlast => w_tlast, m_axis_tvalid => w_tvalid, m_axis_tready => w_tready,
            stream_aresetn => w_resetn
        );

    player : entity work.symbol_player
        port map (
            aclk => clk_dac, aresetn => aresetn,
            s_axi_awaddr => p_awaddr, s_axi_awvalid => p_awvalid, s_axi_awready => p_awready,
            s_axi_wdata => p_wdata, s_axi_wstrb => "1111", s_axi_wvalid => p_wvalid, s_axi_wready => open,
            s_axi_bresp => open, s_axi_bvalid => p_bvalid, s_axi_bready => '1',
            s_axi_araddr => p_araddr, s_axi_arvalid => p_arvalid, s_axi_arready => p_arready,
            s_axi_rdata => p_rdata, s_axi_rresp => open, s_axi_rvalid => p_rvalid, s_axi_rready => '1',
            s_axis_tdata => s_tdata, s_axis_tlast => s_tlast, s_axis_tvalid => s_tvalid, s_axis_tready => s_tready,
            stream_aresetn => open,
            m00_axis_tdata => dac, m00_axis_tvalid => open, m00_axis_tready => '1',
            m01_axis_tdata => open, m01_axis_tvalid => open, m01_axis_tready => '1',
            m02_axis_tdata => open, m02_axis_tvalid => open, m02_axis_tready => '1',
            m03_axis_tdata => open, m03_axis_tvalid => open, m03_axis_tready => '1',
            m04_axis_tdata => open, m04_axis_tvalid => open, m04_axis_tready => '1',
            m05_axis_tdata => open, m05_axis_tvalid => open, m05_axis_tready => '1',
            m06_axis_tdata => open, m06_axis_tvalid => open, m06_axis_tready => '1',
            m07_axis_tdata => open, m07_axis_tvalid => open, m07_axis_tready => '1'
        );

    -- Memory: up to 8 bursts in order, the first word of each 40 clocks after it is asked for
    memory : process (clk_ddr)
        type queue is array (0 to 7) of integer;
        variable q_addr, q_len, q_time : queue := (others => 0);
        variable head, tail, beat, now_clocks : integer := 0;
        variable a : integer;
    begin
        if rising_edge(clk_ddr) then
            now_clocks := now_clocks + 1;
            if arvalid = '1' and arready = '1' then
                q_addr(tail) := to_integer(unsigned(araddr(30 downto 0)));
                q_len(tail)  := to_integer(unsigned(arlen)) + 1;
                q_time(tail) := now_clocks + 40;
                tail := (tail + 1) mod 8;
            end if;
            if rvalid = '1' and rready = '1' then
                beat := beat + 1;
                if beat = q_len(head) then
                    beat := 0;
                    head := (head + 1) mod 8;
                end if;
            end if;
            if (tail + 1) mod 8 /= head then
                arready <= '1';
            else
                arready <= '0';
            end if;
            if head /= tail and now_clocks >= q_time(head) then
                a := q_addr(head) + 64 * beat - LOOP_FROM;
                for i in 0 to 63 loop
                    rdata(8 * i + 7 downto 8 * i) <= std_logic_vector(to_unsigned(loop_symbol(a + i), 8));
                end loop;
                rvalid <= '1';
                if beat = q_len(head) - 1 then
                    rlast <= '1';
                else
                    rlast <= '0';
                end if;
            else
                rvalid <= '0';
            end if;
        end if;
    end process;

    -- Width converter: a word of 64 symbols in 8 clocks, then a clock to take the next one; write side of the FIFO
    w_tready <= '1' when beats = 0 and w_resetn = '1' else '0';

    write_side : process (clk_ddr)
    begin
        if rising_edge(clk_ddr) then
            if w_resetn = '0' then
                beats    <= 0;
                written  <= 0;
                lowest   <= FIFO_DEPTH;
                was_full <= '0';
            else
                if beats = 0 then
                    if w_tvalid = '1' then
                        held  <= w_tlast & w_tdata;
                        beats <= 8;
                    end if;
                elsif written - taken < FIFO_DEPTH then
                    fifo(written mod FIFO_DEPTH)(63 downto 0) <= held(63 downto 0);
                    fifo(written mod FIFO_DEPTH)(64) <= '0';
                    if beats = 1 then
                        fifo(written mod FIFO_DEPTH)(64) <= held(512);
                    end if;
                    held(511 downto 0) <= x"0000000000000000" & held(511 downto 64);
                    written <= written + 1;
                    beats   <= beats - 1;
                end if;
                if written - taken = FIFO_DEPTH then
                    was_full <= '1';
                end if;
                if was_full = '1' and written - taken < lowest then
                    lowest <= written - taken;
                end if;
            end if;
        end if;
    end process;

    s_tdata  <= fifo(taken mod FIFO_DEPTH)(63 downto 0);
    s_tlast  <= fifo(taken mod FIFO_DEPTH)(64);
    s_tvalid <= '1' when written > taken else '0';

    read_side : process (clk_dac, w_resetn)
    begin
        if w_resetn = '0' then
            taken <= 0;
        elsif rising_edge(clk_dac) then
            if s_tvalid = '1' and s_tready = '1' then
                taken <= taken + 1;
            end if;
        end if;
    end process;

    -- Slots of channel 0, whose level is held over the whole slot: their symbols, from the first sample that is not idle
    decode : process (clk_dac)
        variable position : integer := 0;   -- of the next sample in its slot
        variable started  : boolean := false;
        variable count    : integer := 0;
        variable level    : integer;
        variable held_level : integer := 0;
    begin
        if rising_edge(clk_dac) then
            if clear = '1' then
                position := 0;
                count    := 0;
                started  := false;
            else
                for l in 0 to 15 loop
                    level := to_integer(signed(dac(16 * l + 15 downto 16 * l)));
                    if level /= IDLE_LEVEL then
                        started := true;
                    end if;
                    if started and count < MAX_SLOTS then
                        if position = 0 then
                            held_level := level;
                        end if;
                        assert level = held_level report "level not held over a slot" severity failure;
                        position := position + 1;
                        if position = period then
                            position := 0;
                            if level = IDLE_LEVEL then
                                played(count) <= -1;
                            else
                                played(count) <= level / 100;
                            end if;
                            count := count + 1;
                        end if;
                    end if;
                end loop;
            end if;
            slots <= count;
        end if;
    end process;

    main : process
        variable value   : std_logic_vector(31 downto 0);
        variable s1, s2, s3 : integer;
        variable numbers : number_array;

        procedure write_reader(addr : integer; data : std_logic_vector(31 downto 0)) is
        begin
            r_awaddr  <= std_logic_vector(to_unsigned(addr, 6));
            r_wdata   <= data;
            r_awvalid <= '1';
            r_wvalid  <= '1';
            wait until rising_edge(clk_ddr) and r_awready = '1';
            r_awvalid <= '0';
            r_wvalid  <= '0';
            wait until rising_edge(clk_ddr) and r_bvalid = '1';
        end procedure;

        procedure read_reader(addr : integer; data : out std_logic_vector(31 downto 0)) is
        begin
            r_araddr  <= std_logic_vector(to_unsigned(addr, 6));
            r_arvalid <= '1';
            wait until rising_edge(clk_ddr) and r_arready = '1';
            r_arvalid <= '0';
            wait until rising_edge(clk_ddr) and r_rvalid = '1';
            data := r_rdata;
        end procedure;

        procedure write_player(addr : integer; data : integer) is
        begin
            p_awaddr  <= std_logic_vector(to_unsigned(addr, 14));
            p_wdata   <= std_logic_vector(to_signed(data, 32));
            p_awvalid <= '1';
            p_wvalid  <= '1';
            wait until rising_edge(clk_dac) and p_awready = '1';
            p_awvalid <= '0';
            p_wvalid  <= '0';
            wait until rising_edge(clk_dac) and p_bvalid = '1';
        end procedure;

        procedure read_player(addr : integer; data : out std_logic_vector(31 downto 0)) is
        begin
            p_araddr  <= std_logic_vector(to_unsigned(addr, 14));
            p_arvalid <= '1';
            wait until rising_edge(clk_dac) and p_arready = '1';
            p_arvalid <= '0';
            wait until rising_edge(clk_dac) and p_rvalid = '1';
            data := p_rdata;
        end procedure;

        procedure queue_loop is
        begin
            write_reader(16#0C#, std_logic_vector(to_unsigned(LOOP_FROM, 32)));
            write_reader(16#10#, std_logic_vector(to_unsigned(LOOP_SLOTS, 32)));
            write_reader(16#14#, x"00000001");
            write_reader(16#18#, x"00000001");
        end procedure;

        procedure queue_key(key : block_t) is
        begin
            for i in 0 to 3 loop
                write_reader(16#24# + 4 * i, key(127 - 32 * i downto 96 - 32 * i));
            end loop;
            write_reader(16#10#, std_logic_vector(to_unsigned(LOOP_SLOTS, 32)));
            write_reader(16#14#, x"00000003");
            write_reader(16#18#, x"00000001");
        end procedure;

        procedure wait_for_switch(slot : out integer) is
        begin
            loop
                read_reader(16#08#, value);
                exit when value(3) = '0';
            end loop;
            read_reader(16#1C#, value);
            slot := to_integer(unsigned(value));
        end procedure;

        procedure check_slot(k : integer; expected : integer; name : string) is
        begin
            assert played(k) = expected
                report name & ": slot " & integer'image(k) & " holds " & integer'image(played(k)) & " instead of " &
                       integer'image(expected) severity failure;
        end procedure;
    begin
        wait for 10 * T_DDR;
        aresetn <= '1';
        wait for 50 * T_DDR;
        wait until rising_edge(clk_ddr);
        write_reader(16#34#, x"00000000");
        for a in 0 to 16383 loop
            for i in 0 to 3 loop
                value(8 * i + 7 downto 8 * i) := std_logic_vector(to_unsigned(scrambled_symbol(4 * a + i), 8));
            end loop;
            write_reader(16#38#, value);
        end loop;

        dac_on <= '1';
        wait for 20 * T_DAC;
        write_player(16#0104#, IDLE_LEVEL);
        write_player(16#0010#, 1);
        for s in 0 to 255 loop
            write_player(16#2000# + 4 * s, 100 * s + 1);
        end loop;

        for i in PERIODS'range loop
            period <= PERIODS(i);
            write_player(16#000C#, PERIODS(i));
            write_player(16#0100#, PERIODS(i));
            wait for 300 * T_DAC;   -- delay lines full of idle levels
            clear <= '0';

            -- As the driver does: the reader fills the FIFO, then the player starts
            queue_loop;
            write_reader(16#04#, x"00000001");
            wait until was_full = '1';
            wait until rising_edge(clk_dac);
            write_player(16#0004#, 1);

            wait until slots >= 2000;
            queue_key(KEY_A);
            wait_for_switch(s1);
            wait until slots >= s1 + 12000;
            queue_key(KEY_B);
            wait_for_switch(s2);
            wait until slots >= s2 + 12000;
            queue_loop;
            wait_for_switch(s3);
            wait until slots >= s3 + 12000;

            read_player(16#0008#, value);
            assert value(2 downto 0) = "001" report "not playing, or underflow" severity failure;
            clear <= '1';
            wait until rising_edge(clk_dac);
            write_player(16#0004#, 0);
            write_reader(16#04#, x"00000000");
            report "period of " & integer'image(PERIODS(i)) & " samples: key A from slot " & integer'image(s1) &
                   ", key B from slot " & integer'image(s2) & ", loop again from slot " & integer'image(s3) &
                   "; the FIFO lost at most " & integer'image(8 * (FIFO_DEPTH - lowest)) & " symbols of its reserve";

            assert s1 mod LOOP_SLOTS = 0 and s2 mod LOOP_SLOTS = 0 and s3 mod LOOP_SLOTS = 0 and s1 > 0 and s2 > s1 and
                   s3 > s2 report "switch within a loop or a block" severity failure;
            for k in 0 to s1 - 1 loop
                check_slot(k, loop_symbol(k), "loop");
            end loop;
            for k in s1 to s2 - 1 loop
                if (k - s1) mod 8 = 0 then
                    numbers := numbers_of_key(KEY_A, (k - s1) / 8);
                end if;
                check_slot(k, scrambled_symbol(numbers((k - s1) mod 8)), "key A");
            end loop;
            for k in s2 to s3 - 1 loop
                if (k - s2) mod 8 = 0 then
                    numbers := numbers_of_key(KEY_B, (k - s2) / 8);
                end if;
                check_slot(k, scrambled_symbol(numbers((k - s2) mod 8)), "key B");
            end loop;
            for k in s3 to s3 + 11999 loop
                check_slot(k, loop_symbol(k - s3), "loop again");
            end loop;
            wait for 2000 * T_DDR;
        end loop;

        report "tb_symbol_stream: PASS";
        std.env.finish;
    end process;

end architecture;
