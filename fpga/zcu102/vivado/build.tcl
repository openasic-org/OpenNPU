# OpenNPU ZCU102, 140/280 MHz (default, rtl/) or 160/320 MHz (-profile 160, rtl_160m/).
# Launch from an empty working directory.
# vivado -mode batch -source <path>/build.tcl -tclargs -stop_after synth -out_dir build -threads 4
# The later implementation and signoff stages each use a fresh Vivado process.
set flow_dir [file dirname [file normalize [info script]]]
set repo_root [file normalize [file join $flow_dir .. .. ..]]
set xdc_dir [file normalize [file join $flow_dir .. xdc]]
set build_dir [file normalize build-zcu102]
set target_stage synth
set shell_profile 140
set threads 4
set vivado_exe vivado
if {[llength $argv] % 2} { error "Expected option/value pairs" }
foreach {option value} $argv {
    switch -- $option {
        -out_dir    { set build_dir [file normalize $value] }
        -stop_after { set target_stage $value }
        -profile    { set shell_profile $value }
        -threads    { set threads $value }
        -vivado     { set vivado_exe $value }
        default     { error "Unknown option $option" }
    }
}
if {$shell_profile ni {140 160}} {
    error "Expected -profile 140 or 160"
}
set rtl_dir [file join $repo_root [expr {$shell_profile eq "160" ? "rtl_160m" : "rtl"}]]
if {$target_stage ni {bd synth place route signoff}} {
    error "Expected -stop_after bd, synth, place, route or signoff"
}
if {![string is integer -strict $threads] || $threads < 1 || $threads > 8} {
    error "-threads must be between 1 and 8"
}

proc file_sha256 {path} {
    if {![file isfile $path]} { error "Missing input or stage result $path" }
    return [string range [exec sha256sum -- $path] 0 63]
}

# A private IP root keeps Vivado from updating any distributed source files.
set part xczu9eg-ffvb1156-2-e
set shell [file join $rtl_dir top opennpu_shell.sv]
set clocks [file join $rtl_dir top opennpu_clocks.v]
set cdc [file join $xdc_dir opennpu_cdc_reset.tcl]
set synth_dir [file join $build_dir synth]
set pkg [file join $synth_dir ip]
set sources {}
foreach block {top arith control dma memory pe vpu} {
    foreach src [lsort [glob -directory [file join $rtl_dir $block] opennpu_*.sv]] {
        if {$src ne $shell} { lappend sources $src }
    }
}
set headers [lsort [glob -directory [file join $rtl_dir vpu luts] opennpu_*.svh]]
if {[file exists $build_dir]} { error "Choose a new -out_dir to avoid overwriting a build" }
file mkdir [file join $pkg rtl] [file join $pkg inc]
set inputs [open [file join $synth_dir inputs.sha256] w]
foreach src [concat $sources $headers [list $shell $clocks $cdc]] {
    puts $inputs "[file_sha256 $src]  $src"
}
close $inputs
set sv {}
foreach src $sources {
    set dst [file join $pkg rtl [file tail $src]]
    file copy $src $dst
    lappend sv $dst
}
foreach header $headers { file copy $header [file join $pkg inc] }

set opennpu_board [dict create out $synth_dir part $part ps_cell ps pl_clk ps/pl_clk0 \
    pl_resetn ps/pl_resetn0 hpm_clock ps/maxihpm0_fpd_aclk control_base 0xA0000000 \
    shell_rtl $shell package_sources $sv package_include_dirs [list [file join $pkg inc]] \
    package_root $pkg package_shell [file join $pkg opennpu_shell.v] \
    stop_after [expr {$target_stage eq "bd" ? "bd" : "synth"}] \
    max_burst_beats 128 threads $threads shell_profile $shell_profile cdc_xdc $cdc shared_clock_rtl $clocks]
puts "OpenNPU ($shell_profile MHz) staging [llength $sv] SV files, [llength $headers] lookup tables, shell and clock logic"
cd $synth_dir
source [file join $flow_dir synth.tcl]
set expected_clocks [expr {$shell_profile eq "160" ? {shell 159984008 matrix 319968016} : {shell 139986007 matrix 279972014}}]
foreach {domain expected} $expected_clocks {
    set f [open [file join $synth_dir actual-$domain-clock-hz.txt] r]
    set actual [string trim [read $f]]
    close $f
    if {$actual ne $expected} { error "Unexpected $domain clock ($actual Hz, expected $expected Hz)" }
}
if {$target_stage in {bd synth}} { return }

proc run_stage {kind args} {
    global flow_dir build_dir vivado_exe
    set dest [file join $build_dir $kind]
    file mkdir $dest
    cd $dest
    set log [file join $dest vivado.log]
    puts "Running $kind, log $log"
    if {[catch {exec $vivado_exe -mode batch -nojournal -nolog \
                    -source [file join $flow_dir $kind.tcl] -tclargs {*}$args > $log 2>@1} msg]} {
        error "$kind failed. Inspect $log ($msg)"
    }
}
if {$shell_profile eq "160"} {
    set policy [list $threads AltSpreadLogic_high 0.220 0.200 0.038 0.058 0.058 Explore full wide_mpe_sep_mfe 3.125 6.250]
    set bit_name opennpu-zcu102-160m.bit
} else {
    set policy [list $threads AltSpreadLogic_high 0.220 0.200 0.038 0.058 0.058 Explore full wide_mpe_sep_mfe 3.571 7.143]
    set bit_name opennpu-zcu102-140m.bit
}
run_stage place [file join $synth_dir synthesized.dcp] $cdc [file join $build_dir place] {*}$policy
if {$target_stage eq "place"} { return }
set placed [file join $build_dir place placed.dcp]
run_stage route $placed [file_sha256 $placed] [file join $build_dir route] {*}$policy
if {$target_stage eq "route"} { return }
set routed [file join $build_dir route routed.dcp]
set usr 0x[string toupper [string range [file_sha256 $routed] 0 7]]
set bit [file join $build_dir reopen_signoff $bit_name]
run_stage reopen_signoff $routed [file dirname $bit] $threads $part $bit $usr 0.030 0.025 0.035 209671
puts [exec python3 -B [file join $flow_dir bit2bin.py] $bit $bit.bin]
puts "Built $bit.bin. Qualify this build independently before use."
