# WeChatMerged —— Theos Makefile（GitHub Actions 云端编译专用）
# 产出原生 arm64 dylib，Mach-O 结构与 DouTu 一致，可被 TrollFools 正确签名。
#
# 【关键设计：完全不依赖 MobileSubstrate】
#   Theos 在 iOS 设备端默认用 MobileSubstrate 版 Logos 生成器，产物会引用
#   MSHookMessageEx / MSHookFunction 等符号。而 TrollFools 注入的微信进程里
#   没有 Substrate 运行时，dyld 解析不到这些符号 → 微信启动即闪退。
#   验证：llvm-nm -u DouTu.dylib | grep -i substrate 结果为 0，它能正常跑。
#   因此本工程：
#     1) 源文件是普通 .m（不是 .xm），完全不经过 Logos 处理
#     2) 所有 hook 用 ObjC runtime 自己实现（method_setImplementation）
#     3) 显式清空 LIBRARIES，杜绝链接 libsubstrate
#
# 使用 theos-action 提供的 SDK（iPhoneOS 16.5）。
# 目标 iOS 12，保证低 minos（避免高 minos 导致 dyld 拒绝加载）。
TARGET := iphone:clang:16.5:12.0
ARCHS  = arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = WeChatMerged
WeChatMerged_FILES = Tweak.m

# AdSupport 提供 ASIdentifierManager；UIKit/Foundation 提供界面与网络
WeChatMerged_FRAMEWORKS = UIKit Foundation AdSupport

WeChatMerged_CFLAGS = -fobjc-arc -Wno-unused-parameter -Wno-deprecated-declarations

# 关键：清空默认库列表，确保不会链上 libsubstrate
WeChatMerged_LIBRARIES =
WeChatMerged_WEAK_LIBRARIES =

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	@echo "Build done: .theos/obj/WeChatMerged.dylib"
