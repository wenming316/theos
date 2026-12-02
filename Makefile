# WeChatMerged —— Theos Makefile（GitHub Actions 云端编译专用）
# 产出原生 arm64 dylib，Mach-O 结构与 DouTu 一致，可被 TrollFools 正确签名。

# 使用 theos-action 提供的 SDK（iPhoneOS 16.5 / 含私有框架符号）。
# 目标 iOS 11，保证 LC_VERSION_MIN_IPHONEOS + 低 minos（关键：避免 iOS18 minos 导致 dyld 拒绝加载）。
TARGET := iphone:clang:16.5:11.0
ARCHS  = arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = WeChatMerged
WeChatMerged_FILES = Tweak.xm
# AdSupport 提供 ASIdentifierManager；UIKit/Foundation 提供界面与网络
WeChatMerged_FRAMEWORKS = UIKit Foundation AdSupport
WeChatMerged_CFLAGS = -fobjc-arc -Wno-unused-parameter -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk
