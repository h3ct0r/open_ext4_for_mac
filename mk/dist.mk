# mk/dist.mk -- included by the Makefile; not a makefile of its own.
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Signing, the DMG, notarization, releases, install and uninstall.

# --- signing -----------------------------------------------------------------
# Requires a Developer ID Application certificate and a provisioning profile
# carrying the com.apple.developer.fskit.fsmodule entitlement.
# See docs/SIGNING.md. Override SIGN_ID on the command line:
#   make sign SIGN_ID="Developer ID Application: Your Name (TEAMID)"
#
# Auto-detected when the keychain holds exactly one Developer ID Application
# identity, because getting this wrong is expensive to notice: an ad-hoc
# signature cannot carry the fskit.fsmodule entitlement, so FSKit drops the
# module -- and a dropped module looks exactly like a disabled one. Falls back
# to ad-hoc, which sign.sh warns about, when there is no single obvious choice.
SIGN_ID ?= $(shell security find-identity -v -p codesigning 2>/dev/null | \
             sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | \
             sort -u | awk 'NR==1 { only = $$0 } END { if (NR == 1) print only }')
# Team ID is baked into the entitlements at sign time. Derived from the
# provisioning profile so there is one source of truth.
TEAM_ID ?= $(shell security cms -D -i Extension/Ext4FS.provisionprofile 2>/dev/null | \
             plutil -extract TeamIdentifier.0 raw - 2>/dev/null)
# Optional: a dedicated keychain holding only the signing identity. Use this if
# codesign reports errSecInternalComponent from a cluttered login keychain.
SIGN_KEYCHAIN ?=

# Asserts the shipping core carries no getenv, no test-only exports, and none
# of the removed env-var names -- built once, then it is what gets signed.
check-ship-surface: $(CORE_LIB) $(CORE_TEST_LIB)
	@bash scripts/check_ship_surface.sh

sign: app entitlements check-ship-surface  ## codesign the bundle with SIGN_ID="Developer ID Application: ..."
	@SIGN_KEYCHAIN="$(SIGN_KEYCHAIN)" bash scripts/sign.sh "$(BUILD)/$(APP_NAME).app" "$(SIGN_ID)"

# ------------------------------------------------------------- distribution --
# The version is the VERSION file and nothing else. It used to be read back
# out of App/Info.plist, which was hardcoded 0.1.0 in two plists that nothing
# updated -- so the DMG was named after a number no release process had ever
# set. Now the file is the source, both plists are stamped from it at build
# (see the two plutil recipes above), and `make release VERSION=x.y.z` is the
# only thing that writes it. The build number is the commit count, which is
# monotonic on master and costs nothing to compute.
DMG     := $(BUILD)/$(APP_NAME)-$(VERSION).dmg

# Build the distributable disk image from the signed app. Notarize it before
# handing it to anyone: an unnotarized Developer ID app is refused by Gatekeeper
# on first launch.
dmg: sign  ## build a signed DMG
	@SIGN_ID="$(SIGN_ID)" SIGN_KEYCHAIN="$(SIGN_KEYCHAIN)" bash scripts/make_dmg.sh "$(BUILD)/$(APP_NAME).app" "$(DMG)"
	@echo "next: make notarize NOTARY_PROFILE=<your-stored-profile>"

# Submit the DMG to Apple's notary service and wait for the verdict. Credentials
# come from a keychain profile you create once with
#   xcrun notarytool store-credentials <name> --apple-id <email> --team-id $(TEAM_ID)
# so no password ever appears here. On success, staple the ticket into the DMG.
notarize:  ## submit the DMG to Apple (NOTARY_PROFILE=name)
	@test -n "$(NOTARY_PROFILE)" || { \
	  echo "set NOTARY_PROFILE=<name> (see 'make notarize' comment for setup)"; exit 1; }
	@test -f "$(DMG)" || { echo "no $(DMG); run 'make dmg' first"; exit 1; }
	xcrun notarytool submit "$(DMG)" --keychain-profile "$(NOTARY_PROFILE)" --wait
	xcrun stapler staple "$(DMG)"
	@echo "stapled $(DMG); verifying it passes Gatekeeper:"
	@spctl -a -vvv -t open --context context:primary-signature "$(DMG)" 2>&1 | head -3 || true

# The local half of a release. The remote half -- signing on a runner,
# notarizing, publishing -- is .github/workflows/release.yml, triggered by the
# tag this pushes. Everything here refuses before the tag exists, so a failed
# release leaves nothing to clean up but a working tree.
#
#   make release VERSION=0.2.0
#
# Requires: a clean tree, no v0.2.0 tag, and a "## [0.2.0]" section in
# CHANGELOG.md -- written by hand, from `make changelog-draft`. Then: VERSION
# is written, committed as "Release 0.2.0", tagged v0.2.0, and the signed DMG
# is built and checked locally so the tag is never pushed on a build that
# cannot produce one. Pushing the tag is left to you: `git push --tags`.
release:  ## cut a release: make release VERSION=x.y.z
	@test -n "$(RELEASE_VERSION)" || { echo "usage: make release VERSION=x.y.z"; exit 2; }
	@echo "$(RELEASE_VERSION)" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$$' || { echo "not a version: $(RELEASE_VERSION)"; exit 2; }
	@test -z "$$(git status --porcelain)" || { echo "the working tree is not clean"; git status --short; exit 1; }
	@! git rev-parse -q --verify "refs/tags/v$(RELEASE_VERSION)" >/dev/null || { echo "tag v$(RELEASE_VERSION) already exists"; exit 1; }
	@grep -q "^## \[$(RELEASE_VERSION)\]" CHANGELOG.md || { echo "CHANGELOG.md has no '## [$(RELEASE_VERSION)]' section; write it first (make changelog-draft)"; exit 1; }
	@printf '%s\n' "$(RELEASE_VERSION)" > VERSION
	@# Build, sign and check BEFORE committing or tagging: a release that
	@# cannot produce its DMG leaves a VERSION file to revert, not a tag.
	@$(MAKE) --no-print-directory app sign check-signing dmg \
	  || { git checkout -q -- VERSION; echo "release aborted; nothing committed, nothing tagged"; exit 1; }
	@bash scripts/check_release.sh \
	  || { git checkout -q -- VERSION; echo "release aborted; nothing committed, nothing tagged"; exit 1; }
	@# Nothing to commit is not a failure: when the file already said this
	@# version and the changelog section was committed ahead, the tag simply
	@# lands on HEAD.
	@git add VERSION CHANGELOG.md && { git diff --cached --quiet || git commit -q -m "Release $(RELEASE_VERSION)"; }
	@git tag -a "v$(RELEASE_VERSION)" -m "Release $(RELEASE_VERSION)"
	@echo ""
	@echo "released $(RELEASE_VERSION) locally: $(DMG)"
	@echo "  git push && git push --tags     # release.yml signs, notarizes and publishes"

# `make release VERSION=x.y.z` -- but VERSION is also the file-derived variable
# above, and a command-line VERSION= would override it for the whole build,
# including the plist stamping of a tree that has not been re-versioned yet.
# So the target reads its argument under another name, and the build keeps
# reading the file.
# By ORIGIN, not by value: the first version compared the command-line value
# with the file's and treated "the same" as "not given", so the very first
# release -- VERSION already 0.1.0 in the file, `make release VERSION=0.1.0`
# -- printed the usage line and stopped.
RELEASE_VERSION := $(if $(findstring command line,$(origin VERSION)),$(VERSION),)

# The commits since the last tag, sorted into Keep-a-Changelog headings by
# their first word, for editing into CHANGELOG.md. A draft, not a section: the
# point of a hand-maintained changelog is that a person decided what mattered.
#
# Release tags only (`v*`): the lwext4 import tag would otherwise be "the last
# tag", and a draft since it lists 79 replayed lwext4 commits and none of the
# work users see. lwext4 changes are in docs/lwext4-changes.md, not here.
changelog-draft:  ## commits since the last release tag, under Keep-a-Changelog headings
	@last=$$(git describe --tags --match 'v*' --abbrev=0 2>/dev/null); \
	  echo "## [Unreleased]  (since $${last:-the beginning})"; echo; \
	  for h in Added Changed Fixed; do echo "### $$h"; \
	    git log --no-merges --format='- %s' $${last:+$$last..}HEAD | grep -v '^- lwext4 ' | grep -iE "^- ($$( \
	      case $$h in Added) echo 'add|new|introduc|creat';; Changed) echo 'chang|mov|rename|switch|now';; Fixed) echo 'fix|bug|crash|hang|overflow|leak|wrong';; esac))" || true; \
	    echo; done

check-release:  ## is the built bundle the version VERSION says?
	@bash scripts/check_release.sh

release-notes:  ## print the notes a release of this VERSION would publish
	@bash scripts/release_notes.sh

# Everything an install leaves behind, removed -- or, with DRY_RUN=1, named.
#
#   make uninstall DRY_RUN=1     # prints "would: ..." for every step
#   make uninstall               # refuses: the destructive run is explicit
#   EXT4_UNINSTALL_FOR_REAL=1 make uninstall
#
# One thing it cannot do: the approval toggle in System Settings > Login Items
# & Extensions is the user's, and no command resets it.
uninstall:  ## name every artifact an install left (DRY_RUN=1 by default)
	@DRY_RUN="$(DRY_RUN)" bash scripts/uninstall.sh

test-uninstall:
	@bash Tests/run_uninstall_tests.sh

# Just the staple, for a DMG already notarized in a previous submission.
staple:  ## staple the notarization ticket
	@test -f "$(DMG)" || { echo "no $(DMG)"; exit 1; }
	xcrun stapler staple "$(DMG)"

# Expand the entitlements template with the team ID from the profile.
entitlements:
	@test -n "$(TEAM_ID)" || { echo "error: could not read TeamIdentifier from Extension/Ext4FS.provisionprofile"; exit 1; }
	@sed -e 's/@TEAM_ID@/$(TEAM_ID)/g' \
	     -e 's/@BUNDLE_ID@/$(BUNDLE_ID).$(EXT_NAME)/g' \
	     Extension/Ext4FS.entitlements.in > Extension/Ext4FS.entitlements
	@sed -e 's/@TEAM_ID@/$(TEAM_ID)/g' \
	     -e 's/@BUNDLE_ID@/$(BUNDLE_ID)/g' \
	     App/Ext4Mac.entitlements.in > App/Ext4Mac.entitlements
	@echo "entitlements: team $(TEAM_ID), app id $(TEAM_ID).$(BUNDLE_ID).$(EXT_NAME)"

# --- Disk Utility integration ------------------------------------------------
# FSKit is enough to mount, and enough for newfs_fskit/fsck_fskit on the
# command line. `diskutil listFilesystems` and Disk Utility's Erase menu are a
# separate mechanism: they read .fs bundles from /Library/Filesystems. This
# installs a plist-only bundle whose formatter is a wrapper around newfs_fskit,
# so there is still exactly one implementation.
FS_BUNDLE_SRC := Packaging/ext4.fs
# `override` so the destination cannot be replaced from the command line.
# These two targets run as root and both begin with `rm -rf $(FS_BUNDLE_DEST)`;
# a make variable that a caller can set is not something to point that at.
override FS_BUNDLE_DEST := /Library/Filesystems/ext4.fs

# --- the retired barrier daemon ----------------------------------------------
# ext4barrierd, a root LaunchDaemon issuing DKIOCSYNCHRONIZE for the sandboxed
# extension, was removed after remeasurement: twenty mid-write pulls across
# five drives recovered identically with and without it (docs/notebook/write-ordering-and-the-barrier.md). This
# target remains so a machine that installed it can take it back out.
#
# `override` because this runs as root and removes what it finds.
override BARRIER_LABEL   := dev.h3ct0r.ext4mac.barrier
override BARRIER_PROGRAM := /Library/PrivilegedHelperTools/ext4barrierd
override BARRIER_PLIST   := /Library/LaunchDaemons/$(BARRIER_LABEL).plist

uninstall-barrier:
	@test "$$(id -u)" = "0" || { echo "needs root: sudo make uninstall-barrier"; exit 1; }
	@launchctl bootout system "$(BARRIER_PLIST)" 2>/dev/null || true
	@rm -f "$(BARRIER_PLIST)" "$(BARRIER_PROGRAM)"
	@rm -f /usr/local/libexec/ext4barrierd
	@echo "removed the retired barrier daemon (the driver no longer uses one)"

# Turn a USB stick into something macOS will route to this driver. Erases it.
# Needs DEVICE, and CONFIRM=ERASE, because BSD names change on every replug and
# a script that trusts a remembered one will eventually be pointed at something
# else. See scripts/prepare_device.sh for the three routes that do not work.
# `tools` first, always. This erases a real device with build/bin/ext4dump,
# and without the prerequisite it runs whatever happens to be in build/ --
# which on a machine where the last build came from somewhere else is code
# nobody chose. That cost three re-runs of a four-minute format against a
# stale binary before anyone thought to check the timestamp.
prepare-device: tools
	@DEVICE="$(DEVICE)" CONFIRM="$(CONFIRM)" EXT4_LABEL="$(EXT4_LABEL)" \
	    EXT4_SIZE="$(EXT4_SIZE)" \
	    bash scripts/prepare_device.sh

install-diskutil:  ## appear in Disk Utility (sudo)
	@test "$$(id -u)" = "0" || { echo "needs root: sudo make install-diskutil"; exit 1; }
	@test "$(FS_BUNDLE_DEST)" = "/Library/Filesystems/ext4.fs" || { echo "refusing: unexpected destination"; exit 1; }
	@test -f "$(FS_BUNDLE_SRC)/Contents/Info.plist" || { echo "missing $(FS_BUNDLE_SRC)"; exit 1; }
	@rm -rf "$(FS_BUNDLE_DEST)"
	@cp -R "$(FS_BUNDLE_SRC)" "$(FS_BUNDLE_DEST)"
	@plutil -replace CFBundleShortVersionString -string "$(VERSION)" "$(FS_BUNDLE_DEST)/Contents/Info.plist"
	@chown -R root:wheel "$(FS_BUNDLE_DEST)"
	@chmod -R go-w "$(FS_BUNDLE_DEST)"
	@echo "installed $(FS_BUNDLE_DEST)"
	@echo "verify with: diskutil listFilesystems | grep -i ext"
	@echo "remove with: sudo make uninstall-diskutil"

uninstall-diskutil:  ## remove the Disk Utility integration (sudo)
	@test "$$(id -u)" = "0" || { echo "needs root: sudo make uninstall-diskutil"; exit 1; }
	@test "$(FS_BUNDLE_DEST)" = "/Library/Filesystems/ext4.fs" || { echo "refusing: unexpected destination"; exit 1; }
	@rm -rf "$(FS_BUNDLE_DEST)"
	@echo "removed $(FS_BUNDLE_DEST)"

install: sign  ## sign and install to /Applications, keeping the extension approval
# In place, not delete-and-recreate. rm -rf + cp gives the bundle a new
# identity, and (since the last reboot, reliably) LaunchServices responds by
# deregistering the extension and dropping its System Settings approval --
# which only the user can grant back, one Settings visit per build. rsync
# --delete updates the contents while the directory keeps its inode, and the
# registration survives.
	@rsync -a --delete "$(BUILD)/$(APP_NAME).app/" "/Applications/$(APP_NAME).app/"
	@echo "installed to /Applications/$(APP_NAME).app"
# Make sure the module is registered, and say which state it is in.
#
# Replacing the bundle wholesale loses the registration -- and a lost
# registration does not show up in System Settings as "off", it does not show
# up at all, so the old advice to go and enable it pointed at an empty list.
# rsync above keeps it whenever it only rewrites the changed files, which is
# the steady state; what loses it is an install whose every file differs, as
# when the same tree is built somewhere else.
#
# The lever is not pluginkit. This is an ExtensionKit extension
# (EXAppExtensionAttributes in the manifest), and pluginkit -a registers it
# in the legacy world where FSKit never looks: it reports success, lists the
# module with a null version, and the module stays invisible. What actually
# registers it is the containing app running -- so if the module is missing,
# launch it once, in the background, hidden.
#
# Approval stays the user's: nothing here can grant it, which is the point of
# it. So this ends by reporting which of the two is missing rather than
# printing the same "enable it" line whether or not anything is needed.
	@state="$$(bash scripts/check_extension.sh 2>&1 || true)"; \
	if ! printf '%s' "$$state" | grep -qi 'known to FSKit *yes'; then \
	  echo "FSKit does not know the module yet; launching the app once to register it"; \
	  open -g -j -a "/Applications/$(APP_NAME).app" 2>/dev/null || true; \
	  sleep 4; \
	  state="$$(bash scripts/check_extension.sh 2>&1 || true)"; \
	fi; \
	if printf '%s' "$$state" | grep -qi 'enabled and answering *yes'; then \
	  echo "the extension is registered and enabled; nothing else to do"; \
	elif printf '%s' "$$state" | grep -qi 'known to FSKit *yes'; then \
	  echo ""; \
	  echo "the extension is registered but NOT enabled yet -- only you can"; \
	  echo "grant that:"; \
	  echo "    System Settings > General > Login Items & Extensions"; \
	  echo "      > File System Extensions  ->  open_ext4 (ext2/3/4)"; \
	  echo ""; \
	  echo "then check with: make check-extension"; \
	else \
	  echo ""; \
	  echo "the module is installed but FSKit still does not list it."; \
	  echo "Run 'make check-extension' for the diagnosis."; \
	fi
# Say which revision was just installed, and whether anything is still running
# the previous one. An extension serving a mounted volume keeps the binary it
# started with, so an install can be complete and correct while every log line
# still comes from the old code -- which has now misled two rounds of
# debugging.
	@echo ""
	@/Applications/$(APP_NAME).app/Contents/MacOS/$(APP_NAME) version 2>/dev/null \
	  | sed 's/^/  /' || echo "  (installed app has no version verb yet)"
	@if pgrep -x $(EXT_NAME) >/dev/null 2>&1; then \
	  echo "  an $(EXT_NAME) process is still running the PREVIOUS build."; \
	  echo "  Eject and replug the volume before reading any log line."; \
	fi
