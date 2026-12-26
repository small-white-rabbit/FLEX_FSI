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

# FLEX 子模块的本地改动（元素详情页批量选取条目）无法推到上游 FLEXTool/FLEX，
# 子模块指针固定在上游可拉取的 dac6130，构建时用 patch 补回来。
# --check 保证幂等：已应用过就跳过。
FLEX_LOCAL_PATCH := $(CURDIR)/tools/flex-batch-add.patch
ifneq ($(wildcard $(FLEX_LOCAL_PATCH)),)
$(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_LOCAL_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_LOCAL_PATCH) >/dev/null 2>&1 || true)
endif

# 快照页空窗口崩溃修复：view.window == nil 时不要 NSParameterAssert / push nil。
# 单独一个 patch，保证 CI 拉取干净子模块后也能带上这个修复。
FLEX_SNAPSHOT_FIX_PATCH := $(CURDIR)/tools/flex-snapshot-nil-fix.patch
ifneq ($(wildcard $(FLEX_SNAPSHOT_FIX_PATCH)),)
$(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_SNAPSHOT_FIX_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_SNAPSHOT_FIX_PATCH) >/dev/null 2>&1 || true)
endif

# 层级树页：searchBar 原生 scope bar 会撑高导航栏，iOS 15 下表格前几行被压在
# scope bar 下面。改用 FLEX 自带 carousel（表头）承载 Full Hierarchy / Views at Tap，
# 并修正深层级缩进为负宽度时文字互相压住的问题。
FLEX_HIERARCHY_LAYOUT_PATCH := $(CURDIR)/tools/flex-hierarchy-layout.patch
ifneq ($(wildcard $(FLEX_HIERARCHY_LAYOUT_PATCH)),)
$(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_HIERARCHY_LAYOUT_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_HIERARCHY_LAYOUT_PATCH) >/dev/null 2>&1 || true)
endif

# 3D 层级页：超宽视图截图超过 Metal 纹理上限（16384px）导致 SceneKit 断言闪退，
# 截图倍率按最长边 4096px 收敛；同时把该页工具栏「…」菜单汉化。
FLEX_SNAPSHOT_TEXTURE_PATCH := $(CURDIR)/tools/flex-snapshot-texture-i18n.patch
ifneq ($(wildcard $(FLEX_SNAPSHOT_TEXTURE_PATCH)),)
$(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_SNAPSHOT_TEXTURE_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_SNAPSHOT_TEXTURE_PATCH) >/dev/null 2>&1 || true)
endif

# 全局广告探索入口：在 FLEX 底部工具栏 views 后插入「ads」按钮（第六个 item，
# 重新均分宽度），点击后桥接注入侧的 FLEXingGlobalAdScoutController。
FLEX_GLOBAL_AD_PATCH := $(CURDIR)/tools/flex-global-ad-scout.patch
ifneq ($(wildcard $(FLEX_GLOBAL_AD_PATCH)),)
$(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_GLOBAL_AD_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_GLOBAL_AD_PATCH) >/dev/null 2>&1 || true)
endif

# 网络监控入口：在 FLEX 底部工具栏 ads 后插入「net」按钮（第七个 item，
# 重新均分宽度），点击后桥接注入侧的 FLEXingNetworkMonitorController。
FLEX_NETWORK_MONITOR_PATCH := $(CURDIR)/tools/flex-network-monitor.patch
ifneq ($(wildcard $(FLEX_NETWORK_MONITOR_PATCH)),)
$(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_NETWORK_MONITOR_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_NETWORK_MONITOR_PATCH) >/dev/null 2>&1 || true)
endif

# 多级页面手势：左缘右滑返回（对象浏览器原本的左右滑切类层级会抢走边缘手势）
# + 导航栏下滑直接关闭 FLEX 弹窗（sheet 有中/大两档时系统下滑只会先收窄）。
FLEX_SWIPE_BACK_PATCH := $(CURDIR)/tools/flex-swipe-back.patch
ifneq ($(wildcard $(FLEX_SWIPE_BACK_PATCH)),)
$(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_SWIPE_BACK_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_SWIPE_BACK_PATCH) >/dev/null 2>&1 || true)
endif

# 对象探索器列表里的 Value Preview 默认关闭：副标题预览会用 NSInvocation 真调用
# 被探索对象的 getter，宿主某个 getter 不返回（自旋/阻塞）就会把主线程永久挂住
# （威锋长列表滚动卡死，不闪退）。用户仍可在 Options 里手动打开。
FLEX_PREVIEW_SAFETY_PATCH := $(CURDIR)/tools/flex-preview-safety.patch
ifneq ($(wildcard $(FLEX_PREVIEW_SAFETY_PATCH)),)
$(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_PREVIEW_SAFETY_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_PREVIEW_SAFETY_PATCH) >/dev/null 2>&1 || true)
endif

# 类详情安全加固：宿主 KVO（NSKVONotifying_*）、畸形 C++/Swift 类型编码
# （联合体 / oneway / 非常规参数）在 FLEX 构造 FLEXMethod / 读取 ivar /
# KVC 取 viewController 时可能抛异常导致宿主闪退；这几处统一兜底。
FLEX_CLASS_DETAIL_SAFETY_PATCH := $(CURDIR)/tools/flex-class-detail-safety.patch
ifneq ($(wildcard $(FLEX_CLASS_DETAIL_SAFETY_PATCH)),)
$(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_CLASS_DETAIL_SAFETY_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_CLASS_DETAIL_SAFETY_PATCH) >/dev/null 2>&1 || true)
endif

# 类详情元数据安全兜底（通用，不限宿主）：逐条隔离异常元数据、单元格展示降级、
# 继承链用 C runtime 枚举，避免宿主重写 -class / KVO / 畸形编码导致整页崩溃。
# 该补丁依赖前面的批量添加与详情安全补丁；无法应用且不是已应用时必须中止，不能静默漏修。
FLEX_METADATA_SAFETY_PATCH := $(CURDIR)/tools/flex-metadata-safety.patch
FLEX_METADATA_SAFETY_STATUS := $(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_METADATA_SAFETY_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_METADATA_SAFETY_PATCH) >/dev/null 2>&1 && echo applied || (git -C $(CURDIR)/libflex/FLEX apply --reverse --check $(FLEX_METADATA_SAFETY_PATCH) >/dev/null 2>&1 && echo present))
ifeq ($(strip $(FLEX_METADATA_SAFETY_STATUS)),)
$(error FLEX metadata safety patch failed; check preceding FLEX patches and submodule checkout)
endif

# 类详情协议元数据越界修复：FLEXProtocol 收集协议属性时循环上限用了另一组
# API 的计数（prrcount 遍历 procount 个元素的 oProps），当协议的可选属性
# 多于必选属性（如 iOS 15 的 UIFocusItem）时会越界读取垃圾 objc_property_t
# 并解引用，@try 无法捕获，打开任意 UIView 类详情即闪退。
FLEX_PROTOCOL_SAFETY_PATCH := $(CURDIR)/tools/flex-protocol-safety.patch
FLEX_PROTOCOL_SAFETY_STATUS := $(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_PROTOCOL_SAFETY_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_PROTOCOL_SAFETY_PATCH) >/dev/null 2>&1 && echo applied || (git -C $(CURDIR)/libflex/FLEX apply --reverse --check $(FLEX_PROTOCOL_SAFETY_PATCH) >/dev/null 2>&1 && echo present))
ifeq ($(strip $(FLEX_PROTOCOL_SAFETY_STATUS)),)
$(error FLEX protocol safety patch failed; check preceding FLEX patches and submodule checkout)
endif

# 类详情诊断面包屑 + 宿主同名方法隔离：给 View 层级进入类详情的每一步写 trace，
# 并禁止通过 KVC 调用宿主分类实现的 viewDelegate/_viewControllerForAncestor，
# 同时把类层级遍历改为 runtime C API。用于真机无系统崩溃日志时定位原生闪退点。
FLEX_DETAIL_TRACE_PATCH := $(CURDIR)/tools/flex-detail-trace.patch
FLEX_DETAIL_TRACE_STATUS := $(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_DETAIL_TRACE_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_DETAIL_TRACE_PATCH) >/dev/null 2>&1 && echo applied || (git -C $(CURDIR)/libflex/FLEX apply --reverse --check $(FLEX_DETAIL_TRACE_PATCH) >/dev/null 2>&1 && echo present))
ifeq ($(strip $(FLEX_DETAIL_TRACE_STATUS)),)
$(error FLEX detail trace patch failed; check preceding FLEX patches and submodule checkout)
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
	Shared/FLEXingNavigationController.m \
	Shared/FLEXingPathSearch.m \
	Shared/FLEXingNoticePanel.m \
	Shared/FLEXingShareCenter.m \
	Shared/FLEXingAdMemory.m \
	Shared/FLEXingExternalAdLexicon.m \
	Shared/FLEXingPackManager.m \
	Shared/FLEXingRuleDisplayCell.m \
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
# Link against libsubstrate (provided by ellekit on roothide) for MSHookMessageEx
$(TWEAK_NAME)_LDFLAGS += -lsubstrate -lz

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
	Shared/FLEXingNavigationController.m \
	Shared/FLEXingPathSearch.m \
	Shared/FLEXingAppEnumerator.m \
	Shared/FLEXingNoticePanel.m \
	Shared/FLEXingShareCenter.m \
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
before-package::
	@version=$$(grep '^Version:' "$(CURDIR)/control" | awk '{print $$2}'); \
	plist="$(THEOS_STAGING_DIR)/Applications/FLEXingManager.app/Info.plist"; \
	if [ -n "$$version" ] && [ -f "$$plist" ]; then \
		python3 -c "import plistlib,sys; d=plistlib.loads(open(sys.argv[1],'rb').read().lstrip(b'\xef\xbb\xbf')); d['CFBundleShortVersionString']=sys.argv[2]; d['CFBundleVersion']=sys.argv[2]; plistlib.dump(d,open(sys.argv[1],'wb'))" "$$plist" "$$version" \
			&& echo "OK: Info.plist version -> $$version"; \
	fi

# 版本号防漂移：README 顶部版本徽章是 shields.io 静态徽章，不会自动跟随 control，
# 忘了改就会一直显示旧版本（GitHub 首页看着像没发版）。只告警不失败。
before-package::
	@version=$$(grep '^Version:' "$(CURDIR)/control" | awk '{print $$2}'); \
	badge=$$(grep -o 'badge/version-[0-9A-Za-z._-]*' "$(CURDIR)/README.md" 2>/dev/null | head -1 | sed 's#badge/version-##'); \
	if [ -n "$$version" ] && [ -n "$$badge" ] && [ "$$badge" != "$$version" ]; then \
		echo "WARNING: README 版本徽章是 $$badge，但 control 是 $$version；请把 README 第 6 行改为 $$version"; \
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
