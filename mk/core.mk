# mk/core.mk -- included by the Makefile; not a makefile of its own.
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Compiler flags, the core library (lwext4, the shim, crypto) and the
# targets every other part builds on: all, help, core, clean.

# --- lwext4 tuning -----------------------------------------------------------
# CONFIG_USE_DEFAULT_CFG   : skip lwext4's generated/ header, use its defaults
# CONFIG_BLOCK_DEV_CACHE_SIZE: lwext4 defaults to 8 blocks (sized for MCUs);
#                            a desktop volume needs a real metadata cache
# CONFIG_DEBUG_PRINTF      : silence stdout; diagnostics go through ext4b_set_logger
#
# EXT_FINCOM_IGNORED adds metadata_csum_seed (0x2000) to the INCOMPAT bits
# lwext4 tolerates. Modern mke2fs enables it by default. lwext4 has no notion of
# s_checksum_seed and always derives the seed from the UUID, which is correct
# exactly while the two still agree -- ext4b_probe() verifies that and forces
# read-only when they diverge, so tolerating the bit here is safe.
# Requires lwext4 change 0001 (docs/lwext4-changes.md), which guards the macro.
# Overridable so that cache pressure is a dimension the tests can vary. lwext4
# writes a dirty buffer out when the cache fills, and whether it does that
# before or after the transaction owning it has committed is a correctness
# question -- one that only shows up under pressure, which a large cache hides.
BCACHE_BLOCKS ?= 1024

LWEXT4_DEFS := -DCONFIG_USE_DEFAULT_CFG=1 \
               -DCONFIG_BLOCK_DEV_CACHE_SIZE=$(BCACHE_BLOCKS) \
               -DCONFIG_DEBUG_PRINTF=0 \
               -DCONFIG_DEBUG_ASSERT=1 \
               -D'EXT_FINCOM_IGNORED=(EXT4_FINCOM_RECOVER | EXT4_FINCOM_MMP | EXT4_FINCOM_BG_USE_META_CSUM)'

INCLUDES := -I$(LWEXT4_DIR)/include -I$(LWEXT4_DIR)/include/misc -I$(SHIM_DIR) -I$(CRYPTO_DIR) -I$(LVM_DIR)

# Shared/ is compiled into both the extension and the container app. It holds
# what they have in common and cannot pass between them any other way -- an app
# extension has no IPC back to its host: the keychain items an encrypted
# volume's master key travels in, and the volume events the extension writes
# because it has no other way to tell anybody anything.
SHARED_SRCS := $(wildcard Shared/*.swift)

# The event store, driven directly by a test.
#
# Nearly everything that can be wrong with that store -- a half-written file
# the app reads mid-write, a log that grows without bound, a label off a
# stranger's disk that becomes a path, a schema that does not survive a round
# trip -- has nothing to do with FSKit and needs no mounted volume, no
# installed extension and nobody to approve anything. This binary links the
# same Shared/ sources both bundles do and exercises them offline.
#
# Never shipped: nothing in the app or the appex links it. macOS only, because
# there is no swiftc on the Linux oracle runner; the suite skips there.
ifeq ($(HOST_OS),Linux)
  EVENT_PROBE :=
else
  EVENT_PROBE := $(BUILD)/bin/event_probe
endif

ifeq ($(CONFIG),debug)
  OPT := -O0 -g -fsanitize=address,undefined
else ifeq ($(CONFIG),cov)
  # Source-level coverage for the fuzz harness: same compiler, same target,
  # but LLVM's instrumentation-based profiling instead of the sanitizers, so
  # the HTML report shows which LINES a campaign reached rather than only
  # which functions. Sanitizers are off deliberately -- a coverage report is
  # a map, not a bug hunt, and ASan's shadow triples the run time of a sweep
  # over the whole corpus.
  FUZZ_CC ?= /opt/homebrew/opt/llvm/bin/clang
  CC      := $(FUZZ_CC)
  OPT     := -O1 -g -fprofile-instr-generate -fcoverage-mapping \
             -fsanitize=fuzzer-no-link
else ifeq ($(CONFIG),fuzz)
  # The in-process libFuzzer harness, and only it.
  #
  # Apple's Command Line Tools clang ships no libclang_rt.fuzzer_osx.a, so
  # -fsanitize=fuzzer fails at link; it accepts -fsanitize=fuzzer-no-link and
  # the coverage flags at compile time, but there is nothing to link against.
  # Homebrew's LLVM ships the runtime and builds, links and runs the target
  # against the CLT SDK. So this configuration is the one place in the build
  # that needs a second compiler, and `make validate` never reaches it.
  #
  # -fsanitize=fuzzer-no-link on the *core* objects is the whole point: that
  # is what gives libFuzzer edge coverage inside lwext4 rather than only
  # inside the harness. -O1 is ASan's throughput sweet spot.
  #
  # Nothing built here can reach the shipping extension: objects and libraries
  # carry the CONFIG in their path (see OBJ below), so build/obj/fuzz and
  # build/lib/fuzz are a world of their own, and the appex rule refuses to
  # link anything but a release core.
  FUZZ_CC ?= /opt/homebrew/opt/llvm/bin/clang
  CC      := $(FUZZ_CC)
  #
  # -fno-sanitize-recover=undefined is not a detail. By default UBSan PRINTS
  # "runtime error: ..." and carries on, so a campaign finds undefined
  # behaviour, says so once in a log nobody reads, writes no artifact, and
  # reports itself green. The first 30-second run here did exactly that with
  # a null-pointer offset in the xattr parser. Fatal, so it becomes a crash
  # with the input attached, like every other finding.
  OPT     := -O1 -g -fno-omit-frame-pointer \
             -fsanitize=address,undefined -fno-sanitize-recover=undefined \
             -fsanitize=fuzzer-no-link
else
  OPT := -O2 -g
endif

# Which source a running binary was built from. The signed-bundle CDHash that
# check_install_freshness.sh compares cannot be embedded in the binary it
# signs, and a stale installed extension has now cost three debugging sessions
# -- most recently a field log line that looked like today's build and was not.
# Against HEAD, so staged edits count too; and since lwext4 stopped being a
# submodule, an edit to it counts -- the old `ignore = dirty` hid every one.
BUILD_ID := $(shell git rev-parse --short HEAD 2>/dev/null || echo unknown)$(shell git diff --quiet HEAD 2>/dev/null || echo -dirty)

# EXTRA_CFLAGS is an injection point for one-off diagnostic builds, e.g.
#   make EXTRA_CFLAGS=-DCONFIG_DEBUG_PRINTF=1 tools
# Changing it does not invalidate objects, so clear build/obj when switching.
CFLAGS := $(OPT) -fno-common -Wall $(INCLUDES) $(LWEXT4_DEFS) -DEXT4B_BUILD_ID=\"$(BUILD_ID)\" $(EXTRA_CFLAGS)
# lwext4 is third-party embedded C; its warnings are not actionable for us.
# -Wno-everything is clang's spelling and gcc does not have it: gcc accepts the
# option and then complains about it inside every later diagnostic, which is
# noisier than not passing it at all. -w means the same thing to both.
ifeq ($(HOST_OS),Linux)
  NO_WARN := -w
else
  NO_WARN := -Wno-everything
endif
# Silenced, except for the one warning that is a bug in this project's own
# changes to that code: a call to a function with no declaration in scope.
# GCC 14 and later refuse it outright, so the Linux job failed to build on
# 2026-11-26 -- lwext4 0092 called ext4_xattr_release_block from ext4_fs.c
# without its header -- while Apple clang, under -Wno-everything, compiled it
# as a call to an int-returning function of unknown arguments. Made an error
# here, so the Mac stops it before a runner does.
IMPLICIT_DECL := -Werror=implicit-function-declaration
LWEXT4_CFLAGS := $(CFLAGS) $(NO_WARN) $(IMPLICIT_DECL)
SHIM_CFLAGS   := $(CFLAGS) -Wextra -Wno-unused-parameter

# Which system this build runs on. macOS is the product. Linux is the oracle:
# the CI job that takes what this driver wrote, mounts it with the real ext4
# and reports whether the kernel agrees. Only tools/ is built there -- there is
# no FSKit to link against and no extension to sign, and `make app` on Linux
# says that rather than failing somewhere in swiftc.
#
# Two things differ, and they are the only two. There is no -target: the
# oracle runs on whatever the runner is, x86_64 today and arm64 whenever
# GitHub makes that the default, and naming an architecture here would be
# choosing one for no reason. And the core needs -lcrypto, because
# Core/crypto/crypto_portable.h reaches OpenSSL where macOS has CommonCrypto.
ifeq ($(HOST_OS),Linux)
  TARGET_FLAG :=
  CORE_LDLIBS := -lcrypto
else
  TARGET_FLAG := -target arm64-apple-macos$(DEPLOY_TARGET)
  CORE_LDLIBS :=
endif

ifneq ($(filter $(CONFIG),fuzz cov),)
  # Homebrew clang has no default macOS SDK: without this it finds no
  # <stdio.h> at all, which reads as the project failing to compile rather
  # than as a missing -isysroot. Appended after TARGET_FLAG is defined, not
  # inside the OPT block above, because that block runs before this line and a
  # `+=` there would be overwritten by this assignment.
  FUZZ_SDK    := $(shell xcrun --show-sdk-path)
  TARGET_FLAG += -isysroot $(FUZZ_SDK)
endif

# Objects and libraries carry the CONFIG in their path. Two reasons:
#
#  * A debug/ASan object must never silently link into a release appex. When
#    objects all landed in build/obj/, `make tools CONFIG=debug` then `make
#    app` linked the -O0 instrumented core into the shipping extension,
#    because make saw the objects as up to date.
#  * Only the *shim* differs between the shipping and test builds: lwext4,
#    crypto and argon2 objects are profile-independent, so they are compiled
#    once per config and shared by both libraries. The shim is compiled twice
#    -- plain for shipping, and with EXT4B_TEST_HOOKS for the tools, which is
#    how the orphan-inspection hooks (and any getenv) stay out of the appex's
#    symbol set entirely.
OBJ := $(BUILD)/obj/$(CONFIG)

LWEXT4_SRCS := $(wildcard $(LWEXT4_DIR)/src/*.c)
LWEXT4_OBJS := $(patsubst $(LWEXT4_DIR)/src/%.c,$(OBJ)/lwext4/%.o,$(LWEXT4_SRCS))

SHIM_NAMES     := ext4_bridge ext4_probe ext4_read ext4_namespace ext4_write ext4_check
SHIM_OBJS      := $(patsubst %,$(OBJ)/shim/%.o,$(SHIM_NAMES))
SHIM_TEST_OBJS := $(patsubst %,$(OBJ)/shim-test/%.o,$(SHIM_NAMES))

# Block-level decryption, for ext4 inside a LUKS container. It sits below the
# filesystem, decorating the same read/write/flush callbacks ext4b_device_create
# already takes, so lwext4 never learns that anything is encrypted.
CRYPTO_SRCS := $(wildcard $(CRYPTO_DIR)/*.c)
CRYPTO_OBJS := $(patsubst $(CRYPTO_DIR)/%.c,$(OBJ)/crypto/%.o,$(CRYPTO_SRCS))

# Argon2, vendored unmodified for LUKS2 key derivation; see
# Core/crypto/argon2/README.md. Third-party, so its warnings are silenced the
# same way lwext4's are -- they are not ours to act on.
ARGON2_DIR  := $(CRYPTO_DIR)/argon2
ARGON2_SRCS := $(ARGON2_DIR)/argon2.c $(ARGON2_DIR)/core.c $(ARGON2_DIR)/ref.c \
               $(ARGON2_DIR)/thread.c $(ARGON2_DIR)/encoding.c \
               $(ARGON2_DIR)/blake2/blake2b.c
ARGON2_OBJS := $(patsubst $(CRYPTO_DIR)/%.c,$(OBJ)/crypto/%.o,$(ARGON2_SRCS))
ARGON2_CFLAGS := $(CFLAGS) $(NO_WARN) $(IMPLICIT_DECL) -I$(ARGON2_DIR)

# LVM2: reads a volume group's metadata off its one physical volume and maps a
# linear logical volume's offsets onto it, with the same callback shape as the
# LUKS device, so an LV can sit between lwext4 and the media (or LUKS). Read
# only: the mapper refuses writes. See docs/ENVELOPE.md, "LVM logical volumes".
LVM_SRCS := $(wildcard $(LVM_DIR)/*.c)
LVM_OBJS := $(patsubst $(LVM_DIR)/%.c,$(OBJ)/lvm/%.o,$(LVM_SRCS))

# The shipping library (shim built plain) and the test library (shim built
# with EXT4B_TEST_HOOKS). lwext4/crypto/argon2 objects are shared.
CORE_LIB      := $(BUILD)/lib/$(CONFIG)/libext4core.a
CORE_TEST_LIB := $(BUILD)/lib/$(CONFIG)/libext4core-test.a

.PHONY: help all core test-docs test-setup fuzz-triage-oom clean test test-asan test-crash test-diff test-format test-prealloc test-newfs test-diskutil test-revoke test-bounds test-fuzz test-fuzz-regressions test-reorder test-crypto test-events test-envelope test-orphan test-luks test-eio test-enospc test-csum test-fragmentation test-scale soak test-mount-crash test-mount-data test-mount-luks test-replay-speed test-kill-recovery test-pull check-extension check-signing check-ship-surface lint validate validate-asan tools entitlements extension app sign install typecheck install-diskutil uninstall-diskutil uninstall-barrier preflight prepare-device dmg notarize staple ci-offline ci-linux release changelog-draft check-release release-notes uninstall test-uninstall print-fuzz-flags fuzz-build fuzz fuzz-rw fuzz-repro fuzz-minimize fuzz-merge fuzz-lvm fuzz-lvm-build fuzz-lvm-merge fuzz-check fuzz-cov fuzz-cov-gate check-lwext4 lwext4-diff

all: app  ## build Ext4Mac.app with the FSKit extension inside (same as app)

# The targets a person types, one line each, read out of the `##` comment on
# the target line so the list cannot drift from the Makefile it describes.
help:  ## this list
	@awk 'BEGIN { FS = ":.*  ## " } /^[a-zA-Z0-9_-]+:.*  ## / { printf "  %-20s %s\n", $$1, $$2 }' $(MAKEFILE_LIST)

# Core/lwext4 is tracked files now, so this can only fail on a checkout that
# still has the old submodule's leftovers in the way.
check-lwext4:
	@test -f $(LWEXT4_DIR)/include/ext4.h || { \
	  echo "error: $(LWEXT4_DIR) is empty. lwext4 is tracked in this repository,"; \
	  echo "  not a submodule: run 'git submodule deinit -f Core/lwext4', then"; \
	  echo "  'git checkout -- Core/lwext4'."; \
	  exit 1; }

core: check-lwext4 $(CORE_LIB)

# lwext4 is an in-tree fork (Core/lwext4/FORK.md), tracked like the shim, so
# make's own timestamps rebuild what changed and `git status` shows every
# edit. Until 2026-09 it was a submodule plus 79 patch files applied at build
# time, with a stamp file standing in for "the tree you compile is the tree a
# clone gets". The stamp rule was rewritten five times, and once let a clone
# build a driver with no journal write barrier. docs/lwext4-changes.md is the
# ledger of every change and why; this is how much.
lwext4-diff:  ## what Core/lwext4 changes against the upstream it was imported from
	@base=$$(git rev-parse -q --verify 'lwext4-upstream-58bcf89a^{commit}' 2>/dev/null \
	  || git log -1 --format=%H --grep='^lwext4 vendor: import upstream 58bcf89a'); \
	  test -n "$$base" || { echo "lwext4-diff: the upstream import commit is not in this clone"; exit 1; }; \
	  git diff --stat "$$base" -- $(LWEXT4_DIR)

# The header dependency is not decoration. A struct in ext4_journal.h grew a
# field during development; only ext4_journal.o was rebuilt, every other
# object kept the old layout, and the result was a binary that segfaulted --
# silently, when its output was piped -- while a test sweep read its
# untouched images as a clean pass.
LWEXT4_HEADERS := $(wildcard $(LWEXT4_DIR)/include/*.h $(LWEXT4_DIR)/include/misc/*.h)

# What decides the object code, and nothing that does not: when any of it
# changes -- DEPLOY_TARGET, OPT, EXTRA_CFLAGS, the lwext4 defines -- every
# object of this CONFIG rebuilds. Before this, a flag change rebuilt nothing:
# raising DEPLOY_TARGET left the core full of objects built for the old floor,
# and a red-first build with EXTRA_CFLAGS stayed in place after the flag was
# gone. The build id is left out, because it changes on every commit and would
# rebuild the world; the shim objects follow it through .build-id instead.
# Quotes are dropped from the recorded text: it is compared, never executed.
CFLAGS_NOW := $(subst ",,$(subst ',,$(CC)|$(TARGET_FLAG)|$(OPT)|$(INCLUDES)|$(LWEXT4_DEFS)|$(NO_WARN)|$(EXTRA_CFLAGS)))
$(OBJ)/.cflags: FORCE
	@mkdir -p $(dir $@)
	@printf '%s' '$(CFLAGS_NOW)' | cmp -s - $@ 2>/dev/null || printf '%s' '$(CFLAGS_NOW)' > $@

$(OBJ)/lwext4/%.o: $(LWEXT4_DIR)/src/%.c $(LWEXT4_HEADERS) $(OBJ)/.cflags
	@mkdir -p $(dir $@)
	$(CC) $(TARGET_FLAG) $(LWEXT4_CFLAGS) -c $< -o $@

# Shipping shim: no test hooks, no getenv.
# The build id is compiled in, so these have to rebuild when the revision
# changes even though no source file did -- otherwise the log lines keep
# naming the commit they were first built at while the re-stamped plists name
# the current one, and a hardware session reads as fresh when it is not.
$(OBJ)/shim/%.o: $(SHIM_DIR)/%.c $(SHIM_DIR)/ext4_bridge.h $(LWEXT4_HEADERS) $(BUILD)/.build-id $(OBJ)/.cflags
	@mkdir -p $(dir $@)
	$(CC) $(TARGET_FLAG) $(SHIM_CFLAGS) -c $< -o $@

# Test shim: EXT4B_TEST_HOOKS exposes the orphan-inspection API the suites use.
$(OBJ)/shim-test/%.o: $(SHIM_DIR)/%.c $(SHIM_DIR)/ext4_bridge.h $(LWEXT4_HEADERS) $(BUILD)/.build-id $(OBJ)/.cflags
	@mkdir -p $(dir $@)
	$(CC) $(TARGET_FLAG) $(SHIM_CFLAGS) -DEXT4B_TEST_HOOKS=1 -c $< -o $@

$(OBJ)/crypto/argon2/%.o: $(ARGON2_DIR)/%.c $(OBJ)/.cflags
	@mkdir -p $(dir $@)
	$(CC) $(TARGET_FLAG) $(ARGON2_CFLAGS) -c $< -o $@

$(OBJ)/crypto/%.o: $(CRYPTO_DIR)/%.c $(OBJ)/.cflags
	@mkdir -p $(dir $@)
	$(CC) $(TARGET_FLAG) $(SHIM_CFLAGS) -I$(ARGON2_DIR) -c $< -o $@

$(OBJ)/lvm/%.o: $(LVM_DIR)/%.c $(LVM_DIR)/lvm.h $(SHIM_DIR)/ext4_bridge.h $(OBJ)/.cflags
	@mkdir -p $(dir $@)
	$(CC) $(TARGET_FLAG) $(SHIM_CFLAGS) -c $< -o $@

$(CORE_LIB): $(LWEXT4_OBJS) $(SHIM_OBJS) $(CRYPTO_OBJS) $(ARGON2_OBJS) $(LVM_OBJS)
	@mkdir -p $(dir $@)
	@rm -f $@
	ar rcs $@ $^
	@echo "built $@"

$(CORE_TEST_LIB): $(LWEXT4_OBJS) $(SHIM_TEST_OBJS) $(CRYPTO_OBJS) $(ARGON2_OBJS) $(LVM_OBJS)
	@mkdir -p $(dir $@)
	@rm -f $@
	ar rcs $@ $^
	@echo "built $@"
