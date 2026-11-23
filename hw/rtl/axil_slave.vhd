-- AXI4-Lite slave turned into a register bus: a one-cycle write strobe, and a read address whose data the parent
-- returns combinationally. Full 32-bit accesses only (WSTRB is ignored).

library ieee;
use ieee.std_logic_1164.all;

entity axil_slave is
    generic (
        ADDR_WIDTH : integer
    );
    port (
        clk           : in  std_logic;
        rst           : in  std_logic;

        s_axi_awaddr  : in  std_logic_vector(ADDR_WIDTH - 1 downto 0);
        s_axi_awvalid : in  std_logic;
        s_axi_awready : out std_logic;
        s_axi_wdata   : in  std_logic_vector(31 downto 0);
        s_axi_wvalid  : in  std_logic;
        s_axi_wready  : out std_logic;
        s_axi_bresp   : out std_logic_vector(1 downto 0);
        s_axi_bvalid  : out std_logic;
        s_axi_bready  : in  std_logic;
        s_axi_araddr  : in  std_logic_vector(ADDR_WIDTH - 1 downto 0);
        s_axi_arvalid : in  std_logic;
        s_axi_arready : out std_logic;
        s_axi_rdata   : out std_logic_vector(31 downto 0);
        s_axi_rresp   : out std_logic_vector(1 downto 0);
        s_axi_rvalid  : out std_logic;
        s_axi_rready  : in  std_logic;

        wr_en         : out std_logic;
        wr_addr       : out std_logic_vector(ADDR_WIDTH - 1 downto 0);
        wr_data       : out std_logic_vector(31 downto 0);
        rd_addr       : out std_logic_vector(ADDR_WIDTH - 1 downto 0);
        rd_data       : in  std_logic_vector(31 downto 0)
    );
end entity;

architecture rtl of axil_slave is
    signal write_ready : std_logic;
    signal read_ready  : std_logic;
    signal bvalid      : std_logic := '0';
    signal rvalid      : std_logic := '0';
    signal reading     : std_logic := '0';
begin

    write_ready <= '1' when bvalid = '0' and s_axi_awvalid = '1' and s_axi_wvalid = '1' else '0';
    read_ready  <= '1' when rvalid = '0' and reading = '0' else '0';

    s_axi_awready <= write_ready;
    s_axi_wready  <= write_ready;
    s_axi_bresp   <= "00";
    s_axi_bvalid  <= bvalid;
    s_axi_arready <= read_ready;
    s_axi_rresp   <= "00";
    s_axi_rvalid  <= rvalid;

    process (clk)
    begin
        if rising_edge(clk) then
            wr_en <= '0';
            if rst = '1' then
                bvalid  <= '0';
                rvalid  <= '0';
                reading <= '0';
            else
                if write_ready = '1' then
                    wr_en   <= '1';
                    wr_addr <= s_axi_awaddr;
                    wr_data <= s_axi_wdata;
                    bvalid  <= '1';
                elsif s_axi_bready = '1' then
                    bvalid <= '0';
                end if;

                if read_ready = '1' and s_axi_arvalid = '1' then
                    rd_addr <= s_axi_araddr;
                    reading <= '1';
                elsif reading = '1' then
                    s_axi_rdata <= rd_data;
                    rvalid      <= '1';
                    reading     <= '0';
                elsif s_axi_rready = '1' then
                    rvalid <= '0';
                end if;
            end if;
        end if;
    end process;

end architecture;
