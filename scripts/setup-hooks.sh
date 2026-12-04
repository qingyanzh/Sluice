#!/bin/bash
# Turns on the repository's git hooks (.githooks/) for this clone and all its worktrees.
# Every session or AI assistant working here runs this once; Claude Code does it at session start.
set -eu
cd "$(dirname "$0")/.."
if [ "$(git config --get core.hooksPath || true)" != ".githooks" ]; then
  git config core.hooksPath .githooks
  echo "git hooks enabled: .githooks/pre-commit"
fi
