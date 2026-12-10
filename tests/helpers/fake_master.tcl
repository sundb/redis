# A fake master that completes the replication handshake and then answers the
# PSYNC bulk transfer with a caller supplied length header, so that replica side
# validation of that header can be tested.
#
# Usage: tclsh fake_master.tcl PORT BULK_HEADER
#
# BULK_HEADER is sent verbatim (followed by CRLF) in place of the usual
# "$<count>" RDB preamble, e.g. "$-2".

set port [lindex $argv 0]
set bulk_header [lindex $argv 1]

# Reads and parses a command from a socket and returns it as a space-separated
# string, e.g. "replconf listening-port 6379".
proc read_command {sock} {
    set char [read $sock 1]
    switch $char {
        * {
            # With -translation binary, gets keeps the CR, so strip it.
            set numargs [string trimright [gets $sock] "\r"]
            set result {}
            for {set i 0} {$i<$numargs} {incr i} {
                read $sock 1;       # dollar sign
                set len [string trimright [gets $sock] "\r"]
                set str [read $sock $len]
                gets $sock;         # trailing \r\n
                lappend result $str
            }
            return $result
        }
        {} {
            # EOF
            return {}
        }
        default {
            set rest [gets $sock]
            return "$char$rest"
        }
    }
}

proc accept {sock host port} {
    global bulk_header

    fconfigure $sock -translation binary
    while {![eof $sock]} {
        set cmd [read_command $sock]
        if {$cmd eq {}} break

        switch -- [string toupper [lindex $cmd 0]] {
            PING {
                puts -nonewline $sock "+PONG\r\n"
            }
            PSYNC {
                # The replica closes the link as soon as it rejects the header,
                # so writing the payload is allowed to fail.
                catch {
                    puts -nonewline $sock \
                        "+FULLRESYNC 0000000000000000000000000000000000000000 0\r\n"
                    puts -nonewline $sock "$bulk_header\r\n"
                    # More payload than the replica's read buffer, so that a
                    # negative length turned into a read size would overflow it.
                    puts -nonewline $sock [string repeat A 65536]
                    flush $sock
                }
                break
            }
            default {
                puts -nonewline $sock "+OK\r\n"
            }
        }
        if {[catch {flush $sock}]} break
    }
    catch {close $sock}
}

set sockfd [socket -server accept -myaddr 127.0.0.1 $port]
after 60000 set done timeout
vwait done
close $sockfd
