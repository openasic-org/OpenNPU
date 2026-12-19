# OpenNPU on ZCU102. The build driver stages an isolated IP repository.
# The PS reference feeds one MMCM and related shell and matrix clocks.
# Six 128-bit data masters have distinct high and low DDR mappings.
if {![info exists opennpu_board]} { error "Run build.tcl to bind the RTL and board settings" }
foreach key {out part ps_cell pl_clk pl_resetn hpm_clock control_base shell_rtl
             package_sources package_include_dirs package_shell package_root stop_after
             max_burst_beats threads shell_profile cdc_xdc shared_clock_rtl} {
    if {![dict exists $opennpu_board $key]} { error "Missing board binding: $key" }
}

if {[version -short] ne "2019.1"} { puts "Porting the 2019.1 flow to Vivado [version -short]. Review all reports before deployment." }

set out           [dict get $opennpu_board out]
set part          [dict get $opennpu_board part]
set stop_after    [dict get $opennpu_board stop_after]
set shell_profile [dict get $opennpu_board shell_profile]
set threads       [dict get $opennpu_board threads]
if {$stop_after ni {bd synth place route}} {
    error "stop_after must be bd, synth, place, or route; got $stop_after"
}
if {$shell_profile ni {166 175 160 150 140 125}} {
    error "shell_profile must be 166, 175, 160, 150, 140, or 125; got $shell_profile"
}

set_param general.maxThreads $threads
# Keep the child synthesis runs on the same thread budget.
set thread_hook [file join $out synth-threads.tcl]
set f [open $thread_hook w]
puts $f [list set_param general.maxThreads $threads]
close $f
proc opennpu_stage {name} {
    global out
    set f [open [file join $out stage.txt] w]
    puts $f $name
    close $f
}
proc opennpu_one_pin {name} {
    set item [get_bd_pins -quiet $name]
    if {[llength $item] != 1} { error "Expected unique BD pin: $name (found [llength $item])" }
    return $item
}
proc opennpu_ip {name pattern} {
    set defs [lsort -dictionary [get_ipdefs -all -quiet $pattern]]
    if {![llength $defs]} { error "Missing Vivado IP: $pattern" }
    create_bd_cell -type ip -vlnv [lindex $defs end] $name
}

set f [open [file join $out vivado-board-version.txt] w]
puts $f [version]
close $f

# 1. Official installed ZCU102 board preset (use preset DDR and pin settings)
set compatible {}
foreach board [get_board_parts -quiet xilinx.com:zcu102:*] {
    if {[get_property PART_NAME $board] eq $part} { lappend compatible $board }
}
if {![llength $compatible]} { error "Official ZCU102 board preset for $part missing" }
set selected_board [lindex [lsort -dictionary $compatible] end]

create_project -force opennpu_zcu102 [file join $out project] -part $part
set_property BOARD_PART $selected_board [current_project]
set_property XPM_LIBRARIES {XPM_MEMORY} [current_project]
report_property -all -file [file join $out official-board-part.rpt] [get_board_parts $selected_board]

create_bd_design opennpu_system
set ps_defs [lsort -dictionary [get_ipdefs -all -quiet xilinx.com:ip:zynq_ultra_ps_e:*]]
if {![llength $ps_defs]} { error "zynq_ultra_ps_e IP missing" }
create_bd_cell -type ip -vlnv [lindex $ps_defs end] ps
apply_bd_automation -rule xilinx.com:bd_rule:zynq_ultra_ps_e -config {apply_board_preset "1"} [get_bd_cells ps]

# Fixed 100 MHz PS PL0 reference (~99.990 MHz <= 100.05 MHz guardrail)
# + 6-Port 128b RW (2x HPC0..1 via SAXIGP0..1 + 4x HP0..3 via SAXIGP2..5) + 32b HPM0 + IRQ0
# Non-coherent HPC0/1 (PSU__AFI0_COHERENCY=0, PSU__AFI1_COHERENCY=0) explicitly enforced & audited!
set ps_settings [dict create \
    CONFIG.PSU__USE__M_AXI_GP0 1 CONFIG.PSU__MAXIGP0__DATA_WIDTH 32 \
    CONFIG.PSU__USE__M_AXI_GP1 0 \
    CONFIG.PSU__USE__IRQ0 1 \
    CONFIG.PSU__USE__S_AXI_GP0 1 CONFIG.PSU__SAXIGP0__DATA_WIDTH 128 \
    CONFIG.PSU__USE__S_AXI_GP1 1 CONFIG.PSU__SAXIGP1__DATA_WIDTH 128 \
    CONFIG.PSU__USE__S_AXI_GP2 1 CONFIG.PSU__SAXIGP2__DATA_WIDTH 128 \
    CONFIG.PSU__USE__S_AXI_GP3 1 CONFIG.PSU__SAXIGP3__DATA_WIDTH 128 \
    CONFIG.PSU__USE__S_AXI_GP4 1 CONFIG.PSU__SAXIGP4__DATA_WIDTH 128 \
    CONFIG.PSU__USE__S_AXI_GP5 1 CONFIG.PSU__SAXIGP5__DATA_WIDTH 128 \
    CONFIG.PSU__AFI0_COHERENCY 0 CONFIG.PSU__AFI1_COHERENCY 0 \
    CONFIG.PSU__FPGA_PL0_ENABLE 1 CONFIG.PSU__CRL_APB__PL0_REF_CTRL__FREQMHZ 100]
dict for {prop val} $ps_settings {
    if {[lsearch -exact [list_property [get_bd_cells ps]] $prop] < 0} {
        error "PS IP lacks required parameter: $prop"
    }
}
set_property -dict $ps_settings [get_bd_cells ps]
report_property -all -file [file join $out ps-preset-effective.rpt] [get_bd_cells ps]

# Audit PS8 AFI width & non-coherency properties directly against 6-port DTSI contract (regids 0..11=0, 14=0)
set afi_f [open [file join $out ps-afi-audit.tsv] w]
puts $afi_f "property\tvalue"
foreach pcheck {
    CONFIG.PSU__USE__S_AXI_GP0 CONFIG.PSU__SAXIGP0__DATA_WIDTH
    CONFIG.PSU__USE__S_AXI_GP1 CONFIG.PSU__SAXIGP1__DATA_WIDTH
    CONFIG.PSU__USE__S_AXI_GP2 CONFIG.PSU__SAXIGP2__DATA_WIDTH
    CONFIG.PSU__USE__S_AXI_GP3 CONFIG.PSU__SAXIGP3__DATA_WIDTH
    CONFIG.PSU__USE__S_AXI_GP4 CONFIG.PSU__SAXIGP4__DATA_WIDTH
    CONFIG.PSU__USE__S_AXI_GP5 CONFIG.PSU__SAXIGP5__DATA_WIDTH
    CONFIG.PSU__USE__M_AXI_GP0 CONFIG.PSU__MAXIGP0__DATA_WIDTH
    CONFIG.PSU__USE__M_AXI_GP1
    CONFIG.PSU__AFI0_COHERENCY CONFIG.PSU__AFI1_COHERENCY
    CONFIG.PSU__CRL_APB__PL0_REF_CTRL__ACT_FREQMHZ
} {
    set pv [get_property $pcheck [get_bd_cells ps]]
    puts $afi_f "${pcheck}\t${pv}"
}
close $afi_f
foreach gp_i {0 1 2 3 4 5} {
    if {[get_property CONFIG.PSU__USE__S_AXI_GP${gp_i} [get_bd_cells ps]] != 1 ||
        [get_property CONFIG.PSU__SAXIGP${gp_i}__DATA_WIDTH [get_bd_cells ps]] != 128} {
        error "PS8 SAXIGP${gp_i} not configured as enabled 128-bit!"
    }
}
if {[get_property CONFIG.PSU__AFI0_COHERENCY [get_bd_cells ps]] != 0 ||
    [get_property CONFIG.PSU__AFI1_COHERENCY [get_bd_cells ps]] != 0} {
    error "PS8 HPC0/HPC1 AFI coherency must be 0 (non-snooping)!"
}
if {[get_property CONFIG.PSU__MAXIGP0__DATA_WIDTH [get_bd_cells ps]] != 32} {
    error "PS8 MAXIGP0 DATA_WIDTH must be 32!"
}

set pl_clk    [opennpu_one_pin [dict get $opennpu_board pl_clk]]
set pl_resetn [opennpu_one_pin [dict get $opennpu_board pl_resetn]]
set ref_hz_raw [get_property CONFIG.FREQ_HZ $pl_clk]
if {![string is double -strict $ref_hz_raw] || $ref_hz_raw < 99000000.0 || $ref_hz_raw > 100050000.0} {
    error "PS pl_clk0 outside ZCU102 silicon guardrail (99..100.05 MHz): $ref_hz_raw Hz"
}
set reference_hz [expr {int(round($ref_hz_raw))}]

# Exact integer MMCM output frequencies from actual PS reference_hz (UltraScale+ -2 VCO range 800..1600 MHz)
set mmcm_divclk 1
switch -- $shell_profile {
    166 { set mmcm_mult "10.000"; set mmcm_div "3.000"; set num 5.0;  set den 3.0 }
    175 { set mmcm_mult "14.000"; set mmcm_div "4.000"; set num 7.0;  set den 4.0 }
    160 { set mmcm_divclk 5; set mmcm_mult "64.000"; set mmcm_div "4.000"; set num 8.0; set den 5.0 }
    150 { set mmcm_mult "12.000"; set mmcm_div "4.000"; set num 3.0;  set den 2.0 }
    140 { set mmcm_mult "14.000"; set mmcm_div "5.000"; set num 7.0;  set den 5.0 }
    125 { set mmcm_mult "10.000"; set mmcm_div "4.000"; set num 5.0;  set den 4.0 }
}
set vco_mhz   [expr {($reference_hz / 1.0e6) * double($mmcm_mult) / double($mmcm_divclk)}]
if {$vco_mhz < 800.0 || $vco_mhz > 1600.0} {
    error "MMCM VCO out of UltraScale+ -2 legal range 800..1600 MHz: $vco_mhz MHz"
}
set matrix_hz [expr {int(round($reference_hz * 2.0 * $num / $den))}]
set shell_hz  [expr {int(round($reference_hz * $num / $den))}]
set f [open [file join $out actual-pl-clock-hz.txt] w];     puts $f $reference_hz; close $f
set f [open [file join $out actual-shell-clock-hz.txt] w];  puts $f $shell_hz;     close $f
set f [open [file join $out actual-matrix-clock-hz.txt] w]; puts $f $matrix_hz;    close $f
set f [open [file join $out clock-profile.tsv] w]
puts $f "profile\tref_hz\tmmcm_mult\tmmcm_div\tvco_mhz\tshell_hz\tmatrix_hz"
puts $f [format "%s\t%d\t%s\t%s\t%.4f\t%d\t%d" $shell_profile $reference_hz $mmcm_mult $mmcm_div $vco_mhz $shell_hz $matrix_hz]
close $f
puts [format "OPENNPU_CLOCKS: profile=%s ref=%dHz VCO=%.3fMHz shell=%dHz matrix=%dHz (MMCM %s/%s)" \
      $shell_profile $reference_hz $vco_mhz $shell_hz $matrix_hz $mmcm_mult $mmcm_div]

save_bd_design
close_project

# 2. Package 6-port 40-bit Segment-MMU shell as UserIP (exact 245 ports)
create_project -force paged_package [file join $out package-project] -part $part
set_property XPM_LIBRARIES {XPM_MEMORY} [current_project]
add_files -norecurse [dict get $opennpu_board package_sources]
set_property include_dirs [dict get $opennpu_board package_include_dirs] [current_fileset]

set f [open [dict get $opennpu_board shell_rtl] r]; set wrapper_src [read $f]; close $f
set n_sh [regexp -all {FREQ_HZ 166650000} $wrapper_src]
set n_mt [regexp -all {FREQ_HZ 333300000} $wrapper_src]
if {$n_sh != 8 || $n_mt != 1} {
    error "Expected 8 shell FREQ_HZ (core_clk + S_AXI + 6x M_AXI*) and 1 matrix FREQ_HZ in 6-port wrapper, got $n_sh / $n_mt"
}
set actual_wrapper [dict get $opennpu_board package_shell]
set f [open $actual_wrapper w]
puts -nonewline $f [string map [list \
    {FREQ_HZ 166650000} "FREQ_HZ $shell_hz" \
    {FREQ_HZ 333300000} "FREQ_HZ $matrix_hz"] $wrapper_src]
close $f
add_files -norecurse $actual_wrapper
set_property top opennpu_shell [current_fileset]
update_compile_order -fileset sources_1

ipx::package_project -root_dir [dict get $opennpu_board package_root] \
    -vendor opennpu.local -library accelerator -taxonomy /UserIP -set_current true -force
set packaged [ipx::current_core]
set_property xpm_libraries {XPM_MEMORY} $packaged
set n_ip_ports [llength [ipx::get_ports -of_objects $packaged]]
if {$n_ip_ports != 245} {
    error "OpenNPU 40-bit 6xRW shell IP port ABI mismatch: expected 245, got $n_ip_ports"
}
ipx::create_xgui_files $packaged
ipx::update_checksums $packaged
ipx::save_core $packaged
close_project

# 3. Assemble ZCU102 6-Port Block Design (4x HP0..3 + 2x HPC0..1 -> 12 DDR segments: 6 LOW + 6 HIGH)
open_project [file join $out project opennpu_zcu102.xpr]
set_property ip_repo_paths [dict get $opennpu_board package_root] [current_project]
update_ip_catalog
open_bd_design [get_files */opennpu_system.bd]
set bd        [current_bd_design]
set ps        [get_bd_cells [dict get $opennpu_board ps_cell]]
set pl_clk    [opennpu_one_pin [dict get $opennpu_board pl_clk]]
set pl_resetn [opennpu_one_pin [dict get $opennpu_board pl_resetn]]

create_bd_cell -type ip -vlnv opennpu.local:accelerator:opennpu_shell:1.0 opennpu_shell
set_property -dict [list \
    CONFIG.MAX_BURST_BEATS [dict get $opennpu_board max_burst_beats] \
    CONFIG.PA_W 40] [get_bd_cells opennpu_shell]
if {[get_property CONFIG.MAX_BURST_BEATS [get_bd_cells opennpu_shell]] != [dict get $opennpu_board max_burst_beats]} {
    error "opennpu_shell MAX_BURST_BEATS mismatch"
}
if {[get_property CONFIG.PA_W [get_bd_cells opennpu_shell]] != 40} {
    error "opennpu_shell PA_W must be 40"
}

foreach bus_name {S_AXI M_AXI M_AXI_HP1 M_AXI_HP2 M_AXI_HP3 M_AXI_HPC0 M_AXI_HPC1} {
    if {[llength [get_bd_intf_pins -quiet opennpu_shell/$bus_name]] != 1} {
        error "Missing inferred AXI interface pin opennpu_shell/$bus_name"
    }
}

# Stamp and add shared 1:2 MMCM+BUFGCE_DIV clock generator
set f [open [dict get $opennpu_board shared_clock_rtl] r]; set clk_src [read $f]; close $f
if {$shell_profile eq "160"} {
    set clk_edits [list \
        {reference_clk, FREQ_HZ 99990005}  "reference_clk, FREQ_HZ $reference_hz" \
        {shell_clk, FREQ_HZ 159984008}     "shell_clk, FREQ_HZ $shell_hz" \
        {matrix_clk, FREQ_HZ 319968016}    "matrix_clk, FREQ_HZ $matrix_hz" \
        {CLKIN1_PERIOD(10.001000)}         [format {CLKIN1_PERIOD(%.6f)} [expr {1.0e9 / $reference_hz}]]]
} else {
    set clk_edits [list \
        {reference_clk, FREQ_HZ 100000000} "reference_clk, FREQ_HZ $reference_hz" \
        {shell_clk, FREQ_HZ 166650000}     "shell_clk, FREQ_HZ $shell_hz" \
        {matrix_clk, FREQ_HZ 333300000}    "matrix_clk, FREQ_HZ $matrix_hz" \
        {CLKIN1_PERIOD(10.000)}            [format {CLKIN1_PERIOD(%.6f)} [expr {1.0e9 / $reference_hz}]] \
        {CLKFBOUT_MULT_F(10.000)}          "CLKFBOUT_MULT_F(${mmcm_mult})" \
        {CLKOUT0_DIVIDE_F(3.000)}          "CLKOUT0_DIVIDE_F(${mmcm_div})"]
}
set clk_file [file join $out opennpu_clocks_stamped.v]
set f [open $clk_file w]; puts -nonewline $f [string map $clk_edits $clk_src]; close $f
add_files -norecurse $clk_file
update_compile_order -fileset sources_1
create_bd_cell -type module -reference opennpu_clocks opennpu_clocks

opennpu_ip opennpu_control_sc xilinx.com:ip:smartconnect:*
set_property -dict [list CONFIG.NUM_SI 1 CONFIG.NUM_MI 1] [get_bd_cells opennpu_control_sc]

opennpu_ip opennpu_reset xilinx.com:ip:proc_sys_reset:*
set_property CONFIG.C_AUX_RESET_HIGH 1 [get_bd_cells opennpu_reset]

opennpu_ip opennpu_zero xilinx.com:ip:xlconstant:*
set_property -dict [list CONFIG.CONST_WIDTH 1 CONFIG.CONST_VAL 0] [get_bd_cells opennpu_zero]

# Clock & Reset wiring
connect_bd_net $pl_clk    [opennpu_one_pin opennpu_clocks/reference_clk]
connect_bd_net $pl_resetn [opennpu_one_pin opennpu_clocks/resetn]
set shell_clk  [opennpu_one_pin opennpu_clocks/shell_clk]
set matrix_clk [opennpu_one_pin opennpu_clocks/matrix_clk]
set lock_pin   [opennpu_one_pin opennpu_clocks/locked]

connect_bd_net $matrix_clk [opennpu_one_pin opennpu_shell/mat_clk]
connect_bd_net $shell_clk  [opennpu_one_pin opennpu_reset/slowest_sync_clk] \
                           [opennpu_one_pin opennpu_shell/core_clk] \
                           [opennpu_one_pin opennpu_control_sc/aclk] \
                           [opennpu_one_pin [dict get $opennpu_board hpm_clock]]
connect_bd_net $pl_resetn  [opennpu_one_pin opennpu_reset/ext_reset_in]
connect_bd_net $lock_pin   [opennpu_one_pin opennpu_reset/dcm_locked]
connect_bd_net [opennpu_one_pin opennpu_zero/dout] [opennpu_one_pin opennpu_reset/aux_reset_in] [opennpu_one_pin opennpu_reset/mb_debug_sys_rst]
connect_bd_net [opennpu_one_pin opennpu_reset/peripheral_aresetn] [opennpu_one_pin opennpu_shell/core_resetn] [opennpu_one_pin opennpu_control_sc/aresetn]

# Control AXI-Lite (HPM0_FPD -> 1x1 SmartConnect -> opennpu_shell/S_AXI @ 0xA000_0000 4 KiB)
connect_bd_intf_net [get_bd_intf_pins $ps/M_AXI_HPM0_FPD] [get_bd_intf_pins opennpu_control_sc/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins opennpu_control_sc/M00_AXI] [get_bd_intf_pins opennpu_shell/S_AXI]

set control_space [get_bd_addr_spaces -quiet $ps/Data]
set control_seg   [get_bd_addr_segs -quiet -of_objects [get_bd_intf_pins opennpu_shell/S_AXI]]
if {[llength $control_space] != 1 || [llength $control_seg] != 1} {
    error "Control address space/segment lookup failed"
}
assign_bd_address -target_address_space $control_space -offset [dict get $opennpu_board control_base] -range 4K $control_seg

# Direct 6x 128-bit RW 40-bit wiring (4x HP0..3 + 2x HPC0..1) & EXPLICIT PSU_DDR_0 (LOW) + PSU_DDR_1 (HIGH)
# Table entries: {logical_idx shell_intf ps_intf ps_clk saxigp_idx seg_prefix}
set axi_port_table {
    {0 M_AXI      S_AXI_HP0_FPD  saxihp0_fpd_aclk  2 HP0}
    {1 M_AXI_HP1  S_AXI_HP1_FPD  saxihp1_fpd_aclk  3 HP1}
    {2 M_AXI_HP2  S_AXI_HP2_FPD  saxihp2_fpd_aclk  4 HP2}
    {3 M_AXI_HP3  S_AXI_HP3_FPD  saxihp3_fpd_aclk  5 HP3}
    {4 M_AXI_HPC0 S_AXI_HPC0_FPD saxihpc0_fpd_aclk 0 HPC0}
    {5 M_AXI_HPC1 S_AXI_HPC1_FPD saxihpc1_fpd_aclk 1 HPC1}
}

set all_data_buses {}
set all_data_segs  {}
foreach row $axi_port_table {
    lassign $row port_idx intf_nm ps_intf_nm ps_clk_nm gp seg_pfx
    set ps_bus  [get_bd_intf_pins -quiet $ps/$ps_intf_nm]
    set npu_bus [get_bd_intf_pins -quiet opennpu_shell/$intf_nm]
    set low_seg [get_bd_addr_segs -quiet $ps/SAXIGP${gp}/${seg_pfx}_DDR_LOW]
    set hi_seg  [get_bd_addr_segs -quiet $ps/SAXIGP${gp}/${seg_pfx}_DDR_HIGH]
    if {[llength $ps_bus] != 1 || [llength $npu_bus] != 1 || [llength $low_seg] != 1 || [llength $hi_seg] != 1} {
        set avail [get_bd_addr_segs -quiet $ps/SAXIGP${gp}/*]
        error "Missing port ${port_idx} (${seg_pfx}) interface or DDR_LOW/DDR_HIGH segment (ps=[llength $ps_bus] npu=[llength $npu_bus] low=[llength $low_seg] hi=[llength $hi_seg] avail=$avail)"
    }
    connect_bd_net $shell_clk [opennpu_one_pin $ps/$ps_clk_nm]
    connect_bd_intf_net $npu_bus $ps_bus
    set m_space [get_bd_addr_spaces -quiet -of_objects $npu_bus]
    if {[llength $m_space] != 1} { error "Missing BD address space for opennpu_shell/$intf_nm" }

    # Map BOTH PSU_DDR_0 (0x00_0000_0000, 2 GiB) AND PSU_DDR_1 (0x08_0000_0000, full High DDR aperture)
    set hi_max_range [get_property RANGE $hi_seg]
    if {$hi_max_range eq "" || [expr {$hi_max_range < 0x80000000}]} {
        error "${seg_pfx}_DDR_HIGH slave segment range unexpectedly small: $hi_max_range"
    }
    puts "OPENNPU_${seg_pfx}_DDR_HIGH: slave_range=$hi_max_range -> mapping at offset 0x0800000000"
    create_bd_addr_seg -range 0x80000000    -offset 0x0000000000 $m_space $low_seg SEG_${seg_pfx}_DDR_LOW
    create_bd_addr_seg -range $hi_max_range -offset 0x0800000000 $m_space $hi_seg  SEG_${seg_pfx}_DDR_HIGH

    # Explicitly exclude ALL non-DDR slave segments (OCM/QSPI/PCIE_LOW/LPS_OCM/etc.) on all 6 ports
    set excl_cnt 0
    foreach other_seg [get_bd_addr_segs -quiet $ps/SAXIGP${gp}/*] {
        if {$other_seg ne $low_seg && $other_seg ne $hi_seg} {
            exclude_bd_addr_seg $other_seg -target_address_space $m_space
            incr excl_cnt
        }
    }
    if {$excl_cnt < 1} {
        error "Expected non-DDR slave segments to exclude on ${seg_pfx}, found $excl_cnt"
    }
    lappend all_data_buses $ps_bus $npu_bus
    lappend all_data_segs [get_bd_addr_segs $m_space/SEG_${seg_pfx}_DDR_LOW] \
                          [get_bd_addr_segs $m_space/SEG_${seg_pfx}_DDR_HIGH]
}

# Interrupt binding (core_irq || mmu_fault_irq -> ps/pl_ps_irq0, verified 1-bit scalar)
set irq_pin [opennpu_one_pin $ps/pl_ps_irq0]
if {[get_property LEFT $irq_pin] ni {0 ""} || [get_property RIGHT $irq_pin] ni {0 ""}} {
    error "Unexpected pl_ps_irq0 width: LEFT=[get_property LEFT $irq_pin] RIGHT=[get_property RIGHT $irq_pin]"
}
connect_bd_net [opennpu_one_pin opennpu_shell/irq] $irq_pin

validate_bd_design

# Audit & export BD metadata (clocks, ALL 12 endpoints = 6 PS + 6 shell 128b RW 40-bit, exact 12 DDR segs)
if {[llength $all_data_buses] != 12} { error "Expected 12 data endpoints (6 PS + 6 shell), got [llength $all_data_buses]" }
if {[llength $all_data_segs] != 12}  { error "Expected exact 12 assigned DDR segments (6 LOW + 6 HIGH), got [llength $all_data_segs]" }

set f [open [file join $out hp-ports.tsv] w]
puts $f "pin\tdata_width\taddr_width\trw_mode\tfreq_hz"
foreach bus $all_data_buses {
    set dw [get_property CONFIG.DATA_WIDTH $bus]
    set aw [get_property CONFIG.ADDR_WIDTH $bus]
    set rw [get_property CONFIG.READ_WRITE_MODE $bus]
    set fq [get_property CONFIG.FREQ_HZ $bus]
    if {$dw != 128 || $rw ne "READ_WRITE" || $fq != $shell_hz} {
        error "data bus property mismatch on $bus: dw=$dw aw=$aw rw=$rw fq=$fq (expected 128/READ_WRITE/$shell_hz)"
    }
    if {[string match "*opennpu_shell*" $bus]} {
        if {$aw != 40} { error "opennpu_shell master ADDR_WIDTH must be 40 on $bus, got $aw" }
    } else {
        if {$aw < 40}  { error "PS slave ADDR_WIDTH must be >= 40 on $bus, got $aw" }
    }
    puts $f "$bus\t$dw\t$aw\t$rw\t$fq"
}
close $f

# Assert 32-bit control endpoints and exact MMIO base 0xA0000000 / range 0x1000
foreach cbus [list [get_bd_intf_pins $ps/M_AXI_HPM0_FPD] [get_bd_intf_pins opennpu_shell/S_AXI]] {
    set cdw [get_property CONFIG.DATA_WIDTH $cbus]
    if {$cdw != 32} { error "Control AXI endpoint $cbus DATA_WIDTH must be 32, got $cdw" }
}
set assigned_ctrl [get_bd_addr_segs -quiet -of_objects $control_space -filter {NAME =~ *opennpu_shell*}]
if {[llength $assigned_ctrl] != 1} { error "Cannot uniquely recover opennpu_shell MMIO segment" }
set actual_base  [get_property OFFSET $assigned_ctrl]
set actual_range [get_property RANGE  $assigned_ctrl]
if {[expr {$actual_base != 0xA0000000}] || [expr {$actual_range != 0x1000}]} {
    error "Unexpected opennpu_shell MMIO mapping: OFFSET=$actual_base RANGE=$actual_range (expected 0xA0000000 / 0x1000)"
}

set low_cnt 0
set hi_cnt  0
set f [open [file join $out runtime-addresses.tsv] w]
puts $f "interface\toffset\trange\tsegment\tddr_region"
puts $f "mmio\t$actual_base\t$actual_range\t$assigned_ctrl\tHPM0_FPD"
foreach seg $all_data_segs {
    set off [get_property OFFSET $seg]
    set rng [get_property RANGE  $seg]
    set nm  [get_property NAME   $seg]
    if {[string match "*DDR_HIGH*" $nm]} {
        if {[expr {$off != 0x0800000000}] || [expr {$rng < 0x80000000}]} {
            error "Invalid PSU_DDR_1 HIGH segment $seg: OFFSET=$off RANGE=$rng"
        }
        set reg "PSU_DDR_1"
        incr hi_cnt
    } else {
        if {[expr {$off != 0x0000000000}] || [expr {$rng != 0x80000000}]} {
            error "Invalid PSU_DDR_0 LOW segment $seg: OFFSET=$off RANGE=$rng"
        }
        set reg "PSU_DDR_0"
        incr low_cnt
    }
    puts $f "dma\t$off\t$rng\t$seg\t$reg"
}
close $f
if {$low_cnt != 6 || $hi_cnt != 6} {
    error "Expected 6 PSU_DDR_0 LOW + 6 PSU_DDR_1 HIGH segments, got low=$low_cnt hi=$hi_cnt"
}

foreach addr_file {bd-addresses.txt address_map.txt} {
    set f [open [file join $out $addr_file] w]
    foreach seg [get_bd_addr_segs -hierarchical] {
        set off [get_property OFFSET $seg]
        set rng [get_property RANGE  $seg]
        puts $f "$seg OFFSET=$off RANGE=$rng"
    }
    close $f
}

set aux_high [get_property CONFIG.C_AUX_RESET_HIGH [get_bd_cells opennpu_reset]]
set ext_high [get_property CONFIG.C_EXT_RESET_HIGH [get_bd_cells opennpu_reset]]
if {$aux_high != 1 || $ext_high != 0} {
    error "Reset polarity mismatch: AUX=$aux_high (exp 1) EXT=$ext_high (exp 0)"
}
set f [open [file join $out reset-effective.txt] w]
puts $f "C_AUX_RESET_HIGH=$aux_high C_EXT_RESET_HIGH=$ext_high dcm_locked=$lock_pin"
close $f

save_bd_design
write_bd_tcl -force [file join $out opennpu-generated-bd.tcl]
set bd_files [get_files -quiet */$bd.bd]
if {[llength $bd_files] != 1} { error "Ambiguous BD file list" }
generate_target all $bd_files

set wrappers [make_wrapper -files $bd_files -top]
add_files -norecurse $wrappers
set_property top ${bd}_wrapper [current_fileset]
update_compile_order -fileset sources_1

opennpu_stage BD_VALIDATED_NO_BITSTREAM
if {$stop_after eq "bd"} {
    close_project
    return
}

# 4. Synthesis (-flatten_hierarchy rebuilt; preserves module hierarchy for Pblocks & 0-waiver CDC Tcl!)
opennpu_stage SYNTHESIS
set_property STEPS.SYNTH_DESIGN.ARGS.FLATTEN_HIERARCHY rebuilt [get_runs synth_1]
foreach run [get_runs -filter {IS_SYNTHESIS == 1}] {
    set_property STEPS.SYNTH_DESIGN.TCL.PRE $thread_hook $run
}
launch_runs synth_1 -jobs [expr {min($threads,2)}]
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {
    error "Synthesis run synth_1 failed: [get_property STATUS [get_runs synth_1]]"
}
open_run synth_1
write_checkpoint -force [file join $out synthesized.dcp]
report_utilization -file [file join $out synth-utilization.rpt]
report_utilization -hierarchical -hierarchical_depth 4 -file [file join $out synth-utilization-hier.rpt]
set _bbs [get_cells -quiet -hier -filter {IS_BLACKBOX}]
set _bbf [open [file join $out blackboxes-synth.rpt] w]
if {[llength $_bbs] == 0} { puts $_bbf "NONE" } else {
    foreach c $_bbs { puts $_bbf "[get_property NAME $c] ([get_property REF_NAME $c])" }
}
close $_bbf
if {[llength $_bbs]} { error "Unresolved cells, see blackboxes-synth.rpt" }
# Inventory the rebuilt hierarchy for the source coverage audit.
set inventory [open [file join $out synth-hierarchy.tsv] w]
puts $inventory "instance\treference\toriginal"
foreach cell [get_cells -quiet -hier -filter {IS_PRIMITIVE == 0}] {
    puts $inventory "[get_property NAME $cell]\t[get_property REF_NAME $cell]\t[get_property -quiet ORIG_REF_NAME $cell]"
}
close $inventory
close_design
close_project

if {$stop_after ne "bd"} {
    # Non-destructive in-memory 0-waiver CDC & constraint dry-run on synthesized.dcp!
    set cdc_xdc [dict get $opennpu_board cdc_xdc]
    open_checkpoint [file join $out synthesized.dcp]
    source $cdc_xdc
    opt_design
    report_utilization -file [file join $out opt-utilization.rpt]
    report_cdc -details -no_waiver -file [file join $out synth-cdc-zero-waiver.rpt]
    report_waivers -type CDC -file [file join $out synth-cdc-waivers.rpt]
    report_clocks -file [file join $out synth-clocks.rpt]
    check_timing -verbose -file [file join $out synth-check-timing.rpt]
    report_timing -group {**async_default**} -delay_type max -max_paths 10 -file [file join $out synth-recovery.rpt]
    report_timing -group {**async_default**} -delay_type min -max_paths 10 -file [file join $out synth-removal.rpt]
    close_design
    opennpu_stage SYNTHESIS_COMPLETE_NO_BITSTREAM
    return
}
