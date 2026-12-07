module icc_core_formal #(
    parameter int ENTRIES = 2,
    parameter int READERS_PER_ENTRY = 2,
    parameter int BYPASS_ENTRIES = 2,
    parameter int LINE_ADDR_W = 4,
    parameter int DATA_W = 16,
    parameter int ATTR_W = 2,
    parameter int SRC_W = 2,
    parameter int TAG_W = 5,
    parameter int COUNTER_W = 4,
    localparam int ID_W = $clog2(ENTRIES + BYPASS_ENTRIES)
) (
    input logic clk, reset, restart,
    input logic req_valid, req_mergeable,
    input logic [LINE_ADDR_W-1:0] req_line,
    input logic [ATTR_W-1:0] req_attr,
    input logic [SRC_W-1:0] req_src,
    input logic [TAG_W-1:0] req_tag,
    input logic rsp_ready, mem_req_ready, mem_rsp_valid,
    input logic [ID_W-1:0] mem_rsp_id,
    input logic [DATA_W-1:0] mem_rsp_data
);
    logic dut_reset;
    assign dut_reset = reset || restart;

    logic req_ready, rsp_valid, mem_req_valid, mem_rsp_ready, idle;
    logic [SRC_W-1:0] rsp_src;
    logic [TAG_W-1:0] rsp_tag;
    logic [DATA_W-1:0] rsp_data;
    logic [LINE_ADDR_W-1:0] mem_req_line;
    logic [ATTR_W-1:0] mem_req_attr;
    logic [ID_W-1:0] mem_req_id;
    logic [COUNTER_W-1:0] stat_leaders, stat_merges, stat_cross_src_merges;
    logic [COUNTER_W-1:0] stat_full_bypass, stat_reader_bypass, stat_nonmergeable;
    logic [COUNTER_W-1:0] stat_mem_reads, stat_replies, stat_peak_entries;

    icc_read_coalescer #(
        .LINE_ADDR_W(LINE_ADDR_W), .DATA_W(DATA_W), .ATTR_W(ATTR_W), .SRC_W(SRC_W), .TAG_W(TAG_W),
        .ENTRIES(ENTRIES), .READERS_PER_ENTRY(READERS_PER_ENTRY),
        .BYPASS_ENTRIES(BYPASS_ENTRIES), .COUNTER_W(COUNTER_W)
    ) dut (.reset(dut_reset), .*);

    icc_formal_scoreboard #(
        .LINE_ADDR_W(LINE_ADDR_W), .DATA_W(DATA_W), .ATTR_W(ATTR_W), .SRC_W(SRC_W), .TAG_W(TAG_W),
        .ENTRIES(ENTRIES), .READERS_PER_ENTRY(READERS_PER_ENTRY),
        .BYPASS_ENTRIES(BYPASS_ENTRIES), .COUNTER_W(COUNTER_W)
    ) scoreboard (.reset(dut_reset), .*);

    env_request_holds_while_stalled: assume property (@(posedge clk) disable iff (dut_reset)
        req_valid && !req_ready |=>
        req_valid && $stable({req_line, req_attr, req_src, req_tag, req_mergeable}));
endmodule
