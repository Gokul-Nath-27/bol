#!/bin/zsh
# Runs the Swift tests and the TypeScript checks. Works with just the Command Line Tools
# (which ship Swift Testing outside the default search paths).
set -euo pipefail
cd "$(dirname "$0")"
# `bun check` / `bun fmt` are newer than some installed Buns: type check with tsc instead, and skip formatting.
if bun check --help >/dev/null 2>&1; then bun check src/typescript/index.ts; else ./node_modules/.bin/tsc --noEmit -p .; fi
if bun fmt --help >/dev/null 2>&1; then bun fmt --check .; else echo "(bun fmt unavailable: formatting not checked)"; fi
bun test tests/typescript
swift format lint --strict -r src/swift tests/swift
DEV=/Library/Developer/CommandLineTools/Library/Developer
FLAGS=()
[[ -d "$DEV/Frameworks/Testing.framework" ]] && FLAGS=(
  -Xswiftc -F -Xswiftc "$DEV/Frameworks" -Xlinker -F -Xlinker "$DEV/Frameworks"
  -Xlinker -rpath -Xlinker "$DEV/Frameworks" -Xlinker -rpath -Xlinker "$DEV/usr/lib"
)
swift test "${FLAGS[@]}" 2>&1 | grep -E "✔|✘|error:|Test run"
