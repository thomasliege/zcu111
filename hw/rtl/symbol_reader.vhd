-- Symbol reader, in the clock domain of the PL DDR4: streams regions of LENGTH bytes (a multiple of 64), each once or
-- in a loop. A region is read from the DDR4 (from ADDRESS, a multiple of 4096 bytes) or drawn from KEY by the symbol
-- generator; in a loop, a drawn region goes on with new symbols, and LENGTH only sets where another region can follow.
-- A run starts with the queued region; a region queued while it plays follows it without a gap, at the end of its
-- current iteration if it loops. TLAST marks the last word of a region played once that nothing follows.
--
-- Bursts of 64 words of 64 bytes, at most MAX_BURSTS in flight, asked of the DDR4 or of the generator, which answers
-- in the same way. Before a drawn region, and after it, the reader waits for the last burst of the region before
-- (handover): the FIFO of the stream plays on meanwhile. Between runs it holds the stream (register slice, width
-- converter, FIFO) in reset. Register map in README.md.
-- The DDR4 sits at DDR_WINDOW * 4 GB in the address map, as for the PS; ADDRESS is an offset in it.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity symbol_reader is
    generic (
        DDR_WINDOW : integer := 5   -- bits 39 to 32 of the address of the DDR4 (0x5_0000_0000)
    );
    port (
        aclk           : in  std_logic;
        aresetn        : in  std_logic;

        s_axi_awaddr   : in  std_logic_vector(5 downto 0);
        s_axi_awvalid  : in  std_logic;
        s_axi_awready  : out std_logic;
        s_axi_wdata    : in  std_logic_vector(31 downto 0);
        s_axi_wstrb    : in  std_logic_vector(3 downto 0);
        s_axi_wvalid   : in  std_logic;
        s_axi_wready   : out std_logic;
        s_axi_bresp    : out std_logic_vector(1 downto 0);
        s_axi_bvalid   : out std_logic;
        s_axi_bready   : in  std_logic;
        s_axi_araddr   : in  std_logic_vector(5 downto 0);
        s_axi_arvalid  : in  std_logic;
        s_axi_arready  : out std_logic;
        s_axi_rdata    : out std_logic_vector(31 downto 0);
        s_axi_rresp    : out std_logic_vector(1 downto 0);
        s_axi_rvalid   : out std_logic;
        s_axi_rready   : in  std_logic;

        m_axi_araddr   : out std_logic_vector(39 downto 0);
        m_axi_arlen    : out std_logic_vector(7 downto 0);
        m_axi_arsize   : out std_logic_vector(2 downto 0);
        m_axi_arburst  : out std_logic_vector(1 downto 0);
        m_axi_arcache  : out std_logic_vector(3 downto 0);
        m_axi_arprot   : out std_logic_vector(2 downto 0);
        m_axi_arvalid  : out std_logic;
        m_axi_arready  : in  std_logic;
        m_axi_rdata    : in  std_logic_vector(511 downto 0);
        m_axi_rresp    : in  std_logic_vector(1 downto 0);
        m_axi_rlast    : in  std_logic;
        m_axi_rvalid   : in  std_logic;
        m_axi_rready   : out std_logic;

        m_axis_tdata   : out std_logic_vector(511 downto 0);
        m_axis_tlast   : out std_logic;
        m_axis_tvalid  : out std_logic;
        m_axis_tready  : in  std_logic;

        stream_aresetn : out std_logic
    );
end entity;

architecture rtl of symbol_reader is
    attribute X_INTERFACE_INFO : string;
    attribute X_INTERFACE_PARAMETER : string;
    attribute X_INTERFACE_INFO of aclk : signal is "xilinx.com:signal:clock:1.0 aclk CLK";
    attribute X_INTERFACE_PARAMETER of aclk : signal is
        "ASSOCIATED_BUSIF s_axi:m_axi:m_axis, ASSOCIATED_RESET aresetn:stream_aresetn";
    attribute X_INTERFACE_INFO of aresetn : signal is "xilinx.com:signal:reset:1.0 aresetn RST";
    attribute X_INTERFACE_PARAMETER of aresetn : signal is "POLARITY ACTIVE_LOW";
    attribute X_INTERFACE_INFO of stream_aresetn : signal is "xilinx.com:signal:reset:1.0 stream_aresetn RST";
    attribute X_INTERFACE_PARAMETER of stream_aresetn : signal is "POLARITY ACTIVE_LOW";

    constant ID         : std_logic_vector(31 downto 0) := x"53594D52";  -- "SYMR"
    constant VERSION    : std_logic_vector(31 downto 0) := x"00000002";  -- the first one, without generator, reads 0
    constant MAX_BURSTS : integer := 4;
    constant BURST      : integer := 64;   -- words of 64 bytes: 4096 bytes, never across a 4 KB boundary
    constant SETTLE     : integer := 31;   -- clocks the stream stays in reset between two runs

    type state_t is (IDLE, RUNNING, DRAINING);
    type flag_array is array (0 to 7) of std_logic;

    signal rst          : std_logic;
    signal wr_en        : std_logic;
    signal wr_addr      : std_logic_vector(5 downto 0);
    signal wr_data      : std_logic_vector(31 downto 0);
    signal rd_addr      : std_logic_vector(5 downto 0);
    signal rd_data      : std_logic_vector(31 downto 0);

    -- Registers
    signal run          : std_logic := '0';
    signal address      : unsigned(31 downto 0) := (others => '0');
    signal length       : unsigned(31 downto 0) := (others => '0');
    signal repeat       : std_logic := '0';
    signal drawn        : std_logic := '0';
    signal key          : std_logic_vector(127 downto 0) := (others => '0');
    signal queue        : std_logic := '0';
    signal table_next   : unsigned(13 downto 0) := (others => '0');
    signal table_we     : std_logic := '0';
    signal table_addr   : unsigned(13 downto 0) := (others => '0');
    signal table_data   : std_logic_vector(31 downto 0) := (others => '0');

    -- Queued region and region being played, in words of 64 bytes
    signal pending      : std_logic := '0';
    signal pend_address : unsigned(31 downto 0) := (others => '0');
    signal pend_words   : unsigned(25 downto 0) := (others => '0');
    signal pend_repeat  : std_logic := '0';
    signal pend_drawn   : std_logic := '0';
    signal pend_key     : std_logic_vector(127 downto 0) := (others => '0');
    signal cur_address  : unsigned(31 downto 0) := (others => '0');
    signal cur_words    : unsigned(25 downto 0) := (others => '0');
    signal cur_repeat   : std_logic := '0';
    signal cur_drawn    : std_logic := '0';
    signal cur_key      : std_logic_vector(127 downto 0) := (others => '0');
    signal pointer      : unsigned(31 downto 0) := (others => '0');
    signal remaining    : unsigned(25 downto 0) := (others => '0');
    signal issuing      : std_logic := '0';
    signal issued       : unsigned(47 downto 0) := (others => '0');
    signal switch_word  : unsigned(47 downto 0) := (others => '0');

    signal state        : state_t := IDLE;
    signal settle_cnt   : integer range 0 to SETTLE := 0;
    signal outstanding  : integer range 0 to MAX_BURSTS := 0;
    signal arvalid      : std_logic := '0';
    signal arlen        : unsigned(7 downto 0) := (others => '0');
    signal araddr       : unsigned(31 downto 0) := (others => '0');
    signal final_flags  : flag_array := (others => '0');   -- per burst in flight: last burst of the stream
    signal flag_wr      : unsigned(2 downto 0) := (others => '0');
    signal flag_rd      : unsigned(2 downto 0) := (others => '0');
    signal done         : std_logic := '0';
    signal failed       : std_logic := '0';
    signal streaming    : std_logic;

    -- Source of the words, the DDR4 or the generator: it only changes while no burst is in flight
    signal handover     : std_logic := '0';   -- the region being played waits for the one before to be out
    signal from_key     : std_logic := '0';   -- the source is the generator
    signal start        : std_logic := '0';
    signal ar_ready     : std_logic;
    signal gen_arvalid  : std_logic;
    signal gen_arready  : std_logic;
    signal gen_rdata    : std_logic_vector(511 downto 0);
    signal gen_rlast    : std_logic;
    signal gen_rvalid   : std_logic;
    signal gen_rready   : std_logic;
    signal r_valid      : std_logic;
    signal r_last       : std_logic;
    signal r_ready      : std_logic;
    signal r_hs         : std_logic;

    attribute max_fanout : integer;
    attribute max_fanout of from_key : signal is 128;
begin

    rst       <= not aresetn;
    streaming <= '1' when state = RUNNING else '0';

    m_axi_araddr   <= std_logic_vector(to_unsigned(DDR_WINDOW, 8)) & std_logic_vector(araddr);
    m_axi_arlen    <= std_logic_vector(arlen);
    m_axi_arsize   <= "110";
    m_axi_arburst  <= "01";
    m_axi_arcache  <= "0011";
    m_axi_arprot   <= "000";

    -- Bursts asked of the source, and its answer passed on to the stream, or dropped once the run is stopped
    m_axi_arvalid  <= arvalid and not from_key;
    gen_arvalid    <= arvalid and from_key;
    ar_ready       <= gen_arready when from_key = '1' else m_axi_arready;
    r_valid        <= gen_rvalid when from_key = '1' else m_axi_rvalid;
    r_last         <= gen_rlast when from_key = '1' else m_axi_rlast;
    r_ready        <= m_axis_tready or not streaming;
    r_hs           <= r_valid and r_ready;
    m_axi_rready   <= r_ready and not from_key;
    gen_rready     <= r_ready and from_key;

    m_axis_tdata   <= gen_rdata when from_key = '1' else m_axi_rdata;
    m_axis_tvalid  <= r_valid and streaming;
    m_axis_tlast   <= r_last and final_flags(to_integer(flag_rd));
    stream_aresetn <= streaming;

    generator : entity work.symbol_generator
        port map (
            clk         => aclk,
            rst         => rst,
            table_we    => table_we,
            table_addr  => table_addr,
            table_data  => table_data,
            start       => start,
            key         => cur_key,
            burst_valid => gen_arvalid,
            burst_ready => gen_arready,
            burst_len   => arlen,
            m_tdata     => gen_rdata,
            m_tlast     => gen_rlast,
            m_tvalid    => gen_rvalid,
            m_tready    => gen_rready
        );

    bus_slave : entity work.axil_slave
        generic map (ADDR_WIDTH => 6)
        port map (
            clk           => aclk,
            rst           => rst,
            s_axi_awaddr  => s_axi_awaddr,
            s_axi_awvalid => s_axi_awvalid,
            s_axi_awready => s_axi_awready,
            s_axi_wdata   => s_axi_wdata,
            s_axi_wvalid  => s_axi_wvalid,
            s_axi_wready  => s_axi_wready,
            s_axi_bresp   => s_axi_bresp,
            s_axi_bvalid  => s_axi_bvalid,
            s_axi_bready  => s_axi_bready,
            s_axi_araddr  => s_axi_araddr,
            s_axi_arvalid => s_axi_arvalid,
            s_axi_arready => s_axi_arready,
            s_axi_rdata   => s_axi_rdata,
            s_axi_rresp   => s_axi_rresp,
            s_axi_rvalid  => s_axi_rvalid,
            s_axi_rready  => s_axi_rready,
            wr_en         => wr_en,
            wr_addr       => wr_addr,
            wr_data       => wr_data,
            rd_addr       => rd_addr,
            rd_data       => rd_data
        );

    process (aclk)
    begin
        if rising_edge(aclk) then
            queue    <= '0';
            table_we <= '0';
            if rst = '1' then
                run <= '0';
            elsif wr_en = '1' then
                case wr_addr(5 downto 2) is
                    when "0001" => run     <= wr_data(0);
                    when "0011" => address <= unsigned(wr_data);
                    when "0100" => length  <= unsigned(wr_data);
                    when "0101" => repeat  <= wr_data(0);
                                   drawn   <= wr_data(1);
                    when "0110" => queue   <= '1';
                    when "1001" => key(127 downto 96) <= wr_data;
                    when "1010" => key(95 downto 64)  <= wr_data;
                    when "1011" => key(63 downto 32)  <= wr_data;
                    when "1100" => key(31 downto 0)   <= wr_data;
                    when "1101" => table_next <= unsigned(wr_data(15 downto 2));
                    when "1110" => table_we   <= '1';
                                   table_addr <= table_next;
                                   table_data <= wr_data;
                                   table_next <= table_next + 1;
                    when others => null;
                end case;
            end if;
        end if;
    end process;

    process (rd_addr, run, state, done, failed, pending, address, length, repeat, drawn, switch_word)
    begin
        rd_data <= (others => '0');
        case rd_addr(5 downto 2) is
            when "0000" => rd_data <= ID;
            when "0001" => rd_data(0) <= run;
            when "0010" =>
                if state /= IDLE then
                    rd_data(0) <= '1';
                end if;
                rd_data(3 downto 1) <= pending & failed & done;
            when "0011" => rd_data <= std_logic_vector(address);
            when "0100" => rd_data <= std_logic_vector(length);
            when "0101" => rd_data(1 downto 0) <= drawn & repeat;
            when "0111" => rd_data <= std_logic_vector(switch_word(25 downto 0)) & "000000";
            when "1000" => rd_data(21 downto 0) <= std_logic_vector(switch_word(47 downto 26));
            when "1111" => rd_data <= VERSION;
            when others => null;
        end case;
    end process;

    process (aclk)
        variable words  : unsigned(25 downto 0);
        variable final  : std_logic;
        variable opened : integer range 0 to 1;
        variable closed : integer range 0 to 1;
    begin
        if rising_edge(aclk) then
            if rst = '1' then
                state       <= IDLE;
                settle_cnt  <= 0;
                outstanding <= 0;
                arvalid     <= '0';
                issuing     <= '0';
                pending     <= '0';
                flag_wr     <= (others => '0');
                flag_rd     <= (others => '0');
                done        <= '0';
                failed      <= '0';
                handover    <= '0';
                from_key    <= '0';
                start       <= '0';
            else
                start  <= '0';
                opened := 0;
                closed := 0;
                if arvalid = '1' and ar_ready = '1' then
                    arvalid <= '0';
                    opened  := 1;
                end if;
                if r_hs = '1' and r_last = '1' then
                    closed  := 1;
                    flag_rd <= flag_rd + 1;
                    if streaming = '1' and final_flags(to_integer(flag_rd)) = '1' then
                        done <= '1';
                    end if;
                end if;
                if r_hs = '1' and streaming = '1' and from_key = '0' and m_axi_rresp(1) = '1' then
                    failed <= '1';
                end if;
                outstanding <= outstanding + opened - closed;

                case state is
                    when IDLE =>
                        if settle_cnt < SETTLE then
                            settle_cnt <= settle_cnt + 1;
                        elsif run = '1' and pending = '1' then
                            state       <= RUNNING;
                            cur_address <= pend_address;
                            cur_words   <= pend_words;
                            cur_repeat  <= pend_repeat;
                            cur_drawn   <= pend_drawn;
                            cur_key     <= pend_key;
                            handover    <= '1';
                            pointer     <= pend_address;
                            remaining   <= pend_words;
                            pending     <= '0';
                            issuing     <= '1';
                            issued      <= (others => '0');
                            switch_word <= (others => '0');
                            done        <= '0';
                            failed      <= '0';
                        end if;

                    when RUNNING =>
                        if run = '0' then
                            state    <= DRAINING;
                            issuing  <= '0';
                            pending  <= '0';
                            handover <= '0';
                        elsif handover = '1' then
                            if arvalid = '0' and outstanding = 0 then
                                from_key <= cur_drawn;
                                start    <= cur_drawn;
                                handover <= '0';
                            end if;
                        elsif issuing = '1' and arvalid = '0' and outstanding < MAX_BURSTS then
                            if remaining > BURST then
                                words := to_unsigned(BURST, 26);
                            else
                                words := remaining;
                            end if;
                            araddr  <= pointer;
                            arlen   <= resize(words - 1, 8);
                            arvalid <= '1';
                            issued  <= issued + words;
                            final   := '0';
                            if remaining = words then
                                if pending = '1' then
                                    cur_address <= pend_address;
                                    cur_words   <= pend_words;
                                    cur_repeat  <= pend_repeat;
                                    cur_drawn   <= pend_drawn;
                                    cur_key     <= pend_key;
                                    handover    <= cur_drawn or pend_drawn;
                                    pointer     <= pend_address;
                                    remaining   <= pend_words;
                                    pending     <= '0';
                                    switch_word <= issued + words;
                                elsif cur_repeat = '1' then
                                    pointer   <= cur_address;
                                    remaining <= cur_words;
                                else
                                    issuing <= '0';
                                    final   := '1';
                                end if;
                            else
                                pointer   <= pointer + shift_left(resize(words, 32), 6);
                                remaining <= remaining - words;
                            end if;
                            final_flags(to_integer(flag_wr)) <= final;
                            flag_wr <= flag_wr + 1;
                        end if;

                    when DRAINING =>
                        if arvalid = '0' and outstanding = 0 then
                            state      <= IDLE;
                            settle_cnt <= 0;
                        end if;
                end case;

                if queue = '1' and length(31 downto 6) /= 0 then
                    pend_address <= address;
                    pend_words   <= length(31 downto 6);
                    pend_repeat  <= repeat;
                    pend_drawn   <= drawn;
                    pend_key     <= key;
                    pending      <= '1';
                end if;
            end if;
        end if;
    end process;

end architecture;
