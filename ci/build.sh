#!/bin/bash
# Build driver v9: compressed swap, OOM guard, live diagnostics, then the build inside a HOT-FIX loop:
# when a round fails it waits for a fix pushed to main (use "[skip ci]" in the commit message), re-injects
# the tree and retries - no new runner, no new 20 min sync.
set -o pipefail
W="${GITHUB_WORKSPACE:?}"
# run from a private copy so that updating device_tree/ci while we run can't corrupt this script
if [ -z "${CI_SELF_COPY:-}" ]; then
  mkdir -p "$RUNNER_TEMP/ci"
  cp "$W/device_tree/ci/pusher.sh" "$RUNNER_TEMP/ci/pusher.sh"
  cp "$0" "$RUNNER_TEMP/ci/build_run.sh"
  CI_SELF_COPY=1 exec bash "$RUNNER_TEMP/ci/build_run.sh" "$@"
fi
LOG="$W/build.log"; : > "$LOG"
export W LOG
say() { echo "[ci $(date +%T)] $*" | tee -a "$LOG"; }
cd "$W/aera" || exit 1

# 1) protect the runner agent from the OOM killer
for p in $(pgrep -f 'Runner.Listener|Runner.Worker'); do
  echo -900 | sudo tee "/proc/$p/oom_score_adj" >/dev/null 2>&1 || true
done

# 2) live diagnostics every 10 s (ci-logs branch)
if [ -n "${GH_TOKEN:-}" ]; then
  export GH_TOKEN REPO_SLUG
  sudo -E nice -n -15 bash "$RUNNER_TEMP/ci/pusher.sh" >/dev/null 2>&1 &
fi

# 3) compressed-RAM swap. Soong analysis of this tree needs ~30-40 GB of Go heap; it compresses ~6:1
setup_zram() {
  sudo modprobe zram 2>/dev/null || {
    sudo apt-get install -y -qq "linux-modules-extra-$(uname -r)" >/dev/null 2>&1
    sudo modprobe zram 2>/dev/null
  } || return 1
  local dev="" alg
  for alg in zstd lz4 lzo-rle; do
    dev=$(sudo zramctl --find --size 48G --algorithm "$alg" 2>/dev/null) && break
    dev=""
  done
  [ -n "$dev" ] || return 1
  echo 10G | sudo tee "/sys/block/$(basename "$dev")/mem_limit" >/dev/null 2>&1 || true
  sudo mkswap "$dev" >/dev/null && sudo swapon -p 100 "$dev" || return 1
  sudo sysctl -w vm.swappiness=100 vm.page-cluster=0 >/dev/null 2>&1 || true
  say "zram swap active on $dev ($alg): 48G logical, 10G RAM limit"
}
setup_zram || say "WARNING: zram not available, running without compressed swap"

# 4) OOM guard: if RAM is exhausted, kill only the build (soong/kati), never the runner
if command -v earlyoom >/dev/null 2>&1; then
  sudo systemctl stop earlyoom 2>/dev/null || true
  # shellcheck disable=SC2024  # the log lives on the runner-owned build volume
  sudo nohup earlyoom -m 1 -s 100 -r 30 -p \
    --prefer '^(soong_build|ckati|ninja)$' \
    --avoid '^(Runner.Listener|Runner.Worker|provjobd.*|systemd|sshd|dockerd|containerd)$' \
    > "$W/earlyoom.log" 2>&1 &
fi

# keep temp/cache files OFF the nearly-full root disk
export TMPDIR="$W/tmp" GOCACHE="$W/gocache" XDG_CACHE_HOME="$W/xdg-cache" CCACHE_DIR="$W/ccache"
mkdir -p "$TMPDIR" "$GOCACHE" "$XDG_CACHE_HOME" "$CCACHE_DIR"
export ALLOW_MISSING_DEPENDENCIES=true LC_ALL=C GOGC=25

GOALS=(adbd recoveryimage)
run_build() {
  build/soong/soong_ui.bash --make-mode -j4 "${GOALS[@]}" 2>&1 | tee -a "$LOG" "$W/build.out"
  return "${PIPESTATUS[0]}"
}

build_once() {
  local rc
  bash "$W/device_tree/ci/inject.sh" >>"$LOG" 2>&1 || { say "inject failed"; return 2; }
  unset TARGET_PRODUCT
  source build/envsetup.sh >>"$LOG" 2>&1
  lunch twrp_tulip-bp2a-eng >>"$LOG" 2>&1 || lunch twrp_tulip-eng >>"$LOG" 2>&1
  if [ -z "${TARGET_PRODUCT:-}" ]; then
    say "LUNCH FAILED. Errors:"
    grep -E "error:|Error:" "$LOG" | sort -u | tail -n 8 | cut -c1-300 | tee -a "$LOG"
    return 3
  fi
  say "lunch ok: TARGET_PRODUCT=$TARGET_PRODUCT"
  say "=== BUILD: ${GOALS[*]} ==="
  : > "$W/build.out"
  run_build; rc=$?
  # Fallback: a partition symlink in out/.../root clashing with a real dir in recovery/root
  if [ "$rc" -ne 0 ] && grep -q "could not make way for new symlink" "$W/build.out"; then
    say "remediation: removing partition symlinks that clash with real dirs"
    for d in vendor odm product system_ext; do
      [ -L "out/target/product/tulip/root/$d" ] && rm -f "out/target/product/tulip/root/$d"
    done
    : > "$W/build.out"
    run_build; rc=$?
  fi
  # size diagnostics (published by the final step as final-bpcounts.txt)
  if [ -d out/target/product/tulip/recovery/root ]; then
    (
      cd out/target/product/tulip/recovery/root || exit 0
      echo "== top-level dirs (du) =="; du -sh ./* 2>/dev/null | sort -rh | head -15
      echo "== biggest files =="; find . -type f -printf '%s %p\n' | sort -rn | head -40 | awk '{printf "%8.2f MB  %s\n", $1/1048576, $2}'
    ) > "$W/bpcounts.txt" 2>&1
    python3 "$W/device_tree/ci/ramdisk_report.py" out/target/product/tulip/recovery/root out/target/product/tulip/recovery.img >> "$W/bpcounts.txt" 2>&1
  fi
  if [ "$rc" -ne 0 ]; then
    say "BUILD FAILED rc=$rc. Errors:"
    grep -E "error:|FAILED:|too large" "$W/build.out" | sort -u | tail -n 8 | cut -c1-300 | tee -a "$LOG"
  fi
  return "$rc"
}

# wait up to 60 min for a new commit on main, then pull it into device_tree
wait_for_fix() {
  local cur new
  cur=$(git -C "$W/device_tree" rev-parse HEAD)
  say "WAITING for a fix on main (building ${cur:0:7}); polling every 20 s for up to 60 min"
  for _ in $(seq 1 180); do
    new=$(git ls-remote "https://github.com/${REPO_SLUG}.git" refs/heads/main 2>/dev/null | cut -f1)
    if [ -n "$new" ] && [ "$new" != "$cur" ]; then
      if git -C "$W/device_tree" fetch -q --depth 1 origin main && git -C "$W/device_tree" checkout -q -f FETCH_HEAD; then
        say "picked up fix ${new:0:7}"
        return 0
      fi
    fi
    sleep 20
  done
  return 1
}

RC=1
for round in 1 2 3 4 5 6 7 8 9 10; do
  say "##### ROUND $round (tree $(git -C "$W/device_tree" rev-parse --short HEAD)) #####"
  build_once; RC=$?
  [ "$RC" -eq 0 ] && break
  say "round $round failed (rc=$RC)"
  wait_for_fix || { say "no fix within 60 min - giving up"; break; }
done
ls -l out/target/product/tulip/*.img 2>/dev/null | tee -a "$LOG"
say "final rc=$RC"
exit "$RC"
