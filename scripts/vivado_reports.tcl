# vivado_reports.tcl - write the full Vivado report set of built designs, after synthesis and after
# implementation, into results/vivado/<design>/{synth,impl}/. No rebuild: it reopens the project
# fpga/build.tcl left in fpga/build/<design>/vivado/.
#
#   vivado -mode batch -source scripts/vivado_reports.tcl -tclargs m2 paper ours   (repo root)
#
# Per stage: utilization (flat and per module), timing summary (WNS/TNS/WHS/THS/WPWS), the 10
# worst paths, logic-level distribution, control sets, high-fanout nets, power. Implementation
# also: power per module, congestion and complexity, clock utilization, route status, DRC,
# methodology.
# `make report` (sw/py/analyze.py) turns them into tables and results/vivado/summary.csv.
# Power is Vivado's vectorless estimate; synthesis timing and power are pre-placement estimates.

set repo [file normalize [file join [file dirname [info script]] ..]]
set designs [expr {[llength $argv] ? $argv : {m2 paper ours}}]

# One report; a report that fails costs only its own file (logged), not the rest.
proc rep {out name args} {
    if {[catch {{*}$args -file [file join $out $name.rpt]} msg]} {
        puts "vivado_reports.tcl: WARNING $name.rpt skipped: $msg"
        lappend ::skipped "$out/$name"
    }
}

proc reports {stage out} {
    file mkdir $out
    rep $out utilization       report_utilization
    rep $out utilization_hier  report_utilization -hierarchical -hierarchical_depth 8
    rep $out timing_summary    report_timing_summary -max_paths 10
    rep $out critical_paths    report_timing -max_paths 10 -sort_by slack -input_pins
    rep $out logic_levels      report_design_analysis -logic_level_distribution
    rep $out control_sets      report_control_sets -verbose
    rep $out high_fanout       report_high_fanout_nets -max_nets 20
    rep $out power             report_power
    if {$stage eq "impl"} {
        rep $out power_hier        report_power -hierarchical_depth 8
        rep $out congestion        report_design_analysis -congestion -complexity
        rep $out clock_utilization report_clock_utilization
        rep $out route_status      report_route_status
        rep $out drc               report_drc
        rep $out methodology       report_methodology
    }
}

set skipped {}
set failed {}
foreach design $designs {
    set xpr [file join $repo fpga build $design vivado $design.xpr]
    if {![file exists $xpr]} {
        puts "vivado_reports.tcl: $xpr not found (build it first: fpga/build.tcl $design)"
        lappend failed $design
        continue
    }
    set out [file join $repo results vivado $design]
    if {[catch {
        open_project $xpr
        foreach {stage run} {synth synth_1 impl impl_1} {
            open_run $run -name ${stage}_run
            reports $stage [file join $out $stage]
            close_design
        }
        close_project
    } msg]} {
        puts "vivado_reports.tcl: $design failed: $msg"
        catch {close_project}
        lappend failed $design
        continue
    }
    puts "vivado_reports.tcl: $design -> $out/synth, $out/impl"
}
if {[llength $failed]} { puts "vivado_reports.tcl: FAILED for $failed"; exit 1 }
if {[llength $skipped]} { puts "vivado_reports.tcl: [llength $skipped] report(s) skipped, see the WARNING lines" }
puts "vivado_reports.tcl: PASS ([join $designs {, }]). Next: commit results/vivado, then make report."
exit 0
