// Optional adapter for Vortex's VX_mem_bus_if. This is a read-only side path.
// Route writes, AMOs, fences, MMIO and partial transfers around this module.
module icc_vortex_read_link
    import VX_gpu_pkg::*;
#(
    parameter int NUM_INPUTS = 2,
    parameter int DATA_BYTES = 64,
    parameter int LINE_ADDR_W = 32,
    parameter int INPUT_TAG_W = UUID_WIDTH + 8,
    parameter int OUTPUT_TAG_W = UUID_WIDTH + 8,
    parameter int ENTRIES = 8,
    parameter int READERS_PER_ENTRY = 4,
    parameter int BYPASS_ENTRIES = 8,
    localparam int SRC_W = (NUM_INPUTS > 1) ? $clog2(NUM_INPUTS) : 1,
    localparam int MEM_ID_W = $clog2(ENTRIES + BYPASS_ENTRIES),
    localparam int OUTPUT_TAG_VALUE_W = OUTPUT_TAG_W - UUID_WIDTH
) (
    input logic clk,
    input logic reset,
    // Per-request contract: the line stays immutable while reads are in flight.
    input logic [NUM_INPUTS-1:0] read_mergeable,
    VX_mem_bus_if.slave socket_if [NUM_INPUTS],
    VX_mem_bus_if.master l2_if,
    output logic idle,
    output logic [31:0] stat_merges,
    output logic [31:0] stat_cross_port_merges,
    output logic [31:0] stat_mem_reads
);
    logic [NUM_INPUTS-1:0] socket_valid, socket_rsp_ready;
    logic [NUM_INPUTS-1:0] socket_is_read;
    logic [LINE_ADDR_W-1:0] socket_line [NUM_INPUTS];
    logic [INPUT_TAG_W-1:0] socket_tag [NUM_INPUTS];

    logic [SRC_W-1:0] next_port, held_port, grant_port;
    logic grant_held, grant_valid, req_ready;

    logic rsp_valid;
    logic [SRC_W-1:0] rsp_src;
    logic [INPUT_TAG_W-1:0] rsp_tag;
    logic [DATA_BYTES*8-1:0] rsp_data;

    logic mem_req_valid, mem_rsp_ready;
    logic [LINE_ADDR_W-1:0] mem_req_line;
    logic [MEM_ID_W-1:0] mem_req_id;

    for (genvar port = 0; port < NUM_INPUTS; port++) begin : g_socket
        assign socket_is_read[port] = !socket_if[port].req_data.rw
                                   && socket_if[port].req_data.attr == '0
                                   && (&socket_if[port].req_data.byteen);
        assign socket_valid[port] = socket_if[port].req_valid && socket_is_read[port];
        assign socket_line[port] = socket_if[port].req_data.addr;
        assign socket_tag[port] = socket_if[port].req_data.tag;
        assign socket_rsp_ready[port] = socket_if[port].rsp_ready;

        assign socket_if[port].req_ready = grant_valid && grant_port == SRC_W'(port) && req_ready;
        assign socket_if[port].rsp_valid = rsp_valid && rsp_src == SRC_W'(port);
        assign socket_if[port].rsp_data.tag = rsp_tag;
        assign socket_if[port].rsp_data.data = rsp_data;

`ifndef SYNTHESIS
        initial begin
            if ($bits(socket_if[port].req_data.addr) != LINE_ADDR_W ||
                $bits(socket_if[port].req_data.tag) != INPUT_TAG_W ||
                $bits(socket_if[port].req_data.data) != DATA_BYTES * 8 ||
                $bits(socket_if[port].req_data.attr) != MEM_ATTR_WIDTH)
                $fatal(1, "ICC Vortex socket bus width mismatch");
        end
        always @(posedge clk) begin
            if (!reset && socket_if[port].req_valid && !socket_is_read[port])
                $fatal(1, "Vortex ICC side path accepts only ordinary full-beat reads");
        end
`endif
    end

    // Round robin between ports. Hold the selection when a request stalls.
    always_comb begin
        grant_valid = grant_held && socket_valid[held_port];
        grant_port = held_port;
        for (int offset = 0; offset < NUM_INPUTS; offset++) begin
            int candidate;
            candidate = int'(next_port) + offset;
            if (candidate >= NUM_INPUTS)
                candidate = candidate - NUM_INPUTS;
            if (!grant_held && !grant_valid && socket_valid[candidate]) begin
                grant_valid = 1'b1;
                grant_port = SRC_W'(candidate);
            end
        end
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            next_port <= '0;
            held_port <= '0;
            grant_held <= 1'b0;
        end else if (grant_valid) begin
            if (req_ready) begin
                next_port <= (int'(grant_port) + 1 == NUM_INPUTS) ? '0 : (grant_port + 1'b1);
                grant_held <= 1'b0;
            end else begin
                held_port <= grant_port;
                grant_held <= 1'b1;
            end
        end
    end

    assign l2_if.req_valid = mem_req_valid;
    assign l2_if.req_data.rw = 1'b0;
    assign l2_if.req_data.addr = mem_req_line;
    assign l2_if.req_data.data = '0;
    assign l2_if.req_data.byteen = '1;
    assign l2_if.req_data.attr = '0;
    assign l2_if.req_data.tag.uuid = '0;
    assign l2_if.req_data.tag.value = OUTPUT_TAG_VALUE_W'(mem_req_id);
    assign l2_if.rsp_ready = mem_rsp_ready;

    icc_read_coalescer #(
        .LINE_ADDR_W(LINE_ADDR_W),
        .DATA_W(DATA_BYTES * 8),
        .ATTR_W(1),
        .SRC_W(SRC_W),
        .TAG_W(INPUT_TAG_W),
        .ENTRIES(ENTRIES),
        .READERS_PER_ENTRY(READERS_PER_ENTRY),
        .BYPASS_ENTRIES(BYPASS_ENTRIES)
    ) coalescer (
        .clk(clk), .reset(reset),
        .req_valid(grant_valid),
        .req_ready(req_ready),
        .req_line(socket_line[grant_port]),
        .req_attr(1'b0),
        .req_src(grant_port),
        .req_tag(socket_tag[grant_port]),
        .req_mergeable(read_mergeable[grant_port]),
        .rsp_valid(rsp_valid),
        .rsp_ready(socket_rsp_ready[rsp_src]),
        .rsp_src(rsp_src),
        .rsp_tag(rsp_tag),
        .rsp_data(rsp_data),
        .mem_req_valid(mem_req_valid),
        .mem_req_ready(l2_if.req_ready),
        .mem_req_line(mem_req_line),
        .mem_req_attr(),
        .mem_req_id(mem_req_id),
        .mem_rsp_valid(l2_if.rsp_valid),
        .mem_rsp_ready(mem_rsp_ready),
        .mem_rsp_id(MEM_ID_W'(l2_if.rsp_data.tag.value)),
        .mem_rsp_data(l2_if.rsp_data.data),
        .idle(idle),
        .stat_leaders(),
        .stat_merges(stat_merges),
        .stat_cross_src_merges(stat_cross_port_merges),
        .stat_full_bypass(),
        .stat_reader_bypass(),
        .stat_nonmergeable(),
        .stat_mem_reads(stat_mem_reads),
        .stat_replies(),
        .stat_peak_entries()
    );

`ifndef SYNTHESIS
    initial begin
        if (NUM_INPUTS < 1 || OUTPUT_TAG_VALUE_W < MEM_ID_W ||
            $bits(l2_if.req_data.tag) != OUTPUT_TAG_W ||
            $bits(l2_if.req_data.addr) != LINE_ADDR_W ||
            $bits(l2_if.req_data.data) != DATA_BYTES * 8 ||
            $bits(l2_if.req_data.attr) != MEM_ATTR_WIDTH)
            $fatal(1, "ICC Vortex L2 bus width or ID capacity mismatch");
    end
`endif
endmodule
