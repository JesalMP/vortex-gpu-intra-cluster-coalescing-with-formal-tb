# ICC_PROFILE selects a proof configuration. Run from a dedicated project directory.
# Jasper can execute startup Tcl with an empty [info script]. Make passes the
# source root explicitly because Jasper's working directory is the build directory.
if {[info exists ::env(ICC_ROOT)] && $::env(ICC_ROOT) ne ""} {
    set icc [file normalize $::env(ICC_ROOT)]
} elseif {[info script] ne ""} {
    set icc [file dirname [file dirname [file normalize [info script]]]]
} else {
    set icc [pwd]
}
set here [file join $icc formal]
set top icc_core_formal
set sources [list [file join $icc rtl icc_read_coalescer.sv] \
                  [file join $here icc_formal_scoreboard.sv] \
                  [file join $here ${top}.sv]]
foreach source $sources {
    if {![file isfile $source]} {
        error "ICC source file '$source' is missing. Set ICC_ROOT to the directory containing rtl/ and formal/, or run make formal from that directory."
    }
}

set profile small
if {[info exists ::env(ICC_PROFILE)]} { set profile $::env(ICC_PROFILE) }

set params {}
switch -- $profile {
    min {
        set params {ENTRIES 1 READERS_PER_ENTRY 1 BYPASS_ENTRIES 1}
    }
    small {}
    odd {
        set params {ENTRIES 3 READERS_PER_ENTRY 3 BYPASS_ENTRIES 2}
    }
    rtl {
        set params {ENTRIES 8 READERS_PER_ENTRY 4 BYPASS_ENTRIES 8 LINE_ADDR_W 32 DATA_W 512
                    ATTR_W 4 SRC_W 2 TAG_W 8 COUNTER_W 32}
    }
    default {
        error "Unknown ICC_PROFILE '$profile'. Choose min, small, odd, or rtl."
    }
}

set overrides {}
foreach {param value} $params { lappend overrides -parameter $param $value }
puts "ICC formal profile: $profile ($top) $params"
clear -all
# Disable simulation-only $fatal blocks. SVA and the peer model provide the checks.
analyze -sv12 +define+SYNTHESIS {*}$sources
elaborate -top $top -disable_auto_bbox {*}$overrides
clock clk
reset -expression {reset}

# ICC_SETUP_ONLY=1 loads the design for interactive property debugging.
if {[info exists ::env(ICC_SETUP_ONLY)] && $::env(ICC_SETUP_ONLY) eq "1"} { return }
set limit 15m
if {[info exists ::env(ICC_PROVE_LIMIT)]} { set limit $::env(ICC_PROVE_LIMIT) }
set_prove_time_limit $limit
if {[info exists ::env(ICC_PROVE_PROPERTY)] && $::env(ICC_PROVE_PROPERTY) ne ""} {
    puts "ICC formal target: $::env(ICC_PROVE_PROPERTY)"
    prove -property [list $::env(ICC_PROVE_PROPERTY)]
} else {
    prove -all
}
report -results -force -file [file join [pwd] icc_${profile}.rpt]
foreach property [get_property_list -include {type assert status undetermined}] {
    puts "ICC undetermined assertion: $property"
}
