`timescale 1ns / 1ps
// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2025-2026 Dylan Thornburg and Bryce Kelly
//
// This file is part of the Open-Source ARM Cortex-M0 project.
// Licensed under the GNU General Public License v3.0 or later.
// See the LICENSE file at the root of this repository.
//////////////////////////////////////////////////////////////////////////////////
// Module Name: core
// Description: ARMv6-M (Cortex-M0) processor core. Three-stage pipeline with an
// AHB-Lite bus interface, timed to match the Cortex-M0 TRM cycle counts.
//////////////////////////////////////////////////////////////////////////////////
module core(
        input HCLK, HRESETn,

        input ready_i, error_i,
        input [31:0] rdata_i,

        output read_req_o, write_req_o,
        output [1:0] size_o,
        output [31:0] addr_o, wdata_o,

        output [31:0] ppb_addr_o,
        output [31:0] ppb_wdata_o,
        output ppb_wr_o,
        output ppb_rd_o,
        input [31:0] ppb_rdata_i,

        output exc_taken_o,
        output [5:0] exc_taken_num_o,
        output exc_return_o,
        output [5:0] exc_return_num_o,
        output svcall_req_o,
        output fault_req_o,
        output [5:0]  IPSR_o,
        output PRIMASK_o,
        output core_halted_o,

        input int_pend_i,
        input [5:0] int_pend_num_i,
        input svc_preempt_i,     // NVIC: SVCall can preempt the current execution priority
        input int_pend_ret_i,    // NVIC: tail-chain decision for an exception return
        input wfi_wake_i,        // NVIC: WFI wakeup condition
        input pend_rise_i,       // NVIC: an exception entered the pending state (SEVONPEND)
        input SLEEPONEXIT_i,
        input SLEEPDEEP_i,
        input SEVONPEND_i,
        output SLEEPING_o,       // core suspended in WFI/WFE or sleep-on-exit
        output LOCKUP_o          // Lockup state (DDI0419E B1.5.15)
    );

    // IF
    wire [31:0] PC_in, PC_IF,  Instr_IF, Instr_ID, PC_Branch;
    wire [31:0] Instruction;

    //ID
    wire [1:0]  size_ID, type_ID, barrier_ID;
    wire [3:0]  Rd_ID, Rm, Rn,  ALU_op_ID, cond_ID;
    wire [31:0] PC_ID, Rn_ID, Rm_ID, Rt_ID, Addr_ID, Imm_ID;

    //EX
    wire [1:0] size_EX, type_EX, barrier_EX;
    wire [3:0] Rd_EX, ALU_op_EX, cond_EX,  MEMRd, MEMRm, flags_next;
    wire [31:0] PC_EX, Rn_EX, Rm_EX, Rt_EX, APSR, Addr_EX, Imm_EX;
    wire [31:0] Rmulti_ID;
    wire dm_sp_we; wire [31:0] dm_sp_data; wire [3:0] dm_base_reg;
    wire dm_grant;
    wire dm_restartable, exc_taking;
    wire [31:0] dm_pc;
    wire dm_bus_error, exc_bus_error;
    // An ERROR from an abandoned multiple transfer is still honoured.
    wire dm_berr = dm_bus_error;
    reg  bus_fault_r;
    wire exc_sp_psp_w;
    wire [1:0]  CONTROL_v;   // CONTROL register from SR (bit1 = SPSEL)
    wire [31:0] ALUdata, MEMdata, EXTdata, REVdata, SRdata, wd_WB;

    // Data Mem
    wire dm_read_req_i, dm_write_req_i, dm_ready_o;
    wire [1:0] dm_size_i;
    wire [31:0] dm_addr_i, dm_wdata_i, dm_data_o;

    // Exception
    wire exc_read_req, exc_write_req, exc_ready, exc_active, exc_flush, exc_PC_valid;
    wire exc_grant, exc_quiet, exc_busy, dm_slot;
    wire exc_neg_pri, exc_derived_hf, exc_lockup;
    wire [1:0] exc_size;
    wire [31:0] exc_addr, exc_wdata, exc_rdata, exc_PC_target;

    wire b_exc_o, dm_exc_o;
    wire bx_fault;
    // ARMv6-M A3.2.1: word alignment applies to multiple transfers too.
    // For LDM/STM the AGU passes Rn unchanged. PUSH/POP use SP and
    // subtracting a whole number of words cannot alter the low two bits.
    wire align_fault = (memread_EX | memwrite_EX)
                       & ((size_EX == 2'b10 & (|Addr_EX[1:0])) | (size_EX == 2'b01 & Addr_EX[0]));

    // Exception - Reg File
    wire rf_we_exc;
    wire [3:0] rf_addr_exc;
    wire [31:0] rf_wdata_exc, R0_v, R1_v, R2_v, R3_v, R12_v, SP_v, LR_v;
    wire [31:0] MSP_v, PSP_v;
    wire ipsr_we, apsr_we;
    wire [5:0] ipsr_wdata_hw;
    wire [3:0] apsr_wdata_hw;

    // Control
    wire if_word_fault, id_word_fault;
    wire PC_EN, if_ready, if_stall, if_word_valid;
    wire memread_ID, memwrite_ID, regwrite_ID, ALU_src_ID, wd_src_ID;
    wire flags_ID, sign_ID, extend_ID, reverse_ID, sr_ID, branchC_ID, move_ID;
    wire cps_ID, cps_EX;
    wire [1:0] hint_ID, hint_EX;      // 01 WFE, 10 WFI, 11 SEV
    wire T_v;                         // EPSR.T
    wire spsel_we_exc, spsel_d_exc, t_we_exc, t_d_exc, exc_event, exc_sleeping;
    wire svc_ID, svc_EX;
    wire bkpt_ID, bkpt_EX;
    wire udf_ID, udf_EX;
    reg  ffault_EX;                   // UDF poison in EX came from a faulted fetch
    wire [1:0] awpc_ID, awpc_EX;
    wire memread_EX, memwrite_EX, regwrite_EX, ALU_src_EX, wd_src_EX, branch_EX;
    wire flags_EX, sign_EX, extend_EX, reverse_EX, sr_EX, branchC_EX, move_EX;
    wire N, Z, C, V;
    wire [4:0] instr_check;
    wire [2:0] instr_step;
    wire global_stall, haz_stall, consumed_ID;
    wire ld_en, ld_stall, barrier_hold, barrier_flush;
    wire pop_ab, lsu_ab, ld_en_g, dm_sp_we_g;   // access abandoned by an interrupt (assigned below)

    // ISB: once its hold is over the pipeline is refetched from the next instruction
    // (InstructionSynchronizationBarrier). Handled as a redirect to PC + 4.
    wire        isb_go       = barrier_flush;
    wire        branch_redir = branch_EX | isb_go;
    wire [31:0] PC_Branch_r  = isb_go ? (PC_EX + 32'd4) : PC_Branch;

    // EX dwell: how many cycles the instruction now in EX has already been held there.
    // Cleared whenever IDEX takes a new instruction (or a bubble), so fixed-length
    // multi-cycle instructions count from their own first EX cycle.
    reg  [2:0]  ex_dwell;
    wire        idex_wipe;
    always @(negedge HCLK) begin
        if (~HRESETn | idex_wipe | ~global_stall) ex_dwell <= 3'd0;
        else if (ex_dwell != 3'd7)                ex_dwell <= ex_dwell + 3'd1;
    end

    // A held MSR must not re-write the pre-entry SP while the exception unit
    // commits the frame pointer. Issue a single strobe for either SP bank.
    wire ex_first = (ex_dwell == 3'd0);
    wire msr_sp_wr = sr_EX & ~regwrite_EX & ex_first;
    wire msr_msp_we = msr_sp_wr & (Imm_EX[7:0] == 8'd8);
    wire msr_psp_we = msr_sp_wr & (Imm_EX[7:0] == 8'd9);

    // MRS / MSR take 4 cycles (Cortex-M0 TRM Table 3-1): hold EX for 3 more cycles.
    // CPS shares the sr decode but is a 1-cycle instruction.
    wire        sys_op   = sr_EX & ~cps_EX;
    // Word-straddling 32-bit system instructions (MRS, MSR, DMB, DSB, ISB) cost the same
    // 4 cycles as word-aligned ones on STM32F051 silicon: the real fetch buffer hides
    // the second halfword. Here the split assembly can cost one EX bubble before the
    // instruction issues (slow path behind a load) and the consumed IFID leaves ID
    // empty during the hold, which costs one bubble after it. Both are absorbed by
    // shortening the hold: s32_cred (pre) and sys_trail (post, not for ISB, whose
    // flush refetches anyway). ex_first (single-strobe writes) is unaffected.
    reg         s32_seq_r;     // split assembly started behind a real instruction in EX
    reg         s32_bub_r;     // ...and EX has since run a bubble while waiting
    reg         s32_cred_r;    // the instruction now in EX was issued with one such bubble
    always @(negedge HCLK) begin
        if (~HRESETn) begin
            s32_seq_r  <= 1'b0;
            s32_bub_r  <= 1'b0;
            s32_cred_r <= 1'b0;
        end else begin
            if (split32_detect & ~split32_fast) begin
                s32_seq_r <= ~ex_empty;
                s32_bub_r <= 1'b0;
            end else if (split32_waiting & ex_empty)
                s32_bub_r <= 1'b1;
            if (idex_wipe)            s32_cred_r <= 1'b0;
            else if (~global_stall)   s32_cred_r <= split32_here2 & s32_seq_r & (s32_bub_r | ex_empty);
        end
    end
    wire        sys_trail = (PC_ID == 32'h0000FFFF);
    wire [3:0]  sys_dwell = {1'b0, ex_dwell} + {3'd0, s32_cred_r} + {3'd0, sys_trail};
    wire [3:0]  bar_dwell = {1'b0, ex_dwell} + {3'd0, s32_cred_r} + {3'd0, sys_trail & (barrier_EX != 2'b11)};
    wire        sys_hold = sys_op & (sys_dwell < 4'd3);
    // The trail credit only shortens the end of the hold, so it does not count when
    // deciding whether an interrupt abandons the barrier. A barrier interrupted while still
    // inside its own cycles is abandoned and becomes the ReturnAddress.
    wire [3:0]  bar_ab_dwell = {1'b0, ex_dwell} + {3'd0, s32_cred_r};

    // WFI / WFE / SEV (DDI0419E B1.5.18, B1.5.19). WFI and WFE take 2 cycles when they
    // do not suspend. The Event Register is set by SEV, exception entry and return
    // (Exception_Unit event_o) and, with SCR.SEVONPEND, by any exception becoming
    // pending; WFE consumes it.
    wire        wfe_EX = (hint_EX == 2'b01);
    wire        wfi_EX = (hint_EX == 2'b10);
    wire        sev_EX = (hint_EX == 2'b11);
    wire        hint_first = ex_first;
    reg         wfe_go_r;      // WFE will complete: event was set, or a wakeup occurred
    reg         event_reg;
    wire        pend_evt  = pend_rise_i & SEVONPEND_i;
    wire        wfe_wake  = int_pend_i | pend_evt;
    // A WFI woken by an exception that will be taken stays in EX until the take
    // (ReturnAddress = the instruction after the WFI, nothing executes in between). Only a
    // wakeup that cannot be taken (masked by PRIMASK) lets the WFI complete and execution
    // resume.
    wire        hint_hold = (wfi_EX & (hint_first | ~wfi_wake_i | int_pend_i)) |
                            (wfe_EX & (hint_first | ~(wfe_go_r | wfe_wake)));
    always @(posedge HCLK) begin
        if (~HRESETn) begin
            wfe_go_r  <= 1'b0;
            event_reg <= 1'b0;
        end else begin
            if (wfe_EX & hint_first) wfe_go_r <= event_reg | wfe_wake;
            else if (wfe_EX)         wfe_go_r <= wfe_go_r | wfe_wake;
            else                     wfe_go_r <= 1'b0;
            event_reg <= (sev_EX & hint_first) | exc_event | pend_evt |
                         (event_reg & ~(wfe_EX & hint_first));
        end
    end
    assign SLEEPING_o = ((wfi_EX | wfe_EX) & ~hint_first & hint_hold) | exc_sleeping;

    // PPB (System Control Space, 0xE000Exxx) data accesses.
    // These never go out on the AHB: the address decoder would send them to the default
    // slave, which answers ERROR. NVIC, SCB and SysTick service them locally over the ppb_*
    // side channel, and read data feeds the normal load writeback path. ppb_rd_o is
    // asserted in the cycle the value is sampled, so that SysTick's clear-on-read of
    // COUNTFLAG lines up with it.
    // The select uses the LSU's registered address (0 when idle) rather than the EX-stage
    // memread flag, which can drop before the access has finished.
    wire ppb_dm_sel = (dm_addr_i[31:12] == 20'hE000E);

    // PPB accesses take the same 2 cycles as any zero-wait-state load or store (Cortex-M0
    // TRM Table 3-1: LDR/STR 2). The local side channel completes on the second cycle;
    // the register write strobe is issued once, on that completing cycle.
    // ppb_dm_sel comes from the LSU's registered transfer address (0 when idle), so the
    // handshake has no combinational path back through the LSU request outputs.
    reg  ppb_wait;
    always @(posedge HCLK) begin
        // An access abandoned by an exception take stays in EX until the flush; it must not
        // keep cycling (repeated register strobes, a stale half-done handshake left for the
        // handler's first PPB access).
        if (~HRESETn | exc_flush | exc_busy | (abandon_mem & exc_taking)) ppb_wait <= 1'b0;
        else                                                              ppb_wait <= ppb_dm_sel & ~ppb_wait;
    end
    wire ppb_ready = ppb_dm_sel & ppb_wait;

    // AHB-Lite: byte and halfword write data is presented on its byte lanes (here
    // replicated across all lanes, so any lane decode is correct).
    wire [31:0] dm_wdata_bus = (dm_size_i == 2'b00) ? {4{dm_wdata_i[7:0]}} :
                               (dm_size_i == 2'b01) ? {2{dm_wdata_i[15:0]}} : dm_wdata_i;


    //////////////////////////////////////////////
    // Instruction Fetch stage
    //////////////////////////////////////////////

    // SVC: raise the SVCall request and hold the pipeline while it propagates (SCB -> NVIC
    // -> exception unit), so the captured return address is the instruction after the SVC.
    // SVCall is taken only if its priority is higher than the current execution priority
    // (active handlers and PRIMASK); otherwise it escalates to HardFault (DDI0419E B1.5.4).
    wire   svc_escalate = svc_EX & ~svc_preempt_i;
    // A data-side AHB error raises a HardFault. The pulse is latched and held, freezing the
    // pipeline through svc_hold, until the exception is taken.
    // Errors on the exception unit's own stacking, vector and unstacking accesses are
    // derived exceptions decided inside the exception unit, not faults of the instruction
    // in EX.
    always @(posedge HCLK or negedge HRESETn) begin
        if (!HRESETn)          bus_fault_r <= 1'b0;
        else if (dm_berr) bus_fault_r <= 1'b1;
        else if (exc_active)   bus_fault_r <= 1'b0;
    end
    wire bus_fault = dm_berr | bus_fault_r;

    // EXC_RETURN validation: on ARMv6-M only 0xFFFFFFF1, 0xFFFFFFF9 and 0xFFFFFFFD are
    // legal return tokens (low nibble 1/9/D).  b_exc_o/dm_exc_o already qualify the top
    // 28 bits as 0xFFFFFFF; here we check the nibble.  A return with any other nibble is
    // an invalid EXC_RETURN (INVPC) and raises a HardFault instead of returning.
    wire excret_nib_lr_ok  = (Rm_EX[3:0]  == 4'h1) | (Rm_EX[3:0]  == 4'h9) | (Rm_EX[3:0]  == 4'hD);
    wire excret_nib_mem_ok = (MEMdata[3:0] == 4'h1) | (MEMdata[3:0] == 4'h9) | (MEMdata[3:0] == 4'hD);
    wire excret_bad = (b_exc_o & ~excret_nib_lr_ok) | (dm_exc_o & ~excret_nib_mem_ok);

    // Synchronous exception in EX: the pipeline is held so nothing younger executes,
    // and the exception is taken with ReturnAddress() from the instruction in EX.
    wire   sync_fault   = bkpt_EX | udf_EX | align_fault | excret_bad | bus_fault;
    // At execution priority -1 or -2 (HardFault or NMI active) a fault or SVC cannot
    // be escalated to HardFault: the processor locks up instead (B1.5.15, Table B1-7)
    // and HardFault is not pended.
    wire   lock_req     = (sync_fault | svc_escalate) & exc_neg_pri;
    assign svcall_req_o = svc_EX & ~svc_escalate;
    assign fault_req_o  = ((bkpt_EX | udf_EX | align_fault | svc_escalate | bus_fault | excret_bad) & ~exc_neg_pri)
                        | exc_derived_hf;   // -> HardFault (excno 3)
    assign LOCKUP_o     = exc_lockup;
    wire   sync_cond    = svc_EX | sync_fault;
    wire   svc_hold     = sync_cond & ~exc_active;
    assign global_stall = ld_stall | barrier_hold | exc_active | svc_hold | bl_gate | hint_hold | sys_hold;

    // POP {..,PC}. EXC_RETURN values go to the exception unit. Any other value is a
    // BXWritePC: the branch is always taken and EPSR.T = bit[0], so a value with bit[0] = 0
    // faults on the target instruction (INVSTATE), not here.
    wire        pop_pc_load   = ld_en & (MEMRd == 4'hF) & ~dm_exc_o;
    // Suppress the register, base and PC writes of a multiple transfer that an interrupt
    // abandons in this cycle.
    assign      ld_en_g       = ld_en & ~lsu_ab;
    assign      dm_sp_we_g    = dm_sp_we & ~lsu_ab;
    wire        pop_pc        = pop_pc_load;
    wire [31:0] pop_pc_target = {MEMdata[31:1], 1'b0};

    // POP {..,PC} takes 4+N cycles (TRM). A return to an even halfword would refill one
    // cycle faster than a normal branch in this pipeline, so its redirect is delayed by one
    // cycle. Odd-halfword targets already take 4+N and redirect immediately. The load
    // stream's drain covers the delay, so no extra stall is needed.
    // A POP {..,PC} whose PC word arrives in the cycle an interrupt is taken is abandoned
    // (ReturnAddress = the POP), and its writes in that cycle are suppressed.

    wire        pop_now   = pop_pc &  MEMdata[1] & ~pop_ab;
    wire        pop_dly_c = pop_pc & ~MEMdata[1] & ~pop_ab;
    reg         pop_dly_r;
    reg  [31:0] pop_dly_tgt_r;
    always @(posedge HCLK) begin
        if (~HRESETn | exc_flush) pop_dly_r <= 1'b0;
        else                      pop_dly_r <= pop_dly_c;
        if (pop_dly_c)            pop_dly_tgt_r <= pop_pc_target;
    end
    wire        pop_go     = pop_now | pop_dly_r;
    wire [31:0] pop_go_tgt = pop_dly_r ? pop_dly_tgt_r : pop_pc_target;

    // Target of the most recent front-end redirect. Until its first instruction
    // reaches ID (ID holds the flush sentinel, EX a bubble), it is the address of
    // the next instruction to execute.
    reg  [31:0] redir_tgt_r;
    always @(posedge HCLK) begin
        if (exc_PC_valid)      redir_tgt_r <= exc_PC_target;
        else if (pop_go)       redir_tgt_r <= pop_go_tgt;
        else if (branch_redir) redir_tgt_r <= PC_Branch_r;
    end
    // A BX, BLX or BL that redirected in the previous cycle has not completed when an
    // interrupt is taken in the bubble after it. It is abandoned and becomes the
    // ReturnAddress. Retrying a call needs the original LR. A B or B<cond> that has
    // redirected is complete.
    // A spanning 32-bit instruction that an exception wipes from IFID before it issues is
    // still the next instruction to execute.
    reg         s32_tgt_v;
    reg  [31:0] s32_tgt_r;
    always @(posedge HCLK) begin
        if (~HRESETn | exc_flush)  s32_tgt_v <= 1'b0;
        else if (split32_waiting)  s32_tgt_v <= 1'b1;
        else if (~((PC_EX == 32'h0) | (PC_EX == 32'h0000FFFF)) | branch_redir | pop_go | exc_PC_valid) s32_tgt_v <= 1'b0;
        if (split32_waiting) s32_tgt_r <= split32_pc;
    end
    reg         lbr_last_r;
    reg  [31:0] lbr_pc_r;
    always @(posedge HCLK) begin
        if (~HRESETn | exc_flush) lbr_last_r <= 1'b0;
        else lbr_last_r <= branch_EX & ((cond_EX == 4'hF) | is_link) & ~exc_PC_valid & ~pop_go;
        lbr_pc_r <= PC_EX;
    end

    // BL takes 4 cycles (TRM). The branch fires normally, then the pipe holds for one cycle
    // after the flush, so the target enters EX one cycle later. BLX (register) is a 16-bit
    // instruction and stays at 3 cycles.
    wire        bl_is32     = is_link & (cond_EX != 4'hF);
    wire        bl_first    = branch_EX & bl_is32;
    reg         bl_pend_r;
    reg         bl_gate;
    // The 4th cycle is the extra fetch slot of the 32-bit instruction. If EX already ran an
    // empty cycle (bubble, PC_EX == 0) right before the BL, beyond the two normal refill
    // bubbles of a redirect, that slot has been paid for and the gate is skipped. The
    // gate's own bubble does not count.
    reg  [1:0]  bl_rfl_cnt;
    reg         bl_stv_r;
    wire        ex_bubble   = (PC_EX == 32'h0);
    always @(posedge HCLK) begin
        if (~HRESETn | exc_flush | branch_EX | pop_go) begin
            // One of a POP {..,PC} return's refill bubbles falls inside pop_go and is never
            // counted, so only one more is owed after it.
            bl_rfl_cnt <= pop_go ? 2'd1 : 2'd2;
            bl_stv_r   <= 1'b0;
        end else if (ex_bubble) begin
            // A bubble left by assembling a spanning instruction is starvation, not refill,
            // even just after a redirect. It pays for the BL's 4th cycle.
            if (bl_rfl_cnt != 2'd0 & ~split32_waiting) bl_rfl_cnt <= bl_rfl_cnt - 2'd1;
            else if (~bl_gate)                         bl_stv_r   <= 1'b1;
        end else
            bl_stv_r <= 1'b0;
    end
    wire        bl_charge   = bl_first & ~bl_stv_r;
    // Known limitation: if the BL's target is itself a spanning 32-bit instruction that
    // takes the split32 fast path, the gate cannot catch it and the BL takes 3 cycles.
    // Compiled code does not normally do this, because functions start with a 16-bit
    // instruction.
    wire        bl_hit      = bl_pend_r & ~branch_EX & (PC_ID != 32'h0000FFFF)
                              & ~(split32_detect  & ~split32_fast)
                              & ~(split32_waiting & ~split32_here2);
    always @(posedge HCLK) begin
        if (~HRESETn | exc_flush) begin
            bl_pend_r <= 1'b0;
            bl_gate   <= 1'b0;
        end else begin
            bl_gate   <= bl_hit & ~bl_gate;
            bl_pend_r <= bl_charge ? 1'b1 :
                         ((bl_gate | bl_first) ? 1'b0 : bl_pend_r);
        end
    end

    // Asynchronous interrupts use the same entry sequence as synchronous exceptions, but
    // nothing freezes the pipeline for them, so PC_ID may be a wrong-path fetch or the
    // flush sentinel (0x0000FFFF). They are taken only at a valid instruction boundary.
    // int_pend_i is a level, so waiting does not lose the request.
    // A spanning instruction must reach EX first, because the split fetch wipes IFID even
    // while EX is held. The fixed hold of a system instruction must also finish, so that
    // the selected SP and the interrupt mask are stable when the exception samples them.
    // IFID can keep a consumed address until the next fetch arrives. That instruction has
    // already issued, so its PC must not be used as the ReturnAddress.
    wire        async_safe    = ~consumed_ID & ~split32_detect & ~split32_waiting & ~sys_hold
                              & ~branch_redir & ~pop_pc & ~pop_dly_r & ~bl_pend_r & (PC_ID != 32'h0000FFFF);
    // Synchronous causes and a WFI/WFE in EX know their own ReturnAddress() and do not
    // depend on ID holding a valid instruction (a spanning 32-bit instruction after an
    // SVC or WFI leaves the IFID flushed while the pipeline is held).
    wire        hint_in_ex    = (hint_EX == 2'b01) | (hint_EX == 2'b10);
    // A load/store in EX has not completed (the access is accepted by Data_Memory at the
    // same edge the exception would be), so an asynchronous exception waits for it,
    // except that an LDM/STM/PUSH/POP under way is abandoned and restarted.
    wire        dm_restart     = dm_restartable & ~sync_cond;
    assign      pop_ab         = int_pend_e & pop_pc & (memread_EX | memwrite_EX) & ~sync_cond & ~bus_fault & ~exc_flush;
    // An exception already pending when the EXC_RETURN word of a POP {..,PC} arrives
    // preempts the POP, as for BX below. The POP restarts later: registers already loaded
    // keep their values and SP is not written back. An exception first seen pending in that
    // cycle tail-chains instead.
    wire        pop_ret_take   = int_pend_e & dm_exc_o & excret_nib_mem_ok;
    assign      lsu_ab         = int_pend_e & (dm_restart | pop_ab) | pop_ret_take;
    wire        mem_in_ex      = memread_EX | memwrite_EX;
    // Dead cycle after a redirect: nothing in ID or EX, no split assembly, no access in
    // flight and no redirect this cycle. An interrupt can be taken here with ReturnAddress
    // = the redirect target. Without this window, a loop of BLs whose targets are spanning
    // 32-bit instructions would never accept one.
    wire        ex_empty       = (PC_EX == 32'h0) | (PC_EX == 32'h0000FFFF);
    wire        dead_win       = (PC_ID == 32'h0000FFFF) & ex_empty & ~split32_detect & ~split32_waiting
                               & ~branch_redir & ~pop_go & ~pop_pc & ~exc_PC_valid & ~ld_stall;
    // A newly pending exception is recognised one cycle after the NVIC raises it, so an IRQ
    // pended by a store to ISPR is taken after the second following instruction. Masking by
    // PRIMASK or priority drops it immediately.
    reg         int_pend_q;
    always @(posedge HCLK or negedge HRESETn)
        // The request that an entry is consuming does not carry over: an exception that
        // becomes pending in that cycle starts its own recognition delay.
        if (!HRESETn) int_pend_q <= 1'b0;
        else          int_pend_q <= int_pend_i & ~(exc_taken_o & (int_pend_num_i == exc_taken_num_o));
    wire        int_pend_e     = int_pend_i & int_pend_q;

    // A run of spanning instructions or back-to-back memory operations
    // can leave no ordinary async window. At an actual ID -> EX issue
    // boundary, allow the older instruction to retire but replace the next
    // one with a bubble. Save its start PC *before* split fetch clears ID.
    // NVIC eligibility and selection are stable from this falling edge
    // to the rising edge on which the exception unit accepts the request.
    reg        irq_cut_q;
    reg [31:0] irq_pc_q;
    // The LSU is requesting the bus but has no address slot this cycle. This is also true
    // while a granted single load waits out an extended data phase; dm_issued_r tells the
    // two cases apart.
    wire dm_unissued = (dm_read_req_i | dm_write_req_i) & ~ppb_dm_sel & ~dm_slot;
    // Interrupt latency does not depend on the instruction being executed. When an
    // interrupt is recognised, a load/store whose address phase has not been accepted yet
    // (or a multiple before its first beat) is abandoned: its request is withdrawn this
    // cycle and it becomes the ReturnAddress. An access already in its data phase, possibly
    // wait-stated, completes. PPB accesses always complete.
    reg         dm_issued_r;
    always @(posedge HCLK) begin
        if (~HRESETn | exc_flush | ~(dm_read_req_i | dm_write_req_i) | ppb_dm_sel | dm_ready_o)
            dm_issued_r <= 1'b0;
        else if (dm_grant)
            dm_issued_r <= 1'b1;
    end
    // A load whose EX slot has already been emptied by a load-use stall (the consumer waits
    // in ID) is abandoned the same way if its address phase has not been granted.
    wire        ld_wiped       = ~mem_in_ex & ((PC_EX == 32'h0) | (PC_EX == 32'h0000FFFF)) & dm_read_req_i &
                                 ld_stall & (PC_ID != 32'h0000FFFF);
    wire        abandon_mem    = int_pend_e & (mem_in_ex | ld_wiped) & (dm_read_req_i | dm_write_req_i) & ~ppb_ready & ~dm_restartable &
                                 ~dm_issued_r &
                                 ~sync_cond & ~bus_fault & ~hint_in_ex;
    wire irq_cut = int_pend_e & ~global_stall & ~haz_stall & ~dm_unissued & ~abandon_mem &
                   ~branch_redir & ~pop_go & ~pop_pc & ~exc_flush &
                   (PC_ID != 32'h0000FFFF) & ~consumed_ID &
                   (split32_fast | split32_here2 |
                    (mem_in_ex & ~split32_detect & ~split32_waiting) |
                    // EX is empty and a spanning instruction is still being assembled in
                    // ID. Cut at the falling edge, so the assembly cannot wipe its PC
                    // before the take samples it.
                    (ex_empty & (split32_detect | split32_waiting) & ~pop_dly_r & ~exc_PC_valid &
                     ~sync_cond & ~bus_fault & ~hint_in_ex));
    always @(negedge HCLK or negedge HRESETn) begin
        if (!HRESETn) begin
            irq_cut_q <= 1'b0;
            irq_pc_q  <= 32'd0;
        end else begin
            irq_cut_q <= irq_cut;
            if (irq_cut) irq_pc_q <= PC_ID_eff;
        end
    end

    // SVCall is taken with the same latency as an exception pended by a store to the NVIC,
    // one cycle later than the immediate synchronous take.
    wire        svc_wait       = svc_EX & (ex_dwell < 3'd3);
    // Extra delay before a fault in EX is taken, matched to the STM32F051: UDF, INVSTATE
    // and an XN fetch +1 cycle; a fetch that returned a bus error or an unaligned
    // load/store +2. Data bus errors and SVC escalation need none.
    wire        xn_pc          = (PC_EX[31:29] == 3'd2) | (PC_EX[31:29] >= 3'd5);
    // Without extra delay the take is at ex_dwell 2.
    wire        fault_wait     = (udf_EX & (ex_dwell < ((ffault_EX & ~xn_pc) ? 3'd4 : 3'd3))) |
                                 (align_fault & (ex_dwell < 3'd4));
    // Constant interrupt latency: an interrupt is taken a fixed time after it becomes
    // pending, so the take must not wait for any of these:
    //   * MRS, DSB or DMB in its last EX cycle with the refetch still under way: it
    //     completes, ReturnAddress = the next instruction (PC + 4);
    //   * MRS still in its hold: abandoned, ReturnAddress = the MRS;
    //   * EX empty while ID holds an instruction that cannot issue yet, either a BL target
    //     held by the BL gate or a spanning instruction whose second word has just arrived:
    //     ReturnAddress = that instruction. A spanning instruction already being assembled
    //     when the cycle starts is handled by irq_cut, which takes precedence.
    wire        mrs_EX     = sys_op & regwrite_EX;
    wire        msr_EX     = sys_op & ~regwrite_EX;
    wire        dsbdmb_EX  = (barrier_EX == 2'b01) | (barrier_EX == 2'b10);
    wire        zj_quiet   = ~branch_redir & ~pop_go & ~pop_pc & ~pop_dly_r & ~exc_PC_valid & ~ld_stall &
                             ~dm_unissued & ~sync_cond & ~bus_fault & ~hint_in_ex;
    wire        zj_sysfin  = int_pend_e & zj_quiet & (PC_ID == 32'h0000FFFF) & ~split32_detect & ~split32_waiting &
                             ((mrs_EX & ~sys_hold) | (msr_EX & (sys_dwell >= 4'd4)) |
                              (dsbdmb_EX & (~barrier_hold | (bar_ab_dwell >= 4'd2))));
    wire        zj_sysab   = int_pend_e & zj_quiet & mrs_EX & sys_hold & ~ex_first;
    wire        zj_idle    = int_pend_e & zj_quiet & ex_empty & (PC_ID != 32'h0000FFFF) & ~split32_detect &
                             ((bl_gate & ~split32_waiting) | split32_waiting);
    // MRS writes its destination only once it can no longer be abandoned: in its last cycle
    // or, when an interrupt is taken in that cycle, at the following falling edge. An
    // abandoned MRS leaves Rd unchanged.
    reg         mrs_fin_r;
    always @(posedge HCLK) begin
        if (~HRESETn) mrs_fin_r <= 1'b0;
        else          mrs_fin_r <= exc_taking & mrs_EX & ~sys_hold & (exc_ret_pc != PC_EX);
    end
    // MSR after its first cycle, DMB/DSB in their hold, and ISB in its hold or refetch
    // cycle are abandoned. A POP {PC} that has already redirected is complete, and the take
    // does not wait for the refill.
    wire        zj_quiet_b = ~pop_go & ~pop_pc & ~pop_dly_r & ~exc_PC_valid & ~ld_stall & ~dm_unissued &
                             ~sync_cond & ~bus_fault & ~hint_in_ex;
    // sys_dwell and bar_ab_dwell include the assembly bubble of a spanning instruction.
    // sys_dwell also includes the empty-ID trail. MSR completes in its 4th cycle; DMB and
    // ISB complete in their 3rd.
    wire        zj_msrab   = int_pend_e & zj_quiet & msr_EX & ~ex_first & (sys_dwell < 4'd4);
    wire        zj_barab   = int_pend_e & zj_quiet_b & ~ex_first & (barrier_EX != 2'b00) & (bar_ab_dwell < 4'd2) &
                             (barrier_hold | ((barrier_EX == 2'b11) & barrier_flush));
    wire        zj_pop     = int_pend_e & pop_go & ex_empty & ~ld_stall & ~sync_cond & ~bus_fault & ~exc_PC_valid;
    // An exception already pending when an exception-return BX is in EX preempts the BX,
    // with no recognition delay because the return would otherwise commit. One first seen
    // pending in that cycle holds the BX for one cycle (bx_hold) and is then taken.
    wire        bx_ret_take    = int_pend_e & b_exc_o & excret_nib_lr_ok;
    wire        bx_hold        = int_pend_i & ~int_pend_q & b_exc_o & excret_nib_lr_ok;
    wire        int_pend_gated = bx_ret_take | pop_ret_take | int_pend_e & ~svc_wait & ~fault_wait &
                                 (bus_fault | dm_restart | abandon_mem | zj_sysfin | zj_sysab | zj_idle |
                                  pop_ab | zj_msrab | zj_barab | zj_pop |
                                  (~dm_unissued & (irq_cut_q | sync_cond | hint_in_ex | dead_win | (async_safe & ~mem_in_ex))));
    // A bus error from the older access outranks an issue cut: the faulting
    // access, not the cut instruction, is the ReturnAddress().
    wire        ret_lbr       = dead_win & lbr_last_r & ~(bus_fault | irq_cut_q | abandon_mem | pop_ab |
                                  zj_barab | zj_msrab | zj_pop | zj_sysfin | zj_sysab | zj_idle |
                                  svc_EX | sync_fault | hint_in_ex | dm_restart);
    // ReturnAddress for each way an exception can be taken, highest priority first. An
    // exception-return BX that is preempted (bx_pre in Exception_Unit) returns to itself.
    wire [31:0] exc_ret_pc    = (b_exc_o & excret_nib_lr_ok) ? PC_EX :
                                pop_ret_take ? (mem_in_ex ? PC_EX : dm_pc) : // POP {..,PC} preempted at its EXC_RETURN word
                                bus_fault  ? dm_pc :              // HardFault (bus error): the access
                                irq_cut_q  ? irq_pc_q :
                                abandon_mem ? (mem_in_ex ? PC_EX : dm_pc) : // abandoned single access
                                pop_ab     ? PC_EX :              // POP {PC} abandoned at its PC word
                                zj_barab   ? PC_EX :              // barrier abandoned in its hold
                                zj_msrab   ? PC_EX :              // MSR abandoned
                                zj_pop     ? pop_go_tgt :         // POP {PC} complete, refill pending
                                zj_sysfin  ? (PC_EX + 32'd4) :    // MRS/DSB/DMB completing
                                zj_sysab   ? PC_EX :              // MRS abandoned in its hold
                                zj_idle    ? PC_ID_eff :          // instruction not yet issued
                                svc_EX     ? (PC_EX + 32'd2) :   // SVCall: NextInstrAddr
                                sync_fault ? PC_EX :              // HardFault (sync): ThisInstrAddr
                                hint_in_ex ? (PC_EX + 32'd2) :   // woken WFI/WFE completes
                                dm_restart ? dm_pc :              // abandoned multiple: restart it
                                dead_win   ? (lbr_last_r ? lbr_pc_r : s32_tgt_v ? s32_tgt_r : redir_tgt_r) :
                                             PC_ID;               // async: next instruction

    assign PC_in = exc_PC_valid ? exc_PC_target :
                   pop_go       ? pop_go_tgt    :
                   branch_redir ? PC_Branch_r   :
                   split32_fast    ? (PC_ID + 32'd4) :  // -> word2 high half (next instr)
                   split32_detect  ? s32_redir_addr :   // slow path: redirect to 2nd word
                   // Once the second word reaches ID the 32-bit instruction issues, so the
                   // PC jumps past it. PC_IF is held at the second word during the wait;
                   // without this step the second halfword would be decoded again as a
                   // separate 16-bit instruction.
                   split32_here2   ? (split32_pc + 32'd4) :
                   split32_waiting ? PC_IF          :   // hold there until it arrives
                   // A load-use stall holds ID, so the fetch PC must hold too. Otherwise
                   // IFID would reload one halfword past the instruction waiting in ID and
                   // skip it.
                   (if_ready & ~global_stall & ~haz_stall) ? PC_IF + instr_step :
                                                PC_IF;

    // A 32-bit instruction advances the fetch by 4 only when it is word-aligned. Spanning
    // ones are handled by the split32 redirect. The check must not look at the high
    // halfword: during a stall Instr_IF can be a word ahead of PC_IF, and a false match
    // would skip a 16-bit instruction.
    assign instr_step  = (~PC_IF[1] & (instr_check == 5'b11101))     ? 3'b100 :
                         (~PC_IF[1] & (instr_check[4:1] == 4'b1111)) ? 3'b100 : 3'b010;
    assign instr_check = Instr_IF[15:11];

    program_counter PC(HCLK, HRESETn, PC_in, PC_IF);

    // DDI0419E A5.1.2: explicit PC reads keep bit 1. Only ADR and
    // LDR (literal) use Align(PC,4), decoded here as Rn=PC plus immediate.
    wire [31:0] pc_plus4_id = PC_ID_eff + 32'd4;
    wire [31:0] r15_read = (ALU_src_ID && Rn == 4'hF)
                         ? {pc_plus4_id[31:2], 2'b00} : pc_plus4_id;

    // Spanning 32-bit instructions ("split32").
    // A 32-bit instruction that starts in the high halfword of a fetched word has its
    // second halfword in the low half of the next word. When the first half is detected in
    // ID:
    //   * fast path: if the next word has already been fetched, combine and issue at once;
    //   * slow path: latch the first half, redirect the fetch to the second word, wait
    //     until IFID presents it, then assemble and issue.
    // Waiting for the word itself, rather than for a fixed number of cycles, keeps this
    // correct whatever stall came before. Word-aligned 32-bit instructions never enter this
    // path.
    reg        split32_waiting;
    reg [15:0] split32_hi;
    reg [31:0] split32_pc;
    wire is32_hi = (Instr_ID[31:27] == 5'b11101) | (Instr_ID[31:28] == 4'b1111);
    wire        id_valid_s32 = (PC_ID != 32'h0000FFFF);
    wire        is32_first   = PC_ID[1] & is32_hi & id_valid_s32
                               & ~branch_redir & ~exc_flush;
    wire [31:0] s32_word2    = (split32_pc & 32'hFFFFFFFC) + 32'd4;
    wire        split32_detect = ~split32_waiting & is32_first;             // enter assembly
    wire        s32_word2_prefetched = (PC_IF == ((PC_ID & 32'hFFFFFFFC) + 32'd4))
                                        & if_word_valid;   // Instr_IF really holds word2
    // Deliberately not gated on haz_stall: haz_stall is decoded from dec_instr, which
    // depends on split32_fast, so that would be a combinational loop. It is not needed
    // either, because 32-bit instructions never raise a load-use hazard here. ld_stall is
    // safe, because it comes from registered inputs.
    wire        split32_fast = split32_detect & s32_word2_prefetched & ~ld_stall;
    wire        split32_here2  = split32_waiting & id_valid_s32
                                 & ({PC_ID[31:2], 2'b00} == s32_word2);     // 2nd word in ID
    always @(negedge HCLK or negedge HRESETn) begin
        if (!HRESETn) begin
            split32_waiting <= 1'b0;
            split32_hi      <= 16'b0;
            split32_pc      <= 32'b0;
        end else begin
            // Any redirect (branch, PC load, exception entry or return) abandons a partly
            // assembled instruction. Otherwise the fetch would wait forever for its second
            // word.
            if (exc_flush | branch_redir | pop_go) begin
                split32_waiting <= 1'b0;
            end else if (split32_detect & ~split32_fast) begin
                split32_hi      <= Instr_ID[31:16];
                split32_pc      <= PC_ID;
                split32_waiting <= 1'b1;
            end else if (split32_here2) begin
                split32_waiting <= 1'b0;
            end
        end
    end
    wire        split32_pending = split32_waiting;
    // Fetch redirect target = the second word (computed from live PC_ID before latch).
    wire [31:0] s32_redir_addr = (PC_ID & 32'hFFFFFFFC) + 32'd4;
    // Assembled instruction issues only on the cycle the second word is in ID.
    wire [31:0] dec_instr = split32_fast  ? {Instr_IF[15:0], Instr_ID[31:16]} :
                           split32_here2 ? {Instr_ID[15:0], split32_hi}     : Instr_ID;
    wire        dec_half  = (split32_pending | split32_fast) ? 1'b0 : PC_ID[1];
    wire [31:0] PC_ID_eff = split32_pending ? split32_pc : PC_ID;


    AHB_Arbitration ARB(
        .clk(HCLK), .rst_n(HRESETn),

        .if_PC_i(PC_IF),
        .branch_addr_i(exc_PC_valid ? exc_PC_target : pop_go ? pop_go_tgt : split32_detect ? s32_redir_addr : PC_Branch_r),
        .if_read_req_i(branch_redir | pop_go | exc_PC_valid | split32_detect | ~global_stall),
        .fetch(PC_IF[1]),
        .branch(branch_redir | pop_go | exc_PC_valid | split32_detect),
        .branch_seq_i(exc_PC_valid & ipsr_we),   // exception entry or return redirect
        .if_data_o(Instr_IF),
        .if_ready_o(if_ready),
        .if_word_valid_o(if_word_valid),
        .if_word_fault_o(if_word_fault),
        .if_stall_o(if_stall),

        .dm_addr_i(dm_addr_i),
        .dm_data_i(dm_wdata_bus),
        // Once the exception unit has left S_IDLE the pipeline is frozen. A load/store
        // request still presented by the LSU belongs to an abandoned or already completed
        // instruction and must not reach the bus, where it could overwrite the exception
        // frame.
        .dm_read_req_i(dm_read_req_i & ~ppb_dm_sel & ~exc_busy & ~(abandon_mem & exc_taking)),
        .dm_write_req_i(dm_write_req_i & ~ppb_dm_sel & ~exc_busy & ~(abandon_mem & exc_taking)),
        .dm_size_i(dm_size_i),
        .dm_data_o(dm_data_o),
        .dm_ready_o(dm_ready_o),
        .dm_grant_o(dm_grant),
        .dm_slot_o(dm_slot),

        .ahb_data_i(rdata_i),
        .ahb_ready_i(ready_i),
        .ahb_error_i(error_i),
        .dm_error_o(dm_bus_error),
        .exc_error_o(exc_bus_error),
        .ahb_addr_o(addr_o),
        .ahb_size_o(size_o),
        .ahb_write_req_o(write_req_o),
        .ahb_read_req_o(read_req_o),
        .ahb_data_o(wdata_o),

        .exc_addr_i(exc_addr),
        .exc_data_i(exc_wdata),
        .exc_read_req_i(exc_read_req),
        .exc_write_req_i(exc_write_req),
        .exc_size_i(exc_size),
        .exc_ready_o(exc_ready),
        .exc_grant_o(exc_grant),
        .exc_data_o(exc_rdata)
    );

    IFID IFIDbuffer(HCLK,
                    (if_ready & ~global_stall & ~haz_stall),
                    ~global_stall & ~haz_stall,
                    branch_redir | pop_go | ~HRESETn | exc_flush | split32_detect | split32_here2,
                    PC_IF, Instr_IF,
                    consumed_ID, PC_ID, Instr_ID, if_word_fault, id_word_fault);

    //////////////////////////////////////////////
    // Instruction Decode stage
    //////////////////////////////////////////////

    // EPSR.T == 0: every instruction executes as UNDEFINED, so the first instruction after
    // an interworking branch to an even address takes the INVSTATE HardFault, with that
    // instruction's address stacked (DDI0419E A2.3.1).
    // A fetch fault on either word of a spanning instruction poisons the whole instruction.
    // Poisoning the second halfword alone is not enough: 0xDE00 can complete a legal BL.
    wire split_fault = (split32_fast && if_word_fault) || (split32_here2 && id_word_fault);
    // This UDF comes from a faulted fetch (bus error or XN), not from a real UDF or EPSR.T
    // = 0. Carried to EX, where it selects the fault timing above.
    wire ffault_ID = udf_ID & (id_word_fault | split_fault);
    always @(negedge HCLK) begin
        if (idex_wipe)          ffault_EX <= 1'b0;
        else if (~global_stall) ffault_EX <= ffault_ID;
    end
    wire [31:0] dec_instr_t = ((T_v | ~id_valid_s32) && !split_fault) ? dec_instr : 32'hDE00DE00;
    Instr_decode decoder(dec_half, dec_instr_t, Instruction, Imm_ID, Rd_ID, Rn, Rm, cond_ID,
                         ALU_op_ID, size_ID, type_ID, barrier_ID, ALU_src_ID, flags_ID,
                         memread_ID, memwrite_ID, regwrite_ID, wd_src_ID, branchC_ID,
                         move_ID, sign_ID, extend_ID, reverse_ID, sr_ID, cps_ID, svc_ID, bkpt_ID, awpc_ID, udf_ID, hint_ID);

    // An interrupt can hold a finished ALU operation in EX during stacking, after the carry
    // flag may have changed. Its register and flags are therefore written together, only on
    // the first falling edge. Loads use their own completion strobes.
    Register_File reg_file(
        .clk(HCLK),
        // An MRS frozen in EX by an exception entry must not write again: it would re-read
        // MSP or PSP while stacking changes it.
        .we_WB(ld_en_g | (regwrite_EX & ~memread_EX & (sys_op ? (~sys_hold & (~exc_busy | mrs_fin_r)) :
                                                   (ex_first | (sr_EX & ~exc_busy))))),
        .wd_WB(wd_WB),
        .PC_in(r15_read),
        .Rd_WB(ld_en_g ? MEMRd : Rd_EX),
        .Rn(Rn),
        .Rm(Rm),
        .Rt(Rd_ID),
        .Rmulti(MEMRm),
        .Rn_o(Rn_ID),
        .Rm_o(Rm_ID),
        .Rt_o(Rt_ID),
        .Rmulti_o(Rmulti_ID),
        .we_exc(rf_we_exc),
        .Rd_exc(rf_addr_exc),
        .wd_exc(rf_wdata_exc),
        .exc_sp_psp(exc_sp_psp_w),
        .spsel(CONTROL_v[1]),
        .ipsr(IPSR_o),
        .R0(R0_v), .R1(R1_v), .R2(R2_v), .R3(R3_v),
        .R12(R12_v), .SP(SP_v), .LR(LR_v),
        .msr_msp_we(msr_msp_we), .msr_psp_we(msr_psp_we), .msr_sp_d({Rn_EX[31:2], 2'b00}),
        .dm_sp_we(dm_sp_we_g), .dm_sp_d(dm_sp_data), .dm_wb_reg(dm_base_reg),
        .MSP_o(MSP_v), .PSP_o(PSP_v),
        .rst_n(HRESETn)
    );


    AGU agu(ALU_src_ID, (|type_ID), Rn_ID, Rm_ID, Imm_ID, Addr_ID);

    // A misaligned load is never issued (it faults), so it produces no load-use hazard;
    // otherwise the hazard bubble would wipe the faulting load out of EX.
    Hazard_Det hazard_det_unit(memread_EX & ~align_fault, Rd_EX, type_EX, Imm_EX[8:0], Rn, Rm, haz_stall);

        // IDEX_wipe overrides IDEX's enable. Assembling a spanning instruction must not
        // wipe EX while the memory unit is busy (ld_stall), because a PUSH or STM still
        // running there needs its control signals.
    assign idex_wipe = irq_cut|~HRESETn|haz_stall|branch_redir|(((split32_detect & ~split32_fast)|(split32_waiting & ~split32_here2)) & ~ld_stall)|pop_go|exc_flush;
    IDEX IDEXbuffer(HCLK, ~global_stall, idex_wipe,
        PC_ID_eff, Rd_ID, Rn_ID, Rm_ID, Rt_ID, Imm_ID, Addr_ID,
        ALU_op_ID, cond_ID, size_ID, type_ID, barrier_ID,
        ALU_src_ID, memread_ID, memwrite_ID, regwrite_ID, wd_src_ID,
        branchC_ID, move_ID, flags_ID, sign_ID, extend_ID, reverse_ID, sr_ID, cps_ID, svc_ID, bkpt_ID, udf_ID, awpc_ID, hint_ID,
        PC_EX, Rd_EX, Rn_EX, Rm_EX, Rt_EX, Imm_EX, Addr_EX,
        ALU_op_EX, cond_EX, size_EX, type_EX, barrier_EX,
        ALU_src_EX, memread_EX, memwrite_EX, regwrite_EX, wd_src_EX,
        branchC_EX, move_EX, flags_EX, sign_EX, extend_EX, reverse_EX, sr_EX, cps_EX, svc_EX, bkpt_EX, udf_EX, awpc_EX, hint_EX);

    //////////////////////////////////////////////
    // Execution stage
    //////////////////////////////////////////////

    Extender EXT(HCLK, sign_EX, size_EX[0], Rm_EX[15:0], EXTdata);
    Reverser REV(HCLK, reverse_EX, sign_EX, size_EX[1], Rm_EX, REVdata);

    Barrier_Unit BU(HCLK, HRESETn, barrier_EX, (bar_dwell > 4'd7) ? 3'd7 : bar_dwell[2:0], barrier_hold, barrier_flush);

    arthALU ALU(HCLK, ALU_op_EX, move_EX ? 32'b0 : Rn_EX,
                ALU_src_EX ? Imm_EX : Rm_EX, flags_EX, move_EX, APSR[31:28],
                ALUdata, N, Z, C, V, flags_next);

    Special_Register_File SR(
        .HCLK(HCLK), .HRESETn(HRESETn),
        .flags_EX(flags_EX & ex_first),
        .flags(flags_next),
        .sr_op(sr_EX),
        .mrs(regwrite_EX),
        .ipsr_we(ipsr_we),
        .ipsr_data(ipsr_wdata_hw),
        .apsr_we(apsr_we),
        .apsr_data(apsr_wdata_hw),
        .SYSm(Imm_EX[7:0]),
        .wdata(cps_EX ? {31'b0, Imm_EX[8]} : Rn_EX),
        .msp_i(MSP_v),
        .psp_i(PSP_v),
        .spsel_we(spsel_we_exc),
        .spsel_d(spsel_d_exc),
        .t_we(t_we_exc | t_we_br),
        .t_d(t_we_exc ? t_d_exc : t_d_br),
        .rdata_o(SRdata),
        .APSR_o(APSR),
        .PRIMASK_o(PRIMASK_o),
        .IPSR_o(IPSR_o),
        .CONTROL_o(CONTROL_v),
        .T_o(T_v)
    );

    // Interworking branches set EPSR.T from bit[0] of the target: BX/BLX (cond 0xF in
    // this decode) and PC loads (POP/LDM).
    wire t_we_br = (branch_EX & (&cond_EX) & ~(|awpc_EX)) | (pop_pc_load & ~pop_ab);
    wire t_d_br  = pop_pc_load ? MEMdata[0] : Rm_EX[0];

    Branch_Unit Branch(branchC_EX, awpc_EX, cond_EX, PC_EX, Imm_EX, Rm_EX, N, Z, C, V,
                       (|IPSR_o), is_link,
                       branch_EX, PC_Branch, b_exc_o, bx_fault);

    Data_Memory DataMem(HCLK, HRESETn,
        Addr_EX,
        |type_EX ? Rmulti_ID : Rt_EX,
        Rd_EX, size_EX, sign_EX,
        memread_EX & ~align_fault & ~bus_fault_r, memwrite_EX & ~align_fault & ~bus_fault_r, 1'b1,
        type_EX, Imm_EX[8:0],
        ppb_dm_sel ? ppb_rdata_i : dm_data_o, ppb_dm_sel ? ppb_ready : dm_ready_o,
        dm_addr_i, dm_wdata_i, dm_read_req_i, dm_write_req_i, dm_size_i,
        MEMdata, MEMRd, MEMRm, ld_en, ld_stall, dm_exc_o, dm_sp_we, dm_sp_data, dm_base_reg,
        exc_flush | exc_quiet | (exc_taking & (dm_restart | abandon_mem | pop_ab)), dm_grant,
        (|IPSR_o), dm_bus_error, dm_restartable, PC_EX, dm_pc);

    // BL / BLX write the return address (next instruction | Thumb bit) to LR.
    // The decode marks Rd=LR with regwrite+branchC but does not produce the
    // link value, so compute it explicitly here. Width is 4 for the 32-bit BL
    // (cond 0xE) and 2 for the 16-bit BLX (cond 0xF).
    wire        is_link  = branchC_EX & regwrite_EX & (Rd_EX == 4'hE);
    // A call that redirected in the previous cycle can still be abandoned and retried, so
    // the LR value it replaced is kept. A retried BLX LR would otherwise use the new link
    // value as its target.
    reg [31:0] prior_lr_r;
    reg last_link_r, replay_branch_r, replay_link_r;
    always @(negedge HCLK)
        if (is_link && ex_first && !exc_busy)
            prior_lr_r <= LR_v;

    always @(posedge HCLK) begin
        if (!HRESETn || exc_flush) begin
            last_link_r     <= 1'b0;
            replay_branch_r <= 1'b0;
            replay_link_r   <= 1'b0;
        end else begin
            last_link_r <= is_link;
            // Only when the return-address mux really picks the abandoned branch:
            // higher-priority sources can win while dead_win is set.
            if (exc_taking) begin
                replay_branch_r <= ret_lbr;
                replay_link_r   <= ret_lbr && last_link_r;
            end
        end
    end
    // A retried branch was a valid Thumb instruction. Its destination's
    // state bit takes effect only once the branch actually completes.
    wire [31:0] link_val = (PC_EX + (cond_EX == 4'hF ? 32'd2 : 32'd4)) | 32'd1;

    assign wd_WB = is_link               ? link_val :
                   (sr_EX & regwrite_EX) ? SRdata :
                   (wd_src_EX || ld_en)  ? MEMdata :
                   extend_EX  ? EXTdata :
                   reverse_EX ? REVdata :
                                ALUdata;

    Exception_Unit EXC(
        .clk(HCLK), .rst_n(HRESETn),

        .int_pend_i(int_pend_gated),
        .late_pending_i(int_pend_i),
        .int_pend_num_i(int_pend_num_i),
        .exc_taken_o(exc_taken_o),
        .exc_taken_num_o(exc_taken_num_o),
        .exc_return_o(exc_return_o),
        .exc_return_num_o(exc_return_num_o),

        .branch_exc_in(b_exc_o & excret_nib_lr_ok),
        .bx_hold_i(bx_hold),
        .pend_fresh_i(int_pend_i & ~int_pend_q),
        .ldm_exc_in(dm_exc_o & excret_nib_mem_ok),
        .IPSR_i(IPSR_o),
        .return_PC_i(exc_ret_pc),
        .late_berr_i(dm_berr),
        .late_berr_pc_i(dm_pc),
        .APSR_i(APSR),
        .R0_i(R0_v), .R1_i(R1_v), .R2_i(R2_v),
        .R3_i(R3_v), .R12_i(R12_v), .LR_i(replay_link_r ? prior_lr_r : LR_v),
        .SP_i(SP_v),
        .spsel_i(CONTROL_v[1]),
        .psp_i(PSP_v),
        .exc_return_val_i(dm_exc_o ? MEMdata : Rm_EX),   // BX operand register, not always LR
        .t_i(T_v | replay_branch_r),
        .int_pend_ret_i(int_pend_ret_i),
        .sleeponexit_i(SLEEPONEXIT_i),
        .wfi_wake_i(wfi_wake_i),

        .exc_active_o(exc_active),
        .exc_flush_o(exc_flush),
        .exc_PC_valid_o(exc_PC_valid),
        .exc_PC_target_o(exc_PC_target),

        .rf_we_o(rf_we_exc),
        .rf_addr_o(rf_addr_exc),
        .rf_wdata_o(rf_wdata_exc),
        .exc_sp_psp_o(exc_sp_psp_w),

        .ipsr_we_o(ipsr_we),
        .ipsr_wdata_o(ipsr_wdata_hw),
        .spsel_we_o(spsel_we_exc),
        .spsel_d_o(spsel_d_exc),
        .t_we_o(t_we_exc),
        .t_d_o(t_d_exc),
        .event_o(exc_event),
        .sleeping_o(exc_sleeping),
        .taking_o(exc_taking),
        .quiet_o(exc_quiet),
        .busy_o(exc_busy),
        .apsr_we_o(apsr_we),
        .apsr_wdata_o(apsr_wdata_hw),

        .exc_read_req_o(exc_read_req),
        .exc_write_req_o(exc_write_req),
        .exc_size_o(exc_size),
        .exc_addr_o(exc_addr),
        .exc_wdata_o(exc_wdata),
        .exc_rdata_i(exc_rdata),
        .exc_ready_i(exc_ready),
        .exc_grant_i(exc_grant),
        .exc_error_i(exc_bus_error),
        .lock_req_i(lock_req),
        .lockup_o(exc_lockup),
        .neg_pri_o(exc_neg_pri),
        .derived_hf_o(exc_derived_hf)
    );


    assign core_halted_o = 1'b0;   // no debug halt is implemented
    assign ppb_addr_o  = dm_addr_i;
    assign ppb_wdata_o = dm_wdata_i;
    assign ppb_wr_o    = dm_write_req_i & (dm_addr_i[31:12] == 20'hE000E) & ppb_wait & ~exc_busy & ~(abandon_mem & exc_taking);
    assign ppb_rd_o    = ld_en          & (dm_addr_i[31:12] == 20'hE000E); // strobe at load completion

endmodule
