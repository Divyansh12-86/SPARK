vlib work
vlog -work work -sv +incdir+../rtl/bus ../rtl/bus/axi4_pkg.sv \
    ../rtl/mem_subsys/dram_ctrl_model.sv \
    ../rtl/gpu/gpu_2d_top.sv \
    ../tb/unit/tb_gpu_2d.sv

vsim -c -voptargs="+acc" work.tb_gpu_2d -do "run -all; quit -f"
