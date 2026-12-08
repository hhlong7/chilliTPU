# build.tcl - batch Vivado build for the Zybo Z7-20 (run on the Vivado PC).
#
#   vivado -mode batch -source fpga/build.tcl            (from the repo root)
#
# Builds one design from scratch: a Vivado project, its block design (Zynq PS + our RTL
# over AXI-Lite), synthesis, implementation, the bitstream and the XSA for Vitis.
# Everything goes to fpga/build/<design>/ (gitignored):
#   <design>.bit, <design>.xsa   bitstream, and hardware export for Vitis
#   reports/                     timing, utilization, power, pin placement
#   build_info.txt               git commit, Vivado version, timing summary
#   vivado/                      the project: open vivado/<design>.xpr in the GUI to look around
#
# Designs (pick one with -tclargs <design>):
#   smoke   (default) M3 week-1 smoke test: smoke_regs at 0x4000_0000 + LD0 blinker
#   (dnn_top comes later and replaces smoke_regs)
#
# Needs the Zybo Z7-20 board files from the Vivado Store (see fpga/README.md).
# Stops with an error if the build fails or timing is not met.

set repo   [file normalize [file join [file dirname [info script]] ..]]
set design [expr {[llength $argv] ? [lindex $argv 0] : "smoke"}]
set part   xc7z020clg400-1
set out    [file join $repo fpga build $design]
set jobs   8

if {$design ne "smoke"} { error "build.tcl: unknown design '$design' (only 'smoke' so far)" }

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
add_files [list \
  [file join $repo fpga smoke smoke_regs.sv] \
  [file join $repo fpga smoke smoke_blink.sv]]
add_files -fileset constrs_1 [file join $repo fpga constraints zybo_z7_20.xdc]
update_compile_order -fileset sources_1

# ---------------------------------------------------------------- block design
# Same steps as the GUI: Zynq + Run Block Automation (Zybo preset: DDR, UART1 at 115200,
# M_AXI_GP0 on, FCLK0 = 50 MHz), smoke_regs as a module on M_AXI_GP0, smoke_blink on the
# 125 MHz board clock. Vivado warns that a SystemVerilog module reference is "not fully
# supported"; it works for plain ports like these.
create_bd_design smoke_bd
set ps7 [lindex [lsort [get_ipdefs -all xilinx.com:ip:processing_system7:*]] end]
create_bd_cell -type ip -vlnv $ps7 processing_system7_0
apply_bd_automation -rule xilinx.com:bd_rule:processing_system7 \
  -config {make_external "FIXED_IO, DDR" apply_board_preset "1" Master "Disable" Slave "Disable"} \
  [get_bd_cells processing_system7_0]

create_bd_cell -type module -reference smoke_regs smoke_regs_0
apply_bd_automation -rule xilinx.com:bd_rule:axi4 \
  -config {Clk_master {Auto} Clk_slave {Auto} Clk_xbar {Auto} Master {/processing_system7_0/M_AXI_GP0} Slave {/smoke_regs_0/s_axi} ddr_seg {Auto} intc_ip {New AXI Interconnect} master_apm {0}} \
  [get_bd_intf_pins smoke_regs_0/s_axi]
# automation can't tell which clock rst_n belongs to, so wire it by hand
connect_bd_net [get_bd_pins rst_ps7_0_50M/peripheral_aresetn] [get_bd_pins smoke_regs_0/rst_n]

create_bd_cell -type module -reference smoke_blink smoke_blink_0
connect_bd_net [get_bd_pins smoke_regs_0/led_reg] [get_bd_pins smoke_blink_0/led_reg]

# board pins (names match fpga/constraints/zybo_z7_20.xdc)
create_bd_port -dir I -from 3 -to 0 sw
create_bd_port -dir I -from 3 -to 0 btn
create_bd_port -dir O -from 3 -to 0 led
create_bd_port -dir I sysclk
connect_bd_net [get_bd_ports sw]     [get_bd_pins smoke_regs_0/sw]
connect_bd_net [get_bd_ports btn]    [get_bd_pins smoke_regs_0/btn]
connect_bd_net [get_bd_ports led]    [get_bd_pins smoke_blink_0/led]
connect_bd_net [get_bd_ports sysclk] [get_bd_pins smoke_blink_0/sysclk]

# smoke_regs at 0x4000_0000, 4 KB (the Arm app uses this address)
set seg [get_bd_addr_segs processing_system7_0/Data/SEG_smoke_regs_0_reg0]
set_property offset 0x40000000 $seg
set_property range 4K $seg

validate_bd_design
regenerate_bd_layout
save_bd_design

set bd [get_files smoke_bd.bd]
add_files -norecurse [make_wrapper -files $bd -top]
set_property top smoke_bd_wrapper [current_fileset]
update_compile_order -fileset sources_1

# ---------------------------------------------------------------- synth + impl + bitstream
launch_runs impl_1 -to_step write_bitstream -jobs $jobs
wait_on_run impl_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} { error "build.tcl: synthesis failed (see $out/vivado)" }
if {[get_property PROGRESS [get_runs impl_1]]  ne "100%"} { error "build.tcl: implementation failed (see $out/vivado)" }

# ---------------------------------------------------------------- outputs
set run  [get_property DIRECTORY [get_runs impl_1]]
set top  smoke_bd_wrapper
file copy -force [file join $run $top.bit] [file join $out $design.bit]
write_hw_platform -fixed -include_bit -force [file join $out $design.xsa]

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
puts $f "commit  $commit"
puts $f "vivado  [version -short]"
puts $f "board   $board"
puts $f "date    [clock format [clock seconds] -format {%Y-%m-%d %H:%M}]"
puts $f "WNS     $wns ns (setup)"
puts $f "WHS     $whs ns (hold)"
close $f

if {$wns < 0 || $whs < 0} { error "build.tcl: timing NOT met (WNS $wns, WHS $whs), see $out/reports/timing.rpt" }
puts "build.tcl: PASS $design commit=$commit WNS=$wns WHS=$whs -> $out/$design.bit, $design.xsa"