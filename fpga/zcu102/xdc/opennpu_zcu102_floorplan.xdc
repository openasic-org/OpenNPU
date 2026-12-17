# Source from place.tcl after optimization. The 140 MHz profile uses wide_mpe_sep_mfe.
# Soft regions leave the router free to cross boundaries. All members must resolve.
proc opennpu_soft_pb {name ranges members} {
    if {[llength $members] == 0} { error "Empty Pblock membership: $name" }
    set pb [create_pblock $name]
    resize_pblock $pb -add $ranges
    set_property IS_SOFT true $pb
    set_property EXCLUDE_PLACEMENT false $pb
    set_property CONTAIN_ROUTING false $pb
    add_cells_to_pblock $pb $members
    return $pb
}

set c_mpe [get_cells -quiet -hier -filter {NAME =~ */opennpu_shell/inst/core/morph_array}]
set c_mfe [get_cells -quiet -hier -filter {NAME =~ */opennpu_shell/inst/core/morph_fe}]
set c_vpu [get_cells -quiet -hier -filter {NAME =~ */opennpu_shell/inst/core/vpu_bridge}]
if {[llength $c_mpe] != 1 || [llength $c_mfe] != 1 || [llength $c_vpu] != 1} { error "Pblock lookup failed" }
set _rel_ffs [get_cells -quiet {opennpu_system_i/opennpu_clocks/inst/release_sync_reg[0] opennpu_system_i/opennpu_clocks/inst/release_sync_reg[1]}]
if {[llength $_rel_ffs] != 2} { error "Expected two release synchronizer registers, got [llength $_rel_ffs]" }

set _pbs {}
if {$fp_mode eq "relaxed_mfe_vpu"} {
    lappend _pbs [opennpu_soft_pb pblock_release {CLOCKREGION_X0Y3:CLOCKREGION_X3Y3} $_rel_ffs]
    lappend _pbs [opennpu_soft_pb pblock_mpe     {CLOCKREGION_X1Y0:CLOCKREGION_X3Y2} $c_mpe]
} elseif {$fp_mode eq "free_compute"} {
    lappend _pbs [opennpu_soft_pb pblock_release {CLOCKREGION_X0Y3:CLOCKREGION_X3Y3} $_rel_ffs]
} elseif {$fp_mode eq "wide_mpe_sep_mfe"} {
    lappend _pbs [opennpu_soft_pb pblock_mpe {CLOCKREGION_X0Y0:CLOCKREGION_X3Y2} $c_mpe]
    set pb_mfe [opennpu_soft_pb pblock_mfe {CLOCKREGION_X0Y3:CLOCKREGION_X3Y3} $c_mfe]
    add_cells_to_pblock $pb_mfe $_rel_ffs
    lappend _pbs $pb_mfe
} else {
    lappend _pbs [opennpu_soft_pb pblock_mpe {CLOCKREGION_X1Y0:CLOCKREGION_X3Y2} $c_mpe]
    set pb_mfe [opennpu_soft_pb pblock_mfe {CLOCKREGION_X0Y3:CLOCKREGION_X3Y3} $c_mfe]
    add_cells_to_pblock $pb_mfe $_rel_ffs
    lappend _pbs $pb_mfe
    lappend _pbs [opennpu_soft_pb pblock_vpu {CLOCKREGION_X0Y4:CLOCKREGION_X3Y6} $c_vpu]
}
puts "OPENNPU_FLOORPLAN: fp_mode=$fp_mode pblocks=[join [get_property NAME $_pbs] ,] count=[llength $_pbs]"
