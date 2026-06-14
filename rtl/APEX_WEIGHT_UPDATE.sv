//=============================================================================
// APEX Weight Update Engine (Hedge Algorithm)
// Implements multiplicative weight update: w_k ← w_k × exp(-η × loss_k)
//   - 64-entry LUT for exp(-η×loss) indexed by {eta_q[2:0], loss_q[2:0]}
//   - 7 parallel 8b×8b multipliers for weight scaling
//   - Shift-based normalization (find leading-one of sum, shift to 255)
//
// Single-cycle operation (S6), overlapped with DMA issue.
// Updates use feedback from PREVIOUS decode step (not current descriptor).
//
// Target: TSMC N7 @ 1GHz
//=============================================================================
`timescale 1ns/1ps

module APEX_WEIGHT_UPDATE #(
    parameter int NUM_EXPERTS = 7
)(
    input  logic        clk,
    input  logic        rst_n,

    // Loss inputs (quantized, from feedback comparison logic)
    input  logic [2:0]  loss_q [0:NUM_EXPERTS-1],  // 3-bit quantized loss
    input  logic        update_trigger,             // Pulse: compute new weights

    // Learning rate (quantized from step count)
    input  logic [2:0]  eta_q,                      // 3-bit quantized η

    // Weight outputs (always available for MAC stage)
    output logic [7:0]  weights [0:NUM_EXPERTS-1]
);

    //=========================================================================
    // exp(-η×loss) LUT: 64 entries × 8 bits
    // Index = {eta_q[2:0], loss_q[2:0]}
    // Values pre-computed: exp(-eta*loss) scaled to [0, 255]
    // eta levels: 0.05, 0.10, 0.15, 0.20, 0.30, 0.40, 0.50, 0.60
    // loss levels: 0.0, 0.15, 0.30, 0.45, 0.60, 0.75, 0.90, 1.0
    //=========================================================================
    logic [7:0] exp_lut [0:63];

    // LUT initialization (synthesizable constant)
    initial begin
        // eta=0.05: exp(-0.05*loss) for loss in {0, 0.15, ..., 1.0}
        exp_lut[0]  = 8'd255; exp_lut[1]  = 8'd253; exp_lut[2]  = 8'd251;
        exp_lut[3]  = 8'd249; exp_lut[4]  = 8'd248; exp_lut[5]  = 8'd246;
        exp_lut[6]  = 8'd244; exp_lut[7]  = 8'd242;
        // eta=0.10
        exp_lut[8]  = 8'd255; exp_lut[9]  = 8'd251; exp_lut[10] = 8'd248;
        exp_lut[11] = 8'd244; exp_lut[12] = 8'd240; exp_lut[13] = 8'd237;
        exp_lut[14] = 8'd233; exp_lut[15] = 8'd230;
        // eta=0.15
        exp_lut[16] = 8'd255; exp_lut[17] = 8'd249; exp_lut[18] = 8'd244;
        exp_lut[19] = 8'd238; exp_lut[20] = 8'd233; exp_lut[21] = 8'd228;
        exp_lut[22] = 8'd222; exp_lut[23] = 8'd217;
        // eta=0.20
        exp_lut[24] = 8'd255; exp_lut[25] = 8'd248; exp_lut[26] = 8'd240;
        exp_lut[27] = 8'd233; exp_lut[28] = 8'd226; exp_lut[29] = 8'd219;
        exp_lut[30] = 8'd212; exp_lut[31] = 8'd206;
        // eta=0.30
        exp_lut[32] = 8'd255; exp_lut[33] = 8'd244; exp_lut[34] = 8'd233;
        exp_lut[35] = 8'd222; exp_lut[36] = 8'd212; exp_lut[37] = 8'd203;
        exp_lut[38] = 8'd194; exp_lut[39] = 8'd185;
        // eta=0.40
        exp_lut[40] = 8'd255; exp_lut[41] = 8'd240; exp_lut[42] = 8'd226;
        exp_lut[43] = 8'd212; exp_lut[44] = 8'd200; exp_lut[45] = 8'd188;
        exp_lut[46] = 8'd177; exp_lut[47] = 8'd166;
        // eta=0.50
        exp_lut[48] = 8'd255; exp_lut[49] = 8'd237; exp_lut[50] = 8'd219;
        exp_lut[51] = 8'd203; exp_lut[52] = 8'd188; exp_lut[53] = 8'd174;
        exp_lut[54] = 8'd161; exp_lut[55] = 8'd149;
        // eta=0.60
        exp_lut[56] = 8'd255; exp_lut[57] = 8'd233; exp_lut[58] = 8'd212;
        exp_lut[59] = 8'd194; exp_lut[60] = 8'd177; exp_lut[61] = 8'd161;
        exp_lut[62] = 8'd147; exp_lut[63] = 8'd134;
    end

    //=========================================================================
    // Weight update logic
    //=========================================================================
    logic [7:0]  exp_factor [0:NUM_EXPERTS-1];
    logic [15:0] raw_weight [0:NUM_EXPERTS-1];
    logic [15:0] weight_sum;
    logic [3:0]  leading_one;
    logic [7:0]  norm_weights [0:NUM_EXPERTS-1];

    // LUT lookup (combinational)
    always_comb begin
        for (int k = 0; k < NUM_EXPERTS; k++) begin
            exp_factor[k] = exp_lut[{eta_q, loss_q[k]}];
        end
    end

    // Multiply current weights by exp factors
    always_comb begin
        for (int k = 0; k < NUM_EXPERTS; k++) begin
            raw_weight[k] = weights[k] * exp_factor[k];
        end
    end

    // Sum for normalization
    always_comb begin
        weight_sum = '0;
        for (int k = 0; k < NUM_EXPERTS; k++) begin
            weight_sum = weight_sum + raw_weight[k];
        end
    end

    // Find leading one for shift-based normalization
    always_comb begin
        leading_one = 4'd0;
        for (int b = 15; b >= 0; b--) begin
            if (weight_sum[b] && leading_one == 4'd0)
                leading_one = b[3:0];
        end
    end

    // Normalize: scale so sum ≈ 7*255 = 1785 (each weight targets 255)
    // Shift each raw_weight right by (leading_one - 7) to fit in 8 bits
    always_comb begin
        for (int k = 0; k < NUM_EXPERTS; k++) begin
            if (leading_one > 4'd7)
                norm_weights[k] = raw_weight[k] >> (leading_one - 4'd7);
            else
                norm_weights[k] = raw_weight[k][7:0];
        end
    end

    //=========================================================================
    // Weight register file
    //=========================================================================
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            // Initialize to uniform: 255/7 ≈ 36 each
            for (int k = 0; k < NUM_EXPERTS; k++)
                weights[k] <= 8'd36;
        end else if (update_trigger) begin
            for (int k = 0; k < NUM_EXPERTS; k++)
                weights[k] <= (norm_weights[k] == 8'd0) ? 8'd1 : norm_weights[k];
        end
    end

endmodule
