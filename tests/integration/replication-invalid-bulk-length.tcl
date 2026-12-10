# A malicious or broken master can answer the PSYNC bulk transfer with a length
# that is negative or not a number at all. Such a length used to be stored as
# is, and on the disk based load path it was later turned into the size of a
# read into a fixed size stack buffer.

if {!$::tls} { ;# the fake master helper doesn't support TLS
start_server {tags {"repl external:skip"}} {
    set replica [srv 0 client]
    $replica config set repl-diskless-load disabled

    foreach header {{$-1} {$-2} {$abc} {$99999999999999999999}} {
        test "Replica rejects an invalid RDB bulk length from master ($header)" {
            set tclsh [info nameofexecutable]
            set port [find_available_port $::baseport $::portcount]
            set pid [exec $tclsh tests/helpers/fake_master.tcl $port $header &]

            wait_for_condition 50 50 {
                [catch {close [socket 127.0.0.1 $port]}] == 0
            } else {
                fail "Failed to start the fake master"
            }

            set loglines [count_log_lines 0]
            $replica replicaof 127.0.0.1 $port

            wait_for_log_messages 0 {"*invalid bulk length*"} $loglines 100 100

            $replica replicaof no one
            catch {exec kill -9 $pid}

            assert_equal {PONG} [$replica ping]
        }
    }

    test {Replica still syncs from a master sending a valid bulk length} {
        start_server {} {
            set master [srv 0 client]
            $master set foo bar

            $replica replicaof [srv 0 host] [srv 0 port]
            wait_for_sync $replica
            assert_equal {bar} [$replica get foo]

            $replica replicaof no one
        }
    }
}
}
