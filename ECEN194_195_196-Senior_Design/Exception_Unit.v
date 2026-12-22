`timescale 1ns / 1ps
// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2025-2026 Dylan Thornburg and Bryce Kelly
//
// This file is part of the Open-Source ARM Cortex-M0 project.
// Licensed under the GNU General Public License v3.0 or later.
// See the LICENSE file at the root of this repository.
//////////////////////////////////////////////////////////////////////////////////
// Module Name: Exception_Unit
// Description: Exception entry and return sequencing, including stacking,
// unstacking and EXC_RETURN handling.
//////////////////////////////////////////////////////////////////////////////////

module Exception_Unit (
    input clk,
    input rst_n,

    input int_pend_i,
    input late_pending_i,  // eligible NVIC choice after stacking has begun
    input [5:0] int_pend_num_i,
    output reg         exc_taken_o,
    output reg  [5:0]  exc_taken_num_o,
    output reg         exc_return_o,
    output reg  [5:0]  exc_return_num_o,

    input branch_exc_in,
    input bx_hold_i,       // a pend first seen while an exception-return BX is in EX
    input ldm_exc_in,
    input [5:0] IPSR_i,
    input  [31:0] return_PC_i,
    input         late_berr_i,      // data-side bus error from an access still in its data phase
    input  [31:0] late_berr_pc_i,   // address of the instruction that made that access
    input  [31:0] APSR_i,
    input  [31:0] R0_i, R1_i, R2_i,
    input  [31:0] R3_i, R12_i, LR_i,
    input  [31:0] SP_i,
    input         spsel_i,          // CONTROL.SPSEL
    input  [31:0] psp_i,            // Process SP (for FD return unstacking)
    input  [31:0] exc_return_val_i, // EXC_RETURN token that triggered a return
    input         t_i,              // EPSR.T, stacked in xPSR<24>
    input         int_pend_ret_i,   // a pending exception preempts the context being returned to
    input         pend_fresh_i,     // core: a preempting pend first seen this cycle
    input         sleeponexit_i,    // SCR.SLEEPONEXIT
    input         wfi_wake_i,       // WFI wakeup condition (preempting pending, PRIMASK ignored)

    output reg exc_active_o,
    output reg exc_flush_o,
    output reg exc_PC_valid_o,
    output reg [31:0] exc_PC_target_o,

    output reg rf_we_o,
    output reg [3:0]  rf_addr_o,
    output reg [31:0] rf_wdata_o,
    output reg        exc_sp_psp_o,   // exception SP write target: 1=PSP, 0=MSP

    output reg ipsr_we_o,
    output reg [5:0] ipsr_wdata_o,
    output reg spsel_we_o,          // CONTROL.SPSEL update (entry: 0, return: EXC_RETURN<2>)
    output reg spsel_d_o,
    output reg t_we_o,              // EPSR.T update (vector<0> on entry/reset, xPSR<24> on return)
    output reg t_d_o,
    output reg event_o,             // SetEventRegister() on exception entry and return
    output     sleeping_o,          // suspended by sleep-on-exit
    output     taking_o,            // exception entry accepted this cycle
    output     quiet_o,             // return/tail-chain under way: the LSU must stay idle
    output     busy_o,              // in a sequence (not S_IDLE): the LSU may not start bus transfers
    output reg apsr_we_o,
    output reg [3:0] apsr_wdata_o,

    output reg exc_read_req_o,
    output reg exc_write_req_o,
    output reg [1:0] exc_size_o,
    output reg [31:0] exc_addr_o,
    output reg [31:0] exc_wdata_o,
    input [31:0] exc_rdata_i,
    input exc_ready_i,
    input exc_grant_i,             // this cycle's EU address is accepted as an AHB address phase
    input exc_error_i,             // the EU data phase completing now ended in an AHB ERROR

    // Faults and Lockup (DDI0419E B1.5.11, B1.5.12, B1.5.15, Table B1-7)
    input  lock_req_i,             // core: precise fault or SVC in EX at priority -1/-2
    output lockup_o,               // LOCKUP: suspended in Lockup state
    output neg_pri_o,              // HardFault or NMI active: execution priority is -1 or -2
    output derived_hf_o            // pend HardFault (derived exception on entry or return)
);


    parameter [3:0] R_R0 = 4'd0, R_R1 = 4'd1, R_R2 = 4'd2, R_R3 = 4'd3, R_R12 = 4'd12,
                    R_SP = 4'd13, R_LR = 4'd14;

    parameter [31:0] EXC_RETURN_HANDLER_MSP = 32'hFFFF_FFF1;
    parameter [31:0] EXC_RETURN_THREAD_MSP  = 32'hFFFF_FFF9;
    parameter [31:0] EXC_RETURN_THREAD_PSP  = 32'hFFFF_FFFD;

    parameter [4:0] //States for Pushing registers on excp
        S_RESET_FETCH_SP   = 5'd0,
        S_RESET_FETCH_PC   = 5'd1,
        S_RESET_COMMIT     = 5'd2,
        S_IDLE             = 5'd3,
        S_ENT_PUSH_xPSR    = 5'd4,
        S_ENT_PUSH_PC      = 5'd5,
        S_ENT_PUSH_LR      = 5'd6,
        S_ENT_PUSH_R12     = 5'd7,
        S_ENT_PUSH_R3      = 5'd8,
        S_ENT_PUSH_R2      = 5'd9,
        S_ENT_PUSH_R1      = 5'd10,
        S_ENT_PUSH_R0      = 5'd11,
        S_ENT_VECFETCH     = 5'd12,
        S_ENT_COMMIT       = 5'd13,
        S_RET_POP_R0       = 5'd14,
        S_RET_POP_R1       = 5'd15,
        S_RET_POP_R2       = 5'd16,
        S_RET_POP_R3       = 5'd17,
        S_RET_POP_R12      = 5'd18,
        S_RET_POP_LR       = 5'd19,
        S_RET_POP_PC       = 5'd20,
        S_RET_POP_xPSR     = 5'd21,
        S_RET_COMMIT       = 5'd22,
        S_SLEEP            = 5'd23,   // sleep-on-exit: frame kept, waiting for a wakeup
        S_RET_WAIT         = 5'd24,   // return instruction completes its own cycle count
        S_RET_DRAIN        = 5'd25,   // last unstack read in its data phase
        S_TC_SLOT          = 5'd26,   // tail-chain: stacking slots walked without bus writes
        S_LOCKUP           = 5'd27,   // Lockup state (B1.5.15): no execution, no fetch
        S_RET_GAP          = 5'd28;   // bus idle between the PC and xPSR unstack reads

    // Exception return and tail-chain timing, matched to the STM32F051. From the last
    // SysTick read before the return instruction to the first at the return address: BX LR
    // 19 cycles, POP {r4,pc} 21, and a tail-chain from BX LR to the next handler 17.
    //   * Unstacking is pipelined like stacking: one address phase per cycle, data one
    //     cycle later.
    //   * Unstacking starts RET_WAIT cycles after the EXC_RETURN reaches this unit. The PC
    //     is read first, followed by one idle cycle (S_RET_GAP).
    //   * A tail-chain still walks the eight stacking slots, without bus writes, before the
    //     vector fetch.
    localparam [3:0] RET_WAIT_BX  = 4'd2;
    localparam [3:0] RET_WAIT_POP = 4'd1;
    localparam [3:0] TC_SLOTS     = 4'd8;
    localparam [3:0] SLEEP_WAKE_SLOTS = 4'd4;

    reg [4:0]  state, next_state;

    reg [5:0]  vec_num_r;
    reg [31:0] sp_r;
    reg [31:0] vec_addr_r;
    reg [31:0] vector_r;
    reg [31:0] return_PC_r;
    reg [31:0] popped_PC_r;
    reg [5:0]  ret_ipsr_r;
    reg [5:0]  ret_ipsr_stk_r;   // pre-exception IPSR recovered from the stacked xPSR
    reg        align_r;          // entry: 8-byte alignment pad inserted
    reg        align_ret_r;      // return: stacked alignment bit
    reg [31:0] excret_r;         // computed EXC_RETURN token
    reg        sppsp_r;          // SP write target for this entry/return
    reg        vec_t_r;          // bit 0 of the fetched vector (EPSR.T for the handler)
    reg        ret_t_r;          // stacked xPSR<24>
    reg        ret_spsel_r;      // EXC_RETURN<2>
    reg        tc_r;             // entry is a tail-chain: the frame is already on the stack
    reg [31:0] ret_tok_r;        // EXC_RETURN token of the return being processed
    reg [3:0]  wait_cnt_r;       // cycles left in S_RET_WAIT / S_TC_SLOT
    reg        rtag_v_r;         // an unstack read is in its data phase
    reg [2:0]  rtag_r;           // which frame word it is: 0 R0,1 R1,2 R2,3 R3,4 R12,5 LR,6 PC,7 xPSR

    // ---- Faults on the exception unit's own accesses, and Lockup ----
    // Execution priority -1/-2 is tracked here from the entries and returns this unit
    // performs (the same events that set and clear the NVIC active bits); it decides
    // whether a fault escalates to HardFault or locks up.
    reg        hf_act_r;         // HardFault active (priority -1)
    reg        nmi_act_r;        // NMI active (priority -2)
    reg        stk_err_r;        // entry: a stacking write was answered with ERROR (STKERR)
    reg        unstk_err_r;      // return: an unstacking read was answered with ERROR (UNSTKERR)
    reg        rst_err_r;        // reset: the SP or PC vector read was answered with ERROR
    reg        lock_m2_r;        // Lockup at priority -2 (otherwise -1)
    reg        lock_after_r;     // commit a HardFault entry, then Lockup (xPSR UNSTKERR on MSP)

    assign sleeping_o = (state == S_SLEEP);
    assign busy_o     = (state != S_IDLE);
    assign lockup_o   = (state == S_LOCKUP);
    assign neg_pri_o  = hf_act_r | nmi_act_r;
    // Once an EXC_RETURN has been handed to this unit, the POP {..,PC} that produced it
    // is still in EX (the pipeline is frozen until commit). Keep the load/store unit
    // flushed while this unit does not own the bus, otherwise the LSU re-issues the
    // POP and its base writeback overwrites the SP restored by the return.
    assign quiet_o    = (state == S_RET_WAIT) || (state == S_RET_DRAIN) || (state == S_TC_SLOT) || (state == S_RET_GAP) ||
                        (state == S_SLEEP) || ((state >= S_RET_POP_R0) && (state <= S_RET_POP_xPSR)) ||
                        ((state == S_ENT_VECFETCH) && tc_r);
    // A fault at priority -1 or -2 causes Lockup and must not be lost to an NMI arriving in
    // the same cycle. The NMI stays pending and can leave Lockup at -1.
    wire idle_irq = int_pend_i && !lock_req_i;
    // An exception already pending when an exception-return BX or POP {..,PC} reaches this
    // unit preempts it, instead of tail-chaining from it. ReturnAddress = the return
    // instruction.
    wire bx_pre     = (branch_exc_in || ldm_exc_in) && idle_irq;
    assign taking_o   = (state == S_IDLE) && (!ret_req || bx_pre) && idle_irq;

    // Tail-chain test at the start of an exception return (DDI0419E B1.5.11): the
    // returning exception is deactivated first (exc_return_o fires in S_IDLE), and if a
    // pending exception would preempt the context being returned to, its vector is
    // fetched straight away and the frame on the stack is reused.
    wire ret_req    = (branch_exc_in || ldm_exc_in) && !lock_req_i && !bx_hold_i;
    wire ret_thread = exc_return_val_i[3];

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) state <= S_RESET_FETCH_SP;
        else        state <= next_state;
    end

    // Single reads (reset SP, reset PC, vector) issue exactly one address phase and consume
    // exactly the data phase that belongs to it, with any number of wait states. rd_iss_r
    // marks that this state's read has been accepted on the bus; the request is then
    // dropped, and the next completion is its data.
    reg rd_iss_r;
    wire rd_state = (state == S_RESET_FETCH_SP) || (state == S_RESET_FETCH_PC) ||
                    (state == S_ENT_VECFETCH);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)                   rd_iss_r <= 1'b0;
        else if (next_state != state || vf_redo || la_go) rd_iss_r <= 1'b0;
        else if (rd_state && exc_grant_i && exc_read_req_o) rd_iss_r <= 1'b1;
    end
    wire rd_settled = rd_iss_r;

    // ---- Derived exceptions and Lockup decisions --------------------------------
    // Entry. A stacking write's data phase completes in a later PUSH state or, for the
    // last word (R0), in S_ENT_VECFETCH before the vector read has been issued.
    wire push_dp  = ((state >= S_ENT_PUSH_PC) && (state <= S_ENT_PUSH_R0)) ||
                    ((state == S_ENT_VECFETCH) && !rd_iss_r && !tc_r);
    wire push_err = exc_ready_i && exc_error_i && push_dp;
    wire vf_done  = (state == S_ENT_VECFETCH) && exc_ready_i && rd_settled;
    wire vf_err   = vf_done && exc_error_i;
    wire vec_nmi  = (vec_num_r == 6'd2);
    wire vec_hf   = (vec_num_r == 6'd3);
    //  * vector read error entering NMI: Lockup at -2; entering HardFault: Lockup at -1
    //    (Table B1-7);
    //  * stacking error entering NMI from HardFault (preempted priority -1): Lockup at
    //    NMI priority (Cortex-M0 TRM 3.6.1, the IMPLEMENTATION DEFINED choice);
    wire vf_lock  = vf_done && ((vf_err && (vec_nmi || vec_hf)) ||
                                (stk_err_r && vec_nmi && hf_act_r));
    wire vf_lm2   = vf_err ? vec_nmi : 1'b1;
    //  * otherwise a vector read error, or a stacking error on any exception other than
    //    NMI or HardFault, pends HardFault (B1.5.11), which is taken at once as a late
    //    arrival: the frame already on the stack is kept and the HardFault vector is
    //    read instead (NMI if one is pending by now; HardFault then stays pending).
    //    A stacking error entering NMI pends HardFault for after the NMI (a derived
    //    exception on NMI entry cannot preempt); entering HardFault it is absorbed by
    //    that entry. Neither locks up (Yiu, Cortex-M0 Definitive Guide 11.7.1).
    wire vf_redo  = vf_done && !vf_lock && (vf_err || (stk_err_r && !vec_nmi && !vec_hf));
    wire nmi_next = late_pending_i && (int_pend_num_i == 6'd2);
    // Late arrival: the vector is chosen when the R1 push is accepted. A higher-priority
    // exception that becomes eligible after that is still taken, but only once the vector
    // already being read has completed. The unit then spends an idle cycle and reads the
    // new vector (+3 cycles).
    reg  la_redo_r, la_gap_r;
    // Not after a derived-exception re-read (vf_redo): the derived HardFault is entered
    // first, and a later NMI preempts it.
    reg  vf_redone_r;
    wire la_now   = late_pending_i && (int_pend_num_i != vec_num_r) && !tc_r && !vf_redone_r;
    wire la_go    = vf_done && !vf_lock && !vf_redo && !la_gap_r && (la_redo_r || la_now);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            la_redo_r <= 1'b0;
            la_gap_r  <= 1'b0;
            vf_redone_r <= 1'b0;
        end else begin
            la_gap_r <= la_go;
            if (vf_redo) vf_redone_r <= 1'b1;
            else if ((state == S_IDLE) || (state == S_ENT_COMMIT) || (state == S_LOCKUP)) vf_redone_r <= 1'b0;
            if (la_go || vf_redo || (state == S_IDLE) || (state == S_ENT_COMMIT) || (state == S_LOCKUP))
                la_redo_r <= 1'b0;
            else if (((state == S_ENT_PUSH_R0) && exc_grant_i && (int_pend_num_i != 6'd3)) ||
                     (state == S_ENT_VECFETCH))
                la_redo_r <= la_redo_r | la_now;
        end
    end
    wire [5:0] redo_num = nmi_next ? 6'd2 : 6'd3;

    // Return. Errors are evaluated when the last issued read completes, including when an
    // ERROR has cut the sequence short.
    wire rd_done  = (state == S_RET_DRAIN) && exc_ready_i && rtag_v_r;
    // The xPSR word (read second) was answered with ERROR.
    reg  xpsr_err_r;
    wire xpsr_err = xpsr_err_r || (exc_ready_i && exc_error_i && rtag_v_r && rtag_r == 3'd7);
    wire pop_state = (state >= S_RET_POP_R0) && (state <= S_RET_POP_xPSR);
    // After an ERROR on any unstacking read except the PC, exactly two more reads are
    // issued. post_err_r counts the reads granted since that ERROR, including the cycle it
    // completed in. An ERROR on the PC read alone does not start the count.
    reg  [1:0] post_err_r;
    reg        cerr_r;
    wire err_now  = exc_ready_i && exc_error_i && rtag_v_r;
    wire cerr_now = err_now && (rtag_r != 3'd6);
    wire cerr     = cerr_r || cerr_now;
    wire [1:0] post_err = cerr ? post_err_r : 2'd0;
    wire pop_cut  = cerr && (post_err == 2'd1);
    // Early tail-chaining stops further reads, but the last accepted read still completes.
    // An ERROR on it is an unstacking fault, even if the tail-chain slots have already
    // elapsed.
    wire chain_err = (state == S_TC_SLOT) && err_now;
    wire ret_err  = (rd_done && (unstk_err_r || exc_error_i)) || chain_err;
    //  * UNSTKERR returning from NMI to HardFault (target priority -1): Lockup at -1
    //    (Cortex-M0 TRM 3.6.1);
    //   * an error on the xPSR word unstacked from the MSP: Lockup at -1 with HardFault
    //     active (IPSR = 3). An NMI can be taken from it and returns to Lockup. Modelled as
    //     a HardFault entry that commits without branching, then Lockup;
    //  * any other UNSTKERR: HardFault, tail-chained from the abandoned return with
    //    the frame left on the stack (B1.5.12).
    wire ret_lm1  = ret_err && (ret_ipsr_r == 6'd2) && hf_act_r;
    wire ret_lm2  = ret_err && !ret_lm1 && xpsr_err && !ret_spsel_r;
    wire ret_hf   = ret_err && !ret_lm1 && !ret_lm2;
    // An exception that becomes pending once the unstacking reads have started, and that
    // preempts the context being returned to, is tail-chained. The frame stays on the
    // stack.
    //   * Up to the R1 read (PC, gap, xPSR, R0, R1), the remaining reads are abandoned. The
    //     new handler starts on the RET_WAIT schedule, but no sooner than two tail-chain
    //     slots after the request (early_tc).
    //   * From the R2 read on, the reads complete. Two tail-chain slots and the vector
    //     fetch then replace the commit of the return (late_tc).
    reg  [2:0] pop_age_r;        // cycles since the PC read was first requested
    wire early_st = (state == S_RET_POP_PC) || (state == S_RET_GAP) || (state == S_RET_POP_xPSR) ||
                    (state == S_RET_POP_R0) || (state == S_RET_POP_R1);
    wire early_tc = early_st && int_pend_ret_i && !unstk_err_r && !cerr_now && !err_now;
    wire late_tc  = rd_done && !(unstk_err_r || exc_error_i) && int_pend_ret_i;
    wire [3:0] early_slots = (pop_age_r >= 3'd2) ? 4'd2 : (4'd4 - {1'b0, pop_age_r});
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)                                   pop_age_r <= 3'd0;
        else if (!early_st)                           pop_age_r <= 3'd0;
        else if (pop_age_r != 3'd7)                   pop_age_r <= pop_age_r + 3'd1;
    end

    // Lockup exit by NMI, only when locked up at -1 (B1.5.15). The NMI return link is
    // the Lockup address.
    wire lock_nmi = (state == S_LOCKUP) && !lock_m2_r && !nmi_act_r && nmi_next;
    // An older LSU transfer may finish after NMI entry has started.
    // AHB cannot grant the first push until that data phase completes.
    // Cancel the first push on ERROR and let the pending NMI restart
    // from Lockup, with 0xFFFFFFFE as its link (DDI0419E B1.5.14-15).
    wire late_lock = (state == S_ENT_PUSH_xPSR) && hf_act_r && late_berr_i;
    wire lock_go = ((state == S_IDLE) && lock_req_i) || late_lock;
    assign derived_hf_o = push_err || (vf_err && !vf_lock) || ret_hf;

    always @(*) begin
        next_state = state;
        case (state)
            S_RESET_FETCH_SP: if (exc_ready_i && rd_settled) next_state = S_RESET_FETCH_PC;
            S_RESET_FETCH_PC: if (exc_ready_i && rd_settled) next_state = S_RESET_COMMIT;
            S_RESET_COMMIT:                 next_state = rst_err_r ? S_LOCKUP : S_IDLE;

            S_IDLE: begin
                if (bx_pre)
                    next_state = S_ENT_PUSH_xPSR;
                else if (ret_req) begin
                    if (int_pend_ret_i)                    next_state = S_TC_SLOT;        // tail-chain
                    else if (ret_thread && sleeponexit_i)  next_state = S_SLEEP;
                    else                                   next_state = S_RET_WAIT;
                end
                else if (idle_irq)
                    next_state = S_ENT_PUSH_xPSR;
                else if (lock_req_i)
                    next_state = S_LOCKUP;
            end

            S_LOCKUP: if (lock_nmi) next_state = S_ENT_PUSH_xPSR;

            // Sleep-on-exit: wakeup events are those of WFI. A wakeup that can be taken
            // tail-chains; one masked by PRIMASK completes the return to Thread mode.
            // An instruction boundary is already established. Use live NVIC
            // eligibility here and when sampling the vector. The delayed
            // pipeline take arrives one cycle after the WFI wake signal.
            S_SLEEP: begin
                // Waking into the tail-chained handler takes 4 cycles more than an
                // immediate vector read.
                if (late_pending_i)  next_state = S_TC_SLOT;
                else if (wfi_wake_i) next_state = S_RET_POP_PC;
            end

            S_ENT_PUSH_xPSR: if (late_lock) next_state = S_LOCKUP;
                             else if (exc_grant_i) next_state = S_ENT_PUSH_PC;
            S_ENT_PUSH_PC:   if (exc_grant_i) next_state = S_ENT_PUSH_LR;
            S_ENT_PUSH_LR:   if (exc_grant_i) next_state = S_ENT_PUSH_R12;
            S_ENT_PUSH_R12:  if (exc_grant_i) next_state = S_ENT_PUSH_R3;
            S_ENT_PUSH_R3:   if (exc_grant_i) next_state = S_ENT_PUSH_R2;
            S_ENT_PUSH_R2:   if (exc_grant_i) next_state = S_ENT_PUSH_R1;
            S_ENT_PUSH_R1:   if (exc_grant_i) next_state = S_ENT_PUSH_R0;
            S_ENT_PUSH_R0:   if (exc_grant_i) next_state = S_ENT_VECFETCH;
            S_ENT_VECFETCH:  if (vf_lock)                   next_state = S_LOCKUP;
                             else if (vf_done && !vf_redo && !la_go) next_state = S_ENT_COMMIT;
            S_ENT_COMMIT:                  next_state = lock_after_r ? S_LOCKUP : S_IDLE;

            // Unstack: each state advances when its address phase is accepted, and the word
            // arrives in the following cycle (tracked by rtag). The order is PC, xPSR, R0,
            // R1, R2, R3, R12, LR. After an ERROR on any read but the PC, the unit stops
            // issuing once two more reads have been granted (pop_cut).
            // An exception that becomes pending after the return has started, but before
            // the first unstacking read, tail-chains.
            S_RET_WAIT:      if (int_pend_ret_i)       next_state = S_TC_SLOT;
                             else if (wait_cnt_r <= 4'd1) next_state = S_RET_POP_PC;
            S_RET_POP_PC:    if (early_tc)    next_state = S_TC_SLOT;
                             else if (exc_grant_i) next_state = pop_cut ? S_RET_DRAIN : S_RET_GAP;
            S_RET_GAP:       if (early_tc)    next_state = S_TC_SLOT;
                             else             next_state = S_RET_POP_xPSR;
            S_RET_POP_xPSR:  if (early_tc)    next_state = S_TC_SLOT;
                             else if (exc_grant_i) next_state = pop_cut ? S_RET_DRAIN : S_RET_POP_R0;
            S_RET_POP_R0:    if (early_tc)    next_state = S_TC_SLOT;
                             else if (exc_grant_i) next_state = pop_cut ? S_RET_DRAIN : S_RET_POP_R1;
            S_RET_POP_R1:    if (early_tc)    next_state = S_TC_SLOT;
                             else if (exc_grant_i) next_state = pop_cut ? S_RET_DRAIN : S_RET_POP_R2;
            S_RET_POP_R2:    if (exc_grant_i) next_state = pop_cut ? S_RET_DRAIN : S_RET_POP_R3;
            S_RET_POP_R3:    if (exc_grant_i) next_state = pop_cut ? S_RET_DRAIN : S_RET_POP_R12;
            S_RET_POP_R12:   if (exc_grant_i) next_state = pop_cut ? S_RET_DRAIN : S_RET_POP_LR;
            S_RET_POP_LR:    if (exc_grant_i) next_state = S_RET_DRAIN;
            S_TC_SLOT,
            S_RET_DRAIN:     if (ret_lm1)             next_state = S_LOCKUP;
                             else if (ret_lm2)        next_state = S_ENT_COMMIT;
                             else if (ret_hf)         next_state = S_ENT_VECFETCH;
                             else if (state == S_TC_SLOT) begin
                                 if (wait_cnt_r <= 4'd1 && (!rtag_v_r || exc_ready_i))
                                     next_state = S_ENT_VECFETCH;
                             end
                             else if (late_tc)        next_state = S_TC_SLOT;
                             else if (rd_done)        next_state = S_RET_COMMIT;
            S_RET_COMMIT:                  next_state = S_IDLE;

            default: next_state = S_IDLE;
        endcase
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            vec_num_r   <= 6'd0;
            sp_r        <= 32'd0;
            vec_addr_r  <= 32'd0;
            vector_r    <= 32'd0;
            return_PC_r <= 32'd0;
            ret_ipsr_r  <= 6'd0;
            align_r     <= 1'b0;
            excret_r    <= EXC_RETURN_THREAD_MSP;
            sppsp_r     <= 1'b0;
            vec_t_r     <= 1'b1;
            ret_spsel_r <= 1'b0;
            tc_r        <= 1'b0;
            ret_tok_r   <= EXC_RETURN_THREAD_MSP;
        end else begin
            case (state)
                S_IDLE: begin
                    if (ret_req && !bx_pre) begin
                        // Return: EXC_RETURN[3:0] picks the SP to unstack from.
                        // FD -> PSP; F1/F9 -> MSP (= active SP, since we are in Handler).
                        sp_r        <= (exc_return_val_i[3:0] == 4'hD) ? psp_i : SP_i;
                        sppsp_r     <= (exc_return_val_i[3:0] == 4'hD);
                        ret_spsel_r <= (exc_return_val_i[3:0] == 4'hD);
                        ret_tok_r   <= exc_return_val_i;
                        ret_ipsr_r  <= IPSR_i;
                        // Tail-chain: keep the frame, hand the same EXC_RETURN to the
                        // new handler, fetch the new vector.
                        tc_r        <= int_pend_ret_i;
                        excret_r    <= exc_return_val_i;
                        // A POP {..,PC} reaches this unit one cycle later than a BX does,
                        // so its unstack wait and tail-chain slots are one shorter. An
                        // exception first seen pending in this cycle chains one slot sooner
                        // again.
                        wait_cnt_r  <= int_pend_ret_i ? (branch_exc_in ? TC_SLOTS : pend_fresh_i ? TC_SLOTS - 4'd2 : TC_SLOTS - 4'd1) :
                                       branch_exc_in  ? RET_WAIT_BX : RET_WAIT_POP;
                        vec_num_r   <= int_pend_num_i;
                        vec_addr_r  <= {24'd0, int_pend_num_i, 2'b00};
                    end else if (idle_irq) begin
                        vec_num_r   <= int_pend_num_i;
                        tc_r        <= 1'b0;
                        // 8-byte frame alignment: xPSR slot sits at top of the aligned frame.
                        sp_r        <= (((SP_i - 32'h20) & ~32'h4) + 32'h1C);
                        align_r     <= SP_i[2];
                        return_PC_r <= return_PC_i;
                        vec_addr_r  <= {24'd0, int_pend_num_i, 2'b00};
                        // EXC_RETURN reflects the interrupted context.
                        excret_r    <= (IPSR_i != 6'd0) ? EXC_RETURN_HANDLER_MSP :
                                       (spsel_i)        ? EXC_RETURN_THREAD_PSP  :
                                                          EXC_RETURN_THREAD_MSP;
                        sppsp_r     <= (IPSR_i == 6'd0) & spsel_i;
                    end
                end

                // NMI out of Lockup at -1: a normal NMI entry whose ReturnAddress is the
                // Lockup address (B1.5.15).
                S_LOCKUP:
                    if (lock_nmi) begin
                        vec_num_r   <= 6'd2;
                        tc_r        <= 1'b0;
                        sp_r        <= (((SP_i - 32'h20) & ~32'h4) + 32'h1C);
                        align_r     <= SP_i[2];
                        return_PC_r <= 32'hFFFF_FFFE;
                        vec_addr_r  <= 32'h0000_0008;
                        excret_r    <= (IPSR_i != 6'd0) ? EXC_RETURN_HANDLER_MSP :
                                       (spsel_i)        ? EXC_RETURN_THREAD_PSP  :
                                                          EXC_RETURN_THREAD_MSP;
                        sppsp_r     <= (IPSR_i == 6'd0) & spsel_i;
                    end

                S_SLEEP:
                    if (late_pending_i) begin
                        wait_cnt_r <= SLEEP_WAKE_SLOTS;
                        tc_r       <= 1'b1;
                        excret_r   <= ret_tok_r;
                        vec_num_r  <= int_pend_num_i;
                        vec_addr_r <= {24'd0, int_pend_num_i, 2'b00};
                    end

                // Stacking advances on address-phase acceptance (write data is latched
                // with the address), one word per cycle.
                S_ENT_PUSH_xPSR: begin
                    if (exc_grant_i) sp_r <= sp_r - 32'd4;
                    // An asynchronous entry can be accepted while an older load or
                    // store is still in its AHB data phase. If that access returns
                    // ERROR, the access did not complete, so the HardFault that now
                    // wins late arrival must return to it (precise bus fault,
                    // ThisInstrAddr), not to the instruction after it. The error
                    // completes by the grant of the xPSR push. After that grant,
                    // the arbiter tracks an exception data phase, never an LSU
                    // data phase, throughout S_ENT_PUSH_PC.
                    if (late_berr_i) return_PC_r <= late_berr_pc_i;
                end
                S_ENT_PUSH_PC,
                S_ENT_PUSH_LR,
                S_ENT_PUSH_R12, S_ENT_PUSH_R3,  S_ENT_PUSH_R2:
                    if (exc_grant_i) sp_r <= sp_r - 32'd4;
                S_ENT_PUSH_R1: begin
                    if (exc_grant_i) sp_r <= sp_r - 32'd4;
                    if (exc_grant_i && late_pending_i) begin
                        vec_num_r  <= int_pend_num_i;
                        vec_addr_r <= {24'd0, int_pend_num_i, 2'b00};
                    end
                end

                // S_ENT_PUSH_R0 done -> sp_r holds at final value (= SP - 32).
                // Late arrival (Cortex-M0 TRM 3.6.1): the vector fetched is the one for
                // the highest-priority exception pending when stacking completes.
                S_ENT_PUSH_R0:
                    // A HardFault made pending by an older access's bus error is still
                    // selected here, without the late-arrival re-read. The frame already
                    // exists, so no new instruction boundary is needed.
                    if (exc_grant_i && late_pending_i && (int_pend_num_i == 6'd3)) begin
                        vec_num_r  <= int_pend_num_i;
                        vec_addr_r <= {24'd0, int_pend_num_i, 2'b00};
                    end

                S_ENT_VECFETCH:
                    if (vf_redo) begin
                        vec_num_r  <= redo_num;
                        vec_addr_r <= {24'd0, redo_num, 2'b00};
                    end else if (la_go) begin
                        vec_num_r  <= int_pend_num_i;
                        vec_addr_r <= {24'd0, int_pend_num_i, 2'b00};
                    end else if (vf_done) begin
                        vector_r <= {exc_rdata_i[31:1], 1'b0};
                        vec_t_r  <= exc_rdata_i[0];
                    end

                // UNSTKERR -> HardFault: tail-chain from the abandoned return. The frame
                // stays where it is (SP unchanged) and LR gets the EXC_RETURN of the return.
                S_TC_SLOT, S_RET_DRAIN:
                    // Until vector issue, track a higher-priority arrival. Hold
                    // the last slot if a tagged return read is still waiting.
                    if (state == S_TC_SLOT && !chain_err) begin
                        if (wait_cnt_r > 4'd1) wait_cnt_r <= wait_cnt_r - 4'd1;
                        if (int_pend_ret_i) begin
                            vec_num_r  <= int_pend_num_i;
                            vec_addr_r <= {24'd0, int_pend_num_i, 2'b00};
                        end
                    end else if (late_tc) begin
                        tc_r       <= 1'b1;
                        wait_cnt_r <= 4'd2;
                        excret_r   <= ret_tok_r;
                        vec_num_r  <= int_pend_num_i;
                        vec_addr_r <= {24'd0, int_pend_num_i, 2'b00};
                    end else if (ret_lm2) begin
                        tc_r       <= 1'b1;
                        vec_num_r  <= 6'd3;
                        excret_r   <= EXC_RETURN_HANDLER_MSP;
                    end else if (ret_hf) begin
                        tc_r       <= 1'b1;
                        // If the xPSR word itself failed (only possible here on the PSP),
                        // LR = 0xFFFFFFF5: Handler mode, because IPSR was not restored,
                        // with SPSEL already 1.
                        excret_r   <= xpsr_err ? 32'hFFFF_FFF5 : ret_tok_r;
                        vec_num_r  <= redo_num;
                        vec_addr_r <= {24'd0, redo_num, 2'b00};
                    end

                S_RET_WAIT:
                    if (int_pend_ret_i) begin
                        tc_r       <= 1'b1;
                        wait_cnt_r <= wait_cnt_r + 4'd4;
                        vec_num_r  <= int_pend_num_i;
                        vec_addr_r <= {24'd0, int_pend_num_i, 2'b00};
                    end else
                        wait_cnt_r <= wait_cnt_r - 4'd1;
                S_RET_POP_R0,  S_RET_POP_R1,   S_RET_POP_R2,
                S_RET_POP_R3,  S_RET_POP_R12,  S_RET_POP_LR,
                S_RET_POP_PC,  S_RET_POP_xPSR, S_RET_GAP:
                    if (early_tc) begin
                        tc_r       <= 1'b1;
                        wait_cnt_r <= early_slots;
                        vec_num_r  <= int_pend_num_i;
                        vec_addr_r <= {24'd0, int_pend_num_i, 2'b00};
                    end else if (exc_grant_i && state != S_RET_GAP) sp_r <= sp_r + 32'd4;

                S_RESET_FETCH_SP: if (exc_ready_i && rd_settled) sp_r     <= exc_rdata_i;
                S_RESET_FETCH_PC: if (exc_ready_i && rd_settled) begin
                    vector_r <= {exc_rdata_i[31:1], 1'b0};
                    vec_t_r  <= exc_rdata_i[0];
                end

                default: ;
            endcase
        end
    end

    // Priority -1/-2 tracking and error capture for the derived-exception decisions.
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            hf_act_r    <= 1'b0;
            nmi_act_r   <= 1'b0;
            stk_err_r   <= 1'b0;
            unstk_err_r <= 1'b0;
            xpsr_err_r  <= 1'b0;
            post_err_r  <= 2'd0;
            cerr_r      <= 1'b0;
            rst_err_r   <= 1'b0;
            lock_m2_r   <= 1'b0;
            lock_after_r <= 1'b0;
        end else begin
            // ExceptionTaken / DeActivate, as signalled to the NVIC.
            if (state == S_ENT_COMMIT) begin
                if (vec_num_r == 6'd2) nmi_act_r <= 1'b1;
                if (vec_num_r == 6'd3) hf_act_r  <= 1'b1;
            end
            // A preempted BX still presents ret_req. Only the deactivation
            // sent to the NVIC ends this handler's negative priority.
            if (exc_return_o) begin
                if (IPSR_i == 6'd2) nmi_act_r <= 1'b0;
                if (IPSR_i == 6'd3) hf_act_r  <= 1'b0;
            end

            if (push_err)                                          stk_err_r <= 1'b1;
            else if (state < S_ENT_PUSH_xPSR || state > S_ENT_VECFETCH) stk_err_r <= 1'b0;

            if (ret_lm2)                                           lock_after_r <= 1'b1;
            else if (state == S_LOCKUP || state == S_IDLE)         lock_after_r <= 1'b0;

            if (state == S_IDLE || state == S_SLEEP)               unstk_err_r <= 1'b0;
            else if (exc_ready_i && exc_error_i && rtag_v_r)       unstk_err_r <= 1'b1;

            if (state == S_IDLE || state == S_SLEEP)               cerr_r <= 1'b0;
            else if (cerr_now)                                     cerr_r <= 1'b1;

            if (state == S_IDLE || state == S_SLEEP)               xpsr_err_r <= 1'b0;
            else if (xpsr_err)                                     xpsr_err_r <= 1'b1;

            if (state == S_IDLE || state == S_SLEEP)               post_err_r <= 2'd0;
            else if (cerr && pop_state && exc_grant_i && post_err_r != 2'd3)
                                                                   post_err_r <= post_err_r + 2'd1;

            if (exc_ready_i && exc_error_i && rd_settled &&
                (state == S_RESET_FETCH_SP || state == S_RESET_FETCH_PC)) rst_err_r <= 1'b1;

            // Lockup priority: a fault at -2 (in NMI) or the cases decided above.
            if (lock_go)                              lock_m2_r <= nmi_act_r;
            else if (vf_lock)                         lock_m2_r <= vf_lm2;
            else if (ret_lm1)                         lock_m2_r <= 1'b0;
            else if (ret_lm2)                         lock_m2_r <= 1'b0;
            else if (state == S_RESET_COMMIT)         lock_m2_r <= 1'b0;
        end
    end

    // Unstack data phase tracking and capture of PC / xPSR.
    wire [2:0] pop_item = (state == S_RET_POP_R0)  ? 3'd0 : (state == S_RET_POP_R1) ? 3'd1 :
                          (state == S_RET_POP_R2)  ? 3'd2 : (state == S_RET_POP_R3) ? 3'd3 :
                          (state == S_RET_POP_R12) ? 3'd4 : (state == S_RET_POP_LR) ? 3'd5 :
                          (state == S_RET_POP_PC)  ? 3'd6 : 3'd7;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rtag_v_r <= 1'b0;
            rtag_r   <= 3'd0;
            popped_PC_r    <= 32'd0;
            ret_ipsr_stk_r <= 6'd0;
            align_ret_r    <= 1'b0;
            ret_t_r        <= 1'b1;
        end else begin
            if (pop_state && exc_grant_i) begin
                rtag_v_r <= 1'b1;
                rtag_r   <= pop_item;
            end else if (exc_ready_i)
                rtag_v_r <= 1'b0;
            if (exc_ready_i && !exc_error_i && rtag_v_r && rtag_r == 3'd6)
                popped_PC_r <= {exc_rdata_i[31:1], 1'b0};
            if (exc_ready_i && !exc_error_i && rtag_v_r && rtag_r == 3'd7) begin
                ret_ipsr_stk_r <= exc_rdata_i[5:0];
                align_ret_r    <= exc_rdata_i[9];
                ret_t_r        <= exc_rdata_i[24];
            end
        end
    end

    always @(*) begin
        exc_active_o     = 1'b1;       // default: be busy
        exc_flush_o      = 1'b0;
        exc_PC_valid_o   = 1'b0;
        exc_PC_target_o  = 32'd0;

        exc_read_req_o   = 1'b0;
        exc_write_req_o  = 1'b0;
        exc_size_o       = 2'b10;
        exc_addr_o       = 32'd0;
        exc_wdata_o      = 32'd0;

        rf_we_o          = 1'b0;
        rf_addr_o        = 4'd0;
        rf_wdata_o       = 32'd0;
        exc_sp_psp_o     = sppsp_r;

        ipsr_we_o        = 1'b0;
        ipsr_wdata_o     = 6'd0;
        spsel_we_o       = 1'b0;
        spsel_d_o        = 1'b0;
        t_we_o           = 1'b0;
        t_d_o            = 1'b1;
        event_o          = 1'b0;
        apsr_we_o        = 1'b0;
        apsr_wdata_o     = 4'd0;

        exc_taken_o      = 1'b0;
        exc_taken_num_o  = 6'd0;
        exc_return_o     = 1'b0;
        exc_return_num_o = 6'd0;

        case (state)
            // Fetch PC on restart
            S_RESET_FETCH_SP: begin
                exc_read_req_o = ~rd_iss_r;
                exc_addr_o     = 32'h0000_0000;
            end

            S_RESET_FETCH_PC: begin
                exc_read_req_o = ~rd_iss_r;
                exc_addr_o     = 32'h0000_0004;
                if (exc_ready_i) begin
                    rf_we_o    = 1'b1;
                    rf_addr_o  = R_SP;
                    rf_wdata_o = sp_r;
                end
            end

            S_RESET_COMMIT: begin
                rf_we_o          = 1'b1;
                rf_addr_o        = R_SP;
                rf_wdata_o       = {sp_r[31:2], 2'b00};   // SP_main = MemA[VTOR] AND 0xFFFFFFFC
                // A vector read error at reset locks up at -1 instead (Table B1-7).
                t_we_o           = !rst_err_r;
                t_d_o            = vec_t_r;
                exc_PC_valid_o   = !rst_err_r;
                exc_PC_target_o  = vector_r;
                exc_flush_o      = 1'b1;
            end

            // Lockup: the pipeline is held empty and no instruction is fetched. The
            // processor "appears to fetch from 0xFFFFFFFE" (B1.5.15): that address is
            // only observable as the ReturnAddress stacked by an NMI taken from here.
            S_LOCKUP: begin
                exc_flush_o      = 1'b1;
            end

            S_IDLE: begin
                exc_active_o = (idle_irq || ret_req || bx_hold_i);
                // DeActivate(ReturningExceptionNumber) happens at the start of the return
                // so the NVIC re-evaluates priority for the tail-chain decision.
                if (ret_req && !bx_pre) begin
                    exc_return_o     = 1'b1;
                    exc_return_num_o = IPSR_i;
                end
            end

            S_SLEEP: ;

            // Push regs
            S_ENT_PUSH_xPSR: begin
                exc_write_req_o = !late_lock;
                exc_addr_o      = sp_r;
                exc_wdata_o     = {APSR_i[31:28], 3'b0, t_i, 14'b0, align_r, 3'b0, IPSR_i[5:0]};
            end
            S_ENT_PUSH_PC: begin
                exc_write_req_o = 1'b1;
                exc_addr_o      = sp_r;
                exc_wdata_o     = return_PC_r;
            end
            S_ENT_PUSH_LR: begin
                exc_write_req_o = 1'b1;
                exc_addr_o      = sp_r;
                exc_wdata_o     = LR_i;
            end
            S_ENT_PUSH_R12: begin
                exc_write_req_o = 1'b1;
                exc_addr_o      = sp_r;
                exc_wdata_o     = R12_i;
            end
            S_ENT_PUSH_R3: begin
                exc_write_req_o = 1'b1;
                exc_addr_o      = sp_r;
                exc_wdata_o     = R3_i;
            end
            S_ENT_PUSH_R2: begin
                exc_write_req_o = 1'b1;
                exc_addr_o      = sp_r;
                exc_wdata_o     = R2_i;
            end
            S_ENT_PUSH_R1: begin
                exc_write_req_o = 1'b1;
                exc_addr_o      = sp_r;
                exc_wdata_o     = R1_i;
            end
            S_ENT_PUSH_R0: begin
                exc_write_req_o = 1'b1;
                exc_addr_o      = sp_r;
                exc_wdata_o     = R0_i;
            end

            S_ENT_VECFETCH: begin
                exc_read_req_o = ~rd_iss_r & ~la_gap_r;
                exc_addr_o     = vec_addr_r;
                if (exc_ready_i && !tc_r) begin
                    rf_we_o    = 1'b1;
                    rf_addr_o  = R_SP;
                    rf_wdata_o = sp_r;
                end
            end

            S_ENT_COMMIT: begin
                rf_we_o          = 1'b1;
                rf_addr_o        = R_LR;
                rf_wdata_o       = excret_r;
                ipsr_we_o        = 1'b1;
                ipsr_wdata_o     = vec_num_r;
                exc_PC_valid_o   = !lock_after_r;
                exc_PC_target_o  = vector_r;
                exc_flush_o      = 1'b1;
                exc_taken_o      = 1'b1;
                exc_taken_num_o  = vec_num_r;
                spsel_we_o       = 1'b1;          // ExceptionTaken: CONTROL.SPSEL = 0
                spsel_d_o        = 1'b0;
                t_we_o           = !lock_after_r; // BLXWritePC(vector): EPSR.T = vector<0>
                t_d_o            = vec_t_r;
                event_o          = 1'b1;
            end

            // Return pop regs: address phase only; the data phase is handled by rtag below.
            S_RET_POP_R0,  S_RET_POP_R1,  S_RET_POP_R2,  S_RET_POP_R3,
            S_RET_POP_R12, S_RET_POP_LR,  S_RET_POP_PC,  S_RET_POP_xPSR: begin
                exc_read_req_o = 1'b1;
                // sp_r advances by 4 per read granted; PC and xPSR (frame +24/+28) are
                // read first, then R0..LR (frame +0..+20).
                exc_addr_o     = (state == S_RET_POP_PC || state == S_RET_POP_xPSR) ? sp_r + 32'd24
                                                                                    : sp_r - 32'd8;
            end
            S_RET_WAIT, S_RET_DRAIN, S_TC_SLOT: ;

            S_RET_COMMIT: begin
                rf_we_o          = 1'b1;
                rf_addr_o        = R_SP;
                rf_wdata_o       = align_ret_r ? (sp_r | 32'h4) : sp_r;
                exc_PC_valid_o   = 1'b1;
                exc_PC_target_o  = popped_PC_r;
                exc_flush_o      = 1'b1;
                ipsr_we_o        = 1'b1;
                ipsr_wdata_o     = ret_ipsr_stk_r;
                spsel_we_o       = 1'b1;          // ExceptionReturn: CONTROL.SPSEL = EXC_RETURN<2>
                spsel_d_o        = ret_spsel_r;
                t_we_o           = 1'b1;          // EPSR.T from the stacked xPSR<24>
                t_d_o            = ret_t_r;
                event_o          = 1'b1;
            end

            default: ;
        endcase

        // Unstack data phase: write the frame word that the previous address phase read. A
        // word answered with ERROR is written too, as on the STM32F051.
        if (exc_ready_i && rtag_v_r) begin
            case (rtag_r)
                3'd0: begin rf_we_o = 1'b1; rf_addr_o = R_R0;  rf_wdata_o = exc_rdata_i; end
                3'd1: begin rf_we_o = 1'b1; rf_addr_o = R_R1;  rf_wdata_o = exc_rdata_i; end
                3'd2: begin rf_we_o = 1'b1; rf_addr_o = R_R2;  rf_wdata_o = exc_rdata_i; end
                3'd3: begin rf_we_o = 1'b1; rf_addr_o = R_R3;  rf_wdata_o = exc_rdata_i; end
                3'd4: begin rf_we_o = 1'b1; rf_addr_o = R_R12; rf_wdata_o = exc_rdata_i; end
                3'd5: begin rf_we_o = 1'b1; rf_addr_o = R_LR;  rf_wdata_o = exc_rdata_i; end
                3'd7: begin apsr_we_o = 1'b1; apsr_wdata_o = exc_rdata_i[31:28]; end
                default: ;
            endcase
        end
    end

endmodule
