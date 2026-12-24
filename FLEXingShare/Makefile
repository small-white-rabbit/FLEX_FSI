# ─── FLEXingShare.appex（系统分享扩展）────────────────────────────────────────
# 作为 FLEXingManager.app 的子项目编译，安装进 App 的 PlugIns 目录。
# 注意：
#   · 必须用 -DFLEXING_MANAGER_APP=1 编译 —— 扩展也在 App 沙盒内，
#     硬链 libroothide.dylib 会和 P7 一样在启动瞬间 abort；
#   · 签名用 FLEXingShare.entitlements（platform-application + no-sandbox），
#     否则写不进 jbroot 下的分享收件箱。

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = FLEXingShare
FLEXingShare_FILES = FLEXingShareViewController.m \
	../Shared/FLEXingConfig.m \
	../Shared/FLEXingShareInbox.m
FLEXingShare_FRAMEWORKS = UIKit Foundation CoreFoundation
FLEXingShare_CFLAGS += -DFLEXING_MANAGER_APP=1 -fobjc-arc -w -I../Shared
FLEXingShare_CODESIGN_FLAGS = -S$(CURDIR)/../FLEXingShare.entitlements
FLEXingShare_INSTALL_PATH = /Applications/FLEXingManager.app/PlugIns
FLEXingShare_RESOURCE_DIRS = Resources
# 若 Theos 版本支持 BUNDLE_EXTENSION，直接产出 .appex；不支持的版本由根
# Makefile 的 before-package 兜底改名（两种都能落地，避免依赖特定 Theos 版本）。
BUNDLE_EXTENSION = appex

# 3.7.22：appex 的可执行文件必须是 MH_EXECUTE，入口为 Foundation 的
# NSExtensionMain —— 系统（pluginkit / launchd）是直接 exec 扩展二进制来拉起
# 扩展进程的。Theos 的 bundle.mk 默认追加 `-dynamiclib`，产出的是 MH_DYLIB，
# 根本没法被 exec：表现就是分享面板里点「分享到 FLEXing」后屏幕暗一下又弹回，
# 既没有扩展界面、也不会有任何日志（3.7.21 的真机现象）。
#   · DYNAMIC_LIBRARY=0 让 bundle.mk 不再传 -dynamiclib，链接器按可执行文件输出；
#   · -Wl,-e,_NSExtensionMain 指定扩展入口（Foundation 导出，等价 Xcode 的
#     LD_ENTRY_POINT=_NSExtensionMain）。
FLEXingShare_DYNAMIC_LIBRARY = 0
FLEXingShare_LDFLAGS += -Wl,-e,_NSExtensionMain

include $(THEOS_MAKE_PATH)/bundle.mk
