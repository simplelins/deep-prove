# XRT host 程序构建 (hello_u250 / op01_test / m3_test / op_round_host)
XRT_DIR ?= /opt/xilinx/xrt
CXX ?= g++
CXXFLAGS := -std=c++17 -O2 -Wall -I$(XRT_DIR)/include
LDFLAGS := -L$(XRT_DIR)/lib -lxrt_coreutil -luuid -Wl,-rpath,$(XRT_DIR)/lib

TARGETS := hello_u250 op01_test m3_test op_round_host

hello_u250: hello_u250.cpp
op01_test: op01_test.cpp
m3_test: m3_test.cpp
op_round_host: op_round_host.cpp

%: %.cpp
	$(CXX) $(CXXFLAGS) -o $@ $< $(LDFLAGS)

.PHONY: all run clean
all: $(TARGETS)

run: hello_u250
	./hello_u250

clean:
	rm -f $(TARGETS)
