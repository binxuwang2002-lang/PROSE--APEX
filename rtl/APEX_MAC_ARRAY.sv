//=============================================================================
// APEX MAC Array — 7-Wide Weighted Accumulator
// Computes: score = Σ_{k=0}^{6} weight[k] × prediction[k]
//   - 7 parallel multipliers: 8-bit weight × 16-bit prediction → 24-bit
//   - 3-level carry-save adder tree → 27-bit sum
//   - Normalize (shift right 8) → 16-bit output score
//
// Single-cycle combinational datapath with registered output (S4).
//
// Target: TSMC N7 @ 1GHz
// Critical path: multiply (~0.25ns) + 3-level CSA tree (~0.25ns) + final add (~0.10ns) = ~0.60ns
//=============================================================================
`timescale 1ns/1ps

module APEX_MAC_ARRAY (
    input  logic        clk,
    input  logic        rst_n,

    // Expert predictions (from 7 banks, registered in S3)
    input  logic [15:0] pred_0,
    input  logic [15:0] pred_1,
    input  logic [15:0] pred_2,
    input  logic [15:0] pred_3,
    input  logic [15:0] pred_4,
    input  logic [15:0] pred_5,
    input  logic [15:0] pred_6,
    input  logic        pred_valid,

    // Weights (from weight register file, quasi-static within decode step)
    input  logic [7:0]  weight_0,
    input  logic [7:0]  weight_1,
    input  logic [7:0]  weight_2,
    input  logic [7:0]  weight_3,
    input  logic [7:0]  weight_4,
    input  logic [7:0]  weight_5,
    input  logic [7:0]  weight_6,

    // Chunk ID passthrough
    input  logic [8:0]  chunk_id_in,

    // Output (registered)
    output logic [15:0] score_out,
    output logic [8:0]  chunk_id_out,
    output logic        score_valid
);

    //=========================================================================
    // Stage: Parallel Multiply (8b × 16b → 24b unsigned)
    //=========================================================================
    logic [23:0] prod [0:6];

    assign prod[0] = weight_0 * pred_0;
    assign prod[1] = weight_1 * pred_1;
    assign prod[2] = weight_2 * pred_2;
    assign prod[3] = weight_3 * pred_3;
    assign prod[4] = weight_4 * pred_4;
    assign prod[5] = weight_5 * pred_5;
    assign prod[6] = weight_6 * pred_6;

    //=========================================================================
    // 3-Level Adder Tree (carry-save style for reduced critical path)
    // Level 1: 7 → 4 (3 additions + 1 passthrough)
    // Level 2: 4 → 2
    // Level 3: 2 → 1
    //=========================================================================

    // Level 1: pair-wise addition
    logic [24:0] sum_l1_0;  // prod[0] + prod[1]
    logic [24:0] sum_l1_1;  // prod[2] + prod[3]
    logic [24:0] sum_l1_2;  // prod[4] + prod[5]
    logic [23:0] sum_l1_3;  // prod[6] passthrough

    assign sum_l1_0 = {1'b0, prod[0]} + {1'b0, prod[1]};
    assign sum_l1_1 = {1'b0, prod[2]} + {1'b0, prod[3]};
    assign sum_l1_2 = {1'b0, prod[4]} + {1'b0, prod[5]};
    assign sum_l1_3 = prod[6];

    // Level 2: pair-wise addition
    logic [25:0] sum_l2_0;  // sum_l1_0 + sum_l1_1
    logic [25:0] sum_l2_1;  // sum_l1_2 + sum_l1_3

    assign sum_l2_0 = {1'b0, sum_l1_0} + {1'b0, sum_l1_1};
    assign sum_l2_1 = {1'b0, sum_l1_2} + {2'b0, sum_l1_3};

    // Level 3: final addition
    logic [26:0] sum_final;

    assign sum_final = {1'b0, sum_l2_0} + {1'b0, sum_l2_1};

    //=========================================================================
    // Normalize: shift right by 8 (weights sum to ~255, so divide by 256)
    // Result is 16-bit with saturation
    //=========================================================================
    logic [18:0] normalized;
    logic [15:0] score_comb;

    assign normalized = sum_final[26:8];
    assign score_comb = (normalized > 19'h0FFFF) ? 16'hFFFF : normalized[15:0];

    //=========================================================================
    // Output Register (pipeline stage boundary)
    //=========================================================================
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            score_out    <= '0;
            chunk_id_out <= '0;
            score_valid  <= 1'b0;
        end else begin
            score_out    <= score_comb;
            chunk_id_out <= chunk_id_in;
            score_valid  <= pred_valid;
        end
    end

endmodule
