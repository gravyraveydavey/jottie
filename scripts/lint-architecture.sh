#!/bin/bash
# Jottie is a Swift package. Supply workspace markers to deslop-please for
# its supported scripts in a temporary tree, preserving their module paths.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
workspace=$(mktemp -d)
trap 'rm -rf "$workspace"' EXIT
git ls-files -z -- '*.js' '*.cjs' '*.mjs' '*.ts' '*.tsx' '*.py' |
    tar -cf - --null -T - | tar -xf - -C "$workspace"
printf '%s\n' '{"name":"jottie"}' > "$workspace/package.json"
printf '%s\n' '[project]' 'name = "jottie"' 'version = "0.0.0"' > "$workspace/pyproject.toml"
cd "$workspace"
deslop-please --lang js --lang py "$@"
