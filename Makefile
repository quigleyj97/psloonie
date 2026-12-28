PYTHON ?= python3.12
VENV   ?= .venv
BIN    := $(VENV)/bin
STAMP  := $(VENV)/.requirements-installed

# FuseSoC runs scripts/ghdl_synth.py with `python3`, which must be the venv's.
export PATH := $(abspath $(BIN)):$(PATH)

.DEFAULT_GOAL := help
.PHONY: help setup libraries test build program flash clean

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

synth-ulx3s: setup
	$(BIN)/fusesoc run --build --target ulx3s psloonie

flash-ulx3s: build
	openFPGALoader --board ulx3s --write-flash build/psloonie_*/ulx3s/*.bit

clean:
	rm -rf build
