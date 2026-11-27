# Build skeleton. Targets are added as modules land.
NASM  := nasm -f elf64
LD    := ld
BUILD := build

.PHONY: all clean

all:

clean:
	rm -rf $(BUILD)
