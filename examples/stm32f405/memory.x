/* STM32F405VGTx memory map (Cortex-M4F, 1 MiB Flash, 128 KiB SRAM, 64 KiB CCMRAM).
 *
 * Note: CCMRAM (0x10000000) is tightly coupled to the CPU D-bus only.
 * DMA controllers cannot access CCMRAM, and instructions must not execute from it.
 */

MEMORY
{
    FLASH  (rx)  : ORIGIN = 0x08000000, LENGTH = 1024K
    RAM    (rwx) : ORIGIN = 0x20000000, LENGTH = 128K
    CCMRAM (rw)  : ORIGIN = 0x10000000, LENGTH = 64K
}

_estack = ORIGIN(RAM) + LENGTH(RAM);
_stack_size = 16K;

ENTRY(Reset_Handler)

SECTIONS
{
    .isr_vector :
    {
        . = ALIGN(4);
        /* Resolve Thumb function addresses at link time, after section GC. */
        LONG(_estack)
        LONG(Reset_Handler)
        LONG(Default_Handler) /* NMI */
        LONG(HardFault_Handler)
        LONG(Default_Handler) LONG(Default_Handler) LONG(Default_Handler)
        LONG(0) LONG(0) LONG(0) LONG(0)
        LONG(Default_Handler) LONG(Default_Handler) LONG(0) LONG(Default_Handler)
        LONG(Default_Handler) /* SysTick: dispatch via ICSR.VECTACTIVE */
        . = ALIGN(4);
    } > FLASH

    .text :
    {
        . = ALIGN(4);
        *(.text .text.*)
        KEEP(*(.init))
        KEEP(*(.fini))
        . = ALIGN(4);
    } > FLASH

    .rodata :
    {
        . = ALIGN(4);
        *(.rodata .rodata.*)
        . = ALIGN(4);
    } > FLASH

    .ARM.extab : { *(.ARM.extab*) } > FLASH
    .ARM.exidx : { *(.ARM.exidx*) } > FLASH

    _sidata = LOADADDR(.data);

    .data :
    {
        . = ALIGN(4);
        _sdata = .;
        *(.data .data.*)
        . = ALIGN(4);
        _edata = .;
    } > RAM AT> FLASH

    .bss (NOLOAD) :
    {
        . = ALIGN(4);
        _sbss = .;
        *(.bss .bss.*)
        *(COMMON)
        . = ALIGN(4);
        _ebss = .;
    } > RAM

    _siccmram = LOADADDR(.ccmram);

    .ccmram :
    {
        . = ALIGN(4);
        _sccmram = .;
        *(.ccmram .ccmram.*)
        . = ALIGN(4);
        _eccmram = .;
    } > CCMRAM AT> FLASH

    .heap (NOLOAD) :
    {
        . = ALIGN(8);
        __blood_heap_start = .;
        __blood_heap_end = _estack - _stack_size;
    } > RAM

    ASSERT(__blood_heap_start <= __blood_heap_end, "RAM overflow: static data leaves no room for stack")
}
