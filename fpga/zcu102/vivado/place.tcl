# OpenNPU placement. Apply CDC and reset constraints before optimization.
# User clock uncertainties below are temporary implementation margins.
if {[llength $argv] < 11 || [llength $argv] > 15} {
    error "Usage: place.tcl <synth_dcp> <cdc_xdc> <out_dir> <threads> <place_dir> <pre_setup_ns> <route_setup_ns> <fast_hold_ns> <shell_hold_ns> <inter_hold_ns> <route_dir> [full|preflight] [relaxed_mfe_vpu|free_compute|wide_mpe_sep_mfe|three_regions] [exp_fast_ns] [exp_shell_ns]"
}
lassign $argv synth_dcp cdc_xdc out threads place_dir pre_setup_ns route_setup_ns fast_hold_ns shell_hold_ns inter_hold_ns route_dir run_mode fp_mode exp_fast_ns exp_shell_ns
if {$run_mode eq ""} { set run_mode "full" }
if {$fp_mode eq ""} { set fp_mode "relaxed_mfe_vpu" }
if {$run_mode ne "full" && $run_mode ne "preflight"} {
    error "Invalid run_mode '$run_mode': expected 'full' or 'preflight'"
}
if {$fp_mode ni {relaxed_mfe_vpu free_compute wide_mpe_sep_mfe three_regions}} {
    error "Invalid fp_mode '$fp_mode': expected relaxed_mfe_vpu, free_compute, wide_mpe_sep_mfe, or three_regions"
}
if {[version -short] ne "2019.1"} { puts "Porting the 2019.1 flow to Vivado [version -short]. Review all reports before deployment." }
set_param general.maxThreads $threads

proc opennpu_stage {name} {
    global out
    set f [open [file join $out stage.txt] w]
    puts $f $name
    close $f
}
proc _opennpu_wns {} {
    set p [get_timing_paths -max_paths 1 -setup -quiet]
    if {[llength $p] == 0} { error "Empty setup timing paths" }
    return [get_property SLACK $p]
}
proc _opennpu_whs {} {
    set p [get_timing_paths -max_paths 1 -hold -quiet]
    if {[llength $p] == 0} { error "Empty hold timing paths" }
    return [get_property SLACK $p]
}
proc opennpu_check_periods {fast shell expected_fast expected_shell} {
    set fp [get_property PERIOD $fast]
    set sp [get_property PERIOD $shell]
    if {abs($fp - $expected_fast) > 0.005 || abs($sp - $expected_shell) > 0.005} {
        error "Unexpected periods: fast=${fp}ns (exp ${expected_fast}ns) shell=${sp}ns (exp ${expected_shell}ns)"
    }
    puts "VERIFIED_FAST_PERIOD=$fp"
    puts "VERIFIED_SHELL_PERIOD=$sp"
}
proc opennpu_force_control_replication {qpin_name threshold} {
    set q [get_pins -quiet [list $qpin_name]]
    if {[llength $q] != 1} { return 0 }
    set c [get_cells -quiet -of_objects $q]
    set n [get_nets -quiet -of_objects $q]
    if {[llength $c] != 1 || [llength $n] != 1} { return 0 }
    if {[get_property REF_NAME $c] ne "FDRE"} { return 0 }
    foreach key {ASYNC_REG DONT_TOUCH} {
        if {[lsearch -exact [list_property $c] $key] >= 0} {
            if {[string toupper [get_property $key $c]] in {TRUE 1 YES}} {
                puts "SKIP_PROTECTED_DRIVER=$qpin_name ($key)"
                return 0
            }
        }
    }
    set load [get_property FLAT_PIN_COUNT $n]
    if {$load > $threshold} {
        puts "FORCE_REPLICATION=$qpin_name LOAD=$load"
        phys_opt_design -force_replication_on_nets $n
        return 1
    }
    return 0
}
proc _set_clock_margins {fast_clk shell_clk setup_ns fast_hold_ns shell_hold_ns inter_hold_ns} {
    set both [list $fast_clk $shell_clk]
    set_clock_uncertainty -setup $setup_ns $both
    set_clock_uncertainty -setup $setup_ns -from $both -to $both
    set_clock_uncertainty -hold $fast_hold_ns  $fast_clk
    set_clock_uncertainty -hold $shell_hold_ns $shell_clk
    set_clock_uncertainty -hold $inter_hold_ns -from $fast_clk  -to $shell_clk
    set_clock_uncertainty -hold $inter_hold_ns -from $shell_clk -to $fast_clk
}
proc _audit_4pair_timing {out_path fast_clk shell_clk {hold_cap 65536} {pop_cap 65536}} {
    set fa [open $out_path w]
    set pairs [list \
        [list "fast_to_fast"  $fast_clk  $fast_clk] \
        [list "shell_to_shell" $shell_clk $shell_clk] \
        [list "fast_to_shell" $fast_clk  $shell_clk] \
        [list "shell_to_fast" $shell_clk $fast_clk]]
    foreach pair $pairs {
        lassign $pair tag src_c dst_c
        set src_n [get_property NAME $src_c]
        set dst_n [get_property NAME $dst_c]
        set is_inter [expr {$src_c ne $dst_c}]
        set su_lim [expr {$is_inter ? $pop_cap : 1}]
        set hd_lim [expr {$is_inter ? $pop_cap : 1}]

        set p_su [get_timing_paths -setup -from $src_c -to $dst_c -max_paths $su_lim -filter {SLACK != ""} -quiet]
        set p_hd [get_timing_paths -hold  -from $src_c -to $dst_c -max_paths $hd_lim -filter {SLACK != ""} -quiet]

        set su_ex "NONE"
        set setup_non_auth 0
        if {[llength $p_su]} {
            set w_su [get_property SLACK [lindex $p_su 0]]
            set _sex [string trim [get_property EXCEPTION [lindex $p_su 0]]]
            if {$_sex ne ""} { regsub -all {\s+} $_sex "_" su_ex }
            if {$is_inter} {
                foreach spath $p_su {
                    set _ex [string trim [get_property EXCEPTION $spath]]
                    if {$_ex ne "MaxDelay Path 2.500ns -datapath_only"} {
                        incr setup_non_auth
                    }
                }
            }
        } else {
            set w_su "NO_PATHS"
        }

        set hd_ex "NONE"
        set hold_any_cnt [llength $p_hd]
        set hold_non_fp 0
        if {[llength $p_hd]} {
            set w_hd [get_property SLACK [lindex $p_hd 0]]
            set _hex [string trim [get_property EXCEPTION [lindex $p_hd 0]]]
            if {$_hex ne ""} { regsub -all {\s+} $_hex "_" hd_ex }
            if {$is_inter} {
                set hold_non_fp [llength $p_hd]
            }
        } else {
            set p_hd_any [get_timing_paths -hold -from $src_c -to $dst_c -max_paths $pop_cap -quiet]
            set hold_any_cnt [llength $p_hd_any]
            if {$hold_any_cnt > 0} {
                set _hex [string trim [get_property EXCEPTION [lindex $p_hd_any 0]]]
                if {$_hex ne ""} { regsub -all {\s+} $_hex "_" hd_ex }
                foreach hpath $p_hd_any {
                    set _ex [string trim [get_property EXCEPTION $hpath]]
                    if {$_ex ne "False Path"} {
                        incr hold_non_fp
                    }
                }
                set w_hd "ASYNC_ONLY_NO_SYNC_HOLD"
            } else {
                set w_hd "NO_PATHS"
            }
        }

        set p_lt38_all [get_timing_paths -hold -from $src_c -to $dst_c -max_paths $hold_cap -slack_lesser_than 0.038 -filter {SLACK != ""} -quiet]
        set p_lt38_fab [get_timing_paths -hold -from $src_c -to $dst_c -max_paths $hold_cap -slack_lesser_than 0.038 -filter {SLACK != "" && DATAPATH_NET_DELAY > 0.001} -quiet]
        set p_lt50_all [get_timing_paths -hold -from $src_c -to $dst_c -max_paths $hold_cap -slack_lesser_than 0.050 -filter {SLACK != ""} -quiet]
        set p_lt50_fab [get_timing_paths -hold -from $src_c -to $dst_c -max_paths $hold_cap -slack_lesser_than 0.050 -filter {SLACK != "" && DATAPATH_NET_DELAY > 0.001} -quiet]
        set p_lt58_all [get_timing_paths -hold -from $src_c -to $dst_c -max_paths $hold_cap -slack_lesser_than 0.058 -filter {SLACK != ""} -quiet]
        set p_lt58_fab [get_timing_paths -hold -from $src_c -to $dst_c -max_paths $hold_cap -slack_lesser_than 0.058 -filter {SLACK != "" && DATAPATH_NET_DELAY > 0.001} -quiet]
        set p_lt50_zr  [get_timing_paths -hold -from $src_c -to $dst_c -max_paths $hold_cap -slack_lesser_than 0.050 -filter {SLACK != "" && DATAPATH_NET_DELAY <= 0.001} -quiet]
        set zr_dsp 0
        set zr_other 0
        foreach zp $p_lt50_zr {
            set sp [get_property STARTPOINT_PIN $zp]
            set ep [get_property ENDPOINT_PIN $zp]
            set sc [get_cells -quiet -of_objects $sp]
            set ec [get_cells -quiet -of_objects $ep]
            set sr [expr {[llength $sc] ? [get_property REF_NAME [lindex $sc 0]] : ""}]
            set er [expr {[llength $ec] ? [get_property REF_NAME [lindex $ec 0]] : ""}]
            set ss [expr {[llength $sc] ? [get_property SITE [lindex $sc 0]] : ""}]
            set es [expr {[llength $ec] ? [get_property SITE [lindex $ec 0]] : ""}]
            if {([string match "DSP48E2*" $sr] || [string match "DSP_*" $sr]) &&
                ([string match "DSP48E2*" $er] || [string match "DSP_*" $er]) &&
                $ss ne "" && $ss eq $es && [string match "DSP48E2_*" $ss]} {
                incr zr_dsp
            } else {
                incr zr_other
            }
        }
        puts $fa "pair=$tag src=$src_n dst=$dst_n setup_paths=[llength $p_su] hold_paths=[llength $p_hd] hold_any_paths=$hold_any_cnt setup_exc=$su_ex hold_exc=$hd_ex setup_non_auth_exc=$setup_non_auth hold_non_fp_exc=$hold_non_fp raw_wns=$w_su raw_whs=$w_hd lt38_all=[llength $p_lt38_all] lt38_fab=[llength $p_lt38_fab] lt50_all=[llength $p_lt50_all] lt50_fab=[llength $p_lt50_fab] lt58_all=[llength $p_lt58_all] lt58_fab=[llength $p_lt58_fab] zr_lt50_dsp48e2=$zr_dsp zr_lt50_other=$zr_other pop_cap=$pop_cap hold_cap=$hold_cap"
    }
    close $fa
}

opennpu_stage OPT_DESIGN
open_checkpoint $synth_dcp
source $cdc_xdc

set _mmcm_cell [get_cells -quiet opennpu_system_i/opennpu_clocks/inst/mmcm]
set _rel_net   [get_nets -quiet opennpu_system_i/opennpu_clocks/inst/release_clk]
if {[llength $_mmcm_cell] != 1 || [llength $_rel_net] != 1} { error "Missing mmcm/release_clk" }
set_property LOC MMCM_X0Y3 $_mmcm_cell
set_property USER_CLOCK_ROOT X2Y3 $_rel_net

# Brace FDRE_PER_N hierarchy names to prevent Tcl command substitution for [0].
set rst_name   {opennpu_system_i/opennpu_reset/U0/ACTIVE_LOW_PR_OUT_DFF[0].FDRE_PER_N}
set _rst_ff    [get_cells -quiet $rst_name]
set _rst_q_pin [get_pins -quiet ${rst_name}/Q]
if {[llength $_rst_ff] != 1 || [llength $_rst_q_pin] != 1} {
    error "Missing or ambiguous FDRE_PER_N cell/pin: ff=[llength $_rst_ff] q_pin=[llength $_rst_q_pin]"
}
set _rst_net [get_nets -quiet -of_objects $_rst_q_pin]
if {[llength $_rst_net] != 1} { error "Missing FDRE_PER_N output net: count=[llength $_rst_net]" }
set_property DONT_TOUCH false [get_cells -quiet {opennpu_system_i/opennpu_reset opennpu_system_i/opennpu_reset/U0 opennpu_system_i/opennpu_shell opennpu_system_i/opennpu_shell/inst}]
set_property DONT_TOUCH false $_rst_ff
set_property DONT_TOUCH false [get_nets -quiet -segments -of_objects $_rst_q_pin]
set_property CLOCK_BUFFER_TYPE NONE $_rst_net
set_property MAX_FANOUT 128 $_rst_ff

opt_design -directive ExploreWithRemap
report_utilization -file [file join $out opt-utilization.rpt]

source [file join [file dirname [info script]] .. xdc opennpu_zcu102_floorplan.xdc]

# Validate distinct clock objects, 1:2 period relationship, and optional exact expected periods
set fast_clk  [get_clocks -quiet -of_objects [get_pins -hier -regexp {(^|.*/)opennpu_clocks/.*fast_buffer/O$}]]
set shell_clk [get_clocks -quiet -of_objects [get_pins -hier -regexp {(^|.*/)opennpu_clocks/.*slow_buffer/O$}]]
if {[llength $fast_clk] != 1 || [llength $shell_clk] != 1} {
    error "Expected 1 fast_clk and 1 shell_clk, got fast=[llength $fast_clk] shell=[llength $shell_clk]"
}
set fast_clk_name  [get_property NAME $fast_clk]
set shell_clk_name [get_property NAME $shell_clk]
if {$fast_clk_name eq $shell_clk_name} {
    error "fast_clk and shell_clk resolved to the same clock object: $fast_clk_name"
}
set fast_period_ns  [get_property PERIOD $fast_clk]
set shell_period_ns [get_property PERIOD $shell_clk]
if {abs($shell_period_ns - 2.0 * $fast_period_ns) > 0.020} {
    error "Clock period ratio mismatch: fast=${fast_period_ns}ns shell=${shell_period_ns}ns"
}
if {$exp_fast_ns ne "" && $exp_shell_ns ne "" && [string is double -strict $exp_fast_ns] && [string is double -strict $exp_shell_ns] && $exp_fast_ns > 0.0 && $exp_shell_ns > 0.0} {
    opennpu_check_periods $fast_clk $shell_clk $exp_fast_ns $exp_shell_ns
}
set cf [open [file join $out clock_periods.txt] w]
puts $cf "vivado_version=[version -short]"
puts $cf "fast_clk=$fast_clk_name period_ns=$fast_period_ns"
puts $cf "shell_clk=$shell_clk_name period_ns=$shell_period_ns"
close $cf

set base_wns [_opennpu_wns]
set base_whs [_opennpu_whs]

if {$run_mode eq "preflight"} {
    _set_clock_margins $fast_clk $shell_clk $route_setup_ns $fast_hold_ns $shell_hold_ns $inter_hold_ns
    set guard_wns [_opennpu_wns]
    set guard_whs [_opennpu_whs]
    _audit_4pair_timing [file join $out guarded_4pair_audit.txt] $fast_clk $shell_clk 200 65536
    _set_clock_margins $fast_clk $shell_clk 0.000 0.000 0.000 0.000
    set rest_wns [_opennpu_wns]
    set rest_whs [_opennpu_whs]
    if {abs($rest_wns - $base_wns) > 0.002 || abs($rest_whs - $base_whs) > 0.002} {
        error "Zero-uncertainty restoration drift: base=($base_wns,$base_whs) rest=($rest_wns,$rest_whs)"
    }
    _audit_4pair_timing [file join $out fabric_hold_audit.txt] $fast_clk $shell_clk 200 65536
    report_cdc -details -no_waiver -file [file join $out cdc.rpt]
    report_waivers -type CDC -file [file join $out cdc_waivers.rpt]
    set pf [open [file join $out preflight_audit.txt] w]
    puts $pf "vivado_version=[version -short]"
    puts $pf "rst_cell=$rst_name found=1"
    puts $pf "pblocks=[join [get_property NAME $_pbs] ,] count=[llength $_pbs]"
    puts $pf "fast_clk=$fast_clk_name period_ns=$fast_period_ns"
    puts $pf "shell_clk=$shell_clk_name period_ns=$shell_period_ns"
    puts $pf "base_wns=$base_wns base_whs=$base_whs"
    puts $pf "guarded_wns=$guard_wns guarded_whs=$guard_whs"
    puts $pf "restored_wns=$rest_wns restored_whs=$rest_whs"
    close $pf
    opennpu_stage PREFLIGHT_COMPLETE
    close_design
    exit
}

_set_clock_margins $fast_clk $shell_clk $pre_setup_ns 0.000 0.000 0.000
puts "OPENNPU_TIMING: Pre-place setup=+${pre_setup_ns}ns place_directive=$place_dir fp_mode=$fp_mode"

opennpu_stage PLACEMENT
place_design -directive $place_dir

# Post-place FDRE_PER_N replication check
set _rst_q_pin_post [get_pins -quiet ${rst_name}/Q]
if {[llength $_rst_q_pin_post] == 1} {
    set _rst_top_net [get_nets -quiet -of_objects $_rst_q_pin_post]
    if {[llength $_rst_top_net] == 1} {
        set _rst_fo [get_property FLAT_PIN_COUNT $_rst_top_net]
        puts "OPENNPU_TIMING: post-place FDRE_PER_N FLAT_PIN_COUNT=$_rst_fo"
        if {$_rst_fo > 256} { phys_opt_design -force_replication_on_nets $_rst_top_net }
    }
}

# High-Fanout Audit + CDC-Safe Synchronous FDRE Control Replication
set mat_q [get_pins -quiet {opennpu_system_i/opennpu_shell/inst/core/morph_fe/mat_rst_pipe_reg[1]/Q}]
if {[llength $mat_q] == 1} {
    set mat_cell [get_cells -quiet -of_objects $mat_q]
    set mat_net  [get_nets -quiet -of_objects $mat_q]
    if {[llength $mat_cell] == 1 && [llength $mat_net] == 1} {
        puts "MAT_RESET_DRIVER=[get_property NAME $mat_cell] REF=[get_property REF_NAME $mat_cell] PINS=[get_property FLAT_PIN_COUNT $mat_net]"
        report_property $mat_cell -file [file join $out mat_reset_cell.rpt]
        report_property $mat_net  -file [file join $out mat_reset_net.rpt]
    }
}
report_high_fanout_nets -max_nets 100 -file [file join $out high_fanout.rpt]

set scan_cells [get_cells -quiet -hier -filter {(NAME =~ *scan_active* || NAME =~ *sfirst_r0*) && IS_SEQUENTIAL}]
foreach sc $scan_cells {
    set sq [get_pins -quiet -of_objects $sc -filter {REF_PIN_NAME == Q}]
    if {[llength $sq] == 1} {
        set sn [get_nets -quiet -of_objects $sq]
        if {[llength $sn] == 1} {
            set sfo [get_property FLAT_PIN_COUNT $sn]
            puts "SYNC_CTRL_CANDIDATE=[get_property NAME $sc] REF=[get_property REF_NAME $sc] PINS=$sfo"
            if {$sfo > 128} {
                opennpu_force_control_replication [get_property NAME $sq] 128
            }
        }
    }
}

foreach dir [list AggressiveExplore AggressiveFanoutOpt AlternateFlowWithRetiming] {
    set cur_wns [_opennpu_wns]
    puts "OPENNPU_TIMING_BOOST before $dir: guarded WNS=$cur_wns"
    if {$cur_wns >= 0.050} { break }
    phys_opt_design -directive $dir
    puts "OPENNPU_TIMING_BOOST after $dir: guarded WNS=[_opennpu_wns]"
}

_set_clock_margins $fast_clk $shell_clk 0.000 0.000 0.000 0.000
puts "OPENNPU_TIMING: Post-place RAW WNS=[_opennpu_wns] WHS=[_opennpu_whs]"
write_checkpoint -force [file join $out placed.dcp]
report_timing_summary -delay_type min_max -max_paths 20 -file [file join $out placed-timing-summary.rpt]
report_design_analysis -congestion -file [file join $out placed-congestion.rpt]
report_utilization -pblocks $_pbs -file [file join $out placed-pblock-util.rpt]
opennpu_stage PLACEMENT_COMPLETE_NO_BITSTREAM
close_design
