# mk/app.mk -- included by the Makefile; not a makefile of its own.
# SPDX-License-Identifier: GPL-3.0-or-later
#
# The FSKit extension and the container app, and the resources they carry.

# --- FSKit extension ---------------------------------------------------------

APP_NAME   := Ext4Mac
EXT_NAME   := Ext4FS
BUNDLE_ID  := dev.h3ct0r.ext4mac
APPEX      := $(BUILD)/$(APP_NAME).app/Contents/Extensions/$(EXT_NAME).appex
# Ext4Volume+KernelIO.swift is deliberately excluded (kept as .disabled).
#
# Conforming to FSVolumeKernelOffloadedIOOperations makes FSKit route I/O
# through blockmapFile even for files reporting inhibitKernelOffloadedIO, and a
# write blockmap has to allocate blocks and journal the extent-tree change
# before returning, with no way to undo it if the kernel then fails the I/O.
# Until that is implemented, all I/O goes through FSVolume.ReadWriteOperations,
# where allocation stays inside a transaction we control.
SWIFT_SRCS  := $(wildcard Extension/*.swift) $(SHARED_SRCS)

SWIFTFLAGS := -target arm64-apple-macos$(DEPLOY_TARGET) \
              -I Core/shim \
              -framework FSKit \
              -swift-version 5 \
              -parse-as-library \
              -application-extension \
              -framework ExtensionFoundation \
              -Xlinker -u -Xlinker _EXExtensionMain \
              -Xlinker -e -Xlinker _EXExtensionMain

ifeq ($(CONFIG),debug)
  SWIFTFLAGS += -Onone -g
else
  SWIFTFLAGS += -O
endif

# The Swift half of EXTRA_CFLAGS: an injection point for one-off builds, and
# the way a red-first run turns a defence off to show the test noticing.
#
#   make app EXTRA_SWIFTFLAGS=-DLUKS_NO_MLOCK
#
# `Ext4Mac selftest` must fail with that and pass without it.
SWIFTFLAGS += $(EXTRA_SWIFTFLAGS)

# The Swift half of the flags stamp above: a red-first `make app
# EXTRA_SWIFTFLAGS=-DLUKS_NO_MLOCK` has to be rebuilt away by the next plain
# `make app`, not left in the bundle `make install` copies.
SWIFTFLAGS_NOW := $(subst ",,$(subst ',,$(SWIFTFLAGS)|$(DEPLOY_TARGET)|$(EXTRA_SWIFTFLAGS)))
$(BUILD)/.swiftflags-$(CONFIG): FORCE
	@mkdir -p $(dir $@)
	@printf '%s' '$(SWIFTFLAGS_NOW)' | cmp -s - $@ 2>/dev/null || printf '%s' '$(SWIFTFLAGS_NOW)' > $@

typecheck: core  ## swiftc -typecheck the extension sources
	swiftc -typecheck $(SWIFT_SRCS) $(SWIFTFLAGS)

extension: $(APPEX)/Contents/Info.plist

# The target is the appex's Info.plist, written last and moved into place in
# one step -- not the appex directory, which exists from the mkdir on and so
# made an interrupted build look finished (see .DELETE_ON_ERROR above).
$(APPEX)/Contents/Info.plist: $(SWIFT_SRCS) $(CORE_LIB) Extension/Info.plist VERSION $(BUILD)/.build-id $(BUILD)/.swiftflags-$(CONFIG)
	@if [ "$(CONFIG)" != "release" ] && [ -z "$(ALLOW_DEBUG_APPEX)" ]; then \
	  echo "refusing to build the appex against a $(CONFIG) core."; \
	  echo "the shipping extension must be a release build -- a debug core"; \
	  echo "carries ASan, and a fuzz core carries ASan and coverage"; \
	  echo "instrumentation calling into a libFuzzer runtime that is not"; \
	  echo "there. Set ALLOW_DEBUG_APPEX=1 only if you really mean to."; \
	  exit 1; \
	fi
	@rm -rf "$(APPEX)"
	@mkdir -p "$(APPEX)/Contents/MacOS"
	swiftc $(SWIFT_SRCS) $(SWIFTFLAGS) $(CORE_LIB) \
	    -o "$(APPEX)/Contents/MacOS/$(EXT_NAME)"
	@cp Extension/Info.plist "$@.tmp"
	@plutil -replace Ext4BuildID -string "$(BUILD_ID)" "$@.tmp"
	@plutil -replace CFBundleShortVersionString -string "$(VERSION)" "$@.tmp"
	@plutil -replace CFBundleVersion -string "$(BUILD_NUMBER)" "$@.tmp"
	@plutil -replace LSMinimumSystemVersion -string "$(DEPLOY_TARGET)" "$@.tmp"
	@mv "$@.tmp" "$@"
	@echo "built $(APPEX)"

# The container app exists only to host the extension: macOS discovers FSKit
# modules through an installed application bundle, and the user enables it in
# System Settings > General > Login Items & Extensions.
# ------------------------------------------------------------- resources ----
# What the app carries so the Setup Assistant can demonstrate rather than
# describe: a real ext4 volume, and the Disk Utility bundle it can install
# without the user finding a `sudo make` line in a text file.
#
# The sample is built by our own tool from an empty file, so it needs no
# Homebrew e2fsprogs and no root: format, create, put, and then `check` walks
# what was written -- a bundled image that does not pass our own reader would
# be a demonstration of the wrong thing. 8 MiB is the smallest ext4 the .fs
# plist already claims to support, and the label is under the 16 bytes the
# superblock has for it.
APP_RESOURCES := $(BUILD)/$(APP_NAME).app/Contents/Resources
SAMPLE_IMG    := $(APP_RESOURCES)/Ext4Mac-Sample.img
SAMPLE_MIB    ?= 8
SAMPLE_LABEL  := Ext4Mac Sample

$(SAMPLE_IMG): $(BUILD)/bin/ext4dump Packaging/sample/README.txt
	@mkdir -p $(dir $@)
	@rm -f $@.tmp
	@dd if=/dev/zero of=$@.tmp bs=1m count=$(SAMPLE_MIB) 2>/dev/null
	@$(BUILD)/bin/ext4dump $@.tmp format 4 4096 "$(SAMPLE_LABEL)" >/dev/null
	@$(BUILD)/bin/ext4dump $@.tmp create /README.txt >/dev/null
	@$(BUILD)/bin/ext4dump $@.tmp put /README.txt Packaging/sample/README.txt >/dev/null
	@$(BUILD)/bin/ext4dump $@.tmp check >/dev/null
	@mv $@.tmp $@
	@echo "  sample volume: $(SAMPLE_MIB) MiB ext4, labelled $(SAMPLE_LABEL)"

# Copied in, not linked: codesign seals Contents/Resources, and a .fs bundle
# with no executable is sealed as an ordinary resource tree.
# The icon is a built artefact of Packaging/icon/make_icon.swift, committed so
# that a build needs no rendering step, and copied in rather than referenced.
$(APP_RESOURCES)/Ext4Mac.icns: App/Ext4Mac.icns
	@mkdir -p $(dir $@)
	@cp $< $@

# The display version comes from VERSION; CFBundleVersion stays the hand-bumped
# wrapper-behaviour number the app compares to tell a stale install (see the
# comment in its Info.plist), so it is deliberately not stamped.
$(APP_RESOURCES)/ext4.fs: $(shell find Packaging/ext4.fs -type f 2>/dev/null) VERSION
	@mkdir -p $(dir $@)
	@rm -rf $@
	@cp -R Packaging/ext4.fs $@
	@plutil -replace CFBundleShortVersionString -string "$(VERSION)" $@/Contents/Info.plist

# The licence and the third-party notices travel with the binary: the GPL
# asks for it, and so does clause 2 of every BSD licence in lwext4. Text, in
# Resources, where the About window and a curious user can find them.
$(APP_RESOURCES)/LICENSE.txt: LICENSE
	@mkdir -p $(dir $@)
	@cp $< $@

$(APP_RESOURCES)/THIRD_PARTY_NOTICES.txt: THIRD_PARTY_NOTICES.md
	@mkdir -p $(dir $@)
	@cp $< $@

app: extension $(BUILD)/$(APP_NAME).app/Contents/Info.plist $(BUILD)/$(APP_NAME).app/Contents/MacOS/$(APP_NAME) $(SAMPLE_IMG) $(APP_RESOURCES)/ext4.fs $(APP_RESOURCES)/Ext4Mac.icns $(APP_RESOURCES)/LICENSE.txt $(APP_RESOURCES)/THIRD_PARTY_NOTICES.txt  ## build Ext4Mac.app with the FSKit extension inside

# Stamping the plists has to notice a new commit even when no source file
# changed, or the bundle keeps claiming the revision it was first built at --
# which is the same stale-identity problem the stamp exists to solve.
$(BUILD)/.build-id: FORCE
	@mkdir -p $(BUILD)
	@printf '%s' "$(BUILD_ID)" | cmp -s - $@ 2>/dev/null || printf '%s' "$(BUILD_ID)" > $@

FORCE:

$(BUILD)/$(APP_NAME).app/Contents/Info.plist: App/Info.plist VERSION $(BUILD)/.build-id
	@mkdir -p $(dir $@)
	@cp $< $@.tmp
	@plutil -replace Ext4BuildID -string "$(BUILD_ID)" $@.tmp
	@plutil -replace CFBundleShortVersionString -string "$(VERSION)" $@.tmp
	@plutil -replace CFBundleVersion -string "$(BUILD_NUMBER)" $@.tmp
	@plutil -replace CFBundleIconFile -string "Ext4Mac" $@.tmp
	@plutil -replace LSMinimumSystemVersion -string "$(DEPLOY_TARGET)" $@.tmp
	@mv $@.tmp $@

# The app links the core so it can read a LUKS header and run the key
# derivation itself: a gigabyte of argon2id belongs in an ordinary application,
# not in a sandboxed app extension that pays for it once per load.
APP_SRCS := $(wildcard App/*.swift) $(SHARED_SRCS)

$(BUILD)/$(APP_NAME).app/Contents/MacOS/$(APP_NAME): $(APP_SRCS) $(CORE_LIB) $(BUILD)/.swiftflags-$(CONFIG)
	@mkdir -p $(dir $@)
	swiftc $(APP_SRCS) -target arm64-apple-macos$(DEPLOY_TARGET) -O -parse-as-library \
	    -I $(SHIM_DIR) $(EXTRA_SWIFTFLAGS) $(CORE_LIB) -o $@
