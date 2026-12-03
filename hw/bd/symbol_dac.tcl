# Block design symbol_dac. The PS writes the symbols into the PL DDR4 (HPM1_FPD) and the registers (HPM0_LPD); the
# reader streams the symbols out of the DDR4, or draws them from a key, through a width converter and a clock-crossing
# FIFO, to the player, which drives the 8 DACs of tiles 228 and 229 at 6 GS/s. Register slices at both ends of the
# stream keep its handshakes from running through two blocks in one clock. Sourced by create_project.tcl.

create_bd_design symbol_dac

# Processing system
set ps [create_bd_cell -type ip -vlnv xilinx.com:ip:zynq_ultra_ps_e ps]
apply_bd_automation -rule xilinx.com:bd_rule:zynq_ultra_ps_e -config {apply_board_preset "1"} $ps
set_property -dict [list \
    CONFIG.PSU__USE__M_AXI_GP0 {0} \
    CONFIG.PSU__USE__M_AXI_GP1 {1} \
    CONFIG.PSU__MAXIGP1__DATA_WIDTH {128} \
    CONFIG.PSU__USE__M_AXI_GP2 {1} \
    CONFIG.PSU__MAXIGP2__DATA_WIDTH {32} \
    CONFIG.PSU__FPGA_PL0_ENABLE {1} \
    CONFIG.PSU__CRL_APB__PL0_REF_CTRL__FREQMHZ {100} \
] $ps

# RF data converter: DAC tiles 228 and 229 at 6 GS/s from a 300 MHz reference (LMX2594), 16 samples per 375 MHz clock
set rfdc [create_bd_cell -type ip -vlnv xilinx.com:ip:usp_rf_data_converter rfdc]
set config {}
foreach tile {0 1 2 3} {
    lappend config CONFIG.ADC${tile}_Enable {0}
    foreach slice {0 1 2 3} {
        lappend config CONFIG.ADC_Slice${tile}${slice}_Enable {false}
    }
}
foreach tile {0 1} {
    lappend config \
        CONFIG.DAC${tile}_Enable {1} \
        CONFIG.DAC${tile}_PLL_Enable {true} \
        CONFIG.DAC${tile}_Sampling_Rate {6.0} \
        CONFIG.DAC${tile}_Refclk_Freq {300.000} \
        CONFIG.DAC${tile}_Outclk_Freq {46.875} \
        CONFIG.DAC${tile}_Fabric_Freq {375.000}
    foreach slice {0 1 2 3} {
        lappend config \
            CONFIG.DAC_Slice${tile}${slice}_Enable {true} \
            CONFIG.DAC_Data_Width${tile}${slice} {16} \
            CONFIG.DAC_Interpolation_Mode${tile}${slice} {1} \
            CONFIG.DAC_Mixer_Type${tile}${slice} {0} \
            CONFIG.DAC_Mixer_Mode${tile}${slice} {2}
    }
}
set_property -dict $config $rfdc
foreach pin {dac0_clk dac1_clk sysref_in vout00 vout01 vout02 vout03 vout10 vout11 vout12 vout13} {
    make_bd_intf_pins_external [get_bd_intf_pins rfdc/$pin]
}

# DAC fabric clock, 375 MHz from the 46.875 MHz output clock of tile 229; its reset is held by clock_ctrl until the
# tiles run
set clk_dac [create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz clk_dac]
set_property -dict [list \
    CONFIG.PRIM_SOURCE {Global_buffer} \
    CONFIG.PRIM_IN_FREQ {46.875} \
    CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {375} \
    CONFIG.USE_RESET {true} \
    CONFIG.RESET_TYPE {ACTIVE_HIGH} \
    CONFIG.USE_LOCKED {true} \
] $clk_dac
connect_bd_net [get_bd_pins rfdc/clk_dac1] [get_bd_pins clk_dac/clk_in1]

# PL DDR4, 4 GB
set ddr4 [create_bd_cell -type ip -vlnv xilinx.com:ip:ddr4 ddr4]
set_property -dict [list \
    CONFIG.C0_CLOCK_BOARD_INTERFACE {default_sysclk1_300mhz} \
    CONFIG.C0_DDR4_BOARD_INTERFACE {ddr4_sdram_075} \
    CONFIG.C0.BANK_GROUP_WIDTH {1} \
    CONFIG.C0.DDR4_AxiAddressWidth {32} \
] $ddr4
make_bd_intf_pins_external [get_bd_intf_pins ddr4/C0_DDR4]
set sys_clk_ddr4 [create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:diff_clock_rtl:1.0 sys_clk_ddr4]
set_property CONFIG.FREQ_HZ {300000000} $sys_clk_ddr4
connect_bd_intf_net $sys_clk_ddr4 [get_bd_intf_pins ddr4/C0_SYS_CLK]

# Clock control: channel 1 holds the reset of clk_dac (set at power-up), channel 2 reads its lock and the
# calibration of the DDR4
set clock_ctrl [create_bd_cell -type ip -vlnv xilinx.com:ip:axi_gpio clock_ctrl]
set_property -dict [list \
    CONFIG.C_GPIO_WIDTH {1} \
    CONFIG.C_ALL_OUTPUTS {1} \
    CONFIG.C_DOUT_DEFAULT {0x00000001} \
    CONFIG.C_IS_DUAL {1} \
    CONFIG.C_GPIO2_WIDTH {2} \
    CONFIG.C_ALL_INPUTS_2 {1} \
] $clock_ctrl
set clock_status [create_bd_cell -type ip -vlnv xilinx.com:ip:xlconcat clock_status]
set_property CONFIG.NUM_PORTS {2} $clock_status
connect_bd_net [get_bd_pins clock_ctrl/gpio_io_o] [get_bd_pins clk_dac/reset]
connect_bd_net [get_bd_pins clk_dac/locked] [get_bd_pins clock_status/In0]
connect_bd_net [get_bd_pins ddr4/c0_init_calib_complete] [get_bd_pins clock_status/In1]
connect_bd_net [get_bd_pins clock_status/dout] [get_bd_pins clock_ctrl/gpio2_io_i]

# Resets of the three clock domains: PS (100 MHz), DAC (375 MHz), DDR4 (user interface clock)
set rst_ps [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset rst_ps]
set rst_dac [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset rst_dac]
set rst_ddr [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset rst_ddr]
connect_bd_net [get_bd_pins ps/pl_resetn0] [get_bd_pins rst_ps/ext_reset_in] [get_bd_pins rst_dac/ext_reset_in]
connect_bd_net [get_bd_pins rst_ps/peripheral_reset] [get_bd_pins ddr4/sys_rst]
connect_bd_net [get_bd_pins clk_dac/locked] [get_bd_pins rst_dac/dcm_locked]
connect_bd_net [get_bd_pins ddr4/c0_ddr4_ui_clk_sync_rst] [get_bd_pins rst_ddr/ext_reset_in]
connect_bd_net [get_bd_pins ddr4/c0_init_calib_complete] [get_bd_pins rst_ddr/dcm_locked]
connect_bd_net [get_bd_pins rst_ddr/peripheral_aresetn] [get_bd_pins ddr4/c0_ddr4_aresetn]

# Symbol stream: reader (DDR4 clock) -> slice -> 64 to 8 bytes -> FIFO into the DAC clock -> slice -> player -> DACs
set reader [create_bd_cell -type module -reference symbol_reader reader]
set player [create_bd_cell -type module -reference symbol_player player]
set reader_slice [create_bd_cell -type ip -vlnv xilinx.com:ip:axis_register_slice reader_slice]
set_property -dict [list \
    CONFIG.TDATA_NUM_BYTES {64} \
    CONFIG.HAS_TLAST {1} \
    CONFIG.REG_CONFIG {1} \
] $reader_slice
set player_slice [create_bd_cell -type ip -vlnv xilinx.com:ip:axis_register_slice player_slice]
set_property -dict [list \
    CONFIG.TDATA_NUM_BYTES {8} \
    CONFIG.HAS_TLAST {1} \
    CONFIG.REG_CONFIG {1} \
] $player_slice
set stream_width [create_bd_cell -type ip -vlnv xilinx.com:ip:axis_dwidth_converter stream_width]
set_property -dict [list \
    CONFIG.S_TDATA_NUM_BYTES {64} \
    CONFIG.M_TDATA_NUM_BYTES {8} \
    CONFIG.HAS_TLAST {1} \
] $stream_width
set stream_fifo [create_bd_cell -type ip -vlnv xilinx.com:ip:axis_data_fifo stream_fifo]
set_property -dict [list \
    CONFIG.TDATA_NUM_BYTES {8} \
    CONFIG.FIFO_DEPTH {8192} \
    CONFIG.IS_ACLK_ASYNC {1} \
    CONFIG.HAS_TLAST {1} \
    CONFIG.FIFO_MEMORY_TYPE {block} \
] $stream_fifo
connect_bd_intf_net [get_bd_intf_pins reader/m_axis] [get_bd_intf_pins reader_slice/S_AXIS]
connect_bd_intf_net [get_bd_intf_pins reader_slice/M_AXIS] [get_bd_intf_pins stream_width/S_AXIS]
connect_bd_intf_net [get_bd_intf_pins stream_width/M_AXIS] [get_bd_intf_pins stream_fifo/S_AXIS]
connect_bd_intf_net [get_bd_intf_pins stream_fifo/M_AXIS] [get_bd_intf_pins player_slice/S_AXIS]
connect_bd_intf_net [get_bd_intf_pins player_slice/M_AXIS] [get_bd_intf_pins player/s_axis]
connect_bd_net [get_bd_pins reader/stream_aresetn] [get_bd_pins reader_slice/aresetn] \
    [get_bd_pins stream_width/aresetn] [get_bd_pins stream_fifo/s_axis_aresetn]
connect_bd_net [get_bd_pins player/stream_aresetn] [get_bd_pins player_slice/aresetn]
foreach {m s} {m00 s00 m01 s01 m02 s02 m03 s03 m04 s10 m05 s11 m06 s12 m07 s13} {
    connect_bd_intf_net [get_bd_intf_pins player/${m}_axis] [get_bd_intf_pins rfdc/${s}_axis]
}

# Register interconnect (from HPM0_LPD) and memory interconnect (to the DDR4)
set ctrl_ic [create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect ctrl_interconnect]
set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {4} CONFIG.NUM_CLKS {3}] $ctrl_ic
connect_bd_intf_net [get_bd_intf_pins ps/M_AXI_HPM0_LPD] [get_bd_intf_pins ctrl_interconnect/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins ctrl_interconnect/M00_AXI] [get_bd_intf_pins rfdc/s_axi]
connect_bd_intf_net [get_bd_intf_pins ctrl_interconnect/M01_AXI] [get_bd_intf_pins clock_ctrl/S_AXI]
connect_bd_intf_net [get_bd_intf_pins ctrl_interconnect/M02_AXI] [get_bd_intf_pins player/s_axi]
connect_bd_intf_net [get_bd_intf_pins ctrl_interconnect/M03_AXI] [get_bd_intf_pins reader/s_axi]

set mem_ic [create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect mem_interconnect]
set_property -dict [list CONFIG.NUM_SI {2} CONFIG.NUM_MI {1}] $mem_ic
connect_bd_intf_net [get_bd_intf_pins ps/M_AXI_HPM1_FPD] [get_bd_intf_pins mem_interconnect/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins reader/m_axi] [get_bd_intf_pins mem_interconnect/S01_AXI]
connect_bd_intf_net [get_bd_intf_pins mem_interconnect/M00_AXI] [get_bd_intf_pins ddr4/C0_DDR4_S_AXI]

# Clocks
connect_bd_net [get_bd_pins ps/pl_clk0] \
    [get_bd_pins ps/maxihpm0_lpd_aclk] \
    [get_bd_pins rst_ps/slowest_sync_clk] \
    [get_bd_pins ctrl_interconnect/aclk] \
    [get_bd_pins rfdc/s_axi_aclk] \
    [get_bd_pins clock_ctrl/s_axi_aclk]
connect_bd_net [get_bd_pins clk_dac/clk_out1] \
    [get_bd_pins rst_dac/slowest_sync_clk] \
    [get_bd_pins ctrl_interconnect/aclk1] \
    [get_bd_pins player/aclk] \
    [get_bd_pins player_slice/aclk] \
    [get_bd_pins stream_fifo/m_axis_aclk] \
    [get_bd_pins rfdc/s0_axis_aclk] \
    [get_bd_pins rfdc/s1_axis_aclk]
connect_bd_net [get_bd_pins ddr4/c0_ddr4_ui_clk] \
    [get_bd_pins rst_ddr/slowest_sync_clk] \
    [get_bd_pins ctrl_interconnect/aclk2] \
    [get_bd_pins mem_interconnect/aclk] \
    [get_bd_pins ps/maxihpm1_fpd_aclk] \
    [get_bd_pins reader/aclk] \
    [get_bd_pins reader_slice/aclk] \
    [get_bd_pins stream_width/aclk] \
    [get_bd_pins stream_fifo/s_axis_aclk]

# Resets
connect_bd_net [get_bd_pins rst_ps/interconnect_aresetn] [get_bd_pins ctrl_interconnect/aresetn]
connect_bd_net [get_bd_pins rst_ps/peripheral_aresetn] [get_bd_pins rfdc/s_axi_aresetn] \
    [get_bd_pins clock_ctrl/s_axi_aresetn]
connect_bd_net [get_bd_pins rst_dac/peripheral_aresetn] [get_bd_pins player/aresetn] \
    [get_bd_pins rfdc/s0_axis_aresetn] [get_bd_pins rfdc/s1_axis_aresetn]
connect_bd_net [get_bd_pins rst_ddr/interconnect_aresetn] [get_bd_pins mem_interconnect/aresetn]
connect_bd_net [get_bd_pins rst_ddr/peripheral_aresetn] [get_bd_pins reader/aresetn]

# Addresses: the DDR4 at 0x5_0000_0000 (HPM1_FPD window) for the PS and the reader alike (DDR_WINDOW of the reader);
# registers anywhere in the HPM0_LPD window (the driver finds them by name)
set ddr4_block [get_bd_addr_segs ddr4/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK]
assign_bd_address -offset 0x000500000000 -range 4G -target_address_space [get_bd_addr_spaces ps/Data] $ddr4_block
assign_bd_address -offset 0x000500000000 -range 4G -target_address_space [get_bd_addr_spaces reader/m_axi] $ddr4_block
assign_bd_address

validate_bd_design
save_bd_design
