ODIN ?= odin
CC   ?= cc
CXX  ?= g++

MIAGENT_CONFIG_DIR ?= $(HOME)/.config/miagent
GHOSTTY_COMMIT := $(shell cat scripts/ghostty-commit 2>/dev/null)
CIMGUI_CONFIG := wchar32-v1

BUILD := build
CIMGUI := third_party/cimgui
GHOSTTY := third_party/libghostty-vt

# Must match the options used to build libcimgui.a in scripts/bootstrap.sh.
CXXFLAGS := -O2 -fPIC -I$(CIMGUI)/include -DIMGUI_USE_WCHAR32
CFLAGS   := -O2 -fPIC -Wall -Wextra
CIMGUI_HEADERS := $(wildcard $(CIMGUI)/include/*.h)

# The folder picker uses the XDG desktop portal over GIO/D-Bus. Build without
# GIO if it is not installed; the UI then falls back to manual path entry.
GIO_OK := $(shell pkg-config --exists gio-2.0 2>/dev/null && echo yes)
ifeq ($(GIO_OK),yes)
GIO_CFLAGS := $(shell pkg-config --cflags gio-2.0)
GIO_LIBS   := $(shell pkg-config --libs gio-2.0)
else
GIO_CFLAGS := -DMIAGENT_NO_PORTAL
GIO_LIBS   :=
endif
PORTAL_CFLAGS := $(CFLAGS) $(GIO_CFLAGS)

LDFLAGS  := -lstdc++ -lm -lpthread -lutil -lGL -ldl -lcurl -lz $(GIO_LIBS)

SHIMS := $(BUILD)/bridge.o $(BUILD)/pty.o $(BUILD)/portal.o $(BUILD)/image.o
HARNESS_SHIMS := $(BUILD)/http.o $(BUILD)/archive.o
MCP_SHIMS := $(BUILD)/mcp_transport.o
LIBS  := $(CIMGUI)/lib/libcimgui.a $(GHOSTTY)/lib/libghostty-vt.a
ARCHIVE := $(BUILD)/libmiagent.a
HARNESS_LIB := $(BUILD)/libharness.a
MCP_LIB := $(BUILD)/libmcp.a
MCP_BRIDGE := $(BUILD)/miagent-mcp
MCP_HOST := $(BUILD)/miagent-mcp-host
CLI := $(BUILD)/miagent
MIMAIL := $(BUILD)/mimail
MIMAIL_SHIMS := $(BUILD)/sqlite.o $(BUILD)/mimail_archive.o
MIMAIL_LIB := $(BUILD)/libmimail.a
MIMAIL_LDFLAGS := $(LDFLAGS) -lsqlite3 -lzstd
CODE_RUNTIME_DIR := code-runtime
CODE_RUNTIME_LIB := $(CODE_RUNTIME_DIR)/lib/libps_runtime.a
CODE_RUNTIME_SRC := $(wildcard $(CODE_RUNTIME_DIR)/src/*.rs) $(CODE_RUNTIME_DIR)/Cargo.toml $(CODE_RUNTIME_DIR)/Cargo.lock $(CODE_RUNTIME_DIR)/rust-toolchain.toml
SHARED_SRC := $(wildcard shared/*/*.odin)

PHONY := all run debug cli test test-install clean deps distclean install install-mcp uninstall code-runtime mimail
.PHONY: $(PHONY)

all: ensure-deps $(BUILD)/miagent-desktop $(CLI) $(MCP_BRIDGE) $(MCP_HOST) $(MIMAIL)

# `make` can bootstrap itself on a fresh clone; `make deps` forces the script.
ensure-deps:
	@test -f $(CIMGUI)/lib/libcimgui.a -a -f $(GHOSTTY)/lib/libghostty-vt.a \
		-a "$$(cat $(CIMGUI)/.miagent-config 2>/dev/null)" = "$(CIMGUI_CONFIG)" \
		-a "$$(cat $(GHOSTTY)/.miagent-source 2>/dev/null)" = "$(GHOSTTY_COMMIT)" || { \
		echo "native dependencies missing or out of date, running scripts/bootstrap.sh"; \
		./scripts/bootstrap.sh; \
	}

# In-process psychoscript runtime shared with MiMail. The Rust toolchain is
# pinned by code-runtime/rust-toolchain.toml; the archive is copied out of
# cargo's target directory so the Odin foreign import path never changes.
$(CODE_RUNTIME_LIB): $(CODE_RUNTIME_SRC)
	cd $(CODE_RUNTIME_DIR) && cargo build --release
	mkdir -p $(CODE_RUNTIME_DIR)/lib
	cp $(CODE_RUNTIME_DIR)/target/release/libps_runtime.a $@

code-runtime: $(CODE_RUNTIME_LIB)

$(BUILD)/miagent-desktop: $(ARCHIVE) $(HARNESS_LIB) $(MCP_LIB) $(wildcard src/*.odin) $(wildcard src/harness/*.odin) $(wildcard src/mcp/*.odin) $(SHARED_SRC)
	$(ODIN) build src -out:$@ -extra-linker-flags:"$(LDFLAGS)"

debug: ensure-deps $(ARCHIVE) $(HARNESS_LIB) $(MCP_LIB) $(wildcard src/*.odin) $(wildcard src/harness/*.odin) $(wildcard src/mcp/*.odin) $(SHARED_SRC)
	$(ODIN) build src -debug -out:$(BUILD)/miagent-desktop -extra-linker-flags:"$(LDFLAGS)"

$(CLI): $(HARNESS_LIB) $(wildcard src/cli/*.odin) $(wildcard src/termark/*.odin) $(wildcard src/harness/*.odin) $(SHARED_SRC)
	$(ODIN) build src/cli -out:$@ -extra-linker-flags:"-lpthread -lcurl -lz"

# MiMail is the second frontend over shared/ui and shared/markdown. The store,
# Maildir source, and agent host functions arrive in M1-M6; this target proves
# the shared packages and links the same native shims as the desktop.
$(MIMAIL): ensure-deps $(ARCHIVE) $(MIMAIL_LIB) $(HARNESS_LIB) $(CODE_RUNTIME_LIB) $(wildcard mimail/*.odin) $(wildcard mimail/*/*.odin) $(SHARED_SRC)
	$(ODIN) build mimail -out:$@ -extra-linker-flags:"$(MIMAIL_LDFLAGS)"

mimail: $(MIMAIL)

cli: $(CLI)

$(BUILD)/sqlite.o: mimail/sqlite.c | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(BUILD)/mimail_archive.o: mimail/archive.c | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(MIMAIL_LIB): $(MIMAIL_SHIMS) | $(BUILD)
	rm -f $@
	ar rcs $@ $(MIMAIL_SHIMS)

$(BUILD)/bridge.o: src/bridge.c $(CIMGUI_HEADERS) | $(BUILD)
	$(CXX) $(CXXFLAGS) -c $< -o $@

$(BUILD)/pty.o: src/pty.c | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(BUILD)/portal.o: src/portal.c | $(BUILD)
	$(CC) $(PORTAL_CFLAGS) -c $< -o $@

$(BUILD)/image.o: src/image.c src/stb_image.h | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(BUILD)/http.o: src/harness/http.c | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(BUILD)/archive.o: src/harness/archive.c | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(BUILD)/mcp_transport.o: src/mcp/transport.c | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

# One merged archive keeps static link order from mattering on the Odin side.
$(ARCHIVE): $(SHIMS) $(LIBS)
	rm -rf $(BUILD)/obj
	mkdir -p $(BUILD)/obj
	cd $(BUILD)/obj && ar x ../../$(CIMGUI)/lib/libcimgui.a
	cd $(BUILD)/obj && ar x ../../$(GHOSTTY)/lib/libghostty-vt.a
	rm -f $@
	ar rcs $@ $(SHIMS) $(BUILD)/obj/*.o

$(HARNESS_LIB): $(HARNESS_SHIMS)
	rm -f $@
	ar rcs $@ $(HARNESS_SHIMS)

$(MCP_LIB): $(MCP_SHIMS)
	rm -f $@
	ar rcs $@ $(MCP_SHIMS)

$(MCP_BRIDGE): $(MCP_LIB) $(wildcard src/mcp/*.odin) $(wildcard src/mcptool/*.odin) $(SHARED_SRC)
	$(ODIN) build src/mcptool -out:$@ -extra-linker-flags:"-lpthread -lcurl -lz"

$(MCP_HOST): $(MCP_LIB) $(wildcard src/mcp/*.odin) $(wildcard src/host/*.odin) $(SHARED_SRC)
	$(ODIN) build src/host -out:$@ -extra-linker-flags:"-lpthread -lcurl -lz"

$(BUILD):
	mkdir -p $@

run: all
	./$(BUILD)/miagent-desktop

test: all test-install $(CODE_RUNTIME_LIB) $(MIMAIL_LIB)
	$(ODIN) test code-runtime/odin -extra-linker-flags:"-lpthread -ldl -lm"
	$(ODIN) test shared/ui -extra-linker-flags:"$(LDFLAGS)"
	$(ODIN) test shared/markdown -extra-linker-flags:"$(LDFLAGS)"
	$(ODIN) test shared/turnview -extra-linker-flags:"$(LDFLAGS)"
	$(ODIN) test shared/sessions
	$(ODIN) test shared/jsonutil
	$(ODIN) test shared/textutil
	$(ODIN) test mimail/store -extra-linker-flags:"-lsqlite3"
	$(ODIN) test mimail/maildir
	$(ODIN) test mimail/mime
	$(ODIN) test mimail/ingest -extra-linker-flags:"-lsqlite3 -lzstd -lpthread -ldl -lm"
	$(ODIN) test mimail/archive -extra-linker-flags:"-lzstd"
	$(ODIN) test mimail/mailhost -extra-linker-flags:"-lsqlite3 -lpthread -ldl -lm"
	$(ODIN) test mimail/rules -extra-linker-flags:"-lsqlite3 -lpthread -ldl -lm"
	$(ODIN) test mimail/quickrule -extra-linker-flags:"-lsqlite3 -lpthread -ldl -lm"
	$(ODIN) test mimail/notify
	$(ODIN) test mimail/config -define:ODIN_TEST_THREADS=1
	$(ODIN) test mimail/ssh
	$(ODIN) test mimail -define:ODIN_TEST_THREADS=1 -extra-linker-flags:"$(MIMAIL_LDFLAGS)"
	$(ODIN) test mimail/clef -extra-linker-flags:"-lcurl -lz"
	$(ODIN) test mimail/triage -extra-linker-flags:"-lsqlite3 -lcurl -lz"
	$(ODIN) test mimail/brief -extra-linker-flags:"-lsqlite3 -lcurl -lz"
	$(ODIN) test mimail/agent -extra-linker-flags:"-lsqlite3 -lcurl -lz -lpthread -ldl -lm"
	$(ODIN) test mimail/send -extra-linker-flags:"-lsqlite3 -lpthread -ldl -lm -lcurl -lz"
	$(ODIN) test mimail/htmlsafe
	$(ODIN) test src/termark
	$(ODIN) test src/harness -define:ODIN_TEST_THREADS=1 -extra-linker-flags:"-lcurl -lz"
	$(ODIN) test src -extra-linker-flags:"$(LDFLAGS)"
	./tests/skills_test.sh
	./tests/bash_test.sh
	./tests/mcp_test.sh
	./tests/models_test.sh
	./tests/ratelimit_test.sh

test-install: all
	./tests/install_test.sh

deps:
	./scripts/bootstrap.sh

# Install the desktop app, MiMail, CLI, MCP binaries, prompts, tools, and docs
# into the user configuration directory. Paths can be overridden with
# MIAGENT_CONFIG_DIR and MIAGENT_BIN_DIR; see ./install.sh --help.
install:
	./install.sh

# Remove only the launcher symlinks; the configuration directory is preserved.
uninstall:
	./uninstall.sh

# Optional: install the bridge where the CLI and desktop can discover it even
# when they are not run from the build directory.  The desktop also finds the
# binaries next to itself, so this is mainly for the MiAgent CLI.
install-mcp: $(MCP_BRIDGE) $(MCP_HOST)
	mkdir -p "$(MIAGENT_CONFIG_DIR)/bin" "$(MIAGENT_CONFIG_DIR)/tools"
	cp $(MCP_BRIDGE) $(MCP_HOST) "$(MIAGENT_CONFIG_DIR)/bin/"
	cp $(MCP_BRIDGE) "$(MIAGENT_CONFIG_DIR)/tools/miagent-mcp"

clean:
	rm -rf $(BUILD)
	rm -f $(CODE_RUNTIME_LIB)

distclean: clean
	rm -rf .deps third_party
	rm -rf $(CODE_RUNTIME_DIR)/target
