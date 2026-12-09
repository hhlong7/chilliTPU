# usage: tclsh scripts/jtag_stub/run.tcl <generated.tcl> <reads-file>   (one hex value per line)
source [file join [file dirname [info script]] xsdb_stub.tcl]
set fh [open [lindex $argv 1]]; set ::stub_reads [split [string trim [read $fh]] "\n"]; close $fh
source [lindex $argv 0]
puts "stub: $::stub_writes writes, $::stub_nreads reads, [llength $::stub_reads] reads left over"
