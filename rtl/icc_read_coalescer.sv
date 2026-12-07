// Bounded read coalescer for one cluster. One request and one completion port.
// All requests represent single complete read beats with no side effects.
module icc_read_coalescer #(
    parameter int LINE_ADDR_W = 32,
    parameter int DATA_W = 512,
    parameter int ATTR_W = 4,
    parameter int SRC_W = 2,
    parameter int TAG_W = 8,
    parameter int ENTRIES = 8,
    parameter int READERS_PER_ENTRY = 4, // Includes the leader.
    parameter int BYPASS_ENTRIES = 8,
    parameter int COUNTER_W = 32,
    localparam int MEM_ID_W = $clog2(ENTRIES + BYPASS_ENTRIES)
) (
    input  logic clk,
    input  logic reset,

    input  logic                   req_valid,
    output logic                   req_ready,
    input  logic [LINE_ADDR_W-1:0] req_line,
    input  logic [ATTR_W-1:0]      req_attr,
    input  logic [SRC_W-1:0]       req_src,
    input  logic [TAG_W-1:0]       req_tag,
    input  logic                   req_mergeable,

    output logic                   rsp_valid,
    input  logic                   rsp_ready,
    output logic [SRC_W-1:0]       rsp_src,
    output logic [TAG_W-1:0]       rsp_tag,
    output logic [DATA_W-1:0]      rsp_data,

    output logic                   mem_req_valid,
    input  logic                   mem_req_ready,
    output logic [LINE_ADDR_W-1:0] mem_req_line,
    output logic [ATTR_W-1:0]      mem_req_attr,
    output logic [MEM_ID_W-1:0]    mem_req_id,

    input  logic                mem_rsp_valid,
    output logic                mem_rsp_ready,
    input  logic [MEM_ID_W-1:0] mem_rsp_id,
    input  logic [DATA_W-1:0]   mem_rsp_data,

    output logic idle,
    output logic [COUNTER_W-1:0] stat_leaders,
    output logic [COUNTER_W-1:0] stat_merges,
    output logic [COUNTER_W-1:0] stat_cross_src_merges,
    output logic [COUNTER_W-1:0] stat_full_bypass,
    output logic [COUNTER_W-1:0] stat_reader_bypass,
    output logic [COUNTER_W-1:0] stat_nonmergeable,
    output logic [COUNTER_W-1:0] stat_mem_reads,
    output logic [COUNTER_W-1:0] stat_replies,
    output logic [COUNTER_W-1:0] stat_peak_entries
);
    localparam int READER_IDX_W = (READERS_PER_ENTRY > 1) ? $clog2(READERS_PER_ENTRY) : 1;
    localparam int READER_COUNT_W = $clog2(READERS_PER_ENTRY + 1);

    typedef struct packed {
        logic [SRC_W-1:0] src;
        logic [TAG_W-1:0] tag;
    } reader_t;

    // used includes entries draining replies. pending is the set open to merging.
    logic [ENTRIES-1:0] used, pending;
    logic [LINE_ADDR_W-1:0] line_addr [ENTRIES];
    logic [ATTR_W-1:0] line_attr [ENTRIES];
    logic [READER_COUNT_W-1:0] reader_count [ENTRIES];
    reader_t readers [ENTRIES][READERS_PER_ENTRY];

    logic [BYPASS_ENTRIES-1:0] bypass_used, bypass_pending;
    reader_t bypass_reader [BYPASS_ENTRIES];

    logic reply_valid;
    logic [MEM_ID_W-1:0] reply_id;
    logic [READER_IDX_W-1:0] reply_reader_index;
    logic [DATA_W-1:0] reply_data;

    int match_index, free_entry, free_bypass;
    int occupancy;
    logic merge_request, allocate_entry, request_accepted;
    logic can_load_mem_req;
    logic response_id_live, final_reader, reply_is_bypass;

    always_comb begin
        match_index = -1;
        free_entry = -1;
        free_bypass = -1;
        occupancy = 0;
        for (int entry = 0; entry < ENTRIES; entry++) begin
            if (used[entry]) begin
                occupancy++;
                if (req_mergeable && pending[entry] && req_line == line_addr[entry]
                    && req_attr == line_attr[entry] && match_index == -1)
                    match_index = entry;
            end else if (free_entry == -1) begin
                free_entry = entry;
            end
        end
        for (int slot = 0; slot < BYPASS_ENTRIES; slot++) begin
            if (!bypass_used[slot] && free_bypass == -1)
                free_bypass = slot;
        end

        merge_request = 1'b0;
        if (match_index >= 0)
            merge_request = int'(reader_count[match_index]) < READERS_PER_ENTRY;

        // A matching read with a full reader list bypasses. Do not create
        // a second open tracked entry for the same key.
        allocate_entry = req_mergeable && match_index == -1 && free_entry >= 0;
        can_load_mem_req = !mem_req_valid || mem_req_ready;
        req_ready = !reset && (merge_request ||
                    (can_load_mem_req && (allocate_entry || free_bypass >= 0)));
        request_accepted = req_valid && req_ready;
    end

    always_comb begin
        response_id_live = 1'b0;
        if (int'(mem_rsp_id) < ENTRIES)
            response_id_live = pending[int'(mem_rsp_id)];
        else if (int'(mem_rsp_id) < ENTRIES + BYPASS_ENTRIES)
            response_id_live = bypass_pending[int'(mem_rsp_id) - ENTRIES];

        mem_rsp_ready = !reset && !reply_valid && (!mem_rsp_valid || response_id_live);
        reply_is_bypass = int'(reply_id) >= ENTRIES;
        rsp_valid = !reset && reply_valid;
        rsp_data = reply_data;
        rsp_src = '0;
        rsp_tag = '0;
        final_reader = 1'b0;
        if (reply_valid) begin
            if (reply_is_bypass) begin
                rsp_src = bypass_reader[int'(reply_id) - ENTRIES].src;
                rsp_tag = bypass_reader[int'(reply_id) - ENTRIES].tag;
                final_reader = 1'b1;
            end else begin
                rsp_src = readers[int'(reply_id)][reply_reader_index].src;
                rsp_tag = readers[int'(reply_id)][reply_reader_index].tag;
                final_reader = int'(reply_reader_index) + 1 == int'(reader_count[int'(reply_id)]);
            end
        end
    end

    assign idle = !mem_req_valid && !reply_valid && !(|used) && !(|bypass_used);

    always_ff @(posedge clk) begin
        if (reset) begin
            used                  <= '0;
            pending               <= '0;
            bypass_used           <= '0;
            bypass_pending        <= '0;
            mem_req_valid         <= 1'b0;
            mem_req_line          <= '0;
            mem_req_attr          <= '0;
            mem_req_id            <= '0;
            reply_valid           <= 1'b0;
            reply_id              <= '0;
            reply_reader_index    <= '0;
            reply_data            <= '0;
            stat_leaders          <= '0;
            stat_merges           <= '0;
            stat_cross_src_merges <= '0;
            stat_full_bypass      <= '0;
            stat_reader_bypass    <= '0;
            stat_nonmergeable     <= '0;
            stat_mem_reads        <= '0;
            stat_replies          <= '0;
            stat_peak_entries     <= '0;
        end else begin
            if (mem_req_valid && mem_req_ready) begin
                mem_req_valid <= 1'b0;
                stat_mem_reads <= stat_mem_reads + 1'b1;
            end

            if (request_accepted) begin
                if (merge_request) begin
                    readers[match_index][READER_IDX_W'(reader_count[match_index])]
                        <= {req_src, req_tag};
                    reader_count[match_index] <= reader_count[match_index] + 1'b1;
                    stat_merges <= stat_merges + 1'b1;
                    if (req_src != readers[match_index][0].src)
                        stat_cross_src_merges <= stat_cross_src_merges + 1'b1;
                end else begin
                    mem_req_valid <= 1'b1;
                    mem_req_line <= req_line;
                    mem_req_attr <= req_attr;
                    if (allocate_entry) begin
                        used[free_entry] <= 1'b1;
                        pending[free_entry] <= 1'b1;
                        line_addr[free_entry] <= req_line;
                        line_attr[free_entry] <= req_attr;
                        reader_count[free_entry] <= READER_COUNT_W'(1);
                        readers[free_entry][0] <= {req_src, req_tag};
                        mem_req_id <= MEM_ID_W'(free_entry);
                        stat_leaders <= stat_leaders + 1'b1;
                    end else begin
                        bypass_used[free_bypass] <= 1'b1;
                        bypass_pending[free_bypass] <= 1'b1;
                        bypass_reader[free_bypass] <= {req_src, req_tag};
                        mem_req_id <= MEM_ID_W'(ENTRIES + free_bypass);
                        if (!req_mergeable)
                            stat_nonmergeable <= stat_nonmergeable + 1'b1;
                        else if (match_index >= 0)
                            stat_reader_bypass <= stat_reader_bypass + 1'b1;
                        else
                            stat_full_bypass <= stat_full_bypass + 1'b1;
                    end
                end
            end

            if (mem_rsp_valid && mem_rsp_ready) begin
                reply_valid <= 1'b1;
                reply_id <= mem_rsp_id;
                reply_data <= mem_rsp_data;
                reply_reader_index <= '0;
                // A read can merge on this edge. The fanout observes the
                // updated count on the next cycle. Later reads cannot join.
                if (int'(mem_rsp_id) < ENTRIES)
                    pending[int'(mem_rsp_id)] <= 1'b0;
                else
                    bypass_pending[int'(mem_rsp_id) - ENTRIES] <= 1'b0;
            end

            if (rsp_valid && rsp_ready) begin
                stat_replies <= stat_replies + 1'b1;
                if (final_reader) begin
                    reply_valid <= 1'b0;
                    if (reply_is_bypass)
                        bypass_used[int'(reply_id) - ENTRIES] <= 1'b0;
                    else
                        used[int'(reply_id)] <= 1'b0;
                end else begin
                    reply_reader_index <= reply_reader_index + 1'b1;
                end
            end

            // Observe the actual cycle occupancy, including draining entries.
            if (COUNTER_W'(occupancy) > stat_peak_entries)
                stat_peak_entries <= COUNTER_W'(occupancy);
        end
    end

`ifndef SYNTHESIS
    initial begin
        if (ENTRIES < 1 || BYPASS_ENTRIES < 1 || READERS_PER_ENTRY < 1)
            $fatal(1, "ICC requires at least one entry, bypass slot and reader per entry");
    end
    always @(posedge clk) begin
        if (!reset && mem_rsp_valid && !response_id_live)
            $fatal(1, "ICC got an unexpected downstream response ID %0d", mem_rsp_id);
    end
`endif
endmodule
