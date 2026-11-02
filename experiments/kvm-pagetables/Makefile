GUEST_CFLAGS = -O2 -m64 -ffreestanding -fno-pic -fno-pie -mno-red-zone \
               -mgeneral-regs-only -fno-stack-protector -fno-builtin -Wall

all: host guest.bin

host: host.c
	gcc -O2 -Wall -o $@ $<

guest.elf: entry.S guest.c guest.ld
	gcc $(GUEST_CFLAGS) -c entry.S -o entry.o
	gcc $(GUEST_CFLAGS) -c guest.c -o guest.o
	ld -nostdlib -no-pie -T guest.ld -o $@ entry.o guest.o

guest.bin: guest.elf
	objcopy -O binary $< $@

run: all
	./host guest.bin

clean:
	rm -f host *.o guest.elf guest.bin

.PHONY: all run clean
