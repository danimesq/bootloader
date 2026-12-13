export QEMU?=qemu-system-arm
export QEMU_TIMEOUT?=8s

ENTRY_SHIM:=$(BUILD)/build/armv7-entry-shim.elf
ENTRY_SHIM_LOG:=$(BUILD)/build/armv7-entry-shim.log

all: $(ENTRY_SHIM)

$(ENTRY_SHIM): $(SOURCE)/Cargo.toml $(SOURCE)/Cargo.lock $(SOURCE)/rust-toolchain.toml $(SOURCE)/linker/armv7a-qemu-virt.ld $(SOURCE)/asm/armv7/entry.S $(shell find $(SOURCE)/src -type f)
	mkdir -p "$(dir $(ENTRY_SHIM))"
	RUSTFLAGS="-C target-cpu=cortex-a7 -C panic=abort -C link-arg=-T$(SOURCE)/linker/armv7a-qemu-virt.ld" \
	cargo rustc \
		--manifest-path="$(SOURCE)/Cargo.toml" \
		$(CARGO_ARGS) \
		--no-default-features \
		--bin armv7-entry-shim \
		-- \
		-C link-arg=--gc-sections \
		--emit link="$@"

.PHONY: qemu-smoke
qemu-smoke: $(ENTRY_SHIM)
	@set -eu; \
	status=0; \
	timeout "$(QEMU_TIMEOUT)" "$(QEMU)" \
		-machine virt,secure=off,virtualization=off,highmem=off \
		-cpu cortex-a7 \
		-smp 1 -m 128M \
		-display none -monitor none -serial stdio \
		-no-reboot -no-shutdown \
		-device loader,file="$(ENTRY_SHIM)",cpu-num=0 \
		>"$(ENTRY_SHIM_LOG)" 2>&1 || status=$$?; \
	cat "$(ENTRY_SHIM_LOG)"; \
	if ! grep -Fq "ARMV7: ENTRY SHIM ENTERED" "$(ENTRY_SHIM_LOG)"; then \
		echo "ERROR: AArch32 entry marker was not observed on the QEMU serial port" >&2; \
		exit 1; \
	fi; \
	if ! grep -Fq "ARMV7: SVC STACK READY" "$(ENTRY_SHIM_LOG)"; then \
		echo "ERROR: SVC stack-ready marker was not observed on the QEMU serial port" >&2; \
		exit 1; \
	fi; \
	if ! grep -Fq "ARMV7: FDT VALIDATED" "$(ENTRY_SHIM_LOG)"; then \
		echo "ERROR: QEMU FDT validation marker was not observed on the serial port" >&2; \
		exit 1; \
	fi; \
	if ! grep -Fq "ARMV7: FDT PRESERVED" "$(ENTRY_SHIM_LOG)"; then \
		echo "ERROR: preserved FDT marker was not observed on the serial port" >&2; \
		exit 1; \
	fi; \
	if ! grep -Fq "ARMV7: FDT SOURCE=" "$(ENTRY_SHIM_LOG)"; then \
		echo "ERROR: preserved FDT physical range was not reported on the serial port" >&2; \
		exit 1; \
	fi; \
	if ! grep -Fq "ARMV7: MEMORY MAP BUILT" "$(ENTRY_SHIM_LOG)"; then \
		echo "ERROR: ARMv7 physical memory map was not built" >&2; \
		exit 1; \
	fi; \
	if ! grep -Fq "ARMV7: MEMORY ENTRIES=" "$(ENTRY_SHIM_LOG)"; then \
		echo "ERROR: ARMv7 memory-map totals were not reported" >&2; \
		exit 1; \
	fi; \
	if ! grep -Fq "KIND=FREE" "$(ENTRY_SHIM_LOG)"; then \
		echo "ERROR: ARMv7 memory map contains no free RAM range" >&2; \
		exit 1; \
	fi; \
	if ! grep -Fq "KIND=RESERVED" "$(ENTRY_SHIM_LOG)"; then \
		echo "ERROR: ARMv7 memory map contains no reserved RAM range" >&2; \
		exit 1; \
	fi; \
	if [ "$$status" -ne 0 ] && [ "$$status" -ne 124 ]; then \
		echo "ERROR: QEMU exited unexpectedly with status $$status" >&2; \
		exit "$$status"; \
	fi


# Production loader build. Kept separate from the no-default-features entry shim.
PRODUCTION_LOADER:=$(BUILD)/build/armv7-production-loader.elf

.PHONY: production-loader
production-loader: $(PRODUCTION_LOADER)

$(PRODUCTION_LOADER): $(SOURCE)/Cargo.toml $(SOURCE)/Cargo.lock $(SOURCE)/rust-toolchain.toml $(SOURCE)/linker/armv7a-qemu-virt-production.ld $(SOURCE)/asm/armv7/production-entry.S $(shell find $(SOURCE)/src -type f)
	mkdir -p "$(dir $(PRODUCTION_LOADER))"
	RUSTFLAGS="-C target-cpu=cortex-a7 -C panic=abort -C link-arg=-T$(SOURCE)/linker/armv7a-qemu-virt-production.ld -C link-arg=--gc-sections" \
	cargo rustc \
		--manifest-path="$(SOURCE)/Cargo.toml" \
		$(CARGO_ARGS) \
		--features bootloader \
		--bin bootloader \
		-- \
		--emit link="$@"


# Allwinner H3 production loader. Separate entry/linker contract from QEMU virt.
H3_PRODUCTION_LOADER:=$(BUILD)/build/armv7-h3-production-loader.elf

.PHONY: production-loader-h3
production-loader-h3: $(H3_PRODUCTION_LOADER)

$(H3_PRODUCTION_LOADER): $(SOURCE)/Cargo.toml $(SOURCE)/Cargo.lock $(SOURCE)/rust-toolchain.toml $(SOURCE)/linker/armv7a-allwinner-h3-production.ld $(SOURCE)/asm/armv7/production-entry-h3.S $(shell find $(SOURCE)/src -type f)
	mkdir -p "$(dir $(H3_PRODUCTION_LOADER))"
	RUSTFLAGS="-C target-cpu=cortex-a7 -C panic=abort -C link-arg=-T$(SOURCE)/linker/armv7a-allwinner-h3-production.ld -C link-arg=--gc-sections" \
	cargo rustc \
		--manifest-path="$(SOURCE)/Cargo.toml" \
		$(CARGO_ARGS) \
		--features "bootloader,armv7-h3" \
		--bin bootloader \
		-- \
		--emit link="$@"
