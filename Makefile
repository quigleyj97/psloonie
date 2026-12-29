PYTHON ?= python3.12
VENV   ?= .venv
BIN    := $(VENV)/bin
STAMP  := $(VENV)/.requirements-installed

ULX3S_BIT     := build/psloonie_0.1.0/ulx3s/psloonie_0.1.0.bit
ULX3S_SOURCES := psloonie.core fusesoc.conf scripts/ghdl_synth.py \
	$(shell find rtl subcores/*/rtl targets/ulx3s -type f -not -name '.*') $(wildcard subcores/*/*.core)

# FuseSoC runs scripts/ghdl_synth.py with `python3`, which must be the venv's.
export PATH := $(abspath $(BIN)):$(PATH)

.DEFAULT_GOAL := help
.PHONY: help setup libraries test build synth-ulx3s load-ulx3s flash-ulx3s clean

help:
	@awk -F ':.*## ' '/^[a-z]+:.*## / { printf "make %-8s %s\n", $$1, $$2 }' $(firstword $(MAKEFILE_LIST))

setup: $(STAMP)

$(BIN)/python:
	$(PYTHON) -m venv $(VENV)

$(STAMP): requirements.txt | $(BIN)/python
	$(BIN)/python -m pip install -r requirements.txt
	touch $@

# FuseSoC clones the libraries of fusesoc.conf that are missing.
libraries: setup
	$(BIN)/fusesoc library list

test: libraries
	$(BIN)/pytest

build: synth-ulx3s

synth-ulx3s: $(ULX3S_BIT)

# --clean because nextpnr leaves its output behind when it misses timing, and
# the next run would pack that.
$(ULX3S_BIT): $(ULX3S_SOURCES) | $(STAMP)
	$(BIN)/fusesoc run --clean --build --target ulx3s psloonie

load-ulx3s: $(ULX3S_BIT)
	openFPGALoader --board ulx3s $<

flash-ulx3s: $(ULX3S_BIT)
	openFPGALoader --board ulx3s --write-flash $<

clean:
	rm -rf build
