# mk/fuzz.mk -- included by the Makefile; not a makefile of its own.
# SPDX-License-Identifier: GPL-3.0-or-later
#
# The libFuzzer harness, its corpus, coverage and triage.

# --- fuzzing ------------------------------------------------------------------
# An in-process libFuzzer target driving the same device seam ext4dump uses,
# against mutated images held in memory. A filesystem driver mounts untrusted
# media; every corruption bug found in this project so far lived in a surface a
# fuzzer would have reached first.
#
# Built ONLY with Homebrew clang, into CONFIG=fuzz. `make validate` never needs
# it: the toolchain-free Python mutation campaign is what runs in validation,
# and this is the deeper instrument for someone who has the runtime.
#
#   make fuzz-build                 build build/bin/ext4_fuzz
#   make fuzz                       10 minutes, read-only mode
#   make fuzz-rw FUZZ_TIME=3600     an hour, read-write mode
#   make fuzz-repro FILE=.fuzz/crashes/crash-abc   one input, symbolised
#   make fuzz-minimize FILE=...     shrink a crashing input
#   make fuzz-merge                 distil the corpus to its covering subset
#
# Durable state lives in .fuzz/, deliberately NOT under build/: a validation
# round begins with `make clean`, and a corpus that a round deletes is a corpus
# that never grows. .soak/ exists for the same reason.
FUZZ_DIR   := .fuzz
FUZZ_TIME  ?= 600
# Per-input deadline. A hang here is a finding; on a shared ASan runner it is
# also sometimes just a slow minute, so the CI smoke raises it to 60.
FUZZ_TIMEOUT ?= 20
FUZZ_JOBS  ?= 4
FUZZ_CC    ?= /opt/homebrew/opt/llvm/bin/clang
# Per-process RSS ceilings. The defaults suit a developer Mac; a hosted macOS
# runner has 7 GB for every job at once, and the nightly lowers both rather
# than lose the runner (four nightlies died "lost communication" in 09/2026
# with 3 jobs x 4096 MB and an 8192 MB merge).
FUZZ_RSS_MB       ?= 4096
FUZZ_MERGE_RSS_MB ?= 8192

# Every source under tools/fuzz/ except the ones carrying their own main(),
# and lvm_fuzz.c, which is a target of its own (below).
# A wildcard so that the later phases add a file rather than edit this line.
FUZZ_SRCS  := $(filter-out tools/fuzz/ext4_stampcheck.c tools/fuzz/replay_main.c tools/fuzz/lvm_fuzz.c,$(wildcard tools/fuzz/*.c))
FUZZ_BIN   := $(BUILD)/bin/ext4_fuzz

# Defined here, after FUZZ_SRCS, because make expands a rule's prerequisites
# as it reads them: above this line $(FUZZ_SRCS) is empty.
#
# The fuzz harness with a plain main() instead of libFuzzer: it replays files
# through the same ro/rw scripts, in one process, in whatever CONFIG this is --
# so the hostile fixtures get the harness's whole script, under ASan in
# test-asan, with no Homebrew LLVM. tools/fuzz/replay_main.c says why.
$(BUILD)/bin/ext4_replay: tools/fuzz/replay_main.c $(FUZZ_SRCS) $(CORE_TEST_LIB) $(BUILD)/.tools-config
	@mkdir -p $(dir $@)
	$(CC) $(TARGET_FLAG) $(CFLAGS) -DEXT4B_TEST_HOOKS=1 \
	    -DEXT4_FUZZ_WEIGHTS_PATH='"$(CURDIR)/tools/fuzz/mutweights.json"' \
	    tools/fuzz/replay_main.c $(FUZZ_SRCS) $(CORE_TEST_LIB) $(CORE_LDLIBS) -o $@

# The LVM metadata reader's target, and its replay: the same pairing as above,
# for Core/lvm. The replay is in `make tools`, so Tests/run_lvm_tests.sh puts
# every committed LVM fixture through the harness's whole walk on each run.
LVM_FUZZ_BIN := $(BUILD)/bin/lvm_fuzz
# The seeds' size: the label, the PV header and the whole metadata area.
LVM_FUZZ_MAX_LEN := 1179648

$(BUILD)/bin/lvm_replay: tools/fuzz/replay_main.c tools/fuzz/lvm_fuzz.c $(CORE_TEST_LIB) $(BUILD)/.tools-config
	@mkdir -p $(dir $@)
	$(CC) $(TARGET_FLAG) $(CFLAGS) tools/fuzz/replay_main.c tools/fuzz/lvm_fuzz.c \
	    $(CORE_TEST_LIB) $(CORE_LDLIBS) -o $@

$(LVM_FUZZ_BIN): tools/fuzz/lvm_fuzz.c $(CORE_TEST_LIB)
	@mkdir -p $(dir $@)
	$(CC) $(TARGET_FLAG) $(CFLAGS) -fsanitize=fuzzer,address,undefined -fno-sanitize-recover=undefined \
	    tools/fuzz/lvm_fuzz.c $(CORE_TEST_LIB) $(CORE_LDLIBS) -o $@ 2>$@.ld.log \
	|| { echo "fuzz: default linker refused the objects; retrying with -ld_classic"; \
	     sed -n '1,3p' $@.ld.log; \
	     $(CC) $(TARGET_FLAG) $(CFLAGS) -fsanitize=fuzzer,address,undefined -fno-sanitize-recover=undefined \
	        -Wl,-ld_classic tools/fuzz/lvm_fuzz.c $(CORE_TEST_LIB) $(CORE_LDLIBS) -o $@; }
	@rm -f $@.ld.log
	@echo "built $@"

# Seeds: each committed LVM fixture's first 1 MiB + 64 KiB (label, header and
# the whole metadata area), and its text behind a 16-byte geometry for the
# harness's third way in. Generated, like the ext4 seeds.
$(FUZZ_DIR)/seeds-lvm/.stamp: Tests/fuzz/make_lvm_seeds.sh $(wildcard Tests/fixtures/lvm/*.img.gz)
	@bash Tests/fuzz/make_lvm_seeds.sh $(FUZZ_DIR)/seeds-lvm
	@touch $@

fuzz-lvm-build:
	@FUZZ_CC="$(FUZZ_CC)" bash scripts/fuzz_build.sh $(LVM_FUZZ_BIN)

fuzz-lvm: fuzz-lvm-build $(FUZZ_DIR)/seeds-lvm/.stamp  ## libFuzzer on the LVM metadata reader (FUZZ_TIME=secs)
	@mkdir -p $(FUZZ_DIR)/corpus/lvm $(FUZZ_DIR)/crashes $(FUZZ_DIR)/logs
	@cd $(FUZZ_DIR)/logs && $(CURDIR)/$(LVM_FUZZ_BIN) \
	  $(CURDIR)/$(FUZZ_DIR)/corpus/lvm $(CURDIR)/$(FUZZ_DIR)/seeds-lvm \
	  -dict=$(CURDIR)/tools/fuzz/lvm.dict -max_len=$(LVM_FUZZ_MAX_LEN) \
	  -rss_limit_mb=$(FUZZ_RSS_MB) -malloc_limit_mb=512 -use_value_profile=1 \
	  -artifact_prefix=$(CURDIR)/$(FUZZ_DIR)/crashes/lvm- \
	  -max_total_time=$(FUZZ_TIME) -fork=$(FUZZ_JOBS) \
	  -ignore_crashes=1 -ignore_ooms=1 -ignore_timeouts=1 -timeout=$(FUZZ_TIMEOUT)

# The LVM corpus, distilled as fuzz-merge distils the other two: the nightly
# saves it with them, and undistilled it only grows (124 MB after one ten-
# minute campaign). The merge goes into a fresh directory and the old corpus
# moves to $(FUZZ_DIR)/superseded/, which nothing saves; delete it at will.
fuzz-lvm-merge: fuzz-lvm-build $(FUZZ_DIR)/seeds-lvm/.stamp  ## distil the LVM corpus to its smallest covering set
	@mkdir -p $(FUZZ_DIR)/logs $(FUZZ_DIR)/corpus/lvm $(FUZZ_DIR)/crashes $(FUZZ_DIR)/superseded
	@stamp=$$(date +%Y%m%d-%H%M%S)-$$$$; next=$(FUZZ_DIR)/merged-lvm-$$stamp; \
	mkdir "$$next"; \
	before=$$(du -sm $(FUZZ_DIR)/corpus/lvm | cut -f1); \
	$(LVM_FUZZ_BIN) -merge=1 -max_len=$(LVM_FUZZ_MAX_LEN) \
	  -artifact_prefix=$(CURDIR)/$(FUZZ_DIR)/crashes/lvm- \
	  -rss_limit_mb=$(FUZZ_MERGE_RSS_MB) "$$next" $(FUZZ_DIR)/corpus/lvm $(FUZZ_DIR)/seeds-lvm \
	  > $(FUZZ_DIR)/logs/merge-lvm.txt 2>&1 \
	  || { echo "merge (lvm) failed; see $(FUZZ_DIR)/logs/merge-lvm.txt"; exit 1; }; \
	mv $(FUZZ_DIR)/corpus/lvm $(FUZZ_DIR)/superseded/lvm-$$stamp && mv "$$next" $(FUZZ_DIR)/corpus/lvm; \
	echo "merged corpus (lvm): $$(ls $(FUZZ_DIR)/corpus/lvm | wc -l | tr -d ' ') inputs," \
	     "$${before} MB -> $$(du -sm $(FUZZ_DIR)/corpus/lvm | cut -f1) MB"

# Common flags for a libFuzzer run. -max_len covers the largest seed (8 MiB);
# -rss_limit_mb is generous because ASan's shadow accounts against it.
#
# Absolute paths throughout: the recipes below cd into $(FUZZ_DIR)/logs first,
# because libFuzzer leaves its own files in the working directory (fork mode's
# per-child logs; fuzz-N.log in the -jobs mode this used before), and they
# belong with the campaign, not in the repo. A relative -dict= or
# -artifact_prefix= would then be resolved from there -- the dictionary
# silently not loading, which reads as a campaign that simply is not finding
# much.
#
# Two memory limits, not one, because they mean different things.
# -malloc_limit_mb catches a SINGLE allocation the driver was talked into by
# an input -- a corrupt count multiplied by a size -- which is a finding with
# an input attached. -rss_limit_mb catches total process memory, and on a
# filesystem fuzzer that is dominated by the corpus: seeds are megabytes, so
# five hundred inputs is gigabytes, and a run hits the limit with no input to
# blame. The first 2048 MB run produced exactly that -- a zero-byte oom
# artifact at corpus 294/1202Mb, rss 2098. Generous rss, tight malloc.
FUZZ_ARGS  := -dict=$(CURDIR)/tools/fuzz/ext4.dict -max_len=8388608 \
              -rss_limit_mb=$(FUZZ_RSS_MB) -malloc_limit_mb=512 \
              -use_value_profile=1 -detect_leaks=0 \
              -artifact_prefix=$(CURDIR)/$(FUZZ_DIR)/crashes/ \
              -max_total_time=$(FUZZ_TIME) -fork=$(FUZZ_JOBS) \
              -ignore_crashes=1 -ignore_ooms=1 -ignore_timeouts=1

# Fork mode, not -jobs. With -jobs=N -workers=N each worker runs one job until
# its first crash, OOM or timeout and then stops, so one finding early in a
# night halved the rest of the campaign -- and a night that found something
# was exactly the night worth fuzzing on. Fork mode keeps N children going for
# the whole -max_total_time, writes every finding to -artifact_prefix, and
# merges what the children learn back into the first corpus directory as it
# goes. fuzz-check judges the crashes directory, as it always did.

# The guard is on the runtime file, not on a version string: Homebrew's LLVM
# moves, and what actually matters is whether libclang_rt.fuzzer_osx.a sits
# next to the compiler's own runtime. Exit 77 (SKIP), not 1: a machine without
# it has not failed anything, it just cannot run this.
# What scripts/fuzz_build.sh stamps, so that a flag change invalidates the
# fuzz objects. Everything that decides the generated code, and nothing that
# does not: the build id changes on every commit and would rebuild the world.
print-fuzz-flags:
	@echo "$(CC)|$(OPT)|$(TARGET_FLAG)|$(LWEXT4_DEFS)|$(EXTRA_CFLAGS)"

# The guard lives in the script, not here, because make collapses a recipe's
# exit code into its own 2: a caller that needs to tell "no libFuzzer runtime
# on this machine" (77, a SKIP) from "the harness does not compile" (a
# failure) has to run scripts/fuzz_build.sh directly. This target is the
# convenience wrapper for a human at a terminal.
fuzz-build:
	@FUZZ_CC="$(FUZZ_CC)" bash scripts/fuzz_build.sh

# Linked with the full -fsanitize=fuzzer (the core objects carry
# fuzzer-no-link), and with EXT4B_TEST_HOOKS so the harness can reach the
# orphan-inspection API and the deliberate-assert hook.
# Two links, because Homebrew clang and Xcode's linker do not always agree.
# Objects from a newer Homebrew clang carry relocations that an older Xcode
# ld-prime rejects ("invalid r_symbolnum") -- which is what the fuzz job hit on
# a macos-15 runner with Xcode 16.4 -- while Apple's classic linker still reads
# them. Try the default linker first (it works here, and -ld_classic is
# deprecated), and only fall back when it fails. The fuzz binary never ships,
# so which linker built it is nobody's concern but the campaign's.
$(FUZZ_BIN): $(FUZZ_SRCS) $(CORE_TEST_LIB)
	@mkdir -p $(dir $@)
	$(CC) $(TARGET_FLAG) $(CFLAGS) -DEXT4B_TEST_HOOKS=1 \
	    -DEXT4_FUZZ_WEIGHTS_PATH='"$(CURDIR)/tools/fuzz/mutweights.json"' \
	    -fsanitize=fuzzer,address,undefined -fno-sanitize-recover=undefined \
	    $(FUZZ_SRCS) $(CORE_TEST_LIB) $(CORE_LDLIBS) -o $@ 2>$@.ld.log \
	|| { echo "fuzz: default linker refused the objects; retrying with -ld_classic"; \
	     sed -n '1,3p' $@.ld.log; \
	     $(CC) $(TARGET_FLAG) $(CFLAGS) -DEXT4B_TEST_HOOKS=1 \
	        -DEXT4_FUZZ_WEIGHTS_PATH='"$(CURDIR)/tools/fuzz/mutweights.json"' \
	        -fsanitize=fuzzer,address,undefined -fno-sanitize-recover=undefined \
	        -Wl,-ld_classic \
	        $(FUZZ_SRCS) $(CORE_TEST_LIB) $(CORE_LDLIBS) -o $@; }
	@rm -f $@.ld.log
	@echo "built $@"

# The seed corpus is generated, never committed: it is mke2fs output, and
# regenerating it is cheaper than versioning ten disk images.
# ext4dump is a prerequisite, not a nicety. make_seeds.sh builds the indexed
# directory and the deep extent trees THROUGH ext4dump, and degrades with a
# note when the tool is absent -- to a corpus with no htree and no extent
# index, which is a corpus that cannot reach ext4_dir_dx_* or the extent
# walkers in read-only mode. The CI fuzz job never ran `make tools`, made its
# seeds that way, and the coverage gate reported the htree paths unreached on
# every run. They were unreachable, from those seeds.
$(FUZZ_DIR)/seeds/.stamp: $(BUILD)/bin/ext4dump
	@mkdir -p $(FUZZ_DIR)/seeds
	@if [ -x Tests/fuzz/make_seeds.sh ] || [ -f Tests/fuzz/make_seeds.sh ]; then \
	  bash Tests/fuzz/make_seeds.sh || exit $$?; \
	else \
	  echo "fuzz: Tests/fuzz/make_seeds.sh does not exist yet (phase A2)."; \
	  echo "      Running against an empty seed corpus finds nothing:"; \
	  echo "      libFuzzer would spend its whole budget inventing a"; \
	  echo "      superblock magic it will never guess."; \
	  exit 1; \
	fi
	@touch $@

fuzz: fuzz-build $(FUZZ_DIR)/seeds/.stamp  ## libFuzzer, read-only mode (needs Homebrew LLVM; FUZZ_TIME=secs)
	@mkdir -p $(FUZZ_DIR)/corpus/ro $(FUZZ_DIR)/crashes $(FUZZ_DIR)/logs
	@cd $(FUZZ_DIR)/logs && EXT4_FUZZ_MODE=ro \
	  $(CURDIR)/$(FUZZ_BIN) $(CURDIR)/$(FUZZ_DIR)/corpus/ro $(CURDIR)/$(FUZZ_DIR)/seeds \
	  $(FUZZ_ARGS) -timeout=$(FUZZ_TIMEOUT)

# Read-write is a different question, not more of the same one: it is the only
# mode that runs jbd2 recovery and the dx split, and it is the only mode where
# a bug can write. Slower per input, hence twice the per-input timeout -- as a
# multiple of FUZZ_TIMEOUT, so raising it (CI does, to 60) raises both; a
# fixed value here used to ignore it.
fuzz-rw: fuzz-build $(FUZZ_DIR)/seeds/.stamp  ## libFuzzer, read-write mode
	@mkdir -p $(FUZZ_DIR)/corpus/rw $(FUZZ_DIR)/crashes $(FUZZ_DIR)/logs
	@cd $(FUZZ_DIR)/logs && EXT4_FUZZ_MODE=rw \
	  $(CURDIR)/$(FUZZ_BIN) $(CURDIR)/$(FUZZ_DIR)/corpus/rw $(CURDIR)/$(FUZZ_DIR)/seeds \
	  $(FUZZ_ARGS) -timeout=$$(( $(FUZZ_TIMEOUT) * 2 ))

# One input, both modes, verbose, with a symbolised stack. This is the first
# thing to run against a crash artifact.
fuzz-repro: fuzz-build
	@test -n "$(FILE)" || { echo "usage: make fuzz-repro FILE=.fuzz/crashes/crash-..."; exit 1; }
	@test -f "$(FILE)" || { echo "no such file: $(FILE)"; exit 1; }
	@EXT4_FUZZ_MODE=both EXT4_FUZZ_VERBOSE=1 \
	  ASAN_SYMBOLIZER_PATH="$$(dirname $(FUZZ_CC))/llvm-symbolizer" \
	  ASAN_OPTIONS=symbolize=1:print_stacktrace=1 \
	  UBSAN_OPTIONS=print_stacktrace=1 \
	  $(FUZZ_BIN) "$(FILE)"

fuzz-minimize: fuzz-build
	@test -n "$(FILE)" || { echo "usage: make fuzz-minimize FILE=.fuzz/crashes/crash-..."; exit 1; }
	@test -f "$(FILE)" || { echo "no such file: $(FILE)"; exit 1; }
	@mkdir -p $(FUZZ_DIR)/min
	@EXT4_FUZZ_MODE=both $(FUZZ_BIN) -minimize_crash=1 -runs=100000 \
	  -artifact_prefix=$(FUZZ_DIR)/min/ "$(FILE)"

# A corpus grows monotonically and most of it is redundant. Merging keeps the
# smallest subset covering the same edges, which is what makes a cached corpus
# in CI affordable.
# The HTML map: which lines of lwext4 and the shim a campaign has reached.
# Separate binary and separate CONFIG because instrumentation-based coverage
# and the sanitizers do not belong in the same build -- see the cov block at
# the top. Needs llvm-profdata and llvm-cov, which come with the same
# Homebrew LLVM as the fuzzer runtime.
COV_BIN := $(BUILD)/bin/ext4_fuzz_cov

$(COV_BIN): $(FUZZ_SRCS) $(CORE_TEST_LIB)
	@mkdir -p $(dir $@)
	$(CC) $(TARGET_FLAG) $(CFLAGS) -DEXT4B_TEST_HOOKS=1 \
	    -DEXT4_FUZZ_WEIGHTS_PATH='"$(CURDIR)/tools/fuzz/mutweights.json"' \
	    -fsanitize=fuzzer -fprofile-instr-generate -fcoverage-mapping \
	    $(FUZZ_SRCS) $(CORE_TEST_LIB) $(CORE_LDLIBS) -o $@ 2>$@.ld.log \
	|| { echo "cov: default linker refused the objects; retrying with -ld_classic"; \
	     $(CC) $(TARGET_FLAG) $(CFLAGS) -DEXT4B_TEST_HOOKS=1 \
	        -DEXT4_FUZZ_WEIGHTS_PATH='"$(CURDIR)/tools/fuzz/mutweights.json"' \
	        -fsanitize=fuzzer -fprofile-instr-generate -fcoverage-mapping \
	        -Wl,-ld_classic \
	        $(FUZZ_SRCS) $(CORE_TEST_LIB) $(CORE_LDLIBS) -o $@; }
	@rm -f $@.ld.log
	@echo "built $@"

fuzz-cov:
	@$(MAKE) --no-print-directory CONFIG=cov $(COV_BIN)
	@mkdir -p $(FUZZ_DIR)/cov
	@rm -f $(FUZZ_DIR)/cov/*.profraw $(FUZZ_DIR)/cov/merged.profdata
	@for mode in ro rw; do \
	  echo "  sweeping the corpus in $$mode mode"; \
	  LLVM_PROFILE_FILE="$(CURDIR)/$(FUZZ_DIR)/cov/$$mode.profraw" \
	  EXT4_FUZZ_MODE=$$mode EXT4_FUZZ_NO_SELFTEST=1 \
	    $(COV_BIN) -runs=0 -max_len=8388608 -rss_limit_mb=4096 \
	      $(FUZZ_DIR)/seeds $(wildcard $(FUZZ_DIR)/corpus/*) \
	      > $(FUZZ_DIR)/cov/$$mode-run.txt 2>&1 || true; \
	done
	@"$$(dirname $(FUZZ_CC))/llvm-profdata" merge -sparse \
	    $(FUZZ_DIR)/cov/*.profraw -o $(FUZZ_DIR)/cov/merged.profdata
	@"$$(dirname $(FUZZ_CC))/llvm-cov" show $(COV_BIN) \
	    -instr-profile=$(FUZZ_DIR)/cov/merged.profdata \
	    -format=html -output-dir=$(FUZZ_DIR)/cov/html \
	    -ignore-filename-regex='(argon2|tools/fuzz)' 2>/dev/null
	@"$$(dirname $(FUZZ_CC))/llvm-cov" report $(COV_BIN) \
	    -instr-profile=$(FUZZ_DIR)/cov/merged.profdata \
	    -ignore-filename-regex='(argon2|tools/fuzz)' 2>/dev/null | tail -20
	@echo "html: $(FUZZ_DIR)/cov/html/index.html"

# The gate, which is the part that can fail. fuzz-cov draws the map;
# this asserts the campaign is still reaching the code it was aimed at.
fuzz-cov-gate:
	@bash scripts/fuzz_coverage.sh

# What the crashes directory means, in one place, because the soak and CI both
# have to decide the same way.
#
# A zero-byte artifact carries no input: libFuzzer writes one when it hits the
# RSS limit outside any particular input, which on this target means the
# corpus outgrew the limit rather than that the driver did anything wrong.
# There is nothing to reproduce and nothing to minimize. Report it, say what
# to do about it, and do not call it a finding -- a red build nobody can act
# on teaches people to ignore red builds.
#
# A slow-unit- artifact is not a finding either. libFuzzer writes one for any
# input slower than its 10-second report line (-report_slow_units), which is
# below the per-input deadline this campaign actually sets -- 20 s read-only,
# 40 s read-write, and 60/120 in CI: -timeout is where slow becomes a
# timeout- artifact and a red run. Counting the report as a failure made the
# nightly red on nights it had found nothing (11-18 and 11-25 carried a slow
# unit and no crash), on a shared three-core runner where the same input
# takes 8 s on a developer's Mac. They are kept, listed and uploaded: a
# 184 KB image that costs ten seconds is worth a look, and was -- that family
# turned out to be the block count the probe now refuses. The .repro files
# are fuzz-triage-oom's own logs, which were being counted as inputs.
fuzz-check:
	@n=0; empty=0; slow=0; \
	for f in $(FUZZ_DIR)/crashes/*; do \
	  [ -e "$$f" ] || continue; \
	  case "$${f##*/}" in \
	    slow-unit-*) slow=$$((slow+1)); continue ;; \
	    *.repro)     continue ;; \
	  esac; \
	  if [ -s "$$f" ]; then n=$$((n+1)); else empty=$$((empty+1)); fi; \
	done; \
	if [ "$$empty" -gt 0 ]; then \
	  echo "note: $$empty empty artifact(s) -- libFuzzer ran out of room for"; \
	  echo "      the corpus, not for an input. Run 'make fuzz-merge'."; \
	fi; \
	if [ "$$slow" -gt 0 ]; then \
	  echo "note: $$slow slow unit(s) -- over libFuzzer's 10 s report line, under"; \
	  echo "      the -timeout that makes a finding. Kept in $(FUZZ_DIR)/crashes/;"; \
	  echo "      time one alone with 'make fuzz-repro FILE=...'."; \
	  [ -z "$$GITHUB_ACTIONS" ] || echo "::warning title=fuzz::$$slow slow unit(s), not counted as findings"; \
	fi; \
	if [ "$$n" -gt 0 ]; then \
	  echo "the fuzzer produced $$n artifact(s) with an input:"; \
	  ls -l $(FUZZ_DIR)/crashes | grep -v '^total' | awk '$$5 > 0 && $$NF !~ /^slow-unit-|\.repro$$/'; \
	  echo ""; \
	  echo "  make fuzz-repro FILE=$(FUZZ_DIR)/crashes/<name>"; \
	  echo "  then Tests/fuzz/README.md, 'The triage loop'."; \
	  exit 1; \
	fi; \
	echo "no artifacts with an input"

# Both corpora, and bounded. libFuzzer keeps every unit it accepts in memory,
# so a corpus is a memory budget as much as a coverage set: loading the
# read-only corpus alone -- no fuzzing -- reached 3 GB of a 4 GB limit, and
# four jobs doing that at once ended a soak with six "oom-" artifacts none
# of which reproduced (2026-09-05). The merge keeps units up to
# FUZZ_MERGE_MAX_LEN only; the seeds, up to 8 MiB, are still handed to every
# run separately, so nothing a large geometry reaches is lost -- only its
# thousand mutated copies. The rw corpus was never merged before this.
FUZZ_MERGE_MAX_LEN ?= 2097152
# logs/ is created here, not assumed: CI restores only corpus/, and on a fresh
# runner the redirect below failed for every nightly from 09-05 on -- hidden
# by an `|| true`, while the unmerged corpus grew to 90 GB. The seeds are a
# prerequisite for the same reason: they are generated, not restored, and the
# first nightly to get past the log directory died on "No such file or
# directory: .fuzz/seeds" -- the merge runs before anything else builds them.
fuzz-merge: fuzz-build $(FUZZ_DIR)/seeds/.stamp  ## distil both corpora to their smallest covering set (units <= FUZZ_MERGE_MAX_LEN)
	@mkdir -p $(FUZZ_DIR)/logs
	@for mode in ro rw; do \
	  mkdir -p $(FUZZ_DIR)/corpus/$$mode; \
	  rm -rf $(FUZZ_DIR)/merged && mkdir -p $(FUZZ_DIR)/merged; \
	  before=$$(du -sm $(FUZZ_DIR)/corpus/$$mode | cut -f1); \
	  EXT4_FUZZ_MODE=$$mode $(FUZZ_BIN) -merge=1 -max_len=$(FUZZ_MERGE_MAX_LEN) \
	    -artifact_prefix=$(CURDIR)/$(FUZZ_DIR)/crashes/ \
	    -rss_limit_mb=$(FUZZ_MERGE_RSS_MB) $(FUZZ_DIR)/merged $(FUZZ_DIR)/corpus/$$mode $(FUZZ_DIR)/seeds \
	    > $(FUZZ_DIR)/logs/merge-$$mode.txt 2>&1 || { echo "merge ($$mode) failed; see $(FUZZ_DIR)/logs/merge-$$mode.txt"; exit 1; }; \
	  rm -rf $(FUZZ_DIR)/corpus/$$mode && mv $(FUZZ_DIR)/merged $(FUZZ_DIR)/corpus/$$mode; \
	  echo "merged corpus ($$mode): $$(ls $(FUZZ_DIR)/corpus/$$mode | wc -l | tr -d ' ') inputs, $${before} MB -> $$(du -sm $(FUZZ_DIR)/corpus/$$mode | cut -f1) MB"; \
	done

# An "oom-" artifact is a finding only if the input reproduces it alone.
# libFuzzer writes the unit it was mutating when the PROCESS crossed the RSS
# limit, and a process loaded with gigabytes of corpus crosses it on any
# unit. Re-run each one by itself: reproduces -> a real allocation the
# driver was talked into, keep it; does not -> corpus pressure, say so, and
# drop it. Prints one line per artifact; exits 1 only for the real ones.
fuzz-triage-oom: fuzz-build  ## re-run each oom- artifact alone; keep only the ones that reproduce
	@real=0; \
	for f in $(FUZZ_DIR)/crashes/oom-*; do \
	  [ -e "$$f" ] || continue; \
	  if [ ! -s "$$f" ]; then echo "  $$f: empty (corpus pressure), removed"; rm -f "$$f"; continue; fi; \
	  if EXT4_FUZZ_MODE=both $(FUZZ_BIN) -rss_limit_mb=4096 -malloc_limit_mb=512 "$$f" > "$$f.repro" 2>&1 \
	     && ! grep -q "out-of-memory\|ERROR:" "$$f.repro"; then \
	    echo "  $$f: does not reproduce alone (corpus pressure), removed"; rm -f "$$f" "$$f.repro"; \
	  else \
	    echo "  $$f: REPRODUCES -- a real finding; log in $$f.repro"; real=$$((real+1)); \
	  fi; \
	done; \
	[ "$$real" -eq 0 ]
