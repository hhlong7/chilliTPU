// mt_top.sv - board top for M4: AXI-Lite registers (spec/regmap.yaml v2) around one core.
//
// VARIANT picks the bitstream (INFO.VARIANT reports it):
//   0 M2     dnn_core. The layer lists run one layer at a time, tenant A's list then B's, on
//            the whole array. One set of buffers: tenant B's buffer commands are ignored, so
//            B's layers point at A's X, W and bias.
//   1 PAPER  mt_core with mode 1 (2 + 2 slices, one shared X stream) and no weight-load overlap,
//            tied here so synthesis removes what the paper's design does not have.
//   2 OURS   mt_core; mode and overlap come from the MODE register.
//
//   AXI-Lite --> axil_regs --register bus--> decode --+--> buffer window --> core buffer ports
//                                                     +--> layer lists ----> run sequencer --> core
//                                                     +<-- status, cycles <-- core
//
// The control register (CTRL.START) starts every enabled tenant's list on the same clock; from
// then on nothing depends on the bus, so CYCLES does not depend on bus timing (docs/regmap.md).
//
// Rules: synthesizable only, no initial blocks or delays, synchronous active-low reset.

module mt_top
  import dnn_regs_pkg::*;
#(
  parameter int VARIANT    = 2,
  parameter int ROWS       = dnn_pkg::ROWS,
  parameter int COLS       = dnn_pkg::COLS,
  parameter int MEM_DEPTH  = 4096,
  parameter int ACC_DEPTH  = 1024,
  parameter int BIAS_DEPTH = 512,
  localparam int ADDR_W    = $clog2(MEM_DEPTH),
  localparam int M_W       = $clog2(ACC_DEPTH+1),
  localparam int DIM_W     = 16,
  localparam int WORK_W    = 32,
  localparam int DATA_W    = dnn_pkg::DATA_W,
  localparam int BIAS_W    = dnn_pkg::BIAS_W,
  localparam int LIST_N    = 8
) (
  input  logic        clk,
  input  logic        rst_n,
  input  logic [11:0] s_axi_awaddr,
  input  logic        s_axi_awvalid,
  output logic        s_axi_awready,
  input  logic [31:0] s_axi_wdata,
  input  logic [3:0]  s_axi_wstrb,
  input  logic        s_axi_wvalid,
  output logic        s_axi_wready,
  output logic [1:0]  s_axi_bresp,
  output logic        s_axi_bvalid,
  input  logic        s_axi_bready,
  input  logic [11:0] s_axi_araddr,
  input  logic        s_axi_arvalid,
  output logic        s_axi_arready,
  output logic [31:0] s_axi_rdata,
  output logic [1:0]  s_axi_rresp,
  output logic        s_axi_rvalid,
  input  logic        s_axi_rready
);

  if (VARIANT < 0 || VARIANT > 2) begin : g_bad_variant
    $error("mt_top: VARIANT must be 0 (M2), 1 (paper) or 2 (ours)");
  end
  if (ADDR_W != 12) begin : g_bad_depth
    $error("mt_top: register map v2 has 12-bit buffer addresses (MEM_DEPTH = 4096)");
  end

  // ---------------------------------------------------------------- AXI-Lite -> register bus
  logic        wr_en, wr_ack, rd_en, rd_ack;
  logic [11:0] wr_addr, rd_addr;
  logic [31:0] wr_data, rd_data;

  axil_regs #(.ADDR_W(12), .DATA_W(32)) u_bus (
    .clk, .rst_n,
    .s_axi_awaddr, .s_axi_awvalid, .s_axi_awready, .s_axi_wdata, .s_axi_wstrb, .s_axi_wvalid,
    .s_axi_wready, .s_axi_bresp, .s_axi_bvalid, .s_axi_bready, .s_axi_araddr, .s_axi_arvalid,
    .s_axi_arready, .s_axi_rdata, .s_axi_rresp, .s_axi_rvalid, .s_axi_rready,
    .wr_en, .wr_addr, .wr_data, .wr_ack, .rd_en, .rd_addr, .rd_data, .rd_ack
  );

  // ---------------------------------------------------------------- layer descriptors
  typedef struct packed {
    logic [M_W-1:0]             m;
    logic [DIM_W-1:0]           kt, nt, n;
    logic [ADDR_W-1:0]          x_base, w_base, b_base, y_base;
    logic [dnn_pkg::SCALE_W-1:0] scale;
    logic [dnn_pkg::SHIFT_W-1:0] shift;
    logic                       relu;
    logic [WORK_W-1:0]          work;
  } desc_t;

  desc_t      fields  [2];          // the tenant's layer field registers
  desc_t      list    [2][LIST_N];
  logic [3:0] entries [2];
  logic [1:0] enable;
  logic [2:0] max_slices [2];
  logic [1:0] mode_q;
  logic       overlap_q;

  // ---------------------------------------------------------------- core-facing signals
  logic [1:0]                     x_we, w_we, b_we, y_we, y_re;
  logic [ADDR_W-1:0]              buf_addr;
  logic [ROWS*DATA_W-1:0]         x_wd;
  logic [COLS*DATA_W-1:0]         w_wd, y_wd;
  logic [COLS*BIAS_W-1:0]         b_wd;
  logic [1:0]                     y_rvalid;
  logic [1:0][COLS*DATA_W-1:0]    y_rdata;
  logic [1:0]                     t_busy;      // tenant cannot take buffer commands now
  logic [1:0]                     t_fin;       // pulse: tenant finished its list
  logic [1:0][15:0]               layers_done;
  logic [2:0]                     count_a, count_b;
  logic                           ovf, ovf_clr;
  logic                           go;          // pulse: CTRL.START accepted
  logic                           running;     // a run is in progress

  // ---------------------------------------------------------------- register decode
  logic       w_glob, w_tile;
  logic [1:0] w_ten;                         // write hits tenant block t
  logic [7:0] w_ofs;
  assign w_ofs     = wr_addr[7:0];
  assign w_ten[0]  = wr_addr[11:8] == 4'(T0_BASE >> 8);
  assign w_ten[1]  = wr_addr[11:8] == 4'(T1_BASE >> 8);
  assign w_glob    = wr_en;
  assign w_tile    = wr_en && (w_ten != 2'b00);

  // buffer window
  logic [31:0] buf_data [12];
  logic        cmd_write, cmd_t, cmd_ok;
  logic [4:0]  cmd;
  logic        fetch_wait;
  assign cmd_write = wr_en && wr_addr == BUF_CMD_ADDR;
  assign cmd       = wr_data[4:0];
  assign cmd_t     = wr_data[BUF_CMD_TENANT_LSB] && VARIANT != 0;   // M2: one buffer set, tenant B dropped
  // a command is carried out only if exactly one bit is set, the tenant exists and is idle
  assign cmd_ok    = cmd_write && $onehot(cmd) && !t_busy[cmd_t] && !(VARIANT == 0 && wr_data[BUF_CMD_TENANT_LSB]);

  always_comb begin
    for (int b = 0; b < 12; b++) b_wd[b*32 +: 32] = buf_data[b];
    x_wd = b_wd[ROWS*DATA_W-1:0];
    w_wd = b_wd[COLS*DATA_W-1:0];
    y_wd = b_wd[COLS*DATA_W-1:0];
    x_we = '0; w_we = '0; b_we = '0; y_we = '0; y_re = '0;
    if (cmd_ok && !fetch_wait) begin
      x_we[cmd_t] = cmd[BUF_CMD_STORE_X_LSB];
      w_we[cmd_t] = cmd[BUF_CMD_STORE_W_LSB];
      b_we[cmd_t] = cmd[BUF_CMD_STORE_BIAS_LSB];
      y_we[cmd_t] = cmd[BUF_CMD_STORE_Y_LSB];
      y_re[cmd_t] = cmd[BUF_CMD_FETCH_Y_LSB];
    end
  end

  // FETCH_Y holds the write response until the Y word is in BUF_DATA0..2
  assign wr_ack = wr_en && !(cmd_ok && cmd[BUF_CMD_FETCH_Y_LSB] && !(fetch_wait && y_rvalid[cmd_t]));

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      buf_addr   <= '0;
      buf_data   <= '{default: '0};
      fetch_wait <= 1'b0;
    end else begin
      if (wr_en && wr_addr == BUF_ADDR_ADDR) buf_addr <= wr_data[ADDR_W-1:0];
      for (int b = 0; b < 12; b++)
        if (wr_en && wr_addr == BUF_DATA0_ADDR + 12'(4*b)) buf_data[b] <= wr_data;
      if (cmd_ok && cmd[BUF_CMD_FETCH_Y_LSB]) begin
        if (!fetch_wait) fetch_wait <= 1'b1;
        else if (y_rvalid[cmd_t]) begin
          fetch_wait <= 1'b0;
          for (int b = 0; b < 3; b++) buf_data[b] <= y_rdata[cmd_t][b*32 +: 32];
          buf_addr <= buf_addr + 1'b1;
        end
      end else if (cmd_ok) begin
        buf_addr <= buf_addr + 1'b1;
      end
    end
  end

  // global and tenant registers
  assign go      = wr_en && wr_addr == CTRL_ADDR && wr_data[CTRL_START_LSB] && !running;

  // The layer list has no reset: readers only use entries below entries[t], which reset clears.
  // Kept out of the reset block below so synthesis can map it to LUT-RAM instead of flip-flops.
  logic [1:0] list_push;
  for (genvar t = 0; t < 2; t++) begin : g_push
    assign list_push[t] = w_tile && w_ten[t] && 12'(w_ofs) == TENANT_LIST_OFS &&
                          wr_data[TENANT_LIST_PUSH_LSB] && !running && entries[t] < 4'(LIST_N);
  end
  always_ff @(posedge clk)
    for (int t = 0; t < 2; t++) if (list_push[t]) list[t][entries[t][2:0]] <= fields[t];
  assign ovf_clr = wr_en && wr_addr == CTRL_ADDR && wr_data[CTRL_OVF_CLR_LSB];

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      mode_q     <= '0;
      overlap_q  <= 1'b0;
      fields     <= '{default: '0};
      entries    <= '{default: '0};
      enable     <= '0;
      max_slices <= '{default: '0};
    end else begin
      if (w_glob && wr_addr == MODE_ADDR && !running) begin
        mode_q    <= wr_data[MODE_MODE_LSB +: MODE_MODE_W];
        overlap_q <= wr_data[MODE_OVERLAP_LSB];
      end
      for (int t = 0; t < 2; t++) if (w_tile && w_ten[t]) begin
        unique case (12'(w_ofs))
          TENANT_LIST_OFS: begin
            if (list_push[t]) entries[t] <= entries[t] + 1'b1;
            if (wr_data[TENANT_LIST_CLEAR_LSB] && !running) entries[t] <= '0;
          end
          TENANT_SETUP_OFS: begin
            enable[t]     <= wr_data[TENANT_SETUP_ENABLE_LSB];
            max_slices[t] <= wr_data[TENANT_SETUP_MAX_SLICES_LSB +: TENANT_SETUP_MAX_SLICES_W];
          end
          TENANT_LAYER_M_OFS:   fields[t].m      <= wr_data[M_W-1:0];
          TENANT_LAYER_KT_OFS:  fields[t].kt     <= wr_data[DIM_W-1:0];
          TENANT_LAYER_NT_OFS:  fields[t].nt     <= wr_data[DIM_W-1:0];
          TENANT_LAYER_N_OFS:   fields[t].n      <= wr_data[DIM_W-1:0];
          TENANT_X_BASE_OFS:    fields[t].x_base <= wr_data[ADDR_W-1:0];
          TENANT_W_BASE_OFS:    fields[t].w_base <= wr_data[ADDR_W-1:0];
          TENANT_BIAS_BASE_OFS: fields[t].b_base <= wr_data[ADDR_W-1:0];
          TENANT_Y_BASE_OFS:    fields[t].y_base <= wr_data[ADDR_W-1:0];
          TENANT_QUANT_OFS: begin
            fields[t].scale <= wr_data[TENANT_QUANT_SCALE_LSB +: TENANT_QUANT_SCALE_W];
            fields[t].shift <= wr_data[TENANT_QUANT_SHIFT_LSB +: TENANT_QUANT_SHIFT_W];
            fields[t].relu  <= wr_data[TENANT_QUANT_RELU_LSB];
          end
          TENANT_WORK_OFS:      fields[t].work   <= wr_data;
          default: ;
        endcase
      end
    end
  end

  // ---------------------------------------------------------------- run control and cycles
  logic [1:0]        t_run, t_done;
  logic [31:0]       t_cycles [2];
  logic [31:0]       g_cycles;
  logic              g_done;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      t_run    <= '0;
      t_done   <= '0;
      t_cycles <= '{default: '0};
      g_cycles <= '0;
      g_done   <= 1'b0;
      running  <= 1'b0;
    end else if (go) begin
      t_run    <= enable;
      t_done   <= '0;
      t_cycles <= '{default: '0};
      g_cycles <= '0;
      g_done   <= 1'b0;
      running  <= enable != '0;
      if (enable == '0) g_done <= 1'b1;
    end else begin
      for (int t = 0; t < 2; t++) begin
        if (t_run[t]) t_cycles[t] <= t_cycles[t] + 1'b1;
        if (t_run[t] && t_fin[t]) begin
          t_run[t]  <= 1'b0;
          t_done[t] <= 1'b1;
        end
      end
      if (running) begin
        g_cycles <= g_cycles + 1'b1;
        if ((t_run & ~t_fin) == '0) begin
          running <= 1'b0;
          g_done  <= 1'b1;
        end
      end
    end
  end

  // ---------------------------------------------------------------- the core
  if (VARIANT == 0) begin : g_m2
    // dnn_core runs one layer per start: A's list, then B's.
    typedef enum logic [1:0] {M_IDLE, M_START, M_SETTLE, M_WAIT} m_state_t;
    m_state_t    st;
    logic        cur;                 // tenant whose list is running
    logic [3:0]  idx;
    logic        start, busy, done;
    logic [15:0] done_cnt [2];
    desc_t       d;
    logic [31:0] unused_cycles;
    assign d = list[cur][idx[2:0]];

    always_ff @(posedge clk) begin
      if (!rst_n) begin
        st       <= M_IDLE;
        cur      <= 1'b0;
        idx      <= '0;
        done_cnt <= '{default: '0};
      end else begin
        unique case (st)
          M_IDLE: if (go && enable != '0) begin
            cur <= !enable[0];
            idx <= '0;
            st  <= M_START;
          end
          M_START: st <= (idx < entries[cur]) ? M_SETTLE : M_WAIT;   // empty list: straight to done
          M_SETTLE: st <= M_WAIT;                                     // done clears one cycle after start
          M_WAIT: if (idx >= entries[cur] || (done && !busy)) begin
            if (idx < entries[cur]) done_cnt[cur] <= done_cnt[cur] + 1'b1;
            if (idx + 1'b1 < entries[cur]) begin
              idx <= idx + 1'b1;
              st  <= M_START;
            end else if (!cur && enable[1]) begin
              cur <= 1'b1;
              idx <= '0;
              st  <= M_START;
            end else begin
              st <= M_IDLE;
            end
          end
          default: st <= M_IDLE;
        endcase
      end
    end
    assign start = st == M_START && idx < entries[cur];
    always_comb begin
      t_fin = '0;
      if (st == M_WAIT && (idx >= entries[cur] || (done && !busy)) && idx + 1'b1 >= entries[cur])
        t_fin[cur] = 1'b1;
    end
    assign t_busy      = {1'b1, running || busy};
    assign layers_done = {done_cnt[1], done_cnt[0]};
    assign count_a     = '0;
    assign count_b     = '0;
    assign y_rvalid[1] = 1'b0;
    assign y_rdata[1]  = '0;

    dnn_core #(
      .ROWS(ROWS), .COLS(COLS), .MEM_DEPTH(MEM_DEPTH), .ACC_DEPTH(ACC_DEPTH), .BIAS_DEPTH(BIAS_DEPTH),
      .DIM_W(DIM_W)
    ) u_core (
      .clk, .rst_n,
      .x_wr_en(x_we[0]), .x_wr_addr(buf_addr), .x_wr_data(x_wd),
      .w_wr_en(w_we[0]), .w_wr_addr(buf_addr), .w_wr_data(w_wd),
      .bias_wr_en(b_we[0]), .bias_wr_addr(buf_addr), .bias_wr_data(b_wd),
      .y_wr_en(y_we[0]), .y_wr_addr(buf_addr), .y_wr_data(y_wd),
      .y_rd_en(y_re[0]), .y_rd_addr(buf_addr), .y_rd_valid(y_rvalid[0]), .y_rd_data(y_rdata[0]),
      .start, .cfg_m(d.m), .cfg_kt(d.kt), .cfg_nt(d.nt), .cfg_n(d.n),
      .cfg_x_base(d.x_base), .cfg_w_base(d.w_base), .cfg_b_base(d.b_base), .cfg_y_base(d.y_base),
      .cfg_scale(d.scale), .cfg_shift(d.shift), .cfg_relu(d.relu),
      .busy, .done, .cycles(unused_cycles), .ovf_clr, .ovf
    );

  end else begin : g_mt
    // mt_core: every enabled tenant's list goes into its queue, one layer per cycle, from the
    // cycle after START; active stays up until the tenant has finished every layer.
    logic [1:0]       busy, q_push, q_ready;
    logic [3:0]       pushed [2];
    logic [15:0]      ld0 [2];
    desc_t            d [2];
    logic [1:0]       mode;
    logic             overlap;
    logic [1:0][2:0]  max_sl;

    assign mode    = (VARIANT == 1) ? 2'd1 : mode_q;
    assign overlap = (VARIANT == 1) ? 1'b0 : overlap_q;

    for (genvar t = 0; t < 2; t++) begin : g_t
      assign d[t]      = list[t][pushed[t][2:0]];
      assign q_push[t] = t_run[t] && pushed[t] < entries[t] && q_ready[t];
      assign t_fin[t]  = t_run[t] && pushed[t] == entries[t] && !q_push[t] && !busy[t] &&
                         (layers_done[t] - ld0[t]) == 16'(entries[t]);
      assign t_busy[t] = busy[t] || t_run[t];
      assign max_sl[t] = max_slices[t];

      always_ff @(posedge clk) begin
        if (!rst_n) begin
          pushed[t] <= '0;
          ld0[t]    <= '0;
        end else if (go) begin
          pushed[t] <= '0;
          ld0[t]    <= layers_done[t];
        end else if (q_push[t]) begin
          pushed[t] <= pushed[t] + 1'b1;
        end
      end
    end

    mt_core #(
      .ROWS(ROWS), .COLS(COLS), .MEM_DEPTH(MEM_DEPTH), .ACC_DEPTH(ACC_DEPTH), .BIAS_DEPTH(BIAS_DEPTH),
      .DIM_W(DIM_W), .WORK_W(WORK_W)
    ) u_core (
      .clk, .rst_n,
      .x_wr_en(x_we), .x_wr_addr({2{buf_addr}}), .x_wr_data({2{x_wd}}),
      .w_wr_en(w_we), .w_wr_addr({2{buf_addr}}), .w_wr_data({2{w_wd}}),
      .bias_wr_en(b_we), .bias_wr_addr({2{buf_addr}}), .bias_wr_data({2{b_wd}}),
      .y_wr_en(y_we), .y_wr_addr({2{buf_addr}}), .y_wr_data({2{y_wd}}),
      .y_rd_en(y_re), .y_rd_addr({2{buf_addr}}), .y_rd_valid(y_rvalid), .y_rd_data(y_rdata),
      .q_push, .q_ready,
      .q_m({d[1].m, d[0].m}), .q_kt({d[1].kt, d[0].kt}), .q_nt({d[1].nt, d[0].nt}),
      .q_n({d[1].n, d[0].n}), .q_x_base({d[1].x_base, d[0].x_base}),
      .q_w_base({d[1].w_base, d[0].w_base}), .q_b_base({d[1].b_base, d[0].b_base}),
      .q_y_base({d[1].y_base, d[0].y_base}), .q_scale({d[1].scale, d[0].scale}),
      .q_shift({d[1].shift, d[0].shift}), .q_relu({d[1].relu, d[0].relu}),
      .q_work({d[1].work, d[0].work}),
      .mode, .active(t_run), .overlap_en(overlap), .max_slices(max_sl), .hold(2'b00),
      .busy, .layers_done, .count_a, .count_b, .ovf_clr, .ovf
    );
  end

  // ---------------------------------------------------------------- register reads
  logic [1:0] r_ten;
  logic [7:0] r_ofs;
  logic       r_t;
  assign r_ofs    = rd_addr[7:0];
  assign r_ten[0] = rd_addr[11:8] == 4'(T0_BASE >> 8);
  assign r_ten[1] = rd_addr[11:8] == 4'(T1_BASE >> 8);
  assign r_t      = r_ten[1];
  assign rd_ack   = rd_en;

  always_comb begin
    rd_data = '0;
    if (r_ten != 2'b00) begin
      unique case (12'(r_ofs))
        TENANT_STATUS_OFS: begin
          rd_data[TENANT_STATUS_ENTRIES_LSB +: TENANT_STATUS_ENTRIES_W] = entries[r_t];
          rd_data[TENANT_STATUS_BUSY_LSB] = t_run[r_t];
          rd_data[TENANT_STATUS_DONE_LSB] = t_done[r_t];
          rd_data[TENANT_STATUS_LAYERS_DONE_LSB +: TENANT_STATUS_LAYERS_DONE_W] = layers_done[r_t];
        end
        TENANT_CYCLES_OFS: rd_data = t_cycles[r_t];
        TENANT_SETUP_OFS: begin
          rd_data[TENANT_SETUP_ENABLE_LSB] = enable[r_t];
          rd_data[TENANT_SETUP_MAX_SLICES_LSB +: TENANT_SETUP_MAX_SLICES_W] = max_slices[r_t];
        end
        TENANT_LAYER_M_OFS:   rd_data = 32'(fields[r_t].m);
        TENANT_LAYER_KT_OFS:  rd_data = 32'(fields[r_t].kt);
        TENANT_LAYER_NT_OFS:  rd_data = 32'(fields[r_t].nt);
        TENANT_LAYER_N_OFS:   rd_data = 32'(fields[r_t].n);
        TENANT_X_BASE_OFS:    rd_data = 32'(fields[r_t].x_base);
        TENANT_W_BASE_OFS:    rd_data = 32'(fields[r_t].w_base);
        TENANT_BIAS_BASE_OFS: rd_data = 32'(fields[r_t].b_base);
        TENANT_Y_BASE_OFS:    rd_data = 32'(fields[r_t].y_base);
        TENANT_QUANT_OFS: begin
          rd_data[TENANT_QUANT_SCALE_LSB +: TENANT_QUANT_SCALE_W] = fields[r_t].scale;
          rd_data[TENANT_QUANT_SHIFT_LSB +: TENANT_QUANT_SHIFT_W] = fields[r_t].shift;
          rd_data[TENANT_QUANT_RELU_LSB] = fields[r_t].relu;
        end
        TENANT_WORK_OFS:      rd_data = fields[r_t].work;
        default: ;
      endcase
    end else begin
      unique case (rd_addr)
        INFO_ADDR: begin
          rd_data[INFO_VERSION_LSB +: INFO_VERSION_W] = 8'(REGMAP_VERSION);
          rd_data[INFO_ROWS_LSB +: INFO_ROWS_W]       = 8'(ROWS);
          rd_data[INFO_COLS_LSB +: INFO_COLS_W]       = 8'(COLS);
          rd_data[INFO_VARIANT_LSB +: INFO_VARIANT_W] = 2'(VARIANT);
        end
        MODE_ADDR: begin
          rd_data[MODE_MODE_LSB +: MODE_MODE_W] = (VARIANT == 2) ? mode_q : 2'(VARIANT);
          rd_data[MODE_OVERLAP_LSB]             = (VARIANT == 2) && overlap_q;
        end
        STATUS_ADDR: begin
          rd_data[STATUS_BUSY_LSB] = running;
          rd_data[STATUS_DONE_LSB] = g_done;
          rd_data[STATUS_OVF_LSB]  = ovf;
          rd_data[STATUS_COUNT_A_LSB +: STATUS_COUNT_A_W] = count_a;
          rd_data[STATUS_COUNT_B_LSB +: STATUS_COUNT_B_W] = count_b;
        end
        CYCLES_ADDR:   rd_data = g_cycles;
        BUF_ADDR_ADDR: rd_data = 32'(buf_addr);
        default:
          for (int b = 0; b < 12; b++)
            if (rd_addr == BUF_DATA0_ADDR + 12'(4*b)) rd_data = buf_data[b];
      endcase
    end
  end

endmodule : mt_top
