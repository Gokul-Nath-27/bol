#!/bin/zsh
# Runs the Swift tests and the TypeScript checks. Works with just the Command Line Tools
# (which ship Swift Testing outside the default search paths).
# Usage: ./test.sh          while coding
#        ./test.sh --full   before a release or reinstall: also builds and signs build/Bol.app and checks the result
set -euo pipefail
cd "$(dirname "$0")"
# `bun check` / `bun fmt` are newer than some installed Buns: type check with tsc instead, and skip formatting.
if bun check --help >/dev/null 2>&1; then scripts/limit 60 "type check" bun check src/typescript/index.ts; else scripts/limit 60 "type check" ./node_modules/.bin/tsc --noEmit -p .; fi
if bun fmt --help >/dev/null 2>&1; then bun fmt --check .; else echo "(bun fmt unavailable: formatting not checked)"; fi
scripts/limit 60 "TypeScript tests" bun test tests/typescript
scripts/limit 60 "Swift formatting" swift format lint --strict -r src/swift tests/swift
DEV=/Library/Developer/CommandLineTools/Library/Developer
FLAGS=()
[[ -d "$DEV/Frameworks/Testing.framework" ]] && FLAGS=(
  -Xswiftc -F -Xswiftc "$DEV/Frameworks" -Xlinker -F -Xlinker "$DEV/Frameworks"
  -Xlinker -rpath -Xlinker "$DEV/Frameworks" -Xlinker -rpath -Xlinker "$DEV/usr/lib"
)
scripts/limit 300 "building the Swift tests" swift build --build-tests "${FLAGS[@]}" 2>&1 | { grep -E "✘|error:" || true; }
scripts/limit 90 "Swift tests" swift test --skip-build "${FLAGS[@]}" 2>&1 | grep -E "✔|✘|error:|Test run"

if [[ " $* " == *" --full "* ]]; then
  scripts/limit 600 "build.sh" ./build.sh
  codesign --verify --deep --strict build/Bol.app
  echo "✓ Full check passed"
fi
