#!/bin/bash
# Build driver v8: compressed swap, OOM guard, live diagnostics, then ONE build (adbd + recoveryimage).
set -o pipefail
W="${GITHUB_WORKSPACE:?}"
LOG="$W/build.log"; : > "$LOG"
export W LOG
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
say() { echo "[ci $(date +%T)] $*" | tee -a "$LOG"; }
cd "$W/aera" || exit 1

# 1) protect the runner agent from the OOM killer
for p in $(pgrep -f 'Runner.Listener|Runner.Worker'); do
  echo -900 | sudo tee "/proc/$p/oom_score_adj" >/dev/null 2>&1 || true
done

# 2) live diagnostics every 10 s (ci-logs branch)
if [ -n "${GH_TOKEN:-}" ]; then
  export GH_TOKEN REPO_SLUG
  sudo -E nice -n -15 bash "$HERE/pusher.sh" >/dev/null 2>&1 &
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
swapon --show | tee -a "$LOG"

# 4) OOM guard: if RAM is exhausted, kill only the build (soong/kati), never the runner
if command -v earlyoom >/dev/null 2>&1; then
  sudo systemctl stop earlyoom 2>/dev/null || true
  # shellcheck disable=SC2024  # the log lives on the runner-owned build volume
  sudo nohup earlyoom -m 1 -s 100 -r 30 -p \
    --prefer '^(soong_build|ckati|ninja)$' \
    --avoid '^(Runner.Listener|Runner.Worker|provjobd.*|systemd|sshd|dockerd|containerd)$' \
    > "$W/earlyoom.log" 2>&1 &
fi

say "disk before build:"; df -h / "$W" | tee -a "$LOG"

# keep temp/cache files OFF the nearly-full root disk
export TMPDIR="$W/tmp" GOCACHE="$W/gocache" XDG_CACHE_HOME="$W/xdg-cache" CCACHE_DIR="$W/ccache"
mkdir -p "$TMPDIR" "$GOCACHE" "$XDG_CACHE_HOME" "$CCACHE_DIR"
export ALLOW_MISSING_DEPENDENCIES=true LC_ALL=C GOGC=25

source build/envsetup.sh >>"$LOG" 2>&1
lunch twrp_tulip-bp2a-eng >>"$LOG" 2>&1 || lunch twrp_tulip-eng >>"$LOG" 2>&1
if [ -z "${TARGET_PRODUCT:-}" ]; then say "lunch failed"; tail -n 40 "$LOG"; exit 1; fi
say "lunch ok: TARGET_PRODUCT=$TARGET_PRODUCT"

GOALS=(adbd recoveryimage)
run_build() {
  build/soong/soong_ui.bash --make-mode -j4 "${GOALS[@]}" 2>&1 | tee -a "$LOG" "$W/build.out"
  return "${PIPESTATUS[0]}"
}

say "=== BUILD: ${GOALS[*]} ==="
: > "$W/build.out"
run_build; RC=$?

# Fallback: if a partition symlink in out/.../root still clashes with a real dir in recovery/root,
# drop the symlink and continue the (incremental) build once.
if [ "$RC" -ne 0 ] && grep -q "could not make way for new symlink" "$W/build.out"; then
  say "remediation: removing partition symlinks that clash with real dirs"
  for d in vendor odm product system_ext; do
    if [ -L "out/target/product/tulip/root/$d" ]; then rm -f "out/target/product/tulip/root/$d"; say "removed symlink root/$d"; fi
  done
  : > "$W/build.out"
  run_build; RC=$?
fi
# size diagnostics (published by the final step as final-bpcounts.txt)
if [ -d out/target/product/tulip/recovery/root ]; then
  (
    cd out/target/product/tulip/recovery/root || exit 0
    echo "== top-level dirs (du) =="; du -sh ./* 2>/dev/null | sort -rh | head -15
    echo "== biggest files =="; find . -type f -printf '%s %p\n' | sort -rn | head -40 | awk '{printf "%8.2f MB  %s\n", $1/1048576, $2}'
  ) > "$W/bpcounts.txt" 2>&1
fi
ls -l out/target/product/tulip/*.img 2>/dev/null | tee -a "$LOG"
say "build rc=$RC"
exit "$RC"
