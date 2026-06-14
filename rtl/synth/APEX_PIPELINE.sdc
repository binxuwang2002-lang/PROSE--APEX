#=============================================================================
# APEX Pipeline Design Constraints
# Technology: TSMC N7 (7nm FinFET)
# Target: 1GHz (1ns period)
#=============================================================================

#-----------------------------------------------------------------------------
# Clock Definition
#-----------------------------------------------------------------------------
create_clock -name clk -period 1.0 [get_ports clk]

set_clock_uncertainty -setup 0.05 [get_clocks clk]
set_clock_uncertainty -hold 0.02 [get_clocks clk]
set_clock_transition 0.03 [get_clocks clk]

#-----------------------------------------------------------------------------
# Input Delays
# Command ring interface (from MMIO — relatively relaxed)
#-----------------------------------------------------------------------------
set_input_delay -clock clk -max 0.10 [get_ports cmd_chunk_id]
set_input_delay -clock clk -min 0.02 [get_ports cmd_chunk_id]
set_input_delay -clock clk -max 0.10 [get_ports cmd_epoch]
set_input_delay -clock clk -min 0.02 [get_ports cmd_epoch]
set_input_delay -clock clk -max 0.10 [get_ports cmd_namespace]
set_input_delay -clock clk -min 0.02 [get_ports cmd_namespace]
set_input_delay -clock clk -max 0.10 [get_ports cmd_priority]
set_input_delay -clock clk -min 0.02 [get_ports cmd_priority]
set_input_delay -clock clk -max 0.08 [get_ports cmd_valid]
set_input_delay -clock clk -min 0.02 [get_ports cmd_valid]

# Feedback interface (asynchronous, relaxed timing)
set_input_delay -clock clk -max 0.15 [get_ports fb_chunk_id]
set_input_delay -clock clk -min 0.02 [get_ports fb_chunk_id]
set_input_delay -clock clk -max 0.15 [get_ports fb_attention_mass]
set_input_delay -clock clk -min 0.02 [get_ports fb_attention_mass]
set_input_delay -clock clk -max 0.15 [get_ports fb_expert_id]
set_input_delay -clock clk -min 0.02 [get_ports fb_expert_id]
set_input_delay -clock clk -max 0.10 [get_ports fb_valid]
set_input_delay -clock clk -min 0.02 [get_ports fb_valid]

# Backpressure signals
set_input_delay -clock clk -max 0.08 [get_ports cpl_ready]
set_input_delay -clock clk -min 0.02 [get_ports cpl_ready]
set_input_delay -clock clk -max 0.08 [get_ports dma_ready]
set_input_delay -clock clk -min 0.02 [get_ports dma_ready]

# Residency management
set_input_delay -clock clk -max 0.10 [get_ports res_set_id]
set_input_delay -clock clk -min 0.02 [get_ports res_set_id]
set_input_delay -clock clk -max 0.08 [get_ports res_set_valid]
set_input_delay -clock clk -min 0.02 [get_ports res_set_valid]
set_input_delay -clock clk -max 0.10 [get_ports res_clear_id]
set_input_delay -clock clk -min 0.02 [get_ports res_clear_id]
set_input_delay -clock clk -max 0.08 [get_ports res_clear_valid]
set_input_delay -clock clk -min 0.02 [get_ports res_clear_valid]

#-----------------------------------------------------------------------------
# Output Delays
#-----------------------------------------------------------------------------
# Completion ring
set_output_delay -clock clk -max 0.10 [get_ports cpl_chunk_id]
set_output_delay -clock clk -min 0.02 [get_ports cpl_chunk_id]
set_output_delay -clock clk -max 0.08 [get_ports cpl_status]
set_output_delay -clock clk -min 0.02 [get_ports cpl_status]
set_output_delay -clock clk -max 0.08 [get_ports cpl_valid]
set_output_delay -clock clk -min 0.02 [get_ports cpl_valid]

# DMA issue
set_output_delay -clock clk -max 0.10 [get_ports dma_chunk_id]
set_output_delay -clock clk -min 0.02 [get_ports dma_chunk_id]
set_output_delay -clock clk -max 0.10 [get_ports dma_score]
set_output_delay -clock clk -min 0.02 [get_ports dma_score]
set_output_delay -clock clk -max 0.08 [get_ports dma_valid]
set_output_delay -clock clk -min 0.02 [get_ports dma_valid]

# Command ready
set_output_delay -clock clk -max 0.08 [get_ports cmd_ready]
set_output_delay -clock clk -min 0.02 [get_ports cmd_ready]

# Statistics (non-critical)
set_output_delay -clock clk -max 0.20 [get_ports stat_admitted]
set_output_delay -clock clk -max 0.20 [get_ports stat_rejected]
set_output_delay -clock clk -max 0.20 [get_ports stat_total_cycles]

#-----------------------------------------------------------------------------
# Load Capacitance (fF)
#-----------------------------------------------------------------------------
set_load 4.0 [get_ports cpl_chunk_id]
set_load 3.0 [get_ports cpl_status]
set_load 2.0 [get_ports cpl_valid]
set_load 4.0 [get_ports dma_chunk_id]
set_load 4.0 [get_ports dma_score]
set_load 2.0 [get_ports dma_valid]
set_load 2.0 [get_ports cmd_ready]
set_load 3.0 [get_ports stat_*]

#-----------------------------------------------------------------------------
# Power Constraints
#-----------------------------------------------------------------------------
set_max_dynamic_power 12e-3   ;# 12 mW
set_max_leakage_power 4e-3    ;# 4 mW
set_max_total_power 16e-3     ;# 16 mW

#-----------------------------------------------------------------------------
# Area Constraint
#-----------------------------------------------------------------------------
set_max_area 100000           ;# 0.10 mm² = 100,000 µm²

#-----------------------------------------------------------------------------
# Operating Conditions
#-----------------------------------------------------------------------------
set_operating_conditions -analysis_type bc_wc

#-----------------------------------------------------------------------------
# Wire Load Model
#-----------------------------------------------------------------------------
set_wire_load_model -name "Zero" -library tcbn7ffbwp7t

#-----------------------------------------------------------------------------
# Clock Gating
#-----------------------------------------------------------------------------
set_clock_gating_style -max_fanout 32 -positive_edge_logic {latch}
set_clock_gating_check -setup 0.2 -hold 0.1

#-----------------------------------------------------------------------------
# Multicycle Paths
#-----------------------------------------------------------------------------
# Weight update is overlapped (not on scoring critical path)
# Weights change once per decode step (~1000 cycles), not per descriptor
set_multicycle_path -setup 2 -from [get_cells u_weights/*] \
                              -to [get_cells u_mac/*weight*]
set_multicycle_path -hold 1 -from [get_cells u_weights/*] \
                             -to [get_cells u_mac/*weight*]

# Top-K heap sift-down spans 2 pipeline stages (S5a + S5b)
# The heap_next combinational logic feeds into the S5b register
# No multicycle needed — it's within a single cycle (S5b)

#-----------------------------------------------------------------------------
# False Paths
#-----------------------------------------------------------------------------
set_false_path -from [get_ports rst_n]
set_false_path -to [get_ports stat_*]
set_false_path -from [get_ports cfg_current_epoch]
set_false_path -from [get_ports cfg_current_namespace]
set_false_path -from [get_ports cfg_eta_q]
set_false_path -from [get_ports cfg_flush]

#-----------------------------------------------------------------------------
# Design Rule Constraints
#-----------------------------------------------------------------------------
set_max_fanout 24 [get_designs APEX_PIPELINE]
set_max_transition 0.06 [get_designs APEX_PIPELINE]
set_max_capacitance 0.12 [get_designs APEX_PIPELINE]
