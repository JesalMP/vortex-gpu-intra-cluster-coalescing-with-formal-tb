module tb_icc_read_coalescer;
    localparam int LINE_ADDR_W = 8, ATTR_W = 2, SRC_W = 2, TAG_W = 8, DATA_W = 32;
    localparam int ENTRIES = 2, READERS_PER_ENTRY = 2, BYPASS_ENTRIES = 2;
    localparam int MEM_ID_W = $clog2(ENTRIES + BYPASS_ENTRIES);
    localparam int IDS = ENTRIES + BYPASS_ENTRIES;

    bit clk = 0;
    always #5 clk = ~clk;

    logic reset, req_valid, req_ready, req_mergeable, rsp_valid, rsp_ready, idle;
    logic [LINE_ADDR_W-1:0] req_line, mem_req_line;
    logic [ATTR_W-1:0] req_attr, mem_req_attr;
    logic [SRC_W-1:0] req_src, rsp_src;
    logic [TAG_W-1:0] req_tag, rsp_tag;
    logic mem_req_valid, mem_req_ready, mem_rsp_valid, mem_rsp_ready;
    logic [MEM_ID_W-1:0] mem_req_id, mem_rsp_id;
    logic [DATA_W-1:0] mem_rsp_data, rsp_data;
    logic [31:0] stat_leaders, stat_merges, stat_cross_src_merges, stat_full_bypass;
    logic [31:0] stat_reader_bypass, stat_nonmergeable, stat_mem_reads, stat_replies, stat_peak_entries;

    icc_read_coalescer #(
        .LINE_ADDR_W(LINE_ADDR_W), .ATTR_W(ATTR_W), .SRC_W(SRC_W),
        .TAG_W(TAG_W), .DATA_W(DATA_W), .ENTRIES(ENTRIES),
        .READERS_PER_ENTRY(READERS_PER_ENTRY), .BYPASS_ENTRIES(BYPASS_ENTRIES)
    ) dut (.*);

    bit expected_valid [1<<TAG_W];
    logic [SRC_W-1:0] expected_src [1<<TAG_W];
    logic [DATA_W-1:0] expected_data [1<<TAG_W];
    bit mem_live [IDS];
    logic [LINE_ADDR_W-1:0] mem_line [IDS];
    logic [ATTR_W-1:0] mem_attr [IDS];
    int inputs, outputs;
    bit req_stalled, rsp_stalled;
    logic [LINE_ADDR_W+ATTR_W+MEM_ID_W-1:0] last_mem_cmd;
    logic [SRC_W+TAG_W+DATA_W-1:0] last_reply;

    function automatic logic [DATA_W-1:0] read_value(
        input logic [LINE_ADDR_W-1:0] line,
        input logic [ATTR_W-1:0] attr
    );
        return {16'hC0A1, 6'b0, attr, line};
    endfunction

    always @(posedge clk) begin
        if (reset) begin
            inputs = 0;
            outputs = 0;
            req_stalled = 0;
            rsp_stalled = 0;
            foreach (expected_valid[i]) expected_valid[i] = 0;
            foreach (mem_live[i]) mem_live[i] = 0;
        end else begin
            if (req_stalled && (!mem_req_valid || {mem_req_line, mem_req_attr, mem_req_id} !== last_mem_cmd))
                $fatal(1, "Downstream request changed under backpressure");
            if (rsp_stalled && (!rsp_valid || {rsp_src, rsp_tag, rsp_data} !== last_reply))
                $fatal(1, "Upstream response changed under backpressure");

            if (req_valid && req_ready) begin
                if (expected_valid[req_tag]) $fatal(1, "Test reused a live upstream tag");
                expected_valid[req_tag] = 1;
                expected_src[req_tag] = req_src;
                expected_data[req_tag] = read_value(req_line, req_attr);
                inputs++;
            end

            if (mem_req_valid && mem_req_ready) begin
                if (mem_live[mem_req_id]) $fatal(1, "Downstream ID reused before reply");
                mem_live[mem_req_id] = 1;
                mem_line[mem_req_id] = mem_req_line;
                mem_attr[mem_req_id] = mem_req_attr;
            end

            if (mem_rsp_valid && mem_rsp_ready) begin
                if (!mem_live[mem_rsp_id]) $fatal(1, "Memory returned an unknown ID");
                mem_live[mem_rsp_id] = 0;
            end

            if (rsp_valid && rsp_ready) begin
                if (!expected_valid[rsp_tag]) $fatal(1, "Unexpected or duplicate upstream reply");
                if (rsp_src !== expected_src[rsp_tag] || rsp_data !== expected_data[rsp_tag])
                    $fatal(1, "Bad source or data on reply tag %0d", rsp_tag);
                expected_valid[rsp_tag] = 0;
                outputs++;
            end
            req_stalled = mem_req_valid && !mem_req_ready;
            rsp_stalled = rsp_valid && !rsp_ready;
            last_mem_cmd = {mem_req_line, mem_req_attr, mem_req_id};
            last_reply = {rsp_src, rsp_tag, rsp_data};
        end
    end

    task automatic restart;
        @(negedge clk);
        reset = 1;
        req_valid = 0;
        req_mergeable = 0;
        req_line = '0;
        req_attr = '0;
        req_src = '0;
        req_tag = '0;
        rsp_ready = 1;
        mem_req_ready = 1;
        mem_rsp_valid = 0;
        mem_rsp_id = '0;
        mem_rsp_data = '0;
        repeat (2) @(negedge clk);
        reset = 0;
    endtask

    task automatic drive_read(input int line, src, tag, input bit eligible, input int attr = 0);
        req_valid = 1;
        req_line = LINE_ADDR_W'(line);
        req_src = SRC_W'(src);
        req_tag = TAG_W'(tag);
        req_attr = ATTR_W'(attr);
        req_mergeable = eligible;
    endtask

    task automatic send_read(input int line, src, tag, input bit eligible = 1, input int attr = 0);
        @(negedge clk);
        drive_read(line, src, tag, eligible, attr);
        do @(posedge clk); while (!req_ready);
        @(negedge clk);
        req_valid = 0;
    endtask

    task automatic drive_reply(input int id);
        if (!mem_live[id]) $fatal(1, "Bad test response ID %0d", id);
        mem_rsp_valid = 1;
        mem_rsp_id = MEM_ID_W'(id);
        mem_rsp_data = read_value(mem_line[id], mem_attr[id]);
    endtask

    task automatic return_line(input int id);
        @(negedge clk);
        while (!mem_live[id]) @(negedge clk);
        drive_reply(id);
        do @(posedge clk); while (!mem_rsp_ready);
        @(negedge clk);
        mem_rsp_valid = 0;
    endtask

    task automatic verify_drained(input int requests, memory_reads);
        wait (idle);
        @(negedge clk);
        if (inputs != requests || outputs != requests || int'(stat_mem_reads) != memory_reads)
            $fatal(1, "Unexpected totals: in=%0d, out=%0d, memory=%0d", inputs, outputs, stat_mem_reads);
        if (stat_leaders + stat_merges + stat_full_bypass + stat_reader_bypass + stat_nonmergeable != 32'(inputs)
            || stat_mem_reads + stat_merges != 32'(inputs)
            || stat_replies != 32'(outputs)
            || stat_peak_entries > 32'(ENTRIES))
            $fatal(1, "ICC counter conservation check failed after drain");
    endtask

    initial begin
        restart();
        // A merge is accepted even while the original command is stalled.
        mem_req_ready = 0;
        send_read('h10, 0, 1);
        send_read('h10, 1, 2);
        if (stat_merges != 1 || stat_cross_src_merges != 1 || stat_mem_reads != 0)
            $fatal(1, "Failed cross-source merge of a queued command");
        mem_req_ready = 1;
        return_line(0);
        verify_drained(2, 1);
        $display("PASS: two sources, one memory read, two tagged replies");

        restart();
        send_read('h10, 0, 1); // tracked ID 0
        send_read('h20, 1, 2); // tracked ID 1; all entries now used
        send_read('h10, 1, 3); // existing match can still merge
        send_read('h30, 0, 4); // full-table bypass, ID 2
        send_read('h10, 2, 5); // reader-limit bypass, ID 3
        return_line(3);       // same-address bypass returns before its tracked leader
        send_read('h10, 3, 6); // still reader-full; reuse freed bypass ID
        return_line(1);
        return_line(3);
        return_line(2);
        return_line(0);
        verify_drained(6, 5);
        if (stat_leaders != 2 || stat_merges != 1 || stat_full_bypass != 1 ||
            stat_reader_bypass != 2 || stat_peak_entries != 2)
            $fatal(1, "Full table or reader capacity classification failed");
        $display("PASS: full-table hit, both bypass types and out-of-order replies");

        restart();
        send_read('h33, 0, 1);
        @(negedge clk);
        rsp_ready = 0;
        drive_read('h33, 1, 2, 1, 0);
        drive_reply(0);
        @(posedge clk);
        if (!req_ready || !mem_rsp_ready) $fatal(1, "Same-edge merge/reply did not handshake");
        @(negedge clk);
        req_valid = 0;
        mem_rsp_valid = 0;
        send_read('h33, 2, 3); // returns already buffered, so this needs a new leader
        repeat (3) @(negedge clk);
        rsp_ready = 1;
        return_line(1);
        verify_drained(3, 2);
        if (stat_leaders != 2 || stat_merges != 1)
            $fatal(1, "Incorrect eligibility at the reply boundary");
        $display("PASS: same-edge follower, late miss and stable stalled response");

        restart();
        send_read('h55, 0, 1, 1, 0);
        send_read('h55, 1, 2, 1, 1); // same address, different attributes
        send_read('h55, 0, 3, 0);    // nonmergeable readers use bypass credits
        send_read('h55, 1, 4, 0);
        @(negedge clk);
        drive_read('h55, 2, 5, 0, 0);
        repeat (3) begin
            @(posedge clk);
            if (req_ready) $fatal(1, "Accepted a request with no bypass credit");
        end
        return_line(2);
        do @(posedge clk); while (!req_ready);
        @(negedge clk);
        req_valid = 0;
        return_line(3);
        return_line(2);
        return_line(0);
        return_line(1);
        verify_drained(5, 5);
        if (stat_leaders != 2 || stat_nonmergeable != 3 || stat_merges != 0)
            $fatal(1, "Ineligible or mismatched read merged");
        $display("PASS: attribute isolation and bypass credit exhaustion/recovery");

        $display("PASS: all ICC directed tests");
        $finish;
    end

    initial begin
        repeat (2000) @(posedge clk);
        $fatal(1, "ICC test timed out");
    end
endmodule
