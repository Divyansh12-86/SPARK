vlib work
vlog -work work -sv +incdir+../rtl/bus ../rtl/bus/axi4_pkg.sv \
    ../rtl/mem_subsys/l2_cache.sv \
    ../tb/unit/tb_l2_cache.sv
vsim -c -voptargs="+acc" work.tb_l2_cache -do "run -all; quit -f"
