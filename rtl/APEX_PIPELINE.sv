//=============================================================================
// APEX Pipeline — Top-Level 9-Stage Admission Pipeline
// Processes CXL promotion descriptors through:
//   S1: Descriptor dequeue (1 cycle)
//   S2: PCM validation (2 cycles) — reject bypass exits here (3-cycle path)
//   S3: Expert bank read (1 cycle, 7 parallel banks)
//   S4: MAC accumulation (1 cycle, 7-wide weighted sum)
//   S5: Dual-zone exact top-K (2 cycles):
//       S5a — classify via parallel compare against ez_min and safe_min (0.20 ns)
//       S5b — execute: 2-level min-sift in EZ (0.45 ns critical path)
//       7-entry EZ (min-heap, depth 2) + 18-entry SZ (flat, combinational min-tree)
//       Three-branch admission: Case 0 reject / Case 1 EZ-local / Case 2 cross-zone
//       Exact top-K with zero recall loss
//   S6: Weight update (1 cycle, overlapped, off critical path)
//   S7: DMA issue / null-complete (1 cycle)
//
// Total admitted path: 9 cycles
// Total reject path: 3 cycles (S1 + S2a + S2b → null-complete bypass)
//
// Target: ASAP7 7nm @ 1GHz
// Area estimate: scoring pipeline 0.100 mm², full endpoint 1.145 mm²
// Power estimate: 15 mW (scoring), 78 mW (full endpoint, 16-host load)
//=============================================================================
`timescale 1ns/1ps

module APEX_PIPELINE (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        clk_en,

    //=========================================================================
    // Command Ring Interface (MMIO, from GPU runtime)
    //=========================================================================
    input  logic [8:0]  cmd_chunk_id,
    input  logic [15:0] cmd_epoch,
    input  logic [7:0]  cmd_namespace,
    input  logic [7:0]  cmd_priority,
    input  logic        cmd_valid,
    output logic        cmd_ready,

    //=========================================================================
    // Completion Ring Interface (to GPU runtime)
    //=========================================================================
    output logic [8:0]  cpl_chunk_id,
    output logic [1:0]  cpl_status,       // 2'b01=ADMITTED, 2'b10=REJECTED
    output logic        cpl_valid,
    input  logic        cpl_ready,

    //=========================================================================
    // DMA Issue Interface (to endpoint copy engine)
    //=========================================================================
    output logic [8:0]  dma_chunk_id,
    output logic [15:0] dma_score,
    output logic        dma_valid,
    input  logic        dma_ready,

    //=========================================================================
    // Feedback Interface (from GPU, asynchronous to scoring path)
    //=========================================================================
    input  logic [8:0]  fb_chunk_id,
    input  logic [15:0] fb_attention_mass,
    input  logic [2:0]  fb_expert_id,       // Which expert to update
    input  logic        fb_valid,

    //=========================================================================
    // Configuration (quasi-static, set per decode step)
    //=========================================================================
    input  logic [15:0] cfg_current_epoch,
    input  logic [7:0]  cfg_current_namespace,
    input  logic [2:0]  cfg_eta_q,          // Quantized learning rate
    input  logic        cfg_flush,          // Flush heap for new decode step

    //=========================================================================
    // Residency management
    //=========================================================================
    input  logic [8:0]  res_set_id,
    input  logic        res_set_valid,
    input  logic [8:0]  res_clear_id,
    input  logic        res_clear_valid,

    //=========================================================================
    // Statistics
    //=========================================================================
    output logic [31:0] stat_admitted,
    output logic [31:0] stat_rejected,
    output logic [31:0] stat_total_cycles
);

    //=========================================================================
    // Clock Gating
    //=========================================================================
    logic gated_clk;
    ICG icg_inst (
        .CK  (clk),
        .E   (clk_en),
        .SE  (1'b0),
        .GCK (gated_clk)
    );

    //=========================================================================
    // Internal signals
    //=========================================================================
    localparam int NUM_EXPERTS = 7;

    // PCM outputs
    logic        pcm_pass, pcm_reject, pcm_valid;
    logic [8:0]  pcm_chunk_id;

    // Expert bank read outputs
    logic [15:0] expert_pred [0:NUM_EXPERTS-1];
    logic        expert_rd_valid;
    logic [8:0]  s3_chunk_id;

    // MAC outputs
    logic [15:0] mac_score;
    logic [8:0]  mac_chunk_id;
    logic        mac_valid;

    // Heap outputs
    logic        heap_admitted, heap_admitted_valid;

    // Weight outputs
    logic [7:0]  expert_weights [0:NUM_EXPERTS-1];

    // Controller signals
    logic        pipe_stall, reject_bypass;
    logic        s7_issue_dma, s7_null_cpl;
    logic        bypass_cpl_valid;
    logic [8:0]  bypass_chunk_id;

    //=========================================================================
    // S1: Descriptor Dequeue (1 cycle)
    // Simply register the incoming descriptor
    //=========================================================================
    logic [8:0]  s1_chunk_id;
    logic [15:0] s1_epoch;
    logic [7:0]  s1_namespace;
    logic        s1_valid;

    assign cmd_ready = ~pipe_stall;

    always_ff @(posedge gated_clk or negedge rst_n) begin
        if (!rst_n) begin
            s1_valid <= 1'b0;
        end else if (!pipe_stall) begin
            s1_valid     <= cmd_valid;
            s1_chunk_id  <= cmd_chunk_id;
            s1_epoch     <= cmd_epoch;
            s1_namespace <= cmd_namespace;
        end
    end

    //=========================================================================
    // S2: PCM Validation (2 cycles)
    //=========================================================================
    APEX_PCM u_pcm (
        .clk                 (gated_clk),
        .rst_n               (rst_n),
        .desc_chunk_id       (s1_chunk_id),
        .desc_epoch          (s1_epoch),
        .desc_namespace      (s1_namespace),
        .desc_valid          (s1_valid),
        .cfg_current_epoch   (cfg_current_epoch),
        .cfg_current_namespace(cfg_current_namespace),
        .pcm_pass            (pcm_pass),
        .pcm_reject          (pcm_reject),
        .pcm_valid           (pcm_valid),
        .pcm_chunk_id_out    (pcm_chunk_id),
        .res_set_id          (res_set_id),
        .res_set_valid       (res_set_valid),
        .res_clear_id        (res_clear_id),
        .res_clear_valid     (res_clear_valid)
    );

    //=========================================================================
    // S3: Expert Bank Read (1 cycle, 7 parallel banks)
    //=========================================================================
    logic [8:0] s3_addr;
    logic       s3_rd_en;

    assign s3_addr  = pcm_chunk_id;
    assign s3_rd_en = pcm_pass;

    genvar g;
    generate
        for (g = 0; g < NUM_EXPERTS; g++) begin : gen_expert_banks
            APEX_EXPERT_BANK u_bank (
                .clk     (gated_clk),
                .rst_n   (rst_n),
                .rd_addr (s3_addr),
                .rd_en   (s3_rd_en),
                .rd_data (expert_pred[g]),
                .wr_addr (fb_chunk_id),
                .wr_data (fb_attention_mass),
                .wr_en   (fb_valid && (fb_expert_id == g[2:0]))
            );
        end
    endgenerate

    // S3 output register (expert read has 1-cycle latency built into bank)
    always_ff @(posedge gated_clk or negedge rst_n) begin
        if (!rst_n) begin
            expert_rd_valid <= 1'b0;
        end else begin
            expert_rd_valid <= pcm_pass & pcm_valid;
            s3_chunk_id     <= pcm_chunk_id;
        end
    end

    //=========================================================================
    // S4: MAC Accumulation (1 cycle)
    //=========================================================================
    APEX_MAC_ARRAY u_mac (
        .clk          (gated_clk),
        .rst_n        (rst_n),
        .pred_0       (expert_pred[0]),
        .pred_1       (expert_pred[1]),
        .pred_2       (expert_pred[2]),
        .pred_3       (expert_pred[3]),
        .pred_4       (expert_pred[4]),
        .pred_5       (expert_pred[5]),
        .pred_6       (expert_pred[6]),
        .pred_valid   (expert_rd_valid),
        .weight_0     (expert_weights[0]),
        .weight_1     (expert_weights[1]),
        .weight_2     (expert_weights[2]),
        .weight_3     (expert_weights[3]),
        .weight_4     (expert_weights[4]),
        .weight_5     (expert_weights[5]),
        .weight_6     (expert_weights[6]),
        .chunk_id_in  (s3_chunk_id),
        .score_out    (mac_score),
        .chunk_id_out (mac_chunk_id),
        .score_valid  (mac_valid)
    );

    //=========================================================================
    // S5: Dual-Zone Exact Top-K (2 cycles)
    // EZ: 7-entry min-heap (depth 2), root = global minimum
    // SZ: 18-entry flat array, safe_min via 17-comparator min-tree
    // Three-branch admission: reject / EZ-local / cross-zone
    // Critical path: 0.45 ns (2-level min-sift), exact top-K
    //=========================================================================
    logic [4:0] heap_count;

    APEX_TOPK_HEAP #(.K(25)) u_heap (
        .clk              (gated_clk),
        .rst_n            (rst_n),
        .new_score        (mac_score),
        .new_chunk_id     (mac_chunk_id),
        .new_valid        (mac_valid),
        .admitted         (heap_admitted),
        .admitted_valid   (heap_admitted_valid),
        .readout_start    (1'b0),  // Readout controlled externally
        .readout_chunk_id (),
        .readout_score    (),
        .readout_valid    (),
        .readout_done     (),
        .flush            (cfg_flush),
        .heap_count       (heap_count)
    );

    //=========================================================================
    // S6: Weight Update (overlapped, uses previous step's feedback)
    //=========================================================================
    logic [2:0] loss_q [0:NUM_EXPERTS-1];

    // Loss computation placeholder (driven by feedback comparison logic)
    // In practice, loss is computed when feedback arrives, not per-descriptor
    assign loss_q[0] = 3'd0;
    assign loss_q[1] = 3'd0;
    assign loss_q[2] = 3'd0;
    assign loss_q[3] = 3'd0;
    assign loss_q[4] = 3'd0;
    assign loss_q[5] = 3'd0;
    assign loss_q[6] = 3'd0;

    APEX_WEIGHT_UPDATE #(.NUM_EXPERTS(NUM_EXPERTS)) u_weights (
        .clk            (gated_clk),
        .rst_n          (rst_n),
        .loss_q         (loss_q),
        .update_trigger (cfg_flush),  // Update weights at start of each decode step
        .eta_q          (cfg_eta_q),
        .weights        (expert_weights)
    );

    //=========================================================================
    // Pipeline Controller
    //=========================================================================
    APEX_PIPELINE_CTRL u_ctrl (
        .clk             (gated_clk),
        .rst_n           (rst_n),
        .s1_valid        (s1_valid),
        .s2_valid        (pcm_valid),
        .s2_reject       (pcm_reject),
        .s3_valid        (expert_rd_valid),
        .s4_valid        (mac_valid),
        .s5_valid        (heap_admitted_valid),
        .s6_valid        (1'b0),  // Overlapped, not on critical path
        .dma_ready       (dma_ready),
        .cpl_ready       (cpl_ready),
        .pipe_stall      (pipe_stall),
        .reject_bypass   (reject_bypass),
        .s7_issue_dma    (s7_issue_dma),
        .s7_null_cpl     (s7_null_cpl),
        .bypass_cpl_valid(bypass_cpl_valid),
        .bypass_chunk_id (bypass_chunk_id),
        .pcm_chunk_id    (pcm_chunk_id)
    );

    //=========================================================================
    // S7: DMA Issue / Null-Complete (1 cycle)
    //=========================================================================

    // DMA output (admitted path)
    always_ff @(posedge gated_clk or negedge rst_n) begin
        if (!rst_n) begin
            dma_valid <= 1'b0;
        end else begin
            dma_valid    <= heap_admitted_valid & heap_admitted & ~pipe_stall;
            dma_chunk_id <= mac_chunk_id;
            dma_score    <= mac_score;
        end
    end

    // Completion output: REJECT path is combinational (3-cycle total)
    // ADMIT path is registered (9-cycle total)
    // The reject bypass drives cpl_valid combinationally from PCM reject output
    always_comb begin
        if (bypass_cpl_valid) begin
            // Reject bypass: combinational from S2b (achieves 3-cycle reject)
            cpl_valid    = 1'b1;
            cpl_chunk_id = bypass_chunk_id;
            cpl_status   = 2'b10;  // REJECTED
        end else begin
            cpl_valid    = cpl_valid_reg;
            cpl_chunk_id = cpl_chunk_id_reg;
            cpl_status   = cpl_status_reg;
        end
    end

    // Registered completion for admitted path
    logic        cpl_valid_reg;
    logic [8:0]  cpl_chunk_id_reg;
    logic [1:0]  cpl_status_reg;

    always_ff @(posedge gated_clk or negedge rst_n) begin
        if (!rst_n) begin
            cpl_valid_reg <= 1'b0;
        end else begin
            if (heap_admitted_valid & ~pipe_stall & ~bypass_cpl_valid) begin
                cpl_valid_reg    <= 1'b1;
                cpl_chunk_id_reg <= mac_chunk_id;
                cpl_status_reg   <= heap_admitted ? 2'b01 : 2'b10;
            end else begin
                cpl_valid_reg <= 1'b0;
            end
        end
    end

    //=========================================================================
    // Statistics
    //=========================================================================
    always_ff @(posedge gated_clk or negedge rst_n) begin
        if (!rst_n) begin
            stat_admitted    <= '0;
            stat_rejected    <= '0;
            stat_total_cycles <= '0;
        end else begin
            stat_total_cycles <= stat_total_cycles + 1'b1;
            if (cpl_valid && cpl_status == 2'b01)
                stat_admitted <= stat_admitted + 1'b1;
            if (cpl_valid && cpl_status == 2'b10)
                stat_rejected <= stat_rejected + 1'b1;
        end
    end

endmodule
