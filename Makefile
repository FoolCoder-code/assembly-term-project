NASM  := nasm -f elf64
LD    := ld
BUILD := build

.PHONY: all test clean

all: $(BUILD)/echo $(BUILD)/libtcp.so $(BUILD)/libframe.so $(BUILD)/libjson.so $(BUILD)/libhttp.so

$(BUILD):
	mkdir -p $@

$(BUILD)/%.o: src/%.asm | $(BUILD)
	$(NASM) $< -o $@

$(BUILD)/echo: $(BUILD)/echo.o $(BUILD)/tcp.o
	$(LD) -o $@ $^

# libtcp.so is the ctypes spike: Python loads it and calls the asm functions directly.
$(BUILD)/libtcp.so: $(BUILD)/tcp.o
	$(LD) -shared -o $@ $^

# libframe.so: frame 模組給 Python 測試用。之後 frame_read 會呼叫 recv_some，所以一起連 tcp.o。
$(BUILD)/libframe.so: $(BUILD)/frame.o $(BUILD)/tcp.o
	$(LD) -shared -o $@ $^

test: all
	.venv/bin/python -m pytest -q tests

clean:
	rm -rf $(BUILD)

# libjson.so is the ctypes spike for the JSON module: Python loads and calls it directly.
$(BUILD)/libjson.so: $(BUILD)/json.o
	$(LD) -shared -o $@ $^

# libhttp.so: http 模組，會呼叫 json_escape/json_unescape 與 recv_some，所以一起連 json.o 與 tcp.o。
$(BUILD)/libhttp.so: $(BUILD)/http.o $(BUILD)/json.o $(BUILD)/tcp.o
	$(LD) -shared -o $@ $^
