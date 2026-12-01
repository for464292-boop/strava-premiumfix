TARGET := iphone:clang:latest:17.0
ARCHS := arm64e

LIBRARY_NAME := StravaProbeApollo
StravaProbeApollo_FILES := premiumfix.m
StravaProbeApollo_CFLAGS := -fblocks -fno-objc-arc -O2 -Wno-error
StravaProbeApollo_LDFLAGS := -undefined dynamic_lookup $(THEOS_PROJECT_DIR)/libsubstrate.tbd
StravaProbeApollo_FRAMEWORKS := Foundation AudioToolbox

include $(THEOS)/makefiles/common.mk
include $(THEOS_MAKE_PATH)/library.mk
