# build.tcl - batch Vivado build for the Zybo Z7-20 (run on the Vivado PC).
#
#   vivado -mode batch -source fpga/build.tcl -tclargs <design> [fclk_mhz]   (from the repo root)
#
# Builds one design from scratch: a Vivado project, its block design (Zynq PS + our RTL
# over AXI-Lite), synthesis, implementation, the bitstream and the XSA for Vitis.
# Everything goes to fpga/build/<design>/ (gitignored):
#   <design>.bit, <design>.xsa   bitstream, and hardware export for Vitis
#   reports/                     timing, utilization, power, pin placement
#   build_info.txt               git commit, Vivado version, FCLK, timing summary
#   ps7_init.tcl                 PS setup for xsdb (fw/vitis/run.tcl, the JTAG fallback fpga/jtag/)
#   vivado/                      the project: open vivado/<design>.xpr in the GUI to look around
#
# Designs (pick one with -tclargs <design>):
#   smoke   (default) M3 week-1 smoke test: smoke_regs at 0x4000_0000 + LD0 blinker
#   m2      mt_top VARIANT 0: the M2 dnn_core, tenant A's layer list then B's
#   paper   mt_top VARIANT 1: the paper's partitioning (2 + 2 slices, one shared X feed)
#   ours    mt_top VARIANT 2: our partitioning (MODE register: sequential, equal, dynamic)
# m2/paper/ours: mt_top at 0x4000_0000 (4 KB, docs/regmap.md), run by fw/src/main.c.
# fclk_mhz (mt_top designs only): FCLK0, default 50 (the Zybo preset). Cycle counts do not
# depend on it; it only has to meet timing.
#
# Needs the Zybo Z7-20 board files from the Vivado Store (see fpga/README.md), and for the
# mt_top designs rtl/pkg/dnn_regs_pkg.sv (`python3 scripts/gen_regs.py`, gitignored).
# Stops with an error if the build fails or timing is not met.

set repo   [file normalize [file join [file dirname [info script]] ..]]
set design [expr {[llength $argv] ? [lindex $argv 0] : "smoke"}]
set fclk   [expr {[llength $argv] > 1 ? [lindex $argv 1] : 50}]
set part   xc7z020clg400-1
set out    [file join $repo fpga build $design]
set jobs   8

array set variant_of {m2 0 paper 1 ours 2}
set is_mt [info exists variant_of($design)]
if {$design ne "smoke" && !$is_mt} {
  error "build.tcl: unknown design '$design' (smoke, m2, paper or ours)"
}

# ---------------------------------------------------------------- board files
# Boards installed from the Vivado Store live in the user's Xilinx folder. The GUI finds
# them on its own, batch mode does not, so point Vivado there.
if {[info exists ::env(APPDATA)]} {
  set xdir [file join $::env(APPDATA) Xilinx]
} else {
  set xdir [file join $::env(HOME) .Xilinx]
}
set store [file join $xdir Vivado [version -short] xhub board_store xilinx_board_store]
set_param board.repoPaths [concat [get_param board.repoPaths] [list $store]]
set board [lindex [lsort [get_board_parts -quiet digilentinc.com:zybo-z7-20:*]] end]
if {$board eq ""} {
  error "build.tcl: Zybo Z7-20 board files not found. Install them once, from the Vivado Tcl console:\n\
    xhub::refresh_catalog \[xhub::get_xstores xilinx_board_store\]\n\
    xhub::install \[xhub::get_xitems digilentinc.com:xilinx_board_store:zybo-z7-20:1.2\]"
}

# ---------------------------------------------------------------- project + sources
create_project $design [file join $out vivado] -part $part -force
set_property board_part $board [current_project]
if {$is_mt} {
  # the RTL is the rtl/ lines of tb/mt_top/files.f: the same files the simulation checks
  if {![file exists [file join $repo rtl pkg dnn_regs_pkg.sv]]} {
    error "build.tcl: rtl/pkg/dnn_regs_pkg.sv is missing; run `python3 scripts/gen_regs.py` first"
  }
  set rtl {}
  set fh [open [file join $repo tb mt_top files.f] r]
  foreach line [split [read $fh] "\n"] {
    set line [string trim [regsub {//.*} $line ""]]
    if {[string match "rtl/*" $line]} { lappend rtl [file join $repo $line] }
  }
  close $fh
  add_files -norecurse $rtl
  set_property file_type SystemVerilog [get_files *.sv]
  add_files -norecurse [file join $repo fpga mt_top_wrap.v]
} else {
  add_files [list \
    [file join $repo fpga smoke smoke_regs.sv] \
    [file join $repo fpga smoke smoke_blink.sv]]
  add_files -fileset constrs_1 [file join $repo fpga constraints zybo_z7_20.xdc]
}
update_compile_order -fileset sources_1

# ---------------------------------------------------------------- block design
# Same steps as the GUI: Zynq + Run Block Automation (Zybo preset: DDR, UART1 at 115200,
# M_AXI_GP0 on, FCLK0 = 50 MHz), our slave as a module on M_AXI_GP0.
create_bd_design ${design}_bd
set ps7 [lindex [lsort [get_ipdefs -all xilinx.com:ip:processing_system7:*]] end]
create_bd_cell -type ip -vlnv $ps7 processing_system7_0
apply_bd_automation -rule xilinx.com:bd_rule:processing_system7 \
  -config {make_external "FIXED_IO, DDR" apply_board_preset "1" Master "Disable" Slave "Disable"} \
  [get_bd_cells processing_system7_0]

if {$is_mt} {
  set_property CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ $fclk [get_bd_cells processing_system7_0]
  # mt_top_wrap: plain-Verilog shell (mt_top imports a package in its header)
  create_bd_cell -type module -reference mt_top_wrap dut_0
  set_property CONFIG.VARIANT $variant_of($design) [get_bd_cells dut_0]
} else {
  create_bd_cell -type module -reference smoke_regs dut_0
}
set slave [lindex [get_bd_intf_pins -of_objects [get_bd_cells dut_0] -filter {MODE == Slave}] 0]
apply_bd_automation -rule xilinx.com:bd_rule:axi4 \
  -config [list Clk_master {Auto} Clk_slave {Auto} Clk_xbar {Auto} Master {/processing_system7_0/M_AXI_GP0} \
                Slave "/dut_0/[get_property NAME $slave]" ddr_seg {Auto} intc_ip {New AXI Interconnect} master_apm {0}] \
  $slave
# automation can't tell which clock rst_n belongs to, so wire it by hand
set rst [get_bd_pins -of_objects [get_bd_cells -filter {VLNV =~ *proc_sys_reset*}] -filter {NAME == peripheral_aresetn}]
# mt_top_wrap's interface attributes let the automation wire rst_n itself; smoke_regs needs it by hand
if {[llength [get_bd_nets -quiet -of_objects [get_bd_pins dut_0/rst_n]]] == 0} {
  connect_bd_net $rst [get_bd_pins dut_0/rst_n]
}

if {!$is_mt} {
  create_bd_cell -type module -reference smoke_blink smoke_blink_0
  connect_bd_net [get_bd_pins dut_0/led_reg] [get_bd_pins smoke_blink_0/led_reg]
  # board pins (names match fpga/constraints/zybo_z7_20.xdc)
  create_bd_port -dir I -from 3 -to 0 sw
  create_bd_port -dir I -from 3 -to 0 btn
  create_bd_port -dir O -from 3 -to 0 led
  create_bd_port -dir I sysclk
  connect_bd_net [get_bd_ports sw]     [get_bd_pins dut_0/sw]
  connect_bd_net [get_bd_ports btn]    [get_bd_pins dut_0/btn]
  connect_bd_net [get_bd_ports led]    [get_bd_pins smoke_blink_0/led]
  connect_bd_net [get_bd_ports sysclk] [get_bd_pins smoke_blink_0/sysclk]
}

# our slave at 0x4000_0000, 4 KB (the Arm app uses this address)
set seg [get_bd_addr_segs -of_objects [get_bd_addr_spaces processing_system7_0/Data] -filter {NAME =~ *dut_0*}]
set_property offset 0x40000000 $seg
set_property range 4K $seg

validate_bd_design
regenerate_bd_layout
save_bd_design

set bd [get_files ${design}_bd.bd]
add_files -norecurse [make_wrapper -files $bd -top]
set top ${design}_bd_wrapper
set_property top $top [current_fileset]
update_compile_order -fileset sources_1

# ---------------------------------------------------------------- synth + impl + bitstream
launch_runs impl_1 -to_step write_bitstream -jobs $jobs
wait_on_run impl_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} { error "build.tcl: synthesis failed (see $out/vivado)" }
if {[get_property PROGRESS [get_runs impl_1]]  ne "100%"} { error "build.tcl: implementation failed (see $out/vivado)" }

# ---------------------------------------------------------------- outputs
set run [get_property DIRECTORY [get_runs impl_1]]
file copy -force [file join $run $top.bit] [file join $out $design.bit]
write_hw_platform -fixed -include_bit -force [file join $out $design.xsa]

# ps7_init.tcl (PS clocks, DDR, PS-PL level shifters) from the Zynq IP's output products, so
# xsdb can start the PS without a Vitis platform (fw/vitis/run.tcl, fpga/jtag/<design>.tcl)
proc find_file {dir name} {
  foreach f [glob -nocomplain -directory $dir -types f $name] { return $f }
  foreach d [glob -nocomplain -directory $dir -types d *] {
    set f [find_file $d $name]
    if {$f ne ""} { return $f }
  }
  return ""
}
set ps7_init [find_file [file join $out vivado] ps7_init.tcl]
if {$ps7_init eq ""} { error "build.tcl: ps7_init.tcl not found under $out/vivado" }
file copy -force $ps7_init [file join $out ps7_init.tcl]

file mkdir [file join $out reports]
foreach {src dst} {timing_summary_routed timing utilization_placed utilization power_routed power io_placed pins} {
  file copy -force [file join $run ${top}_$src.rpt] [file join $out reports $dst.rpt]
}

if {[catch {exec git -C $repo rev-parse --short HEAD} commit]} { set commit unknown }
if {$commit ne "unknown" && ![catch {exec git -C $repo status --porcelain} changes] && $changes ne ""} {
  append commit "-dirty"
}
set wns [get_property STATS.WNS [get_runs impl_1]]
set whs [get_property STATS.WHS [get_runs impl_1]]
set f [open [file join $out build_info.txt] w]
puts $f "design  $design"
if {$is_mt} { puts $f "variant $variant_of($design)" }
puts $f "commit  $commit"
puts $f "vivado  [version -short]"
puts $f "board   $board"
puts $f "fclk    [expr {$is_mt ? $fclk : 50}] MHz"
puts $f "date    [clock format [clock seconds] -format {%Y-%m-%d %H:%M}]"
puts $f "WNS     $wns ns (setup)"
puts $f "WHS     $whs ns (hold)"
close $f

if {$wns < 0 || $whs < 0} { error "build.tcl: timing NOT met (WNS $wns, WHS $whs), see $out/reports/timing.rpt" }
puts "build.tcl: PASS $design commit=$commit WNS=$wns WHS=$whs -> $out/$design.bit, $design.xsa"
