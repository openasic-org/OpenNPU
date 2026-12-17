# Open the routed checkpoint in a fresh Vivado process. Do not modify timing constraints.
# Verify both clock domains, all ten Gray buses, CDC, resource limits, routing and DRC.
if {[llength $argv] < 5 || [llength $argv] > 10} {
    error "Usage: reopen_signoff.tcl <routed_dcp> <out_dir> <threads> <expected_part> <bit_path> [usr_access_hex] [min_wns] [min_whs] [min_shell_whs] [max_luts]"
}
lassign $argv checkpoint out threads expected_part bit_path usr_access_hex min_wns min_whs min_shell_whs max_luts
if {$usr_access_hex eq ""} {
    set usr_access_hex 0x[string toupper [string range [exec sha256sum -- $checkpoint] 0 7]]
}
if {$min_wns eq ""}        { set min_wns 0.150 }
if {$min_whs eq ""}        { set min_whs 0.035 }
if {$min_shell_whs eq ""}  { set min_shell_whs 0.050 }
if {$max_luts eq ""}       { set max_luts 208300 }
if {![regexp {^0x[0-9A-Fa-f]{8}$} $usr_access_hex]} {
    error "Invalid BITSTREAM.CONFIG.USR_ACCESS hex tag: $usr_access_hex"
}
if {![string is double -strict $min_wns] || ![string is double -strict $min_whs] ||
    ![string is double -strict $min_shell_whs] || ![string is integer -strict $max_luts] ||
    $min_wns <= 0.0 || $min_whs <= 0.0 || $min_shell_whs <= 0.0 || $max_luts <= 0 || $max_luts > 212000} {
    error "Invalid reopen signoff thresholds: min_wns=$min_wns min_whs=$min_whs min_shell_whs=$min_shell_whs max_luts=$max_luts"
}
if {[version -short] ne "2019.1"} { puts "Porting the 2019.1 flow to Vivado [version -short]. Review all reports before deployment." }
set_param general.maxThreads $threads

open_checkpoint $checkpoint
set design [current_design]
set part   [get_property PART $design]
if {$part ne $expected_part} { error "Routed checkpoint part mismatch: $part != $expected_part" }

set tf [open [file join $out bitstream-tool.tsv] w]
puts $tf "part\t$part"
puts $tf "design\t$design"
puts $tf "version\t[version -short]"
puts $tf "usr_access\t$usr_access_hex"
close $tf

# 1. Single authoritative 12-column timing summary + clocks + clock_interaction + LITERAL 0-WAIVER CDC
report_timing_summary -delay_type min_max -max_paths 20 -file [file join $out timing_summary.rpt]
report_clocks -file [file join $out clocks.rpt]
report_clock_interaction -delay_type min_max -file [file join $out clock_interaction.rpt]

set _existing_cdc_waivers [get_waivers -quiet -type CDC]
if {[llength $_existing_cdc_waivers] != 0} {
    error "0-waiver gate FAILED: routed checkpoint already contains [llength $_existing_cdc_waivers] CDC waivers!"
}
report_waivers -type CDC -file [file join $out cdc_waivers.rpt]
report_cdc -details -no_waiver -file [file join $out cdc.rpt]

set _cdc_in [open [file join $out cdc.rpt] r]
set _cdc_txt [read $_cdc_in]
close $_cdc_in
set _cdc_crit 0
set _cdc_warn 0
set _cdc11_cnt 0
set _cdc_has_hdr 0
foreach _cl [split $_cdc_txt "\n"] {
    if {[regexp {^CDC Report\s*$} $_cl] || [regexp {^ID\s+Severity\s+Count\s+Description} $_cl]} {
        set _cdc_has_hdr 1
    }
    if {[regexp {^\s*(CDC-[0-9]+)\s+Critical\s+([0-9]+)(?:\s|$)} $_cl -> _cid _cnt]} {
        incr _cdc_crit $_cnt
        if {$_cid eq "CDC-11"} { incr _cdc11_cnt $_cnt }
    } elseif {[regexp {^\s*(CDC-[0-9]+)\s+Warning\s+([0-9]+)(?:\s|$)} $_cl -> _cid _cnt]} {
        incr _cdc_warn $_cnt
        if {$_cid eq "CDC-11"} { incr _cdc11_cnt $_cnt }
    } elseif {[regexp {^\s*[0-9]+\s+(CDC-[0-9]+)\s+Critical(?:\s|$)} $_cl -> _cid]} {
        if {$_cdc_crit == 0} { set _cdc_crit 1 }
        if {$_cid eq "CDC-11" && $_cdc11_cnt == 0} { set _cdc11_cnt 1 }
    }
}
if {!$_cdc_has_hdr} {
    error "Reopen signoff gate FAILED: cdc.rpt missing authoritative Vivado CDC Report header!"
}
set _cf [open [file join $out cdc.rpt] a]
puts $_cf ""
puts $_cf "Critical : $_cdc_crit"
puts $_cf "Warning : $_cdc_warn"
puts $_cf "CDC-11 : $_cdc11_cnt"
puts $_cf "Waivers : 0"
close $_cf

check_timing -verbose -file [file join $out check_timing.rpt]
report_timing -delay_type max -max_paths 30 -input_pins -file [file join $out setup.rpt]
report_timing -delay_type min -max_paths 30 -input_pins -file [file join $out hold.rpt]
report_timing -group {**async_default**} -delay_type max -max_paths 20 -input_pins -file [file join $out recovery.rpt]
report_timing -group {**async_default**} -delay_type min -max_paths 20 -input_pins -file [file join $out removal.rpt]

# 2. All 10 morph_fe Gray bus_skew pairs (5 async FIFOs x 2 dirs) directly from native report_bus_skew
set raw_skew_path [file join $out bus_skew_raw.rpt]
report_bus_skew -max_paths 32 -file $raw_skew_path
set sf_in [open $raw_skew_path r]
set raw_skew_txt [read $sf_in]
close $sf_in

set expected_fifos {u_slot_cmd_fifo u_slot_done_fifo u_a_wr_fifo u_b_wr_fifo u_res_fifo}
array set pair_worst_slack {}
array set pair_status {}
set global_skew_violated 0
set cur_fifo ""
set cur_dir  ""

foreach _ln [split $raw_skew_txt "\n"] {
    if {[regexp {^set_bus_skew\s+} $_ln]} {
        set cur_fifo ""
        set cur_dir  ""
        foreach _f $expected_fifos {
            if {[string first $_f $_ln] >= 0} { set cur_fifo $_f; break }
        }
        if {[string first "write_gray_reg" $_ln] >= 0} {
            set cur_dir "wr_to_rd"
        } elseif {[string first "read_gray_reg" $_ln] >= 0} {
            set cur_dir "rd_to_wr"
        }
    }
    if {[regexp {Slack\s*\((MET|VIOLATED)\)\s*:\s*([+-]?[0-9.]+)\s*ns} $_ln -> _st _val]} {
        if {$_st eq "VIOLATED" || [expr {$_val < 0.0}]} {
            set global_skew_violated 1
        }
        if {$cur_fifo ne "" && $cur_dir ne ""} {
            set _key "${cur_fifo}:${cur_dir}"
            if {![info exists pair_worst_slack($_key)] || [expr {$_val < $pair_worst_slack($_key)}]} {
                set pair_worst_slack($_key) $_val
            }
            if {$_st eq "VIOLATED" || [expr {$_val < 0.0}]} {
                set pair_status($_key) "VIOLATED"
            } elseif {![info exists pair_status($_key)]} {
                set pair_status($_key) "MET"
            }
        }
    }
}

set bf [open [file join $out bus_skew.rpt] w]
puts $bf "# Live Vivado [version -short] report_bus_skew per-pair summary (all 5 morph_fe async FIFOs x 2 dirs = 10 pairs)"
set missing_pairs {}
set min_skew_slack 1.0e9
foreach _f $expected_fifos {
    foreach _d {wr_to_rd rd_to_wr} {
        set _key "${_f}:${_d}"
        if {![info exists pair_worst_slack($_key)]} {
            lappend missing_pairs $_key
        } else {
            set _sv $pair_worst_slack($_key)
            set _st $pair_status($_key)
            puts $bf "$_f $_d Slack ($_st) : ${_sv} ns"
            if {[expr {$_sv < $min_skew_slack}]} { set min_skew_slack $_sv }
            if {$_st eq "VIOLATED" || [expr {$_sv < 0.0}]} { set global_skew_violated 1 }
        }
    }
}
puts $bf ""
puts $bf "# --- Raw Vivado report_bus_skew -max_paths 32 ---"
puts -nonewline $bf $raw_skew_txt
close $bf

# 3. Route status + blackboxes + Utilization + DRC + Fabric Hold Audit
set route_rpt [file join $out route_status.rpt]
report_route_status -file $route_rpt
set _bb_cells [get_cells -quiet -hier -filter {IS_BLACKBOX}]
set _bb_cnt   [llength $_bb_cells]
set rf [open $route_rpt a]
puts $rf "# of blackboxes : $_bb_cnt"
close $rf
set bbf [open [file join $out blackboxes.rpt] w]
if {$_bb_cnt == 0} { puts $bbf "NONE" } else {
    foreach c $_bb_cells { puts $bbf "[get_property NAME $c] ([get_property REF_NAME $c])" }
}
close $bbf

set rsf_in [open $route_rpt r]
set rsf_txt [read $rsf_in]
close $rsf_in
set _unrouted -1
set _rerr     -1
if {[regexp -line {^\s*#\s*of\s+unrouted\s+nets[\.\s]*:\s*(\d+)\s*:?\s*$} $rsf_txt -> _u]} {
    set _unrouted $_u
} else {
    if {[regexp -line {^\s*#\s*of\s+routable\s+nets[\.\s]*:\s*(\d+)\s*:?\s*$} $rsf_txt -> _rt] &&
        [regexp -line {^\s*#\s*of\s+fully\s+routed\s+nets[\.\s]*:\s*(\d+)\s*:?\s*$} $rsf_txt -> _fr]} {
        set _unrouted [expr {$_rt - $_fr}]
        set rf2 [open $route_rpt a]
        puts $rf2 "# of unrouted nets : $_unrouted"
        close $rf2
    }
}
regexp -line {^\s*#\s*of\s+nets\s+with\s+routing\s+errors[\.\s]*:\s*(\d+)\s*:?\s*$} $rsf_txt -> _rerr

report_utilization -file [file join $out utilization.rpt]
report_utilization -hierarchical -hierarchical_depth 4 -file [file join $out utilization_hier.rpt]

set _u_in [open [file join $out utilization.rpt] r]
set _u_txt [read $_u_in]
close $_u_in
set _luts 999999
set _dsps -1
set _bram 9999.0
regexp {\|\s*CLB LUTs\*?\s*\|\s*(\d+)} $_u_txt -> _luts
regexp {\|\s*DSPs\s*\|\s*(\d+)} $_u_txt -> _dsps
regexp {\|\s*Block RAM Tile\s*\|\s*([0-9.]+)} $_u_txt -> _bram

report_drc -name reopen_drc -file [file join $out drc.rpt]
set _drc_err [llength [get_drc_violations -quiet -name reopen_drc -filter {SEVERITY == Error}]]
set df [open [file join $out drc.rpt] a]
puts $df "Total DRC Errors : $_drc_err"
close $df

set fast_clk  [get_clocks -of_objects [get_pins -hier -regexp {(^|.*/)opennpu_clocks/.*fast_buffer/O$}]]
set shell_clk [get_clocks -of_objects [get_pins -hier -regexp {(^|.*/)opennpu_clocks/.*slow_buffer/O$}]]
set _shell_whs -999.0
set fa [open [file join $out fabric_hold_audit.txt] w]
foreach c [list $fast_clk $shell_clk] {
    set cn [get_property NAME $c]
    set p_all [get_timing_paths -hold -from $c -to $c -max_paths 1 -quiet]
    set w_all [expr {[llength $p_all] ? [get_property SLACK [lindex $p_all 0]] : -999.0}]
    if {$c eq $shell_clk} { set _shell_whs $w_all }
    set p_lt38 [get_timing_paths -hold -from $c -to $c -max_paths 20000 -slack_lesser_than 0.038 -quiet]
    set p_lt50_fab [get_timing_paths -hold -from $c -to $c -max_paths 20000 -slack_lesser_than 0.050 -filter {DATAPATH_NET_DELAY > 0.001} -quiet]
    set p_lt50_nr  [get_timing_paths -hold -from $c -to $c -max_paths 20000 -slack_lesser_than 0.050 -filter {DATAPATH_NET_DELAY <= 0.001} -quiet]
    set w_fab [expr {[llength $p_lt50_fab] ? [get_property SLACK [lindex $p_lt50_fab 0]] : ">=0.050"}]
    puts $fa "clock=$cn raw_whs=$w_all lt38ps_all=[llength $p_lt38] lt50ps_fabric=[llength $p_lt50_fab] worst_fabric_lt50=$w_fab lt50ps_zero_route_asic=[llength $p_lt50_nr]"
}
close $fa

# 4. Fail-closed + Resource + 0-Waiver CDC gate BEFORE write_bitstream!
set _wns_p [get_timing_paths -max_paths 1 -setup -quiet]
set _whs_p [get_timing_paths -max_paths 1 -hold  -quiet]
if {[llength $_wns_p] == 0 || [llength $_whs_p] == 0} {
    error "Reopen signoff gate FAILED: empty setup or hold timing path collection!"
}
set _wns [get_property SLACK $_wns_p]
set _whs [get_property SLACK $_whs_p]

set _ts_in [open [file join $out timing_summary.rpt] r]
set _ts_txt [read $_ts_in]
close $_ts_in
set _ts_lines [split $_ts_txt "\n"]
set _ts_rows {}
for {set _i 0} {$_i < [llength $_ts_lines] - 2} {incr _i} {
    if {[regexp {^\s*WNS\(ns\)\s+TNS\(ns\)\s+TNS Failing Endpoints.*WPWS\(ns\)\s+TPWS\(ns\)\s+TPWS Failing Endpoints} [lindex $_ts_lines $_i]]} {
        set _row [lindex $_ts_lines [expr {$_i + 2}]]
        if {[regexp {^\s*([+-]?[0-9.]+)\s+([+-]?[0-9.]+)\s+([0-9]+)\s+([0-9]+)\s+([+-]?[0-9.]+)\s+([+-]?[0-9.]+)\s+([0-9]+)\s+([0-9]+)\s+([+-]?[0-9.]+)\s+([+-]?[0-9.]+)\s+([0-9]+)\s+([0-9]+)\s*$} $_row -> _twns _ttns _tfep _ttep _twhs _tths _hfep _htep _twpws _ttpws _pfep _ptep]} {
            lappend _ts_rows [list $_twns $_ttns $_tfep $_ttep $_twhs $_tths $_hfep $_htep $_twpws $_ttpws $_pfep $_ptep]
        }
    }
}
if {[llength $_ts_rows] != 1} {
    error "Reopen signoff gate FAILED: expected exactly 1 Design Timing Summary row, got [llength $_ts_rows]"
}
lassign [lindex $_ts_rows 0] _twns _ttns _tfep _ttep _twhs _tths _hfep _htep _twpws _ttpws _pfep _ptep
puts "OPENNPU_REOPEN_GATE: WNS=${_wns}(${_twns}) TNS=${_ttns}(ep=${_tfep}/${_ttep}) WHS=${_whs}(${_twhs}) SHELL_WHS=${_shell_whs} THS=${_tths}(ep=${_hfep}/${_htep}) WPWS=${_twpws} TPWS=${_ttpws}(ep=${_pfep}/${_ptep}) CDC_CRIT=${_cdc_crit} CDC11=${_cdc11_cnt} WAIVERS=0 MIN_SKEW=${min_skew_slack} SKEW_VIOL=${global_skew_violated} MISSING_SKEW=[llength $missing_pairs] UNROUTED=${_unrouted} RERR=${_rerr} BB=${_bb_cnt} DRC_ERR=${_drc_err} LUT=${_luts} DSP=${_dsps} BRAM=${_bram} THRESH=(wns>=${min_wns},whs>=${min_whs},shell_whs>=${min_shell_whs},luts<=${max_luts})"

if {[llength $missing_pairs] != 0 || $global_skew_violated != 0 || $min_skew_slack < 0.0 ||
    $_cdc_crit != 0 || $_cdc11_cnt != 0 || $_unrouted != 0 || $_rerr != 0 || $_bb_cnt != 0 || $_drc_err != 0 ||
    $_luts > $max_luts || $_dsps != 342 || $_bram > 684.0 ||
    $_wns < $min_wns || $_twns < $min_wns || $_ttns < 0.0 || $_tfep != 0 || $_ttep <= 0 ||
    $_whs < $min_whs || $_twhs < $min_whs || $_shell_whs < $min_shell_whs || $_tths < 0.0 || $_hfep != 0 || $_htep <= 0 ||
    $_twpws < 0.500 || $_ttpws < 0.0 || $_pfep != 0 || $_ptep <= 0} {
    error "/ Resource / 0-Waiver CDC reopen signoff gate FAILED; refusing write_bitstream!"
}

# Passive zero-cost bitstream provenance tag (0 LUT, 0 timing impact, non-locking)
set_property BITSTREAM.CONFIG.USR_ACCESS $usr_access_hex [current_design]
write_bitstream -force $bit_path
