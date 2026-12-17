# Related shell and matrix clocks, five dual-clock FIFOs and their reset synchronizers.
# Match every path explicitly. The delay and skew limits are below one fast period.
# 1. Shared 1:2 MMCM+BUFGCE_DIV CLOCK_DELAY_GROUP (aligns shell_clk & matrix_clk clock roots)
set _opennpu_clk_nets {}
set _opennpu_clocks {}
foreach _div {slow fast} {
    set _pat [format {(^|.*/)opennpu_clocks/.*%s_buffer/O$} $_div]
    set _pin [get_pins -hierarchical -quiet -regexp $_pat]
    if {[llength $_pin] != 1} {
        error "opennpu_cdc_reset.tcl: Expected unique opennpu_clocks ${_div}_buffer/O pin, got [llength $_pin]"
    }
    set _clk [get_clocks -quiet -of_objects $_pin]
    if {[llength $_clk] != 1} {
        error "opennpu_cdc_reset.tcl: Expected unique clock on $_pin, got [llength $_clk]"
    }
    set _net [get_nets -quiet -of_objects $_pin]
    if {[llength $_net] != 1} {
        error "opennpu_cdc_reset.tcl: Expected unique net on $_pin, got [llength $_net]"
    }
    lappend _opennpu_clocks $_clk
    lappend _opennpu_clk_nets $_net
}
set_property CLOCK_DELAY_GROUP OPENNPU_SHARED_ROOT $_opennpu_clk_nets
puts "OPENNPU_CDC: CLOCK_DELAY_GROUP OPENNPU_SHARED_ROOT bound to $_opennpu_clk_nets (clocks=$_opennpu_clocks)"

# 2. All 5 morph_fe async FIFOs (10 Gray CDC buses + 5 LUTRAM->out_data crossings)
#    max_delay=2.500 ns & bus_skew=2.000 ns strictly < T_mat(349.965 MHz)=2.857 ns.
set _morph_fifos {u_slot_cmd_fifo u_slot_done_fifo u_a_wr_fifo u_b_wr_fifo u_res_fifo}
set _gray_groups 0
foreach _fifo $_morph_fifos {
    set _wr_gray   [get_cells -quiet -hier -regexp [format {.*%s.*write_gray_reg\[[0-9]+\]$} $_fifo]]
    set _wr_stage1 [get_cells -quiet -hier -regexp [format {.*%s.*write_sync1_reg\[[0-9]+\]$} $_fifo]]
    set _rd_gray   [get_cells -quiet -hier -regexp [format {.*%s.*read_gray_reg\[[0-9]+\]$} $_fifo]]
    set _rd_stage1 [get_cells -quiet -hier -regexp [format {.*%s.*read_sync1_reg\[[0-9]+\]$} $_fifo]]
    set _mem_cells [get_cells -quiet -hier -filter [format {NAME =~ *%s*memory_reg* && IS_SEQUENTIAL} $_fifo]]
    set _out_cells [get_cells -quiet -hier -filter [format {NAME =~ *%s*out_data_reg* && IS_SEQUENTIAL} $_fifo]]

    if {[llength $_wr_gray] == 0 || [llength $_wr_stage1] == 0 || [llength $_rd_gray] == 0 || [llength $_rd_stage1] == 0} {
        error "opennpu_cdc_reset.tcl: Gray CDC registers missing in ${_fifo}! wr_gray=[llength $_wr_gray] wr_s1=[llength $_wr_stage1] rd_gray=[llength $_rd_gray] rd_s1=[llength $_rd_stage1]"
    }
    if {[llength $_wr_gray] != [llength $_wr_stage1] || [llength $_rd_gray] != [llength $_rd_stage1]} {
        error "opennpu_cdc_reset.tcl: Gray CDC width mismatch in ${_fifo}! wr=[llength $_wr_gray]/[llength $_wr_stage1] rd=[llength $_rd_gray]/[llength $_rd_stage1]"
    }
    if {[llength $_mem_cells] == 0 || [llength $_out_cells] == 0} {
        error "opennpu_cdc_reset.tcl: LUTRAM/out_data cells missing in ${_fifo}! mem=[llength $_mem_cells] out=[llength $_out_cells]"
    }

    set_max_delay -datapath_only -from $_wr_gray -to $_wr_stage1 2.500
    set_bus_skew  -from $_wr_gray -to $_wr_stage1 2.000
    set_max_delay -datapath_only -from $_rd_gray -to $_rd_stage1 2.500
    set_bus_skew  -from $_rd_gray -to $_rd_stage1 2.000
    set_max_delay -datapath_only -from $_mem_cells -to $_out_cells 2.500
    incr _gray_groups 2
    puts "OPENNPU_GRAY fifo=$_fifo dir=write src=[llength $_wr_gray] dst=[llength $_wr_stage1]"
    puts "OPENNPU_GRAY fifo=$_fifo dir=read src=[llength $_rd_gray] dst=[llength $_rd_stage1]"
    puts "OPENNPU_CDC: constrained ${_fifo} (gray_w=[llength $_wr_gray], mem=[llength $_mem_cells], out=[llength $_out_cells])"
}

if {$_gray_groups != 10} { error "Expected ten directed Gray bus groups" }
puts "OPENNPU_CDC fifos=[llength $_morph_fifos] gray_groups=$_gray_groups"

# 3a. Inter-clock 0-waiver CDC-11-clean reset bridge: mat_rst_src_q_reg (core_clk, fanout=1) -> mat_rst_pipe_reg[0:1]/CLR (mat_clk)
set _mfe_src_q   [get_cells -quiet -hier -regexp {.*morph_fe/mat_rst_src_q_reg$}]
set _mfe_mat_clr [get_pins  -quiet -hier -regexp {.*morph_fe/mat_rst_pipe_reg\[[01]\]/CLR$}]
if {[llength $_mfe_src_q] != 1 || [llength $_mfe_mat_clr] != 2} {
    error "opennpu_cdc_reset.tcl: Expected 1 mat_rst_src_q_reg and 2 mat_rst_pipe_reg/CLR pins, got src=[llength $_mfe_src_q] clr=[llength $_mfe_mat_clr]"
}
set_false_path -from $_mfe_src_q -to $_mfe_mat_clr
puts "OPENNPU_CDC: inter-clock reset false_path -from $_mfe_src_q to [llength $_mfe_mat_clr] mat_rst_pipe_reg/CLR pins"

# 3b. Intra-clock core_clk async reset synchronizer CLR pins from unique proc_sys_reset FDRE_PER_N cell
#     (Uses -from <cell>, NEVER -through <pin>, per UG903 / Physopt 32-894 so FDRE_PER_N replicates freely!)
set _rst_name {opennpu_system_i/opennpu_reset/U0/ACTIVE_LOW_PR_OUT_DFF[0].FDRE_PER_N}
set _rst_src [get_cells -quiet $_rst_name]
if {[llength $_rst_src] != 1} {
    error "opennpu_cdc_reset.tcl: Expected exactly 1 opennpu_reset FDRE_PER_N cell, found [llength $_rst_src]"
}
set _src_q_clr [get_pins -quiet -of_objects $_mfe_src_q -filter {REF_PIN_NAME == CLR || REF_PIN_NAME == PRE}]
if {[llength $_src_q_clr] != 1} {
    error "opennpu_cdc_reset.tcl: Expected 1 CLR/PRE pin on mat_rst_src_q_reg, got [llength $_src_q_clr]"
}
set _core_fifo_pipes [get_cells -quiet -hier -regexp {.*morph_fe/((u_a_wr_fifo|u_b_wr_fifo|u_slot_cmd_fifo)/write_reset_pipe_reg|(u_slot_done_fifo|u_res_fifo)/read_reset_pipe_reg)\[[01]\]$}]
if {[llength $_core_fifo_pipes] != 10} {
    error "opennpu_cdc_reset.tcl: Expected 10 core_clk FIFO reset_pipe_reg cells, got [llength $_core_fifo_pipes]"
}
set _core_fifo_clr [get_pins -quiet -of_objects $_core_fifo_pipes -filter {REF_PIN_NAME == CLR || REF_PIN_NAME == PRE}]
if {[llength $_core_fifo_clr] != 10} {
    error "opennpu_cdc_reset.tcl: Expected 10 core_clk FIFO reset_pipe_reg CLR/PRE pins, got [llength $_core_fifo_clr]"
}
set _core_async_clr [concat $_src_q_clr $_core_fifo_clr]
set_false_path -from $_rst_src -to $_core_async_clr
puts "OPENNPU_CDC: core_clk async reset false_path -from $_rst_src to [llength $_core_async_clr] CLR/PRE pins (1 mat_rst_src_q + 10 FIFO core pipes)"

# 4. Prevent high-fanout local mat_clk reset nets from consuming global clock buffers
set _rst_nets [get_nets -quiet -hier -filter {NAME =~ *mat_rst_pipe* || NAME =~ *mpe_mat_rst*}]
if {[llength $_rst_nets] == 0} {
    error "opennpu_cdc_reset.tcl: Missing local reset nets for CLOCK_BUFFER_TYPE NONE"
}
set_property CLOCK_BUFFER_TYPE NONE $_rst_nets
puts "OPENNPU_CDC: CLOCK_BUFFER_TYPE NONE applied to [llength $_rst_nets] local mat_rst nets"
