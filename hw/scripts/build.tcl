# Builds the bitstream (creating the project first if needed), checks timing, and copies symbol_dac.bit and
# symbol_dac.hwh into the Python package, sw/symbol_dac/bitstream.
#   vivado -mode batch -source hw/scripts/build.tcl

set root [file normalize [file join [file dirname [info script]] .. ..]]
set name symbol_dac
set xpr [file join $root build $name $name.xpr]

if {[file exists $xpr]} {
    open_project $xpr
} else {
    source [file join $root hw scripts create_project.tcl]
}

reset_run synth_1
launch_runs impl_1 -to_step write_bitstream -jobs 8
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
    error "Implementation failed, see the logs in [get_property DIRECTORY [get_runs impl_1]]"
}

open_run impl_1
set slack [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set hold [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
puts "Worst setup slack: $slack ns, worst hold slack: $hold ns"
if {$slack < 0 || $hold < 0} {
    error "Timing not met: the bitstream is not copied"
}

set out [file join $root sw symbol_dac bitstream]
file mkdir $out
file copy -force [file join [get_property DIRECTORY [get_runs impl_1]] ${name}_wrapper.bit] [file join $out $name.bit]
file copy -force [lindex [get_files -all -of_objects [get_files $name.bd] *$name.hwh] 0] [file join $out $name.hwh]
puts "Copied $name.bit and $name.hwh to $out"
