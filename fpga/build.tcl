# Vivado batch build: run from any directory with
# vivado -mode batch -source fpga/build.tcl
# Optional -tclargs /path/to/src selects an alternate ASIC source directory.
set here [file dirname [file normalize [info script]]]
set src [file join [file dirname $here] src]
if {$argc > 0} { set src [file normalize [lindex $argv 0]] }
set out [file join $here build]
file mkdir $out
set rtl_names {tt_um_polite_mini.sv polite_ctrl.sv polite_pe.sv polite_dbg.sv polite_outbuf.sv polite_outmux.sv}
set rtl {}
foreach f $rtl_names {
    set path [file join $src $f]
    if {![file isfile $path]} { error "Missing RTL: $path" }
    lappend rtl $path
}
create_project -force polite_basys3 $out -part xc7a35tcpg236-1
add_files -norecurse $rtl
add_files -norecurse [file join $here basys3_top.sv]
add_files -fileset constrs_1 -norecurse [file join $here basys3.xdc]
set_property top basys3_top [current_fileset]
add_files -fileset sim_1 -norecurse [file join $here tb_basys3.sv]
set_property top tb_basys3 [get_filesets sim_1]
update_compile_order -fileset sources_1
update_compile_order -fileset sim_1
# Prevent accidental use of stale bitstream if timing or implementation fails.
set bit [file join $out polite_basys3.bit]
file delete -force $bit
launch_runs synth_1 -jobs 4
wait_on_run synth_1
if {![string match {*Complete*} [get_property STATUS [get_runs synth_1]]]} { error "Synthesis did not complete" }
launch_runs impl_1 -to_step route_design -jobs 4
wait_on_run impl_1
if {![string match {*Complete*} [get_property STATUS [get_runs impl_1]]]} { error "Implementation did not complete" }
open_run impl_1
report_utilization -file [file join $out utilization.rpt]
report_timing_summary -report_unconstrained -file [file join $out timing.rpt]
report_drc -file [file join $out drc.rpt]
# Both setup and hold must meet the specified 100 MHz clock. The board
# switches/buttons and LED ports are intentionally asynchronous.
foreach delay {max min} {
    set paths [get_timing_paths -delay_type $delay -max_paths 1]
    if {[llength $paths] == 0} { error "No timing path returned for $delay; inspect constraints" }
    set slack [get_property SLACK [lindex $paths 0]]
    if {$slack < 0.0} { error "Negative $delay slack ($slack ns); no bitstream produced" }
    puts "$delay slack: $slack ns"
}
write_bitstream -force $bit
puts "BITSTREAM_READY $bit"
