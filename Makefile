# open_ext4_for_mac — build system
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Deliberately plain make + swiftc: full Xcode is NOT required to build this
# project, only the Command Line Tools. Xcode is needed only if you prefer its
# signing workflow; `make sign` uses codesign directly.

# A recipe that fails, or is killed, deletes the target it was writing, so
# the next make rebuilds it instead of trusting a half-written file. Without
# this, a swiftc killed mid-link (SIGKILL under memory pressure, 2026-09-30)
# left an appex directory with no executable and no Info.plist, the next
# `make app` called it up to date and exited 0, and `make install` would have
# shipped an app whose extension was empty.
.DELETE_ON_ERROR:

# macOS is the product; Linux is the oracle. See the TARGET_FLAG block below.
HOST_OS       := $(shell uname -s)

# The oldest macOS the app and the extension run on. It was 15.4, and nothing
# was ever built or tested there: FSKit's API moved between the 15.x SDK and
# 26, and this code is written against 26. Stamped into both Info.plists.
DEPLOY_TARGET ?= 26.0

# See the distribution section for why these are here and not in a plist.
VERSION      := $(strip $(shell cat VERSION 2>/dev/null || echo 0.0.0))
BUILD_NUMBER := $(strip $(shell git rev-list --count HEAD 2>/dev/null || echo 0))
# Declared and deliberately unused. The build hardcodes arm64 where it names an
# architecture at all, and this project is Apple Silicon only -- no Intel or
# universal build is produced or tested, and README says so. ARCHS stays as a
# name for the day that changes, so the decision is visible here rather than
# rediscovered in three -target flags.
ARCHS         ?= arm64
BUILD         ?= build
CONFIG        ?= release

LWEXT4_DIR := Core/lwext4
SHIM_DIR   := Core/shim
CRYPTO_DIR := Core/crypto
LVM_DIR    := Core/lvm

# The rest is in mk/, one file per part, included IN THIS ORDER. The order is
# load-bearing, not tidiness: make expands a rule's prerequisites as it reads
# them, so a variable must be defined in a file that comes before any rule
# using it (fuzz.mk's FUZZ_SRCS, app.mk's APPEX), and `all` in core.mk has to
# be the first target read so that a bare `make` builds the app. This was one
# 1,400-line file; splitting it along its own section lines changed nothing a
# `make -n` can see (checked target by target when it was split).
include mk/core.mk
include mk/tests.mk
include mk/fuzz.mk
include mk/app.mk
include mk/dist.mk
