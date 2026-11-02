ENTRY(_start)
SECTIONS
{
  . = 0x1000;
  .text : { *(.text.start) *(.text*) }
  .rodata : { *(.rodata*) }
  .data : { *(.data*) }
  .bss : { *(.bss*) *(COMMON) }
  __guest_end = .;
  ASSERT(__guest_end < 0xe000, "guest image overlaps the stack")
  /DISCARD/ : { *(.note*) *(.comment) *(.eh_frame*) }
}
