# AERA Recovery - Xiaomi Redmi Note 6 Pro (tulip)

Unofficial [AERA Recovery](https://github.com/AERA-Recovery) (Android 16 base) device tree for the
**Redmi Note 6 Pro (`tulip`, SDM636)**.

Credits: partition layout, crypto setup, `recovery.fstab` and the vendor blobs come from the OrangeFox tree
<https://github.com/tedomi2705/fox_device_xiaomi_tulip> (Shekhawat2 / tedomi2705). The prebuilt kernel is the
one from the OrangeFox image that boots on this device.

## Status
Work in progress - **not boot-tested yet**. Do not flash it blindly.

## Build (GitHub Actions)
**The repo must be public.** GitHub only gives private repos small runners (7 GB RAM, ~29 GB disk); this build
needs the 16 GB / ~150 GB runner that public repos get (`ci/prep.sh` stops early on a small runner).

Push to `main` or run **Actions > Build AERA Recovery (tulip) > Run workflow**. The scripts live in `ci/`:
- `prep.sh` syncs `AERA-Recovery/android_manifest` (`aera-16.0`), injects this tree, ports `recovery/root`
  from the dev tree (pinned commit) and trims the kernel's appended DTBs to the SDM636 ones.
- `build.sh` adds compressed swap (the Soong analysis needs ~30 GB) and builds `adbd recoveryimage`.
- Live diagnostics are pushed to the `ci-logs` branch while a build runs.

## Testing without risk
1. Back up the current recovery (as root): `dd if=/dev/block/bootdevice/by-name/recovery of=/sdcard/recovery_backup.img`
2. **Boot it once without flashing** (nothing is written to the phone): `fastboot boot recovery.img`
   (from a PC, or from a rooted Android device with Termux `android-tools` over an OTG cable).
   If it hangs, hold power for ~10 s - the phone starts normally.
3. Flash to the `recovery` partition only after the test boot works. Never touch other partitions.

## Specifications
- **SoC:** Qualcomm Snapdragon 636 (SDM660 platform), ARM64
- **Display:** 1080 x 2280
- **Recovery partition:** 64 MiB (67,108,864 bytes) - an image smaller than that is fine
- **Boot image header:** v0, gzip ramdisk, retrofit dynamic partitions (system + vendor + cust = super)
