# xsdb_stub.tcl - stand-ins for xsdb's mwr/mrd, to run a generated fpga/jtag/<design>.tcl with
# plain tclsh on the Mac (make jtag-tcl, sw/py/test_tools.py). Setting ::jtag_stub makes the
# script skip the board setup and the log file. Reads return the next value from
# $::stub_reads (one per read the script makes): this proves the Tcl runs end to end and
# compares reads as intended; it does not model the RTL (fw_host +replay does that).
set ::jtag_stub 1
set ::stub_writes 0
set ::stub_nreads 0
proc mwr {args} {
  if {[lindex $args 0] ne "-force" || [llength $args] != 3} { error "stub: mwr $args" }
  incr ::stub_writes
}
proc mrd {args} {
  if {[lrange $args 0 1] ne {-force -value} || [llength $args] != 3} { error "stub: mrd $args" }
  if {![llength $::stub_reads]} { error "stub: the script read more than the recording" }
  set v [lindex $::stub_reads 0]
  set ::stub_reads [lrange $::stub_reads 1 end]
  incr ::stub_nreads
  return [list [expr {"0x$v"}]]
}
