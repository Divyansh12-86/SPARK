# ============================================================================
# Non-Project Vivado 2019.2 Implementation & Bitstream Flow for Nexys A7-100T
# Usage: vivado -mode batch -source fpga/build_nexys_a7.tcl -tclargs <out_dir>
# ============================================================================

set_param general.maxThreads 2

set script_dir [file dirname [file normalize [info script]]]
set spark_dir  [file normalize "$script_dir/.."]
if { $argc >= 1 } {
    set out_dir [file normalize [lindex $argv 0]]
} else {
    set out_dir [file normalize "$spark_dir/../spark-audit/fpga_build"]
}
file mkdir $out_dir
cd $spark_dir

puts "=== SPARK Nexys A7-100T Build ==="
puts "SPARK_DIR : $spark_dir"
puts "OUT_DIR   : $out_dir"

set part "xc7a100tcsg324-1"
set top  "spark_nexys_a7_top"

# Read all SystemVerilog RTL sources
read_verilog -sv [list \
    rtl/pkg/riscv_pkg.sv \
    rtl/core/alu.sv \
    rtl/core/reg_file.sv \
    rtl/core/imm_gen.sv \
    rtl/core/ctrl_unit.sv \
    rtl/core/alu_ctrl.sv \
    rtl/core/branch_unit.sv \
    rtl/core/pc_reg.sv \
    rtl/core/instr_mem.sv \
    rtl/core/data_mem.sv \
    rtl/core/if_id_reg.sv \
    rtl/core/id_ex_reg.sv \
    rtl/core/ex_mem_reg.sv \
    rtl/core/mem_wb_reg.sv \
    rtl/core/forwarding_unit.sv \
    rtl/core/hazard_unit.sv \
    rtl/core/csr_file.sv \
    rtl/core/trap_ctrl.sv \
    rtl/core/tlb.sv \
    rtl/core/mmu_sv32.sv \
    rtl/core/icache.sv \
    rtl/core/dcache.sv \
    rtl/core/cpu_pipe.sv \
    rtl/core/custom_decoder.sv \
    rtl/periph/uart.sv \
    rtl/periph/clint.sv \
    rtl/periph/plic.sv \
    rtl/mem/main_ram.sv \
    rtl/periph/ramdisk.sv \
    rtl/periph/vga_ctrl.sv \
    rtl/periph/bus_interconnect.sv \
    rtl/pim/pim_buffer.sv \
    rtl/pim/pim_simd_alu.sv \
    rtl/pim/pim_ctrl.sv \
    rtl/pim/pim_top.sv \
    rtl/top/spark_soc_top.sv \
    rtl/top/spark_nexys_a7_top.sv \
]

# Read board constraints
read_xdc fpga/nexys_a7_100t.xdc

# Synthesis
synth_design -top $top -part $part -flatten_hierarchy rebuilt
report_utilization -hierarchical -hierarchical_depth 2 -file "$out_dir/post_synth_util.rpt"
write_checkpoint -force "$out_dir/post_synth.dcp"

# Optimization & Placement
opt_design
place_design
write_checkpoint -force "$out_dir/post_place.dcp"

# Physical Optimization (run if setup timing < 0)
set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
puts "POST-PLACE WNS: $wns ns"
if { $wns < 0 } {
    puts "Running phys_opt_design..."
    phys_opt_design
}

# Routing
route_design
write_checkpoint -force "$out_dir/post_route.dcp"

# Post-Route Reports
report_utilization -hierarchical -hierarchical_depth 2 -file "$out_dir/post_route_util.rpt"
report_timing_summary -delay_type min_max -max_paths 5 -file "$out_dir/post_route_timing.rpt"
report_clocks -file "$out_dir/post_route_clocks.rpt"
report_io -file "$out_dir/post_route_io.rpt"
report_drc -file "$out_dir/post_route_drc.rpt"
report_route_status -file "$out_dir/post_route_status.rpt"

# Write Bitstream
write_bitstream -force "$out_dir/spark_nexys_a7.bit"

puts "=== BUILD COMPLETE: $out_dir/spark_nexys_a7.bit ==="
