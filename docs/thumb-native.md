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

The driver closes the selected program, links BIR, prunes target branches and starts from the entry and native exports. Direct calls and function addresses extend that set. Hosted library bodies outside the set do not require runtime stubs. The target path emits one ELF32 ARM EABI5 relocatable object in memory, writes it to scratch and calls the existing bare-metal link plan. LLD applies the package's linker script, including vector entries and memory placement. No LLVM IR, assembler or external code generator takes part.

The backend lives under `compiler/asm/thumb/` and shares 32-bit layouts and enum encodings with the other backends. Functions are finished callees first, so each caller sees optimized bodies. Each one passes through these stages:

| Stage | Work |
| --- | --- |
| `thumb_build` | Lower BIR to a word IR. Every BIR register and slot is a byte-addressed object. |
| `thumb_splice` | Inline small, single-use or `@inline` callees, judged with the constants of each call site. |
| `thumb_promote` | Split objects and turn every piece whose address stays private into SSA values. |
| `thumb_simplify` | Fold, renumber and remove checks from value ranges and dominating comparisons. |
| `thumb_thread` | Route known branch outcomes past their tests, rotate loops and merge common stores. |
| `thumb_select` | Pick modified immediates, shifted operands, addressing modes and shared peripheral bases. |
| `thumb_allocate` | Color r0 to r12 and LR, merge copies, then reload or recompute what does not fit. |
| `thumb_encode` | Order blocks by estimated frequency, reuse flags, form IT blocks and shrink branches. |

Volatile accesses, atomics, barriers and PRIMASK changes keep their number, order and width in every stage. A checked operation disappears only when its range proves it cannot fail. The remaining ones share one UDF per function. A callee that keeps more than a few words in memory stays a call, so its frame is released on return. MOVW and MOVT avoid literal pools. SP stays aligned to eight bytes at calls.

The board supplies startup, vectors, stack symbols and interrupt policy. Enable CP10 and CP11 and execute DSB and ISB before executing any FP instruction. The compiler does not initialize the FPU automatically. Hardware arithmetic supports single precision. Atomics through 32 bits use barriers and exclusive operations for read-modify-write.

This is a freestanding subset. Unsupported cases include hosted services, heap and arena allocation, fallible functions, step budgets, captured closures, general string operations, constant tables, 64-bit atomics, checked 64-bit multiplication, 64-bit division and remainder, 64-bit switches, rotations, double-precision arithmetic and variadic C calls. Frames are limited to 4,000 bytes. Native builds reject C sources. Keep the LLVM backend for unsupported programs and as an independent oracle.

Linker independence remains a separate project.

## Measured results

Blood 0.0.24 with this backend on an Apple M1 Ultra with eight Blood jobs, LLVM and LLD 21.1.8, QEMU 11.1.2. The same compiler built all four images from unchanged firmware. Times are single wall-time samples in seconds. Flash includes the vector table. Initialized data and BSS were zero bytes for all four images.

| Build | Flash bytes | Observed stack bytes | Instructions per digit | First build | Repeat |
| --- | ---: | ---: | ---: | ---: | ---: |
| LLVM `--opt s` | 816 | 88 | 203 | 2.41 | 0.32 |
| LLVM `--opt 3` | 1,204 | 88 | 201 | 2.41 | 0.33 |
| LLVM `--opt 2` | 1,200 | 88 | 199 | 2.39 | 0.32 |
| Direct `--dev --no-fallback` | 600 | 48 | 174 | 2.55 | 0.45 |

All four traces passed the checker. A build with a fresh database, an empty executable search path, unavailable Clang and an explicit path to LLD produced identical bytes.

One firmware image is a narrow benchmark. It says little about floating point, large frames or call-heavy programs. Hardware timing also depends on flash wait states and instruction width, which this trace does not model.

Random word-IR programs check that optimization, selection and allocation preserve results and traps. They run with the package tests and need neither QEMU nor LLVM. When comparing against LLVM, note that LLVM 21.1.8 miscompiles `shl i64 4, (n & 32)` for this target when `n & 32` is zero.
