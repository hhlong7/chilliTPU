# Vivado CLI entry point, also usable without Bash:
# vivado -mode batch -source scripts/synth.tcl -tclargs all xc7z020clg400-1 10
# A top's RTL list is the rtl/ lines of tb/<top>/files.f, so any module with a test env can be
# synthesized. Optional 4th argument: generics, e.g. "VARIANT=1" (several: "A=1 B=2").
set repo_root [file normalize [file join [file dirname [info script]] ..]]
set target all
set part xc7z020clg400-1
set period_ns 10
set generics {}
set known_tops {pe systolic_array dnn_core mt_core mt_top}
if {$argc > 4} {
    puts stderr "Usage: synth.tcl ?all|<top>? ?part? ?clock_period_ns? ?generics?"
    exit 2
}
if {$argc >= 1} { set target [lindex $argv 0] }
if {$argc >= 2} { set part [lindex $argv 1] }
if {$argc >= 3} { set period_ns [lindex $argv 2] }
if {$argc >= 4} { set generics [lindex $argv 3] }
if {$target ne "all" && $target ni $known_tops} {
    puts stderr "ERROR: top must be all or one of: $known_tops"
    exit 2
}
if {![string is double -strict $period_ns] || !($period_ns > 0 && $period_ns < Inf)} {
    puts stderr "ERROR: clock_period_ns must be a finite positive number"
    exit 2
}
set tops [list $target]
if {$target eq "all"} { set tops {pe systolic_array dnn_core mt_core} }

# RTL sources of a top: the rtl/ lines of its test env's files.f, in order.
proc rtl_files {repo_root top} {
    set list_file [file join $repo_root tb $top files.f]
    if {![file exists $list_file]} { error "no source list $list_file" }
    set fh [open $list_file r]
    set files {}
    foreach line [split [read $fh] "\n"] {
        set line [string trim $line]
        if {[string match "rtl/*" $line]} { lappend files [file join $repo_root $line] }
    }
    close $fh
    return $files
}

if {[catch {
    if {[llength [get_parts -quiet $part]] == 0} {
        error "Device '$part' is not installed. Add its device family (Zynq-7000 for the Zybo Z7-20) using the Vivado installer, or choose an installed part with FPGA_PART / the second Tcl argument."
    }
    foreach top $tops {
        set tag $top
        if {$generics ne ""} { append tag _ [string map {= "" " " _} $generics] }
        set out_dir [file join $repo_root build synth $tag]
        file mkdir $out_dir
        create_project -in_memory -part $part
        read_verilog -sv [rtl_files $repo_root $top]

        # Read the clock constraint before synthesis so it guides optimization.
        set clock_xdc [file join $out_dir ${top}_clock.xdc]
        set clock_file [open $clock_xdc w]
        puts $clock_file [format {create_clock -name clk -period %s [get_ports clk]} $period_ns]
        close $clock_file
        read_xdc $clock_xdc

        # OOC avoids treating the core's array buses as physical package pins.
        set generic_args {}
        foreach g $generics { lappend generic_args -generic $g }
        synth_design -top $top -part $part -mode out_of_context {*}$generic_args
        report_utilization -file [file join $out_dir utilization_summary.rpt]
        report_utilization -hierarchical -file [file join $out_dir utilization.rpt]
        report_timing_summary -file [file join $out_dir timing_synth.rpt]
        write_checkpoint -force [file join $out_dir ${top}_synth.dcp]
        write_verilog -force -mode funcsim [file join $out_dir ${top}_synth.v]
        write_xdc -force [file join $out_dir ${top}_synth.xdc]
        close_project
        set latches [llength [all_latches]]
        if {$latches != 0} { error "$top: $latches latches inferred" }
        puts "PASS synthesis.$tag"
    }
} message]} {
    puts stderr "SYNTHESIS FAILED: $message"
    exit 1
}
exit 0
