vlib work
vlog -work work -sv +incdir+../rtl/bus ../rtl/bus/axi4_pkg.sv \
    ../rtl/bus/axi4_xbar.sv \
    ../rtl/bus/axi4_to_lite.sv \
    ../tb/unit/tb_axi4_xbar.sv
vsim -c -voptargs="+acc" work.tb_axi4_xbar -do "run -all; quit -f"
