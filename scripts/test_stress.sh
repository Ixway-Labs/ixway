#!/usr/bin/env bash
# Repeat a focused selection in fresh VMs. A later pass never erases a failure.
set -euo pipefail
export MIX_ENV=test

runs=${TEMPER_RUNS:-3}
seed=${TEMPER_SEED:-41000}
if [[ ! $runs =~ ^[0-9]+$ || ${#runs} -gt 2 ]] || ((10#$runs < 2 || 10#$runs > 10)); then
  echo "TEMPER_RUNS must be an integer from 2 to 10" >&2
  exit 2
fi
if [[ ! $seed =~ ^[0-9]+$ || ${#seed} -gt 6 ]]; then
  echo "TEMPER_SEED must be an integer from 0 to 999999" >&2
  exit 2
fi
runs=$((10#$runs))
seed=$((10#$seed))

targets=("$@")
if ((${#targets[@]} == 0)); then
  while IFS= read -r target; do
    [[ -z $target || $target == \#* ]] || targets+=("$target")
  done < scripts/flaky_test_targets.txt
fi
for target in "${targets[@]}"; do
  if [[ ! $target =~ ^(test|qualification)/.+\.exs(:[1-9][0-9]*)?$ || ! -f ${target%%:*} ]]; then
    echo "Expected an existing test/ or qualification/ .exs target, optionally with :LINE: $target" >&2
    exit 2
  fi
done

log_root=${TEMPER_LOG_DIR:-${TMPDIR:-/tmp}}
mkdir -p "$log_root"
directory=$(mktemp -d "$log_root/ixway-stress.XXXXXX")
status=0
printf 'Fresh-VM repeats: %s; database partition: %s; logs: %s\n' "$runs" "${MIX_TEST_PARTITION:-default}" "$directory"
if git rev-parse HEAD > "$directory/sha.txt" 2>/dev/null; then
  git status --porcelain > "$directory/working-tree.txt"
elif [[ ${TEMPER_SHA:-} =~ ^[0-9a-f]{40}$ ]]; then
  printf '%s\n' "$TEMPER_SHA" > "$directory/sha.txt"
  printf '%s\n' 'Isolated source export; exact bytes require its source manifest.' > "$directory/working-tree.txt"
else
  echo "An isolated export requires TEMPER_SHA and a retained source manifest." >&2
  exit 2
fi
printf '%s\n' "${targets[@]}" > "$directory/targets.txt"
if [[ -s $directory/working-tree.txt ]]; then
  echo "Working tree is dirty; Temper will report divergence as lower-confidence suspects."
fi

for ((index = 0; index < runs; index++)); do
  current_seed=$(((seed + index) % 1000000))
  echo "Run $((index + 1))/$runs, seed $current_seed"
  # PIPESTATUS retains Mix's exit code while tee preserves complete logs.
  set +e
  mix test "${targets[@]}" --seed "$current_seed" --warnings-as-errors 2>&1 | tee "$directory/seed-$current_seed.log"
  results=("${PIPESTATUS[@]}")
  set -e
  if ((results[0] != 0 || results[1] != 0)); then status=1; fi
done

mix temper.report || status=1
mix temper.doctor || status=1
echo "Repeat-run logs: $directory"
exit "$status"
