ifeq ($(SIMULATOR),1)
	export ARCHS = arm64 x86_64
	export TARGET = simulator:clang::15.0
else
	# 1.7.31（审查 F3-3）：本地 `make package` 默认出 rootless 包（/var/jb）。要装到 roothide
	# 设备必须显式传 THEOS_PACKAGE_SCHEME=roothide（两个 CI 都显式传参，不受这里影响）。
	# 注意 control 里的 `Architecture: iphoneos-arm64` 只是占位符：Theos 打包时按 scheme
	# 覆盖成 iphoneos-arm64 / iphoneos-arm64e / iphoneos-arm，不要手改它来切换包格式
	# （见下方 before-package 核对）。
	THEOS_PACKAGE_SCHEME ?= rootless
	export THEOS_PACKAGE_SCHEME
	export ARCHS = arm64 arm64e
	export TARGET = iphone:latest:15.0
endif

# FLEX 子模块的全部本地补丁统一由脚本按序应用（顺序见脚本内 apply_one 列表）：
# - mkdir 目录锁串行化多次 Makefile 解析 / 并行子 make 的并发应用；
# - 每个补丁用其独有标记行判重，避免后续补丁改动相邻行后 `git apply --reverse --check`
#   误判为未应用（54348dd 的 metadata safety 报错根因）；
# - 任一补丁无法应用或应用后校验不到标记立即非零退出，Makefile 随之 $(error) 中止，
#   绝不静默漏修。
FLEX_PATCH_SCRIPT := $(CURDIR)/tools/apply_flex_patches.sh
FLEX_PATCH_STATUS := $(shell bash "$(FLEX_PATCH_SCRIPT)" "$(CURDIR)/libflex/FLEX" >/dev/null 2>&1 && echo ok)
ifeq ($(strip $(FLEX_PATCH_STATUS)),)
$(error FLEX patches failed to apply; run: bash tools/apply_flex_patches.sh libflex/FLEX)
endif

# 只保留 plist 生成脚本：其余历史兼容脚本的效果已固化进源码，
# 构建期不再对 Tweak.xm / Shared 做文本注入（1.7.29 清理）。
ifneq ($(wildcard tools/flex4-autoflex-option-a.py),)
$(shell python3 tools/flex4-autoflex-option-a.py >/dev/null 2>&1 || true)
endif

INSTALL_TARGET_PROCESSES = SpringBoard
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FLEXing
$(TWEAK_NAME)_GENERATOR = internal
$(TWEAK_NAME)_FILES = Tweak.xm SpringBoard.xm Shared/FLEXingConfig.m \
	Shared/FLEXingAppConfig.m \
	Shared/FLEXingJailbreakProbes.m \
	Shared/FLEXingNavigationController.m \
	Shared/FLEXingPathSearch.m \
	Shared/FLEXingNoticePanel.m \
	Shared/FLEXingShareCenter.m \
	Shared/FLEXingImportInbox.m \
	Shared/FLEXingAdMemory.m \
	Shared/FLEXingExternalAdLexicon.m \
	Shared/FLEXingPackManager.m \
	Shared/FLEXingRuleDisplayCell.m \
	Patches/FLEXingNativeHook.m \
	Patches/FLEXingRuleModel.m \
	Patches/FLEXingTypeEncoding.m \
	Patches/FLEXingRuleStore.m \
	Patches/FLEXingUnitEngine.m \
	Patches/FLEXingViewEngine.m \
	Patches/FLEXingPlaceholderHealer.m \
	Patches/FLEXingFeedAdHider.m \
	Patches/FLEXingFeedAdDataFilter.m \
	Patches/FLEXingHookRegistry.m \
	Patches/FLEXingForwardEngine.m \
	Patches/FLEXingLaunchAdTerminator.m \
	Patches/FLEXingLaunchFlowSkipper.m \
	Patches/FLEXingPageAdSlotTakeover.m \
	Patches/FLEXingAdDiagnostics.m \
	Patches/FLEXingRuleAudit.m \
	Patches/FLEXingPullPosterGuard.m \
	Patches/FLEXingMotionAdShield.m \
	Patches/FLEXingJailbreakShield.m \
	Patches/FLEXingLaunchGuard.m \
	Patches/FLEXingRuleInstaller.m \
	Patches/FLEXingLazyLoadController.m \
	Patches/FLEXingRuleBridge.m \
	Patches/FLEXingRuleEditorController.m \
	Patches/FLEXingMethodPickerController.m \
	Patches/FLEXingElementPriors.m \
	Patches/FLEXingOcclusionAnalyzer.m \
	Patches/FLEXingElementScorer.m \
	Patches/FLEXingAdEvidenceModel.m \
	Patches/FLEXingAdControlChainAnalyzer.m \
	Patches/FLEXingMethodAnalyzer.m \
	Patches/FLEXingAdSDKPresets.m \
	Patches/FLEXingAdLoadSpecs.m \
	Patches/FLEXingSmartReport.m \
	Patches/FLEXingSmartCenterController.m \
	Patches/FLEXingGlobalClassPickerController.m \
	Patches/FLEXingGlobalAdScoutController.m \
	Patches/FLEXingAdControlHeuristics.m \
	Patches/FLEXingAdIntelligenceEngine.m \
	Patches/FLEXingLaunchLifecycleAnalyzer.m \
	Patches/FLEXingFeedStructureAnalyzer.m \
	Patches/FLEXingAdCandidate.m \
	Patches/FLEXingAdVerification.m \
	Patches/FLEXingAdCaseStore.m \
	Patches/FLEXingNetworkAdBlocker.m \
	Patches/FLEXingNetworkFilterRuntime.m \
	Patches/FLEXingNetworkProbe.m \
	Patches/FLEXingNetworkMonitorController.m \
	Shared/FLEXingNetworkRuleModel.m \
	Shared/FLEXingNetworkRuleStore.m \
	Patches/FLEXingAdConfigRewriter.m \
	Patches/FLEXingDataFlowAnalyzer.m \
	Patches/FLEXingHitStats.m \
	Patches/FLEXingHitReporter.m \
	Patches/FLEXingAICaptureIntent.m \
	Patches/FLEXingAIRuleSpec.m \
	Patches/FLEXingAIContextBuilder.m \
	Patches/FLEXingAIRuleValidator.m \
	Patches/FLEXingAITargetPickerController.m \
	Patches/FLEXingAICaptureViewController.m
$(TWEAK_NAME)_FRAMEWORKS = UIKit Foundation CoreFoundation WebKit
$(TWEAK_NAME)_CFLAGS += -fobjc-arc -w -IShared -IPatches
# 3.10.45：不再强链接 libsubstrate（ellekit 在 roothide 下提供）。部分进程里越狱库
# 路径可能不可见 / 不可加载，dylib 只要带一条解析不了的 LC_LOAD_DYLIB，dyld
# 就会放弃整个 FLEXing.dylib，连 %ctor 的 ctor.reached 都进不来（注入诊断零记录）。
# 现在 dylib 依赖只剩系统库；Logos %hook 注册引用的 MSHookMessageEx 由
# Patches/FLEXingNativeHook.m 用 libobjc 原生 API 实现（与 AppFixGuard 同思路）。
# -dead_strip_dylibs：即使 Theos 的 tweak.mk 仍默认追加 -lsubstrate，本 dylib 已不引用
# 它的任何符号，链接器会把这条 LC_LOAD_DYLIB 直接剥掉，保证依赖只剩系统库。
$(TWEAK_NAME)_LDFLAGS += -lz -Wl,-dead_strip_dylibs

include $(THEOS_MAKE_PATH)/tweak.mk

# ─── FLEXingManager.app（独立 App，SpringBoard 图标）────────────────────────
APPLICATION_NAME = FLEXingManager
FLEXingManager_FILES = \
	FLEXingManager/main.m \
	FLEXingManager/FLEXingAppDelegate.m \
	FLEXingManager/FLEXingCIContextGuard.m \
	FLEXingManager/FLEXingTabBarController.m \
	FLEXingManager/FLEXingHomeViewController.m \
	FLEXingManager/FLEXingAppIconLoader.m \
	FLEXingManager/FLEXingAppLauncher.m \
	FLEXingManager/FLEXingAppWheelView.m \
	FLEXingManager/FLEXingPatchListViewController.m \
	FLEXingManager/FLEXingDataViewController.m \
	FLEXingManager/FLEXingRuleExportViewController.m \
	FLEXingManager/FLEXingRuleExporter.m \
	FLEXingManager/FLEXingImportClassifier.m \
	FLEXingManager/FLEXingImportPresenter.m \
	FLEXingManager/FLEXingImportCoordinator.m \
	FLEXingManager/FLEXingImportPreviewViewController.m \
	FLEXingManager/FLEXingSettingsViewController.m \
	FLEXingManager/FLEXingInjectionDiagnosticsViewController.m \
	FLEXingManager/FLEXingAppsViewController.m \
	FLEXingManager/FLEXingAppSettingsViewController.m \
	FLEXingManager/FLEXingUsageViewController.m \
	FLEXingManager/FLEXingNetworkSubscriptionManager.m \
	FLEXingManager/FLEXingNetworkPermission.m \
	FLEXingManager/FLEXingSubscriptionViewController.m \
	FLEXingManager/FLEXingPackViewController.m \
	FLEXingManager/FLEXingNetworkRuleListViewController.m \
	FLEXingManager/FLEXingNetworkRuleEditorViewController.m \
	FLEXingManager/FLEXingAppNetworkRulesViewController.m \
	FLEXingManager/FLEXingNetworkMatchTestViewController.m \
	Shared/FLEXingNetworkRuleModel.m \
	Shared/FLEXingNetworkRuleStore.m \
	Shared/FLEXingConfig.m \
	Shared/FLEXingAppConfig.m \
	Shared/FLEXingJailbreakProbes.m \
	Shared/FLEXingNavigationController.m \
	Shared/FLEXingPathSearch.m \
	Shared/FLEXingAppEnumerator.m \
	Shared/FLEXingNoticePanel.m \
	Shared/FLEXingShareCenter.m \
	Shared/FLEXingImportInbox.m \
	Shared/FLEXingAdMemory.m \
	Shared/FLEXingExternalAdLexicon.m \
	Shared/FLEXingPackManager.m \
	Shared/FLEXingRuleDisplayCell.m \
	Patches/FLEXingRuleModel.m \
	Patches/FLEXingTypeEncoding.m \
	Patches/FLEXingRuleStore.m \
	Patches/FLEXingHitStats.m \
	Patches/FLEXingRuleAudit.m \
	Patches/FLEXingRuleEditorController.m \
	Patches/FLEXingMethodPickerController.m
# CoreImage：FLEXingCIContextGuard 需要 kCIContextUseSoftwareRenderer 常量与
# CIContext 类符号（分享面板「更多」闪退修复）。系统公共框架，全机型可用。
# CoreTelephony：FLEXingNetworkPermission 用 CTCellularData 监听蜂窝数据权限状态。
FLEXingManager_FRAMEWORKS = UIKit Foundation CoreFoundation CoreImage CoreTelephony
# zlib：导出 gzip 压缩（.json.gz）与导入自动解压（FLEXingRuleExporter）。
FLEXingManager_LDFLAGS += -lz
FLEXingManager_CFLAGS += -DFLEXING_MANAGER_APP=1 -fobjc-arc -w -IShared -IPatches -IFLEXingManager
FLEXingManager_INSTALL_PATH = /Applications
FLEXingManager_RESOURCE_DIRS = FLEXingManager/Resources
# 独立 App 需要写 jbroot 下的共享规则/偏好文件；普通沙盒 App 会被拒绝。
# 以 platform-application + no-sandbox 签名，才能与注入侧读写同一份数据。
FLEXingManager_CODESIGN_FLAGS = -SFLEXingManager.entitlements
# P7（roothide 独立 App 路径一致性 & 启动崩溃修复）：
#   真机证实：FLEXingManager 若在编译期通过 clang module autolink 硬链
#   libroothide.dylib，会在启动瞬间闪退（崩溃日志 bug_type 309 / DYLD
#   Library missing）。其 install_name 为
#   @loader_path/.jbroot/usr/lib/libroothide.dylib，而独立 App 的沙盒容器内
#   并无此文件，dyld 找不到即 abort。注入侧 FLEXing.dylib 不崩，是因为
#   roothide loader 在宿主进程启动时预载了 libroothide——独立 App 没有这个预载。
#   修复：用 -DFLEXING_MANAGER_APP=1（见上行 CFLAGS）区分 App / tweak 编译：
#     · App 侧：Shared/FLEXingConfig.h 的 FLEXING_ROOT_PATH_NS 宏展开为运行时
#       FLEXingResolveRootPath，从 [NSBundle mainBundle] 上溯两级推算 jbroot，
#       dlopen 系统 <jbroot>/usr/lib/libroothide.dylib 调真 jbroot()，失败则回退
#       字符串拼接。不硬链 → 不崩；且与注入侧走同一个 jbroot → 读写同一份规则。
#     · tweak 侧：仍直接 #import <rootless.h>，编译期链接，宿主进程已有预载。
#   before-package 的 otool 校验保证 App 二进制不会再次硬链 libroothide（防回归）。

include $(THEOS_MAKE_PATH)/application.mk

before-stage::
	find . -name ".DS_Store" -delete

# 设置项已合并进 FLEXingManager.app，不再安装 PreferenceLoader 面板
# （FLEXingPrefs.bundle 与 /Library/PreferenceLoader/Preferences/FLEXingPrefs.plist）。


# 内置智能扩展包：不依赖 RESOURCE_DIRS 的扁平化细节，显式落到
# FLEXingManager.app/SmartPacks/（PackManager.builtInPacks 首个查找目录），缺失即报错。
before-package::
	@smartdir="$(THEOS_STAGING_DIR)/Applications/FLEXingManager.app/SmartPacks"; \
	mkdir -p "$$smartdir"; \
	rm -f "$$smartdir"/*.fxpack; \
	cp -f FLEXingManager/Resources/SmartPacks/*.fxpack "$$smartdir/"; \
	count=$$(ls -1 "$$smartdir"/*.fxpack 2>/dev/null | wc -l | tr -d ' '); \
	if [ "$$count" != "1" ]; then \
		echo "ERROR: expected exactly 1 built-in .fxpack in $$smartdir, got $$count"; \
		exit 1; \
	fi; \
	echo "OK: built-in SmartPacks staged ($$count pack)"; \
	if [ -f "$(THEOS_STAGING_DIR)/DEBIAN/postinst" ]; then \
		python3 -c "import sys,gzip,json,pathlib; p=json.loads(gzip.decompress(pathlib.Path('FLEXingManager/Resources/SmartPacks/flexing-smart-pack-cn.fxpack').read_bytes()))['version']; f=pathlib.Path(sys.argv[1]); s=f.read_text(); s=s.replace('__BUILTIN_PACK_VERSION__', p); f.write_text(s)" "$(THEOS_STAGING_DIR)/DEBIAN/postinst"; \
		chmod 0755 "$(THEOS_STAGING_DIR)/DEBIAN/postinst"; \
		echo "OK: DEBIAN/postinst chmod 0755 (builtin pack version injected)"; \
	fi

# 防回归：独立 App 二进制绝不能硬链 libroothide（install_name 指向沙盒内不存在的
# @loader_path/.jbroot/...，会致 dyld 启动阶段 abort）。检出则构建失败。
before-package::
	@if otool -L "$(THEOS_STAGING_DIR)/Applications/FLEXingManager.app/FLEXingManager" 2>/dev/null | grep -q 'libroothide'; then \
		echo "ERROR: FLEXingManager binary hard-links libroothide (would crash at launch on roothide)"; \
		exit 1; \
	fi

# 防回归（3.10.45）：FLEXing.dylib 不得再硬链 libsubstrate / libellekit / libhooker。
# 越狱库在部分进程里可能不可见 / 不可加载；dylib 只要带一条解析不了的 LC_LOAD_DYLIB，
# dyld 就会放弃整个 dylib（连 ctor.reached 都不写，注入诊断零记录）。检出则构建失败。
before-package::
	@dylib="$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/FLEXing.dylib"; \
	if [ -f "$$dylib" ] && otool -L "$$dylib" 2>/dev/null | grep -Eq 'libsubstrate|libellekit|libhooker'; then \
		echo "ERROR: FLEXing.dylib hard-links a jailbreak library (would fail to load where the jailbreak library is unavailable)"; \
		otool -L "$$dylib" | grep -E 'libsubstrate|libellekit|libhooker'; \
		exit 1; \
	fi

# 防回归（1.7.31，审查 F3-3）：control 的 Architecture 是 Theos 占位符，打包时按
# scheme 改写。这里核对暂存区 control 与本次 scheme 一致，本地 make 出错格式的包时
# 至少能在构建日志里看到。只告警不失败：不同 Theos 分支生成 DEBIAN/control 的时机略有差异。
before-package::
	@ctrl="$(THEOS_STAGING_DIR)/DEBIAN/control"; \
	if [ -f "$$ctrl" ]; then \
		arch=$$(awk -F': *' '/^Architecture:/ {print $$2}' "$$ctrl"); \
		case "$(THEOS_PACKAGE_SCHEME)" in \
			roothide) want=iphoneos-arm64e ;; \
			"") want=iphoneos-arm ;; \
			*) want=iphoneos-arm64 ;; \
		esac; \
		if [ "$$arch" = "$$want" ]; then \
			echo "OK: scheme=$(THEOS_PACKAGE_SCHEME), DEBIAN/control Architecture=$$arch"; \
		else \
			echo "WARNING: DEBIAN/control Architecture='$$arch' but scheme=$(THEOS_PACKAGE_SCHEME) expects '$$want'"; \
		fi; \
	fi

# 版本号单一来源：control 的 Version 必须同步到 App 的 Info.plist，
# 否则「关于 → 版本」会停留在旧值。以后只改 control 一处即可。
# 可选环境变量 FLEXING_VERSION_LABEL（如 -TEST）只加到 CFBundleShortVersionString，
# 让「关于 → 版本」显示测试标识；CFBundleVersion 保持纯数字版本，deb control 不变。
before-package::
	@version=$$(grep '^Version:' "$(CURDIR)/control" | awk '{print $$2}'); \
	short_version="$$version$$FLEXING_VERSION_LABEL"; \
	plist="$(THEOS_STAGING_DIR)/Applications/FLEXingManager.app/Info.plist"; \
	if [ -n "$$version" ] && [ -f "$$plist" ]; then \
		python3 -c "import plistlib,sys; d=plistlib.loads(open(sys.argv[1],'rb').read().lstrip(b'\xef\xbb\xbf')); d['CFBundleShortVersionString']=sys.argv[2]; d['CFBundleVersion']=sys.argv[3]; plistlib.dump(d,open(sys.argv[1],'wb'))" "$$plist" "$$short_version" "$$version" \
			&& chmod 644 "$$plist" \
			&& echo "OK: Info.plist version -> $$short_version (CFBundleVersion $$version, chmod 644)"; \
	fi

# 版本号防漂移：README 顶部版本徽章是 shields.io 静态徽章，不会自动跟随 control，
# 忘了改就会一直显示旧版本（GitHub 首页看着像没发版）。只告警不失败。
before-package::
	@version=$$(grep '^Version:' "$(CURDIR)/control" | awk '{print $$2}'); \
	badge=$$(grep -o 'badge/version-[0-9A-Za-z._-]*' "$(CURDIR)/README.md" 2>/dev/null | head -1 | sed 's#badge/version-##'); \
	if [ -n "$$version" ] && [ -n "$$badge" ] && [ "$$badge" != "$$version" ]; then \
		echo "WARNING: README 版本徽章是 $$badge，但 control 是 $$version；请把 README 顶部的 Version 徽章改为 $$version"; \
	fi

# 兜底：若 roothide 修改版 Theos 没有把 CODESIGN_FLAGS 带进 App 的链接/签名步骤，
# App 会以普通沙盒身份运行，写 jbroot 下 Preferences 必然失败。打包前再签一次，
# 确保 platform-application / no-sandbox 一定写进二进制（CI 会用 ldid -e 校验）。
before-package::
	@binary="$(THEOS_STAGING_DIR)/Applications/FLEXingManager.app/FLEXingManager"; \
	if [ -f "$$binary" ] && [ -f "$(CURDIR)/FLEXingManager.entitlements" ]; then \
		LDID_BIN="$$(command -v ldid 2>/dev/null || true)"; \
		if [ -z "$$LDID_BIN" ] && [ -x "$(THEOS)/toolchain/linux/iphone/bin/ldid" ]; then \
			LDID_BIN="$(THEOS)/toolchain/linux/iphone/bin/ldid"; \
		fi; \
		if [ -n "$$LDID_BIN" ]; then \
			"$$LDID_BIN" -S"$(CURDIR)/FLEXingManager.entitlements" "$$binary" \
				&& echo "OK: FLEXingManager entitlements applied"; \
		else \
			echo "WARNING: ldid not found; skip FLEXingManager entitlement signing"; \
		fi; \
	fi

# For printing variables from the makefile
print-%  : ; @echo $* = $($*)

SUBPROJECTS += libflex
include $(THEOS_MAKE_PATH)/aggregate.mk
