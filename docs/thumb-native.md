# Direct Thumbv7EM builds

Blood can build the [STM32F405 firmware](../examples/stm32f405/README.md) directly for Cortex-M4F. Use the repository toolchain with a matching standard library. The host compiler can be bootstrapped separately. From the repository root, with a fresh temporary directory for the compiler and its store, run

```sh
work=$(mktemp -d)
blood build --dev blood.drive.main -o "$work/blood"
"$work/blood" build --std-store "$work/std"
export BLOOD_STD_STORE="$work/std"
export BLOOD_LD=$(command -v ld.lld)
(
  cd examples/stm32f405
  export BLOOD_DB="$work/native"
  "$work/blood" load .
  "$work/blood" build --dev --no-fallback --target thumbv7em-none-eabihf -o /tmp/f405-native.elf
)
```

Leave `BLOOD_DEV_BACKEND` unset. To check independence, repeat with a fresh database and prefix both load and build with `PATH=/missing BLOOD_CC=/missing/clang`. Keep the absolute linker path. Compare the ELFs with `cmp`. An incompatible selection such as `BLOOD_DEV_BACKEND=llvm` must fail with `--no-fallback`.

For LLVM, use a separate database per variant and replace `--dev --no-fallback` on the firmware build with `--opt s`, `--opt 2` or `--opt 3`. Set `BLOOD_CC` to the unwrapped Clang executable if a host wrapper adds incompatible flags. Time each build twice with `/usr/bin/time -p` after load. The first build uses an empty project database before load. The second reuses it. Both use a sealed standard library and warm shared compiler caches. Exclude load and bootstrap.

## Check the image

Run from the repository root. Substitute the same ELF path in each command for each variant. The firmware loops indefinitely. A timeout is expected. Increase the duration if the trace stops before the eleventh digit.

```sh
elf=/tmp/f405-native.elf
llvm-size "$elf"
llvm-readelf -h -l -x .isr_vector "$elf"
llvm-objdump -d --mcpu=cortex-m4 "$elf" > "$work/firmware.asm"
timeout 6 qemu-system-arm -M olimex-stm32-h405 -kernel "$elf" \
  -display none -monitor none -serial null -serial stdio \
  -icount shift=8,sleep=off -accel tcg,one-insn-per-tb=on \
  -d cpu,exec,nochain,unimp -trace enable=systick_timer_tick \
  -trace enable=stm32f2xx_usart_write -trace enable=systick_write \
  2>"$work/firmware.trace"
unset BLOOD_STD_STORE
blood run tools/stm32f405-trace.blood -- "$work/firmware.trace"
```

Expect stack top `0x20020000`, an odd reset vector equal to the ELF entry, and flash starting at `0x08000000`. The checker reads QEMU 11 trace text. It checks both tasks before the first tick, then alternating PC13 BSRR writes on every tick and a digit plus newline every other tick through wraparound. QEMU logs the GPIO write as unimplemented. The trace shows the requested pin value. At a 16 MHz reset clock, reload 7,999,999 gives a 500 ms tick. The checker counts exception 15 entries and measures the minimum observed SP. This is a lower bound on stack use. One instruction per translation block makes trace entries between USART writes of 1 and 2 comparable across builds. These counts do not measure hardware cycles or power.

## Design and limits

The driver closes the selected program, links BIR, prunes target branches and starts from the entry and native exports. Direct calls and function addresses extend that set. Hosted library bodies outside the set do not require runtime stubs. The target path emits one ELF32 ARM EABI5 relocatable object in memory, writes it to scratch and calls the existing bare-metal link plan. LLD applies the package's linker script, including vector entries and memory placement. There is no target IR export, assembler or external target code generator on this path.

Extending the hosted emitters would require changing their register and pointer assumptions. A wholly separate compiler would duplicate layout, liveness and linking. The Thumb lowerer instead shares 32-bit layouts, native live intervals and stack coloring, plus the existing signed complex-product analysis. Its own AAPCS32 and VFP argument assignment, frame and instruction encoders live under `compiler/asm/thumb/`. BIR values have stack homes. Scratch registers hold operands, including register pairs for wide integers. SP stays aligned to eight bytes at calls. Local branches shrink to a fixed point and remap relocations. MOVW and MOVT avoid literal pools.

The driver runs the shared witness-validated BIR inliner, scalar replacement and jump simplification on reachable functions before Thumb instruction selection. Inlining uses a snapshot of the linked bodies. Only the inliner’s private copy can lose a heap-only budget, after the BIR allocation analysis proves no charges. Step and copy budget annotations still prevent inlining. The original definitions keep their annotations. For small contract leaves the private copy retains guard branches and normalizes contract violations to the same Thumb UDF trap. Integer literal propagation follows single-definition registers and unaliased locals with one reachable store. The verifier checks the transformed body before replacement.

The Thumb selector threads empty jumps, schedules fallthroughs and folds single-use comparisons into branches. It uses immediate forms for word constants, including checked additions with carry or overflow guards. Power-of-two array strides use a shifted add after bounds checks.

The encoder records register effects alongside the bytes. Backward control-flow analysis tracks core registers and individual stack bytes, including back edges. Forwarding stops at joins and respects call clobbers. The allocator assigns frequently accessed private words to low registers. It checks interference against other live words and fixed operands on every control-flow edge. Arithmetic and logical instructions can consume the original register while its value survives. A fresh whole local can receive an indirect result directly when the call has exclusive access to it. It preserves address-taken ranges, outgoing arguments and memory accessed through pointers. A final pass places private words in four-byte gaps around aligned escaped ranges, saves only the required registers plus alignment padding and updates incoming argument offsets before branch relaxation.

The board supplies startup, vectors, stack symbols and interrupt policy. Enable CP10 and CP11 and execute DSB and ISB before executing any FP instruction. The compiler does not initialize the FPU automatically. Hardware arithmetic supports single precision. MMIO retains access width and order. Atomics through 32 bits use barriers and exclusive operations for read-modify-write. Checked arithmetic failures trap with UDF.

This is a freestanding subset. Unsupported cases include hosted services, heap and arena allocation, fallible functions, captured closures, general string operations, 64-bit atomics, full checked 64-bit multiplication, 64-bit division and remainder, wide switches, rotations, double-precision arithmetic and variadic C calls. Frames and copies have bounded addressing ranges. Native builds reject C sources. Keep the LLVM backend for unsupported programs and as an independent oracle.

Linker independence remains a separate project.

## Measured results

Blood 0.0.22 build `29f14dec` on an Apple M1 Ultra with six Blood jobs, LLVM and LLD 21.1.8, QEMU 11.1.2. These are single wall-time samples in seconds. Flash includes the vector table. Initialized data and BSS were zero bytes for all four images.

| Build | Flash bytes | Observed stack bytes | Instructions per digit | First build | Repeat |
| --- | ---: | ---: | ---: | ---: | ---: |
| LLVM `--opt s` | 816 | 88 | 203 | 2.48 | 0.33 |
| LLVM `--opt 3` | 1,204 | 88 | 201 | 2.53 | 0.32 |
| LLVM `--opt 2` | 1,200 | 88 | 199 | 2.54 | 0.32 |
| Direct `--dev --no-fallback` | 2,292 | 240 | 835 | 2.55 | 0.44 |

All four traces passed the checker. The strict image had initial SP `0x20020000` and entry `0x08000535`. Rebuilding with a fresh database, an empty executable search path, unavailable Clang and an explicit path to LLD produced identical bytes. Forcing the LLVM backend in strict mode produced a refusal.

## Optimization measurements

The original direct backend used 5,556 flash bytes, 784 observed stack bytes and 2,838 trace entries per digit. The following cumulative experiments used the unchanged firmware and the same QEMU trace settings. Each row used a fresh build of the host compiler with the indicated changes.

| Direct build | Flash bytes | Observed stack bytes | Instructions per digit |
| --- | ---: | ---: | ---: |
| BIR inlining and scalar replacement | 5,620 | 672 | 2,710 |
| Branch folding and low-register allocation | 4,224 | 672 | 1,844 |
| Frame compaction and field addressing | 3,892 | 368 | 1,737 |
| Heap-clean wrapper inlining | 3,960 | 392 | 1,679 |
| Register liveness and immediate operands | 3,300 | 384 | 1,327 |
| Narrow loads and predicate forwarding | 3,196 | 368 | 1,221 |
| Copy coalescing and narrow register promotion | 2,916 | 376 | 1,066 |
| Direct comparison operands | 2,840 | 376 | 1,046 |
| High-register experiment, excluded | 2,864 | 352 | 1,038 |
| Shifted immediates, scaled addressing and repeated elimination | 2,772 | 376 | 1,003 |
| Low-register interference analysis | 2,692 | 312 | 967 |
| Arithmetic operands, frame packing, index proofs and BIR folding | 2,644 | 288 | 910 |
| Direct logical operands and register copy propagation | 2,604 | 288 | 876 |
| Out-of-order result forwarding, immediate bounds and dead constants | 2,292 | 240 | 835 |

The high-register variant replaced many spills with moves. Dynamic MOV counts rose from 155 to 290. Wider saves and memory operands cost 24 flash bytes for eight fewer instructions per digit. The next build kept low registers and added shifted immediates, scaled addressing and repeated elimination of dead stack transfers.

The allocator and operand changes reduced SP-relative memory accesses from 225 to 78 per digit. The 44-byte indirect result now goes straight into the caller’s local. The largest observed call chain still includes a 96-byte firmware frame and a 56-byte executor frame. These figures include saved registers.

Plain MOV instructions increased from 167 to 172. The measured interval still includes 19 calls. The two busiest functions, next_ready and advance, account for 407 of 835 instructions. The remaining work includes carrying comparison flags directly into branches across BIR block boundaries and avoiding fixed scratch registers in shifts, scaled addressing and call setup. The 2 KiB flash and 2× instruction goals remain unmet.

Once the freestanding subset and code quality reach parity, candidates for retirement include the Thumb LLVM IR helpers in `compiler/llvm/runtime/thumb.blood`, target-specific intrinsic emission and the LLVM emission half of the DSP optimization. Preserve the BIR matcher, target layout, hardware APIs, linker scripts and shared freestanding support. Keep both implementations until representative programs pass differential execution and hardware validation.
