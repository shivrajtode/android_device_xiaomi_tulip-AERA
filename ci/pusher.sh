#!/bin/bash
# Live diagnostics: ring buffer of 12 snapshots (every 10 s) pushed to the ci-logs branch.
D="${RUNNER_TEMP:-/tmp}/livelog"; rm -rf "$D"; mkdir -p "$D"; cd "$D" || exit 1
git init -q -b ci-logs
git config user.name ci; git config user.email ci@users.noreply.github.com
URL="https://x-access-token:${GH_TOKEN}@github.com/${REPO_SLUG}.git"
n=0
while true; do
  i=$(printf '%02d' $((n % 12)))
  {
    echo "### $(date -u +%T) snap=$n"; uptime
    for f in memory io cpu; do echo "PSI $f: $(head -1 /proc/pressure/$f 2>/dev/null)"; done
    free -m | sed -n '1,3p'
    df -h / "$W" 2>/dev/null | tail -n 2
    echo "procs=$(find /proc -maxdepth 1 -name '[0-9]*' | wc -l)"
    swapon --show 2>/dev/null | head -4
    zramctl 2>/dev/null | head -3
    for p in $(pgrep -f 'bin/soong_build' | head -2); do
      echo "soong_build[$p]: $(grep -E 'VmHWM|VmRSS|VmSwap' /proc/$p/status | tr '\n' ' ' | tr -s ' \t' ' ')"
    done
    ps -eo pid,rss,pcpu,stat,etime,args --sort=-rss | head -7 | cut -c1-150
    echo "-- earlyoom --"; tail -n 4 "$W/earlyoom.log" 2>/dev/null | cut -c1-200
    echo "-- dmesg --"; dmesg 2>/dev/null | tail -n 6 | cut -c1-200
  } > "snap-$i.txt" 2>&1
  cp "snap-$i.txt" latest.txt
  tail -n 40 "$LOG" > build-live.log 2>/dev/null
  sed -i 's#x-access-token:[^@]*@#x-access-token:***@#g' snap-*.txt latest.txt build-live.log 2>/dev/null
  git add -A; git commit -q --allow-empty -m "snap $n"
  git push -q -f "$URL" HEAD:ci-logs >/dev/null 2>&1
  n=$((n+1)); sleep 10
done
