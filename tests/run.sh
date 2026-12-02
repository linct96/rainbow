#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
tests=(tests/*.sh)
for script in rainbow.sh "${tests[@]}"; do bash -n "$script"; done
shellcheck -x rainbow.sh "${tests[@]}"

for script in "${tests[@]}"; do
  [[ "$script" != tests/run.sh ]] || continue
  printf '\n==> %s\n' "$script"
  bash "$script"
done
printf '\nAll Rainbow checks passed.\n'
