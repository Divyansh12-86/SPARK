vlib work
vlog -work work -sv +incdir+../rtl/pkg +incdir+../rtl/bus ../rtl/pkg/riscv_pkg.sv \
    ../rtl/bus/axi4_pkg.sv \
    ../rtl/core/alu.sv \
    ../rtl/core/reg_file.sv \
    ../rtl/core/imm_gen.sv \
    ../rtl/core/ctrl_unit.sv \
    ../rtl/core/alu_ctrl.sv \
    ../rtl/core/branch_unit.sv \
    ../rtl/core/pc_reg.sv \
    ../rtl/core/instr_mem.sv \
    ../rtl/core/data_mem.sv \
    ../rtl/core/if_id_reg.sv \
    ../rtl/core/id_ex_reg.sv \
    ../rtl/core/ex_mem_reg.sv \
    ../rtl/core/mem_wb_reg.sv \
    ../rtl/core/forwarding_unit.sv \
    ../rtl/core/hazard_unit.sv \
    ../rtl/core/csr_file.sv \
    ../rtl/core/trap_ctrl.sv \
    ../rtl/core/tlb.sv \
    ../rtl/core/mmu_sv32.sv \
    ../rtl/core/icache.sv \
    ../rtl/core/dcache.sv \
    ../rtl/core/cpu_pipe.sv \
    ../rtl/core/custom_decoder.sv \
    ../rtl/periph/uart.sv \
    ../rtl/periph/clint.sv \
    ../rtl/periph/plic.sv \
    ../rtl/periph/ramdisk.sv \
    ../rtl/periph/vga_ctrl.sv \
    ../rtl/periph/perf_counters.sv \
    ../rtl/periph/bus_interconnect.sv \
    ../rtl/bus/axi4_xbar.sv \
    ../rtl/bus/axi4_to_lite.sv \
    ../rtl/mem_subsys/l2_cache.sv \
    ../rtl/mem_subsys/dram_ctrl_model.sv \
    ../rtl/storage/blk_dma_ctrl.sv \
    ../rtl/gpu/gpu_2d_top.sv \
    ../rtl/pim/pim_buffer.sv \
    ../rtl/pim/pim_simd_alu.sv \
    ../rtl/pim/pim_ctrl.sv \
    ../rtl/pim/pim_top.sv \
    ../rtl/top/spark_soc_top.sv \
    ../tb/system/tb_spark_xv6_boot.sv

vsim -c -voptargs="+acc" work.tb_spark_xv6_boot -do "run -all; quit -f"
