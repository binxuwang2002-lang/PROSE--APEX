# =============================================================================
# Makefile for the CEFE / PPU-APEX admission-scoring RTL
#
#   make sim     Compile + run the testbench under Icarus Verilog (iverilog).
#                Verifies the 9-cycle admit / 4-cycle reject latency claims.
#   make synth   Run Cadence Genus (or Synopsys DC) synthesis on the datapath.
#                Requires a TSMC N7 (or compatible) standard-cell library; edit
#                synth/synthesize_apex.tcl to point at your PDK.
#   make wave    Open the dumped waveform in GTKWave.
#   make clean   Remove simulation byproducts.
#
# Tool versions used for the paper: Icarus Verilog 12.0; Synopsys DC / Cadence
# Genus against the ASAP7 7 nm library at 1 GHz.
# =============================================================================

IVERILOG ?= iverilog
VVP      ?= vvp
GTKWAVE  ?= gtkwave

# Synthesis order matters: leaf modules before the top level and testbench.
RTL_CORE = \
	ICG.sv \
	APEX_EXPERT_BANK.sv \
	APEX_PCM.sv \
	APEX_MAC_ARRAY.sv \
	APEX_TOPK_HEAP.sv \
	APEX_WEIGHT_UPDATE.sv \
	APEX_PIPELINE_CTRL.sv \
	APEX_PIPELINE.sv

RTL_TB   = APEX_PIPELINE_TB.sv

SIM_BIN  = apex_pipeline_sim
VCD      = apex_pipeline.vcd

.PHONY: sim synth wave clean

sim: $(SIM_BIN)
	@echo "=== Running APEX pipeline testbench ==="
	$(VVP) $(SIM_BIN)

$(SIM_BIN): $(RTL_CORE) $(RTL_TB)
	$(IVERILOG) -g2012 -o $(SIM_BIN) $(RTL_CORE) $(RTL_TB)

synth:
	@echo "=== Launching synthesis (edit synth/synthesize_apex.tcl for your PDK) ==="
	cd synth && genus -files synthesize_apex.tcl

wave: $(VCD)
	$(GTKWAVE) $(VCD) &

clean:
	rm -f $(SIM_BIN) $(VCD)
	rm -rf synth/../results
