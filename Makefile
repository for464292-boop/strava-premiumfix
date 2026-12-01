TARGET := iphone:clang:latest:17.0
ARCHS := arm64 arm64e

LIBRARY_NAME := StravaPremiumFix
StravaPremiumFix_FILES := premiumfix.m
StravaPremiumFix_CFLAGS := -fblocks -fno-objc-arc -O2 -Wno-deprecated-declarations -Wno-error -Wno-unused-function -Wno-incompatible-pointer-types
StravaPremiumFix_LDFLAGS := -undefined dynamic_lookup $(THEOS_PROJECT_DIR)/libsubstrate.tbd
StravaPremiumFix_FRAMEWORKS := Foundation AudioToolbox

include $(THEOS)/makefiles/common.mk
include $(THEOS_MAKE_PATH)/library.mk
