module icc_vortex_formal
    import VX_gpu_pkg::*;
#(
    parameter int NUM_INPUTS = 2,
    parameter int DATA_BYTES = 2,
    parameter int LINE_ADDR_W = 4,
    parameter int TAG_W = UUID_WIDTH + 8,
    parameter int ENTRIES = 2,
    parameter int READERS_PER_ENTRY = 2,
    parameter int BYPASS_ENTRIES = 2,
    localparam int SRC_W = (NUM_INPUTS > 1) ? $clog2(NUM_INPUTS) : 1,
    localparam int DATA_W = DATA_BYTES * 8
) (
    input logic clk, reset, restart,
    input logic [NUM_INPUTS-1:0] socket_valid, socket_rw, socket_mergeable, socket_rsp_ready,
    input logic [NUM_INPUTS-1:0][LINE_ADDR_W-1:0] socket_line,
    input logic [NUM_INPUTS-1:0][MEM_ATTR_WIDTH-1:0] socket_attr,
    input logic [NUM_INPUTS-1:0][DATA_BYTES-1:0] socket_byteen,
    input logic [NUM_INPUTS-1:0][DATA_W-1:0] socket_data,
    input logic [NUM_INPUTS-1:0][TAG_W-1:0] socket_tag,
    input logic mem_req_ready, mem_rsp_valid,
    input logic [TAG_W-1:0] mem_rsp_id,
    input logic [DATA_W-1:0] mem_rsp_data
);
    logic dut_reset;
    assign dut_reset = reset || restart;

    VX_mem_bus_if #(.DATA_SIZE(DATA_BYTES), .ADDR_WIDTH(LINE_ADDR_W), .TAG_WIDTH(TAG_W))
        socket_if [NUM_INPUTS] ();
    VX_mem_bus_if #(.DATA_SIZE(DATA_BYTES), .ADDR_WIDTH(LINE_ADDR_W), .TAG_WIDTH(TAG_W)) l2_if ();

    logic idle;
    logic [31:0] stat_merges, stat_cross_src_merges, stat_mem_reads;
    icc_vortex_read_link #(
        .NUM_INPUTS(NUM_INPUTS), .DATA_BYTES(DATA_BYTES), .LINE_ADDR_W(LINE_ADDR_W),
        .INPUT_TAG_W(TAG_W), .OUTPUT_TAG_W(TAG_W), .ENTRIES(ENTRIES),
        .READERS_PER_ENTRY(READERS_PER_ENTRY), .BYPASS_ENTRIES(BYPASS_ENTRIES)
    ) dut (
        .clk(clk), .reset(dut_reset), .read_mergeable(socket_mergeable), .socket_if(socket_if),
        .l2_if(l2_if), .idle(idle), .stat_merges(stat_merges),
        .stat_cross_port_merges(stat_cross_src_merges), .stat_mem_reads(stat_mem_reads)
    );

    assign l2_if.req_ready = mem_req_ready;
    assign l2_if.rsp_valid = mem_rsp_valid;
    assign l2_if.rsp_data.data = mem_rsp_data;
    assign l2_if.rsp_data.tag = mem_rsp_id;

    logic [NUM_INPUTS-1:0] eligible, request_ready, accepted, reply_valid;
    logic [NUM_INPUTS-1:0][TAG_W-1:0] reply_tag;
    logic [NUM_INPUTS-1:0][DATA_W-1:0] reply_data;
    logic req_valid, req_ready, rsp_valid, rsp_ready;
    logic [SRC_W-1:0] selected, rsp_src;
    logic [TAG_W-1:0] rsp_tag;
    logic [DATA_W-1:0] rsp_data;

    for (genvar p = 0; p < NUM_INPUTS; p++) begin : g_socket
        assign socket_if[p].req_valid = socket_valid[p];
        assign socket_if[p].req_data.rw = socket_rw[p];
        assign socket_if[p].req_data.addr = socket_line[p];
        assign socket_if[p].req_data.data = socket_data[p];
        assign socket_if[p].req_data.byteen = socket_byteen[p];
        assign socket_if[p].req_data.attr = socket_attr[p];
        assign socket_if[p].req_data.tag = socket_tag[p];
        assign socket_if[p].rsp_ready = socket_rsp_ready[p];
        assign request_ready[p] = socket_if[p].req_ready;
        assign accepted[p] = socket_valid[p] && request_ready[p];
        assign eligible[p] = socket_valid[p] && !socket_rw[p] && socket_attr[p] == '0 && (&socket_byteen[p]);
        assign reply_valid[p] = socket_if[p].rsp_valid;
        assign reply_tag[p] = socket_if[p].rsp_data.tag;
        assign reply_data[p] = socket_if[p].rsp_data.data;

        env_socket_holds_stalled_request: assume property (@(posedge clk) disable iff (dut_reset)
            socket_valid[p] && !request_ready[p] |=> socket_valid[p] &&
            $stable({socket_rw[p], socket_line[p], socket_data[p], socket_byteen[p],
                     socket_attr[p], socket_tag[p], socket_mergeable[p]}));
        a_only_eligible_selected_socket_ready: assert property (@(posedge clk) disable iff (dut_reset)
            request_ready[p] |-> eligible[p] && selected == SRC_W'(p));
        a_socket_reply_holds_under_stall: assert property (@(posedge clk) disable iff (dut_reset)
            reply_valid[p] && !socket_rsp_ready[p] |=>
            reply_valid[p] && $stable({reply_tag[p], reply_data[p]}));
        c_socket_request: cover property (@(posedge clk) disable iff (dut_reset) accepted[p]);
        c_socket_reply: cover property (@(posedge clk) disable iff (dut_reset)
            reply_valid[p] && socket_rsp_ready[p] && (|reply_tag[p][TAG_W-1 -: UUID_WIDTH]));

        // A continuously eligible socket can be passed by at most N-1 grants.
        logic [$clog2(NUM_INPUTS+1)-1:0] other_grants;
        always_ff @(posedge clk) begin
            if (dut_reset || !eligible[p] || accepted[p]) other_grants <= '0;
            else if (|accepted) other_grants <= other_grants + 1'b1;
        end
        a_round_robin_bounded_in_grants: assert property (@(posedge clk) disable iff (dut_reset)
            int'(other_grants) < NUM_INPUTS);
    end

    // Select at the socket boundary using a rotating priority mask. The
    // scoreboard consumes only the request from that expected socket.
    logic [NUM_INPUTS-1:0] priority_mask, preferred;
    logic locked;
    logic [SRC_W-1:0] locked_socket;
    assign preferred = ((eligible & priority_mask) != '0) ? (eligible & priority_mask) : eligible;
    assign req_valid = |eligible;
    assign req_ready = request_ready[selected];
    always_comb begin
        selected = '0;
        rsp_src = '0;
        for (int p = NUM_INPUTS - 1; p >= 0; p--) begin
            if (preferred[p]) selected = SRC_W'(p);
            if (reply_valid[p]) rsp_src = SRC_W'(p);
        end
        if (locked) selected = locked_socket;
    end

    always_ff @(posedge clk) begin
        if (dut_reset) begin
            priority_mask <= '1;
            locked <= 1'b0;
            locked_socket <= '0;
        end else if (req_valid) begin
            if (req_ready) begin
                for (int p = 0; p < NUM_INPUTS; p++) priority_mask[p] <= p > int'(selected);
                locked <= 1'b0;
            end else begin
                locked <= 1'b1;
                locked_socket <= selected;
            end
        end
    end

    assign rsp_valid = |reply_valid;
    assign rsp_ready = rsp_valid ? socket_rsp_ready[rsp_src] : (&socket_rsp_ready);
    assign rsp_tag = reply_tag[rsp_src];
    assign rsp_data = reply_data[rsp_src];

    a_reset_quiets_all_sockets: assert property (@(posedge clk)
        dut_reset |-> request_ready == '0 && reply_valid == '0);
    a_one_request_grant: assert property (@(posedge clk) disable iff (dut_reset) $onehot0(request_ready));
    a_one_reply_destination: assert property (@(posedge clk) disable iff (dut_reset) $onehot0(reply_valid));
    a_native_l2_read_format: assert property (@(posedge clk) disable iff (dut_reset)
        l2_if.req_valid |-> !l2_if.req_data.rw && l2_if.req_data.attr == '0 &&
        (&l2_if.req_data.byteen) && l2_if.req_data.data == '0);

    if (NUM_INPUTS > 1) begin : g_contention
        c_round_robin_wrap: cover property (@(posedge clk) disable iff (dut_reset)
            (&eligible) && accepted[NUM_INPUTS-1] ##1 (&eligible) && accepted[0]);
        c_grant_locked_over_new_priority: cover property (@(posedge clk) disable iff (dut_reset)
            req_valid && !req_ready ##1 locked && !preferred[locked_socket] && req_ready);
        c_other_socket_ready_during_stall: cover property (@(posedge clk) disable iff (dut_reset)
            rsp_valid && !rsp_ready && (|socket_rsp_ready));
        c_rejected_socket_with_eligible_peer: cover property (@(posedge clk) disable iff (dut_reset)
            (|(socket_valid & ~eligible)) && (|accepted));
    end
    c_write_filtered: cover property (@(posedge clk) disable iff (dut_reset)
        (|(socket_valid & socket_rw)) && !req_valid);
    c_attribute_filtered: cover property (@(posedge clk) disable iff (dut_reset)
        socket_valid[0] && !socket_rw[0] && socket_attr[0] != '0 && (&socket_byteen[0]) && !req_valid);
    c_partial_filtered: cover property (@(posedge clk) disable iff (dut_reset)
        socket_valid[0] && !socket_rw[0] && socket_attr[0] == '0 && !(&socket_byteen[0]) && !req_valid);

    icc_formal_scoreboard #(
        .LINE_ADDR_W(LINE_ADDR_W), .DATA_W(DATA_W), .ATTR_W(1), .SRC_W(SRC_W), .TAG_W(TAG_W),
        .ENTRIES(ENTRIES), .READERS_PER_ENTRY(READERS_PER_ENTRY), .BYPASS_ENTRIES(BYPASS_ENTRIES),
        .COUNTER_W(32), .CHECK_CORE_STATS(0), .MEM_TAG_W(TAG_W)
    ) scoreboard (
        .clk(clk), .reset(dut_reset), .req_valid(req_valid), .req_ready(req_ready),
        .req_mergeable(socket_mergeable[selected]), .req_line(socket_line[selected]), .req_attr(1'b0),
        .req_src(selected), .req_tag(socket_tag[selected]), .rsp_valid(rsp_valid), .rsp_ready(rsp_ready),
        .rsp_src(rsp_src), .rsp_tag(rsp_tag), .rsp_data(rsp_data), .mem_req_valid(l2_if.req_valid),
        .mem_req_ready(mem_req_ready), .mem_req_line(l2_if.req_data.addr),
        .mem_req_attr(|l2_if.req_data.attr), .mem_req_id(l2_if.req_data.tag),
        .mem_rsp_valid(mem_rsp_valid), .mem_rsp_ready(l2_if.rsp_ready),
        .mem_rsp_id(mem_rsp_id), .mem_rsp_data(mem_rsp_data), .idle(idle), .stat_merges(stat_merges),
        .stat_cross_src_merges(stat_cross_src_merges), .stat_mem_reads(stat_mem_reads),
        .stat_leaders('0), .stat_full_bypass('0), .stat_reader_bypass('0), .stat_nonmergeable('0),
        .stat_replies('0), .stat_peak_entries('0)
    );
endmodule
