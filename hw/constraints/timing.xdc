# The three clock domains (PS 100 MHz, DAC 375 MHz, DDR4 user interface) only meet through the SmartConnect and the
# stream FIFO, which carry their own synchronisers and bus-skew constraints, and through quasi-static status and
# reset signals: no path between them is to be timed. Implementation only (the clocks come from the IP constraints).

set clk_ps  [get_clocks -of_objects [get_pins -hier -filter {NAME =~ */ps/pl_clk0}]]
set clk_dac [get_clocks -of_objects [get_pins -hier -filter {NAME =~ */clk_dac/clk_out1}]]
set clk_ddr [get_clocks -of_objects [get_pins -hier -filter {NAME =~ */ddr4/c0_ddr4_ui_clk}]]

set_clock_groups -asynchronous -group $clk_ps -group $clk_dac -group $clk_ddr
