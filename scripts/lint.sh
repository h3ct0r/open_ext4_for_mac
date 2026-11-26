#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Lint: every tracked shell script through ShellCheck, the workflows through
# actionlint.
#
# Pinned versions, run through Docker, so a developer Mac and the CI runner
# disagree about nothing: Ubuntu's packaged shellcheck is a release behind,
# and a warning that exists in one version and not the other is a red CI run
# nobody can reproduce. A natively installed tool is used when Docker is not
# there, with a note that its version may differ.
#
# Severity: warning and above. The info and style findings (300 of them) are
# mostly quoting inside test scripts that only ever see paths they made; a
# gate that fires on those would be switched off within a week.
#
#   bash scripts/lint.sh        exit 0 clean, 1 findings, 77 no linter available
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1

SHELLCHECK_IMAGE=koalaman/shellcheck:v0.10.0
ACTIONLINT_IMAGE=rhysd/actionlint:1.7.7

have_docker() { command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; }

rc=0

echo "shellcheck ($SHELLCHECK_IMAGE)"
if have_docker; then
  git ls-files -z '*.sh' | xargs -0 docker run --rm -v "$ROOT:/mnt" -w /mnt \
      "$SHELLCHECK_IMAGE" -S warning -f gcc || rc=1
elif command -v shellcheck >/dev/null 2>&1; then
  echo "  (no Docker: using $(shellcheck --version | sed -n 's/^version: //p'), which may disagree)"
  git ls-files -z '*.sh' | xargs -0 shellcheck -S warning -f gcc || rc=1
else
  echo "  neither Docker nor shellcheck is available"
  exit 77
fi

echo "actionlint ($ACTIONLINT_IMAGE)"
if have_docker; then
  docker run --rm -v "$ROOT:/repo" -w /repo "$ACTIONLINT_IMAGE" -no-color || rc=1
elif command -v actionlint >/dev/null 2>&1; then
  echo "  (no Docker: using actionlint $(actionlint -version | head -1), which may disagree)"
  actionlint -no-color || rc=1
else
  echo "  neither Docker nor actionlint is available"
  exit 77
fi

[ "$rc" -eq 0 ] && echo "lint: clean"
exit "$rc"
