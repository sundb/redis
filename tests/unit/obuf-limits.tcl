# Return the value of a numeric field of the CLIENT LIST line of the client
# with the specified name, or -1 if there is no such client.
proc obuf_client_field {name field} {
    foreach line [split [r client list] "\r\n"] {
        if {![string match "* name=$name *" $line]} continue
        if {[regexp " $field=(\[0-9\]+)" $line - val]} {return $val}
    }
    return -1
}

# Return the length of a Pub/Sub message as sent to a RESP3 client.
proc resp3_message_len {channel msg} {
    set proto ">3\r\n\$7\r\nmessage\r\n"
    append proto "\$[string length $channel]\r\n$channel\r\n"
    append proto "\$[string length $msg]\r\n$msg\r\n"
    string length $proto
}

start_server {tags {"obuf-limits external:skip logreqres:skip"}} {
    test {CONFIG SET client-output-buffer-limit} {
        set oldval [lindex [r config get client-output-buffer-limit] 1]

        catch {r config set client-output-buffer-limit "wrong number"} e
        assert_match {*Wrong*arguments*} $e

        catch {r config set client-output-buffer-limit "invalid_class 10mb 10mb 60"} e
        assert_match {*Invalid*client*class*} $e
        catch {r config set client-output-buffer-limit "master 10mb 10mb 60"} e
        assert_match {*Invalid*client*class*} $e

        catch {r config set client-output-buffer-limit "normal 10mbs 10mb 60"} e
        assert_match {*Error*hard*} $e

        catch {r config set client-output-buffer-limit "replica 10mb 10mbs 60"} e
        assert_match {*Error*soft*} $e

        catch {r config set client-output-buffer-limit "pubsub 10mb 10mb 60s"} e
        assert_match {*Error*soft_seconds*} $e

        r config set client-output-buffer-limit "normal 1mb 2mb 60 replica 3mb 4mb 70 pubsub 5mb 6mb 80"
        set res [lindex [r config get client-output-buffer-limit] 1]
        assert_equal $res "normal 1048576 2097152 60 slave 3145728 4194304 70 pubsub 5242880 6291456 80"

        r config set client-output-buffer-limit "normal 18014398509481985kb 0 0 replica 0 0 0 pubsub 0 0 0"
        set res [lindex [r config get client-output-buffer-limit] 1]
        assert_equal $res "normal 18446744073709551615 0 0 slave 0 0 0 pubsub 0 0 0"

        # Set back to the original value.
        r config set client-output-buffer-limit $oldval
    }

    test {Client output buffer hard limit is enforced} {
        r config set client-output-buffer-limit {pubsub 100000 0 0}
        set rd1 [redis_deferring_client]

        $rd1 subscribe foo
        set reply [$rd1 read]
        assert {$reply eq "subscribe foo 1"}

        set omem 0
        while 1 {
            # The larger content size ensures that client.buf gets filled more quickly,
            # allowing us to correctly observe the gradual increase of `omem`
            r publish foo [string repeat bar 50]
            set clients [split [r client list] "\r\n"]
            set c [split [lindex $clients 1] " "]
            if {![regexp {omem=([0-9]+)} $c - omem]} break
            if {$omem > 200000} break
        }
        assert {$omem >= 70000 && $omem < 200000}
        $rd1 close
    }
    
    foreach {soft_limit_time wait_for_timeout} {3 yes
                                                4 no } {
        if $wait_for_timeout {
            set test_name "Client output buffer soft limit is enforced if time is overreached"
        } else {
            set test_name "Client output buffer soft limit is not enforced too early and is enforced when no traffic"
        }

        test $test_name {
            r config set client-output-buffer-limit "pubsub 0 100000 $soft_limit_time"
            set soft_limit_time [expr $soft_limit_time*1000]
            set rd1 [redis_deferring_client]

            $rd1 client setname test_client
            set reply [$rd1 read]
            assert {$reply eq "OK"}

            $rd1 subscribe foo
            set reply [$rd1 read]
            assert {$reply eq "subscribe foo 1"}

            set omem 0
            set start_time 0
            set time_elapsed 0
            set last_under_limit_time [clock milliseconds]
            while 1 {
                r publish foo [string repeat "x" 1000]
                set clients [split [r client list] "\r\n"]
                set c [lsearch -inline $clients *name=test_client*]
                if {$start_time != 0} {
                    set time_elapsed [expr {[clock milliseconds]-$start_time}]
                    # Make sure test isn't taking too long
                    assert {$time_elapsed <= [expr $soft_limit_time+3000]}
                }
                if {$wait_for_timeout && $c == ""} {
                    # Make sure we're disconnected when we reach the soft limit
                    assert {$omem >= 100000 && $time_elapsed >= $soft_limit_time}
                    break
                } else {
                    assert {[regexp {omem=([0-9]+)} $c - omem]}
                }
                if {$omem > 100000} {
                    if {$start_time == 0} {set start_time $last_under_limit_time}
                    if {!$wait_for_timeout && $time_elapsed >= [expr $soft_limit_time-1000]} break
                    # Slow down loop when omem has reached the limit.
                    after 10
                } else {
                    # if the OS socket buffers swallowed what we previously filled, reset the start timer.
                    set start_time 0
                    set last_under_limit_time [clock milliseconds]
                }
            }

            if {!$wait_for_timeout} {
                # After we completely stopped the traffic, wait for soft limit to time out
                set timeout [expr {$soft_limit_time+1500 - ([clock milliseconds]-$start_time)}]
                wait_for_condition [expr $timeout/10] 10 {
                    [lsearch [split [r client list] "\r\n"] *name=test_client*] == -1
                } else {
                    fail "Soft limit timed out but client still connected"
                }
            }

            $rd1 close
        }
    }

    test {No response for single command if client output buffer hard limit is enforced} {
        r config set latency-tracking no
        r config set client-output-buffer-limit {normal 100000 0 0}
        # Total size of all items must be more than 100k
        set item [string repeat "x" 1000]
        for {set i 0} {$i < 150} {incr i} {
            r lpush mylist $item
        }
        set orig_mem [s used_memory]
        # Set client name and get all items
        set rd [redis_deferring_client]
        $rd client setname mybiglist
        assert {[$rd read] eq "OK"}
        $rd lrange mylist 0 -1
        $rd flush
        after 100

        # Before we read reply, redis will close this client.
        set clients [r client list]
        assert_no_match "*name=mybiglist*" $clients
        set cur_mem [s used_memory]
        # 10k just is a deviation threshold
        assert {$cur_mem < 10000 + $orig_mem}

        # Read nothing
        set fd [$rd channel]
        assert_equal {} [$rd rawread]
    }

    # Note: This test assumes that what's written with one write, will be read by redis in one read.
    # this assumption is wrong, but seem to work empirically (for now)
    test {No response for multi commands in pipeline if client output buffer limit is enforced} {
        r config set client-output-buffer-limit {normal 100000 0 0}
        set value [string repeat "x" 10000]
        r set bigkey $value
        set rd [redis_deferring_client]
        $rd client setname multicommands
        assert_equal "OK" [$rd read]

        set server_pid [s process_id]
        # Pause the server, so that the client's write will be buffered
        pause_process $server_pid

        # Create a pipeline of commands that will be processed in one socket read.
        # It is important to use one write, in TLS mode independent writes seem
        # to wait for response from the server.
        # Total size should be less than OS socket buffer, redis can
        # execute all commands in this pipeline when it wakes up.
        set buf ""
        for {set i 0} {$i < 15} {incr i} {
            append buf "set $i $i\r\n"
            append buf "get $i\r\n"
            append buf "del $i\r\n"
            # One bigkey is 10k, total response size must be more than 100k
            append buf "get bigkey\r\n"
        }
        $rd write $buf
        $rd flush

        # Resume the server to process the pipeline in one go
        resume_process $server_pid
        # Make sure the pipeline of commands is processed
        wait_for_condition 100 10 {
            [expr {[regexp {calls=(\d+)} [cmdrstat get r] -> calls] ? $calls : 0}] >= 5
        } else {
            fail "the pipeline of commands commands is not processed"
        }

        # Redis must wake up if it can send reply
        assert_equal "PONG" [r ping]
        set clients [r client list]
        assert_no_match "*name=multicommands*" $clients
        assert_equal {} [$rd rawread]
    }

    test {Execute transactions completely even if client output buffer limit is enforced} {
        r config set client-output-buffer-limit {normal 100000 0 0}
        # Total size of all items must be more than 100k
        set item [string repeat "x" 1000]
        for {set i 0} {$i < 150} {incr i} {
            r lpush mylist2 $item
        }

        # Output buffer limit is enforced during executing transaction
        r client setname transactionclient
        r set k1 v1
        r multi
        r set k2 v2
        r get k2
        r lrange mylist2 0 -1
        r set k3 v3
        r del k1
        catch {[r exec]} e
        assert_match "*I/O error*" $e
        reconnect
        set clients [r client list]
        assert_no_match "*name=transactionclient*" $clients

        # Transactions should be executed completely
        assert_equal {} [r get k1]
        assert_equal "v2" [r get k2]
        assert_equal "v3" [r get k3]
    }

    test "Obuf limit, HRANDFIELD with huge count stopped mid-run" {
        r config set client-output-buffer-limit {normal 1000000 0 0}
        r hset myhash a b
        catch {r hrandfield myhash -999999999} e
        assert_match "*I/O error*" $e
        reconnect
    }

    test "Obuf limit, ZRANDMEMBER with a large positive count stopped mid-run" {
        r config set client-output-buffer-limit {normal 0 0 0}
        r del myzset
        for {set i 0} {$i < 20000} {incr i 1000} {
            set args {}
            for {set j $i} {$j < $i + 1000} {incr j} { lappend args $j member:$j }
            r zadd myzset {*}$args
        }
        assert_encoding btree myzset
        set before [s client_output_buffer_limit_disconnections]
        r config set client-output-buffer-limit {normal 65536 0 0}
        # A sampling walk abandoned for a closing client must neither assert
        # nor leak. Replies to a closing client are dropped, so this does not
        # tell the early stop apart from a full walk.
        catch {r zrandmember myzset 15000 withscores} e
        assert_match "*I/O error*" $e
        reconnect
        assert_equal [expr {$before + 1}] [s client_output_buffer_limit_disconnections]
        r config set client-output-buffer-limit {normal 0 0 0}
        assert_equal 15000 [llength [r zrandmember myzset 15000]]
        r del myzset
    }

    test "Obuf limit, KEYS stopped mid-run" {
        r config set client-output-buffer-limit {normal 100000 0 0}
        populate 1000 "long-key-name-prefix-of-100-chars-------------------------------------------------------------------"
        catch {r keys *} e
        assert_match "*I/O error*" $e
        reconnect
    }

    test "zero-copy referenced reply bytes are reflected in memory stats" {
        r flushdb
        r config set client-output-buffer-limit {normal 0 0 0}
        # Use a value large enough to trigger copy avoidance
        set val_size 100000
        r set bigkey [string repeat v $val_size]

        # Use MULTI/EXEC so all observers see the zero-copy ref before it is sent.
        r client setname refmem_test
        r multi
        r get bigkey      ;# adds zero-copy ref to output buffer
        r client list     ;# per-client omem / omem-shared / omem-unshared / tot-mem
        r info memory     ;# global mem_clients_normal_shared / mem_clients_normal_unshared
        r memory stats    ;# clients.normal.shared and clients.normal.unshared
        set res [r exec]
        
        # omem-shared tracks total shared reply bytes, key is still alive so omem-unshared must be 0.
        set clients [split [string trim [lindex $res 1]] "\r\n"]
        set c [lsearch -inline $clients *name=refmem_test*]
        regexp {omem-shared=([0-9]+)} $c - omem_shared
        regexp {omem-unshared=([0-9]+)} $c - omem_unshared
        assert {$omem_shared >= $val_size}
        assert_equal 0 $omem_unshared

        # mem_clients_normal_shared is updated incrementally, so it doesn't reflect the reply yet;
        # normal.unshared is 0 since the key is still in keyspace
        set info_mem [lindex $res 2]
        assert_equal 0 [getInfoProperty $info_mem mem_clients_normal_unshared]
        set mem_stats [lindex $res 3]
        assert_equal 0 [dict get $mem_stats clients.normal.unshared] ;# key still in keyspace

        # After the reply is fully sent, the global counter must return to 0
        wait_for_condition 50 10 {
            [s mem_clients_normal_shared] == 0
        } else {
            fail "mem_clients_normal_shared did not return to 0 after reply was sent"
        }
    }

    test "shared reply bytes are tracked as unshared after the key is deleted" {
        r flushdb
        r config set client-output-buffer-limit {normal 0 0 0}

        set rr [redis_deferring_client]
        $rr client setname test_client
        $rr flush

        # Repeatedly SET/GET/DEL a big key on a deferred client and poll CLIENT LIST
        # until omem-unshared on test_client reflects the referenced bytes.
        set val_size 100000
        set deadline [expr {[clock milliseconds] + 5000}]
        while {true} {
            r set k [string repeat v $val_size]
            $rr get k
            $rr del k
            $rr flush
            after 10

            set clients [split [r client list] "\r\n"]
            set c [lsearch -inline $clients *name=test_client*]
            regexp {omem-shared=([0-9]+)} $c - omem_shared
            regexp {omem-unshared=([0-9]+)} $c - omem_unshared
            if {$omem_unshared >= $val_size} {
                assert_morethan_equal $omem_shared $omem_unshared
                break
            }

            if {[clock milliseconds] > $deadline} {
                fail "timed out waiting for omem-unshared to reflect unshared bytes"
            }
        }

        $rr close
    }

    # The tests below are about RESP3 clients, that receive on the same
    # connection both command replies and push data: the push data is checked
    # against the pubsub limits and everything else against the normal limits.

    test {RESP3 subscriber is not disconnected by the pubsub limit because of command replies} {
        r flushdb
        r config set client-output-buffer-limit {normal 0 0 0 pubsub 100000 0 0}
        r set bigkey [string repeat x 1000000]
        set msg [string repeat m 1000]
        set msglen [resp3_message_len foo $msg]

        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname resp3-replies
        $rd read
        $rd subscribe foo
        assert_equal {subscribe foo 1} [$rd read]

        # Replies way bigger than the pubsub limit pile up in the output
        # buffer. The last command is a PUBLISH to the client itself, whose
        # push is postponed after the reply of the command.
        for {set i 0} {$i < 20} {incr i} {
            $rd get bigkey
        }
        $rd publish foo $msg
        $rd flush
        wait_for_condition 100 50 {
            [obuf_client_field resp3-replies omem-push] == $msglen
        } else {
            fail "push data was not accounted: [obuf_client_field resp3-replies omem-push]"
        }
        assert_morethan [obuf_client_field resp3-replies omem] 5000000

        # Push data queued behind the replies is accounted byte by byte.
        for {set i 0} {$i < 3} {incr i} {
            r publish foo $msg
        }
        assert_equal [expr {4 * $msglen}] [obuf_client_field resp3-replies omem-push]

        # The client is still there and gets everything, in order.
        for {set i 0} {$i < 20} {incr i} {
            assert_equal 1000000 [string length [$rd read]]
        }
        assert_equal 1 [$rd read]
        for {set i 0} {$i < 4} {incr i} {
            assert_equal [list message foo $msg] [$rd read]
        }
        wait_for_condition 100 10 {
            [obuf_client_field resp3-replies omem-push] == 0 &&
            [obuf_client_field resp3-replies omem] == 0
        } else {
            fail "push data was not released after it was sent"
        }
        $rd close
        r del bigkey
    }

    test {RESP3 subscriber is disconnected by the pubsub hard limit because of push data} {
        r config set client-output-buffer-limit {normal 0 0 0 pubsub 100000 0 0}
        set total [s client_output_buffer_limit_disconnections]
        set push [s client_push_output_buffer_limit_disconnections]

        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname resp3-hard
        $rd read
        $rd subscribe foo
        $rd read

        set max_push 0
        for {set i 0} {$i < 1000000} {incr i} {
            r publish foo [string repeat bar 50]
            set omem_push [obuf_client_field resp3-hard omem-push]
            if {$omem_push == -1} break
            if {$omem_push > $max_push} {set max_push $omem_push}
        }
        assert_equal -1 [obuf_client_field resp3-hard omem-push]
        # The limits are checked when a block is added to the reply list, so
        # the push data can exceed the limit by at most one block.
        assert {$max_push >= 70000 && $max_push < 150000}
        assert_equal [expr {$total + 1}] [s client_output_buffer_limit_disconnections]
        assert_equal [expr {$push + 1}] [s client_push_output_buffer_limit_disconnections]
        $rd close
    }

    test {RESP3 client side caching invalidations are checked against the pubsub limit} {
        r flushdb
        r config set client-output-buffer-limit {normal 0 0 0 pubsub 100000 0 0}
        set push [s client_push_output_buffer_limit_disconnections]

        # The client is not subscribed to anything, so it is a normal client.
        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname resp3-csc
        $rd read
        $rd client tracking on bcast
        assert_equal OK [$rd read]

        set prefix [string repeat k 1000]
        set disconnected 0
        for {set i 0} {$i < 50000 && !$disconnected} {incr i} {
            r set $prefix$i 1
            if {$i % 100 == 0 && [obuf_client_field resp3-csc omem-push] == -1} {
                set disconnected 1
            }
        }
        assert_equal 1 $disconnected
        assert_equal [expr {$push + 1}] [s client_push_output_buffer_limit_disconnections]
        $rd close
        r flushdb
    }

    test {RESP3 subscriber replies are checked against the normal limit} {
        r flushdb
        r config set client-output-buffer-limit {normal 100000 0 0 pubsub 0 0 0}
        r set bigkey [string repeat x 1000000]
        set total [s client_output_buffer_limit_disconnections]
        set push [s client_push_output_buffer_limit_disconnections]

        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname resp3-normal
        $rd read
        $rd subscribe foo
        $rd read

        for {set i 0} {$i < 20} {incr i} {
            $rd get bigkey
        }
        $rd flush
        wait_for_condition 100 50 {
            [obuf_client_field resp3-normal omem] == -1
        } else {
            fail "client was not disconnected by the normal limit"
        }
        assert_equal [expr {$total + 1}] [s client_output_buffer_limit_disconnections]
        assert_equal $push [s client_push_output_buffer_limit_disconnections]
        $rd close
        r del bigkey
    }

    test {RESP3 push data is not checked against the normal limit} {
        r config set client-output-buffer-limit {normal 1mb 0 0 pubsub 0 0 0}
        set total [s client_output_buffer_limit_disconnections]

        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname resp3-push
        $rd read
        $rd subscribe foo
        $rd read

        set msg [string repeat x 100000]
        for {set i 0} {$i < 1000} {incr i} {
            r publish foo $msg
            if {[obuf_client_field resp3-push omem-push] > 5000000} break
        }
        set omem [obuf_client_field resp3-push omem]
        set omem_push [obuf_client_field resp3-push omem-push]
        assert_morethan $omem_push 5000000
        assert_morethan_equal $omem $omem_push
        assert_equal $total [s client_output_buffer_limit_disconnections]
        $rd close
    }

    test {RESP3 subscriber is disconnected by the pubsub soft limit because of push data} {
        r config set client-output-buffer-limit {normal 0 0 0 pubsub 0 100000 1}
        set push [s client_push_output_buffer_limit_disconnections]

        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname resp3-soft
        $rd read
        $rd subscribe foo
        $rd read

        set start [clock milliseconds]
        set reached 0
        set omem_push 0
        while {$omem_push != -1} {
            r publish foo [string repeat x 1000]
            set omem_push [obuf_client_field resp3-soft omem-push]
            if {$omem_push > 100000} {
                if {!$reached} {set reached [clock milliseconds]}
                after 10
            }
            assert_lessthan [expr {[clock milliseconds] - $start}] 30000
        }
        # The limit was reached for a while before the client was closed.
        assert_morethan $reached 0
        assert_morethan [expr {[clock milliseconds] - $reached}] 500
        assert_equal [expr {$push + 1}] [s client_push_output_buffer_limit_disconnections]
        $rd close
    }

    foreach resp {2 3} {
        test "Soft limit is not reached if the output buffer was drained in the meantime (RESP$resp)" {
            r config set client-output-buffer-limit {normal 0 0 0 pubsub 0 100000 1}
            set total [s client_output_buffer_limit_disconnections]

            set rd [redis_deferring_client]
            $rd hello $resp
            $rd read
            $rd client setname drained
            $rd read
            $rd subscribe foo
            $rd read

            # The first message is over the soft limit, but the client reads it
            # immediately. When the second one arrives, more than the soft limit
            # seconds later, the limit was not reached continuously.
            set msg [string repeat x 200000]
            for {set i 0} {$i < 2} {incr i} {
                r publish foo $msg
                assert_equal [list message foo $msg] [$rd read]
                wait_for_condition 100 10 {
                    [obuf_client_field drained omem] == 0
                } else {
                    fail "output buffer was not drained"
                }
                if {$i == 0} {after 2500}
            }
            assert_equal 0 [obuf_client_field drained omem-push]
            assert_equal $total [s client_output_buffer_limit_disconnections]
            $rd close
        }
    }

    test {RESP2 subscriber is still checked as a whole against the pubsub limit} {
        r config set client-output-buffer-limit {normal 0 0 0 pubsub 100000 0 0}
        set total [s client_output_buffer_limit_disconnections]
        set push [s client_push_output_buffer_limit_disconnections]

        set rd [redis_deferring_client]
        $rd client setname resp2-sub
        $rd read
        $rd subscribe foo
        $rd read

        # Pub/Sub messages are push data in RESP2 as well, and are reported as
        # such, but there is no separate limit for them.
        set max_push 0
        for {set i 0} {$i < 1000000} {incr i} {
            r publish foo [string repeat bar 50]
            set omem_push [obuf_client_field resp2-sub omem-push]
            if {$omem_push == -1} break
            if {$omem_push > $max_push} {set max_push $omem_push}
        }
        assert_equal -1 [obuf_client_field resp2-sub omem-push]
        assert_morethan $max_push 0
        assert_equal [expr {$total + 1}] [s client_output_buffer_limit_disconnections]
        assert_equal $push [s client_push_output_buffer_limit_disconnections]
        $rd close
    }
}
