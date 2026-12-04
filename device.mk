#
# Copyright (C) 2026 AERA Recovery Project
# SPDX-License-Identifier: Apache-2.0
#

DEVICE_PATH := device/xiaomi/tulip

PRODUCT_CHECK_PREBUILT_MAX_PAGE_SIZE := false

# Dynamic partitions (retrofit)
PRODUCT_USE_DYNAMIC_PARTITIONS := true
PRODUCT_RETROFIT_DYNAMIC_PARTITIONS := true

PRODUCT_COPY_FILES += \
    system/core/libprocessgroup/profiles/task_profiles.json:recovery/root/system/etc/task_profiles.json

# qcom decryption
PRODUCT_PACKAGES += \
    qcom_decrypt \
    qcom_decrypt_fbe

PRODUCT_PACKAGES += aera-browser-jail

PRODUCT_SOONG_NAMESPACES += \
    $(DEVICE_PATH)

PRODUCT_VENDOR_PROPERTIES += \
    ro.hardware.egl=adreno

PRODUCT_DEFAULT_PROPERTY_OVERRIDES += \
    ro.secure=1 \
    ro.adb.secure=0 \
    ro.allow.mock.location=0 \
    ro.hardware.keystore=sdm660 \
    ro.hardware.gatekeeper=sdm660

$(call inherit-product, $(DEVICE_PATH)/aera_tulip.mk)
