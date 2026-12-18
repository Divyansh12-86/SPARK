vlib work
vlog -work work -sv +incdir+../rtl/bus ../rtl/bus/axi4_pkg.sv \
    ../rtl/mem_subsys/dram_ctrl_model.sv \
    ../rtl/storage/blk_dma_ctrl.sv \
    ../tb/unit/tb_blk_dma_ctrl.sv

vsim -c -voptargs="+acc" work.tb_blk_dma_ctrl -do "run -all; quit -f"
