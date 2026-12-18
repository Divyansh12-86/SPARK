vlib work
vlog -work work -sv +incdir+../rtl/bus ../rtl/bus/axi4_pkg.sv \
    ../rtl/mem_subsys/dram_ctrl_model.sv \
    ../tb/unit/tb_dram_ctrl_model.sv
vsim -c -voptargs="+acc" work.tb_dram_ctrl_model -do "run -all; quit -f"
