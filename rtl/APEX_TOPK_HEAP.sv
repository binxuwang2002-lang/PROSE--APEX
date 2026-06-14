//=============================================================================
// APEX Dual-Zone Exact Top-K Network
// Implements the O(1)-depth streaming top-K selection from the paper:
//
//   K=25 entries split into:
//     - Eviction Zone (EZ): 7 entries [0..6], organized as a min-heap (depth 2)
//       Root h_score[0] = ez_min = global minimum of all 25 retained entries
//     - Safe Zone (SZ): 18 entries [7..24], flat register array
//       safe_min tracked via 17-comparator combinational min-tree
//
//   Three-branch admission rule (when count == 25):
//     Case 0 (reject):           x <= ez_min  → no state change
//     Case 1 (EZ-local replace): ez_min < x <= safe_min → evict ez_min,
//                                 insert x at root, 2-level min-sift-down
//     Case 2 (cross-zone):       x > safe_min → evict ez_min, demote safe_min
//                                 into EZ root, sift-down; write x into SZ
//                                 at safe_min_idx; recompute safe_min
//
//   Invariant (Dual-Zone Exact Top-K):
//     1. ez_min = min(EZ) = min(all 25 retained)
//     2. ∀ e∈EZ, s∈SZ: e <= s  (max(EZ) <= safe_min)
//     3. safe_min is exact and fresh before each admission decision
//
//   Timing: 0.45 ns critical path (2-level min-sift), 0.30 ns min-tree
//   (hidden in idle cycle of 2-cycle-per-candidate pipeline cadence)
//   Hardware cost: 19 comparators + 2 registers over single-comparator gate
//   Area overhead: ~0.003 mm² absolute (~15-20% of top-K module)
//
// Target: ASAP7 7nm @ 1GHz
//=============================================================================
`timescale 1ns/1ps

module APEX_TOPK_HEAP #(
    parameter int K       = 25,
    parameter int EZ_SIZE = 7,    // Eviction zone: min-heap depth 2
    parameter int SZ_SIZE = 18,   // Safe zone: flat array
    parameter int SCORE_W = 16,
    parameter int ID_W    = 9
)(
    input  logic                clk,
    input  logic                rst_n,

    input  logic [SCORE_W-1:0]  new_score,
    input  logic [ID_W-1:0]     new_chunk_id,
    input  logic                new_valid,

    output logic                admitted,
    output logic                admitted_valid,

    input  logic                readout_start,
    output logic [ID_W-1:0]     readout_chunk_id,
    output logic [SCORE_W-1:0]  readout_score,
    output logic                readout_valid,
    output logic                readout_done,

    input  logic                flush,
    output logic [4:0]          heap_count
);

    //=========================================================================
    // Storage: Eviction Zone (EZ) min-heap [0..6] + Safe Zone (SZ) [0..17]
    //=========================================================================
    reg [SCORE_W-1:0] ez_score [0:EZ_SIZE-1];   // EZ min-heap scores
    reg [ID_W-1:0]    ez_id    [0:EZ_SIZE-1];   // EZ min-heap chunk IDs
    reg [SCORE_W-1:0] sz_score [0:SZ_SIZE-1];   // SZ flat array scores
    reg [ID_W-1:0]    sz_id    [0:SZ_SIZE-1];   // SZ flat array chunk IDs
    reg [4:0]         count;

    assign heap_count = count;

    //=========================================================================
    // Combinational: EZ root = global minimum (ez_min)
    //=========================================================================
    wire [SCORE_W-1:0] ez_min = ez_score[0];

    //=========================================================================
    // Combinational: Safe-zone minimum via 17-comparator min-tree
    // Refreshed every idle cycle (2-cycle cadence) per paper Section 3.3
    //=========================================================================
    reg [SCORE_W-1:0] safe_min;
    reg [4:0]         safe_min_idx;  // Index within SZ [0..17]

    // Combinational min-tree for SZ (17 comparators, 5 levels, 0.30 ns)
    reg [SCORE_W-1:0] sz_min_comb;
    reg [4:0]         sz_min_idx_comb;

    integer mi;
    always @(*) begin
        sz_min_comb     = sz_score[0];
        sz_min_idx_comb = 5'd0;
        for (mi = 1; mi < SZ_SIZE; mi = mi + 1) begin
            if (sz_score[mi] < sz_min_comb) begin
                sz_min_comb     = sz_score[mi];
                sz_min_idx_comb = mi[4:0];
            end
        end
    end

    //=========================================================================
    // S5a: Classification stage (parallel compare, 0.20 ns)
    //   Compare new_score vs ez_min and safe_min simultaneously
    //=========================================================================
    reg               s5a_valid;
    reg [SCORE_W-1:0] s5a_score;
    reg [ID_W-1:0]    s5a_id;
    reg [1:0]         s5a_case;  // 2'b00=reject, 2'b01=case1, 2'b10=case2, 2'b11=insert

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n || flush) begin
            s5a_valid <= 1'b0;
            s5a_case  <= 2'b00;
        end else begin
            s5a_valid <= new_valid;
            s5a_score <= new_score;
            s5a_id    <= new_chunk_id;
            if (new_valid) begin
                if (count < K[4:0]) begin
                    // Filling phase: unconditional insert
                    s5a_case <= 2'b11;
                end else if (new_score <= ez_min) begin
                    // Case 0: reject — below global minimum
                    s5a_case <= 2'b00;
                end else if (new_score <= safe_min) begin
                    // Case 1: EZ-local replace
                    s5a_case <= 2'b01;
                end else begin
                    // Case 2: cross-zone replace
                    s5a_case <= 2'b10;
                end
            end else begin
                s5a_case <= 2'b00;
            end
        end
    end

    //=========================================================================
    // S5b: Execute replacement (0.45 ns critical path: 2-level min-sift)
    //
    // EZ min-heap structure (depth 2):
    //   Root: ez_score[0]
    //   Level 1: ez_score[1], ez_score[2]
    //   Level 2: ez_score[3], ez_score[4], ez_score[5], ez_score[6]
    //
    // Min-sift-down: 6 comparators, 2 levels, 0.45 ns at 7nm
    //=========================================================================

    // Sift-down comparators for EZ (hardwired 2-level network)
    // Determine where the inserted value settles after replacing root
    wire [SCORE_W-1:0] sift_val = (s5a_case == 2'b10) ? safe_min : s5a_score;

    // Level 0: compare children of root
    wire l0_child1_smaller = (ez_score[1] <= ez_score[2]);
    wire l0_go_left  = l0_child1_smaller && (sift_val > ez_score[1]);
    wire l0_go_right = !l0_child1_smaller && (sift_val > ez_score[2]);

    // Level 1 via left child (node 1 -> children 3, 4)
    wire l1_child3_smaller = (ez_score[3] <= ez_score[4]);
    wire l1_go_left_via1   = l0_go_left && l1_child3_smaller && (sift_val > ez_score[3]);
    wire l1_go_right_via1  = l0_go_left && !l1_child3_smaller && (sift_val > ez_score[4]);

    // Level 1 via right child (node 2 -> children 5, 6)
    wire l1_child5_smaller = (ez_score[5] <= ez_score[6]);
    wire l1_go_left_via2   = l0_go_right && l1_child5_smaller && (sift_val > ez_score[5]);
    wire l1_go_right_via2  = l0_go_right && !l1_child5_smaller && (sift_val > ez_score[6]);

    //=========================================================================
    // State update (registered)
    //=========================================================================
    integer i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n || flush) begin
            count    <= 5'd0;
            admitted <= 1'b0;
            admitted_valid <= 1'b0;
            for (i = 0; i < EZ_SIZE; i = i + 1) begin
                ez_score[i] <= {SCORE_W{1'b0}};
                ez_id[i]    <= {ID_W{1'b0}};
            end
            for (i = 0; i < SZ_SIZE; i = i + 1) begin
                sz_score[i] <= {SCORE_W{1'b0}};
                sz_id[i]    <= {ID_W{1'b0}};
            end
            safe_min     <= {SCORE_W{1'b0}};
            safe_min_idx <= 5'd0;
        end else if (s5a_valid && s5a_case == 2'b11) begin
            //=================================================================
            // Filling phase: insert into EZ first, then SZ
            //=================================================================
            admitted_valid <= 1'b1;
            admitted       <= 1'b1;
            if (count < EZ_SIZE[4:0]) begin
                ez_score[count[2:0]] <= s5a_score;
                ez_id[count[2:0]]    <= s5a_id;
            end else begin
                sz_score[count - EZ_SIZE[4:0]] <= s5a_score;
                sz_id[count - EZ_SIZE[4:0]]    <= s5a_id;
            end
            count <= count + 5'd1;
            // Update safe_min after SZ gets populated
            if (count >= EZ_SIZE[4:0]) begin
                safe_min     <= sz_min_comb;
                safe_min_idx <= sz_min_idx_comb;
            end
        end else if (s5a_valid && s5a_case == 2'b01) begin
            //=================================================================
            // Case 1: EZ-local replace
            // Evict ez_min (root). Insert s5a_score at root, sift down.
            //=================================================================
            admitted_valid <= 1'b1;
            admitted       <= 1'b1;

            if (l0_go_left) begin
                ez_score[0] <= ez_score[1]; ez_id[0] <= ez_id[1];
                if (l1_go_left_via1) begin
                    ez_score[1] <= ez_score[3]; ez_id[1] <= ez_id[3];
                    ez_score[3] <= s5a_score;   ez_id[3] <= s5a_id;
                end else if (l1_go_right_via1) begin
                    ez_score[1] <= ez_score[4]; ez_id[1] <= ez_id[4];
                    ez_score[4] <= s5a_score;   ez_id[4] <= s5a_id;
                end else begin
                    ez_score[1] <= s5a_score;   ez_id[1] <= s5a_id;
                end
            end else if (l0_go_right) begin
                ez_score[0] <= ez_score[2]; ez_id[0] <= ez_id[2];
                if (l1_go_left_via2) begin
                    ez_score[2] <= ez_score[5]; ez_id[2] <= ez_id[5];
                    ez_score[5] <= s5a_score;   ez_id[5] <= s5a_id;
                end else if (l1_go_right_via2) begin
                    ez_score[2] <= ez_score[6]; ez_id[2] <= ez_id[6];
                    ez_score[6] <= s5a_score;   ez_id[6] <= s5a_id;
                end else begin
                    ez_score[2] <= s5a_score;   ez_id[2] <= s5a_id;
                end
            end else begin
                // New value is smallest in EZ — stays at root
                ez_score[0] <= s5a_score; ez_id[0] <= s5a_id;
            end
        end else if (s5a_valid && s5a_case == 2'b10) begin
            //=================================================================
            // Case 2: Cross-zone replace
            // Evict ez_min. Demote safe_min into EZ root, sift down.
            // Write s5a_score into SZ at safe_min_idx.
            // Recompute safe_min via combinational min-tree (next idle cycle).
            //=================================================================
            admitted_valid <= 1'b1;
            admitted       <= 1'b1;

            // Write new entry into SZ at vacated slot
            sz_score[safe_min_idx] <= s5a_score;
            sz_id[safe_min_idx]    <= s5a_id;

            // Demote safe_min into EZ root and sift down
            if (l0_go_left) begin
                ez_score[0] <= ez_score[1]; ez_id[0] <= ez_id[1];
                if (l1_go_left_via1) begin
                    ez_score[1] <= ez_score[3]; ez_id[1] <= ez_id[3];
                    ez_score[3] <= safe_min;    ez_id[3] <= sz_id[safe_min_idx];
                end else if (l1_go_right_via1) begin
                    ez_score[1] <= ez_score[4]; ez_id[1] <= ez_id[4];
                    ez_score[4] <= safe_min;    ez_id[4] <= sz_id[safe_min_idx];
                end else begin
                    ez_score[1] <= safe_min;    ez_id[1] <= sz_id[safe_min_idx];
                end
            end else if (l0_go_right) begin
                ez_score[0] <= ez_score[2]; ez_id[0] <= ez_id[2];
                if (l1_go_left_via2) begin
                    ez_score[2] <= ez_score[5]; ez_id[2] <= ez_id[5];
                    ez_score[5] <= safe_min;    ez_id[5] <= sz_id[safe_min_idx];
                end else if (l1_go_right_via2) begin
                    ez_score[2] <= ez_score[6]; ez_id[2] <= ez_id[6];
                    ez_score[6] <= safe_min;    ez_id[6] <= sz_id[safe_min_idx];
                end else begin
                    ez_score[2] <= safe_min;    ez_id[2] <= sz_id[safe_min_idx];
                end
            end else begin
                ez_score[0] <= safe_min; ez_id[0] <= sz_id[safe_min_idx];
            end

            // Update safe_min from combinational tree (latched next cycle)
            safe_min     <= sz_min_comb;
            safe_min_idx <= sz_min_idx_comb;
        end else if (s5a_valid && s5a_case == 2'b00) begin
            //=================================================================
            // Case 0: Reject — below global minimum, no state change
            //=================================================================
            admitted_valid <= 1'b1;
            admitted       <= 1'b0;
        end else begin
            admitted_valid <= 1'b0;
            // Idle cycle: refresh safe_min from combinational min-tree
            if (count >= K[4:0]) begin
                safe_min     <= sz_min_comb;
                safe_min_idx <= sz_min_idx_comb;
            end
        end
    end

    //=========================================================================
    // Readout FSM — iterates EZ then SZ
    //=========================================================================
    reg [4:0] rd_idx;
    reg       rd_active;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n || flush) begin
            rd_active        <= 1'b0;
            rd_idx           <= 5'd0;
            readout_valid    <= 1'b0;
            readout_done     <= 1'b0;
            readout_chunk_id <= {ID_W{1'b0}};
            readout_score    <= {SCORE_W{1'b0}};
        end else if (readout_start && !rd_active) begin
            rd_active    <= 1'b1;
            rd_idx       <= 5'd0;
            readout_done <= 1'b0;
        end else if (rd_active) begin
            if (rd_idx < count) begin
                readout_valid <= 1'b1;
                if (rd_idx < EZ_SIZE[4:0]) begin
                    readout_chunk_id <= ez_id[rd_idx[2:0]];
                    readout_score    <= ez_score[rd_idx[2:0]];
                end else begin
                    readout_chunk_id <= sz_id[rd_idx - EZ_SIZE[4:0]];
                    readout_score    <= sz_score[rd_idx - EZ_SIZE[4:0]];
                end
                rd_idx <= rd_idx + 5'd1;
            end else begin
                readout_valid <= 1'b0;
                readout_done  <= 1'b1;
                rd_active     <= 1'b0;
            end
        end else begin
            readout_valid <= 1'b0;
        end
    end

endmodule
