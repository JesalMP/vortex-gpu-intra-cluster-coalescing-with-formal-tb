module tb_icc_vortex_read_link;
    import VX_gpu_pkg::*;
    localparam int DATA_BYTES = 64;
    localparam int LINE_ADDR_W = 26;
    localparam int TAG_W = UUID_WIDTH + 8;
    localparam logic [LINE_ADDR_W-1:0] LINE_ADDR = 26'h123;
    localparam logic [TAG_W-1:0] TAG_A = {UUID_WIDTH'(1), 8'h42};
    localparam logic [TAG_W-1:0] TAG_B = {UUID_WIDTH'(2), 8'hA6};
    localparam logic [DATA_BYTES*8-1:0] LINE_DATA = {8{64'h0123456789ABCDEF}};

    bit clk = 0;
    always #5 clk = ~clk;
    logic reset;
    logic [1:0] read_mergeable;
    logic idle;
    logic [31:0] stat_merges, stat_cross_port_merges, stat_mem_reads;

    VX_mem_bus_if #(.DATA_SIZE(DATA_BYTES), .ADDR_WIDTH(LINE_ADDR_W), .TAG_WIDTH(TAG_W)) socket_if [2]();
    VX_mem_bus_if #(.DATA_SIZE(DATA_BYTES), .ADDR_WIDTH(LINE_ADDR_W), .TAG_WIDTH(TAG_W)) l2_if ();

    icc_vortex_read_link #(
        .NUM_INPUTS(2), .DATA_BYTES(DATA_BYTES), .LINE_ADDR_W(LINE_ADDR_W),
        .INPUT_TAG_W(TAG_W), .OUTPUT_TAG_W(TAG_W), .ENTRIES(2),
        .READERS_PER_ENTRY(2), .BYPASS_ENTRIES(2)
    ) dut (.*);

    int forwarded, replies_a, replies_b;
    logic [TAG_W-1:0] sent_tag [2];
    always @(posedge clk) begin
        if (reset) begin
            forwarded = 0;
            replies_a = 0;
            replies_b = 0;
        end else begin
            if (l2_if.req_valid && l2_if.req_ready) begin
                if (forwarded >= 2 || l2_if.req_data.rw ||
                    l2_if.req_data.addr != LINE_ADDR || !(&l2_if.req_data.byteen) ||
                    l2_if.req_data.attr != '0)
                    $fatal(1, "Unexpected request at Vortex L2 port");
                sent_tag[forwarded] = l2_if.req_data.tag;
                forwarded++;
            end
            if (socket_if[0].rsp_valid && socket_if[0].rsp_ready) begin
                if (socket_if[0].rsp_data.tag !== TAG_A || socket_if[0].rsp_data.data !== LINE_DATA)
                    $fatal(1, "Socket A did not get its original tag and data");
                replies_a++;
            end
            if (socket_if[1].rsp_valid && socket_if[1].rsp_ready) begin
                if (socket_if[1].rsp_data.tag !== TAG_B || socket_if[1].rsp_data.data !== LINE_DATA)
                    $fatal(1, "Socket B did not get its original tag and data");
                replies_b++;
            end
        end
    end

    task automatic serve(input int which);
        @(negedge clk);
        while (forwarded <= which) @(negedge clk);
        l2_if.rsp_data.tag = sent_tag[which];
        l2_if.rsp_data.data = LINE_DATA;
        l2_if.rsp_valid = 1;
        do @(posedge clk); while (!l2_if.rsp_ready);
        @(negedge clk);
        l2_if.rsp_valid = 0;
    endtask

    task automatic run_pair(input bit merge);
        @(negedge clk);
        reset = 1;
        socket_if[0].req_valid = 0;
        socket_if[1].req_valid = 0;
        socket_if[0].rsp_ready = 0;
        socket_if[1].rsp_ready = 1;
        l2_if.req_ready = 1;
        l2_if.rsp_valid = 0;
        l2_if.rsp_data = '0;
        read_mergeable = {2{merge}};
        repeat (2) @(negedge clk);
        reset = 0;

        socket_if[0].req_data = '0;
        socket_if[0].req_data.addr = LINE_ADDR;
        socket_if[0].req_data.byteen = '1;
        socket_if[0].req_data.tag = TAG_A;
        socket_if[0].req_valid = 1;
        socket_if[1].req_data = '0;
        socket_if[1].req_data.addr = LINE_ADDR;
        socket_if[1].req_data.byteen = '1;
        socket_if[1].req_data.tag = TAG_B;
        socket_if[1].req_valid = 1;
        @(posedge clk);
        if (!socket_if[0].req_ready || socket_if[1].req_ready)
            $fatal(1, "Arbiter did not grant socket A first");
        @(negedge clk);
        socket_if[0].req_valid = 0;
        do @(posedge clk); while (!socket_if[1].req_ready);
        @(negedge clk);
        socket_if[1].req_valid = 0;

        serve(0);
        repeat (3) begin
            @(negedge clk);
            if (!socket_if[0].rsp_valid || socket_if[1].rsp_valid ||
                socket_if[0].rsp_data.tag !== TAG_A)
                $fatal(1, "Reply routing changed under a stalled socket");
        end
        socket_if[0].rsp_ready = 1;
        if (!merge) serve(1);
        wait (idle);
        @(negedge clk);
        if (replies_a != 1 || replies_b != 1 || stat_mem_reads != (merge ? 32'd1 : 32'd2)
            || stat_merges != 32'(merge) || stat_cross_port_merges != 32'(merge)
            || forwarded != (merge ? 1 : 2))
            $fatal(1, "Bad Vortex adapter results");
        $display("PASS: Vortex native bus, mergeable=%0d, L2 requests=%0d, socket replies=%0d",
                 merge, forwarded, replies_a + replies_b);
    endtask

    initial begin
        run_pair(1);
        run_pair(0);
        $finish;
    end
    initial begin
        repeat (1000) @(posedge clk);
        $fatal(1, "Vortex ICC adapter test timed out");
    end
endmodule
