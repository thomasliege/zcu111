# Runs the self-checking testbenches of hw/sim in the Vivado simulator, in 10 to 15 minutes; each prints PASS or stops on a
# failure. The simulator needs no licence.
#   vivado -mode batch -source hw/scripts/simulate.tcl

set root [file normalize [file join [file dirname [info script]] .. ..]]

create_project -force sim [file join $root build sim] -part xczu28dr-ffvg1517-2-e
add_files [glob [file join $root hw rtl *.vhd]]
set testbenches [glob [file join $root hw sim *.vhd]]
add_files -fileset sim_1 $testbenches
set_property file_type {VHDL 2008} [get_files $testbenches]

foreach tb {tb_symbol_player tb_symbol_generator tb_symbol_reader tb_symbol_stream} {
    set_property top $tb [get_filesets sim_1]
    set_property top_lib xil_defaultlib [get_filesets sim_1]
    launch_simulation
    run all
    close_sim
}
