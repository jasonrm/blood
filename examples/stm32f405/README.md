# STM32F405 timing probe

At the 16 MHz reset clock the LED toggles every 500 ms and USART2 sends a
digit plus newline every 1,000 ms. Both tasks run at startup. The executor
chooses the largest common period that fits the 24-bit SysTick counter.
For this pair, reload is 7,999,999 and every interrupt has work to do.

Set both periods in [executor.blood](src/executor.blood). Timers use wrapping
milliseconds. Extra deadlines between ticks round up. Keep every dispatch
shorter than one tick because COUNTFLAG coalesces multiple wraps. The ready
mask supports same-core interrupts. WFI runs with PRIMASK set so an interrupt
that arrives during the idle check stays pending until the mask is restored.
See [Arm's WFI wake conditions](https://support.arm.com/documentation/ka001284/1-0).

## Reproduce the measurement

From the repository root, use a matching Blood compiler and std store, Clang
with the ARM backend, ld.lld, LLVM tools and QEMU with tracing enabled.

```sh
std_store="$(mktemp -d)"
blood build --std-store "$std_store"
export BLOOD_STD_STORE="$std_store"
cd examples/stm32f405
blood load .
blood test src/stm32f405_tests.blood
blood build --target thumbv7em-none-eabihf --opt s -o /tmp/f405.elf
llvm-size /tmp/f405.elf
```

Capture a short trace. Stop after a few digits with Ctrl-C if running without
`timeout`. The firmware runs indefinitely, so timeout exit 124 is expected.

```sh
timeout 2 qemu-system-arm -M olimex-stm32-h405 -kernel /tmp/f405.elf \
  -display none -monitor none -serial null -serial stdio \
  -icount shift=8,sleep=off -accel tcg,one-insn-per-tb=on -d exec,nochain \
  -trace enable=systick_timer_tick -trace enable=stm32f2xx_usart_write \
  2>/tmp/f405.trace

awk '/^Trace / { insns++ }
     /^systick_timer_tick/ { ticks++ }
     /ofs 0x04 <- 0x3/ {
         if (seen++) print $NF, ticks, insns
         ticks = insns = 0
     }' /tmp/f405.trace | head
```

Expect successive ASCII digits from 0x30 through 0x39, then 0x30 again.
Columns report the digit, SysTick expirations and one-instruction translation
block entries since the previous digit. Skip the first interval for steady
state. QEMU advances virtual time during sleep. Compare equal output intervals
and identical emulator settings. These counts cannot predict physical cycles,
current draw, pin routing or oscillator accuracy.

## Measured on QEMU 11.1.2, Blood 0.0.21 and LLVM 21.1.8

| Build | SysTicks per digit | Trace entries from 1 to 2 | Flash bytes | BSS bytes |
| --- | ---: | ---: | ---: | ---: |
| Original dev a9b26819, default | 1,000 | 82,093 | 2,456 | 376 |
| Default (opt 3) | 2 | 204 | 1,128 | 0 |
| opt 2 | 2 | 202 | 1,124 | 0 |
| opt s | 2 | 210 | 784 | 0 |

Use `--opt s` for flash size. BSS excludes the stack, which holds the executor.
In this toolchain `--opt z` failed to link `__aeabi_llsl`, and thin and full
LTO failed to link `__aeabi_memclr4`.

## Export LLVM IR

From `examples/stm32f405`, export the release IR into a fresh directory.
Compile with the recorded Clang flags and link with the board's memory map.

```sh
ir_dir="$(mktemp -d)"
blood build --target thumbv7em-none-eabihf --emit ir --opt s --trap brief -o "$ir_dir"
(
  set -e
  script="$PWD/memory.x"
  cd "$ir_dir"
  clang -c $(sed -n 's/^cflags: //p' MANIFEST.txt) *.ll
  ld.lld -T "$script" --gc-sections -o /tmp/f405.elf *.o
)
llvm-size /tmp/f405.elf
```

`--opt s` adds LLVM's `optsize` attribute and records `-Os` in `MANIFEST.txt`.
`--opt z` also adds `minsize` and records `-Oz`. Omit `--opt` to keep `-O3`.
An explicit `-O` level in a package's `c_flags` still wins for its C sources.

If `-Oz` needs `__aeabi_llsl`, pass the Cortex-M4F hard-float `libgcc.a` after
`*.o`. The extra runtime code can make the image larger. Compare flash bytes
and rerun the trace above for timing-sensitive paths.

`--trap brief` replaces function names and expression IDs in trap and caller
records with shared anonymous values. Checks and trap kinds stay intact.
Measure flash on the linked image. The linker may already discard these records.
