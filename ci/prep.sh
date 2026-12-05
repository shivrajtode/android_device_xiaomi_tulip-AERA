#!/bin/bash
# Prep: build deps + repo + AERA 16.0 sync + inject the tulip device tree + free disk.
set -uo pipefail
export DEBIAN_FRONTEND=noninteractive
W="${GITHUB_WORKSPACE:?}"
fail() { echo "::error::$*"; exit 1; }

echo "== disk / mem / cpu =="; df -h / "$W"; free -m; nproc
MEM_MB=$(free -m | awk '/^Mem:/{print $2}')
if [ "$MEM_MB" -lt 12000 ]; then
  fail "Runner has only ${MEM_MB} MB RAM: this repo is probably PRIVATE (private repos get 7 GB runners). Make it public, then re-run the workflow."
fi

sudo apt-get update -qq
sudo apt-get install -y -qq \
  git-core gnupg flex bison build-essential zip curl zlib1g-dev \
  libc6-dev-i386 x11proto-core-dev libx11-dev lib32z1-dev \
  libgl1-mesa-dev libxml2-utils xsltproc unzip fontconfig \
  python3 python-is-python3 rsync lz4 bc libssl-dev || fail "apt install failed"
for p in libncurses5 lib32ncurses-dev earlyoom; do
  sudo apt-get install -y -qq "$p" || echo "optional package $p not available"
done
sudo apt-get clean

mkdir -p ~/bin
curl -sL https://storage.googleapis.com/git-repo-downloads/repo -o ~/bin/repo || fail "cannot download repo"
chmod a+x ~/bin/repo
sudo ln -sf ~/bin/repo /usr/local/bin/repo
git config --global user.name "shivrajtode"
git config --global user.email "todeshivraj@gmail.com"
git config --global color.ui false

mkdir -p "$W/aera"
cd "$W/aera" || fail "no workdir"
repo init --depth=1 -u https://github.com/AERA-Recovery/android_manifest.git -b aera-16.0 || fail "repo init failed"
OK=0
for i in 1 2 3; do
  if repo sync -c --force-sync --no-clone-bundle --no-tags --optimized-fetch --prune -j8; then OK=1; break; fi
  echo "repo sync failed (attempt $i), retrying..."; sleep 20
done
[ "$OK" = 1 ] || fail "repo sync failed 3 times"
[ -f build/envsetup.sh ] || fail "build/envsetup.sh missing after sync"

T="$W/aera/device/xiaomi/tulip"
mkdir -p "$T"
rsync -a --exclude='.git' --exclude='.github' --exclude='ci' "$W/device_tree/" "$T/" || fail "rsync of device tree failed"
# Port the working OrangeFox tulip tree: recovery/root (vendor keymaster/gatekeeper/qseecomd blobs, twrp.flags,
# init/ueventd rc). Pinned to a commit so builds are reproducible.
DEV_SHA=d54196941157e56675cbc3f13df6e82f04c067ed
DEVSRC="$W/devsrc"
rm -rf "$DEVSRC"; mkdir -p "$DEVSRC"
git -C "$DEVSRC" init -q
git -C "$DEVSRC" fetch -q --depth 1 https://github.com/tedomi2705/fox_device_xiaomi_tulip.git "$DEV_SHA" || fail "cannot fetch the dev tree"
git -C "$DEVSRC" checkout -q FETCH_HEAD || fail "cannot checkout the dev tree"
rm -rf "$T/recovery/root"
mkdir -p "$T/recovery"
cp -a "$DEVSRC/recovery/root" "$T/recovery/root" || fail "cannot copy the dev recovery/root"
echo "== ported recovery/root from the dev tree: $(find "$T/recovery/root" -type f | wc -l) files =="

echo "== trimming kernel DTBs (SDM636 only, msm-id 345) =="
python3 "$W/device_tree/ci/trim_dtb.py" "$T/prebuilt/Image.gz-dtb" 345 || echo "WARNING: DTB trim skipped"
ls -la "$T" "$T/prebuilt"

echo "== disk after sync =="; df -h / "$W"
echo ".repo size: $(du -sh .repo 2>/dev/null | cut -f1)"
# free disk: the git object stores are not needed to build (checked-out files stay)
rm -rf .repo/project-objects .repo/projects
echo "== disk after freeing .repo git data =="; df -h / "$W"
echo "PREP DONE"
