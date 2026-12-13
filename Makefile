NASM  := nasm -f elf64
LD    := ld
BUILD := build

.PHONY: all test clean

all: $(BUILD)/echo $(BUILD)/libtcp.so $(BUILD)/libframe.so $(BUILD)/libjson.so $(BUILD)/libhttp.so $(BUILD)/libflags.so $(BUILD)/flags $(BUILD)/libaddr.so $(BUILD)/relay $(BUILD)/relay-fast $(BUILD)/libclient.so $(BUILD)/client $(BUILD)/libhistory.so $(BUILD)/libterm.so $(BUILD)/libmarkdown.so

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

# libflags.so: 讓 Python 測 flags.asm 裡的小工具（parse_uint 等）。
# 一起連 frame.o、tcp.o，之後 _start 用到的 extern 才找得到。
$(BUILD)/libflags.so: $(BUILD)/flags.o $(BUILD)/frame.o $(BUILD)/tcp.o
	$(LD) -shared -o $@ $^

# flags CLI：送一個指定 type / flags 的 frame，印出收到的回覆。用法見 docs/flags-demo.md
$(BUILD)/flags: $(BUILD)/flags.o $(BUILD)/frame.o $(BUILD)/tcp.o
	$(LD) -o $@ $^

# libclient.so: 讓 Python 用 ctypes 測 client.asm 的 parse_addr。
# 一起連 frame.o、tcp.o，_start 用到的 extern 才找得到。
$(BUILD)/libclient.so: $(BUILD)/client.o $(BUILD)/lineedit.o $(BUILD)/term.o $(BUILD)/markdown.o $(BUILD)/history.o $(BUILD)/frame.o $(BUILD)/tcp.o
	$(LD) -shared -o $@ $^

# 聊天 client：讀一行，送 REQUEST frame 給 relay，印出回覆。用法：build/client IP:PORT
$(BUILD)/client: $(BUILD)/client.o $(BUILD)/lineedit.o $(BUILD)/term.o $(BUILD)/markdown.o $(BUILD)/history.o $(BUILD)/frame.o $(BUILD)/tcp.o
	$(LD) -o $@ $^

test: all
	.venv/bin/python -m pytest -q tests

clean:
	rm -rf $(BUILD)

# libjson.so is the ctypes spike for the JSON module: Python loads and calls it directly.
$(BUILD)/libjson.so: $(BUILD)/json.o
	$(LD) -shared -o $@ $^

# libhttp.so: http 模組，會呼叫 json_escape/json_unescape 與 recv_some，所以一起連 json.o 與 tcp.o。
$(BUILD)/libhttp.so: $(BUILD)/http.o $(BUILD)/history.o $(BUILD)/json.o $(BUILD)/tcp.o
	$(LD) -shared -o $@ $^

# libaddr.so: the IP:port parser for the Python tests.
$(BUILD)/libaddr.so: $(BUILD)/addr.o
	$(LD) -shared -o $@ $^

$(BUILD)/relay: $(BUILD)/relay.o $(BUILD)/addr.o $(BUILD)/frame.o $(BUILD)/http.o $(BUILD)/history.o $(BUILD)/json.o $(BUILD)/tcp.o
	$(LD) -o $@ $^

# relay-fast: the same relay with 1-second timeouts, so the tests do not wait minutes.
FAST := -DCLIENT_RECV_S=1 -DCLIENT_SEND_S=1 -DCLIENT_TOTAL_S=2 -DUPSTREAM_CONN_S=1 -DUPSTREAM_SEND_S=1 -DUPSTREAM_RECV_S=1

$(BUILD)/relay-fast.o: src/relay.asm | $(BUILD)
	$(NASM) $(FAST) $< -o $@

$(BUILD)/relay-fast: $(BUILD)/relay-fast.o $(BUILD)/addr.o $(BUILD)/frame.o $(BUILD)/http.o $(BUILD)/history.o $(BUILD)/json.o $(BUILD)/tcp.o
	$(LD) -o $@ $^

# libhistory.so: the history buffer for the Python tests.
$(BUILD)/libhistory.so: $(BUILD)/history.o
	$(LD) -shared -o $@ $^

# libterm.so: the terminal helpers for the Python tests.
$(BUILD)/libterm.so: $(BUILD)/term.o
	$(LD) -shared -o $@ $^

# libmarkdown.so: the reply renderer for the Python tests.
$(BUILD)/libmarkdown.so: $(BUILD)/markdown.o
	$(LD) -shared -o $@ $^
