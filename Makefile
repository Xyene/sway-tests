CC ?= gcc
WAYLAND_SCANNER ?= wayland-scanner
PKG_CONFIG ?= pkg-config
WLR_PROTOCOLS_DIR ?= /work/wlroots/protocol
SWAY_ROOT ?= /work/artifacts/opt/sway-dev

CFLAGS_DEPS := $(shell $(PKG_CONFIG) --cflags wayland-client xkbcommon)
LIBS := $(shell $(PKG_CONFIG) --libs wayland-client xkbcommon)
CFLAGS ?= -std=gnu11 -O2 -Wall -Wextra -Werror
ALL_CFLAGS = $(CFLAGS) $(CFLAGS_DEPS) -Ibuild

BIN := bin/sway-xtest-shim

PROTO_VK_XML := $(WLR_PROTOCOLS_DIR)/virtual-keyboard-unstable-v1.xml
PROTO_VP_XML := $(WLR_PROTOCOLS_DIR)/wlr-virtual-pointer-unstable-v1.xml

PROTO_VK_H := build/virtual-keyboard-unstable-v1-client-protocol.h
PROTO_VK_C := build/virtual-keyboard-unstable-v1-protocol.c
PROTO_VP_H := build/wlr-virtual-pointer-unstable-v1-client-protocol.h
PROTO_VP_C := build/wlr-virtual-pointer-unstable-v1-protocol.c

OBJS := build/sway-xtest-shim.o \
	build/virtual-keyboard-unstable-v1-protocol.o \
	build/wlr-virtual-pointer-unstable-v1-protocol.o

.PHONY: all clean wlfz-client wlfz-clean

all: $(BIN)

build bin:
	mkdir -p $@

$(PROTO_VK_H): $(PROTO_VK_XML) | build
	$(WAYLAND_SCANNER) client-header $< $@

$(PROTO_VK_C): $(PROTO_VK_XML) | build
	$(WAYLAND_SCANNER) private-code $< $@

$(PROTO_VP_H): $(PROTO_VP_XML) | build
	$(WAYLAND_SCANNER) client-header $< $@

$(PROTO_VP_C): $(PROTO_VP_XML) | build
	$(WAYLAND_SCANNER) private-code $< $@

build/sway-xtest-shim.o: src/sway-xtest-shim.c $(PROTO_VK_H) $(PROTO_VP_H) | build
	$(CC) $(ALL_CFLAGS) -c $< -o $@

build/%-protocol.o: build/%-protocol.c build/%-client-protocol.h | build
	$(CC) $(ALL_CFLAGS) -c $< -o $@

$(BIN): $(OBJS) | bin
	$(CC) $(ALL_CFLAGS) $(OBJS) -o $@ $(LIBS)

clean:
	rm -f build/*.c build/*.h build/*.o $(BIN)

# wl-fuzzer's program interpreter, built from the pinned submodule (see
# README.md, "Wayland client tests"). The binary stays in the submodule's
# build directory, next to the sway target's ctl allowlist it reads.
WLFZ_DIR := third_party/wl-fuzzer

wlfz-client:
	@test -f $(WLFZ_DIR)/client/Makefile || { \
		echo "error: $(WLFZ_DIR) is empty; run: git submodule update --init $(WLFZ_DIR)" >&2; \
		exit 1; }
	$(MAKE) -C $(WLFZ_DIR)/client TARGET=sway

wlfz-clean:
	$(MAKE) -C $(WLFZ_DIR)/client distclean
