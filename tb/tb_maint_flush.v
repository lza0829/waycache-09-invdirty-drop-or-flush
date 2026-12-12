`timescale 1ns/1ps
`include "waycache_defs.vh"

// 按地址失效与全片脏行冲刷维护验证激励
module tb_maint_flush;
    reg clk;
    reg rst_n;

    reg                  req_valid;
    wire                 req_ready;
    reg  [1:0]           req_op;
    reg  [`WC_ADDR_W-1:0] req_addr;
    reg  [`WC_DATA_W-1:0] req_wdata;
    reg  [`WC_STRB_W-1:0] req_wstrb;
    wire                 rsp_valid;
    wire [`WC_DATA_W-1:0] rsp_rdata;
    wire                 rsp_hit;
    wire                 rsp_err;

    wire                 mem_req_valid;
    wire                 mem_req_write;
    wire [`WC_ADDR_W-1:0] mem_req_addr;
    wire [`WC_DATA_W-1:0] mem_req_wdata;
    reg                  mem_req_ready;
    reg                  mem_rsp_valid;
    reg  [`WC_DATA_W-1:0] mem_rsp_rdata;
    reg                  mem_rsp_err;

    wire [15:0] cnt_req, cnt_miss, cnt_wb, cnt_maint;
    wire [15:0] cnt_inv_wb;
    wire        dbg_invdirty_policy;
    reg  [31:0] slow_mem [0:1023];
    reg  [31:0] golden_mem [0:1023];
    reg         mem_busy;
    reg         mem_is_wr;
    reg  [13:0] mem_lat_addr;
    reg  [31:0] mem_lat_wdata;
    integer     errors;
    integer     i;

`ifdef WC_INVDIRTY_FLUSH
    localparam POLICY_FLUSH = 1'b1;
`else
    localparam POLICY_FLUSH = 1'b0;
`endif

    waycache_top dut (
        .clk              (clk),
        .rst_n            (rst_n),
        .req_valid        (req_valid),
        .req_ready        (req_ready),
        .req_op           (req_op),
        .req_addr         (req_addr),
        .req_wdata        (req_wdata),
        .req_wstrb        (req_wstrb),
        .rsp_valid        (rsp_valid),
        .rsp_rdata        (rsp_rdata),
        .rsp_hit          (rsp_hit),
        .rsp_err          (rsp_err),
        .mem_req_valid    (mem_req_valid),
        .mem_req_write    (mem_req_write),
        .mem_req_addr     (mem_req_addr),
        .mem_req_wdata    (mem_req_wdata),
        .mem_req_ready    (mem_req_ready),
        .mem_rsp_valid    (mem_rsp_valid),
        .mem_rsp_rdata    (mem_rsp_rdata),
        .mem_rsp_err      (mem_rsp_err),
        .err_clear        (1'b0),
        .watchdog_limit   (16'd64),
        .err_sticky       (),
        .err_timeout      (),
        .err_count        (),
        .cnt_req          (cnt_req),
        .cnt_rd_hit       (),
        .cnt_wr_hit       (),
        .cnt_miss         (cnt_miss),
        .cnt_wb           (cnt_wb),
        .cnt_maint        (cnt_maint),
        .cnt_way_conflict (),
        .dbg_state        (),
        .dbg_victim_way   (),
        .dbg_hit_way      (),
        .dbg_byte_parity  (),
        .dbg_invdirty_policy (dbg_invdirty_policy),
        .cnt_inv_wb       (cnt_inv_wb)
    );

    initial clk = 1'b0;
    always #5 clk = ~clk;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mem_req_ready <= 1'b1;
            mem_rsp_valid <= 1'b0;
            mem_rsp_rdata <= 32'd0;
            mem_rsp_err   <= 1'b0;
            mem_busy      <= 1'b0;
            mem_is_wr     <= 1'b0;
            mem_lat_addr  <= 14'd0;
            mem_lat_wdata <= 32'd0;
        end else begin
            mem_rsp_valid <= 1'b0;
            mem_rsp_err   <= 1'b0;
            if (!mem_busy) begin
                mem_req_ready <= 1'b1;
                if (mem_req_valid && mem_req_ready) begin
                    mem_busy      <= 1'b1;
                    mem_req_ready <= 1'b0;
                    mem_is_wr     <= mem_req_write;
                    mem_lat_addr  <= mem_req_addr;
                    mem_lat_wdata <= mem_req_wdata;
                end
            end else begin
                mem_busy      <= 1'b0;
                mem_req_ready <= 1'b1;
                mem_rsp_valid <= 1'b1;
                if (mem_is_wr) begin
                    slow_mem[mem_lat_addr[9:0]] <= mem_lat_wdata;
                end else begin
                    mem_rsp_rdata <= slow_mem[mem_lat_addr[9:0]];
                end
            end
        end
    end

    task automatic issue(input [1:0] op, input [13:0] addr, input [31:0] wdata, input [3:0] strb);
        begin
            @(negedge clk);
            while (!req_ready) @(negedge clk);
            req_valid = 1'b1;
            req_op    = op;
            req_addr  = addr;
            req_wdata = wdata;
            req_wstrb = strb;
            @(negedge clk);
            req_valid = 1'b0;
            while (!rsp_valid) @(posedge clk);
            $display("MAINT op=%0d addr=0x%04x hit=%0d rdata=0x%08x wb=%0d maint=%0d",
                     op, addr, rsp_hit, rsp_rdata, cnt_wb, cnt_maint);
        end
    endtask

    initial begin
        errors    = 0;
        req_valid = 1'b0;
        req_op    = 2'd0;
        req_addr  = 14'd0;
        req_wdata = 32'd0;
        req_wstrb = 4'b1111;
        for (i = 0; i < 1024; i = i + 1) begin
            slow_mem[i]   = 32'h3300_0000 | i;
            golden_mem[i] = 32'h3300_0000 | i;
        end

        rst_n = 1'b0;
        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        // 策略钩必须与编译期口径一致
        if (dbg_invdirty_policy !== POLICY_FLUSH) begin
            $display("FAIL_POLICY_HOOK dut=%0d expect=%0d", dbg_invdirty_policy, POLICY_FLUSH);
            errors = errors + 1;
        end

        // 写 3 个不同组的脏行
        issue(`WC_OP_WRITE, 14'h0004, 32'hAAAA_0001, 4'b1111); // set=1
        issue(`WC_OP_WRITE, 14'h0010, 32'hBBBB_0002, 4'b1111); // set=4
        issue(`WC_OP_WRITE, 14'h003C, 32'hCCCC_0003, 4'b1111); // set=15

        // 对 set=1 执行按地址失效
        issue(`WC_OP_INV_ADDR, 14'h0004, 32'd0, 4'b0000);
        if (!rsp_hit) errors = errors + 1;
        if (POLICY_FLUSH) begin
            // 刷后再废：失效前脏行内容必须已落盘，刷写突发计数 +1
            if (cnt_inv_wb !== 16'd1) begin
                $display("FAIL_INV_WB_FLUSH cnt_inv_wb=%0d expect=1", cnt_inv_wb);
                errors = errors + 1;
            end
            golden_mem[4] = 32'hAAAA_0001;
        end else begin
            // 直接作废：失效不产生任何刷写突发
            if (cnt_inv_wb !== 16'd0) begin
                $display("FAIL_INV_WB_DROP cnt_inv_wb=%0d expect=0", cnt_inv_wb);
                errors = errors + 1;
            end
        end
        // 失效后再读必须缺失回填，读到的是该策略下的慢存真值
        issue(`WC_OP_READ, 14'h0004, 32'd0, 4'b0000);
        if (rsp_hit || rsp_rdata !== golden_mem[10'h004]) begin
            $display("FAIL_INV expected miss and mem 0x%08x, got hit=%0d rdata=0x%08x",
                     golden_mem[10'h004], rsp_hit, rsp_rdata);
            errors = errors + 1;
        end

        // 全片冲刷：其余两个脏行(0x0010, 0x003C)应写回慢存，且仍保留有效位（再读直接命中）
        issue(`WC_OP_FLUSH_ALL, 14'd0, 32'd0, 4'b0000);
        if (slow_mem[10'h010] !== 32'hBBBB_0002 || slow_mem[10'h03C] !== 32'hCCCC_0003) begin
            $display("FAIL_FLUSH slow[0x10]=0x%08x slow[0x3c]=0x%08x", slow_mem[10'h010], slow_mem[10'h03C]);
            errors = errors + 1;
        end
        // 两行都仅字位零被写脏，黄金模型只更新对应单字
        golden_mem[16] = 32'hBBBB_0002;
        golden_mem[60] = 32'hCCCC_0003;
        issue(`WC_OP_READ, 14'h0010, 32'd0, 4'b0000);
        if (!rsp_hit || rsp_rdata !== 32'hBBBB_0002) errors = errors + 1;

        // 再次冲刷不应产生额外写回（脏位已清零）
        issue(`WC_OP_FLUSH_ALL, 14'd0, 32'd0, 4'b0000);
        // drop 策略仅 2 次全片冲刷写回；flush 策略另含 1 次按址失效刷写
        if (cnt_wb !== (POLICY_FLUSH ? 16'd3 : 16'd2)) begin
            $display("FAIL_SECOND_FLUSH cnt_wb=%0d policy=%0d", cnt_wb, POLICY_FLUSH);
            errors = errors + 1;
        end

        // 黄金主存对读：慢存内容必须与策略期望的黄金模型逐字一致
        for (i = 0; i < 256; i = i + 1) begin
            if (slow_mem[i] !== golden_mem[i]) begin
                $display("FAIL_GOLDEN idx=%0d slow=0x%08x gold=0x%08x",
                         i, slow_mem[i], golden_mem[i]);
                errors = errors + 1;
            end
        end

        $display("SUMMARY req=%0d wb=%0d inv_wb=%0d maint=%0d errors=%0d",
                 cnt_req, cnt_wb, cnt_inv_wb, cnt_maint, errors);
        if (errors == 0) begin
            $display("SIM_PASS maint_flush");
        end else begin
            $display("SIM_FAIL maint_flush errors=%0d", errors);
            $fatal(1);
        end
        $finish;
    end
endmodule
