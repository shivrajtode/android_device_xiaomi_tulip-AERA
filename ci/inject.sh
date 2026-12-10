#!/bin/bash
# (Re)inject this device tree into the AERA source tree: repo files + dev recovery/root + trimmed kernel DTBs.
set -uo pipefail
W="${GITHUB_WORKSPACE:?}"
T="$W/aera/device/xiaomi/tulip"
fail() { echo "::error::$*"; exit 1; }
DEV_SHA=d54196941157e56675cbc3f13df6e82f04c067ed
DEVSRC="$W/devsrc"
mkdir -p "$T"
rsync -a --exclude='.git' --exclude='.github' --exclude='ci' "$W/device_tree/" "$T/" || fail "rsync of device tree failed"
if [ ! -d "$DEVSRC/recovery/root" ]; then
  rm -rf "$DEVSRC"; mkdir -p "$DEVSRC"
  git -C "$DEVSRC" init -q
  git -C "$DEVSRC" fetch -q --depth 1 https://github.com/tedomi2705/fox_device_xiaomi_tulip.git "$DEV_SHA" || fail "cannot fetch the dev tree"
  git -C "$DEVSRC" checkout -q FETCH_HEAD || fail "cannot checkout the dev tree"
fi
rm -rf "$T/recovery/root"; mkdir -p "$T/recovery"
cp -a "$DEVSRC/recovery/root" "$T/recovery/root" || fail "cannot copy the dev recovery/root"
# fstab + twrp.flags: take the ones from the WORKING OrangeFox image (kept in this repo): f2fs-first /data with
# fscrypt v2, ext4/erofs logical partitions, persist backup=0, no wipeingui on cust. The dev tree's old A12.1
# versions are ext4-only with fscrypt v1.
cp "$W/device_tree/recovery/root/system/etc/twrp.flags" "$T/recovery/root/system/etc/twrp.flags" || fail "cannot copy twrp.flags"
cp "$W/device_tree/recovery/root/system/etc/recovery.fstab" "$T/recovery.fstab" || fail "cannot copy recovery.fstab"
python3 "$W/device_tree/ci/trim_dtb.py" "$T/prebuilt/Image.gz-dtb" 345 || echo "WARNING: DTB trim skipped"
echo "inject: done ($(git -C "$W/device_tree" rev-parse --short HEAD))"
