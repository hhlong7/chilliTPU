# run.tcl - program the Zybo and run the chilliTPU app (xsdb, on the Vivado PC).
#
#   xsdb fw/vitis/run.tcl <m2|paper|ours>        (from the repo root)
#
# Start the UART logger first, in another terminal:
#   python3 scripts/uart_log.py <COMx> <design>
# Then this script: program the bitstream, initialize the PS (ps7_init from the platform),
# download the ELF from fw/vitis/build_app.py, run. The results arrive on the UART.
#
# Status: written on the Mac without xsdb; not run yet.

if {[llength $argv] != 1} { puts "usage: xsdb fw/vitis/run.tcl <m2|paper|ours>"; exit 1 }
set design [lindex $argv 0]
set repo   [file normalize [file join [file dirname [info script]] .. ..]]
set bit    [file join $repo fpga build $design $design.bit]
set ws     [file join $repo fw vitis_ws $design]
set elf    [lindex [glob -nocomplain [file join $ws chilli_$design build chilli_$design.elf]] 0]
# ps7_init.tcl: the copy build.tcl exports next to the bitstream, else the Vitis platform's
set init   [lindex [concat [glob -nocomplain [file join $repo fpga build $design ps7_init.tcl]] [lsort [glob -nocomplain \
                                         [file join $ws plat_$design * ps7_init.tcl] \
                                         [file join $ws plat_$design * * ps7_init.tcl] \
                                         [file join $ws plat_$design * * * ps7_init.tcl]]]] 0]
foreach {what path} [list bitstream $bit ELF $elf ps7_init.tcl $init] {
  if {$path eq "" || ![file exists $path]} {
    puts "run.tcl: $what not found for '$design' (build.tcl, then vitis -s fw/vitis/build_app.py $design)"
    exit 1
  }
}

connect
targets -set -nocase -filter {name =~ "APU*"}
rst -system
after 1000
fpga -file $bit
source $init
ps7_init
ps7_post_config
targets -set -nocase -filter {name =~ "*A9*#0"}
rst -processor
dow $elf
con
puts "run.tcl: $design running; results on the UART (scripts/uart_log.py)"
