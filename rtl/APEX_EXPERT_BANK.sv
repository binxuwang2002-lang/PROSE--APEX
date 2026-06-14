//=============================================================================
// APEX Expert Bank — 512×16-bit DFF Register File
// One of 7 parallel expert prediction banks in the APEX scoring pipeline.
// Single-cycle read, single-cycle write (1R1W).
//
// Target: TSMC N7 @ 1GHz
// Expected Area: ~10,650 µm² per bank (512 × 16 × 1.3 µm²/bit)
//=============================================================================
`timescale 1ns/1ps

module APEX_EXPERT_BANK (
    input  logic        clk,
    input  logic        rst_n,

    // Read port (for scoring path — S3)
    input  logic [8:0]  rd_addr,
    input  logic        rd_en,
    output logic [15:0] rd_data,

    // Write port (for feedback update — async from scoring)
    input  logic [8:0]  wr_addr,
    input  logic [15:0] wr_data,
    input  logic        wr_en
);

    localparam int NUM_ENTRIES = 512;
    localparam int ADDR_WIDTH = 9;
    localparam int DATA_WIDTH = 16;

    // DFF-based register file
    logic [DATA_WIDTH-1:0] regfile [0:NUM_ENTRIES-1];

    // Read path: registered output for timing closure
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_data <= '0;
        end else if (rd_en) begin
            rd_data <= regfile[rd_addr];
        end
    end

    // Write path
    always_ff @(posedge clk) begin
        if (wr_en) begin
            regfile[wr_addr] <= wr_data;
        end
    end

    // Read-during-write: forward new data (write-first semantics)
    // Not needed here since read and write are on different pipeline stages

endmodule
