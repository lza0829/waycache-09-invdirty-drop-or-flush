`timescale 1ns/1ps
`include "waycache_defs.vh"

// 脏行按地址失效双策略互斥账目验证激励
//
// 编译期策略（与 waycache_top 同一宏，确保 DUT 与激励对账口径完全一致）：
//   默认 / -DWC_INVDIRTY_DROP：脏行直接作废，不发起刷写突发
//   -DWC_INVDIRTY_FLUSH      ：脏行刷后再废，先四字刷写下级慢存再清有效位
//
// 四档样本（失效策略全程一致）：
//   S1 目标脏行位于路零的按址失效
//   S2 目标脏行位于路一的按址失效
//   S3 干净行按址失效对照（任一策略都只清有效位、零刷写）
//   S4 无失效指令对照（全程绿灯，不得冒出任何刷写突发）
//
// 每页账目互锁：清行冲刷页（DUT 观测钩 cnt_inv_wb / dbg_invdirty_policy / 命中状态）、
// 慢存回填页（总线写请求逐拍计数）、黄金主存对读（golden_mem 逐字核对）。
module tb_inv_dirty;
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

    wire [15:0] cnt_wb, cnt_maint;
    wire [15:0] cnt_inv_wb;
    wire        dbg_invdirty_policy;
    wire        dbg_hit_way;

    // 下级慢存与黄金参考主存
    reg [31:0] slow_mem   [0:1023];
    reg [31:0] golden_mem [0:1023];

    reg        mem_busy;
    reg [2:0]  mem_delay;
    reg        mem_is_wr;
    reg [13:0] mem_lat_addr;
    reg [31:0] mem_lat_wdata;
    integer    cyc;
    integer    errors;
    integer    i;

    // 总线侧独立记账：慢存回填页看到的写回拍数（每次 mem_req_valid&write 握手 +1 拍）
    integer    bus_wr_beats;

    // 策略镜像：激励与 DUT 必须同口径，否则直接判失败
`ifdef WC_INVDIRTY_FLUSH
    localparam POLICY_FLUSH = 1'b1;
`else
    localparam POLICY_FLUSH = 1'b0;
`endif
    reg [8*16-1:0] policy_name;

    waycache_top dut (
        .clk                  (clk),
        .rst_n                (rst_n),
        .req_valid            (req_valid),
        .req_ready            (req_ready),
        .req_op               (req_op),
        .req_addr             (req_addr),
        .req_wdata            (req_wdata),
        .req_wstrb            (req_wstrb),
        .rsp_valid            (rsp_valid),
        .rsp_rdata            (rsp_rdata),
        .rsp_hit              (rsp_hit),
        .rsp_err              (rsp_err),
        .mem_req_valid        (mem_req_valid),
        .mem_req_write        (mem_req_write),
        .mem_req_addr         (mem_req_addr),
        .mem_req_wdata        (mem_req_wdata),
        .mem_req_ready        (mem_req_ready),
        .mem_rsp_valid        (mem_rsp_valid),
        .mem_rsp_rdata        (mem_rsp_rdata),
        .mem_rsp_err          (mem_rsp_err),
        .err_clear            (1'b0),
        .watchdog_limit       (16'd64),
        .err_sticky           (),
        .err_timeout          (),
        .err_count            (),
        .cnt_req              (),
        .cnt_rd_hit           (),
        .cnt_wr_hit           (),
        .cnt_miss             (),
        .cnt_wb               (cnt_wb),
        .cnt_maint            (cnt_maint),
        .cnt_way_conflict     (),
        .dbg_state            (),
        .dbg_victim_way       (),
        .dbg_hit_way          (dbg_hit_way),
        .dbg_byte_parity      (),
        .dbg_invdirty_policy  (dbg_invdirty_policy),
        .cnt_inv_wb           (cnt_inv_wb)
    );

    initial clk = 1'b0;
    always #5 clk = ~clk;

    // 两拍延迟慢存模型，与基础激励一致
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mem_req_ready <= 1'b1;
            mem_rsp_valid <= 1'b0;
            mem_rsp_rdata <= 32'd0;
            mem_rsp_err   <= 1'b0;
            mem_busy      <= 1'b0;
            mem_delay     <= 3'd0;
            mem_is_wr     <= 1'b0;
            mem_lat_addr  <= 14'd0;
            mem_lat_wdata <= 32'd0;
            cyc           <= 0;
        end else begin
            cyc <= cyc + 1;
            mem_rsp_valid <= 1'b0;
            mem_rsp_err   <= 1'b0;
            if (!mem_busy) begin
                mem_req_ready <= 1'b1;
                if (mem_req_valid && mem_req_ready) begin
                    mem_busy      <= 1'b1;
                    mem_req_ready <= 1'b0;
                    mem_delay     <= 3'd1;
                    mem_is_wr     <= mem_req_write;
                    mem_lat_addr  <= mem_req_addr;
                    mem_lat_wdata <= mem_req_wdata;
                end
            end else begin
                if (mem_delay == 3'd0) begin
                    mem_busy      <= 1'b0;
                    mem_req_ready <= 1'b1;
                    mem_rsp_valid <= 1'b1;
                    if (mem_is_wr) begin
                        slow_mem[mem_lat_addr[9:0]] <= mem_lat_wdata;
                        mem_rsp_rdata <= 32'd0;
                    end else begin
                        mem_rsp_rdata <= slow_mem[mem_lat_addr[9:0]];
                    end
                end else begin
                    mem_delay <= mem_delay - 3'd1;
                end
            end
        end
    end

    // 总线守望钩：逐拍记录写通道握手，慢存回填页据此与 DUT 计数钩对读
    // 每次刷写突发固定四字四拍（拍间允许因慢存反压出现空拍），按 4 拍折一行
    always @(posedge clk) begin
        if (rst_n && mem_req_valid && mem_req_ready && mem_req_write) begin
            bus_wr_beats = bus_wr_beats + 1;
        end
    end
    // 组合换算，避免与逐拍计数产生竞态
    wire [31:0] bus_wr_bursts_w = bus_wr_beats / 4;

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
        end
    endtask

    task automatic do_write_hit(input [13:0] addr, input [31:0] wdata);
        begin
            issue(`WC_OP_WRITE, addr, wdata, 4'b1111);
            // 黄金主存只在写命中改写片上内容；落盘时机由策略与后续维护动作决定
        end
    endtask

    // 把整行四字写入 golden_mem（刷后再废策略下，刷写完成时调用）
    task automatic golden_line_writeback(input [13:0] line_base, input [31:0] wdata);
        integer k;
        begin
            for (k = 0; k < 4; k = k + 1) golden_mem[line_base[9:0] + k] = wdata;
        end
    endtask

    task automatic check_golden_line(input integer sample_id, input [13:0] line_base);
        integer k;
        begin
            for (k = 0; k < 4; k = k + 1) begin
                if (slow_mem[line_base[9:0] + k] !== golden_mem[line_base[9:0] + k]) begin
                    $display("FAIL_GOLDEN sample=%0d off=%0d slow=0x%08x gold=0x%08x",
                             sample_id, k, slow_mem[line_base[9:0] + k], golden_mem[line_base[9:0] + k]);
                    errors = errors + 1;
                end
            end
        end
    endtask

    // 单档样本核查：一次按址失效前后，三处账目必须锁在同一策略上
    task automatic check_invalid_sample(
        input integer sample_id,
        input [13:0]  line_base,
        input         target_way,   // 预期命中路
        input         line_dirty,   // 失效前是否脏行
        input [31:0]  dirty_wdata   // 脏行承载的新数据
    );
        integer beats_before;
        integer bursts_before;
        integer inv_wb_before;
        integer wb_before;
        integer expect_burst;       // 本档按策略预期的刷写突发数（0 或 1）
        reg     sampled_way;        // 失效发起前采样命中路（flush 策略应答时该行已熄灭）
        begin
            beats_before  = bus_wr_beats;
            bursts_before = bus_wr_bursts_w;
            inv_wb_before = cnt_inv_wb;
            wb_before     = cnt_wb;
            expect_burst  = (line_dirty && POLICY_FLUSH) ? 1 : 0;

            // 请求握手后、失效执行前采样命中路
            @(negedge clk);
            while (!req_ready) @(negedge clk);
            req_valid = 1'b1;
            req_op    = `WC_OP_INV_ADDR;
            req_addr  = line_base;
            req_wdata = 32'd0;
            req_wstrb = 4'b0000;
            @(negedge clk);          // DUT 已锁存地址并进入按址清行查表
            sampled_way = dbg_hit_way;
            req_valid   = 1'b0;
            while (!rsp_valid) @(posedge clk);

            if (!rsp_hit) begin
                $display("FAIL_INVHIT sample=%0d expected hit on invalidation", sample_id);
                errors = errors + 1;
            end
            if (rsp_err) begin
                $display("FAIL_INVERR sample=%0d unexpected error response", sample_id);
                errors = errors + 1;
            end
            // 路零/路一归属必须与样本档位一致
            if (sampled_way !== target_way) begin
                $display("FAIL_INVWAY sample=%0d got_way=%0d expect_way=%0d",
                         sample_id, sampled_way, target_way);
                errors = errors + 1;
            end

            // 账目一：DUT 刷写突发计数钩（清行冲刷页）
            if (cnt_inv_wb - inv_wb_before !== expect_burst) begin
                $display("FAIL_CNT_INV_WB sample=%0d got=%0d expect=%0d", sample_id,
                         cnt_inv_wb - inv_wb_before, expect_burst);
                errors = errors + 1;
            end
            if ((cnt_wb - wb_before) !== expect_burst) begin
                $display("FAIL_CNT_WB sample=%0d got=%0d expect=%0d", sample_id,
                         cnt_wb - wb_before, expect_burst);
                errors = errors + 1;
            end

            // 账目二：总线侧写回突发（慢存回填页），必须与 DUT 钩同数
            if (bus_wr_bursts_w - bursts_before !== expect_burst) begin
                $display("FAIL_BUS_BURST sample=%0d got=%0d expect=%0d", sample_id,
                         bus_wr_bursts_w - bursts_before, expect_burst);
                errors = errors + 1;
            end
            if (bus_wr_beats - beats_before !== expect_burst * 4) begin
                $display("FAIL_BUS_BEATS sample=%0d got=%0d expect=%0d", sample_id,
                         bus_wr_beats - beats_before, expect_burst * 4);
                errors = errors + 1;
            end

            // 黄金主存对读：flush 策略下脏数据必须已落盘；drop 策略下慢存保持旧值
            if (line_dirty && POLICY_FLUSH) golden_line_writeback(line_base, dirty_wdata);
            check_golden_line(sample_id, line_base);

            // 失效后再读：必须缺失回填，且读到的内容符合该策略下的慢存真值
            issue(`WC_OP_READ, line_base, 32'd0, 4'b0000);
            if (rsp_hit) begin
                $display("FAIL_POSTINV_HIT sample=%0d line still valid after invalidation", sample_id);
                errors = errors + 1;
            end
            if (rsp_rdata !== golden_mem[line_base[9:0]]) begin
                $display("FAIL_POSTINV_DATA sample=%0d got=0x%08x gold=0x%08x", sample_id,
                         rsp_rdata, golden_mem[line_base[9:0]]);
                errors = errors + 1;
            end

            $display("INVDIRTY sample=%0d way=%0d dirty=%0d policy=%0s burst=%0d inv_wb=%0d bus_burst=%0d bus_beats=%0d",
                     sample_id, target_way, line_dirty, policy_name,
                     expect_burst, cnt_inv_wb, bus_wr_bursts_w, bus_wr_beats);
        end
    endtask

    // ---- 样本地址规划（互不干扰的四个组） ----
    // S1 组5  路零脏行：0x0014 行基址 0x0014（set=5）
    // S2 组6  路一脏行：同组先后装入两路，第二行落在路一 0x0058（set=6）
    // S3 组7  干净行  ：冷读装入后不写，0x001C（set=7）
    // S4 组8  无失效对照脏行：0x0020（set=8），只写不失效
    localparam [13:0] S1_BASE = 14'h0014;
    localparam [13:0] S2_W0   = 14'h0018; // 组6 路零
    localparam [13:0] S2_BASE = 14'h0058; // 组6 路一（同组后装入）
    localparam [13:0] S3_BASE = 14'h001C; // 组7 干净行
    localparam [13:0] S4_BASE = 14'h0020; // 组8 对照脏行

    integer mem_mismatch;

    initial begin
        errors         = 0;
        cyc            = 0;
        bus_wr_beats   = 0;
        policy_name    = POLICY_FLUSH ? "FLUSH" : "DROP";
        req_valid = 1'b0;
        req_op    = 2'd0;
        req_addr  = 14'd0;
        req_wdata = 32'd0;
        req_wstrb = 4'b0000;
        for (i = 0; i < 1024; i = i + 1) begin
            slow_mem[i]   = 32'h3300_0000 | i;
            golden_mem[i] = 32'h3300_0000 | i;
        end

        rst_n = 1'b0;
        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        // 策略口径锁死：DUT 观测钩必须与编译期激励镜像一致
        if (dbg_invdirty_policy !== POLICY_FLUSH) begin
            $display("FAIL_POLICY_HOOK dut=%0d tb=%0d", dbg_invdirty_policy, POLICY_FLUSH);
            errors = errors + 1;
        end
        $display("INVDIRTY_POLICY mode=%0s hook=%0d", policy_name, dbg_invdirty_policy);

        // ---- S1 路零脏行 ----
        // 冷读缺失装入路零，再整行写脏（四字同值便于黄金对读）
        issue(`WC_OP_READ, S1_BASE, 32'd0, 4'b0000);
        do_write_hit(S1_BASE,        32'hD1D1_0000);
        do_write_hit(S1_BASE + 14'd1, 32'hD1D1_0000);
        do_write_hit(S1_BASE + 14'd2, 32'hD1D1_0000);
        do_write_hit(S1_BASE + 14'd3, 32'hD1D1_0000);
        check_invalid_sample(1, S1_BASE, 1'b0, 1'b1, 32'hD1D1_0000);

        // ---- S2 路一脏行 ----
        // 同组先装路零、再装路一，目标行落在路一并写脏
        issue(`WC_OP_READ, S2_W0,   32'd0, 4'b0000);
        issue(`WC_OP_READ, S2_BASE, 32'd0, 4'b0000);
        do_write_hit(S2_BASE,        32'hD2D2_0000);
        do_write_hit(S2_BASE + 14'd1, 32'hD2D2_0000);
        do_write_hit(S2_BASE + 14'd2, 32'hD2D2_0000);
        do_write_hit(S2_BASE + 14'd3, 32'hD2D2_0000);
        check_invalid_sample(2, S2_BASE, 1'b1, 1'b1, 32'hD2D2_0000);

        // ---- S3 干净行按址失效对照 ----
        issue(`WC_OP_READ, S3_BASE, 32'd0, 4'b0000); // 干净装入
        check_invalid_sample(3, S3_BASE, 1'b0, 1'b0, 32'd0);

        // ---- S4 无失效指令对照：写脏后只做普通读，零刷写、全程绿灯 ----
        begin : S4_BLOCK
            integer s4_bursts;
            integer s4_inv_wb;
            s4_bursts = bus_wr_bursts_w;
            s4_inv_wb = cnt_inv_wb;
            issue(`WC_OP_READ, S4_BASE, 32'd0, 4'b0000);
            do_write_hit(S4_BASE, 32'hD4D4_0000);
            issue(`WC_OP_READ, S4_BASE, 32'd0, 4'b0000); // 脏行仍在、直接命中
            if (!rsp_hit || rsp_rdata !== 32'hD4D4_0000) begin
                $display("FAIL_S4_HIT got=0x%08x", rsp_rdata);
                errors = errors + 1;
            end
            if (bus_wr_bursts_w !== s4_bursts) begin
                $display("FAIL_S4_BUS bus_bursts=%0d delta=%0d expect=0",
                         bus_wr_bursts_w, bus_wr_bursts_w - s4_bursts);
                errors = errors + 1;
            end
            if (cnt_inv_wb !== s4_inv_wb) begin
                $display("FAIL_S4_INVWB cnt_inv_wb=%0d delta=%0d expect=0",
                         cnt_inv_wb, cnt_inv_wb - s4_inv_wb);
                errors = errors + 1;
            end
            // 无失效对照下 golden 保持慢存旧值，脏数据尚在片上
            if (slow_mem[S4_BASE[9:0]] !== golden_mem[S4_BASE[9:0]]) begin
                $display("FAIL_S4_GOLDEN slow=0x%08x gold=0x%08x",
                         slow_mem[S4_BASE[9:0]], golden_mem[S4_BASE[9:0]]);
                errors = errors + 1;
            end
            $display("INVDIRTY sample=4 dirty=1 policy=%0s burst=0 inv_wb=%0d bus_burst=%0d",
                     policy_name, cnt_inv_wb, bus_wr_bursts_w);
        end

        // 终局全片冲刷，把残余脏行落盘后做全量黄金主存对读
        issue(`WC_OP_FLUSH_ALL, 14'd0, 32'd0, 4'b0000);
        // S4 仅字位零被写脏，全片冲刷后只有该字落盘变化，其余三字仍是回填旧值
        golden_mem[S4_BASE[9:0]] = 32'hD4D4_0000;
        mem_mismatch = 0;
        for (i = 0; i < 256; i = i + 1) begin
            if (slow_mem[i] !== golden_mem[i]) mem_mismatch = mem_mismatch + 1;
        end
        if (mem_mismatch != 0) begin
            $display("FAIL_FINAL_GOLDEN mismatches=%0d", mem_mismatch);
            errors = errors + 1;
        end

        $display("SUMMARY policy=%0s inv_wb=%0d wb=%0d maint=%0d bus_bursts=%0d bus_beats=%0d errors=%0d",
                 policy_name, cnt_inv_wb, cnt_wb, cnt_maint, bus_wr_bursts_w, bus_wr_beats, errors);
        if (errors == 0) begin
            if (POLICY_FLUSH) $display("SIM_PASS inv_dirty_flush");
            else              $display("SIM_PASS inv_dirty_drop");
        end else begin
            $display("SIM_FAIL inv_dirty errors=%0d", errors);
            $fatal(1);
        end
        $finish;
    end
endmodule
