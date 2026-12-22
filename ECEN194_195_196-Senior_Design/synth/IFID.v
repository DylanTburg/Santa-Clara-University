`timescale 1ns / 1ps
// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2025-2026 Dylan Thornburg and Bryce Kelly
//
// This file is part of the Open-Source ARM Cortex-M0 project.
// Licensed under the GNU General Public License v3.0 or later.
// See the LICENSE file at the root of this repository.
//////////////////////////////////////////////////////////////////////////////////
// Module Name: IFID
//////////////////////////////////////////////////////////////////////////////////
module IFID(
    input clk,
    input IFID_EN,
    input IFID_consume,
    input IFID_wipe,
    input [31:0] PC_in, Instr_in,
    output reg consumed,
    output reg [31:0] PC_out, Instr_out,
    input fault_in,
    output reg fault_out
);
    parameter [15:0] NOP = 16'hBF00;

    // Size of the instruction currently presented to ID. A 32-bit Thumb encoding is
    // 111x1 in its first halfword (DDI0419E A5.1): 11101, 11110 or 11111.
    wire [4:0] chk_id  = PC_out[1] ? Instr_out[31:27] : Instr_out[15:11];
    wire       is32_id = (chk_id == 5'b11101) || (chk_id[4:1] == 4'b1111);

    always @(negedge clk) begin
        if (IFID_wipe) begin
            PC_out    <= 32'hFFFF;
            Instr_out <= {NOP, NOP};
            fault_out <= 1'b0;
            consumed  <= 1'b1;
        end else if (IFID_EN && (PC_in != PC_out)) begin
            PC_out    <= PC_in;
            Instr_out <= Instr_in;
            fault_out <= fault_in;
            consumed  <= 1'b0;
        end else if (IFID_consume && !consumed) begin
            // Track when the fetched word has been fully consumed. A 32-bit instruction in
            // the low halfword uses the whole word, so it must not advance the PC by 2 into
            // its own second halfword.
            if (PC_out[1] || is32_id) begin
                consumed <= 1'b1;
                Instr_out <= {NOP, NOP};
                fault_out <= 1'b0;
            end else begin
                // Low half consumed. The high half of the fetched word is already buffered,
                // so advance to it whether or not a new fetch is ready. Waiting for IFID_EN
                // would issue the low half twice while a store holds the bus.
                PC_out   <= PC_out + 32'd2;
                consumed <= 1'b0;
            end
        end else if (consumed) begin
            // Wait for new fetch
            Instr_out <= {NOP, NOP};
            fault_out <= 1'b0;
        end
    end
endmodule
