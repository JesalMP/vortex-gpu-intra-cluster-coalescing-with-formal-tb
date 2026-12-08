// Port-level reference model shared by the standalone and native-bus proofs.
module icc_formal_scoreboard #(
    parameter int LINE_ADDR_W = 4,
    parameter int DATA_W = 16,
    parameter int ATTR_W = 2,
    parameter int SRC_W = 2,
    parameter int TAG_W = 5,
    parameter int ENTRIES = 2,
    parameter int READERS_PER_ENTRY = 2,
    parameter int BYPASS_ENTRIES = 2,
    parameter int COUNTER_W = 4,
    parameter bit CHECK_CORE_STATS = 1,
    parameter int ID_W = $clog2(ENTRIES + BYPASS_ENTRIES),
    parameter int MEM_TAG_W = ID_W
) (
    input logic clk, reset,
    input logic req_valid, req_ready, req_mergeable,
    input logic [LINE_ADDR_W-1:0] req_line,
    input logic [ATTR_W-1:0] req_attr,
    input logic [SRC_W-1:0] req_src,
    input logic [TAG_W-1:0] req_tag,
    input logic rsp_valid, rsp_ready,
    input logic [SRC_W-1:0] rsp_src,
    input logic [TAG_W-1:0] rsp_tag,
    input logic [DATA_W-1:0] rsp_data,
    input logic mem_req_valid, mem_req_ready,
    input logic [LINE_ADDR_W-1:0] mem_req_line,
    input logic [ATTR_W-1:0] mem_req_attr,
    input logic [MEM_TAG_W-1:0] mem_req_id,
    input logic mem_rsp_valid, mem_rsp_ready,
    input logic [MEM_TAG_W-1:0] mem_rsp_id,
    input logic [DATA_W-1:0] mem_rsp_data,
    input logic idle,
    input logic [COUNTER_W-1:0] stat_leaders, stat_merges, stat_cross_src_merges,
    input logic [COUNTER_W-1:0] stat_full_bypass, stat_reader_bypass, stat_nonmergeable,
    input logic [COUNTER_W-1:0] stat_mem_reads, stat_replies, stat_peak_entries
);
    localparam int SLOTS = ENTRIES + BYPASS_ENTRIES;
    localparam int COUNT_W = $clog2(READERS_PER_ENTRY + 1);
    localparam int DRAIN_CYCLES = 1 + ENTRIES * (1 + READERS_PER_ENTRY) + 2 * BYPASS_ENTRIES;
    localparam int DRAIN_W = $clog2(DRAIN_CYCLES + 1);

    typedef enum logic [1:0] {FREE, QUEUED, ISSUED, RETURNING} phase_t;
    phase_t phase [SLOTS];
    logic [LINE_ADDR_W-1:0] line [SLOTS];
    logic [ATTR_W-1:0] attr [SLOTS];
    logic [SRC_W+TAG_W-1:0] readers [SLOTS][READERS_PER_ENTRY];
    logic [COUNT_W-1:0] reader_total [SLOTS];
    logic [MEM_TAG_W-1:0] issued_id [SLOTS];
    logic [COUNT_W-1:0] reply_index;
    logic [DATA_W-1:0] reply_data;

    logic req_fire, rsp_fire, command_fire, fill_fire;
    assign req_fire = req_valid && req_ready;
    assign rsp_fire = rsp_valid && rsp_ready;
    assign command_fire = mem_req_valid && mem_req_ready;
    assign fill_fire = mem_rsp_valid && mem_rsp_ready;

    // Track the memory peer's obligations directly from actual bus handshakes.
    // This state never depends on the reference model's choice to merge or bypass.
    logic [SLOTS-1:0] live, seen_id;
    logic [MEM_TAG_W-1:0] live_tag [SLOTS];
    logic [ID_W-1:0] command_index, fill_index;
    logic response_owed, legal_zero_cycle;
    assign command_index = ID_W'(mem_req_id);
    assign fill_index = ID_W'(mem_rsp_id);
    assign legal_zero_cycle = command_fire && mem_req_id == mem_rsp_id;
    always_comb begin
        response_owed = legal_zero_cycle;
        for (int i = 0; i < SLOTS; i++) begin
            if (fill_index == ID_W'(i) && live[i] && live_tag[i] == mem_rsp_id)
                response_owed = 1'b1;
        end
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            live <= '0;
            seen_id <= '0;
        end else begin
            if (command_fire && int'(command_index) < SLOTS) begin
                live[command_index] <= 1'b1;
                seen_id[command_index] <= 1'b1;
                live_tag[command_index] <= mem_req_id;
            end
            if (fill_fire && int'(fill_index) < SLOTS)
                live[fill_index] <= 1'b0;
        end
    end

    env_memory_responds_to_one_command: assume property (@(posedge clk) disable iff (reset)
        mem_rsp_valid |-> response_owed);
    env_memory_holds_stalled_response: assume property (@(posedge clk) disable iff (reset)
        mem_rsp_valid && !mem_rsp_ready |=> mem_rsp_valid && $stable({mem_rsp_id, mem_rsp_data}));

    // Allocate logical slots independently of the DUT's ID allocator. Bind a
    // slot to the actual ID when its memory command handshakes.
    int match_slot, tracked_free, bypass_free, allocation_slot;
    int queued_slot, returning_slot, fill_slot, tracked_used, slots_used;
    logic same_line_other_attr, same_key_returning;
    logic merge, leader, cross_src_merge, full_bypass, reader_bypass, nonmergeable;
    logic expected_ready, final_reply;

    always_comb begin
        match_slot = -1;
        tracked_free = -1;
        bypass_free = -1;
        queued_slot = -1;
        returning_slot = -1;
        fill_slot = -1;
        tracked_used = 0;
        slots_used = 0;
        same_line_other_attr = 1'b0;
        same_key_returning = 1'b0;
        for (int i = 0; i < SLOTS; i++) begin
            if (phase[i] == FREE) begin
                if (i < ENTRIES) tracked_free = i;
                else bypass_free = i;
            end else begin
                slots_used++;
                if (i < ENTRIES) tracked_used++;
                if (phase[i] == QUEUED) queued_slot = i;
                if (phase[i] == RETURNING) returning_slot = i;
                if (phase[i] == ISSUED && issued_id[i] == mem_rsp_id) fill_slot = i;
                if (i < ENTRIES && line[i] == req_line) begin
                    if (phase[i] == QUEUED || phase[i] == ISSUED) begin
                        if (attr[i] == req_attr) match_slot = i;
                        else same_line_other_attr = 1'b1;
                    end
                    if (phase[i] == RETURNING && attr[i] == req_attr)
                        same_key_returning = 1'b1;
                end
            end
        end
        if (legal_zero_cycle && queued_slot >= 0) fill_slot = queued_slot;

        merge = 1'b0;
        cross_src_merge = 1'b0;
        if (req_mergeable && match_slot >= 0) begin
            merge = (reader_total[match_slot] < COUNT_W'(READERS_PER_ENTRY));
            cross_src_merge = merge && req_src != readers[match_slot][0][TAG_W+:SRC_W];
        end
        leader = req_mergeable && match_slot < 0 && tracked_free >= 0;
        nonmergeable = !req_mergeable;
        full_bypass = req_mergeable && match_slot < 0 && tracked_free < 0;
        reader_bypass = req_mergeable && match_slot >= 0 && !merge;
        allocation_slot = leader ? tracked_free : bypass_free;
        expected_ready = merge || ((queued_slot < 0 || mem_req_ready) && allocation_slot >= 0);

        final_reply = 1'b0;
        if (returning_slot >= 0)
            final_reply = (reply_index + 1'b1 == reader_total[returning_slot]);
    end

    logic [COUNTER_W-1:0] leaders, merges, cross_merges, table_bypasses, reader_bypasses;
    logic [COUNTER_W-1:0] nonmergeable_reads, memory_reads, replies, peak_entries;

    always_ff @(posedge clk) begin
        if (reset) begin
            for (int i = 0; i < SLOTS; i++) phase[i] <= FREE;
            reply_index <= '0;
            leaders <= '0;
            merges <= '0;
            cross_merges <= '0;
            table_bypasses <= '0;
            reader_bypasses <= '0;
            nonmergeable_reads <= '0;
            memory_reads <= '0;
            replies <= '0;
            peak_entries <= '0;
        end else begin
            if (command_fire && queued_slot >= 0) begin
                phase[queued_slot] <= ISSUED;
                issued_id[queued_slot] <= mem_req_id;
                memory_reads <= memory_reads + 1'b1;
            end
            if (req_fire) begin
                if (merge) begin
                    readers[match_slot][reader_total[match_slot]] <= {req_src, req_tag};
                    reader_total[match_slot] <= reader_total[match_slot] + 1'b1;
                    merges <= merges + 1'b1;
                    if (cross_src_merge) cross_merges <= cross_merges + 1'b1;
                end else if (allocation_slot >= 0) begin
                    phase[allocation_slot] <= QUEUED;
                    line[allocation_slot] <= req_line;
                    attr[allocation_slot] <= req_attr;
                    readers[allocation_slot][0] <= {req_src, req_tag};
                    reader_total[allocation_slot] <= COUNT_W'(1);
                    if (leader) leaders <= leaders + 1'b1;
                    if (full_bypass) table_bypasses <= table_bypasses + 1'b1;
                    if (reader_bypass) reader_bypasses <= reader_bypasses + 1'b1;
                    if (nonmergeable) nonmergeable_reads <= nonmergeable_reads + 1'b1;
                end
            end
            if (rsp_fire && returning_slot >= 0) begin
                replies <= replies + 1'b1;
                if (final_reply) phase[returning_slot] <= FREE;
                else reply_index <= reply_index + 1'b1;
            end
            if (fill_fire && fill_slot >= 0) begin
                phase[fill_slot] <= RETURNING;
                reply_index <= '0;
                reply_data <= mem_rsp_data;
            end
            if (COUNTER_W'(tracked_used) > peak_entries) peak_entries <= COUNTER_W'(tracked_used);
        end
    end

    a_reset_blocks_handshakes: assert property (@(posedge clk)
        reset |-> !req_ready && !mem_rsp_ready && !rsp_valid);
    a_reset_clears_state: assert property (@(posedge clk)
        reset |=> idle && !mem_req_valid && !rsp_valid &&
        {stat_merges, stat_cross_src_merges, stat_mem_reads} == '0);
    // The native adapter only exposes ready on a selected, valid socket.
    a_request_admission: assert property (@(posedge clk) disable iff (reset)
        (req_valid || CHECK_CORE_STATS) |-> req_ready == expected_ready);
    a_command_valid: assert property (@(posedge clk) disable iff (reset)
        mem_req_valid == (queued_slot >= 0));
    a_fill_admission: assert property (@(posedge clk) disable iff (reset)
        mem_rsp_ready == (returning_slot < 0));
    a_reply_valid: assert property (@(posedge clk) disable iff (reset)
        rsp_valid == (returning_slot >= 0));
    a_idle: assert property (@(posedge clk) disable iff (reset) idle == (slots_used == 0));

    a_command_payload: assert property (@(posedge clk) disable iff (reset)
        mem_req_valid && queued_slot >= 0 |->
        {mem_req_line, mem_req_attr} == {line[queued_slot], attr[queued_slot]});
    a_command_id_namespace: assert property (@(posedge clk) disable iff (reset)
        mem_req_valid && queued_slot >= 0 |->
        mem_req_id == MEM_TAG_W'(command_index) && int'(command_index) < SLOTS &&
        (int'(command_index) < ENTRIES) == (queued_slot < ENTRIES));
    a_command_id_owned_once: assert property (@(posedge clk) disable iff (reset)
        mem_req_valid && int'(command_index) < SLOTS |-> !live[command_index]);
    a_id_reserved_during_fanout: assert property (@(posedge clk) disable iff (reset)
        mem_req_valid && returning_slot >= 0 |->
        mem_req_id != issued_id[returning_slot]);
    a_fill_has_reader_list: assert property (@(posedge clk) disable iff (reset)
        fill_fire |-> fill_slot >= 0);
    a_reply_payload: assert property (@(posedge clk) disable iff (reset)
        rsp_valid && returning_slot >= 0 |->
        {rsp_src, rsp_tag} == readers[returning_slot][reply_index] && rsp_data == reply_data);
    a_stalled_command: assert property (@(posedge clk) disable iff (reset)
        mem_req_valid && !mem_req_ready |=> mem_req_valid && $stable({mem_req_line, mem_req_attr, mem_req_id}));
    a_stalled_reply: assert property (@(posedge clk) disable iff (reset)
        rsp_valid && !rsp_ready |=> rsp_valid && $stable({rsp_src, rsp_tag, rsp_data}));
    a_visible_counters: assert property (@(posedge clk) disable iff (reset)
        {stat_merges, stat_cross_src_merges, stat_mem_reads} == {merges, cross_merges, memory_reads});

    if (CHECK_CORE_STATS) begin : g_core_stats
        localparam int REPLIES_OWED_W = $clog2(ENTRIES * READERS_PER_ENTRY + BYPASS_ENTRIES + 1);
        logic [REPLIES_OWED_W-1:0] replies_owed;
        logic [COUNTER_W-1:0] reply_credits;

        always_comb begin
            replies_owed = '0;
            for (int i = 0; i < SLOTS; i++) begin
                if (phase[i] != FREE) replies_owed += REPLIES_OWED_W'(reader_total[i]);
            end
            if (returning_slot >= 0) replies_owed -= REPLIES_OWED_W'(reply_index);
        end

        always_ff @(posedge clk) begin
            if (reset) reply_credits <= '0;
            else if (req_fire && !rsp_fire) reply_credits <= reply_credits + 1'b1;
            else if (rsp_fire && !req_fire) reply_credits <= reply_credits - 1'b1;
        end

        a_reset_clears_counters: assert property (@(posedge clk)
            reset |=> {stat_leaders, stat_full_bypass, stat_reader_bypass, stat_nonmergeable,
                       stat_replies, stat_peak_entries} == '0);
        a_allocation_counters: assert property (@(posedge clk) disable iff (reset)
            {stat_leaders, stat_full_bypass, stat_reader_bypass, stat_nonmergeable} ==
            {leaders, table_bypasses, reader_bypasses, nonmergeable_reads});
        a_completion_counters: assert property (@(posedge clk) disable iff (reset)
            {stat_replies, stat_peak_entries} == {replies, peak_entries});

        // Check conservation on every cycle, modulo counter width. At idle,
        // the command buffer and reader lists are empty, yielding the drained totals.
        a_command_accounting: assert property (@(posedge clk) disable iff (reset)
            (stat_leaders + stat_full_bypass + stat_reader_bypass + stat_nonmergeable) ==
            (stat_mem_reads + COUNTER_W'(mem_req_valid)));
        a_reply_accounting: assert property (@(posedge clk) disable iff (reset)
            (stat_mem_reads + stat_merges + COUNTER_W'(mem_req_valid)) == (stat_replies + reply_credits));
        a_reply_credits_match_reader_lists: assert property (@(posedge clk) disable iff (reset)
            reply_credits == COUNTER_W'(replies_owed));

        c_attribute_isolation: cover property (@(posedge clk) disable iff (reset)
            req_fire && req_mergeable && same_line_other_attr && match_slot < 0);
        if (COUNTER_W <= 5) begin : g_wrap
            c_read_counter_wrap: cover property (@(posedge clk) disable iff (reset)
                (&stat_mem_reads) && command_fire ##1 stat_mem_reads == '0);
            c_reply_counter_wrap: cover property (@(posedge clk) disable iff (reset)
                (&stat_replies) && rsp_fire ##1 stat_replies == '0);
        end
    end

    // One cycle to send a queued command, then at most one fill plus the
    // maximum fanout for each occupied slot when service is continuous.
    logic drain_step;
    logic [DRAIN_W-1:0] drain_steps;
    assign drain_step = !req_valid && mem_req_ready && rsp_ready && ((live == '0) || mem_rsp_valid);
    always_ff @(posedge clk) begin
        if (reset || !drain_step) drain_steps <= '0;
        else if (drain_steps < DRAIN_W'(DRAIN_CYCLES)) drain_steps <= drain_steps + 1'b1;
    end
    a_bounded_drain: assert property (@(posedge clk) disable iff (reset)
        drain_steps == DRAIN_W'(DRAIN_CYCLES) |-> idle);

    c_leader: cover property (@(posedge clk) disable iff (reset) req_fire && leader);
    c_full_table_bypass: cover property (@(posedge clk) disable iff (reset) req_fire && full_bypass);
    c_reader_limit_bypass: cover property (@(posedge clk) disable iff (reset) req_fire && reader_bypass);
    c_nonmergeable_same_key: cover property (@(posedge clk) disable iff (reset)
        req_fire && nonmergeable && match_slot >= 0);
    c_bypass_credit_recovery: cover property (@(posedge clk) disable iff (reset)
        req_valid && nonmergeable && bypass_free < 0 && rsp_fire && returning_slot >= ENTRIES
        ##1 req_fire);
    c_all_slots_busy: cover property (@(posedge clk) disable iff (reset) slots_used == SLOTS);
    c_late_same_key_read: cover property (@(posedge clk) disable iff (reset)
        req_fire && req_mergeable && same_key_returning && match_slot < 0);
    c_command_replaced: cover property (@(posedge clk) disable iff (reset)
        command_fire && req_fire && !merge);
    c_zero_cycle_fill: cover property (@(posedge clk) disable iff (reset) fill_fire && legal_zero_cycle);
    c_out_of_order_fill: cover property (@(posedge clk) disable iff (reset)
        command_fire && !fill_fire ##1 command_fire && !fill_fire
        ##1 fill_fire && mem_rsp_id == $past(mem_req_id));
    c_id_reused: cover property (@(posedge clk) disable iff (reset)
        command_fire && int'(command_index) < SLOTS && seen_id[command_index]);
    c_highest_tracked_id: cover property (@(posedge clk) disable iff (reset)
        command_fire && int'(command_index) == ENTRIES - 1);
    c_highest_bypass_id: cover property (@(posedge clk) disable iff (reset)
        command_fire && int'(command_index) == SLOTS - 1);
    c_command_stall: cover property (@(posedge clk) disable iff (reset)
        mem_req_valid && !mem_req_ready ##1 command_fire);
    c_reply_stall: cover property (@(posedge clk) disable iff (reset)
        rsp_valid && !rsp_ready ##1 rsp_fire);
    c_fill_stall: cover property (@(posedge clk) disable iff (reset)
        mem_rsp_valid && !mem_rsp_ready && rsp_fire && final_reply ##1 fill_fire);
    c_drain_all_slots: cover property (@(posedge clk) disable iff (reset)
        (slots_used == SLOTS && drain_step) ##1 drain_step[*DRAIN_CYCLES-1] ##1 idle);
    c_reset_queued: cover property (@(posedge clk) reset && queued_slot >= 0 ##1 idle);
    c_reset_fanout: cover property (@(posedge clk) reset && returning_slot >= 0 ##1 idle);

    if (READERS_PER_ENTRY > 1) begin : g_merges
        c_cross_src_merge: cover property (@(posedge clk) disable iff (reset) req_fire && cross_src_merge);
        c_same_src_merge: cover property (@(posedge clk) disable iff (reset)
            req_fire && merge && !cross_src_merge);
        c_merge_with_full_table: cover property (@(posedge clk) disable iff (reset)
            req_fire && merge && tracked_free < 0);
        c_merge_with_no_free_slots: cover property (@(posedge clk) disable iff (reset)
            req_fire && merge && slots_used == SLOTS);
        c_merge_while_command_stalled: cover property (@(posedge clk) disable iff (reset)
            req_fire && merge && mem_req_valid && !mem_req_ready);
        c_merge_on_fill: cover property (@(posedge clk) disable iff (reset)
            req_fire && merge && fill_fire && match_slot == fill_slot);
        c_maximum_fanout: cover property (@(posedge clk) disable iff (reset)
            rsp_fire && final_reply && returning_slot >= 0 && returning_slot < ENTRIES &&
            reader_total[returning_slot] == COUNT_W'(READERS_PER_ENTRY));
    end
    if (ENTRIES > 1) begin : g_spare_entry
        c_reader_limit_with_spare_entry: cover property (@(posedge clk) disable iff (reset)
            req_fire && reader_bypass && tracked_free >= 0);
    end
endmodule
