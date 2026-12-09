// part_ctrl.sv - decides which tenant owns which slices of the array (M4, docs/m4-design.md 4).
//
// The array has 4 slices of 3 columns. Tenant A (0) always owns slices 0 .. count_a-1, tenant B (1)
// always owns slices 4-count_b .. 3, so the free slices stay together in the middle and only the
// first slice of B needs the B feed. count_a + count_b <= 4.
//
// Handshake, once per N tile of each tenant (tenant_ctrl):
//   req[t] = 1 with cap[t] (slices it can use: ceil(outputs left / 3), at most 4)
//   part_ctrl answers with a one-cycle grant_valid[t]:
//     - tenant holds slices, and the best count for it now equals what it holds: grant_keep = 1.
//       It keeps going, and the next tile's weights may load while the current tile drains.
//     - tenant holds slices, and the best count differs: grant_keep = 0, grant_count = 0.
//       The tenant finishes everything in flight, pulses rel[t] (gives back all slices), and asks again.
//     - tenant holds none: it gets min(target, slices not held by the other tenant), at least 1.
//       If that is 0 it waits (no answer yet). It starts with what is free and grows at a later tile.
//
// Target counts with both tenants active (with one active tenant, it may use all 4):
//   mode 0 sequential   the tenant that became active first gets 4, the other 0
//   mode 1 paper-style  2 and 2, and only one tenant may stream X at a time (feed_ok)
//   mode 2 equal        2 and 2, each with its own feed
//   mode 3 dynamic      work_a > 2*work_b: 3 and 1;  work_b > 2*work_a: 1 and 3;  else 2 and 2
// Then a tenant never gets more than cap; in modes 1-3 the slices it cannot use go to the other.
//
// Rules: synthesizable only, no initial blocks or delays, synchronous active-low reset.

module part_ctrl
#(
  parameter int WORK_W = 32
) (
  input  logic clk,
  input  logic rst_n,

  input  logic [1:0]             mode,
  input  logic [1:0]             active,       // firmware: tenant has a network to run
  input  logic [1:0][WORK_W-1:0] work,         // work left in each tenant's network
  input  logic [1:0][2:0]        cap,          // 1..4

  input  logic [1:0]             req,
  input  logic [1:0]             rel,          // give back all slices (tenant has drained)
  output logic [1:0]             grant_valid,  // one cycle
  output logic [1:0]             grant_keep,
  output logic [1:0][2:0]        grant_count,

  output logic [2:0]             count_a,      // A owns slices 0 .. count_a-1
  output logic [2:0]             count_b,      // B owns slices 4-count_b .. 3

  // mode 1 only: one X stream at a time
  input  logic [1:0]             feed_req,     // tenant wants to start streaming a pass
  input  logic [1:0]             feeding,      // tenant is streaming a pass
  output logic [1:0]             feed_ok
);

  // ---------------------------------------------------------------- targets
  logic [1:0] act;
  logic       first;                           // tenant that became active first (mode 0)
  logic [2:0] base_a, base_b, ta, tb, tav, tbv, cap_a, cap_b;

  // A tenant that asks for or holds slices counts as active even if firmware forgot the bit.
  assign act[0] = active[0] || req[0] || count_a != '0;
  assign act[1] = active[1] || req[1] || count_b != '0;

  function automatic logic [2:0] min3(input logic [2:0] x, input logic [2:0] y);
    return (x < y) ? x : y;
  endfunction

  assign cap_a = (cap[0] > 3'd4) ? 3'd4 : cap[0];
  assign cap_b = (cap[1] > 3'd4) ? 3'd4 : cap[1];

  always_comb begin
    if (act[0] && act[1]) begin
      unique case (mode)
        2'd0: begin base_a = first ? 3'd0 : 3'd4; base_b = first ? 3'd4 : 3'd0; end
        2'd3: begin
          if ({1'b0, work[0]} > {work[1], 1'b0})      begin base_a = 3'd3; base_b = 3'd1; end
          else if ({1'b0, work[1]} > {work[0], 1'b0}) begin base_a = 3'd1; base_b = 3'd3; end
          else                                        begin base_a = 3'd2; base_b = 3'd2; end
        end
        default: begin base_a = 3'd2; base_b = 3'd2; end
      endcase
    end else begin
      base_a = act[0] ? 3'd4 : 3'd0;
      base_b = act[1] ? 3'd4 : 3'd0;
    end
    ta = min3(base_a, cap_a);
    tb = min3(base_b, cap_b);
    // spare slices go to the other tenant (not in sequential mode)
    tav = ta;
    tbv = tb;
    if (mode != 2'd0 && act[0] && act[1]) begin
      if (tb < base_b) tav = min3(cap_a, 3'd4 - tb);
      if (ta < base_a) tbv = min3(cap_b, 3'd4 - ta);
    end
  end

  // ---------------------------------------------------------------- grants
  logic [2:0] n_a, n_b, avail_a, avail_b, new_a;
  logic       give_a;

  assign avail_a = 3'd4 - count_b;                  // A's own slices plus the free ones
  assign n_a     = min3(tav, avail_a);
  assign give_a  = req[0] && !grant_valid[0] && count_a == '0 && n_a != '0;
  assign new_a   = give_a ? n_a : count_a;
  assign avail_b = 3'd4 - new_a;
  assign n_b     = min3(tbv, avail_b);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      count_a     <= '0;
      count_b     <= '0;
      grant_valid <= '0;
      grant_keep  <= '0;
      grant_count <= '0;
    end else begin
      grant_valid <= '0;
      grant_keep  <= '0;
      grant_count <= '0;

      // tenant A
      if (rel[0]) begin
        count_a <= '0;
      end else if (req[0] && !grant_valid[0]) begin
        if (count_a != '0) begin
          grant_valid[0] <= 1'b1;
          grant_keep[0]  <= (n_a == count_a);
          grant_count[0] <= (n_a == count_a) ? count_a : 3'd0;
        end else if (give_a) begin
          grant_valid[0] <= 1'b1;
          grant_count[0] <= n_a;
          count_a        <= n_a;
        end
      end

      // tenant B (sees A's grant from this same cycle through avail_b)
      if (rel[1]) begin
        count_b <= '0;
      end else if (req[1] && !grant_valid[1]) begin
        if (count_b != '0) begin
          grant_valid[1] <= 1'b1;
          grant_keep[1]  <= (n_b == count_b);
          grant_count[1] <= (n_b == count_b) ? count_b : 3'd0;
        end else if (n_b != '0) begin
          grant_valid[1] <= 1'b1;
          grant_count[1] <= n_b;
          count_b        <= n_b;
        end
      end
    end
  end

  // ---------------------------------------------------------------- arrival order (mode 0)
  // While both are idle it returns to A, so two tenants that start on the same clock always
  // run A first, whatever the previous run did (the board's CYCLES must repeat exactly).
  always_ff @(posedge clk) begin
    if (!rst_n)                  first <= 1'b0;
    else if (act[0] && !act[1])  first <= 1'b0;
    else if (act[1] && !act[0])  first <= 1'b1;
    else if (!act[0] && !act[1]) first <= 1'b0;
  end

  // ---------------------------------------------------------------- one X stream (mode 1)
  logic prio;                                       // who wins a tie
  always_comb begin
    feed_ok = 2'b11;
    if (mode == 2'd1) begin
      feed_ok[0] = !feeding[1] && !(feed_req[1] && prio);
      feed_ok[1] = !feeding[0] && !(feed_req[0] && !prio);
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) prio <= 1'b0;
    else if (feed_req[0] && feed_ok[0]) prio <= 1'b1;
    else if (feed_req[1] && feed_ok[1]) prio <= 1'b0;
    else if (!act[0] && !act[1])        prio <= 1'b0;   // fresh start every run, as for `first`
  end

endmodule : part_ctrl
