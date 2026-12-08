VERILATOR ?= verilator
JOBS ?= 2
BUILD ?= build
RTL := rtl/icc_read_coalescer.sv
TEST := tb/tb_icc_read_coalescer.sv
TOP := tb_icc_read_coalescer

.PHONY: all lint test
all: test

lint:
	$(VERILATOR) --lint-only -Wall --top-module icc_read_coalescer $(RTL)

$(BUILD)/V$(TOP): $(RTL) $(TEST)
	mkdir -p $(BUILD)
	$(VERILATOR) --binary --timing --assert -j $(JOBS) --top-module $(TOP) 		--Mdir $(BUILD) $(RTL) $(TEST)

test: $(BUILD)/V$(TOP)
	$(BUILD)/V$(TOP)

JASPER ?= jg
JASPER_FLAGS ?= -batch
FORMAL_PROFILE ?= small
FORMAL_BUILD := $(BUILD)/formal/$(FORMAL_PROFILE)

.PHONY: formal
formal:
	mkdir -p "$(FORMAL_BUILD)"
	cd "$(FORMAL_BUILD)" && ICC_ROOT="$(CURDIR)" ICC_PROFILE="$(FORMAL_PROFILE)" \
		"$(JASPER)" $(JASPER_FLAGS) "$(abspath formal/run_jasper.tcl)"
