# Creates the Vivado project in build/symbol_dac: RTL sources, constraints, block design and its HDL wrapper, and the
# synthesis and implementation strategies.
#   vivado -mode batch -source hw/scripts/create_project.tcl

set root [file normalize [file join [file dirname [info script]] .. ..]]
set name symbol_dac

create_project -force $name [file join $root build $name] -part xczu28dr-ffvg1517-2-e
set_property board_part [lindex [lsort -dictionary [get_board_parts xilinx.com:zcu111:part0:*]] end] [current_project]

add_files [glob [file join $root hw rtl *.vhd]]
add_files -fileset constrs_1 [glob [file join $root hw constraints *.xdc]]
set_property used_in_synthesis false [get_files -of_objects [get_filesets constrs_1]]
update_compile_order -fileset sources_1

source [file join $root hw bd symbol_dac.tcl]

add_files -norecurse [make_wrapper -files [get_files $name.bd] -top]
set_property top ${name}_wrapper [current_fileset]
update_compile_order -fileset sources_1

set_property strategy Flow_PerfOptimized_high [get_runs synth_1]
set_property strategy Performance_ExplorePostRoutePhysOpt [get_runs impl_1]
