# Check the placed checkpoint digest and apply separate shell and matrix hold margins.
# Retain a checkpoint before post-route optimization, then restore raw timing.
if {[llength $argv] < 11 || [llength $argv] > 15} {
    error "Usage: route.tcl <placed_dcp> <placed_sha> <out_dir> <threads> <place_dir> <pre_setup_ns> <route_setup_ns> <fast_hold_ns> <shell_hold_ns> <inter_hold_ns> <route_dir> [full|preflight] [relaxed_mfe_vpu|free_compute|wide_mpe_sep_mfe|three_regions] [exp_fast_ns] [exp_shell_ns]"
}
lassign $argv placed_dcp placed_sha out threads place_dir pre_setup_ns route_setup_ns fast_hold_ns shell_hold_ns inter_hold_ns route_dir run_mode fp_mode exp_fast_ns exp_shell_ns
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


proc _pair_wns {src_c dst_c} {
    set p [get_timing_paths -setup -from $src_c -to $dst_c -max_paths 1 -filter {SLACK != ""} -quiet]
    if {[llength $p] == 0} { return 999.0 }
    return [get_property SLACK [lindex $p 0]]
}
proc _pair_whs {src_c dst_c} {
    set p [get_timing_paths -hold -from $src_c -to $dst_c -max_paths 1 -filter {SLACK != ""} -quiet]
    if {[llength $p] == 0} { return 999.0 }
    return [get_property SLACK [lindex $p 0]]
}
proc _raw_meets_slack_floors {fast_clk shell_clk} {
    _set_clock_margins $fast_clk $shell_clk 0.000 0.000 0.000 0.000
    set rwns [_opennpu_wns]
    set rfwns [_pair_wns $fast_clk $fast_clk]
    set rswns [_pair_wns $shell_clk $shell_clk]
    set rfwhs [_pair_whs $fast_clk $fast_clk]
    set rswhs [_pair_whs $shell_clk $shell_clk]
    puts "OPENNPU_TIMING_RAW_CHECK: raw_wns=$rwns fast_wns=$rfwns shell_wns=$rswns fast_whs=$rfwhs shell_whs=$rswhs"
    return [list [expr {$rwns >= 0.030 && $rfwns >= 0.030 && $rswns >= 0.030 && $rfwhs >= 0.025 && $rswhs >= 0.035}] $rwns $rfwhs $rswhs]
}


set pinned_placed_dcp $placed_dcp
set pinned_placed_sha $placed_sha
set actual_sha [lindex [split [exec sha256sum $pinned_placed_dcp]] 0]
if {$actual_sha ne $pinned_placed_sha} {
    error "Placed DCP SHA-256 mismatch: got $actual_sha expected $pinned_placed_sha"
}
puts "OPENNPU_RESUME_PLACED_DCP=$pinned_placed_dcp SHA256=$actual_sha"

opennpu_stage ROUTE_RESUME_OPEN
open_checkpoint $pinned_placed_dcp
report_utilization -file [file join $out opt-utilization.rpt]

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


_set_clock_margins $fast_clk $shell_clk $route_setup_ns $fast_hold_ns $shell_hold_ns $inter_hold_ns
puts "OPENNPU_TIMING: Resume route guardband setup=+${route_setup_ns}ns fast_hold=+${fast_hold_ns}ns shell_hold=+${shell_hold_ns}ns inter_hold=+${inter_hold_ns}ns -> guarded WNS=[_opennpu_wns] WHS=[_opennpu_whs]"

opennpu_stage ROUTE
route_design -directive $route_dir
set g_wns [_opennpu_wns]
set g_whs [_opennpu_whs]
set _unr_cnt [llength [get_nets -quiet -hier -filter {ROUTE_STATUS == UNROUTED || ROUTE_STATUS == PARTIALLY_ROUTED || ROUTE_STATUS == CONFLICTS}]]
puts "OPENNPU_TIMING_POST_ROUTE_GUARDED: WNS=$g_wns WHS=$g_whs UNROUTED_NETS=$_unr_cnt"

# Immediately checkpoint routed design BEFORE any post-route step so a clean route is NEVER lost!
write_checkpoint -force [file join $out routed-preopt.dcp]

if {$_unr_cnt == 0 && $g_wns > -0.600} {
    lassign [_raw_meets_slack_floors $fast_clk $shell_clk] _raw_ok _rwns _rfwhs _rswhs
    _set_clock_margins $fast_clk $shell_clk $route_setup_ns $fast_hold_ns $shell_hold_ns $inter_hold_ns
    if {$_raw_ok} {
        puts "OPENNPU_TIMING_RAW_MET_SKIP_POSTOPT: raw_wns=$_rwns fast_whs=$_rfwhs shell_whs=$_rswhs -> skipping post-route phys_opt!"
    } else {
        if {$_rwns < 0.030} {
            route_design -tns_cleanup
            puts "OPENNPU_TIMING_AFTER_TNSCLEAN_GUARDED: WNS=[_opennpu_wns] WHS=[_opennpu_whs]"
            lassign [_raw_meets_slack_floors $fast_clk $shell_clk] _raw_ok _rwns _rfwhs _rswhs
            _set_clock_margins $fast_clk $shell_clk $route_setup_ns $fast_hold_ns $shell_hold_ns $inter_hold_ns
        }
        if {!$_raw_ok && $_rwns < 0.030} {
            phys_opt_design -directive ExploreWithHoldFix
            puts "OPENNPU_TIMING_AFTER_HOLDFIX_GUARDED: WNS=[_opennpu_wns] WHS=[_opennpu_whs]"
            lassign [_raw_meets_slack_floors $fast_clk $shell_clk] _raw_ok _rwns _rfwhs _rswhs
            _set_clock_margins $fast_clk $shell_clk $route_setup_ns $fast_hold_ns $shell_hold_ns $inter_hold_ns
        }
        if {!$_raw_ok && ($_rfwhs < 0.025 || $_rswhs < 0.035)} {
            phys_opt_design -hold_fix
            puts "OPENNPU_TIMING_AFTER_FINALHOLD_GUARDED: WNS=[_opennpu_wns] WHS=[_opennpu_whs]"
        }
    }
} else {
    puts "OPENNPU_TIMING_FAST_SKIP_POST_ROUTE_OPT: unrouted=$_unr_cnt g_wns=$g_wns"
}

report_timing_summary -delay_type min_max -max_paths 20 -file [file join $out timing_summary_guarded.rpt]
_audit_4pair_timing [file join $out guarded_4pair_audit.txt] $fast_clk $shell_clk 65536 65536

_set_clock_margins $fast_clk $shell_clk 0.000 0.000 0.000 0.000
puts "OPENNPU_TIMING_FINAL_RAW: WNS=[_opennpu_wns] WHS=[_opennpu_whs]"

_audit_4pair_timing [file join $out fabric_hold_audit.txt] $fast_clk $shell_clk 65536 65536

set fast_fabric_tight [get_timing_paths -hold -from $fast_clk -to $fast_clk -max_paths 65536 -nworst 1 -slack_lesser_than 0.050 -filter {SLACK != "" && DATAPATH_NET_DELAY > 0.001} -quiet]
puts "RAW_FAST_FABRIC_LT50=[llength $fast_fabric_tight]"

write_checkpoint -force [file join $out routed.dcp]
write_xdc -force [file join $out opennpu-effective.xdc]
report_timing_summary -delay_type min_max -max_paths 20 -file [file join $out timing_summary.rpt]
report_utilization -file [file join $out utilization.rpt]
report_utilization -hierarchical -hierarchical_depth 4 -file [file join $out utilization_hier.rpt]
report_cdc -details -no_waiver -file [file join $out cdc.rpt]
report_waivers -type CDC -file [file join $out cdc_waivers.rpt]
report_clock_interaction -delay_type min_max -file [file join $out clock_interaction.rpt]
report_clocks -file [file join $out clocks.rpt]
report_route_status -file [file join $out route_status.rpt]
set _bb_cnt [llength [get_cells -quiet -hier -filter {IS_BLACKBOX}]]
set _rf [open [file join $out route_status.rpt] a]
puts $_rf "# of blackboxes : $_bb_cnt"
close $_rf
report_drc -name opennpu_drc -file [file join $out drc.rpt]
set _drc_err [llength [get_drc_violations -quiet -name opennpu_drc -filter {SEVERITY == Error}]]
set _df [open [file join $out drc.rpt] a]
puts $_df "Total DRC Errors : $_drc_err"
close $_df
check_timing -verbose -file [file join $out check_timing.rpt]
report_bus_skew -max_paths 32 -file [file join $out bus_skew_raw.rpt]
opennpu_stage ROUTE_COMPLETE_NO_BITSTREAM
