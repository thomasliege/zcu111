-- Symbol player, in the clock domain of the DACs: plays a stream of 8-bit symbols, one per slot, on 8 DAC channels.
-- Each channel turns a symbol into a level with its own table, holds it over the first WIDTH samples of the slot and
-- plays its idle level over the rest, with its own delay. While stopped it holds the register slice in front of it
-- in reset, so that a run never starts on symbols of the previous one. Register map in README.md.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.player_pkg.all;

entity symbol_player is
    port (
        aclk            : in  std_logic;
        aresetn         : in  std_logic;

        s_axi_awaddr    : in  std_logic_vector(13 downto 0);
        s_axi_awvalid   : in  std_logic;
        s_axi_awready   : out std_logic;
        s_axi_wdata     : in  std_logic_vector(31 downto 0);
        s_axi_wstrb     : in  std_logic_vector(3 downto 0);
        s_axi_wvalid    : in  std_logic;
        s_axi_wready    : out std_logic;
        s_axi_bresp     : out std_logic_vector(1 downto 0);
        s_axi_bvalid    : out std_logic;
        s_axi_bready    : in  std_logic;
        s_axi_araddr    : in  std_logic_vector(13 downto 0);
        s_axi_arvalid   : in  std_logic;
        s_axi_arready   : out std_logic;
        s_axi_rdata     : out std_logic_vector(31 downto 0);
        s_axi_rresp     : out std_logic_vector(1 downto 0);
        s_axi_rvalid    : out std_logic;
        s_axi_rready    : in  std_logic;

        s_axis_tdata    : in  std_logic_vector(63 downto 0);
        s_axis_tlast    : in  std_logic;
        s_axis_tvalid   : in  std_logic;
        s_axis_tready   : out std_logic;
        stream_aresetn  : out std_logic;

        m00_axis_tdata  : out std_logic_vector(255 downto 0);
        m00_axis_tvalid : out std_logic;
        m00_axis_tready : in  std_logic;
        m01_axis_tdata  : out std_logic_vector(255 downto 0);
        m01_axis_tvalid : out std_logic;
        m01_axis_tready : in  std_logic;
        m02_axis_tdata  : out std_logic_vector(255 downto 0);
        m02_axis_tvalid : out std_logic;
        m02_axis_tready : in  std_logic;
        m03_axis_tdata  : out std_logic_vector(255 downto 0);
        m03_axis_tvalid : out std_logic;
        m03_axis_tready : in  std_logic;
        m04_axis_tdata  : out std_logic_vector(255 downto 0);
        m04_axis_tvalid : out std_logic;
        m04_axis_tready : in  std_logic;
        m05_axis_tdata  : out std_logic_vector(255 downto 0);
        m05_axis_tvalid : out std_logic;
        m05_axis_tready : in  std_logic;
        m06_axis_tdata  : out std_logic_vector(255 downto 0);
        m06_axis_tvalid : out std_logic;
        m06_axis_tready : in  std_logic;
        m07_axis_tdata  : out std_logic_vector(255 downto 0);
        m07_axis_tvalid : out std_logic;
        m07_axis_tready : in  std_logic
    );
end entity;

architecture rtl of symbol_player is
    attribute X_INTERFACE_INFO : string;
    attribute X_INTERFACE_PARAMETER : string;
    attribute X_INTERFACE_INFO of aclk : signal is "xilinx.com:signal:clock:1.0 aclk CLK";
    -- One literal string: Vivado does not read a concatenation here
    attribute X_INTERFACE_PARAMETER of aclk : signal is "ASSOCIATED_BUSIF s_axi:s_axis:m00_axis:m01_axis:m02_axis:m03_axis:m04_axis:m05_axis:m06_axis:m07_axis, ASSOCIATED_RESET aresetn:stream_aresetn";
    attribute X_INTERFACE_INFO of aresetn : signal is "xilinx.com:signal:reset:1.0 aresetn RST";
    attribute X_INTERFACE_PARAMETER of aresetn : signal is "POLARITY ACTIVE_LOW";
    attribute X_INTERFACE_INFO of stream_aresetn : signal is "xilinx.com:signal:reset:1.0 stream_aresetn RST";
    attribute X_INTERFACE_PARAMETER of stream_aresetn : signal is "POLARITY ACTIVE_LOW";

    constant ID : std_logic_vector(31 downto 0) := x"53594D50";  -- "SYMP"

    type level_array is array (0 to CHANNELS - 1) of level_t;
    type width_array is array (0 to CHANNELS - 1) of unsigned(15 downto 0);
    type delay_array is array (0 to CHANNELS - 1) of unsigned(11 downto 0);
    type word_array is array (0 to CHANNELS - 1) of sample_word;

    signal rst        : std_logic;
    signal wr_en      : std_logic;
    signal wr_addr    : std_logic_vector(13 downto 0);
    signal wr_data    : std_logic_vector(31 downto 0);
    signal rd_addr    : std_logic_vector(13 downto 0);
    signal rd_data    : std_logic_vector(31 downto 0);

    signal run        : std_logic := '0';
    signal period     : unsigned(15 downto 0) := to_unsigned(6, 16);
    signal enable     : std_logic_vector(CHANNELS - 1 downto 0) := (others => '0');
    signal width      : width_array := (others => (others => '0'));
    signal idle       : level_array := (others => (others => '0'));
    signal delay      : delay_array := (others => (others => '0'));
    signal table_we   : std_logic_vector(CHANNELS - 1 downto 0) := (others => '0');
    signal table_addr : symbol_t := (others => '0');
    signal table_data : level_t := (others => '0');

    signal playing    : std_logic;
    signal symbols    : symbol_window;
    signal valid      : std_logic_vector(WINDOW - 1 downto 0);
    signal index      : lane_index;
    signal position   : lane_position;
    signal done       : std_logic;
    signal underflow  : std_logic;
    signal slots      : unsigned(63 downto 0);

    signal mapped     : word_array;
    signal delayed    : word_array;
    signal dac        : word_array := (others => (others => '0'));
    signal stream_on  : std_logic := '0';
begin

    rst <= not aresetn;
    stream_aresetn <= stream_on;

    bus_slave : entity work.axil_slave
        generic map (ADDR_WIDTH => 14)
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

    -- 0x0000-0x00FF global, 0x0100-0x01FF channels (0x10 each), 0x2000-0x3FFF tables (0x400 each)
    process (aclk)
        variable ch : integer range 0 to CHANNELS - 1;
    begin
        if rising_edge(aclk) then
            table_we <= (others => '0');
            if rst = '1' then
                run    <= '0';
                enable <= (others => '0');
            elsif wr_en = '1' then
                if wr_addr(13) = '1' then
                    table_we(to_integer(unsigned(wr_addr(12 downto 10)))) <= '1';
                    table_addr <= wr_addr(9 downto 2);
                    table_data <= wr_data(15 downto 0);
                elsif wr_addr(13 downto 8) = "000001" then
                    ch := to_integer(unsigned(wr_addr(6 downto 4)));
                    case wr_addr(3 downto 2) is
                        when "00"   => width(ch) <= unsigned(wr_data(15 downto 0));
                        when "01"   => idle(ch)  <= wr_data(15 downto 0);
                        when "10"   => delay(ch) <= unsigned(wr_data(11 downto 0));
                        when others => null;
                    end case;
                elsif wr_addr(13 downto 8) = "000000" then
                    case wr_addr(7 downto 2) is
                        when "000001" =>
                            run <= wr_data(0);
                        when "000011" =>
                            if unsigned(wr_data(15 downto 0)) < WINDOW - 1 then
                                period <= to_unsigned(WINDOW - 1, 16);
                            else
                                period <= unsigned(wr_data(15 downto 0));
                            end if;
                        when "000100" =>
                            enable <= wr_data(CHANNELS - 1 downto 0);
                        when others =>
                            null;
                    end case;
                end if;
            end if;
            stream_on <= run;
        end if;
    end process;

    process (rd_addr, run, playing, done, underflow, period, enable, slots, width, idle, delay)
        variable ch : integer range 0 to CHANNELS - 1;
    begin
        rd_data <= (others => '0');
        ch := to_integer(unsigned(rd_addr(6 downto 4)));
        if rd_addr(13 downto 8) = "000000" then
            case rd_addr(7 downto 2) is
                when "000000" => rd_data <= ID;
                when "000001" => rd_data(0) <= run;
                when "000010" => rd_data(2 downto 0) <= underflow & done & playing;
                when "000011" => rd_data(15 downto 0) <= std_logic_vector(period);
                when "000100" => rd_data(CHANNELS - 1 downto 0) <= enable;
                when "000101" => rd_data <= std_logic_vector(slots(31 downto 0));
                when "000110" => rd_data <= std_logic_vector(slots(63 downto 32));
                when others   => null;
            end case;
        elsif rd_addr(13 downto 8) = "000001" then
            case rd_addr(3 downto 2) is
                when "00"   => rd_data(15 downto 0) <= std_logic_vector(width(ch));
                when "01"   => rd_data(15 downto 0) <= idle(ch);
                when "10"   => rd_data(11 downto 0) <= std_logic_vector(delay(ch));
                when others => null;
            end case;
        end if;
    end process;

    engine : entity work.slot_engine
        port map (
            clk       => aclk,
            rst       => rst,
            run       => run,
            period    => period,
            s_tdata   => s_axis_tdata,
            s_tlast   => s_axis_tlast,
            s_tvalid  => s_axis_tvalid,
            s_tready  => s_axis_tready,
            playing   => playing,
            symbols   => symbols,
            valid     => valid,
            index     => index,
            position  => position,
            done      => done,
            underflow => underflow,
            slots     => slots
        );

    channel : for c in 0 to CHANNELS - 1 generate
        mapper : entity work.channel_mapper
            port map (
                clk        => aclk,
                table_we   => table_we(c),
                table_addr => table_addr,
                table_data => table_data,
                enable     => enable(c),
                idle       => idle(c),
                width      => width(c),
                playing    => playing,
                symbols    => symbols,
                valid      => valid,
                index      => index,
                position   => position,
                samples    => mapped(c)
            );

        delay_line : entity work.sample_delay
            port map (
                clk   => aclk,
                delay => delay(c),
                din   => mapped(c),
                dout  => delayed(c)
            );
    end generate;

    -- One more register on the way to the DAC tiles, which sit at the edge of the die
    process (aclk)
    begin
        if rising_edge(aclk) then
            dac <= delayed;
        end if;
    end process;

    m00_axis_tdata  <= dac(0);
    m01_axis_tdata  <= dac(1);
    m02_axis_tdata  <= dac(2);
    m03_axis_tdata  <= dac(3);
    m04_axis_tdata  <= dac(4);
    m05_axis_tdata  <= dac(5);
    m06_axis_tdata  <= dac(6);
    m07_axis_tdata  <= dac(7);
    m00_axis_tvalid <= '1';
    m01_axis_tvalid <= '1';
    m02_axis_tvalid <= '1';
    m03_axis_tvalid <= '1';
    m04_axis_tvalid <= '1';
    m05_axis_tvalid <= '1';
    m06_axis_tvalid <= '1';
    m07_axis_tvalid <= '1';

end architecture;
