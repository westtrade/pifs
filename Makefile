# pi-fs: hybrid pi/raw storage.
#
# V is invoked through `$V` so a different toolchain can be selected without
# editing this file. Every target writes its binary under bin/ because this
# environment mounts the V install read-only and some tool paths fail there.

V ?= v
OUT ?= bin
TEST_RANGE ?= 16384

.PHONY: all build test test-pi test-raw test-index test-search test-storage test-cli bench image disk clean fmt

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

# image: demonstrate the store as a mountable read-only filesystem.
#
# The store itself has no filenames and no directory tree, so it cannot be
# mounted directly. This target assembles a chosen block range back into a file,
# puts it in a directory tree, and packs that tree as squashfs -- which the
# kernel exposes as an ordinary read-only filesystem. Everything the store
# contributes is the export step; squashfs is the kernel's own format, not
# something this project has to implement or trust.
#
#   make image FILE=path/to/Readme.txt
#
# Needs mksquashfs (squashfs-tools). Mounting uses squashfuse (unprivileged) or
# `mount -t squashfs` as root.
FILE ?= README.md
IMAGE_DIR ?= $(OUT)/image
IMAGE_NAME ?= Readme.txt

# squashfs has no volume-label field in its superblock, so the desktop shows it
# as "Volume 4.1 KB" with no way to name it. `make disk` builds an ISO instead:
# ISO 9660 carries a volume label (Joliet, so non-ASCII survives), and it is
# read-only by construction just like squashfs. Needs xorriso.
LABEL ?= Жесткий диск π

image: build
	@rm -rf $(IMAGE_DIR) && mkdir -p $(IMAGE_DIR)/tree
	@./$(OUT)/pifs put $(IMAGE_DIR)/store $(FILE) --block 1 --end $(TEST_RANGE) > $(IMAGE_DIR)/blocks.txt
	@first=$$(head -1 $(IMAGE_DIR)/blocks.txt | cut -f1); \
	 last=$$(tail -1 $(IMAGE_DIR)/blocks.txt | cut -f1); \
	 ./$(OUT)/pifs export $(IMAGE_DIR)/store $$first $$last $(IMAGE_DIR)/tree/$(IMAGE_NAME) >/dev/null && \
	 echo "exported block range $$first..$$last"
	@mksquashfs $(IMAGE_DIR)/tree $(IMAGE_DIR)/$(IMAGE_NAME).sqfs -noappend -comp gzip -quiet -no-progress
	@echo "image: $(IMAGE_DIR)/$(IMAGE_NAME).sqfs"
	@echo "mount:  squashfuse $(IMAGE_DIR)/$(IMAGE_NAME).sqfs /mnt/point"

# disk: same export, but wrapped in a labelled ISO so the desktop can name it.
disk: image
	@xorriso -as mkisofs -o $(IMAGE_DIR)/$(IMAGE_NAME).iso -V "$(LABEL)" -J -r -no-pad $(IMAGE_DIR)/tree 2>/dev/null
	@echo "disk:   $(IMAGE_DIR)/$(IMAGE_NAME).iso"
	@echo "mount:  udisksctl loop-setup -f $(IMAGE_DIR)/$(IMAGE_NAME).iso   # auto-mounts, appears in the volume list"

fmt:
	@mkdir -p $(OUT)
	$(V) -o $(OUT)/vfmt fmt -w pi/ raw/ index/ search/ storage/ cmd/ tools/ tests/

clean:
	rm -rf $(OUT) tests/tmp
