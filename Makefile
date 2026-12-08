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

VORTEX_DIR ?=
VORTEX_RTL := $(VORTEX_DIR)/hw/rtl
VORTEX_TOP := tb_icc_vortex_read_link
.PHONY: vortex-test
vortex-test:
	test -f "$(VORTEX_RTL)/mem/VX_mem_bus_if.sv"
	mkdir -p $(BUILD)/vortex_headers
	python3 "$(VORTEX_DIR)/ci/gen_config.py" --config "$(VORTEX_DIR)/VX_config.toml" 		--format verilog --xlen 32 --output $(BUILD)/vortex_headers/VX_config.vh
	python3 "$(VORTEX_DIR)/ci/gen_config.py" --config "$(VORTEX_DIR)/VX_types.toml" 		--format verilog --resolved --xlen 32 --output $(BUILD)/vortex_headers/VX_types.vh
	$(VERILATOR) --binary --timing --assert -j $(JOBS) --top-module $(VORTEX_TOP) 		--Mdir $(BUILD)/vortex -DVX_CFG_XLEN=32 -I$(BUILD)/vortex_headers -I"$(VORTEX_RTL)" 		"$(VORTEX_RTL)/VX_gpu_pkg.sv" "$(VORTEX_RTL)/mem/VX_mem_bus_if.sv" 		$(RTL) rtl/icc_vortex_read_link.sv tb/tb_icc_vortex_read_link.sv
	$(BUILD)/vortex/V$(VORTEX_TOP)

JASPER ?= jg
JASPER_FLAGS ?= -batch
FORMAL_PROFILE ?= small
FORMAL_BUILD := $(BUILD)/formal/$(FORMAL_PROFILE)

.PHONY: formal
formal:
	mkdir -p "$(FORMAL_BUILD)"
	cd "$(FORMAL_BUILD)" && ICC_ROOT="$(CURDIR)" ICC_PROFILE="$(FORMAL_PROFILE)" VORTEX_DIR="$(VORTEX_DIR)" \
		"$(JASPER)" $(JASPER_FLAGS) "$(abspath formal/run_jasper.tcl)"
