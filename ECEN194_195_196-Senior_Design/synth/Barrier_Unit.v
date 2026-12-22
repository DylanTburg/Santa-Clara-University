`timescale 1ns / 1ps
// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2025-2026 Dylan Thornburg and Bryce Kelly
//
// This file is part of the Open-Source ARM Cortex-M0 project.
// Licensed under the GNU General Public License v3.0 or later.
// See the LICENSE file at the root of this repository.
//////////////////////////////////////////////////////////////////////////////////
// Module Name: Barrier_Unit
//////////////////////////////////////////////////////////////////////////////////

//   type
// 00: No Barrier
// 01: DSB
// 10: DMB
// 11: ISB
module Barrier_Unit(
    input HCLK,
    input HRESETn,
    input [1:0] type,
    input [2:0] dwell,       // cycles the barrier has already been held in EX
    output reg stall,
    output reg flush
    );

    // Cortex-M0 TRM Table 3-1: DMB, DSB and ISB each take 4 cycles. The barrier is held
    // in EX so that nothing younger issues before it completes. In this in-order core
    // with no store buffer every earlier access has finished by the time the barrier is
    // in EX, so DMB and DSB are a fixed 4-cycle hold. ISB holds for 2 cycles and then
    // refetches the next instruction (flush), which costs the 2-cycle refill.
    always @(*) begin
        stall = 1'b0;
        flush = 1'b0;
        case (type)
            2'b01, 2'b10: stall = (dwell < 3'd3);
            2'b11: begin
                stall = (dwell < 3'd1);
                flush = (dwell == 3'd1);
            end
            default: ;
        endcase
    end
endmodule
