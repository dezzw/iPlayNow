#!/usr/bin/env bash
# Writes the commit this build came from. A missing git binary or a tree that is
# not a repository leaves the value unknown, and the build still succeeds.
set -u

ROOT="${SRCROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
OUT="$ROOT/App/Generated/BuiltCommit.swift"
mkdir -p "$(dirname "$OUT")"

sha=unknown
dirty=false
if command -v git >/dev/null 2>&1 && git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
	found="$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || true)"
	if [[ "$found" =~ ^[0-9a-f]{40}$ ]]; then
		sha="$found"
		if [ -n "$(git -C "$ROOT" status --porcelain -- . ':(exclude)App/Generated/BuiltCommit.swift' 2>/dev/null || true)" ]; then
			dirty=true
		fi
	fi
fi

cat > "$OUT" <<EOF
enum BuiltCommit {
	static let sha = "$sha"
	static let dirty = $dirty
}
EOF
