`timescale 1ns / 1ps
// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2025-2026 Dylan Thornburg and Bryce Kelly
//
// This file is part of the Open-Source ARM Cortex-M0 project.
// Licensed under the GNU General Public License v3.0 or later.
// See the LICENSE file at the root of this repository.
//////////////////////////////////////////////////////////////////////////////////
// Module Name: AHB_Arbitration
// Description: Arbitrates instruction fetch against data access on the single
// AHB-Lite master port, and handles branch redirects.
//////////////////////////////////////////////////////////////////////////////////


module AHB_Arbitration(
    input clk,
    input rst_n,

    input [31:0] if_PC_i, branch_addr_i,
    input if_read_req_i,
    input fetch, branch,
    input branch_seq_i,   // this redirect's fetch is followed straight by the next word (no idle slot)
    output reg [31:0] if_data_o,
    output reg if_ready_o, if_stall_o,
    output     if_word_fault_o,   // Fault belongs to the returned word only
    output     if_word_valid_o,   // Instr in if_data_o is the valid fetched word for if_PC_i

    input [31:0] dm_addr_i,  dm_data_i,
    input dm_read_req_i, dm_write_req_i,
    input [1:0] dm_size_i,
    output reg [31:0] dm_data_o,
    output reg dm_ready_o,
    output dm_grant_o,             // dm_addr_i is being issued as an AHB ADDRESS phase this cycle
    output dm_slot_o,              // a load/store request presented now would be granted (no next_state dependence)
    output reg dm_error_o,         // data access terminated by a bus error

    input [31:0] ahb_data_i,
    input ahb_ready_i,
    input ahb_error_i,             // AHB error response (HRESP=ERROR) from master
    output reg [31:0] ahb_addr_o,
    output reg [1:0] ahb_size_o,
    output reg ahb_write_req_o, ahb_read_req_o,
    output [31:0] ahb_data_o,


    input  [31:0] exc_addr_i, exc_data_i,
    input  exc_read_req_i, exc_write_req_i,
    input  [1:0] exc_size_i,
    output reg exc_ready_o,
    output exc_grant_o,            // exc_addr_i is being issued as an AHB ADDRESS phase this cycle
    output reg exc_error_o,        // exception-unit access terminated by a bus error
    output reg [31:0] exc_data_o
    );

    parameter [2:0] IDLE = 3'b000, DM = 3'b001, IF = 3'b010, EXC = 3'b011, BRANCH = 3'b100;
    reg [2:0] curr_state, next_state;

    reg data_phase_if_r, data_phase_dm_r, data_write_r, data_phase_exc_r, data_write_exc_r;
    reg [31:0] if_data_held, if_addr_held, addr_bus;
    // AHB is pipelined: addr_bus is the address in the address phase, and its data arrives
    // one transfer later. addr_dp follows addr_bus into the data phase.
    reg [31:0] addr_dp;
    reg if_data_valid, bus_valid;
    reg if_fault_held;   // the held word is a fetch fault (ERROR or XN): poison + tag
    wire bus_word;       // the fetch data phase for if_PC_i completes now (defined below)
    // The word being fetched is already held as a fault: until the PC leaves it or a
    // redirect clears it, a later read of it (OKAY or not) is still that faulted word.
    wire fault_sticky = if_data_valid & if_fault_held & (if_addr_held[31:2] == addr_bus[31:2]);
    reg fresh_fetch;   // set by a branch; suppresses the prefetch increment so the
                       // first fetch after a redirect grabs the target's OWN word
                       // (fetch = PC[1] otherwise prefetches the next word, which is
                       // wrong when the target lands on a high halfword)

    // The bus can take a new address phase only when no data phase is outstanding (arbiter
    // IDLE) or the outstanding one completes this cycle. A redirect that arrives while a
    // data phase is stalled is held in br_pend_r until the bus frees.
    // Instruction reads are never issued to the execute-never (XN) regions, even on a
    // speculative path (DDI0419E B3-1). The fetch completes locally as a fault, which only
    // a matching PC can consume.
    function fetch_xn;
        input [2:0] region;
        begin
            fetch_xn = (region == 3'd2) || (region >= 3'd5);
        end
    endfunction
    wire xn_response = ((curr_state == IF) || (curr_state == BRANCH)) && fetch_xn(addr_bus[31:29]);
    wire phase_done = ahb_ready_i | ahb_error_i | xn_response;
    wire bus_free = (curr_state == IDLE) | phase_done;
    reg br_pend_r;
    reg [31:0] br_tgt_r;
    reg br_seq_r;      // the outstanding BRANCH fetch came from an exception return
    wire br_any = branch | br_pend_r;
    wire [31:0] br_tgt = branch ? branch_addr_i : br_tgt_r;

    wire [4:0] instr_check_local = if_PC_i[1] ? if_data_o[31:27] : if_data_o[15:11];
    wire is_32bit_local = (instr_check_local == 5'b11101) || (instr_check_local[4:1] == 4'b1111);

    always @ (posedge clk) begin
        if(!rst_n) begin
            curr_state <= IDLE;
            data_phase_if_r <= 1'b0;
            data_phase_dm_r <= 1'b0;
            data_write_r <= 1'b0;
            data_phase_exc_r <= 1'b0;
            data_write_exc_r <= 1'b0;
            if_data_held  <= 32'b0;
            if_addr_held <= 32'b0;
            if_data_valid <= 1'b0;
            if_fault_held <= 1'b0;
            if_stall_o <= 1'b0;
            addr_bus <= 32'b0;
            addr_dp  <= 32'b0;
            bus_valid <= 1'b0;
            fresh_fetch <= 1'b0;
            br_pend_r <= 1'b0;
            br_tgt_r <= 32'b0;
            br_seq_r <= 1'b0;
        end
        else begin
            curr_state <= next_state;
            if (branch & ~bus_free) begin
                br_pend_r <= 1'b1;
                br_tgt_r  <= branch_addr_i;
            end else if (bus_free)
                br_pend_r <= 1'b0;
            data_phase_if_r <= (next_state == IF);
            data_phase_dm_r <= (next_state == DM);
            data_write_r <= dm_write_req_i & (next_state == DM);
            data_phase_exc_r <= (next_state == EXC);
            data_write_exc_r <= exc_write_req_i & (next_state == EXC);
            if_stall_o <= fetch && ~if_ready_o;

            if ((next_state == IF || next_state == BRANCH) && bus_free) begin
                addr_bus <= ahb_addr_o;
                bus_valid <= 1'b1;
            end
            addr_dp <= addr_bus;   // address phase -> data phase

            if (branch)
                br_seq_r <= branch_seq_i;
            if (branch)
                fresh_fetch <= 1'b1;
            else if (next_state == IF)
                fresh_fetch <= 1'b0;

            // Flush on the redirect pulse only, not for the whole time the redirect waits
            // for the bus.
            if (branch) begin
                if_data_valid <= 1'b0;
                if_addr_held  <= 32'b0;
                if_fault_held <= 1'b0;
            end
            // Only a completed fetch that still matches the PC can refill.
            else if ((curr_state == IF || curr_state == BRANCH) && ahb_ready_i && !xn_response && bus_valid
                     && (addr_bus[31:2] == if_PC_i[31:2]) && !fault_sticky) begin
                if_data_held  <= ahb_data_i;
                // Tag the word with addr_bus, the address this data phase actually
                // belongs to. ahb_addr_o would be wrong here: it already holds the NEXT
                // transfer's address, so a load or store preempting a fetch would tag
                // the instruction word with a data address.
                if_addr_held <= addr_bus;
                if_data_valid <= 1'b1;
                if_fault_held <= 1'b0;
            end
            // A faulted fetch is held like any other word, as poison with its fault tag, so
            // a stall cannot turn it into a second read of the same word. A late ERROR from
            // the old stream must not stick to the redirect target, even when both are the
            // same word.
            else if (bus_word & (ahb_error_i | xn_response) & !fault_sticky & !br_pend_r) begin
                if_data_held  <= 32'hDE00DE00;
                if_addr_held  <= addr_bus;
                if_data_valid <= 1'b1;
                if_fault_held <= 1'b1;
            end
            else if (({if_PC_i[31:2], 2'b00} != {if_addr_held[31:2], 2'b00}))
                if_data_valid <= 1'b0;
        end
    end

    always @(*)begin
        // Hold the current state unless an arm below says otherwise. Every wait
        // condition in DM/IF/EXC/BRANCH relies on this: without an explicit default
        // the state vector is incompletely assigned and synthesis infers level
        // latches on it, which wrecks static timing analysis.
        next_state = curr_state;
        case (curr_state)
            IDLE: begin
                if(br_any) next_state = BRANCH;
                else if (exc_read_req_i || exc_write_req_i)
                    next_state = EXC;
                else if(dm_read_req_i || dm_write_req_i)
                    next_state = DM;
                else if (if_read_req_i)
                    next_state = IF;
                else next_state = IDLE;
            end
            DM: begin
                if(br_any & bus_free) next_state = BRANCH;
                else if(phase_done) begin
                    if (exc_read_req_i || exc_write_req_i)
                        next_state = EXC;
                    else if(dm_read_req_i || dm_write_req_i)
                        next_state = DM;
                    else if (if_read_req_i)
                        next_state = IF;
                    else next_state = IDLE;
                end
            end
            IF: begin
                if(br_any & bus_free) next_state = BRANCH;
                else if(phase_done) begin
                    if (exc_read_req_i || exc_write_req_i)
                        next_state = EXC;
                    else if(dm_read_req_i || dm_write_req_i)
                        next_state = DM;
                    else if (if_read_req_i)
                        next_state = IF;
                    else next_state = IDLE;
                end
            end
            EXC: begin
                if(br_any & bus_free) next_state = BRANCH;
                else if(phase_done) begin
                    if (exc_read_req_i || exc_write_req_i)
                        next_state = EXC;
                    else if(dm_read_req_i || dm_write_req_i)
                        next_state = DM;
                    else if (if_read_req_i)
                        next_state = IF;
                    else next_state = IDLE;
                end
            end
            BRANCH: begin
                // A redirect that arrives in the cycle the BRANCH fetch completes is not
                // issued again here. Only the split32 second-word redirect can arrive this
                // early, and the core's split assembly recovers it through the sequential
                // fetch. A redirect that arrived during a stalled BRANCH fetch is pending
                // and is issued now.
                if (br_any & bus_free & ~branch) next_state = BRANCH;
                else if (phase_done) begin
                    if (exc_read_req_i || exc_write_req_i)
                        next_state = EXC;
                    else if(dm_read_req_i || dm_write_req_i)
                        next_state = DM;
                    // After an ordinary redirect the bus idles for one cycle before the
                    // next sequential fetch. After an exception entry or return it does
                    // not.
                    else if (if_read_req_i)
                        next_state = br_seq_r ? IF : IDLE;
                    else next_state = IDLE;
                end
            end
            default: next_state = IDLE;
        endcase
    end
    assign ahb_data_o = (next_state == DM) ? dm_data_i : exc_data_i;
    // Address-phase grant for the load/store sequencer: dm_addr_i is being latched by
    // ahb_main as a new NONSEQ address phase. next_state also holds DM through a wait
    // state, hence the bus_free term. A pipelined multi-register stream must advance on
    // this signal. dm_ready_o marks the data phase one transfer later, and advancing on it
    // would repeat the first address.
    assign dm_grant_o = (next_state == DM) &&
                        bus_free;
    // Same answer as dm_grant_o whenever the LSU requests, but computed only from
    // registered state, the bus status and the higher-priority requesters, so the
    // core can use it in the exception-take decision without a combinational loop
    // through if_read_req (global_stall) and next_state.
    wire br_issue = br_any & ~((curr_state == BRANCH) & branch);   // mirrors the BRANCH-state rule
    assign dm_slot_o = bus_free & ~br_issue & ~(exc_read_req_i | exc_write_req_i);
    assign exc_grant_o = (next_state == EXC) &&
                         bus_free;
    always @(*) begin
        ahb_addr_o = 32'b0;
        ahb_size_o = 2'b10;
        ahb_write_req_o = 1'b0;
        ahb_read_req_o = 1'b0;


        case(next_state)
            IDLE: begin
                ahb_addr_o = dm_addr_i;
                ahb_size_o = dm_size_i;
                // No transfer is issued in this state. Driving the write request here would
                // make ahb_main start one address phase now and a second one when the
                // arbiter enters DM, and a peripheral would see the write twice.
                ahb_write_req_o = 1'b0;
            end
            DM: begin
                ahb_addr_o = dm_addr_i;
                ahb_size_o = dm_size_i;
                ahb_write_req_o = dm_write_req_i;
                ahb_read_req_o = dm_read_req_i;

            end
            IF: begin
                ahb_addr_o = {if_PC_i[31:2]
                              + ((fetch | is_32bit_local) & have_word & ~fresh_fetch), 2'b0};
                ahb_size_o = 2'b10;
                ahb_read_req_o = ~fetch_xn(ahb_addr_o[31:29]);
            end
            EXC: begin
                ahb_addr_o = exc_addr_i;
                ahb_size_o = exc_size_i;
                ahb_write_req_o = exc_write_req_i;
                ahb_read_req_o = exc_read_req_i;
            end
            BRANCH: begin
                ahb_addr_o = {br_tgt[31:2], 2'b0};
                ahb_size_o = 2'b10;
                ahb_read_req_o = ~fetch_xn(ahb_addr_o[31:29]);
            end
            default: ;
        endcase
    end
    // Source word(PC) from whichever holder actually has it.
    wire held_match = if_data_valid   & (if_addr_held[31:2] == if_PC_i[31:2]);
    wire bus_match  = (data_phase_if_r | (curr_state == BRANCH))
                    & (addr_bus[31:2] == if_PC_i[31:2]);
    // A fetch in its data phase holds valid data only in the cycle it completes.
    // Before that (wait state) HRDATA is not the instruction word, so it must not
    // be offered as a fetched word.
    assign bus_word = bus_match & phase_done;
    assign if_word_fault_o = bus_word ? (ahb_error_i | xn_response | fault_sticky) : (held_match & if_fault_held);
    wire have_word  = held_match | bus_word;
    assign if_word_valid_o = have_word;
    always @(*) begin
        dm_data_o = 32'b0;
        dm_ready_o = 1'b0;
        dm_error_o = 1'b0;
        exc_error_o = 1'b0;
        if_ready_o = 1'b0;
        if_data_o = 32'b0;
        exc_ready_o = 1'b0;
        exc_data_o = 32'b0;

        if(curr_state == IDLE && fetch)
            if_data_o = if_data_o;
        else
            if_data_o = 32'b0;

        if (ahb_ready_i | ahb_error_i) begin
            if(data_phase_exc_r) begin
                exc_ready_o = 1'b1;              // complete on ready or error
                exc_error_o = ahb_error_i;
                if(~data_write_exc_r)
                    exc_data_o = ahb_data_i;
            end
            else if(data_phase_dm_r) begin
                dm_ready_o = 1'b1;               // complete on ready or error
                dm_error_o = ahb_error_i;
                if(~data_write_r)
                    dm_data_o = ahb_data_i;
            end
        end

        // A fetch that takes a bus error completes with a UDF poison word (0xDE00 in
        // each halfword); it raises a HardFault only if it is actually executed, so a
        // speculative prefetch past a branch that gets flushed never faults.
        if_data_o  = bus_word   ? (if_word_fault_o ? 32'hDE00DE00 : ahb_data_i) :
                     held_match ? if_data_held :
                                  32'b0;   // nothing for PC -> is_32bit_local reads 0



        if_ready_o = (bus_word | held_match)
                     & ~br_any;

    end
endmodule
