NASM  := nasm -f elf64
LD    := ld
BUILD := build

.PHONY: all test clean

all: $(BUILD)/echo $(BUILD)/libtcp.so

$(BUILD):
	mkdir -p $@

$(BUILD)/%.o: src/%.asm | $(BUILD)
	$(NASM) $< -o $@

$(BUILD)/echo: $(BUILD)/echo.o $(BUILD)/tcp.o
	$(LD) -o $@ $^

# libtcp.so is the ctypes spike: Python loads it and calls the asm functions directly.
$(BUILD)/libtcp.so: $(BUILD)/tcp.o
	$(LD) -shared -o $@ $^

test: all
	.venv/bin/python -m pytest -q tests

clean:
	rm -rf $(BUILD)
