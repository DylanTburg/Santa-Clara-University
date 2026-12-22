# Open-Source ARM Cortex-M0 (ARMv6-M) in Verilog

A from-scratch, open-source ARMv6-M processor that matches the cycle timing of a
real Cortex-M0. The RTL is plain Verilog-2005 with no vendor primitives in the
core itself, so it simulates in any standard tool and synthesizes on any FPGA.

## Result

The same CoreMark program takes exactly the same number of cycles on this core
as on a real STM32F051R8T6:

| Platform | Total cycles, 200 iterations | Cycles per iteration |
|----------|------------------------------|----------------------|
| STM32F051R8T6 | 466,762,422 | 2,333,812.11 |
| This core on a Nexys A7-100T | 466,762,422 | 2,333,812.11 |

CoreMark's own CRC self-checks pass on both.

On the STM32, one instruction in the image is changed so that CoreMark reads its
clock from the TIM2 timer instead of the FPGA's cycle counter. That read takes
two cycles longer, and the two cycles are subtracted from the STM32 total.

Interrupt and exception timing was also compared with the same chip, using
SysTick-timed test programs: entry, return, tail-chaining, late arrival, sleep
wakeup, faults and Lockup. The core matches every measurement taken. Some of its
timing constants were set from those measurements.

On the Nexys A7-100T the design closes timing at 20 MHz:

| Setup slack | Hold slack | LUTs | Flip-flops | Block RAMs | DSP slices |
|-------------|------------|------|------------|------------|------------|
| +0.045 ns | +0.108 ns | 7,071 | 2,817 | 18 | 3 |

## Thesis

Two versions of the thesis are included:

- [Thesis, SCU version](Open-Source_ARM_Cortex_M0_Thesis-SCU_Version.pdf)
- [Thesis, IEEE format](Open_Source_ARM_Cortex_M0_Thesis_IEEE_True.pdf)

**The thesis describes an earlier version of this core.** It is still a good guide
to the architecture and the verification approach, but its results are out of
date. Where it differs from this README or the code, the README and code are
correct:

- **CoreMark.** The thesis reports a single iteration: 2,333,608 cycles on the
  STM32 and 2,333,611 on this core. The table above averages 200 iterations, so
  the two sets of numbers are not directly comparable. The 3-cycle difference in
  the thesis no longer applies.
- **Exceptions.** Interrupt, fault, Lockup and sleep behavior has been reworked
  since the thesis to match the STM32F051.
- **Timing and utilization.** The current figures are in the table above.

The original shared project repository is
[brkelly6585/Open-Source-ARM-Cortex-M0](https://github.com/brkelly6585/Open-Source-ARM-Cortex-M0/tree/main).

## What is implemented

- The full ARMv6-M instruction set, in a three-stage pipeline.
- NVIC with 32 external interrupts, NMI, SysTick, and the System Control Block.
- Nested interrupts, tail-chaining, late arrival, HardFault and Lockup.
- Separate main and process stack pointers, as used by an RTOS.
- WFI, WFE, SEV and sleep-on-exit.
- An AHB-Lite bus with 64 KB of flash and 8 KB of SRAM, both zero wait state.

Not implemented:

- **Debug.** There is no debug port, and BKPT raises a HardFault.
- **Optional Cortex-M0+ features.** There is no unprivileged mode, memory
  protection unit or vector table relocation.

The external interrupt and NMI inputs are unused in both top levels. To use them on
hardware, connect `gpio_irq` and `nmi_i` in `M0_fpga_top.v`.

## Layout

| Folder  | Purpose | Top module |
|---------|---------|------------|
| `sim/`   | Simulation. Runs the ARMv6-M instruction coverage test and checks the results. | `M0_top` |
| `synth/` | Synthesis. Runs CoreMark on hardware and shows the cycle count on a seven-segment display. | `M0_fpga_top` |

Both folders contain the same processor RTL. They differ only in the top module,
the address decoder and bus top level (the FPGA build adds a benchmark I/O
peripheral), and the program image in memory.

The main source files are:

| File | Contents |
|------|----------|
| `core.v` | Pipeline control, instruction fetch, hazards, and when an exception is taken |
| `Instr_decode.v`, `arthALU.v`, `Register_File.v` | Decoder, ALU, registers |
| `Data_Memory.v` | Load/store unit, including LDM, STM, PUSH and POP |
| `Exception_Unit.v` | Exception entry, return, tail-chaining and Lockup |
| `NVIC.v`, `SCB.v`, `SysTick.v` | Interrupt controller, system control, system timer |
| `AHB_Arbitration.v`, `ahb_*.v` | Bus arbiter, AHB-Lite master, interconnect and memories |

---

## Quick start: simulation

The simulation boots a bare-metal program that exercises the instruction set,
writes one result per test into SRAM, then parks in a spin loop. `M0_top`
waits for it to finish, compares all 75 results with the expected ARMv6-M values,
and prints a verdict.

### Icarus Verilog

Run from inside `sim/` so the `$readmemh` paths resolve:

```
iverilog -g2005 -s M0_top -o m0_sim.vvp *.v
vvp m0_sim.vvp
```

Expected output:

```
=== ARMv6-M instruction coverage ===
  PASS  75/75 results match ARMv6-M expectations
====================================
```

Icarus also prints a "Not enough words in the file" notice for each memory. It is
harmless: the images are smaller than the memories, and the rest stays zero.

### Vivado (xsim)

1. Create a project for any part. The part does not matter for simulation.
2. Add every `.v` file in `sim/` as a **simulation source**.
3. Add `insn_coverage.hex` and `dmem.hex`. For each one, set **Type** to
   `Memory Initialization Files` in the Source File Properties panel. Otherwise
   `$readmemh` cannot find them and the core fetches zeros.
4. Set `M0_top` as the simulation top.
5. Run Behavioral Simulation, then use Run All. The simulation stops by itself
   when the test finishes.

### What the test covers

The test covers all data processing, shifts, extension and byte reversal, every
load and store addressing mode, multi-register transfers, PUSH and POP, BL, BLX,
BX, every branch condition, the barriers, and MRS/MSR. It leaves out WFI, WFE,
SVC, BKPT and UDF, which need an exception or event to test.

The instructions run back to back with no padding, so the test also exercises the
pipeline's forwarding and hazard logic.

---

## Quick start: synthesis

The synthesis project runs CoreMark from flash and shows the cycle count on the
seven-segment display.

### Vivado flow

1. Create an RTL project for your part.
2. Add every `.v` file in `synth/` as a **design source**, and `constraints.xdc`
   as a **constraint**.
3. Add `coremark_fpga_200_iterations.hex` and `dmem_blank.hex`, and set **Type**
   to `Memory Initialization Files` for both.
4. Set `M0_fpga_top` as the top module.
5. If your board is not a Nexys A7-100T, make the changes described below.
6. Run Synthesis, then Implementation, then Generate Bitstream.

There is very little timing margin at 20 MHz. If your build misses timing, try
the **Flow_PerfOptimized_high** synthesis strategy and the
**Performance_ExtraTimingOpt** implementation strategy, or lower the clock. Cycle
counts do not depend on the clock frequency.

### Reading the result

`sw[1:0]` selects what the display shows, in hexadecimal:

| `sw[1:0]` | Display | Expected |
|-----------|---------|----------|
| `00` | Total CoreMark cycles | `1BD23AB6` (466,762,422) |
| `01` | List CRC, matrix CRC | `E714.1FD7` |
| `10` | State CRC, final CRC | `8E3A.382F` |
| `11` | Live cycle counter | Counting |

| LED | Meaning |
|-----|---------|
| LD0 | Heartbeat, about 1 Hz |
| LD1 | CoreMark running |
| LD2 | CoreMark finished |
| LD3 | PLL locked |
| LD4 | Reset released |
| LD5 | Bus activity. Goes dark when CoreMark finishes. |
| LD6 | CoreMark failed |
| LD7 | CoreMark passed (flashing) |

At 20 MHz the run takes a little over 23 seconds.

### Using a different board

The files target a **Digilent Nexys A7-100T** (`xc7a100tcsg324-1`) with a 100 MHz
oscillator. For other boards, check three things:

- **Pins.** Replace every `PACKAGE_PIN` in `constraints.xdc`.
- **Clock.** Set `create_clock` in `constraints.xdc` to your oscillator, and
  `BOARD_CLK_HZ`, `BOARD_CLK_PERIOD_NS` and the PLL ratios at the top of
  `M0_fpga_top.v` to match. The defaults give 100 MHz / 5 * 48 / 48 = 20 MHz.
  `clock_gen.v` uses a Xilinx 7-series PLL, so replace it on other FPGA families.
- **Reset polarity.** `rst` is active high. Invert it if your button is active
  low.

---

## Rebuilding the test program

`sim/insn_coverage.s` and `sim/link.ld` build the coverage image with the GNU Arm
toolchain. Run this from inside `sim/`:

```
arm-none-eabi-as -mcpu=cortex-m0 -mthumb insn_coverage.s -o insn_coverage.o
arm-none-eabi-ld -T link.ld insn_coverage.o -o insn_coverage.elf
arm-none-eabi-objcopy -O binary insn_coverage.elf insn_coverage.bin
```

Then convert the binary to one 32-bit little-endian word per line, the format
`$readmemh` expects:

```
python3 -c "
import struct
b=open('insn_coverage.bin','rb').read()
b+=b'\x00'*(-len(b)%4)
open('insn_coverage.hex','w').write(''.join('%08x\n'%w for (w,) in struct.iter_unpack('<I',b)))
"
```

If you add or remove tests, update `N_RESULTS` and the `expected` array in
`M0_top.v` to match.

---

## Memory map

| Region | Size | Contents |
|--------|------|----------|
| `0x00000000` | 64 KB | Flash, initialized from the program `.hex` |
| `0x20000000` | 8 KB  | SRAM |
| `0x40000000` | -     | Benchmark I/O (FPGA build only) |
| `0xE000E000` | -     | SysTick, NVIC and SCB |

---

## License

Copyright (C) 2025-2026 Dylan Thornburg and Bryce Kelly.

This project is free software: you can redistribute it and/or modify it under
the terms of the GNU General Public License as published by the Free Software
Foundation, either version 3 of the License, or (at your option) any later
version.

This project is distributed in the hope that it will be useful, but WITHOUT ANY
WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A
PARTICULAR PURPOSE. See the GNU General Public License for more details.

The full license text is in the [LICENSE](LICENSE) file.

## Trademarks and independence

Arm and Cortex are trademarks of Arm Limited. This project is an independent
implementation of the publicly published ARMv6-M architecture. It contains no
Arm-licensed IP, and it is neither affiliated with nor endorsed by Arm Limited.
