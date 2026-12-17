#!/usr/bin/env bash
# Guards the repository's main-worktree invariant: the primary checkout must
# stay on the integration branch (develop). Implementation, including a
# one-commit hotfix, must happen in .worktrees/<purpose>/ so the main agent
# can keep receiving work and never leaves develop unexpectedly.
set -euo pipefail

git_dir=$(git rev-parse --path-format=absolute --git-dir 2>/dev/null || git rev-parse --git-dir)
common_dir=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || git rev-parse --git-common-dir)
branch=$(git symbolic-ref --quiet --short HEAD || true)

if [ "$git_dir" = "$common_dir" ] && [ "$branch" != "develop" ]; then
  printf 'worktree guard: main worktree is on %s; it must stay on develop.\n' "${branch:-detached HEAD}" >&2
  printf 'Move the branch into .worktrees/<kebab-purpose>/ before editing or committing.\n' >&2
  exit 1
fi
