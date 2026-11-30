#!/usr/bin/env bash
# Creates the demo Git repository from examples/gitops-repo-template.
# It is created outside this checkout so that no git repository is nested inside it.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEMO_REPO="${DEMO_REPO:-$HOME/.swiftcd/demo-repo}"

if [ -d "$DEMO_REPO/.git" ]; then
  echo "demo repo already exists: $DEMO_REPO"
  echo "To recreate it, run: rm -rf $DEMO_REPO"
  exit 0
fi

mkdir -p "$DEMO_REPO"
cp -R "$ROOT/examples/gitops-repo-template/." "$DEMO_REPO/"
git -C "$DEMO_REPO" init --quiet -b main
git -C "$DEMO_REPO" add .
git -C "$DEMO_REPO" -c user.name=swiftcd -c user.email=swiftcd@localhost commit --quiet -m "initial guestbook"
echo "created demo repo: $DEMO_REPO"
