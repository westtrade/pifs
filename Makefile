# pi-fs: hybrid pi/raw storage.
#
# V is invoked through `$V` so a different toolchain can be selected without
# editing this file. Every target writes its binary under bin/ because this
# environment mounts the V install read-only and some tool paths fail there.

V ?= v
OUT ?= bin
TEST_RANGE ?= 16384

.PHONY: all build test test-pi test-raw test-index test-search test-storage test-cli bench clean fmt

all: build

build:
	@mkdir -p $(OUT)
	$(V) -o $(OUT)/pifs cmd/pifs
	@echo "built $(OUT)/pifs"

# `v test` needs a writable output path here, hence -o.
test: test-pi test-raw test-index test-search test-storage test-cli

test-pi:
	@mkdir -p $(OUT)
	$(V) -o $(OUT)/t_pi test pi/

test-raw:
	@mkdir -p $(OUT)
	$(V) -o $(OUT)/t_raw test raw/

test-index:
	@mkdir -p $(OUT)
	$(V) -o $(OUT)/t_index test index/

test-search:
	@mkdir -p $(OUT)
	$(V) -o $(OUT)/t_search test search/

test-storage:
	@mkdir -p $(OUT)
	$(V) -o $(OUT)/t_storage test storage/

test-cli:
	@mkdir -p $(OUT)
	$(V) -o $(OUT)/t_cli test tests/

bench: build
	@mkdir -p $(OUT)
	$(V) -o $(OUT)/bench_scan tools/bench_scan.v
	$(OUT)/bench_scan

fmt:
	@mkdir -p $(OUT)
	$(V) -o $(OUT)/vfmt fmt -w pi/ raw/ index/ search/ storage/ cmd/ tools/ tests/

clean:
	rm -rf $(OUT) tests/tmp
