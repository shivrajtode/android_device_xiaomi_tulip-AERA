#!/bin/bash
# Build driver v7: big compressed swap, OOM guard, live diagnostics,
# analysis with auto-repair + prune ladder, then the recovery build.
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

# where are the Android.bp files? (guides pruning decisions)
find . -path ./out -prune -o -name Android.bp -print 2>/dev/null | awk -F/ '{print $2"/"$3}' | sort | uniq -c | sort -rn | head -60 > "$W/bpcounts.txt"
say "Android.bp files total: $(find . -path ./out -prune -o -name Android.bp -print 2>/dev/null | wc -l)"

# keep temp/cache files OFF the nearly-full root disk
export TMPDIR="$W/tmp" GOCACHE="$W/gocache" XDG_CACHE_HOME="$W/xdg-cache" CCACHE_DIR="$W/ccache"
mkdir -p "$TMPDIR" "$GOCACHE" "$XDG_CACHE_HOME" "$CCACHE_DIR"
export ALLOW_MISSING_DEPENDENCIES=true LC_ALL=C GOGC=25

source build/envsetup.sh >>"$LOG" 2>&1
lunch twrp_tulip-bp2a-eng >>"$LOG" 2>&1 || lunch twrp_tulip-eng >>"$LOG" 2>&1
if [ -z "${TARGET_PRODUCT:-}" ]; then say "lunch failed"; tail -n 40 "$LOG"; exit 1; fi
say "lunch ok: TARGET_PRODUCT=$TARGET_PRODUCT"

cleanup_build() { pkill -f 'bin/soong_build'; pkill -x ckati; pkill -x ninja; pkill -f soong_ui; sleep 5; return 0; }

# Neutralise Android.bp files of projects a recovery never needs (files stay, nothing is parsed).
prune_level() {
  local dirs=""
  case "$1" in
    1) dirs="cts test tools/tradefederation tools/loganalysis tools/netsim tools/platform-compat tools/test tools/content_addressed_storage tools/deviceinfra development sdk dalvik" ;;
    2) dirs="libcore packages/providers packages/screensavers packages/services/Telecomm frameworks/opt/net frameworks/libs/gsma_services frameworks/libs/binary_translation packages/modules/AdServices packages/modules/AppSearch packages/modules/HealthFitness packages/modules/OnDevicePersonalization packages/modules/Profiling packages/modules/RemoteKeyProvisioning packages/modules/Scheduling packages/modules/Uwb packages/modules/UprobeStats packages/modules/IPsec packages/modules/ImsMedia packages/modules/IntentResolver packages/modules/DeviceLock packages/modules/ConfigInfrastructure packages/modules/CrashRecovery packages/modules/Telephony packages/modules/Media packages/modules/Permission packages/modules/Bluetooth packages/modules/SdkExtensions" ;;
  esac
  local d n=0
  for d in $dirs; do
    [ -d "$d" ] || continue
    n=$((n + $(find "$d" -name 'Android.bp' | wc -l)))
    find "$d" -name 'Android.bp' -delete
  done
  say "prune level $1: neutralised $n Android.bp files"
}

# After a prune, some remaining Android.bp may use a module type defined by a pruned dir.
# Soong lists all of them at once ("unrecognized module type"), so remove those files and retry.
repair_unrecognized() {
  local n=0 f
  for f in $(sed 's/\x1b\[[0-9;]*m//g' "$W/analysis.out" | sed -n 's/^error: \(.*Android\.bp\):[0-9]*:[0-9]*: unrecognized module type.*/\1/p' | sort -u); do
    if [ -f "$f" ]; then rm -f "$f"; n=$((n + 1)); say "removed $f (uses a pruned module type)"; fi
  done
  echo "$n"
}

OKA=0
for LVL in 0 1 2; do
  [ "$LVL" -gt 0 ] && prune_level "$LVL"
  for TRY in 1 2 3 4; do
    say "=== PHASE 1 (prune level $LVL, try $TRY): analysis only ==="
    : > "$W/analysis.out"
    timeout --kill-after=60 45m build/soong/soong_ui.bash --make-mode nothing 2>&1 | tee -a "$LOG" "$W/analysis.out"; RC=${PIPESTATUS[0]}
    say "phase1 level=$LVL try=$TRY rc=$RC"
    if [ "$RC" -eq 0 ]; then OKA=1; break 2; fi
    cleanup_build
    N=$(repair_unrecognized)
    [ "$N" -gt 0 ] || break
  done
done
[ "$OKA" = 1 ] || { say "analysis failed at every level"; exit 1; }

say "=== PHASE 2: adbd + recoveryimage ==="
build/soong/soong_ui.bash --make-mode -j3 adbd recoveryimage 2>&1 | tee -a "$LOG"; RC=${PIPESTATUS[0]}
say "phase2 rc=$RC"
exit "$RC"
