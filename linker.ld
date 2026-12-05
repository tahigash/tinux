ENTRY(_start32)
SECTIONS
{
    . = 1M;
    __kernel_start = .;
    .note.Xen : ALIGN(4)
    {
        KEEP(*(.note.Xen))
    }

    .text : ALIGN(4K)
    {
        __text_start = .;
        *(.boot.text)
        *(.text .text.*)
        . = ALIGN(4K);
        __text_end = .;
    }
    .rodata : ALIGN(4K)
    {
        __rodata_start = .;
        *(.rodata .rodata.*)
        __eh_frame_hdr_start = .;
        *(.eh_frame_hdr)
        __eh_frame_hdr_end = .;
        __eh_frame_start = .;
        *(.eh_frame)
        __eh_frame_end = .;
        . = ALIGN(8);
        __extable_start = .;
        KEEP(*(.tinux_extable))
        __extable_end = .;
        . = ALIGN(4K);
        __rodata_end = .;
    }
    .data : ALIGN(4K)
    {
        __data_start = .;
        *(.data .data.*)
    }
    .bss : ALIGN(4K)
    {
        *(COMMON)
        *(.bss .bss.*)
        . = ALIGN(4K);
        *(.boot.bss)
    }
    . = ALIGN(4K);
    __kernel_end = .;
}
