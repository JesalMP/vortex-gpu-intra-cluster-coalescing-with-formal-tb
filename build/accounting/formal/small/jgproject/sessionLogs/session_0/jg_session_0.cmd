# ----------------------------------------
# Jasper Version Info
# tool      : Jasper 2024.09
# platform  : Linux 4.18.0-553.191.1.el8_10.x86_64
# version   : 2024.09 FCS 64 bits
# build date: 2024.09.26 14:35:17 UTC
# ----------------------------------------
# started   : 2026-12-07 18:50:49 CST
# hostname  : n01-zeus.olympus.ece.tamu.edu.(none)
# pid       : 1010123
# arguments : '-label' 'session_0' '-console' '//127.0.0.1:40469' '-nowindow' '-style' 'windows' '-exitonerror' '-data' 'AAABQHicVU/bDcIwEHOR+GOVUMQfUpdgAtSWUEAprdIH/MF4jMEmwTGqRCNF53Ns5y4BkD1DCNBJPr+KLMH8xH4xZ/avWQWWk3mSRMMKBgVy9ChxZv9GytqghiWq4Pl2REd81bXEORxaeSzRFjts+DbS5cU9mFlRMbBecCMXUwx/cOQ6abz6Rlkxs5SyInsn6jmDwUmJtTSGXMFf/rmUaKDrwLlyZrTKXWsXpw2/j2svlw==' '-proj' '/home/grads/j/jesalpatel290/vortex-gpu-intra-cluster-coalescing-with-formal-tb/build/accounting/formal/small/jgproject/sessionLogs/session_0' '-init' '-hidden' '/home/grads/j/jesalpatel290/vortex-gpu-intra-cluster-coalescing-with-formal-tb/build/accounting/formal/small/jgproject/.tmp/.initCmds.tcl' '/home/grads/j/jesalpatel290/vortex-gpu-intra-cluster-coalescing-with-formal-tb/formal/run_jasper.tcl' '-hidden' '/home/grads/j/jesalpatel290/vortex-gpu-intra-cluster-coalescing-with-formal-tb/build/accounting/formal/small/jgproject/.tmp/.postCmds.tcl'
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
if {![file isfile [file join $icc rtl icc_read_coalescer.sv]] ||
    ![file isfile [file join $here icc_formal_scoreboard.sv]]} {
    error "ICC source files not found under '$icc'. Set ICC_ROOT to the directory containing rtl/ and formal/, or run make formal from that directory."
}

set profile small
if {[info exists ::env(ICC_PROFILE)]} { set profile $::env(ICC_PROFILE) }

set top icc_core_formal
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
    vortex {
        set top icc_vortex_formal
    }
    vortex-odd {
        set top icc_vortex_formal
        set params {NUM_INPUTS 3 ENTRIES 3 READERS_PER_ENTRY 3 BYPASS_ENTRIES 2}
    }
    vortex-wide {
        set top icc_vortex_formal
        set params {DATA_BYTES 64 LINE_ADDR_W 26}
    }
    default {
        error "Unknown ICC_PROFILE '$profile': use min, small, odd, rtl, vortex, vortex-odd, or vortex-wide"
    }
}

set sources [list [file join $icc rtl icc_read_coalescer.sv] [file join $here icc_formal_scoreboard.sv]]
# Disable simulation-only $fatal blocks. SVA and the peer model provide the checks.
set flags [list +define+SYNTHESIS]
if {$top eq "icc_vortex_formal"} {
    set vortex [file join [file dirname $icc] vortex-gpu]
    if {[info exists ::env(VORTEX_DIR)] && $::env(VORTEX_DIR) ne ""} {
        set vortex [file normalize [file join $icc $::env(VORTEX_DIR)]]
    }
    set vrtl [file join $vortex hw rtl]
    set gen [file join $vortex ci gen_config.py]
    set headers [file join [pwd] vortex_headers]
    set python python3
    if {[info exists ::env(PYTHON3)]} { set python $::env(PYTHON3) }
    if {![file isfile $gen] || ![file isfile [file join $vrtl mem VX_mem_bus_if.sv]]} {
        error "Vortex source tree not found at '$vortex'; set VORTEX_DIR to its root"
    }
    file mkdir $headers
    exec $python $gen --config [file join $vortex VX_config.toml] --format verilog \
        --xlen 32 --output [file join $headers VX_config.vh]
    exec $python $gen --config [file join $vortex VX_types.toml] --format verilog --resolved \
        --xlen 32 --output [file join $headers VX_types.vh]
    lappend flags +define+VX_CFG_XLEN=32 +incdir+$headers +incdir+$vrtl
    set sources [concat [list [file join $vrtl VX_gpu_pkg.sv] [file join $vrtl mem VX_mem_bus_if.sv]] \
        $sources [list [file join $icc rtl icc_vortex_read_link.sv]]]
}
lappend sources [file join $here ${top}.sv]

set overrides {}
foreach {param value} $params { lappend overrides -parameter $param $value }
puts "ICC formal profile: $profile ($top) $params"
clear -all
analyze -sv12 {*}$flags {*}$sources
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
exit -force
