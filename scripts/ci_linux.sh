#!/usr/bin/env bash
# The oracle half of the test set: the five suites whose verdict is the Linux
# kernel's rather than ours.
#
# Everything here already ran on a developer's Mac, where the kernel came from
# a privileged Docker container. This script runs the same suites on a Linux
# machine, where the kernel IS the machine -- EXT4_ORACLE=local, so in_linux()
# calls sudo instead of docker and there is no container in the picture at all.
# Same suites, same assertions, one less layer between the claim and the thing
# that judges it. And it is the only way to have them in CI: GitHub's macOS
# runners have no Docker.
#
# What each one asks the kernel:
#
#   crash        cut every mutating operation's write stream at every point,
#                let the kernel replay each journal, e2fsck every result
#   reorder      the same, on a drive that reorders writes within its cache
#   diff         we write, Linux reads; Linux writes, we read -- modes, links,
#                symlinks, xattrs, chattr flags, a 300-entry directory
#   luks         cryptsetup makes the container, we read and write inside it,
#                the kernel checks what we wrote
#   replay-speed how long a 128 MiB journal takes to replay through our reader
#
# Run it here the same way CI does:
#
#     EXT4_ORACLE=local bash scripts/ci_linux.sh
#
# On macOS it refuses rather than pretending: the suites themselves still run
# there through Docker, one at a time, which is what `make validate` does.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1

if [ "$(uname -s)" != "Linux" ]; then
  echo "scripts/ci_linux.sh runs on Linux. On macOS the same suites reach a"
  echo "kernel through Docker -- run them individually, or \`make validate\`."
  exit 2
fi

# The whole point of the job. Without it in_linux() would start a container on
# a machine that is already the thing the container was standing in for.
export EXT4_ORACLE="${EXT4_ORACLE:-local}"

SET_LABEL="linux oracle"
OUT="$ROOT/build/ci-linux"
. "$ROOT/scripts/ci_stages.sh"

# Per stage. The sweeps are the long ones -- 203 cut points, each a mount and
# an e2fsck, and the reorder sweep is bigger -- yet the whole set took 4m17s
# on the runner (2026-10-01). This was 2700 s, forty-five minutes, inside a
# sixty-minute job: two hung stages ran the job out before the summary that
# names them could print. Fifteen minutes is three times the whole set.
STAGE_TIMEOUT="${CI_STAGE_TIMEOUT:-900}"

ci_begin

# gcc, no -target, -lcrypto: see the HOST_OS block in the Makefile.
stage build          make tools

# The crypto known-answer tests, run against OpenSSL as the backend rather
# than CommonCrypto. Thirty vectors that agree on both systems say the port
# did not change what the driver computes.
stage crypto         make test-crypto

# The read and write suites need no kernel, but they have never run on
# anything but macOS, and a byte-order or size-of-long mistake in the shim
# would show up here first.
stage read           bash Tests/run_tests.sh
stage write          bash Tests/run_write_tests.sh

# ------------------------------------------------------------- the oracle --
stage diff           bash Tests/run_diff_tests.sh
stage luks           bash Tests/run_luks_tests.sh
# The macOS set runs the committed LVM fixtures already; here the fixtures are
# read by a gcc build, and LVM inside LUKS1 and LUKS2 is built by the
# runner's own lvm2 and compared file by file with its read-only mount.
stage lvm            bash Tests/run_lvm_tests.sh
stage replay-speed   bash Tests/run_replay_speed_tests.sh
stage crash          bash Tests/run_crash_tests.sh
stage reorder        bash Tests/run_reorder_tests.sh

ci_end
