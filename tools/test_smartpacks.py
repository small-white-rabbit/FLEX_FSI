#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
test_smartpacks.py — 智能扩展包（识别推理情报包）离线回归测试（纯 Python 标准库，无需 iOS SDK / Theos）

运行：python3 tools/test_smartpacks.py
覆盖：
  1. 全盘只有唯一 1 个扩展包 flexing-smart-pack-cn.fxpack（Packs/ 与 App 内置 SmartPacks/ 各一份相同字节副本），gzip 魔数与确定性重建；
  2. 每条方法/模板规则通过 Python 版 ObjC validationError 等价校验；deduplicationKey 无冲突；
  3. 无任何 VIP / 会员破解 / 授权日期类规则或备注残留；无系统 SpringBoard 目标；
  4. 越狱规则条件精度（subject=2 参数 1、cmp=4/5、显式 typeEncoding 不触发转发兜底、无弱 "jb" 子串）；
  5. intelligence Schema 白名单校验（selectorPriors / methodPatterns / bundleHints / launchFlow），全部精确线索经运行时签名
     适配后可被推理引擎接受；内置整合包 0 条广告拦截规则、0 网络规则，内置越狱规则严格限定农行 bundle；
  6. 留一交叉验证（Leave-One-App-Out）：对留出 App 排除其 bundleHints 与先验/类画像后，检验跨 App 泛化召回率；
     并用含本 App 线索的完整模型对比智能识别中心类内关键方法召回；
  7. 非广告 / VIP / 支付 / 埋点 / 生命周期 / 关闭广告负样本套件误报率必须为 0；
  8. 源码级隔离断言、推理引擎接线断言、ObjC 括号平衡与 #import 检查、Makefile 源文件存在。
"""

from __future__ import annotations

import base64
import collections
import gzip
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(HERE))

import build_smartpacks as bs  # noqa: E402
import inference_mirror as im  # noqa: E402


failures: list[str] = []
passed = 0


def check(cond: bool, msg: str) -> None:
    global passed
    if cond:
        passed += 1
    else:
        failures.append(msg)
        print(f"[FAIL] {msg}")


def strip_comments_and_strings(src: str) -> str:
    out: list[str] = []
    i = 0
    n = len(src)
    while i < n:
        c = src[i]
        if c == "/" and i + 1 < n and src[i + 1] == "/":
            j = src.find("\n", i + 2)
            i = n if j < 0 else j
            continue
        if c == "/" and i + 1 < n and src[i + 1] == "*":
            j = src.find("*/", i + 2)
            i = n if j < 0 else j + 2
            continue
        if c == '"':
            i += 1
            while i < n and src[i] != '"':
                if src[i] == "\\":
                    i += 2
                else:
                    i += 1
            i += 1
            out.append('""')
            continue
        if c == "'":
            i += 1
            while i < n and src[i] != "'":
                if src[i] == "\\":
                    i += 2
                else:
                    i += 1
            i += 1
            out.append("''")
            continue
        out.append(c)
        i += 1
    return "".join(out)


def assert_no_bad_nested_message(path: Path) -> None:
    """捕获 `[recv addObject:[NSBundle mainBundle] resourcePath]` 这类漏写外层方括号的嵌套消息。

    ObjC 消息参数若本身是消息发送，必须整体用方括号包住；`... : [a b] c]` 会让 clang 报
    `expected ':'`，在 Windows 静态阶段括号计数查不出来，这里补一道模式断言。
    """
    txt = strip_comments_and_strings(path.read_text(encoding="utf-8"))
    bad = re.search(r":\s*\[[^\[\]]*\]\s*[A-Za-z_]\w*\s*\]", txt)
    check(bad is None, f"{path.name}: 疑似嵌套消息缺少外层方括号（...: [a b] c]）")

    # 捕获 `!(v isKindOfClass:UIWindow.class)` 这类在 C 括号表达式里漏写方括号的消息发送；
    # clang 会报 `expected ']'`。Objective-C 消息必须写成 `[v isKindOfClass:...]`。
    bad = re.search(r"\(\s*!?\s*[A-Za-z_]\w*\s+[A-Za-z_]\w*\s*:", txt)
    check(bad is None, f"{path.name}: 疑似 ObjC 消息漏写方括号（应为 [recv sel:...]）")


def assert_no_primitive_generics(path: Path) -> None:
    """捕获 `NSMutableDictionary<NSString *, NSUInteger> *` 这类轻量泛型参数写成本地基本类型。

    ObjC lightweight generics 的类型参数必须是对象指针或 block，写 `NSUInteger` / `BOOL` 等
    会让 clang 报 `type argument ... is neither an Objective-C object nor a block type`；
    应改为 `NSNumber *` / `NSValue *` 装箱类型。
    """
    txt = strip_comments_and_strings(path.read_text(encoding="utf-8"))
    bad = re.search(
        r"\b(?:NSDictionary|NSMutableDictionary|NSArray|NSMutableArray|NSSet|NSMutableSet|"
        r"NSOrderedSet|NSMutableOrderedSet)\s*<[^>]*?\b(?:NSUInteger|NSInteger|BOOL|CGFloat|"
        r"double|float|int|long|short|unsigned|size_t)\b",
        txt,
    )
    check(bad is None, f"{path.name}: ObjC 轻量泛型参数不得为基本类型（应装箱为 NSNumber * 等）")


def assert_no_immutable_sort(path: Path) -> None:
    """捕获 `NSArray *vals = ...; [vals sortUsingComparator:...]`。

    `sortUsingComparator:` / `sortUsingSelector:` 只声明在 NSMutableArray 上，对 NSArray 调用会让
    clang 报 `no visible @interface for 'NSArray' declares the selector ...`；应先 mutableCopy
    / `[NSMutableArray arrayWithArray:]` 或改用 `sortedArrayUsingComparator:`。
    """
    txt = strip_comments_and_strings(path.read_text(encoding="utf-8"))
    immutable_names = set(re.findall(r"\bNSArray\s*\*\s*(\w+)\s*=", txt))
    for name in immutable_names:
        bad = re.search(
            r"\[\s*" + re.escape(name) + r"\s+(?:sortUsingComparator|sortUsingSelector)\s*:",
            txt,
        )
        check(bad is None, f"{path.name}: 不可变 NSArray *{name} 调用了可变排序方法")


def assert_no_undeclared_runtime_functions(path: Path) -> None:
    """捕获 `method_getDeclaringClass` 等 objc/runtime 中并不存在的 API 调用。

    ObjC 的 `Method` 不记录声明类，objc/runtime.h 没有 `method_getDeclaringClass`；clang 会报
    `call to undeclared function`。声明类应由 `class_copyMethodList` 沿继承链查找时输出
    （如 FLEXingLFSFindMethod 的 outOwner / FLEXingLATFindMethod 的 outDeclaring）。
    """
    txt = strip_comments_and_strings(path.read_text(encoding="utf-8"))
    bad = re.search(r"\bmethod_getDeclaringClass\s*\(", txt)
    check(bad is None, f"{path.name}: 调用了 objc/runtime 中不存在的函数 method_getDeclaringClass")


def assert_no_free_of_runtime_owned_strings(path: Path) -> None:
    """捕获对 `class_getImageName` 返回值调用 `free`。

    `class_getImageName` 返回的是运行时/镜像自有的 C 字符串，并非 malloc 分配；free 会直接崩。
    只读判断即可，绝不释放。
    """
    txt = strip_comments_and_strings(path.read_text(encoding="utf-8"))
    for name in set(re.findall(r"\b\w+\s*\*\s*(\w+)\s*=\s*class_getImageName\s*\(", txt)):
        bad = re.search(r"\bfree\s*\(\s*(?:\(\s*void\s*\*\s*\)\s*)?" + re.escape(name) + r"\s*\)", txt)
        check(bad is None, f"{path.name}: 不得 free class_getImageName 返回的镜像字符串 {name}")


def assert_detail_and_icon_safety() -> None:
    """源码接线与缓存状态模型回归；不代替 iOS 真机崩溃测试。"""
    patch = (ROOT / "tools/flex-metadata-safety.patch").read_text(encoding="utf-8")
    protocol_patch = (ROOT / "tools/flex-protocol-safety.patch").read_text(encoding="utf-8")
    make = (ROOT / "Makefile").read_text(encoding="utf-8")
    added = "\n".join(line[1:] for line in patch.splitlines() if line.startswith("+") and not line.startswith("+++"))
    for file in ("FLEXObjectExplorer.m", "FLEXObjectExplorerViewController.m", "FLEXMirror.m",
                 "FLEXMethod.m", "FLEXProperty.m", "FLEXRuntime+UIKitHelpers.m", "FLEXMetadataSection.m"):
        check(f"+++ b/" in patch and file in patch, f"元数据安全补丁缺失 {file}")
    check("FLEXPatchPassiveInspection" not in patch and "com.baidu.tieba" not in patch,
          "不得再为贴吧启用只读兼容模式")
    check("FLEXPatchReadMetadata" in added and "class_getSuperclass(cls)" in added,
          "必须逐条隔离元数据异常并使用 C runtime 枚举继承链")
    check("class_getInstanceMethod" in added and "object_getClass(self.object)" in added,
          "元数据判断与类名展示不得向宿主对象发消息")
    check("apply_flex_patches.sh" in make and "$(error FLEX patches failed to apply" in make,
          "关键补丁必须统一应用且失败即中止构建")
    make_code = "\n".join(l for l in make.splitlines() if not l.lstrip().startswith("#"))
    check("git apply" not in make_code and "--reverse" not in make_code,
          "Makefile 不得再各自为政执行 git apply / --reverse 幂等猜测")
    check("protocol_copyPropertyList2(protocol, &count, YES, YES)" in protocol_patch
          and "protocol_copyPropertyList2(protocol, &count, NO, NO)" in protocol_patch
          and "md.types == NULL" in protocol_patch,
          "协议属性越界修复不得回退")
    trace_patch = (ROOT / "tools/flex-detail-trace.patch").read_text(encoding="utf-8")
    trace_added = "\n".join(line[1:] for line in trace_patch.splitlines()
                            if line.startswith("+") and not line.startswith("+++"))
    for token in ("FLEXPatchDetailTrace", "detail.hierarchy.drill_begin", "detail.factory.enter",
                  "detail.view.delegate_skipped_host", "FLEXViewShortcutMethodIsSystem",
                  "class_getSuperclass(cls)", "detail.metadata.class_begin",
                  "detail.vc.viewDidLoad_begin", "detail.property.getter_begin", "detail.description_begin"):
        check(token in trace_added, f"类详情诊断面包屑缺失 {token}")

    # 统一补丁脚本：顺序、目录锁、无 --reverse 判重，且每个标记行确属对应补丁新增行与目标文件。
    script_path = ROOT / "tools/apply_flex_patches.sh"
    script_raw = script_path.read_bytes()
    check(b"\r\n" not in script_raw, "apply_flex_patches.sh 必须保持 LF 行尾")
    script = script_raw.decode("utf-8")
    script_code = "\n".join(l for l in script.splitlines() if not l.lstrip().startswith("#"))
    check('mkdir "$LOCK_DIR"' in script_code and "--reverse" not in script_code,
          "补丁脚本必须用目录锁串行且不得依赖 --reverse 判重")
    entries = re.findall(
        r'apply_one "([^"]+)"\s+\\\s*\n\s*"([^"]+)"\s+\\\s*\n\s*(?:\'([^\']*)\'|"([^"]*)")',
        script)
    expected_order = [
        "flex-batch-add.patch", "flex-snapshot-nil-fix.patch", "flex-hierarchy-layout.patch",
        "flex-snapshot-texture-i18n.patch", "flex-global-ad-scout.patch", "flex-network-monitor.patch",
        "flex-swipe-back.patch", "flex-preview-safety.patch", "flex-class-detail-safety.patch",
        "flex-metadata-safety.patch", "flex-protocol-safety.patch", "flex-detail-trace.patch",
        "flex-carousel-safety.patch",
    ]
    check([e[0] for e in entries] == expected_order,
          f"apply_flex_patches.sh 补丁顺序异常：{[e[0] for e in entries]}")
    for patch_name, rel_target, marker_sq, marker_dq in entries:
        marker = marker_sq if marker_sq else marker_dq
        pdata = (ROOT / "tools" / patch_name).read_bytes()
        check(b"\r\n" not in pdata, f"{patch_name} 必须保持 LF 行尾，避免 CI/本地上下文不匹配")
        ptxt = pdata.decode("utf-8")
        check(f"+++ b/{rel_target}" in ptxt, f"{patch_name} 不包含标记目标文件 {rel_target}")
        p_lines = [l[1:].strip() for l in ptxt.splitlines()
                   if l.startswith("+") and not l.startswith("+++")]
        check(marker.strip() in p_lines, f"{patch_name} 标记行不在新增行中：{marker}")
    config = (ROOT / "Shared/FLEXingConfig.m").read_text(encoding="utf-8")
    config_h = (ROOT / "Shared/FLEXingConfig.h").read_text(encoding="utf-8")
    tweak = (ROOT / "Tweak.xm").read_text(encoding="utf-8")
    check("void FLEXingInstallCrashStackRecorder(void)" in config_h
          and "void FLEXingInstallCrashStackRecorder(void)" in config
          and "FLEXingInstallCrashStackRecorder();" in tweak,
          "注入进程必须安装崩溃堆栈记录器")
    for token in ("NSSetUncaughtExceptionHandler", "sigaltstack", "crash.signal", "crash.exception", "backtrace"):
        check(token in config, f"崩溃堆栈记录器缺少 {token}")
    check("NSThread.currentThread.callStackSymbols" not in config
          and "NSThread.callStackSymbols" in config,
          "callStackSymbols 是 NSThread 类属性，不能通过 currentThread 实例访问")
    check("bundle=%s | proc=%s | %s | " in config and "gFLEXingCrashBundle" in config,
          "崩溃行必须补齐 bundle/proc 字段，否则会被诊断页解析器过滤掉")
    check("SIGTRAP" in config and "crash.signal.frame" in config,
          "崩溃信号必须覆盖 SIGTRAP，且逐帧输出带 trace 前缀的符号行")
    check("FLEXingRefreshCrashHandlers" in config and "refreshed" in config
          and tweak.count("FLEXingInstallCrashStackRecorder();") >= 2,
          "宿主崩溃 SDK 覆盖处理器后必须能在 FLEX 面板打开/进入类详情前重新抢回")
    check("FLEXingInstallCrashStackRecorder" in trace_added and "detail.hierarchy.drill_begin" in trace_added,
          "进入类详情前必须刷新崩溃处理器")
    for token in ("detail.property.getter_done", "detail.shortcuts.accessory_done",
                  "detail.vc.viewWillAppear_begin", "detail.vc.willDisplayCell",
                  "detail.shortcuts.configure_begin"):
        check(token in trace_added, f"类详情诊断面包屑缺失 {token}")
    check("[super tableView:tableView willDisplayCell:" not in trace_added,
          "UITableViewDelegate 可选方法 willDisplayCell 不得调用不存在的 super 实现")
    carousel_patch = (ROOT / "tools/flex-carousel-safety.patch").read_text(encoding="utf-8")
    carousel_added = "\n".join(line[1:] for line in carousel_patch.splitlines()
                               if line.startswith("+") and not line.startswith("+++"))
    check("layout.estimatedItemSize = CGSizeZero;" in carousel_added
          and "layout.itemSize = CGSizeZero;" in carousel_added
          and "UICollectionViewFlowLayoutAutomaticSize" not in carousel_added,
          "FLEX carousel 必须禁用自撑/预估尺寸，避免宿主 swizzle 下 UICollectionView layout loop")

    loader = (ROOT / "FLEXingManager/FLEXingAppIconLoader.m").read_text(encoding="utf-8")
    home = (ROOT / "FLEXingManager/FLEXingHomeViewController.m").read_text(encoding="utf-8")
    app = (ROOT / "FLEXingManager/FLEXingAppDelegate.m").read_text(encoding="utf-8")
    apps = (ROOT / "FLEXingManager/FLEXingAppsViewController.m").read_text(encoding="utf-8")
    for token in ("NSCache", "NSCachesDirectory", "FlexPatchAppIcons-v1", "manifest.plist", "NSDataWritingAtomic",
                  "maxConcurrentOperationCount = 2", "FLEXingIconDiskQueue", "FLEXingIconRetainedBundles",
                  "FLEXingPreferencesChangedNotification", "FLEXingManagerRulesDidSyncNotification"):
        check(token in loader, f"共享图标缓存缺少 {token}")
    check("[existing[@\"callbacks\"] addObject:" in loader and "[request[@\"token\"] unsignedIntegerValue] != token" in loader,
          "图标必须合并同 App 请求并拒绝过期结果")
    check("for (NSString *bundleID in [manifest.allKeys copy])" in loader and "FLEXingIconDiskPath(bundleID)" in loader,
          "只能清理本应用图标清单登记的 PNG")
    check("cachedIconForBundleIdentifier:" in home and "requestIconForBundleIdentifier:" in home,
          "首页必须走共享缓存，而非每次单独调用慢图标接口")
    check("preloadDiskCachedIconsForBundleIdentifiers:uncachedBundles side:36.0" in home
          and "if (!self.iconCache[bundleID]) [uncachedBundles addObject:bundleID];" in home
          and "self.iconCache[bundleIdentifier]\n        ?: [FLEXingAppIconLoader cachedIconForBundleIdentifier:" in home,
          "首页刷新必须优先保留已显示的真实图标，只预热未保留的 App")
    patch_list = (ROOT / "FLEXingManager/FLEXingPatchListViewController.m").read_text(encoding="utf-8")
    check("preloadDiskCachedIconsForBundleIdentifiers:uncachedBundles side:54.0" in patch_list
          and "self.wheelIconCache[bundleID]" in patch_list
          and "strongSelf.wheelIconCache[bundleID] = icon;" in patch_list
          and "refreshVisibleCellsForBundleIdentifier:bundleID" in patch_list,
          "测试台重建必须复用真实图标；新图仅刷新对应 App 的可见项")
    icon_sync = loader.split("+ (void)synchronizeSelectedApplicationIcons {", 1)[-1].split("\n}\n", 1)[0]
    icon_finish = loader.split("+ (void)_finishIconRequest:", 1)[-1].split("\n}\n", 1)[0]
    check("[FLEXingIconRequests removeObjectForKey:bundleID]" not in icon_sync
          and "if ([FLEXingIconRetainedBundles containsObject:bundleID])" in icon_finish
          and "callback(image)" in icon_finish,
          "同步可清理未保留的共享缓存，但不能取消页面请求或让结果复活已清理的缓存")
    check("image:diskImage fromDisk:YES" in loader
          and "image:image fromDisk:NO" in loader
          and "if (!fromDisk) [self _persistSelectedIcon:image" in icon_finish,
          "异步磁盘命中只回填图标，不重复编码落盘")
    rule_cell_config = patch_list.rsplit("- (void)_configureRuleCell:", 1)[-1].split("\n}\n", 1)[0]
    check("cell.accessoryView = toggle;" in rule_cell_config
          and "cell.accessoryView = nil" not in rule_cell_config
          and "(BOOL)editing" not in rule_cell_config,
          "测试台方法规则刷新必须保留普通态开关，不能因左滑的临时编辑态移除整屏开关")
    check("FLEXingIconRenders objectForKey:key" in loader and "FLEXingIconSources objectForKey:bundleID" in loader,
          "磁盘图标预热必须复用共享渲染缓存")
    check("startManagingSelectedApplicationIcons" in app and "if (saved) [FLEXingAppIconLoader synchronizeSelectedApplicationIcons]" in apps,
          "启动与选择配置成功保存后必须自动预热")
    settings = (ROOT / "FLEXingManager/FLEXingSettingsViewController.m").read_text(encoding="utf-8")
    check("titleForFooterInSection" not in settings and "是用 dpkg 安装的越狱 App" not in settings,
          "网络权限下方不得再展示大段 dpkg/WLAN 说明文字")
    check("FLEXingManagerLaunchTasksCompleted" in app and "0.25 * NSEC_PER_SEC" in app
          and app.count("registerAppForCellularUsagePolicy") == 1,
          "启动重任务与蜂窝权限登记必须推迟到首帧之后，且不得在首帧前重复调用")
    check("refreshInFlight" in home and "applyCachedHomeSummaryIfAvailable" in home
          and "saveHomeSummaryCacheWithOrderedBundles" in home,
          "首页必须用摘要缓存铺首帧，并把规则解析放后台且合并并发刷新")
    check("DISPATCH_QUEUE_PRIORITY_USER_INITIATED" not in home
          and "dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0)" in home,
          "USER_INITIATED 是 QoS 类而非 DISPATCH_QUEUE_PRIORITY 常量")
    config = (ROOT / "Shared/FLEXingConfig.m").read_text(encoding="utf-8")
    check("cachedPrefixes" in config and "FLEXingRootPrefixCandidates" in config,
          "jbroot 候选路径必须按进程缓存，避免反复扫容器目录")
    rule_store = (ROOT / "Patches/FLEXingRuleStore.m").read_text(encoding="utf-8")
    check("_newestRulesPathFromCandidates" in rule_store and "lastLoadedRuleFileIno" in rule_store
          and "st_mtimespec" in rule_store,
          "规则文件未变化时必须跳过重复 JSON 解析")
    trace_candidates = config.split("FLEXingLaunchTraceCandidatePaths(void)")[-1].split("FLEXingLaunchTraceContents(void)")[0]
    check("FLEXingAppContainerPreferencePaths" not in trace_candidates
          and "defaultWorkspace" not in trace_candidates
          and "contentsOfDirectoryAtPath:root" in trace_candidates,
          "启动 trace 候选发现不得调用 LSApplicationWorkspace 枚举全部应用")
    check('@"/var/mobile"' not in trace_candidates
          and "Data/SystemApplication" not in trace_candidates
          and "Data/InternalApplication" not in trace_candidates
          and 'stringByAppendingPathComponent:@"tmp"' in trace_candidates,
          "trace 候选路径只扫 Data/Application 容器（含 tmp 兜底），不得再覆盖系统应用")
    filter_plist = (ROOT / "FLEXing.plist").read_text(encoding="utf-8")
    check("com.apple.UIKit" in filter_plist and "com.apple.UIKitCore" in filter_plist
          and "com.apple.AppStore" not in filter_plist
          and "com.apple.mobilesafari" not in filter_plist
          and "com.apple.springboard" not in filter_plist,
          "FLEXing.plist 只保留 UIKit / UIKitCore 框架过滤器，不得再列系统应用")
    option_a_script = (ROOT / "tools/flex4-autoflex-option-a.py").read_text(encoding="utf-8")
    option_a_plist = option_a_script.split("plist_text = \'\'\'", 1)[1].split("\'\'\'", 1)[0]
    check("com.apple.AppStore" not in option_a_plist
          and "com.apple.springboard" not in option_a_plist
          and "com.apple.UIKitCore" in option_a_plist,
          "构建脚本的 plist 模板不得再写回系统应用过滤器")
    enumerator = (ROOT / "Shared/FLEXingAppEnumerator.m").read_text(encoding="utf-8")
    check('addRoot(@"/System/Applications"' not in enumerator
          and "/System/Cryptexes" not in enumerator
          and 'addRoot(@"/Applications"' not in enumerator
          and "/System/Library/CoreServices" not in enumerator
          and 'hasPrefix:@"com.apple."' in enumerator,
          "应用枚举不得扫描系统应用目录，并跳过 com.apple.* 条目")
    identity = (ROOT / "Shared/FLEXingProcessIdentity.h").read_text(encoding="utf-8")
    check("FLEXingProcessBundleIdentifierIsKnownSystemApp" not in identity
          and "FLEXingProcessBundleIdentifierIsKnownSystemApp" not in tweak
          and "/System/Applications/" not in identity
          and "/System/Cryptexes/" not in identity,
          "进程身份判定不得再放行系统应用")
    check('if ([bundleIdentifier hasPrefix:@"com.apple."])' in tweak
          and 'if ([currentBundleIdentifier hasPrefix:@"com.apple."])' in tweak,
          "注入侧必须对 com.apple.* 进程零副作用直接拒绝")
    ctor_block = tweak.split("%ctor {")[-1]
    check(ctor_block.find('FLEXingTraceLaunch(@"ctor.reached"') <
          ctor_block.find("if (FLEX4BetaIsShareServiceProcess())"),
          "%ctor 必须先写 ctor.reached 再走分享服务早退，避免注入后零记录")
    check("if (bundleIdentifier.length == 0) {\n        return NO;\n    }" in identity,
          "空 bundle id 不得在扩展判定里直接当分享服务静默退出")
    patch_list = (ROOT / "FLEXingManager/FLEXingPatchListViewController.m").read_text(encoding="utf-8")
    check("BOOL showGroup = hasSelectedApp && (ordered.count > 0 || tokens.count == 0);" in patch_list
          and "_sectionDetailForRules" in patch_list,
          "测试台选中无规则 App 也必须建立分组以显示三段式 FLEX 开关")
    check("widthAnchor constraintEqualToConstant:flexPrefixWidth" in patch_list
          and "UILayoutPriorityRequired" in patch_list and "_flexPrefixLabel" in patch_list,
          "分组头 Flex 前缀必须有固定宽度与必需抗压缩优先级，不能被详情文案挤掉")
    apps_vc = (ROOT / "FLEXingManager/FLEXingAppsViewController.m").read_text(encoding="utf-8")
    check("FLEXingShowSystemAppsKey" not in apps_vc and "showSystemApps" not in apps_vc
          and "syncSystemAppInjectionFilter" not in apps_vc,
          "应用加载页不得再有「显示系统应用」开关与系统应用过滤器同步")
    enumerator_impl = (ROOT / "Shared/FLEXingAppEnumerator.m").read_text(encoding="utf-8")
    enumerator_header = (ROOT / "Shared/FLEXingAppEnumerator.h").read_text(encoding="utf-8")
    check("syncSystemAppInjectionFilter" not in enumerator_impl
          and "syncSystemAppInjectionFilter" not in enumerator_header
          and "injectionFilter" not in enumerator_header
          and "isSystemApplication" not in enumerator_impl
          and "systemApplication" not in enumerator_impl,
          "应用枚举不得再写注入过滤器或保留系统应用标记")
    check("syncSystemAppInjectionFilter" not in app
          and "systemAppsSwitch" not in settings
          and "FLEXingPrefsShowSystemApps" not in settings
          and "case 1: return 2;" in settings
          and "不支持系统应用" in settings,
          "启动与设置页不得再同步系统应用过滤器；设置页需去掉开关并拒绝添加 com.apple.*")
    snippets = config.split("FLEXingLaunchTraceFileSnippets(void)")[-1].split("FLEXingClearLaunchTrace(void)")[0]
    check("st_mtime" in snippets and "seenInodes" in snippets and "S_ISREG" in snippets,
          "trace 读取必须跳过过期文件并按 inode 去重")
    diag = (ROOT / "FLEXingManager/FLEXingInjectionDiagnosticsViewController.m").read_text(encoding="utf-8")
    check("gFLEXingDiagCachedSessions" in diag and "FLEXingDiagAppNameMap" in diag
          and "sscanf" in diag and "mktime" in diag and "FLEXingDiagTraceDateFormatter" not in diag,
          "注入诊断页必须缓存会话、复用 App 名映射并用 C 解析 trace 时间")
    check("已启用但没有注入记录的 App" in diag and "FLEXingEnabledBundleIdentifiers" in diag
          and "traceBundles" in diag,
          "排查页必须列出已启用但无任何注入记录的 App 并提示检查 tweak 注入开关")
    check("injectionFilterContainsBundleIdentifier" not in diag
          and "injectionFilterPath" not in diag
          and "系统应用还需确认" not in diag,
          "排查页不得再显示系统应用注入过滤器提示")
    # ── 3.10.45：零越狱库依赖；3.10.46：全面移除系统应用支持 ──
    makefile_text = (ROOT / "Makefile").read_text(encoding="utf-8")
    makefile_code_lines = "\n".join(ln for ln in makefile_text.splitlines() if not ln.lstrip().startswith("#"))
    check("-lsubstrate" not in makefile_code_lines,
          "Makefile 不得再链接 libsubstrate（越狱库在部分进程里不可加载会让整个 dylib 加载失败）")
    tweak_files_block = makefile_text.split("$(TWEAK_NAME)_FILES =", 1)[1].split("$(TWEAK_NAME)_FRAMEWORKS", 1)[0]
    manager_files_block = makefile_text.split("FLEXingManager_FILES =", 1)[1].split("FLEXingManager_FRAMEWORKS", 1)[0]
    check("-Wl,-dead_strip_dylibs" in makefile_text
          and "Patches/FLEXingNativeHook.m" in tweak_files_block
          and "Patches/FLEXingNativeHook.m" not in manager_files_block,
          "Tweak 必须用 -dead_strip_dylibs 剥掉 substrate 依赖并编入 FLEXingNativeHook.m")
    check("libsubstrate|libellekit|libhooker" in makefile_text
          and "hard-links a jailbreak library" in makefile_text,
          "打包前必须用 otool 防回归：FLEXing.dylib 不得硬链越狱库")
    native_hook = (ROOT / "Patches/FLEXingNativeHook.m").read_text(encoding="utf-8")
    check("void MSHookMessageEx(Class cls, SEL sel, IMP hook, IMP *old)" in native_hook
          and "visibility(\"hidden\")" in native_hook
          and "method_setImplementation" in native_hook
          and "class_addMethod" in native_hook
          and "class_copyMethodList" in native_hook,
          "FLEXingNativeHook 必须用 libobjc 原生 API 实现 MSHookMessageEx（继承方法 class_addMethod、本类方法 method_setImplementation）")
    ad_rewriter = (ROOT / "Patches/FLEXingAdConfigRewriter.m").read_text(encoding="utf-8")
    check("MSHookMessageEx(" not in ad_rewriter
          and "method_setImplementation(method, hookIMP)" in ad_rewriter,
          "AdConfigRewriter 必须直接用 method_setImplementation，不再调用 MSHookMessageEx")
    unit_engine = (ROOT / "Patches/FLEXingUnitEngine.m").read_text(encoding="utf-8")
    check("MSHookMessageEx(Class" not in unit_engine,
          "FLEXingUnitEngine 不得再声明/依赖 libsubstrate 的 MSHookMessageEx")
    config_h = (ROOT / "Shared/FLEXingConfig.h").read_text(encoding="utf-8")
    check("FLEXingPreferencesCandidatePaths" not in config_h
          and "FLEXingContainerBundleIdentifier" not in config_h,
          "FLEXingConfig.h 不得再声明系统应用偏好多候选与容器属主反推接口")
    check("FLEXingPreferencesCandidatePaths" not in config
          and "FLEXingContainerBundleIdentifier" not in config
          and "MCMMetadataIdentifier" not in config
          and "Data/SystemApplication" not in config
          and "Data/InternalApplication" not in config
          and '@"SystemApplication"' not in config
          and '@"InternalApplication"' not in config
          and "【系统/内部应用容器】" not in config,
          "不得再扫描 Data/SystemApplication / Data/InternalApplication 或做系统应用偏好回退")
    check("FLEXingSanitizedPreferences" in config
          and "result[FLEXingApplicationsKey] = [filtered copy]" in config
          and 'hasPrefix:@"com.apple."' in config,
          "旧偏好里残留的 com.apple.* 系统应用条目必须在读取时剔除")

    # 生命周期模型：页面持有的图标与共享缓存分别管理。
    retained = set()
    memory, disk, requests = {}, {}, {}
    seed = 0
    def sync(rule_ids, enabled_ids):
        nonlocal retained
        active = set(rule_ids) | set(enabled_ids)
        for bid in retained - active:
            memory.pop(bid, None)
        for bid in set(disk) - active:
            disk.pop(bid, None)
        retained = active
    def begin(bid):
        nonlocal seed
        if bid in requests:
            return requests[bid]
        seed += 1
        requests[bid] = seed
        return seed
    def finish(bid, token, from_disk=False):
        if requests.get(bid) != token:
            return None
        requests.pop(bid)
        if bid in retained:
            memory[bid] = "image"
            if not from_disk:
                disk[bid] = "png"
        return "image"
    sync({"tieba"}, {"ithome"})
    token = begin("tieba")
    check(token == begin("tieba"), "同 App 预热与首页请求必须合并")
    finish("tieba", token)
    sync({"tieba"}, set())
    check("tieba" in disk, "取消加载但仍有规则必须保留图标")
    disk["tieba"] = "existing png"
    finish("tieba", begin("tieba"), from_disk=True)
    check(disk["tieba"] == "existing png", "磁盘命中不得覆盖已有 PNG")
    old = begin("tieba")
    sync(set(), set())
    check(begin("tieba") == old and finish("tieba", old) == "image",
          "测试台仍保留入口时可收到清理前发起的图标请求")
    check("tieba" not in disk and "tieba" not in memory, "页面请求完成不得复活已取消的共享缓存")
    sync(set(), {"tieba"})
    new = begin("tieba")
    finish("tieba", old)
    check("tieba" not in memory and new != old, "取消后重新选择，旧 token 不能覆盖新请求")
    finish("tieba", new)
    check("tieba" in disk, "重新选择后新结果必须落盘")
    sync(set(), set())
    check(not memory and not disk, "最后规则删除且未加载时必须清理缓存")


def assert_balanced(path: Path) -> None:
    txt = strip_comments_and_strings(path.read_text(encoding="utf-8"))
    pairs = {"}": "{", ")": "(", "]": "["}
    stack: list[str] = []
    for idx, ch in enumerate(txt):
        if ch in "{([":
            stack.append(ch)
        elif ch in pairs:
            if not stack or stack[-1] != pairs[ch]:
                line = txt[:idx].count("\n") + 1
                check(False, f"{path.name}: 括号不配对（{ch}，约第 {line} 行）")
                return
            stack.pop()
    check(not stack, f"{path.name}: 未闭合括号 {stack[-5:]}")


# ── intelligence.launchFlow 纯 Python 镜像（与 PackManager 归一化 / LaunchFlowSkipper 匹配对齐）──

LFS_ROLES = {"adGate", "stageEntry", "homeTransition", "completion"}
LFS_ALLOWED_RET = {"v", "B", "c", "i", "s", "l", "q", "@", "C", "I", "S", "L", "Q"}
LFS_NAME_CLS_RE = re.compile(r"^[A-Za-z0-9_.]{2,200}$")
LFS_NAME_SEL_RE = re.compile(r"^[A-Za-z0-9_.:]{2,160}$")
LFS_BUNDLE_KEY_RE = re.compile(r"^[A-Za-z0-9.\-_]{1,200}$")


def _lf_trim(v) -> str:
    return v.strip() if isinstance(v, str) else ""


def _lf_int(v, default: int) -> int:
    if isinstance(v, bool):
        return int(v)
    if isinstance(v, (int, float)):
        return int(v)
    if isinstance(v, str):
        try:
            return int(float(v.strip()))
        except ValueError:
            return default
    return default


def _lf_string_array(raw, max_count: int, min_len: int, max_len: int, lowercase: bool) -> list[str]:
    if not isinstance(raw, list):
        return []
    out: list[str] = []
    seen: set[str] = set()
    for item in raw:
        s = _lf_trim(item)
        if not s:
            continue
        if lowercase:
            s = s.lower()
        if len(s) < min_len or len(s) > max_len or s in seen:
            continue
        seen.add(s)
        out.append(s)
        if len(out) >= max_count:
            break
    return out


def normalize_lf_rows(raw) -> list[list]:
    if not isinstance(raw, list):
        return []
    rows: list[list] = []
    seen: set[tuple] = set()
    for item in raw:
        if len(rows) >= 80:
            break
        if not isinstance(item, list) or len(item) < 3:
            continue
        cls, sel = _lf_trim(item[0]), _lf_trim(item[1])
        if not LFS_NAME_CLS_RE.match(cls) or not LFS_NAME_SEL_RE.match(sel):
            continue
        is_cm = _lf_int(item[2], 0) != 0
        weight = _lf_int(item[3], 85) if len(item) > 3 else 85
        if weight < 30 or weight > 100:
            weight = 85
        key = (is_cm, cls, sel)
        if key in seen:
            continue
        seen.add(key)
        rows.append([cls, sel, int(is_cm), weight])
    return rows


def normalize_launch_flow(raw) -> dict:
    if not isinstance(raw, dict):
        return {}
    out: dict = {"version": 1}
    window_sec = _lf_int(raw.get("windowSeconds"), 12)
    if window_sec < 4 or window_sec > 30:
        window_sec = 12
    max_skips = _lf_int(raw.get("maxStageSkips"), 8)
    if max_skips < 1 or max_skips > 20:
        max_skips = 8
    out["windowSeconds"] = window_sec
    out["maxStageSkips"] = max_skips

    patterns: list[dict] = []
    seen_ids: set[str] = set()
    raw_pats = raw.get("patterns")
    if isinstance(raw_pats, list):
        for item in raw_pats:
            if len(patterns) >= 120:
                break
            if not isinstance(item, dict):
                continue
            pid, label, role = _lf_trim(item.get("id")), _lf_trim(item.get("label")), _lf_trim(item.get("role"))
            if not (1 <= len(pid) <= 60) or not (1 <= len(label) <= 80):
                continue
            if role not in LFS_ROLES or pid in seen_ids:
                continue
            tokens_any = _lf_string_array(item.get("tokensAny"), 30, 1, 30, True)
            tokens_all = _lf_string_array(item.get("tokensAll"), 10, 1, 30, True)
            tokens_not = _lf_string_array(item.get("tokensNot"), 20, 1, 30, True)
            sub_any = _lf_string_array(item.get("substringsAny"), 30, 2, 40, True)
            if not (tokens_any or tokens_all or sub_any):
                continue
            ret_chars: list[str] = []
            for rc in _lf_string_array(item.get("returnChars"), 12, 1, 2, False):
                if rc in LFS_ALLOWED_RET and rc not in ret_chars:
                    ret_chars.append(rc)
            score = _lf_int(item.get("score"), 70)
            if score < 10 or score > 100:
                score = 70
            max_params = _lf_int(item.get("maxParams"), 2)
            if max_params < 0 or max_params > 6:
                max_params = 2
            seen_ids.add(pid)
            patterns.append({
                "id": pid, "label": label, "role": role, "score": score,
                "tokensAny": tokens_any, "tokensAll": tokens_all, "tokensNot": tokens_not,
                "substringsAny": sub_any, "returnChars": ret_chars, "maxParams": max_params,
            })
    if patterns:
        out["patterns"] = patterns

    profiles: dict = {}
    raw_profiles = raw.get("bundleProfiles")
    if isinstance(raw_profiles, dict):
        for key in raw_profiles:
            bundle = _lf_trim(key)
            if not LFS_BUNDLE_KEY_RE.match(bundle) or bundle == "*":
                continue
            prof = raw_profiles[key]
            if not isinstance(prof, dict):
                continue
            np: dict = {}
            for src_key in ("stages", "gates", "homes", "completions"):
                rows = normalize_lf_rows(prof.get(src_key))
                if rows:
                    np[src_key] = rows
            clean_classes = [
                cn for cn in _lf_string_array(prof.get("classes"), 120, 2, 200, False)
                if LFS_NAME_CLS_RE.match(cn)
            ]
            if clean_classes:
                np["classes"] = clean_classes
            if np:
                profiles[bundle] = np
            if len(profiles) >= 300:
                break
    if profiles:
        out["bundleProfiles"] = profiles
    return out if (patterns or profiles) else {}


def merge_launch_flow(lf_blocks: list[dict], bundle: str) -> dict:
    """对齐 _knowledgeForBundle: 的 launchFlow 合并与 result[@\"launchFlow\"] 输出。"""
    blocks = [b for b in lf_blocks if b]
    if not blocks:
        return {}
    pat_by_id: dict[str, dict] = {}
    method_maps: dict[str, dict] = {k: {} for k in ("stages", "gates", "homes", "completions")}
    classes: list[str] = []
    window_seconds = 12
    max_skips = 8
    has_profile = False
    has_lf = False
    for lf in blocks:
        has_lf = True
        ws, ms = _lf_int(lf.get("windowSeconds"), 12), _lf_int(lf.get("maxStageSkips"), 8)
        if 4 <= ws <= 30 and ws > window_seconds:
            window_seconds = ws
        if 1 <= ms <= 20 and ms > max_skips:
            max_skips = ms
        for pat in lf.get("patterns") or []:
            pid = pat.get("id")
            old = pat_by_id.get(pid)
            if pid and (old is None or _lf_int(pat.get("score"), 0) > _lf_int(old.get("score"), 0)):
                pat_by_id[pid] = pat
        raw_profs = lf.get("bundleProfiles") or {}
        prof_keys: list[str] = []
        for pk in (bundle, bundle.lower()):
            if pk in raw_profs and pk not in prof_keys:
                prof_keys.append(pk)
        for pk in raw_profs:
            if isinstance(pk, str) and pk.lower() == bundle.lower() and pk not in prof_keys:
                prof_keys.append(pk)
        for pk in prof_keys:
            prof = raw_profs.get(pk)
            if not isinstance(prof, dict):
                continue
            for cn in prof.get("classes") or []:
                if isinstance(cn, str) and len(cn) >= 2 and cn not in classes:
                    classes.append(cn)
            for src_key in ("stages", "gates", "homes", "completions"):
                for row in prof.get(src_key) or []:
                    cls, sel, is_cm, weight = row[0], row[1], bool(row[2]), row[3]
                    mk = (int(is_cm), cls, sel)
                    old = method_maps[src_key].get(mk)
                    if old is None or weight > old["weight"]:
                        method_maps[src_key][mk] = {
                            "className": cls, "selector": sel, "isClassMethod": is_cm,
                            "weight": weight, "source": "bundleProfile",
                        }
                    if src_key in ("stages", "gates"):
                        has_profile = True
    if not has_lf:
        return {}
    pats_sorted = sorted(pat_by_id.values(), key=lambda p: (-_lf_int(p.get("score"), 0), p["id"]))
    methods_out = {
        k: sorted(v.values(), key=lambda d: (-d["weight"], d["className"], d["selector"]))
        for k, v in method_maps.items()
    }
    return {
        "hasLaunchFlow": True,
        "hasBundleProfile": has_profile,
        "windowSeconds": window_seconds,
        "maxStageSkips": max_skips,
        "patterns": pats_sorted,
        "stages": methods_out["stages"],
        "gates": methods_out["gates"],
        "homes": methods_out["homes"],
        "completions": methods_out["completions"],
        "classes": classes,
    }


def lf_pattern_match_one(pat: dict, sel_name: str, ret: str, user_argc: int) -> bool:
    ret_chars = pat.get("returnChars") or []
    if ret_chars and ret not in ret_chars:
        return False
    if user_argc > _lf_int(pat.get("maxParams"), 2):
        return False
    # 必须对原始大小写 selName 分词（camelCase 边界），selLower 只用于子串匹配。
    tokens = im.infer_tokens(sel_name)
    for t in pat.get("tokensAll") or []:
        if t in tokens:
            continue
        if t == "ad" and "ads" in tokens:
            continue
        if t == "ads" and "ad" in tokens:
            continue
        return False
    for t in pat.get("tokensNot") or []:
        if t in tokens:
            return False
    tokens_any = pat.get("tokensAny") or []
    if tokens_any:
        hit = any(t in tokens or (t == "ad" and "ads" in tokens) or (t == "ads" and "ad" in tokens)
                  for t in tokens_any)
        if not hit:
            return False
    sub_any = pat.get("substringsAny") or []
    if sub_any and not any(s in sel_name.lower() for s in sub_any):
        return False
    return True


def lf_match_score(patterns: list[dict], role: str, sel_name: str, ret: str, user_argc: int) -> int:
    best = 0
    for pat in patterns:
        if pat.get("role") != role:
            continue
        if lf_pattern_match_one(pat, sel_name, ret, user_argc):
            best = max(best, _lf_int(pat.get("score"), 0))
    return best


def lf_should_enable(flow: dict, override_val, safe_mode: bool, ad_skip_enabled: bool) -> bool:
    # 2026-12-25：安全模式已取消，safe_mode 参数保留仅为兼容调用签名，不再关闭任何流程跳过
    _ = safe_mode
    if override_val is False:
        return False
    if not flow.get("hasLaunchFlow"):
        return False
    if flow.get("hasBundleProfile"):
        return True
    return bool(ad_skip_enabled)


# ── LaunchFlowSkipper 原生源头分类与回调过滤 Python 镜像（与 FLEXingLaunchFlowSkipper.m 对齐）──

LFS_SOURCE_VERB_SUBS = ("load", "show", "present", "display", "start", "open", "fetch", "request", "preload")
LFS_STRONG_SOURCE_TOKS = ("splash", "kaiping", "launchad", "openscreenad", "startad", "flashscreen")


def lfs_is_callback_like_selector(sel: str) -> bool:
    low = sel.lower()
    tokens = im.infer_tokens(sel)
    if "did" in tokens or "will" in tokens:
        return True
    for t in ("success", "succeed", "failed", "failure", "error", "callback", "handler"):
        if t in tokens or t in low:
            return True
    return False


def lfs_is_bad_stage_selector(sel: str) -> bool:
    low = sel.lower()
    if low.startswith(("_", "init", "dealloc")) or lfs_is_callback_like_selector(sel):
        return True
    return any(t in low for t in ("close", "dismiss", "skip", "timer", "countdown", "tick", "click", "tap",
                                  "delegate", "callback", "analytics", "track", "layout", "observer"))


def lfs_is_bad_source_load_selector(sel: str) -> bool:
    low = sel.lower()
    return lfs_is_bad_stage_selector(sel) or low.startswith(("get", "is", "has", "can", "should"))


def lfs_is_bad_gate_selector(sel: str) -> bool:
    low = sel.lower()
    if low.startswith(("_", "init", "set")):
        return True
    return any(t in low for t in ("close", "dismiss", "timer", "countdown", "click", "tap", "delegate", "layout"))


def lfs_safe_abi_role(role: str, ret: str, args: list[str]) -> bool:
    if ret in ("f", "d", "{", "(", "[", "?", ""):
        return False
    if role == "adGate":
        if ret not in ("B", "c") or len(args) > 2:
            return False
    elif role == "sourceLoad":
        if ret != "@" or len(args) > 4:
            return False
    elif role == "stageEntry":
        if ret != "v" or len(args) > 6:
            return False
    else:
        return False
    for at in args:
        c = im.arg_char(at)
        if not (c == "@" or c in "#:*^" or c in "cCsSiIlLqQB"):
            return False
    return True


def lfs_strong_source_context(cls_name: str, sl: str, cls_strong: bool) -> bool:
    return bool(cls_strong or any(t in sl for t in LFS_STRONG_SOURCE_TOKS))


def lfs_classify_hint_row(hm: dict, *, ret: str, args: list[str], cls_strong: bool,
                         strong_ctx: bool, patterns: list[dict]) -> dict | None:
    """对齐 FLEXingLFSAddHintCandidatesToPool 单条 hint 决策：hook(装钩角色) / completionHint(只入回调查找表) / None。"""
    sel = hm.get("selector") or ""
    sl = sel.lower()
    action = int(hm.get("action", -1))
    vt = int(hm.get("valueType", -1))
    val = hm.get("value")
    weight = int(hm.get("weight", 85))
    if not (30 <= weight <= 100):
        weight = 85

    if lfs_is_callback_like_selector(sel):
        if cls_strong and lfs_safe_abi_role("stageEntry", ret, args) and len(args) <= 2:
            if any(tok in sl for tok in ("fail", "error", "close", "end", "finish", "cancel", "timeup")):
                return {"kind": "completionHint", "selector": sel}
        return None

    if not strong_ctx:
        return None

    if action == 0 and vt == 2 and isinstance(val, str) and val in ("NO", "0"):
        if not lfs_is_bad_gate_selector(sel) and lfs_safe_abi_role("adGate", ret, args):
            return {"kind": "hook", "role": "adGate", "source": "bundleHint.gateBoolNO", "priority": 265 + weight // 3}
        return None

    if action == 0 and vt in (1, 6) and (val is None or val == "nil"):
        if not lfs_is_bad_source_load_selector(sel) and lfs_safe_abi_role("sourceLoad", ret, args):
            return {"kind": "hook", "role": "sourceLoad", "source": "bundleHint.sourceNil", "priority": 255 + weight // 2}
        return None

    if action == 1:
        cond_stage = (not lfs_is_bad_stage_selector(sel)) and lfs_safe_abi_role("stageEntry", ret, args)
        if cond_stage:
            sc = lf_match_score(patterns, "stageEntry", sel, ret, len(args))
            if sc > 0 or any(v in sl for v in LFS_SOURCE_VERB_SUBS):
                return {"kind": "hook", "role": "stageEntry", "source": "bundleHint.stage",
                        "priority": 200 + min(sc, 60) + weight // 4}
            return None
        if cls_strong and not lfs_is_bad_gate_selector(sel) and lfs_safe_abi_role("adGate", ret, args):
            return {"kind": "hook", "role": "adGate", "source": "bundleHint.gateSkip", "priority": 205 + weight // 4}
    return None


# ── 与 ObjC 运行时模型结构对齐的辅助 ──

PRIOR_GENERAL_SDK_PREFIXES = ["CSJ", "GDT", "KSAd", "MTG"]


def runtime_model(pack: dict, bundle: str, *, exclude_self_hints: bool = False,
                  loo_priors: dict | None = None) -> dict:
    """把包 JSON 的紧凑 intelligence 转成与 PackManager _knowledgeForBundle: 一致的运行时模型。"""
    intel = pack.get("intelligence") or {}
    km = pack.get("knowledge") or {}
    raw_hints = intel.get("bundleHints") or {}
    hint_by_class: dict[str, dict] = {}
    hint_types: dict[str, int] = {}
    launch_hint_classes: set[str] = set()
    if not exclude_self_hints:
        # 与 PackManager _knowledgeForBundle: 对齐：真实大小写精确键优先，再小写兼容键、忽略大小写匹配键与 "*"
        hint_keys: list[str] = []
        for hk in (bundle, bundle.lower(), "*"):
            if hk not in hint_keys:
                hint_keys.append(hk)
        for rk in raw_hints:
            if isinstance(rk, str) and rk.lower() == bundle.lower() and rk not in hint_keys:
                hint_keys.append(rk)
        for hk in hint_keys:
            hb = raw_hints.get(hk)
            if not isinstance(hb, dict):
                continue
            for r in hb.get("m") or []:
                cls, sel, is_cm, act, vt, val, w, src = r[:8]
                d = hint_by_class.setdefault(cls, {})
                mk = (1 if is_cm else 0, sel)
                if mk not in d or w > d[mk]["weight"]:
                    md = {
                        "className": cls, "selector": sel, "isClassMethod": bool(is_cm),
                        "action": act, "valueType": vt, "weight": w, "source": src,
                    }
                    if isinstance(val, str):
                        md["value"] = val
                    d[mk] = md
            for cls, t in (hb.get("c") or {}).items():
                hint_types[cls] = t
                # 对齐 PackManager：仅非 "*" 且忽略大小写命中本 bundle 的 hintClassTypes==1（FLEXingAdTypeLaunch）并入开屏类画像
                if hk != "*" and hk.lower() == bundle.lower() and t == 1 and isinstance(cls, str) and len(cls) >= 2:
                    launch_hint_classes.add(cls)

    raw_priors = loo_priors if loo_priors is not None else intel.get("selectorPriors") or {}
    priors = {}
    for sel, a in raw_priors.items():
        row = {"score": a[0], "action": a[1], "valueType": a[2], "support": a[4]}
        if isinstance(a[3], str):
            row["value"] = a[3]
        if not im.hard_blocked(sel):
            priors[sel] = row

    ad_map = km.get("adClasses") or {}
    launch_map = km.get("launchClasses") or {}
    prefix_map = km.get("adPrefixes") or {}
    known_ad = set() if exclude_self_hints else set(ad_map.get(bundle) or ad_map.get(bundle.lower()) or [])
    launch = (set() if exclude_self_hints else set(launch_map.get(bundle) or launch_map.get(bundle.lower()) or [])) | launch_hint_classes
    sdk_exact = set()
    sdk_pre = list(PRIOR_GENERAL_SDK_PREFIXES)
    if not exclude_self_hints:
        for g in km.get("adSDKs") or []:
            sdk_exact.update(g.get("classes") or [])
            sdk_pre.extend(g.get("prefixes") or [])

    return {
        "priorBySelector": priors,
        "patterns": intel.get("methodPatterns") or [],
        "hintMethodsByClass": {c: list(d.values()) for c, d in hint_by_class.items()},
        "hintClassTypes": hint_types,
        "knownAdClasses": known_ad,
        "launchClasses": launch,
        "adPrefixes": [] if exclude_self_hints else (prefix_map.get(bundle) or prefix_map.get(bundle.lower()) or []),
        "sdkExact": sdk_exact,
        "sdkPrefixes": sdk_pre,
    }


def is_clean_ground_truth(r: dict) -> bool:
    """从实测导出规则中筛出「真正的广告关键控制点」作为评估 ground truth。

    排除实测导出里常见的误 Hook 噪音：delegate 存取、回调通知、布局、纯视图高度与非控制属性。
    """
    sel = r.get("selector") or ""
    if r.get("layer") != 1 or r.get("isClassMethod"):
        return False
    if not bs.is_valid_bundle(r.get("bundleIdentifier")):
        return False
    if not bs.normalize_intel_rule(r, 95, "实测"):
        return False
    low = sel.lower()
    noise = ["delegate", "callback", "didfail", "didload", "willload", "didshow", "willshow",
             "diddisplay", "didreceive", "success", "cxx_destruct"]
    if any(n in low for n in noise):
        return False
    toks = im.infer_tokens(sel)
    has_ad_sem = bool(toks & {"ad", "ads", "advert", "splash", "interstitial", "guanggao", "kaiping"}) or "splash" in low
    p = im.parse_encoding(r.get("typeEncoding"))
    has_param_ad = False
    if p:
        for a in p[1]:
            ps, _ = im._param_ad_signal({"hintClassTypes": {}, "knownAdClasses": set()}, a)
            if ps >= 1:
                has_param_ad = True
    ctrl_sub = ["load", "request", "fetch", "preload", "show", "present", "display", "valid", "should", "can",
                "enable", "switch", "filter", "list", "array", "items", "countdown", "skip", "start", "open",
                "popup", "setup", "initad", "config"]
    is_ctrl = any(c in low for c in ctrl_sub) and not low.startswith(("close", "dismiss"))
    return (has_ad_sem or has_param_ad) and is_ctrl


ADS_PRESELECT_SUBSTRINGS = [
    "splash", "launchad", "startad", "openad", "admanager", "adloader", "adview", "admodel",
    "adcontroller", "adconfig", "bannerad", "interstitial", "nativead", "adhelper", "adcore",
    "adservice", "adengine", "rewardvideo", "guanggao",
]


def manifest_bundled_ids(packs_dir: Path) -> list[str]:
    manifest = json.loads((packs_dir / "build-manifest.json").read_text(encoding="utf-8"))
    return sorted(p["id"] for p in manifest.get("packs", []) if p.get("bundledInApp"))


def main() -> int:
    packs_dir = ROOT / "Packs"
    app_packs_dir = ROOT / "FLEXingManager" / "Resources" / "SmartPacks"
    fx_files = sorted(packs_dir.glob("*.fxpack"))
    check([p.name for p in fx_files] == ["flexing-smart-pack-cn.fxpack"],
          f"Packs/ 下应只有唯一 1 个 .fxpack 文件 flexing-smart-pack-cn.fxpack，实际 {[p.name for p in fx_files]}")
    expected_builtin = ["flexing-smart-pack-cn.fxpack"]
    actual_builtin = sorted(p.name for p in app_packs_dir.glob("*.fxpack"))
    check(actual_builtin == expected_builtin, f"App 内置 SmartPacks 应只有唯一 1 个整合包 {expected_builtin}，实际 {actual_builtin}")

    installer = (ROOT / "Patches/FLEXingRuleInstaller.m").read_text(encoding="utf-8")
    web = (ROOT / "Patches/FLEXingNetworkAdBlocker.m").read_text(encoding="utf-8")
    teardown_web = installer.split("- (void)_teardownAllModulesOnMain {", 1)[1].split("\n}", 1)[0]
    check("setWebAdSelectors:@[]" in teardown_web, "撤销授权必须清空网页选择器")
    check("FLEXingRefreshTrackedWebAdControllers();" in web, "规则更新必须同步已有网页控制器的插件脚本")
    check("if (script != ownedScript)" in web, "移除插件脚本时必须保留宿主脚本")
    check("FLEXingWebAdCleanupScript()" in web and "observer.disconnect()" in web,
          "停用后必须清理当前文档中的插件样式和观察器")
    teardown = installer.split("- (void)_teardownAllModulesOnMain {", 1)[1].split("\n}", 1)[0]
    check("self.lastAppliedViewRulesSignature = nil;" in teardown,
          "停机清空视图规则后必须使签名失效，以便相同快照恢复时重新注册")

    subscription_manager = (ROOT / "FLEXingManager/FLEXingNetworkSubscriptionManager.m").read_text(encoding="utf-8")
    network_store = (ROOT / "Shared/FLEXingNetworkRuleStore.m").read_text(encoding="utf-8")
    method_store = (ROOT / "Patches/FLEXingRuleStore.m").read_text(encoding="utf-8")
    check("commitSubscriptionUpdateWithID:subscriptionID" in subscription_manager
          and "replaceSubscriptionRules:" not in subscription_manager,
          "订阅刷新必须使用统一提交入口，不得先独立写方法规则")
    commit = network_store.partition("- (BOOL)commitSubscriptionUpdateWithID:")[2].split("\n}", 1)[0]
    check(0 <= commit.find("[self.lock lock]") < commit.find("[self reloadFromDisk]")
          < commit.find("if (!target)") < commit.find("return NO;", commit.find("if (!target)"))
          < commit.find("[self _persistLocked:NO"), "下载期间删除的订阅不得被刷新重新写入")
    check(re.search(r"\[self _persistLocked:NO[^;]+;\s*if \(!ok\) \{[^}]+\} else if \(commitMethodRules\)", commit)
          is not None, "网络规则静默写入失败时不得调用方法规则提交")
    check(re.search(r"if \(commitMethodRules\(target, &methodError\)\) \{\s*\[self _postRulesChangeWithMirror:NO\]", commit)
          is not None, "网络规则成功通知不得早于方法规则提交")
    check(re.search(r"ok = NO;\s*self\.subscriptionStorage\[targetIndex\] = snapshot;\s*NSError \*rollbackError = nil;\s*"
                    r"if \(!\[self _persistLocked:NO error:&rollbackError\]\)", commit) is not None
          and "rollbackError.localizedDescription" in commit, "方法规则写失败必须恢复当前订阅并报告恢复失败")
    coordinator = method_store.partition("commitSubscriptionUpdateWithID:")[2].split("\n}", 1)[0]
    check(0 <= coordinator.find("[ioLock lock]") < coordinator.find("[networkStore commitSubscriptionUpdateWithID:")
          < coordinator.find("[ioLock unlock]"), "混合提交必须遵守方法库 IO 锁 → 网络库锁的顺序")

    subscription_ui = (ROOT / "FLEXingManager/FLEXingSubscriptionViewController.m").read_text(encoding="utf-8")
    toggle_ui = subscription_ui.partition("- (void)subscriptionSwitchChanged:")[2].split("\n}", 1)[0]
    check("setSubscriptionRulesEnabled:" in toggle_ui and "sender.enabled = NO" in toggle_ui
          and "sender.on = previousEnabled" in toggle_ui, "订阅开关须等待落盘确认，失败回退控件状态")
    method_store = (ROOT / "Patches/FLEXingRuleStore.m").read_text(encoding="utf-8")
    toggle_coordinator = method_store.partition("- (void)setSubscriptionRulesEnabled:")[2].split("\n}", 1)[0]
    check("dispatch_async(dispatch_get_main_queue()" in toggle_coordinator
          and "completion(ok, ok ? nil : commitError)" in toggle_coordinator,
          "订阅开关完成回调必须切回主线程")
    check(0 <= toggle_coordinator.find("[ioLock lock]") < toggle_coordinator.find("[self reloadFromDisk]")
          < toggle_coordinator.find("setSubscriptionEnabled:") < toggle_coordinator.find("persistCurrentRulesWithError:")
          < toggle_coordinator.find("[ioLock unlock]"), "订阅开关两侧写入必须在固定 IO 锁内完成")
    enabled = network_store.partition("- (BOOL)setSubscriptionEnabled:")[2]
    enabled = enabled[enabled.find("- (BOOL)setSubscriptionEnabled:"):]
    enabled = enabled.split("\n}", 1)[0]
    check("commitMethodRules(target, &methodError)" in enabled and "rollbackError = nil" in enabled
          and "self.subscriptionStorage[targetIndex] = snapshot" in enabled,
          "方法规则持久化失败时必须先回退网络订阅状态")
    rollback_failure = enabled.partition("if (![self _persistLocked:NO error:&rollbackError]) {")[2].partition("}")[0]
    check("self.subscriptionStorage[targetIndex] = target" in rollback_failure,
          "网络状态回滚写盘失败时内存须与已落盘的新状态一致")
    check("恢复旧订阅状态失败" in enabled and "methodError.localizedDescription" in enabled
          and "rollbackError.localizedDescription" in enabled,
          "部分提交无法恢复时必须报告方法失败与网络回滚失败")
    check("_hasPendingEnabledChanges = NO" in toggle_coordinator
          and "_pendingEnabledGeneration += 1" in toggle_coordinator,
          "方法规则写入失败后必须取消待落盘标记，防止之后重放失败开关")
    check("completion(ok, ok ? nil : commitError)" in toggle_coordinator
          and "completion:^(BOOL success, NSError *error)" in toggle_ui
          and "sender.on = previousEnabled" in toggle_ui,
          "调用方必须获得统一提交的真实成功或失败结果")
    check(subscription_ui.count("[[FLEXingRuleStore sharedStore] deleteNetworkSubscriptionWithID:") == 2
          and "deleteSubscriptionRulesWithID:" not in subscription_ui,
          "详情与列表必须检查统一删除结果，而不是忽略方法规则删除失败")
    delete_coordinator = method_store.partition("- (BOOL)deleteNetworkSubscriptionWithID:")[2].split("\n}", 1)[0]
    check(0 <= delete_coordinator.find("[ioLock lock]") < delete_coordinator.find("[self reloadFromDisk]")
          < delete_coordinator.find("[networkStore deleteSubscriptionWithID:")
          < delete_coordinator.find("[self deleteSubscriptionRulesWithID:") < delete_coordinator.find("[ioLock unlock]"),
          "混合删除须遵守方法库 IO 锁 → 网络库锁的顺序")
    delete = network_store.partition("- (BOOL)deleteSubscriptionWithID:")[2].split("\n}", 1)[0]
    check(re.search(r"BOOL ok = \[self _persistLocked:NO[^;]+;\s*if \(!ok\) \{[^}]+\} else if \(deleteMethodRules\(", delete)
          is not None, "网络删除失败时不得删除方法规则")
    check(re.search(r"else if \(deleteMethodRules\(&methodError\)\) \{\s*\[self _postRulesChangeWithMirror:NO\]", delete)
          is not None, "删除成功通知必须晚于两侧落盘")
    check(re.search(r"ok = NO;\s*\[self\.subscriptionStorage insertObject:removedSub atIndex:removedIndex\];\s*"
                    r"NSError \*rollbackError = nil;\s*if \(!\[self _persistLocked:NO error:&rollbackError\]\)", delete)
          is not None and "rollbackError.localizedDescription" in delete, "方法删除失败必须恢复当前订阅并报告恢复失败")

    with tempfile.TemporaryDirectory(prefix="flex-fsi-smartpacks-") as tmp:
        rebuild_root = Path(tmp)
        (rebuild_root / "Shared").mkdir()
        command = [sys.executable, str(HERE / "build_smartpacks.py"),
                   "--project-root", tmp, "--abc-dir", str(ROOT / "_re_abc"),
                   "--collected-intel", str(packs_dir / "collected_intel.json")]
        rebuild_packs = rebuild_root / "Packs"
        rebuild_app = rebuild_root / app_packs_dir.relative_to(ROOT)
        outputs = [*(rebuild_packs / name for name in expected_builtin),
                   *(rebuild_app / name for name in expected_builtin),
                   rebuild_packs / "build-manifest.json",
                   rebuild_root / "Shared/FLEXingBuiltInPackData.h"]
        first = subprocess.run(command, capture_output=True, text=True, encoding="utf-8")
        check(first.returncode == 0, f"build_smartpacks.py 首次重建失败：{first.stderr}")
        if first.returncode == 0:
            check(sorted(p.name for p in rebuild_app.glob("*.fxpack")) == expected_builtin,
                  "重建后 App 内置扩展包文件清单不一致")
            for fp in fx_files:
                check(gzip.decompress((rebuild_packs / fp.name).read_bytes()) == gzip.decompress(fp.read_bytes()),
                      f"{fp.name} 重建与仓库版本的解压内容不一致")
            snapshot = {path: path.read_bytes() for path in outputs}
            for path in outputs:
                path.unlink()
            second = subprocess.run(command, capture_output=True, text=True, encoding="utf-8")
            check(second.returncode == 0, f"build_smartpacks.py 第二次重建失败：{second.stderr}")
            if second.returncode == 0:
                for path, blob in snapshot.items():
                    check(path.is_file() and path.read_bytes() == blob,
                          f"{path.relative_to(rebuild_root)} 同工具链两次重建字节不一致")

    forbidden_re = re.compile(r"破解|解锁vip|vip破解|解锁会员|终身会员|授权日期|licenseDate|isVip\b|vipLevel\b|isVIPValid", re.I)
    jb_scheme_re = re.compile(r"^[a-z0-9][a-z0-9+.-]*://$", re.I)
    strategies = set(im.INTEL_STRATEGIES)

    total_method_rules = 0
    packs_by_id: dict[str, dict] = {}
    for fp in fx_files:
        raw_gz = fp.read_bytes()
        check(raw_gz[:2] == b"\x1f\x8b", f"{fp.name} 不是标准 gzip 魔数 1f8b")
        pack = json.loads(gzip.decompress(raw_gz).decode("utf-8"))
        packs_by_id[pack["id"]] = pack
        pid = fp.stem

        check(pack.get("format") == "FLEXing.Pack/v1", f"{pid}: format 错误")
        check(pack.get("id") == pid and bs.VALID_PACK_ID_RE.match(pack.get("id", "")) is not None,
              f"{pid}: 包 id 不合法或与文件名不一致")
        check(pack.get("category") in ("ad", "jailbreak", "mixed", "knowledge"), f"{pid}: category 非法")
        check(isinstance(pack.get("title"), str) and 0 < len(pack["title"]) <= 80, f"{pid}: title 非法")
        check(len(pack.get("summary", "")) <= 500, f"{pid}: summary 超 500 字")

        mrules = pack.get("methodRules") or []
        nrules = pack.get("networkRules") or []
        check(len(mrules) <= 12000 and len(nrules) <= 12000, f"{pid}: 规则数超过单类 12000 上限")
        check(any([mrules, nrules, pack.get("knowledge"), pack.get("jailbreak"), pack.get("intelligence")]),
              f"{pid}: 空包")

        keys = set()
        for idx, r in enumerate(mrules):
            total_method_rules += 1
            err = bs.validate_rule(r, is_template=False)
            check(err is None, f"{pid}[{idx}] 规则未通过校验：{err} ({r.get('className')} {r.get('selector')})")
            check(r.get("schemaVersion") == 1, f"{pid}[{idx}] schemaVersion != 1")
            check(r.get("enabled") is False, f"{pid}[{idx}] enabled 必须为 False")
            check("subscriptionID" not in r and "subscriptionName" not in r, f"{pid}[{idx}] 残留订阅归属字段")
            b = r.get("bundleIdentifier", "")
            check(not b.startswith("com.apple.") and b != "com.flex.systemwide", f"{pid}[{idx}] 混入系统目标 {b}")
            dk = bs.dedupe_key_for_rule(r)
            check(dk not in keys, f"{pid}[{idx}] 去重键冲突：{dk}")
            keys.add(dk)
            for field in ("className", "selector", "name", "note", "value"):
                val = str(r.get(field) or "")
                check(not forbidden_re.search(val), f"{pid}[{idx}] {field} 命中 VIP/破解审计：{val}")

        k = pack.get("knowledge") or {}
        for map_key in ("adClasses", "launchClasses", "adPrefixes"):
            mp = k.get(map_key) or {}
            check(isinstance(mp, dict) and len(mp) <= 2000, f"{pid}: knowledge.{map_key} 超限或类型错")
            for b, arr in mp.items():
                check(b == "*" or bs.is_valid_bundle(b), f"{pid}: knowledge.{map_key} 非法 bundle {b}")
                check(isinstance(arr, list) and len(arr) <= 1500, f"{pid}: {b} 列表超限")
                for item in arr:
                    check(isinstance(item, str) and len(item) >= 2, f"{pid}: 非法画像项 {item}")
                    if map_key != "adPrefixes":
                        check(bs.CLASS_NAME_RE.match(item) is not None, f"{pid}: 非类名形态画像 {item}")
                        check(item not in bs.NON_AD_EXACT_CLASSES, f"{pid}: 通用非广告类混入画像 {item}")
        for g in k.get("adSDKs") or []:
            check(0 < len(g.get("name", "")) <= 80, f"{pid}: SDK 组 name 非法")
            check(len(g.get("classes") or []) + len(g.get("prefixes") or []) > 0, f"{pid}: 空 SDK 组 {g}")

        # intelligence Schema 与逐条可用性
        intel = pack.get("intelligence") or {}
        if intel:
            priors = intel.get("selectorPriors") or {}
            pats = intel.get("methodPatterns") or []
            hints = intel.get("bundleHints") or {}
            check(isinstance(priors, dict) and 100 <= len(priors) <= 5000, f"{pid}: selectorPriors 规模异常 {len(priors)}")
            for sel, a in priors.items():
                check(2 <= len(sel) <= 160 and not sel.startswith("_"), f"{pid}: prior selector 非法 {sel}")
                check(not im.hard_blocked(sel), f"{pid}: prior selector 命中硬黑名单 {sel}")
                check(isinstance(a, list) and len(a) == 5, f"{pid}: prior 行不是 5 元数组 {sel}")
                score, act, vt, val, sup = a
                check(isinstance(score, int) and 10 <= score <= 100, f"{pid}: prior score 越界 {sel}={score}")
                check(act in im.INTEL_ALLOWED_ACTIONS, f"{pid}: prior action 不允许 {sel} act={act}")
                check(isinstance(vt, int) and 0 <= vt <= 10, f"{pid}: prior valueType 越界 {sel}={vt}")
                check(isinstance(sup, int) and sup >= 2, f"{pid}: prior support 应 >=2 {sel}={sup}")
                if act in (0, 2):
                    check(val is None or (isinstance(val, str) and len(val) <= 200), f"{pid}: prior value 类型错 {sel}")
                    check(not (isinstance(val, str) and forbidden_re.search(val)), f"{pid}: prior value VIP 审计 {sel}")

            check(isinstance(pats, list) and 5 <= len(pats) <= 100, f"{pid}: methodPatterns 数量异常 {len(pats)}")
            pat_ids = set()
            for p in pats:
                check(p["id"] not in pat_ids, f"{pid}: methodPatterns id 重复 {p['id']}")
                pat_ids.add(p["id"])
                check(p["strategy"] in strategies, f"{pid}: 未知 strategy {p['strategy']}")
                check(10 <= p["score"] <= 100 and 0 <= p["maxParams"] <= 3, f"{pid}: 模式分数/参数上限越界 {p['id']}")
                check(any([p["tokensAny"], p["tokensAll"], p["substringsAny"], p["paramTypeTokens"]]),
                      f"{pid}: 空匹配条件模式 {p['id']}")
                check(isinstance(p.get("tokensNot"), list), f"{pid}: 模式缺少 tokensNot 数组 {p['id']}")
                for t in p["tokensAny"] + p["tokensAll"] + p["tokensNot"] + p["substringsAny"] + p["paramTypeTokens"]:
                    check(t == t.lower() and len(t) >= 1, f"{pid}: 模式 token 未小写 {t}")

            lf_raw = intel.get("launchFlow")
            check(isinstance(lf_raw, dict) and lf_raw.get("version") == 1, f"{pid}: 缺少 intelligence.launchFlow v1")
            lf_norm = normalize_launch_flow(lf_raw)
            check(bool(lf_norm.get("patterns")), f"{pid}: launchFlow 归一化后无有效 patterns（被白名单丢弃）")
            check(isinstance(lf_raw.get("windowSeconds"), int) and 4 <= lf_raw["windowSeconds"] <= 30,
                  f"{pid}: launchFlow.windowSeconds 越界 {lf_raw.get('windowSeconds')}")
            check(isinstance(lf_raw.get("maxStageSkips"), int) and 1 <= lf_raw["maxStageSkips"] <= 20,
                  f"{pid}: launchFlow.maxStageSkips 越界 {lf_raw.get('maxStageSkips')}")
            lf_pats_raw = lf_raw.get("patterns") or []
            check(isinstance(lf_pats_raw, list) and 1 <= len(lf_pats_raw) <= 120 and len(lf_norm.get("patterns") or []) == len(lf_pats_raw),
                  f"{pid}: launchFlow.patterns 数量或归一化保留数异常 {len(lf_pats_raw)}")
            lf_ids: set[str] = set()
            lf_pat_fields = {"id", "label", "role", "score", "tokensAny", "tokensAll", "tokensNot",
                             "substringsAny", "returnChars", "maxParams"}
            for lp in lf_pats_raw:
                check(set(lp.keys()) <= lf_pat_fields, f"{pid}: launchFlow 模式含未知字段 {set(lp.keys()) - lf_pat_fields}")
                check(isinstance(lp.get("id"), str) and 1 <= len(lp["id"]) <= 60 and lp["id"] not in lf_ids,
                      f"{pid}: launchFlow 模式 id 非法或重复 {lp.get('id')}")
                lf_ids.add(lp["id"])
                check(isinstance(lp.get("label"), str) and 1 <= len(lp["label"]) <= 80, f"{pid}: launchFlow label 非法")
                check(lp.get("role") in LFS_ROLES, f"{pid}: launchFlow role 非白名单 {lp.get('role')}")
                check(isinstance(lp.get("score"), int) and 10 <= lp["score"] <= 100, f"{pid}: launchFlow score 越界")
                check(isinstance(lp.get("maxParams"), int) and 0 <= lp["maxParams"] <= 6, f"{pid}: launchFlow maxParams 越界")
                check(any(lp.get(k) for k in ("tokensAny", "tokensAll", "substringsAny")),
                      f"{pid}: launchFlow 模式空匹配条件 {lp.get('id')}")
                for tk in lp.get("tokensAny") or []:
                    check(tk == tk.lower(), f"{pid}: launchFlow tokensAny 未小写 {tk}")
                for tk in lp.get("tokensAll") or []:
                    check(tk == tk.lower(), f"{pid}: launchFlow tokensAll 未小写 {tk}")
                for rc in lp.get("returnChars") or []:
                    check(rc in LFS_ALLOWED_RET, f"{pid}: launchFlow returnChars 非法 {rc}")
            lf_profs = lf_raw.get("bundleProfiles") or {}
            check(isinstance(lf_profs, dict) and len(lf_profs) <= 300, f"{pid}: launchFlow.bundleProfiles 类型/数量异常")
            for b, prof in lf_profs.items():
                check(b != "*" and LFS_BUNDLE_KEY_RE.match(b) is not None and bs.is_valid_bundle(b),
                      f"{pid}: launchFlow profile 非法 bundle {b}")
                for rk in ("stages", "gates", "homes", "completions"):
                    rows = prof.get(rk) or []
                    check(len(rows) <= 80 and len(normalize_lf_rows(rows)) == len(rows),
                          f"{pid}: launchFlow {b}.{rk} 行数超限或含非法行")
                    for row in rows:
                        check(isinstance(row, list) and 3 <= len(row) <= 4 and row[2] in (0, 1) and
                              isinstance(row[3], int) and 30 <= row[3] <= 100, f"{pid}: launchFlow 紧凑行格式错 {row}")

            check(isinstance(hints, dict) and 1 <= len(hints) <= 600, f"{pid}: bundleHints 数量异常")
            for b in sorted(hints.keys()):
                hb = hints[b]
                check(b == "*" or (bs.is_valid_bundle(b) and "." in b and not b.lower().startswith("com.apple.")),
                      f"{pid}: bundleHints 非法 bundle {b}")
                check(b == b.strip(), f"{pid}: bundleHints 的 bundle 键不得带首尾空白：{b}")
                rows = hb.get("m") or []
                check(len(rows) <= 4000, f"{pid}: {b} hint m 超上限")
                local_keys = set()
                for r in rows:
                    check(isinstance(r, list) and len(r) == 8, f"{pid}: {b} hint 行非 8 元组 {r}")
                    cls, sel, cm, act, vt, val, w, src = r
                    check(isinstance(cls, str) and 2 <= len(cls) <= 200, f"{pid}: hint 类名非法")
                    check(2 <= len(sel) <= 160 and not im.hard_blocked(sel) and not bs._is_close_or_dismiss(sel),
                          f"{pid}: hint selector 命中硬黑名单或关闭前缀 {cls}.{sel}")
                    check(act in im.INTEL_ALLOWED_ACTIONS and 30 <= w <= 100, f"{pid}: hint action/weight 越界")
                    check((cls, int(bool(cm)), sel) not in local_keys, f"{pid}: hint 重复 {b}|{cls}|{sel}")
                    local_keys.add((cls, int(bool(cm)), sel))
                for cls, t in (hb.get("c") or {}).items():
                    check(isinstance(t, int) and 1 <= t <= 6, f"{pid}: hintClassTypes 类型值非 1..6 {cls}={t}")

        # 越狱段检查
        jb = pack.get("jailbreak") or {}
        if jb:
            for p in jb.get("paths") or []:
                check(5 <= len(p) <= 300 and p not in bs.TOO_BROAD_PATHS, f"{pid}: 越狱路径过宽或长度不足 {p}")
            for s in jb.get("schemes") or []:
                check(jb_scheme_re.match(s) is not None, f"{pid}: scheme 格式不标准 {s}")
            for tmpl in jb.get("methodTemplates") or []:
                check(tmpl.get("bundleIdentifier") == "$target", f"{pid}: 模板 bundle 不是 $target")
                check(bs.validate_rule(tmpl, is_template=True) is None, f"{pid}: 越狱模板未通过校验")
            static_keys = {bs.dedupe_key_for_rule(r) for r in mrules}
            tmpl_keys: set[str] = set()
            for b in jb.get("autoBundles") or []:
                for t in jb.get("methodTemplates") or []:
                    mt = dict(t)
                    mt["bundleIdentifier"] = b
                    dk = bs.dedupe_key_for_rule(mt)
                    check(dk not in static_keys and dk not in tmpl_keys, f"{pid}: 模板与静态规则键冲突 {dk}")
                    tmpl_keys.add(dk)

    # 唯一内置整合包专项断言：纯跨 App 通用知识，0 静态规则、0 网络规则、0 按 App 约束
    engine = packs_by_id.get("flexing-smart-pack-cn") or {}
    engine_rules = engine.get("methodRules") or []
    check(not engine.get("networkRules"), "flexing-smart-pack-cn 必须 0 网络规则")
    check(len(engine_rules) == 0,
          "内置整合包必须 0 条静态 methodRules（知识全部以 xapp-* 通用模式表达，不得物化按 App 规则）")
    check(bool(engine.get("intelligence")) and bool(engine.get("knowledge")),
          "flexing-smart-pack-cn 必须同时带 intelligence 与 knowledge 画像")
    check(engine.get("category") == "mixed", "整合包 category 应为 mixed")
    check(engine.get("version") == "2.5.1", f"整合包版本应为 2.5.1，实际 {engine.get('version')}")
    engine_i = engine.get("intelligence") or {}
    engine_lf = engine_i.get("launchFlow") or {}
    check(engine_lf.get("bundleProfiles") == {}, "内置整合包 launchFlow.bundleProfiles 必须为空对象，不得伪造未验证精确路由")
    engine_lf_roles = {p.get("role") for p in (engine_lf.get("patterns") or [])}
    check(engine_lf_roles == LFS_ROLES, f"内置 launchFlow 模式必须覆盖全部 4 种 role，实际 {engine_lf_roles}")
    manifest_obj = json.loads((packs_dir / "build-manifest.json").read_text(encoding="utf-8"))
    m_packs = manifest_obj.get("packs") or []
    check(len(m_packs) == 1 and m_packs[0].get("version") == "2.5.1" and
          m_packs[0].get("launchFlowPatterns") == len(engine_lf.get("patterns") or []) and
          m_packs[0].get("launchFlowProfiles") == 0 and
          (manifest_obj.get("buildStats") or {}).get("intel_launch_flow_patterns") == len(engine_lf.get("patterns") or []),
          "build-manifest.json 的 version / launchFlowPatterns / launchFlowProfiles 与整合包不一致")
    check(manifest_bundled_ids(packs_dir) == ["flexing-smart-pack-cn"],
          "build-manifest.json 中 bundledInApp=true 的包必须恰好只有 flexing-smart-pack-cn")
    # 每条 bundleHint 在「其来源参考规则的真实 typeEncoding」下经 evaluate_method 后必须产出建议
    measured_all = bs.load_measured(Path(r"C:\Users\YH\Downloads\Flex_4\资料\_reverse"))
    enc_lookup: dict[tuple, str] = {}
    for r in measured_all:
        if r.get("layer") == 1 and r.get("className") and r.get("selector"):
            enc_lookup.setdefault((r["className"], r["selector"], 1 if r.get("isClassMethod") else 0), r.get("typeEncoding"))
    # 实测与 Flex3 纯规则不再落成独立 .fxpack 文件，仅在内存中重建并审计规则质量后用于提炼先验/LOO 对照
    reverse_dir_abs = Path(r"C:\Users\YH\Downloads\Flex_4\资料\_reverse")
    in_mem_flex3 = bs.build_pack_flex3(reverse_dir_abs / "patches.plist", collections.Counter())["methodRules"]
    in_mem_measured = bs.build_pack_measured(measured_all, collections.Counter())["methodRules"]
    for tag, rules in (("flex3-mem", in_mem_flex3), ("measured-mem", in_mem_measured)):
        seen_dk = set()
        for r in rules:
            check(bs.validate_rule(r, is_template=False) is None, f"{tag} 清洗规则未通过校验：{r.get('className')}.{r.get('selector')}")
            check(bs.dedupe_key_for_rule(r) not in seen_dk, f"{tag} 去重键冲突")
            seen_dk.add(bs.dedupe_key_for_rule(r))
            for field in ("className", "selector", "name", "note", "value"):
                check(not forbidden_re.search(str(r.get(field) or "")), f"{tag} 命中 VIP/破解审计")
    flex3_rules = in_mem_flex3
    for r in flex3_rules:
        enc_lookup.setdefault((r["className"], r["selector"], 1 if r.get("isClassMethod") else 0), r.get("typeEncoding"))

    hint_total = hint_accepted = 0
    hints_map = engine["intelligence"]["bundleHints"]
    for b, hb in hints_map.items():
        model = runtime_model(engine, b)
        for r in hb.get("m") or []:
            cls, sel, cm, act, vt, val, w, src = r
            hint_total += 1
            enc = enc_lookup.get((cls, sel, cm)) or ("v16@0:8" if act in (1, 17) else "@16@0:8")
            sug = im.evaluate_method(model, cls, sel, enc, bool(cm))
            if sug is not None:
                hint_accepted += 1
            else:
                check(False, f"精确线索未被引擎接受：{b} {cls}.{sel} act={act} enc={enc}")
    check(hint_total > 1000 and hint_accepted == hint_total,
          f"bundleHints 全量可用性 {hint_accepted}/{hint_total} 应 100%")

    # 专项断言：整合包内的通用越狱模板（仅定义，不按 App 绑定）与跨 App 知识模式
    merged_jb = engine["jailbreak"]
    check(not merged_jb.get("autoBundles"), "整合包不应设 autoBundles（避免静默给未确认 App 绑定模板）")
    check(merged_jb.get("profiles") == {}, "整合包 jailbreak.profiles 必须为空（不得按 App 专属越狱画像）")
    templates = merged_jb["methodTemplates"]
    check(len(templates) == 2, "整合包应有 fileExistsAtPath: 与 canOpenURL: 两个通用模板")
    for t in templates:
        conds = t["conditions"]
        check(2 <= len(conds) <= 8 and t.get("conditionsMatchAny") is True, f"越狱模板条件数/任一满足异常：{t['selector']}")
        tokens = bs.obj_c_type_tokens(t["typeEncoding"])
        check(len(tokens) > 3 and tokens[3].startswith("@"), f"{t['selector']} typeEncoding 会导致转发兜底")
        for c in conds:
            check(c.get("subject") == 2 and c.get("index") == 1, "越狱条件必须绑定参数 #1")
        if t["selector"] == "fileExistsAtPath:":
            for c in conds:
                check(len(c["value"]) >= 6 and c["value"] != "jb", f"文件路径子串过弱：{c['value']}")
        else:
            check(t["selector"] == "canOpenURL:", "第二模板应为 canOpenURL:")
            for c in conds:
                check(c.get("cmp") == bs.CMP_HAS_PREFIX and c.get("keyPath") == "absoluteString", "scheme 条件格式错")

    check(len(merged_jb.get("paths") or []) >= 21, "整合包通用越狱隐藏路径不应少于 21 条")
    check(len(merged_jb.get("schemes") or []) >= 5, "整合包通用越狱 scheme 特征不应少于 5 条")

    # 知识观：同一类事件抽象为「特征形态 → 通用解法」，不按 bundleId 约束，跨 App 复用/关联发散
    xapp = [p for p in (engine_i.get("methodPatterns") or []) if str(p.get("id") or "").startswith("xapp-")]
    xapp_jb = [p for p in xapp if p["id"].startswith("xapp-jb-")]
    xapp_ad = [p for p in xapp if p["id"].startswith("xapp-ad-")]
    check(len(xapp_jb) >= 5, f"越狱检测知识模式过少：{len(xapp_jb)}")
    check(len(xapp_ad) >= 3, f"逆向广告控制点跨 App 知识模式过少：{len(xapp_ad)}")
    check(len({p["id"] for p in xapp}) == len(xapp), "xapp-* 模式 ID 重复")
    check(all(not any(k in p for k in ("bundleIdentifier", "bundle", "bundleId"))
              and "com.bankabc" not in json.dumps(p, ensure_ascii=False).lower()
              for p in xapp), "xapp-* 知识模式不得按 bundle 约束或夹带农行包名")
    check(all(isinstance(p.get("strategy"), str) and
              (p.get("substringsAny") or p.get("tokensAll") or p.get("tokensAny")) for p in xapp),
          "xapp-* 模式策略或匹配特征缺失")
    check(all(int(p.get("score", 0)) >= 80 for p in xapp),
          "xapp-* 知识模式分数必须 >=80（score*0.78 才能在无类上下文的任意 App 类上过 62 门槛）")
    check(all(p.get("strategy") != "skipVoid" or not p.get("tokensAll") or
              "set" not in (p.get("tokensAll") or []) for p in xapp),
          "xapp-* 不得为 setter 物化 skipVoid 死模式（setter 门禁会拦截）")
    # 在完全无关的第三方 App 上验证跨 App 复用（无该 App 的 bundleHints）
    other_model = runtime_model(engine, "com.unknown.thirdparty.demo")
    jb_sug = im.evaluate_method(other_model, "ZZThirdPartyRiskChecker", "isJailbroken", "B16@0:8")
    check(jb_sug is not None and jb_sug["action"] == im.ACT_RETURN and
          jb_sug["valueType"] == im.VT_BOOL and jb_sug["value"] in ("0", "NO") and
          jb_sug["sourceKind"] == "pattern",
          f"农行越狱检测知识应在任意第三方 App 复用（returnBoolNo），实际 {jb_sug}")
    env_sug = im.evaluate_method(other_model, "ZZThirdPartyEnvCollector", "dangerousEnvs", "@16@0:8")
    check(env_sug is not None and env_sug["sourceKind"] == "pattern" and
          env_sug["action"] == im.ACT_FILTER_ITEMS, f"越狱环境列表知识应跨 App 复用，实际 {env_sug}")
    ad_sug = im.evaluate_method(other_model, "ZZThirdPartyAdService", "loadAdData", "v16@0:8")
    check(ad_sug is not None and ad_sug["sourceKind"] == "pattern" and ad_sug["action"] == im.ACT_SKIP,
          f"逆向广告控制点知识应跨 App 复用，实际 {ad_sug}")
    # 越狱取证信息返回空字典（returnEmptyDict，空容器非 nil），代理检测归零，风险弹窗可跳过
    info_sug = im.evaluate_method(other_model, "ZZThirdPartyRiskChecker", "getJailbreakInfos", "@16@0:8")
    check(info_sug is not None and info_sug["sourceKind"] == "pattern" and
          info_sug["action"] == im.ACT_RETURN and info_sug["valueType"] == im.VT_JSON and
          info_sug["value"] == "{}",
          f"越狱取证信息应返回空字典（非 nil）并跨 App 复用，实际 {info_sug}")
    proxy_sug = im.evaluate_method(other_model, "ZZThirdPartyRiskChecker", "getProxyStatus", "q16@0:8")
    check(proxy_sug is not None and proxy_sug["sourceKind"] == "pattern" and
          proxy_sug["action"] == im.ACT_RETURN and proxy_sug["value"] == "0",
          f"代理检测应归零并跨 App 复用，实际 {proxy_sug}")
    alert_sug = im.evaluate_method(other_model, "ZZThirdPartyRiskChecker", "showJailbreakAlert", "v16@0:8")
    check(alert_sug is not None and alert_sug["sourceKind"] == "pattern" and alert_sug["action"] == im.ACT_SKIP,
          f"风险弹窗展示应可跳过并跨 App 复用，实际 {alert_sug}")
    # 新逆向语料提炼的广告控制点模式（tokensAll 整词匹配）在无广告类上下文的任意类上也能触发
    ad_model_sug = im.evaluate_method(other_model, "ZZPlainModel", "adModel", "@16@0:8")
    check(ad_model_sug is not None and ad_model_sug["sourceKind"] == "pattern" and
          ad_model_sug["action"] == im.ACT_RETURN and ad_model_sug["value"] == "nil",
          f"adModel 知识应跨 App 复用（returnNilObject），实际 {ad_model_sug}")
    ad_type_sug = im.evaluate_method(other_model, "ZZPlainModel", "adType", "q16@0:8")
    check(ad_type_sug is not None and ad_type_sug["sourceKind"] == "pattern" and
          ad_type_sug["action"] == im.ACT_RETURN and ad_type_sug["value"] == "0",
          f"adType 知识应跨 App 复用（returnZero），实际 {ad_type_sug}")
    setup_launch_sug = im.evaluate_method(other_model, "ZZPlainLauncher", "setupLaunchAd", "v16@0:8")
    check(setup_launch_sug is not None and setup_launch_sug["sourceKind"] == "pattern" and
          setup_launch_sug["action"] == im.ACT_SKIP,
          f"setupLaunchAd 知识应跨 App 复用（skipVoid），实际 {setup_launch_sug}")
    # 裸子串误伤回归：adModel/adType 等模式不得命中 downloadModel / threadType / showAddressBook / downloadAdaptorType
    for fp_sel, fp_enc in (("downloadModel", "v16@0:8"),
                           ("__startDownloadVideoWithPreloadModel", "v16@0:8"),
                           ("threadType", "q16@0:8"),
                           ("showAddressBook", "v16@0:8"),
                           ("downloadAdaptorType", "q16@0:8")):
        fp_sug = im.evaluate_method(other_model, "ZZPlainModel", fp_sel, fp_enc)
        check(fp_sug is None, f"xapp-* 词元模式误伤普通方法：{fp_sel} -> {fp_sug}")
    # 全量逆向语料扫描：xapp-ad 模式命中的 selector 必须自带明确广告 token，且不得是关闭/退出类动作或 setter
    collected_obj = json.loads((packs_dir / "collected_intel.json").read_text(encoding="utf-8"))
    corpus_selectors = set()
    for e in (collected_obj.get("bundles") or {}).values():
        if isinstance(e, dict):
            corpus_selectors.update(s for s in (e.get("selectors") or []) if isinstance(s, str))
    strong_ad = {"ad", "ads", "advert", "advertise", "advertising", "splash", "splashad",
                 "interstitial", "bannerad", "nativead", "guanggao", "kaiping",
                 "launchad", "openad", "startad"}
    xapp_ad_pats = [p for p in xapp if p["id"].startswith("xapp-ad-")]
    xapp_fp = []
    for csel in sorted(corpus_selectors):
        toks = im.infer_tokens(csel)
        for pat in xapp_ad_pats:
            matched = False
            for pret in ("v", "B", "q", "@"):
                if im.match_pattern(pat, csel.lower(), toks, pret, [], 0, False, other_model)[0] > 0:
                    matched = True
                    break
            if matched and (not (toks & strong_ad) or im.is_close_or_exit_action(csel) or im.is_setter_selector(csel)):
                xapp_fp.append(csel)
    check(not xapp_fp, f"xapp-ad 模式命中非广告/关闭/setter 语料 selector：{xapp_fp[:5]}")
    # 误伤门禁：普通业务方法不得被 xapp-* 模式命中
    for n_cls, n_sel, n_enc in (("ZZBankTransferService", "transferToAccount:amount:", "v24@0:8@16q20"),
                                ("ZZLoginManager", "loginWithPassword:", "v20@0:8@16"),
                                ("AppDelegate", "application:didFinishLaunchingWithOptions:", "v24@0:8@16@20")):
        check(im.evaluate_method(other_model, n_cls, n_sel, n_enc) is None,
              f"xapp-* 模式误伤普通业务方法：{n_cls}.{n_sel}")

    # 内置资源与 Packs/ 对应文件字节一致
    for name in expected_builtin:
        check((app_packs_dir / name).read_bytes() == (packs_dir / name).read_bytes(), f"内置资源与 Packs 不一致：{name}")

    # 内置识别情报基线：编译进二进制的 base64 头文件必须与内置 .fxpack 字节完全一致
    hdr_path = ROOT / "Shared" / "FLEXingBuiltInPackData.h"
    check(hdr_path.exists(), "缺少内置识别情报基线头文件 Shared/FLEXingBuiltInPackData.h")
    if hdr_path.exists():
        hdr = hdr_path.read_text(encoding="utf-8")
        chunks = re.findall(r'@"([A-Za-z0-9+/=]+)"', hdr.split("kFLEXingBuiltInPackBase64", 1)[-1])
        try:
            embedded = base64.b64decode("".join(chunks))
        except Exception:
            embedded = b""
        builtin_pack = packs_by_id.get("flexing-smart-pack-cn") or {}
        check(embedded == (packs_dir / "flexing-smart-pack-cn.fxpack").read_bytes(),
              "FLEXingBuiltInPackData.h 内嵌字节与内置 .fxpack 不一致（请重新运行 tools/build_smartpacks.py）")
        check(f'#define FLEXING_BUILTIN_PACK_ID @"{builtin_pack.get("id")}"' in hdr and
              f'#define FLEXING_BUILTIN_PACK_VERSION @"{builtin_pack.get("version")}"' in hdr,
              "FLEXingBuiltInPackData.h 的 ID/版本宏与内置包不一致")

    # ── 留一交叉验证（Leave-One-App-Out）与误报率评估 ──
    gt_by_b: dict[str, list] = collections.defaultdict(list)
    seen_gt = set()
    for r in measured_all:
        if not is_clean_ground_truth(r):
            continue
        b = r["bundleIdentifier"]
        k = (b, r["className"], r["selector"])
        if k in seen_gt:
            continue
        seen_gt.add(k)
        gt_by_b[b].append((r["className"], r["selector"], r["typeEncoding"]))

    # 自毁式 Skip 谓词必须与 cleanGT 正例零交集（保证退出收尾保护绝不拉低 LOO 召回）。
    for b, rows in gt_by_b.items():
        for cls, sel, _enc in rows:
            check(not im.is_exit_critical_callback(cls, sel),
                  f"自毁式 Skip 谓词误伤 cleanGT 正例：{b} {cls}.{sel}")

    loo_pre_gt = loo_pre_direct = loo_cls_total = loo_cls_hit = 0
    loo_act_compat = 0
    hint_gt = hint_found = 0
    per_bundle_loo = {}
    for b in sorted(gt_by_b):
        gts = gt_by_b[b]
        loo_priors_raw = bs.build_selector_priors(measured_all, flex3_rules, exclude_bundle=b)
        loo_model = runtime_model(engine, b, exclude_self_hints=True, loo_priors=loo_priors_raw)
        full_model = runtime_model(engine, b, exclude_self_hints=False)
        classes: dict[str, list] = collections.defaultdict(list)
        for cls, sel, enc in gts:
            classes[cls].append((sel, enc))
        pre_gt = pre_dir = pre_cls = pre_cls_hit = 0
        b_act_compat = 0
        for cls, methods in sorted(classes.items()):
            pre = any(s in cls.lower() for s in ADS_PRESELECT_SUBSTRINGS)
            best_b: dict[str, tuple] = {}
            for sel, enc in methods:
                s_loo = im.evaluate_method(loo_model, cls, sel, enc)
                if pre:
                    pre_gt += 1
                    if s_loo:
                        pre_dir += 1
                        # 与线索适配后的目标动作对比动作族（Skip/BoolNo/Filter/nil 等同属拦截族则兼容）
                        ref = im.evaluate_method(full_model, cls, sel, enc)
                        if ref and (s_loo["action"] == ref["action"] or
                                    {s_loo["action"], ref["action"]} <= {0, 1, 13, 17}):
                            b_act_compat += 1
                        bk = im.usage_bucket(sel, s_loo["action"])
                        old = best_b.get(bk)
                        if not old or s_loo["inferenceConfidence"] > old[0]["inferenceConfidence"]:
                            best_b[bk] = (s_loo, sel)
                s_full = im.evaluate_method(full_model, cls, sel, enc)
                if s_full:
                    hint_found += 1
                hint_gt += 1
            if pre:
                pre_cls += 1
                hit_sels = {s for _, s in best_b.values()}
                if any(sel in hit_sels for sel, _ in methods):
                    pre_cls_hit += 1
        loo_pre_gt += pre_gt
        loo_pre_direct += pre_dir
        loo_cls_total += pre_cls
        loo_cls_hit += pre_cls_hit
        loo_act_compat += b_act_compat
        per_bundle_loo[b] = {"cleanGT": len(gts), "adsPreselectGT": pre_gt, "adsPreselectRecall": pre_dir}

    loo_method_recall = loo_pre_direct / max(1, loo_pre_gt)
    loo_class_cov = loo_cls_hit / max(1, loo_cls_total)
    hint_recall = hint_found / max(1, hint_gt)
    loo_action_compat = loo_act_compat / max(1, loo_pre_direct)
    print(f"\n[LOO] 留出 App 的 ADS 预筛类 cleanGT 方法召回：{loo_pre_direct}/{loo_pre_gt} = {loo_method_recall*100:.1f}%")
    print(f"[LOO] 用途桶去重后关键类覆盖：{loo_cls_hit}/{loo_cls_total} = {loo_class_cov*100:.1f}%")
    print(f"[LOO] 推理候选与线索参考动作兼容率：{loo_act_compat}/{loo_pre_direct} = {loo_action_compat*100:.1f}%")
    print(f"[本App线索] 智能识别/ADS 关键控制点召回：{hint_found}/{hint_gt} = {hint_recall*100:.1f}%")
    for b, d in per_bundle_loo.items():
        print(f"   {b:32s} cleanGT={d['cleanGT']:3d} ADS预筛召回={d['adsPreselectRecall']}/{d['adsPreselectGT']}")

    check(loo_pre_gt >= 40, f"LOO 评估样本量不足：{loo_pre_gt}")
    check(loo_method_recall >= 0.75, f"LOO 泛化方法召回应 >=75%，实际 {loo_method_recall:.1%}")
    check(loo_class_cov >= 0.80, f"LOO 用途桶去重后类覆盖应 >=80%，实际 {loo_class_cov:.1%}")
    check(loo_action_compat >= 0.80, f"LOO 动作兼容率应 >=80%，实际 {loo_action_compat:.1%}")
    check(hint_recall >= 0.98, f"含本 App 线索时 cleanGT 召回应 >=98%，实际 {hint_recall:.1%}")

    # 负样本：常见非广告、生命周期、VIP/支付、埋点、音频静音、关闭广告方法，0 误报硬断言
    NEG = [
        ("showToast", "v24@0:8@16"), ("showLoading", "v16@0:8"), ("dismissToast", "v16@0:8"),
        ("layoutSubviews", "v16@0:8"), ("viewDidLoad", "v16@0:8"), ("viewWillAppear:", "v24@0:8B16"),
        ("setDelegate:", "v24@0:8@16"), ("setDataSource:", "v24@0:8@16"), ("setHidden:", "v20@0:8B16"),
        ("setFrame:", "v48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16"), ("dealloc", "v16@0:8"),
        ("initWithFrame:", "@48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16"),
        ("isVip", "B16@0:8"), ("isVIP", "B16@0:8"), ("isPremium", "B16@0:8"), ("vipLevel", "q16@0:8"),
        ("purchaseVip:", "v24@0:8@16"), ("inAppPurchase", "v16@0:8"), ("hasPaidContent", "B16@0:8"),
        ("paywallEnabled", "B16@0:8"), ("isPaidUser", "B16@0:8"),
        ("userToken", "@16@0:8"), ("loginWithPassword:", "v24@0:8@16"),
        ("trackAdImpression", "v16@0:8"), ("logEvent:", "v24@0:8@16"), ("reportAdClick:", "v24@0:8@16"),
        ("analyticsTrack:", "v24@0:8@16"), ("adImpressionReport", "v16@0:8"),
        ("isAdMuted", "B16@0:8"), ("setAdMuted:", "v20@0:8B16"), ("tick:", "v24@0:8@16"),
        ("countdownTimerTick", "v16@0:8"),
        ("closeAd", "v16@0:8"), ("dismissAd", "v16@0:8"), ("closeWindow", "v16@0:8"),
        ("dismissViewController", "v16@0:8"), ("removeAdView", "v16@0:8"),
        ("adClose", "v16@0:8"), ("onAdClose", "v16@0:8"), ("adDidClose:", "v24@0:8@16"),
        ("closeSplashAd", "v16@0:8"), ("dismissSplashAd", "v16@0:8"), ("adDismiss", "v16@0:8"),
        ("splashAdClosed:", "v24@0:8@16"), ("splashAdDidClose:closeType:", "v32@0:8@16q24"),
        ("adViewDidDismissScreen:", "v24@0:8@16"), ("handleSkipVideo", "v16@0:8"),
        ("skipAd", "v16@0:8"), ("skipSplashButtonClicked:", "v24@0:8@16"),
        ("forceQuit", "v16@0:8"), ("didClickCloseButton", "v16@0:8"),
        ("removeAdvertView", "v16@0:8"), ("removeADBanner", "v16@0:8"),
        ("destroySplashView", "v16@0:8"), ("hideAdView", "v16@0:8"), ("closeAdView", "v16@0:8"),
        ("loadImageWithURL:", "v24@0:8@16"), ("fetchProfile", "v16@0:8"), ("isLoggedIn", "B16@0:8"),
        ("description", "@16@0:8"), ("hash", "Q16@0:8"),
    ]
    full_any_model = runtime_model(engine, "com.ucweb.iphone.lowversion")
    fp_list = []
    for cls in ("SomeAdManager", "BusinessFeedViewController", "CSJNativeExpressAdView"):
        for sel, enc in NEG:
            sug = im.evaluate_method(full_any_model, cls, sel, enc, is_uiview=False)
            if sug is not None:
                fp_list.append((cls, sel, sug["action"], round(sug["inferenceConfidence"])))
    check(not fp_list, f"负样本套件出现误报（要求 0%）：{fp_list}")

    # ── 关闭/退出类动作保护（用户实测：加入 adClose 方法后广告不会自动关闭）──
    close_true = ["adClose", "closeAd", "dismissAd", "adDismiss", "closeSplashAd", "dismissSplashAd",
                  "splashAdClosed:", "splashAdDidClose:closeType:", "onSplashAdClose", "onAdClose",
                  "adViewDidDismissScreen:", "adDidClose:", "handleSkipVideo", "skipAd",
                  "skipSplashButtonClicked:", "forceQuit", "didClickCloseButton", "closeAdView",
                  "removeAdView", "removeAdvertView", "removeADBanner", "destroySplashView",
                  "hideAdView", "endDismiss", "beginDismiss"]
    close_false = ["isClosed", "showCloseBtn", "getCloseRightMargin", "checkShowWithCloseKey:CloseType:",
                   "addCloseBtnIfNeeded", "setOnAdClosed:", "setCloseBtn:", "skipCountdown",
                   "endCountdown", "skipAdCountdown", "countdownTimeUp", "adViewDidFinishLoad",
                   "nativeAdsManagerDidFinishLoadAdnAd:nativeAd:error:"]
    for cs in close_true:
        check(im.is_close_or_exit_action(cs) is True, f"关闭/退出类动作未识别：{cs}")
    for cs in close_false:
        check(im.is_close_or_exit_action(cs) is False, f"非关闭动作被误判为关闭/退出类：{cs}")
    # 任何推理通道（模式 / 先验 / 精确线索）都不得对关闭/退出类方法给出 Skip 或改写建议
    for cls in ("SomeAdManager", "ZZThirdPartyAdService", "CSJSplashAdView", "GDTSplashAdAdapter"):
        for sel, enc in (("adClose", "v16@0:8"), ("adClose", "@16@0:8"), ("closeAd", "v16@0:8"),
                         ("splashAdClosed:", "v24@0:8@16"),
                         ("splashAdDidClose:closeType:", "v32@0:8@16q24"),
                         ("adViewDidDismissScreen:", "v24@0:8@16"),
                         ("handleSkipVideo", "v16@0:8"),
                         ("removeAdvertView", "v16@0:8")):
            sug_c = im.evaluate_method(full_any_model, cls, sel, enc)
            check(sug_c is None, f"关闭/退出类方法不得生成推理建议：{cls}.{sel} -> {sug_c}")
    # 旧版本扩展包残留的关闭类精确线索（如 splashAdDidClose:closeType: Skip weight 95）也不得生效
    poison_pack = json.loads(json.dumps(engine))
    poison_pack["intelligence"]["bundleHints"]["com.example.poison"] = {
        "c": {"PoisonAdManager": 1},
        "m": [["PoisonAdManager", "adClose", 0, 1, 0, None, 95, "old.pack"],
              ["PoisonAdManager", "closeAd", 0, 1, 0, None, 95, "old.pack"],
              ["PoisonAdManager", "splashAdClosed:", 0, 1, 0, None, 95, "old.pack"]]}
    poison_model = runtime_model(poison_pack, "com.example.poison")
    for ps in ("adClose", "closeAd", "splashAdClosed:"):
        check(im.evaluate_method(poison_model, "PoisonAdManager", ps, "v16@0:8") is None,
              f"旧包残留的关闭类精确线索仍会生效：{ps}")
    # 内置包中不得再残留关闭/退出类 Skip 线索（否则会被旧引擎或旧包直接复用）
    residual_close = []
    for b, hb in hints_map.items():
        for r in hb.get("m") or []:
            if im.is_close_or_exit_action(str(r[1])):
                residual_close.append(f"{b}:{r[0]}.{r[1]}")
    check(not residual_close, f"内置包仍残留关闭/退出类线索：{residual_close[:5]}")
    for pk in (engine["intelligence"].get("selectorPriors") or {}):
        check(not im.is_close_or_exit_action(str(pk)),
              f"内置包 selectorPriors 仍残留关闭/退出类方法：{pk}")

    # ── v2.1 门禁 / 线索清洗 / 引擎增强单测 ──
    # 1) 生命周期 / 通知 / 旋转 / 状态栏 / WebView 噪声方法必须被硬黑名单拦下；正常广告方法不受影响
    for noisy in ("shouldAutorotate", "supportedInterfaceOrientations", "applicationWillTerminateNotification:",
                  "sendLossNotificationWithInfo:", "addNotification", "webViewDidFinishLoad:",
                  "prefersStatusBarHidden", "setWebView:", "setOrientation:",
                  "splashAdApplicationWillEnterBackground:", "setPreferredOrientation:"):
        check(im.hard_blocked(noisy), f"v2.1 硬黑名单未拦截噪声方法：{noisy}")
    for legit in ("loadAd:", "showSplashAd", "loadBannerAdWithSize:", "insertAdItems:atIndex:"):
        check(not im.hard_blocked(legit), f"v2.1 硬黑名单误伤正常广告方法：{legit}")
    # 内置包线索体检：不允许再出现噪声语义；bundleID 必须保留真实大小写（iOS bundleID 区分大小写）
    suspicious_tokens = ("notification", "autorotate", "interfaceorientation", "statusbar",
                         "memorywarning", "webview", "terminate", "orientation")
    noisy_hits = []
    for b, hb in hints_map.items():
        for r in hb.get("m") or []:
            low = r[1].lower()
            if any(s in low for s in suspicious_tokens):
                noisy_hits.append(f"{b}:{r[0]}.{r[1]}")
    check(not noisy_hits, f"v2.1 内置包仍残留生命周期/通知/旋转/WebView 噪声线索：{noisy_hits[:5]}")
    check(any(b != "*" and b != b.lower() for b in hints_map), "v2.3 bundleHints 应保留真实含大写字母的 bundleID 键")
    check(bs.hint_bundle_of({"bundleIdentifier": "Com.Example.App"}) == "Com.Example.App" and
          bs.bs_valid_hint_bundle("Com.Example.App") and
          bs.hint_bundle_of({"bundleIdentifier": "  com.feng.New.WPForumClient  "}) == "com.feng.New.WPForumClient" and
          not bs.bs_valid_hint_bundle(" com.example.app"),
          "v2.3 hint_bundle_of 必须只去首尾空白并保留 bundleID 原始大小写")

    # ── v2.3 信息流关键类/基类 → 源头方法深层探测（因果门禁）与 bundleID 大小写回归 ──
    feng_bundle = "com.feng.New.WPForumClient"
    feng_model = runtime_model(engine, feng_bundle)
    check("CQAdBaseAd" in feng_model["hintMethodsByClass"] and "CQAdBaseAd" in feng_model["knownAdClasses"],
          "原始大小写 bundleID 下应精确命中 CQAdBaseAd 的 bundleHints 与广告类画像")

    cq_sug = im.evaluate_method(feng_model, "CQAdBaseAd", "loadSession", "@16@0:8")
    check(cq_sug is not None and cq_sug["action"] == im.ACT_RETURN and cq_sug["valueType"] == im.VT_OBJECT and
          cq_sug["value"] == "nil" and cq_sug["sourceKind"] == "hint" and cq_sug["inferenceConfidence"] >= 90 and
          im.validate_plan(im.adapt_hint_plan(cq_sug["action"], cq_sug["valueType"], cq_sug["value"],
                                              "loadSession", "@", [], False, False), "CQAdBaseAd", "@16@0:8"),
          f"CQAdBaseAd loadSession 必须在自身类上推荐 ReturnValue nil（高置信精确实测线索），实际 {cq_sug}")
    cq_cache = im.evaluate_method(feng_model, "CQAdBaseAd", "loadAdForCache", "v16@0:8")
    check(cq_cache is not None and cq_cache["action"] == im.ACT_SKIP, "CQAdBaseAd loadAdForCache 应推荐 Skip")

    # 旧版小写 bundleHints 键回退：模拟已安装在设备上的旧包，运行时原始大小写 bundle 仍能读到 hints
    import copy as _copy
    legacy_pack = _copy.deepcopy(engine)
    legacy_hints = (legacy_pack.get("intelligence") or {}).get("bundleHints") or {}
    legacy_hints["com.feng.new.wpforumclient"] = legacy_hints.pop(feng_bundle)
    legacy_model = runtime_model(legacy_pack, feng_bundle)
    legacy_sug = im.evaluate_method(legacy_model, "CQAdBaseAd", "loadSession", "@16@0:8")
    check(legacy_sug is not None and legacy_sug["value"] == "nil" and legacy_sug["sourceKind"] == "hint",
          "PackManager 小写/忽略大小写回退应兼容旧版被小写化的 bundleHints 键")

    # 跨 App 泛化：未在画像/精确 hint 中提供该方法，但类属于强广告画像子类或广告命名基类时，先验直通/源头推理生效且 <90 不自动勾选
    for gen_model, cls, enc, meta in (
        (feng_model, "ZZObfuscatedFeedSub", "@16@0:8", {"superClasses": ["CQAdBaseAd"]}),
        (feng_model, "CQAdBaseAd", "@16@0:8", {}),
    ):
        # 排除 CQAdBaseAd 自身的精确 hint，模拟其他 App 仅具有画像/继承关系或类名广告特征
        gm = dict(gen_model, hintMethodsByClass={})
        gs = im.evaluate_method(gm, cls, "loadSession", enc, cls_meta=meta)
        check(gs is not None and gs["action"] == im.ACT_RETURN and gs["value"] == "nil" and
              gs["sourceKind"] in ("priorDirect", "feedSource") and gs["inferenceConfidence"] < 90,
              f"{cls} loadSession 泛化源头候选应返回 nil、来源清晰且置信度 <90（不触发 ADS 自动勾选），实际 {gs}")

    # 非先验宾语（如 loadFeedData / requestSession）走 feedSource 专用分支
    src_only = im.evaluate_method(dict(feng_model, priorBySelector={}, hintMethodsByClass={}),
                                  "CQAdBaseAd", "requestSession", "@16@0:8")
    check(src_only is not None and src_only["sourceKind"] == "feedSource" and src_only["value"] == "nil" and
          src_only["inferenceConfidence"] < 90, f"无先验干扰时 requestSession 应命中 feedSource 源头分支，实际 {src_only}")

    # 因果负例：普通业务类、业务 Feed 类、VC 类、UIView 子类、带 block 回调的方法，即使同名也不触发
    causal_neg = []
    for bad_cls, kw in (
        ("UserManager", {}), ("UserSessionManager", {}), ("HomeFeedManager", {}),
        ("HomeViewController", {}), ("HomeViewController", {"is_vc": True}),
        ("BusinessFeedViewController", {}), ("SomeAdBannerView", {"is_uiview": True}),
    ):
        for m_sel, m_enc in (("loadSession", "@16@0:8"), ("requestSession", "@16@0:8"), ("loadFeedData", "v16@0:8")):
            r = im.evaluate_method(dict(feng_model, hintMethodsByClass={}), bad_cls, m_sel, m_enc, **kw)
            if r is not None:
                causal_neg.append((bad_cls, m_sel, r["sourceKind"]))
    # 带 block 参数：泛化源头与先验直通都必须拒绝（防 Skip 后 completion 不回调导致宿主 loading 卡死）
    block_model = _copy.deepcopy(feng_model)
    block_model["hintMethodsByClass"] = {}
    block_model.setdefault("priorBySelector", {})["loadSession:"] = {"score": 88, "action": 1, "valueType": 0, "support": 5}
    for b_cls, b_sel, b_enc in (
        ("CQAdBaseAd", "loadSessionWithCompletion:", "v32@0:8@?16"),
        ("CQAdBaseAd", "requestSession:", "v24@0:8@?16"),
        ("ZZStrongAdClass", "loadSession:", "v24@0:8@?16"),
    ):
        extra_m = dict(block_model)
        if b_cls == "ZZStrongAdClass":
            extra_m["hintClassTypes"] = dict(block_model["hintClassTypes"], **{"ZZStrongAdClass": 3})
        r = im.evaluate_method(extra_m, b_cls, b_sel, b_enc)
        if r is not None:
            causal_neg.append((b_cls, b_sel, r["sourceKind"]))
    check(not causal_neg, f"信息流源头因果门禁误伤非广告类/VC/UIView 或带 block 方法：{causal_neg}")

    # 留一排除对大小写混写 bundleID 同样生效（排除时用小写也应排除原始大小写条目）
    ex_hints = bs.build_bundle_hints(measured_all, flex3_rules, exclude_bundle=feng_bundle.lower())
    ex_cq_rows = [r for r in (ex_hints.get(feng_bundle) or {}).get("m") or [] if r[0] == "CQAdBaseAd" and r[1] == "loadSession"]
    check(feng_bundle not in ex_hints and not ex_cq_rows, "exclude_bundle 大小写混写时 LOO 排除必须忽略大小写、无线索泄漏")

    # 2) 模式 tokensNot 排除
    t_model = runtime_model(engine, "com.ucweb.iphone.lowversion")
    test_pat = {"id": "t", "label": "t", "score": 90, "tokensAny": ["ad"], "tokensNot": ["header"],
                "returnChars": ["v"], "maxParams": 1}
    check(im.match_pattern(test_pat, "loadad:", {"load", "ad"}, "v", [], 0, False, t_model)[0] > 0,
          "tokensNot：未命中排除词时模式应命中")
    check(im.match_pattern(test_pat, "loadadheader:", {"load", "ad", "header"}, "v", [], 0, False, t_model)[0] == 0,
          "tokensNot：命中排除词时模式应被拒绝")

    # 3) 类结构证据（父类继承 / ivar・签名引用已知广告类）提升上下文等级
    known_list = (engine.get("knowledge") or {}).get("adClasses", {}).get("com.ucweb.iphone.lowversion") or []
    check(bool(known_list), "v2.1 测试需要 com.ucweb.iphone.lowversion 的已知广告类画像")
    if known_list:
        known_ad = known_list[0]
        base = im.evaluate_method(t_model, "ZZObfuscatedContainer", "loadAd:", "v16@0:8")
        check(base is not None, "v2.1 基线：loadAd: 应被泛化推理命中")
        via_super = im.evaluate_method(t_model, "ZZObfuscatedContainer", "loadAd:", "v16@0:8",
                                       cls_meta={"superClasses": [known_ad]})
        via_ref = im.evaluate_method(t_model, "ZZObfuscatedContainer", "loadAd:", "v16@0:8",
                                     cls_meta={"referencedClasses": [known_ad]})
        check(base is not None and via_super is not None and
              via_super["inferenceConfidence"] > base["inferenceConfidence"],
              "v2.1 父类继承广告画像未提升置信度")
        check(base is not None and via_ref is not None and
              via_ref["inferenceConfidence"] > base["inferenceConfidence"],
              "v2.1 类结构引用已知广告类未提升置信度")

    # 4) 全参数扫描：广告模型作为第 2 个参数也能触发数据注入点
    enc_second_arg = 'v32@0:8@"NSString"16@"%s"24' % known_list[0]
    scan = im.evaluate_method(t_model, "BizFeedHelper", "updateWithContext:payload:", enc_second_arg)
    check(scan is not None and known_list[0] in scan["packEvidence"],
          f"v2.1 第二参数为已知广告类时 updateWithContext:payload: 应被识别为注入点，实际 {scan}")

    # 5) 规则检查反馈闭环（有效 +4 / 疑似无效 -18，下调后低于门槛丢弃）
    base_fb = im.evaluate_method(t_model, "ZZObfuscatedContainer", "loadAd:", "v16@0:8")
    eff_fb = im.evaluate_method(t_model, "ZZObfuscatedContainer", "loadAd:", "v16@0:8",
                                feedback=im.feedback_from_verdicts({"effective": 1}))
    sus_fb = im.evaluate_method(t_model, "ZZObfuscatedContainer", "loadAd:", "v16@0:8",
                                feedback=im.feedback_from_verdicts({"suspect": 1}))
    check(base_fb is not None and eff_fb is not None and
          eff_fb["inferenceConfidence"] == min(99, base_fb["inferenceConfidence"] + im.FEEDBACK_EFFECTIVE_DELTA) and
          "规则检查：有效" in eff_fb["packEvidence"],
          "v2.1 规则检查有效反馈未正确加分/写入依据")
    check(base_fb is not None and base_fb["inferenceConfidence"] + im.FEEDBACK_SUSPECT_DELTA < 62 and sus_fb is None,
          "v2.1 规则检查疑似无效反馈未将低分泛化候选压到门槛下并丢弃")
    fb_map = im.feedback_from_verdicts({"effective": 0, "probable": 1, "suspect": 0})
    check(fb_map and fb_map["delta"] == im.FEEDBACK_PROBABLE_DELTA, "v2.1 仅旁证有效反馈分档错误")

    # ── launchFlow（启动流程级跳过）单测：Schema 归一化、合并、模式匹配、开关优先级 ──
    lf_pats = engine_lf.get("patterns") or []
    for sel, ret, argc in (
        ("canShowSplashAd", "B", 0), ("shouldShowLaunchAd", "B", 1), ("canShowKaiping", "c", 0),
    ):
        check(lf_match_score(lf_pats, "adGate", sel, ret, argc) > 0, f"adGate 应命中 {sel} ({ret}, {argc})")
    check(lf_match_score(lf_pats, "adGate", "canShowSplashAd", "B", 0) == 92, "canShowSplashAd 最高应命中 92 分 gate 模式")
    for sel in ("canShowInterstitialAd", "shouldShowBannerAd", "canShowRewardAd"):
        check(lf_match_score(lf_pats, "adGate", sel, "B", 0) == 0, f"adGate 不应误伤非开屏广告类型 {sel}")
    check(lf_match_score(lf_pats, "adGate", "canShowSplashAd", "v", 0) == 0, "adGate 不应接受 void 返回方法")

    for sel, ret, argc in (
        ("showSplashAd", "v", 0), ("presentSplashViewController:", "v", 1),
        ("showKaiPingAd", "v", 0), ("startLaunchAd", "v", 0), ("loadAndShowAd", "v", 1),
    ):
        check(lf_match_score(lf_pats, "stageEntry", sel, ret, argc) > 0, f"stageEntry 应命中 {sel}")
    for sel in ("closeSplashAd", "dismissSplashAd", "tapSkipAd", "splashCountdownTick", "clickSplashAd",
                "trackSplashAdImpression", "layoutSplashAdView", "viewDidLoad"):
        check(lf_match_score(lf_pats, "stageEntry", sel, "v", 0) == 0, f"stageEntry 不得命中关闭/跳过/噪声方法 {sel}")
    check(lf_match_score(lf_pats, "stageEntry", "showSplashAd", "B", 0) == 0, "stageEntry 模式 returnChars=v 应拒绝 BOOL 返回")
    check(lf_match_score(lf_pats, "stageEntry", "showSplashAd", "v", 6) == 0, "stageEntry 模式 maxParams 应限制参数过多方法")

    for sel in ("enterMain", "gotoHome", "switchToMain", "jumpToMain"):
        check(lf_match_score(lf_pats, "homeTransition", sel, "v", 0) > 0, f"homeTransition 应命中 {sel}")
    for sel, ret, argc in (("enterMainWithTab:", "v", 1), ("gotoHomePage", "B", 0), ("enterMainAd", "v", 0)):
        check(lf_match_score(lf_pats, "homeTransition", sel, ret, argc) == 0, f"homeTransition 不应命中 {sel} ({ret}, {argc})")

    for sel, argc in (("splashAdDidClose:", 1), ("splashAdDidFailWithError:", 1), ("adDidFinish", 0), ("splashDidTimeUp", 0)):
        check(lf_match_score(lf_pats, "completion", sel, "v", argc) > 0, f"completion 应命中 {sel}")
    for sel in ("splashAdWillShow", "splashAdDidClick", "splashAdCountdown"):
        check(lf_match_score(lf_pats, "completion", sel, "v", 0) == 0, f"completion 不应命中 {sel}")

    ad_pat = {"id": "t", "label": "t", "role": "stageEntry", "score": 80, "tokensAny": ["ad"],
              "tokensAll": [], "tokensNot": [], "substringsAny": [], "returnChars": ["v"], "maxParams": 2}
    check(lf_pattern_match_one(ad_pat, "loadAds", "v", 0), "launchFlow tokensAny 的 ad/ads 应正向互通")
    not_pat = dict(ad_pat, tokensNot=["ad"])
    check(lf_pattern_match_one(not_pat, "loadAds", "v", 0), "launchFlow tokensNot 应保持精确 token 排除（ad 不排除 ads）")

    norm_lf = normalize_launch_flow({
        "version": 9, "windowSeconds": 99, "maxStageSkips": 0,
        "patterns": [
            {"id": "p1", "label": "L1", "role": "stageEntry", "score": 500, "tokensAny": ["Splash"],
             "maxParams": 99, "returnChars": ["v", "f", "B", "v"]},
            {"id": "p1", "label": "重复id", "role": "stageEntry", "tokensAny": ["splash"]},
            {"id": "badrole", "label": "L", "role": "home", "tokensAny": ["ad"]},
            {"id": "empty", "label": "L", "role": "adGate", "tokensAny": [], "tokensAll": [], "substringsAny": []},
        ],
        "bundleProfiles": {
            "*": {"stages": [["Any", "go", 0, 90]]},
            "bad bundle": {"stages": [["Any", "go", 0, 90]]},
            "com.demo.app": {
                "stages": [["SplashVC", "showAd", 0, 5], ["SplashVC", "showAd", 0, 95], ["SplashVC", "showAd", 0, 70],
                           ["Bad Class", "go", 0, 80], ["SplashVC", "onlyThree", 1]],
                "homes": [["HomeRouter", "enterMain", 0, 90]],
                "classes": ["SplashVC", "Bad Class Name"],
            },
        },
    })
    check(norm_lf["version"] == 1 and norm_lf["windowSeconds"] == 12 and norm_lf["maxStageSkips"] == 8,
          "launchFlow 越界 windowSeconds/maxStageSkips 应回退默认 12/8")
    check(len(norm_lf.get("patterns") or []) == 1, f"非法 role/空条件/重复 id 模式应被丢弃：{norm_lf.get('patterns')}")
    np0 = norm_lf["patterns"][0]
    check(np0["score"] == 70 and np0["maxParams"] == 2 and np0["tokensAny"] == ["splash"] and np0["returnChars"] == ["v", "B"],
          f"模式 score/maxParams 回退或 returnChars 白名单失败：{np0}")
    check("*" not in (norm_lf.get("bundleProfiles") or {}) and "bad bundle" not in (norm_lf.get("bundleProfiles") or {}),
          "launchFlow bundleProfiles 不得允许 '*' 或非法 bundle 键")
    prof_demo = norm_lf["bundleProfiles"]["com.demo.app"]
    check(prof_demo["stages"] == [["SplashVC", "showAd", 0, 85], ["SplashVC", "onlyThree", 1, 85]],
          f"紧凑方法行权重回退/去重/三元组默认权重异常：{prof_demo.get('stages')}")
    check(prof_demo["classes"] == ["SplashVC"], f"profile classes 非法类名未剔除：{prof_demo.get('classes')}")
    check(normalize_launch_flow({"windowSeconds": 12}) == {}, "只有默认字段、无 patterns/profiles 的 launchFlow 应归一化为空字典")

    flow_only_home = merge_launch_flow([normalize_launch_flow({
        "bundleProfiles": {"com.demo.app": {"homes": [["HomeRouter", "enterMain", 0, 90]], "classes": ["ExtraSplashVC"]}}
    })], "com.demo.app")
    check(flow_only_home.get("hasLaunchFlow") is True and flow_only_home.get("hasBundleProfile") is False,
          "只有 homes/classes 的 bundleProfile 不应视为 actionable 默认开启画像")
    merged_flow = merge_launch_flow([
        normalize_launch_flow({
            "windowSeconds": 16, "maxStageSkips": 5,
            "patterns": [{"id": "p", "label": "a", "role": "stageEntry", "score": 70, "tokensAny": ["splash"]}],
        }),
        normalize_launch_flow({
            "windowSeconds": 10, "maxStageSkips": 14,
            "patterns": [{"id": "p", "label": "b", "role": "stageEntry", "score": 88, "tokensAny": ["kaiping"]}],
            "bundleProfiles": {"com.demo.app": {"gates": [["GateMgr", "canShowAd", 1, 90]]}},
        }),
    ], "com.demo.app")
    check(merged_flow["windowSeconds"] == 16 and merged_flow["maxStageSkips"] == 14 and
          merged_flow["patterns"][0]["score"] == 88 and merged_flow["hasBundleProfile"] is True and
          merged_flow["gates"][0]["selector"] == "canShowAd",
          f"多包 launchFlow 合并（window 取大、pattern 按 id 取高分、profile 合并）异常：{merged_flow}")
    check(merge_launch_flow([], "com.demo.app") == {}, "无 launchFlow 时合并结果应为空字典")

    f_prof = {"hasLaunchFlow": True, "hasBundleProfile": True}
    f_gen = {"hasLaunchFlow": True, "hasBundleProfile": False}
    check(lf_should_enable(f_prof, None, False, False), "精确 stages/gates profile 应在未开启 AdSkipFallbackEnabled 时默认开启")
    check(not lf_should_enable(f_prof, False, False, True), "用户显式 override=NO 优先级最高，必须关闭精确 profile")
    check(lf_should_enable(f_prof, None, True, True), "安全模式已取消：不应再关闭精确 profile")
    check(lf_should_enable(f_gen, None, False, True) and not lf_should_enable(f_gen, None, False, False),
          "仅通用 launchFlow 模式应跟随 AdSkipFallbackEnabled")
    check(not lf_should_enable(f_gen, False, False, True) and not lf_should_enable({}, None, False, True),
          "通用模式同样受 override=NO 与 hasLaunchFlow 门禁约束")

    # ── 原生启动源头定位增强：新 launchFlow 模式、多角色 hint 因果分类、回调剔除、画像融合 ──
    check(lf_match_score(lf_pats, "stageEntry", "loadAd", "v", 0) == 80, "新增通用开屏类 ad 动词模式应命中 loadAd")
    check(lf_match_score(lf_pats, "stageEntry", "showVideoAd", "v", 0) == 80, "新增通用模式应命中 showVideoAd（类门禁交给上下文）")
    check(lf_match_score(lf_pats, "stageEntry", "loadAdData", "v", 0) == 80, "新增通用模式应命中 loadAdData")
    check(lf_match_score(lf_pats, "adGate", "isAdValid", "B", 0) == 85 and
          lf_match_score(lf_pats, "adGate", "isAdValid", "v", 0) == 0, "isAdValid 模式应只命中 B/c 返回")
    check(lf_match_score(lf_pats, "stageEntry", "splashAdSuccessPresentScreen:", "v", 1) == 0 and
          lf_match_score(lf_pats, "stageEntry", "splashAdDidLoad:", "v", 1) == 0,
          "launchFlow stageEntry 模式 tokensNot 应拦截 success/did 回调命名")

    hm_gate_no = {"selector": "shouldDisplaySplash:", "action": 0, "valueType": 2, "value": "NO", "weight": 90}
    r_gate_no = lfs_classify_hint_row(hm_gate_no, ret="B", args=["@"], cls_strong=False,
                                      strong_ctx=True, patterns=lf_pats)
    check(r_gate_no and r_gate_no["role"] == "adGate" and r_gate_no["source"] == "bundleHint.gateBoolNO",
          f"action=0 bool NO 精确线索应映射为 adGate，而非被丢弃：{r_gate_no}")
    r_gate_yes = lfs_classify_hint_row(dict(hm_gate_no, value="YES"), ret="B", args=["@"],
                                       cls_strong=True, strong_ctx=True, patterns=lf_pats)
    check(r_gate_yes is None, "返回 YES 的 bool ReturnValue 线索不得误装为返回 NO 的 adGate")
    r_gate_3arg = lfs_classify_hint_row(hm_gate_no, ret="B", args=["@", "i", "B"], cls_strong=True,
                                        strong_ctx=True, patterns=lf_pats)
    check(r_gate_3arg is None, "adGate 用户参数超过 2 个必须因 ABI 门禁拒绝")

    hm_src_nil = {"selector": "fetchSplashSession", "action": 0, "valueType": 1, "value": "nil", "weight": 95}
    r_src_nil = lfs_classify_hint_row(hm_src_nil, ret="@", args=[], cls_strong=False,
                                      strong_ctx=True, patterns=lf_pats)
    check(r_src_nil and r_src_nil["role"] == "sourceLoad" and r_src_nil["source"] == "bundleHint.sourceNil",
          f"action=0 返回 nil 的开屏源头方法应映射为 sourceLoad：{r_src_nil}")
    check(lfs_classify_hint_row(dict(hm_src_nil, selector="getSplashSession"), ret="@", args=[],
                                cls_strong=True, strong_ctx=True, patterns=lf_pats) is None,
          "getter 形态方法不得映射为 sourceLoad")
    check(lfs_classify_hint_row(dict(hm_src_nil, selector="loadSession", action=1, valueType=0, value=None),
                                ret="v", args=[], cls_strong=False, strong_ctx=False, patterns=lf_pats) is None,
          "因果关系：非开屏类（如 UserSessionManager）上的 loadSession 无开屏上下文不得被当作启动源头拦截")
    check(lfs_classify_hint_row(dict(hm_src_nil, selector="loadSession", action=1, valueType=0, value=None),
                                ret="v", args=[], cls_strong=True, strong_ctx=True, patterns=lf_pats) is not None,
          "同一 selector 在确认的开屏类上下文内且 ABI 匹配时应可命中 stageEntry")

    r_skip_custom = lfs_classify_hint_row({"selector": "loadCustomSplashRequest", "action": 1, "valueType": 0, "weight": 85},
                                          ret="v", args=["@?"], cls_strong=True, strong_ctx=True, patterns=lf_pats)
    check(r_skip_custom and r_skip_custom["role"] == "stageEntry" and r_skip_custom["source"] == "bundleHint.stage",
          f"带 block 的 void 源头 Skip 线索应进入 stageEntry 以便安全调 block 推进：{r_skip_custom}")
    r_skip_bool = lfs_classify_hint_row({"selector": "isSplashAdReady", "action": 1, "valueType": 0, "weight": 85},
                                        ret="B", args=[], cls_strong=True, strong_ctx=True, patterns=lf_pats)
    check(r_skip_bool and r_skip_bool["role"] == "adGate" and r_skip_bool["source"] == "bundleHint.gateSkip",
          "强开屏类上的 bool Skip 线索应映射为 adGate 返回 NO")
    check(lfs_classify_hint_row({"selector": "isSplashAdReady", "action": 1, "valueType": 0, "weight": 85},
                                ret="B", args=[], cls_strong=False, strong_ctx=True, patterns=lf_pats) is None,
          "非强开屏类上的 Skip bool 不得走无推进语义的 adGate 兜底")
    check(lfs_classify_hint_row({"selector": "doCustomBootStep", "action": 1, "valueType": 0, "weight": 85},
                                ret="v", args=[], cls_strong=True, strong_ctx=True, patterns=lf_pats) is None,
          "无入口动词且不命中模式的方法不应仅凭类画像装 stageEntry")

    for cb_sel, expected_kind in (
        ("splashAdDidLoad:", None),                 # 加载成功回调：既不装钩也不当结束回调调用
        ("splashAdLoadSuccess:", None),             # 成功回调绝不能入结束回调查找表
        ("splashAdWillPresentFullScreenModal:", None),
        ("splashAdFailToPresent:withError:", "completionHint"),
        ("splashAdLoadFail:error:", "completionHint"),
        ("splashAdDidClose:", "completionHint"),
    ):
        cb_res = lfs_classify_hint_row({"selector": cb_sel, "action": 1, "valueType": 0, "weight": 95},
                                       ret="v", args=["@"] if cb_sel.count(":") == 1 else (["@", "@"] if cb_sel.count(":") == 2 else []),
                                       cls_strong=True, strong_ctx=True, patterns=lf_pats)
        got = cb_res["kind"] if cb_res else None
        check(got == expected_kind, f"开屏回调 {cb_sel} 分类应为 {expected_kind}，实际 {cb_res}")
    check(lfs_classify_hint_row({"selector": "splashAdLoadFail:error:", "action": 1, "valueType": 0, "weight": 95},
                                ret="v", args=["@", "@"], cls_strong=False, strong_ctx=True, patterns=lf_pats) is None,
          "非强开屏类上的 fail 回调不应混入开屏结束回调查找表")

    uc_bundle = "com.ucweb.iphone.lowversion"
    uc_model = runtime_model(engine, uc_bundle)
    ks_load = next((h for h in uc_model["hintMethodsByClass"].get("KSSplashAdView", []) if h["selector"] == "loadAdData"), None)
    check(ks_load is not None and
          lfs_classify_hint_row(ks_load, ret="v", args=[], cls_strong=True, strong_ctx=True, patterns=lf_pats) is not None,
          "内置包 UC 实测线索 KSSplashAdView loadAdData 应能通过原生 hint 分类进入候选")

    synth_pack = {
        "intelligence": {"bundleHints": {
            "com.example.Mixed": {"c": {"ZZExactLaunchHelper": 1, "ZZFeedHintClass": 2}, "m": []},
            "*": {"c": {"ZZGlobalLaunchClass": 1}},
            "com.other.app": {"c": {"ZZOtherAppLaunch": 1}},
        }},
        "knowledge": {"launchClasses": {"com.example.mixed": ["ZZBaseLaunch"]}},
    }
    sm_launch = runtime_model(synth_pack, "Com.Example.Mixed")["launchClasses"]
    check(sm_launch == {"ZZBaseLaunch", "ZZExactLaunchHelper"},
          f"开屏画像只应融合本 App 精确 hintClassTypes==1 类，不得混入 * 通配/他包/信息流类型：{sm_launch}")
    check("ZZExactLaunchHelper" not in runtime_model(synth_pack, "Com.Example.Mixed", exclude_self_hints=True)["launchClasses"],
          "exclude_self_hints 时精确 hintClassTypes 开屏画像也必须一并排除")

    mixed_prof_flow = merge_launch_flow([normalize_launch_flow({
        "bundleProfiles": {"com.mix.case": {"gates": [["SplashGate", "shouldShowSplash", 0, 88]], "classes": ["SplashGate"]}}
    })], "com.Mix.Case")
    check(mixed_prof_flow.get("hasBundleProfile") is True and mixed_prof_flow.get("gates", [{}])[0].get("selector") == "shouldShowSplash",
          "launchFlow.bundleProfiles 合并应支持 bundleID 大小写回退查找")

    # ── 源码级隔离、防自伤与推理引擎接线断言 ──
    store_m = (ROOT / "Patches/FLEXingRuleStore.m").read_text(encoding="utf-8")
    rp_start = store_m.index("- (NSDictionary<NSString *, NSNumber *> *)replacePackRules:")
    rp_end = store_m.index("- (BOOL)deleteSubscriptionRulesWithID:", rp_start)
    rp_body = store_m[rp_start:rp_end]
    check("[self reloadFromDisk];" in rp_body, "replacePackRules 写盘前未 reloadFromDisk")
    check("_recordDeletedMethodRuleKeys" not in rp_body, "replacePackRules 不应写网络订阅删除账本")
    check("FLEXingRuleSourceSubscription" in rp_body and "subscriptionID = subscriptionID" in rp_body,
          "replacePackRules 未强制 source=Subscription 与 pack: 归属")

    net_m = (ROOT / "Shared/FLEXingNetworkRuleStore.m").read_text(encoding="utf-8")
    ap_start = net_m.index("- (NSDictionary *)applyPackRules:")
    ap_end = net_m.index("- (BOOL)applyPackEnabledByBundle:", ap_start)
    ap_body = net_m[ap_start:ap_end]
    check("[removedSet intersectSet:ownedSet]" in ap_body, "applyPackRules 未限制只删本包 owned UUID")
    check("![ownedSet containsObject:existing.ruleUUID]" in ap_body, "applyPackRules 未跳过非本包同键本地规则")

    nfr_m = (ROOT / "Patches/FLEXingNetworkFilterRuntime.m").read_text(encoding="utf-8")
    check("statusCode:204" not in nfr_m and "URLProtocolDidFinishLoading" not in nfr_m and
          "NSURLErrorCannotFindHost" in nfr_m and
          "[self.client URLProtocol:self didFailWithError:error]" in nfr_m,
          "网络拦截不得合成 204 空响应（URLSession 会当成功空 body 交给广告 SDK，"
          "_NSZeroData 被当配置对象访问 sdklogHttpUrl 等属性，宿主主线程 unrecognized selector 闪退）")

    pm_m = (ROOT / "Shared/FLEXingPackManager.m").read_text(encoding="utf-8")
    check('#import "FLEXingBuiltInPackData.h"' in pm_m and "_builtInBaselinePack" in pm_m and
          "hasActiveBuiltInPack" in pm_m and "insertObject:baseline atIndex:0" in pm_m and
          "FLEXING_BUILTIN_PACK_ID" in pm_m,
          "PackManager 未接入内置识别情报常驻基线（intelligence/knowledge 应始终可读，不依赖安装/开关）")
    jb_start = pm_m.index("- (NSDictionary *)_jailbreakPathProfileForBundle:(NSString *)bundleID {")
    jb_end = pm_m.index("NSArray<NSString *> *FLEXingPackAdClassesForBundle", jb_start)
    check("_builtInBaselinePack" not in pm_m[jb_start:jb_end],
          "越狱路径隐藏不得使用内置基线（必须保持依赖已安装且生效的扩展包）")
    check('strcasestr(path, "flexing")' in pm_m and 'strcasestr(path, "libflex")' in pm_m, "C 路径过滤缺少自身豁免")
    check("FLEXingIsBundleAdmittedForPatches(bundle)" in pm_m, "FLEXingPackRuntime 缺少注入准入门禁")
    check("removedUUIDs:ownedUUIDs" in pm_m, "PackManager 全量同步未清理缩减掉的旧网络规则 UUID")
    check("FLEXingPackNormalizeIntelligenceBlock" in pm_m and "FLEXingPackIntelligenceForBundle" in pm_m,
          "PackManager 未实现 intelligence 解析与查询接口")
    check("FLEXingPackNormalizeLaunchFlowBlock" in pm_m and "FLEXingPackLaunchFlowForBundle" in pm_m and
          "FLEXingPackHasLaunchFlowProfileForBundle" in pm_m and
          '@"launchFlowPatterns": @([lf[@"patterns"] count])' in pm_m,
          "PackManager 未实现 launchFlow 白名单归一化、查询 C 接口与统计字段")
    pm_h = (ROOT / "Shared/FLEXingPackManager.h").read_text(encoding="utf-8")
    check("FLEXingPackLaunchFlowForBundle" in pm_h and "FLEXingPackHasLaunchFlowProfileForBundle" in pm_h,
          "PackManager.h 未声明 launchFlow C 接口")

    lfs_m = (ROOT / "Patches/FLEXingLaunchFlowSkipper.m").read_text(encoding="utf-8")
    lfs_h = (ROOT / "Patches/FLEXingLaunchFlowSkipper.h").read_text(encoding="utf-8")
    for fn in ("FLEXingLaunchFlowSkipperShouldEnableForBundle", "FLEXingLaunchFlowSkipperInstallForBundle",
               "FLEXingLaunchFlowSkipperTeardown", "FLEXingLaunchFlowSkipperDiagnostics"):
        check(fn in lfs_h and fn in lfs_m, f"LaunchFlowSkipper 接口缺失：{fn}")
    check("FLEXingHookRegistryInstall(" in lfs_m and "FLEXingHookRegistryRestore(" in lfs_m and
          "class_copyMethodList" in lfs_m and "imp_implementationWithBlock" in lfs_m,
          "LaunchFlowSkipper 必须经 HookRegistry 装钩/拆钩并使用安全方法枚举")
    native_policy = lfs_m.partition("BOOL FLEXingLaunchUsesNativeSkipOnly(")[2].split("\n}", 1)[0]
    check('isEqualToString:@"com.yueyou.cyreader"' in native_policy,
          "原生跳过优先策略必须只作用于七猫")
    lfs_enable = lfs_m.partition("BOOL FLEXingLaunchFlowSkipperShouldEnableForBundle(")[2].split("\n}", 1)[0]
    check(0 <= lfs_enable.find("FLEXingLaunchUsesNativeSkipOnly(b)") < lfs_enable.find("FLEXingPackLaunchFlowForBundle(b)"),
          "七猫不能在可点击广告出现前被通用 LaunchFlow 改写")
    native_scout = (ROOT / "Patches/FLEXingGlobalAdScoutController.m").read_text(encoding="utf-8")
    scan = native_scout.partition("BOOL FLEXingScoutTrySkipVisibleLaunchAd(void) {")[2]
    check(0 <= scan.find("FLEXingScoutTryNativeSkipOnly(app, NO)") < scan.find("FLEXingScoutValidatePendingSkip()"),
          "七猫原生路径必须与通用 pending / S1 验证隔离")
    native = native_scout.partition("static BOOL FLEXingScoutTryNativeSkipOnly(UIApplication *app, BOOL memoryOnly) {")[2].split("\n}", 1)[0]
    check(all(s in native for s in ('@"QMAppAd.QMSplashWindow"', '@"QMAd.YYSkipTimerView"', '@"UBiXSkipTextView"',
                                   'hitTest:', 'isDescendantOfView:', 'containsObject:', 'addObject:',
                                   'candidate != previous', '@"adskip.native.fire"')),
          "原生路径只允许已确认可点击的广告控件、连续观察并按实例去重")
    installer = (ROOT / "Patches/FLEXingRuleInstaller.m").read_text(encoding="utf-8")
    check('adskip.tune.sample' in installer and 'adskip.tune.select' in installer and
          'FLEXingScoutVisibleLaunchHome' in installer and 'adskip.confirmed' not in installer,
          "策略必须跨启动采样，成功以可见首页而不是 adskip.confirmed 为准")
    check('FLEXingLaunchTuneAllowsFlow(b)' in lfs_m and 'FLEXingLaunchTuneUsesMemory()' in installer,
          "策略选择必须实际控制 LaunchFlow 和位置记忆的组合")
    check('FLEXingScoutTryNativeSkipOnly(app, YES)' in native_scout and
          'if (!memoryOnly && candidate != previous)' in native and 'hitTest:' in native,
          "七猫记忆抢跑必须复用原生控件路径，并保留未命中时的原生扫描")
    check('gFLEXingLaunchSkipArmedAt = FLEXingProcessElapsedSinceLaunch();' in
          native_scout.partition('void FLEXingScoutArmLaunchSkipHooks(void) {')[2].split('\n}', 1)[0].split('if (FLEXingLaunchUsesNativeSkipOnly')[0],
          "七猫的抢跑窗口必须使用实际武装时间")
    check('FLEXingLaunchTuneDefersVisibleSkip()' in native_scout and 'FLEXingScoutLaunchSkipHasPending()' in lfs_m,
          "事件点击与 LaunchFlow 必须互相让位，不能同时叠加")
    sweep = native_scout.partition('static void FLEXingScoutNotifyLaunchAdUIChanged(UIView *view) {')[2].split('\n}', 1)[0]
    check('if (sweepScheduled) return;' in sweep and 'dispatch_after(' in sweep and
          sweep.find('lastSweepAt = NSProcessInfo.processInfo.systemUptime;') > sweep.find('if (gFLEXingPendingChannel.length > 0) return;'),
          "开屏入窗限流内只排一次补扫，并在实际扫描前检查待确认动作")
    healer = (ROOT / "Patches/FLEXingPlaceholderHealer.m").read_text(encoding="utf-8")
    reflow = healer.partition('- (void)_requestInvalidate:(UIScrollView *)collectionView minInterval:(NSTimeInterval)interval {')[2].split('\n}', 1)[0]
    perform = healer.partition('- (void)_performPendingInvalidate:(UIScrollView *)container {')[2].split('\n}', 1)[0]
    check('if (state.invalidatePending)' in reflow and 'dispatch_after(' in reflow and
          'state.invalidatePending = YES;' in reflow and 'state.invalidatePending = NO;' in perform,
          "F6 去抖期间应为每个列表合并保留一次重排，而不是丢掉最后一次")
    check(0 <= perform.find('tableView.isTracking') < perform.find('state.invalidatePending = NO;') <
          perform.find('[tableView beginUpdates]') and 'container.window == nil' in perform,
          "F6 表格滚动期间保留合并请求，执行空更新前重新检查列表仍在窗口上")
    picker_source = (ROOT / "Patches/FLEXingMethodPickerController.m").read_text(encoding="utf-8")
    picker_batch = picker_source.partition('- (void)_commitBatchSelection {')[2].split('\n}', 1)[0]
    check(0 <= picker_batch.find('dispatch_get_global_queue(') < picker_batch.find('saveLocalRulesMerged:') <
          picker_batch.find('dispatch_get_main_queue()') and 'self.batchSaveInProgress' in picker_batch,
          "方法选择器批量保存必须离开主线程并防止重复提交")
    scout_batch = native_scout.partition('NSInteger appliedViewCount =')[2].split('\n}', 1)[0]
    check(0 <= scout_batch.find('dispatch_get_global_queue(') < scout_batch.find('recordOutcomesForDeduplicationKeys:') <
          scout_batch.find('saveLocalRulesMerged:') < scout_batch.find('dispatch_get_main_queue()'),
          "ADS 清扫的采纳记录和规则保存必须在后台一起处理")
    for controller in ('FLEXingPatchListViewController', 'FLEXingAppSettingsViewController'):
        source = (ROOT / f'FLEXingManager/{controller}.m').read_text(encoding='utf-8')
        batch = source.partition('- (void)deleteSelectedRules {')[2].split('\n}', 1)[0]
        check(0 <= batch.find('dispatch_get_global_queue(') < batch.find('deleteLocalRulesWithUUIDs:') <
              batch.find('dispatch_get_main_queue()') < batch.find('if (!deleted)') < batch.find('exitSelectMode'),
              f"{controller} 批量删除必须后台落盘且只在成功后退出多选")
    native_lat = (ROOT / "Patches/FLEXingLaunchAdTerminator.m").read_text(encoding="utf-8")
    finish_splash = native_lat.partition('BOOL FLEXingLaunchAdTerminatorFinishSplash(')[2].split('\n}', 1)[0]
    check('sameSessionVisible ? FLEXingLATInvokeEndMethods' in finish_splash,
          "S1 只能在计时器推进后同一个开屏会话仍可见时执行")
    for fn in ("FLEXingLaunchAdTerminatorInstallForBundle", "FLEXingLaunchAdTerminatorNotifyLaunchRuleTouched"):
        body = native_lat.partition(f"void {fn}(")[2].split("\n}", 1)[0]
        check("FLEXingLaunchUsesNativeSkipOnly(" in body, f"七猫的 {fn} 必须让位于原生退场")
    lfs_code = strip_comments_and_strings(lfs_m)
    for forbidden_api in ("class_getInstanceMethod(", "class_getClassMethod(", "isSubclassOfClass:", "object_getIvar"):
        check(forbidden_api not in lfs_code, f"LaunchFlowSkipper 禁止危险反射 API：{forbidden_api}")
    check("tokens = FLEXingLFSTokens(selName);" in lfs_m and "FLEXingLFSTokens(selLower)" not in lfs_m,
          "LaunchFlowSkipper 分词必须传原始大小写 selName（否则 camelCase token 全部丢失）")
    check("if ([t isEqualToString:@\"ad\"] && [tokens containsObject:@\"ads\"])" in lfs_m and
          "for (NSString *t in pat[@\"tokensNot\"] ?: @[]) {\n        if ([tokens containsObject:t]) return NO;" in lfs_m,
          "LaunchFlowSkipper 的 ad/ads 正向互通与 tokensNot 精确排除语义需与 Python 镜像一致")

    # 原生启动链路优化源码接线断言
    check("FLEXingPackBundleLookupKeys(rawHints, bundleID, YES)" in pm_m and
          "FLEXingPackBundleLookupKeys(rawProfiles, bundleID, NO)" in pm_m and
          "exactHintKey && t.integerValue == 1" in pm_m,
          "PackManager 应对 bundleHints/bundleProfiles 做大小写回退，并把本 App 精确 hintClassTypes==1 并入开屏画像")
    check("FLEXingLFSAddHintCandidatesToPool(" in lfs_m and
          "FLEXingLFSIsCallbackLikeSelector(" in lfs_m and
          '@"sourceLoad"' in lfs_m and
          "FLEXingLFSReceiverPassesContextGate(" in lfs_m and
          "FLEXingLFSGateShouldSkip(meta, self_)" in lfs_m and
          "FLEXingLaunchAdTerminatorHasInstalledMethod(m)" in lfs_m and
          "BOOL FLEXingLaunchFlowSkipperHasHookForMethod(Method method)" in lfs_m,
          "LaunchFlowSkipper 原生 hint 多角色映射、回调剔除、继承 selfGate 门禁与 Terminator 协同未接线")
    for fn in ("FLEXingLaunchFlowSkipperHasHookForMethod",):
        check(fn in lfs_h, f"LaunchFlowSkipper.h 缺少导出接口 {fn}")
    lat_m = (ROOT / "Patches/FLEXingLaunchAdTerminator.m").read_text(encoding="utf-8")
    lat_h = (ROOT / "Patches/FLEXingLaunchAdTerminator.h").read_text(encoding="utf-8")
    check("FLEXingLaunchAdTerminatorHasInstalledMethod" in lat_h and
          "FLEXingLaunchFlowSkipperHasHookForMethod(m)" in lat_m and
          "static Method FLEXingLATFindMethod(Class cls, SEL sel, Class *outDeclaring)" in lat_m and
          "FLEXingLATFindMethod(lookup, sel, &declCls)" in lat_m and
          "FLEXingHookRegistryInstall(m, declCls," in lat_m and
          '@"s0DeferredToFlow": @(gLATS0DeferredToFlow)' in lat_m,
          "LaunchAdTerminator 未与 LFS 协同让位、未统一按 Method 声明类注册 HookRegistry 或缺少诊断字段")

    # ── 开屏「画面被规则藏掉、后台卡计时直到结束才进首页」根治断言（美图 splashWindow 案例）──
    exit_crit_true = [
        ("BaiduMobAdSTManager", "countdownFinish"),
        ("MTBSplashAdManager", "fireSplashDurationTimer"),
        ("MTBSplashAdManager", "notiFailToDisplayAdWithError:"),
        ("MTBSplashAdManager", "adView:didFailLoadingWithError:"),
        ("MTBSplashAdManager", "adView:didFinishLoadingUsingCache:"),
        ("MTBSplashAdManager", "adView:didFinishLoadingWithError:"),
        ("MTBSplashAdManager", "delegate:didCompleteLoadingWithData:"),
        ("MTBSplashAdManager", "notiSplashFinishLoaded"),
        ("MTBSplashAdManager", "splashAdViewDisplay"),
        ("GDTSmartSplashStateMachine", "splashAdFailToPresent:withError:"),
        # 关闭/退出类动作：Skip 它们会让广告关闭流程不执行，广告一直留在屏幕上（用户实测 adClose 反馈）
        ("SomeAdManager", "adClose"),
        ("SomeAdManager", "closeAd"),
        ("SomeAdManager", "dismissAd"),
        ("SomeAdManager", "onSplashAdClose"),
        ("GDTSplashAdAdapter", "splashAdClosed:"),
        ("BUSplashAd", "splashAdDidClose:closeType:"),
        ("GADBannerView", "adViewDidDismissScreen:"),
        ("SomeAdManager", "handleSkipVideo"),
        ("SomeAdManager", "skipAd"),
        ("MTBSplashAdManager", "skipSplashButtonClicked:"),
        ("SomeAdManager", "removeAdvertView"),
        ("SomeAdManager", "forceQuit"),
        ("NANativeTemplateView", "didClickCloseButton"),
    ]
    exit_crit_false = [
        # 信息流 delegate 数据分发拦截与词序 loadFail 均为实测 LOO 有效正例，绝不能误杀
        ("BUNativeAdsManager", "nativeAdsManagerDidFinishLoadAdnAd:nativeAd:error:"),
        ("BUNativeExpressAdManager", "nativeExpressAdViewWillPresentScreen:"),
        ("BUSplashAd", "splashAdLoadFail:error:"),
        ("CSJSplashView", "splashResourceLoadFailWithError:"),
        ("MTBSplashAdManager", "skipCountdown"),
        ("MTBSplashAdManager", "endCountdown"),
        ("MTBSplashAdManager", "startTimer"),
        ("MTBSplashAdManager", "invalidateTimer"),
        ("CQAdBaseAd", "loadSession"),
        # 「关于关闭状态的 getter / 配置」不是关闭动作本身，不得误杀
        ("CSJSplashView", "isClosed"),
        ("SomeAdManager", "showCloseBtn"),
        ("HQAdRequest", "checkShowWithCloseKey:CloseType:"),
        ("UCAdNormalView", "getCloseRightMargin"),
        ("RNGADBannerView", "setOnAdClosed:"),
        ("SomeAdManager", "addCloseBtnIfNeeded"),
    ]
    for cls, sel in exit_crit_true:
        check(im.is_exit_critical_callback(cls, sel) is True, f"自毁式退出回调未识别：{cls}.{sel}")
    for cls, sel in exit_crit_false:
        check(im.is_exit_critical_callback(cls, sel) is False, f"正常拦截/加载方法被误判为自毁回调：{cls}.{sel}")

    # setter 命名判定与「setter 只允许 SetArgument、禁止泛化 Skip」门禁
    for s_name in ("setIsShowPopviewAd:", "setDisplaySplash:", "setAdLoaded:", "setInterstitialPreLoad:"):
        check(im.is_setter_selector(s_name) is True, f"setter 命名未识别：{s_name}")
    for s_name in ("setupAd", "skipAd", "settings", "set", "adView:didFinishLoadingUsingCache:"):
        check(im.is_setter_selector(s_name) is False, f"非 setter 被误判为 setter：{s_name}")

    meitu_model = runtime_model(engine, "com.meitu.myxj")
    for cls, sel, enc in [
        ("MTBSplashAdManager", "notiFailToDisplayAdWithError:", "v24@0:8@16"),
        ("MTBSplashAdManager", "adView:didFailLoadingWithError:", "v32@0:8@16@24"),
        ("BaiduMobAdSTManager", "countdownFinish", "v16@0:8"),
        ("MTBSplashAdManager", "adView:didFinishLoadingUsingCache:", "v28@0:8@16B24"),
        ("MTBSplashAdManager", "adView:didFinishLoadingWithError:", "v24@0:8@16"),
        ("MTBSplashAdManager", "setIsShowPopviewAd:", "v20@0:8B16"),
        ("MTBTouTiaoSplashAdLoader", "setDisplaySplash:", "v24@0:8@16"),
        ("MTBBaiduSplashAdLoader", "setDisplaySplashView:", "v24@0:8@16"),
    ]:
        sug_t = im.evaluate_method(meitu_model, cls, sel, enc)
        check(sug_t is None or sug_t["action"] != im.ACT_SKIP,
              f"泛化推理仍对自毁式退出回调/setter 推荐 Skip：{cls}.{sel} -> {sug_t}")
    # setter 参数改写（SetArgument action=2）是合法配置拦截（如 LOO cleanGT 中的 setInterstitialPreLoad:），不得误杀
    sug_setarg = im.evaluate_method(meitu_model, "CSJSplashAd", "setAdShowEnabled:", "v20@0:8B16")
    check(sug_setarg is not None and sug_setarg["action"] == im.ACT_SET_ARG,
          f"setBoolArgSafe 参数改写被 setter Skip 门禁误杀：{sug_setarg}")
    # 精确 bundleHint 属已验证线索，豁免上述泛化门禁（构造一条精确 hint 验证仍生效）
    hint_pack_t = json.loads(json.dumps(engine))
    hb_t = hint_pack_t["intelligence"]["bundleHints"]
    hb_t["com.example.exit"] = {"c": {"MySplashManager": 1},
                                "m": [["MySplashManager", "countdownFinish", 0, 1, 0, None, 95, "test.hint"]]}
    hm_model_t = runtime_model(hint_pack_t, "com.example.exit")
    sug_hint_t = im.evaluate_method(hm_model_t, "MySplashManager", "countdownFinish", "v16@0:8")
    check(sug_hint_t is not None and sug_hint_t["sourceKind"] == "hint",
          "精确 bundleHint 的 Skip 被泛化自毁门禁误伤（应豁免）")

    lat_m_src = lat_m
    scout_m_src = (ROOT / "Patches/FLEXingGlobalAdScoutController.m").read_text(encoding="utf-8")
    ue_m = (ROOT / "Patches/FLEXingUnitEngine.m").read_text(encoding="utf-8")
    eng_m_txt = (ROOT / "Patches/FLEXingAdIntelligenceEngine.m").read_text(encoding="utf-8")
    check("FLEXingLaunchAdTerminatorHasVisibleLaunchObstruction" in lat_h and
          "FLEXingLaunchAdTerminatorSelectorIsExitCriticalCallback" in lat_h and
          "FLEXingLaunchAdTerminatorSelectorIsSetterName" in lat_h and
          "FLEXingLaunchAdTerminatorNotifyLaunchRuleTouched" in lat_h and
          "FLEXingLATInvokeTimerFinishMethods" in lat_m_src and
          "FLEXingLATInvokeTypedVoid" in lat_m_src and
          "FLEXingLATS1TriedMapRef" in lat_m_src and
          "FLEXingLATCollectLaunchSessionWindows" in lat_m_src and
          "FLEXingLATFindSessionAnchorView" in lat_m_src and
          "FLEXingLATCollectSingletonManagersForSeedClass" in lat_m_src and
          "FLEXingLATTrySingletonGettersOnClass" in lat_m_src and
          "FLEXingLATSplashManagerCandidateClasses" in lat_m_src and
          "objc_copyClassList" in lat_m_src and
          "FLEXingLATFindObstructionWindow" in lat_m_src and
          "FLEXingLATForceTeardownObstructionWindow" in lat_m_src and
          "FLEXingLATRuleExitTimerTick" in lat_m_src and
          "if (fired == 0) ended =" not in lat_m_src and
          "(ended == 0) ? FLEXingLATInvokeTimerFinishMethods" not in lat_m_src and
          lat_m_src.index("if (resetWindowEarly) return 31;") < lat_m_src.index('@"animat"') and
          'FLEXingLATCallVoid0Safe(appDelegate, @"handleLaunchSplashDidFinish");' in lat_m_src and
          '@"timerFinishCalls": @(gLATTimerFinishCalls)' in lat_m_src and
          '@"ruleExitEscalations": @(gLATRuleExitEscalations)' in lat_m_src,
          "LAT S1 多轮候选/S2T GCD 计时结束/规则收尾监视器/自动会话锚点未完整落地")
    check("gFLEXingRuleHandledYielding" in scout_m_src and
          "kFLEXingMaxRuleHandledAttempts" in scout_m_src and
          "FLEXingLaunchAdTerminatorHasVisibleLaunchObstruction" in scout_m_src and
          'FLEXingScoutYieldToRuleHandledLaunchAd(@"validate");\n        return YES;' not in scout_m_src and
          "adskip.rule.exhausted" in scout_m_src,
          "Scout 规则处置让路仍在未确认遮挡消失时谎报完成")
    check('FLEXingLaunchAdTerminatorSelectorIsExitCriticalCallback(rule.className, rule.selector)' in ue_m and
          'FLEXingLaunchAdTerminatorSelectorIsSetterName(rule.selector)' in ue_m and
          'FLEXingLaunchAdTerminatorNotifyLaunchRuleTouched(rule.className);' in ue_m and
          'rule.source == FLEXingRuleSourceLocal' in ue_m and
          '[rule.note hasPrefix:@"[全局广告探索]"]' in ue_m and
          '!rule.hasConditions' in ue_m, "UnitEngine 未接入存量 Scout 毒规则/setter 中和门禁或规则监视器唤醒")
    check('FLEXingLaunchAdTerminatorSelectorIsExitCriticalCallback(clsName, selector)' in eng_m_txt and
          'FLEXingLaunchAdTerminatorSelectorIsSetterName(selector)' in eng_m_txt and
          'matchedHint == nil && plan.action == FLEXingRuleActionSkip' in eng_m_txt and
          'is_exit_critical_callback(cls_name, sel) or is_setter_selector(sel)' in
          (ROOT / "tools/inference_mirror.py").read_text(encoding="utf-8") and
          'is_setter_selector(sel) and pat.get("strategy") == "skipVoid"' in
          (ROOT / "tools/inference_mirror.py").read_text(encoding="utf-8") and
          'isSetterName && [pat[@"strategy"] isEqualToString:@"skipVoid"]' in eng_m_txt,
          "推理引擎 ObjC 与 Python 镜像的泛化 Skip 出口门禁未同步接线")

    # ── 关闭/退出类动作保护（adClose 实测反馈举一反三）与空字典策略全链路接线 ──
    heur_m_src = (ROOT / "Patches/FLEXingAdControlHeuristics.m").read_text(encoding="utf-8")
    pack_m_src = (ROOT / "Shared/FLEXingPackManager.m").read_text(encoding="utf-8")
    mirror_src = (ROOT / "tools/inference_mirror.py").read_text(encoding="utf-8")
    check("FLEXingSelectorIsCloseOrExitAction" in lat_h and
          "FLEXingSelectorIsCloseOrExitAction" in lat_m_src and
          "FLEXingSelectorIsCloseOrExitAction(selector)) return YES;" in lat_m_src and
          "FLEXingSelectorIsCloseOrExitAction(selector)) return nil;" in eng_m_txt and
          "FLEXingSelectorIsCloseOrExitAction(selector)) return YES;" in heur_m_src and
          "FLEXingSelectorIsCloseOrExitAction(selector)) return nil;" in heur_m_src and
          "FLEXingSelectorIsCloseOrExitAction(selName)" in scout_m_src and
          "FLEXingLaunchAdTerminatorSelectorIsSetterName(selName)" in scout_m_src and
          "is_close_or_exit_action(sel)" in mirror_src and
          "def is_close_or_exit_action" in mirror_src,
          "关闭/退出类动作保护未在 LaunchAdTerminator / 推理引擎 / ADS 启发式 / Scout / Python 镜像全链路同步")
    check("returnEmptyDict" in eng_m_txt and "returnEmptyDict" in pack_m_src and
          "returnEmptyDict" in mirror_src and
          '"returnEmptyDict"' in (ROOT / "tools/build_smartpacks.py").read_text(encoding="utf-8"),
          "returnEmptyDict 策略未在引擎 / PackManager / 镜像 / 构建脚本同步（越狱取证信息应返回空字典而非 nil）")

    # ── 阶段六：返回 block 的 getter（@?）全链路门禁 ──────────────────────────────
    # 15:18 七猫分析包里 successCompletionBlock / showCheck / showEvent / willGetAdBlock /
    # callbackAdShowBlock 等 8 条规则被装在 @? 返回的 getter 上：ReturnValue 返回 nil / []，
    # 调用方执行 block() 直接 EXC_BAD_ACCESS 闪退。ObjC 推理、Python 镜像、类型编码层、
    # 规则校验层、UnitEngine 安装层必须全部拒绝。
    block_enc = "@?16@0:8"
    check(im.is_block_return(block_enc) is True and
          im.is_block_return("@16@0:8") is False and
          im.is_block_return("v16@0:8") is False,
          "is_block_return 判定错误")
    check(im.unsupported_encoding(block_enc) is True and
          im.unsupported_encoding("@16@0:8") is False,
          "镜像 unsupported_encoding 未拒绝返回 block 的方法")
    check(im.validate_plan((im.ACT_RETURN, im.VT_OBJECT, "nil", 1, True), "KSDrawAdView", block_enc) is False and
          im.validate_plan((im.ACT_RETURN, im.VT_JSON, "[]", 1, True), "KSDrawAdView", block_enc) is False and
          im.validate_plan((im.ACT_FILTER_ITEMS, im.VT_VOID, None, 1, True), "KSDrawAdView", block_enc) is False and
          im.validate_plan((im.ACT_SKIP, im.VT_VOID, None, 1, True), "KSDrawAdView", block_enc) is False and
          im.validate_plan((im.ACT_RETURN, im.VT_OBJECT, "nil", 1, True), "KSDrawAdView", "@16@0:8") is True,
          "返回 block 的签名门禁未覆盖 ReturnValue / FilterAdItems / Skip")
    block_pack = json.loads(json.dumps(engine))
    block_pack["intelligence"]["bundleHints"]["com.example.blockret"] = {
        "c": {"KSBlockGetterAd": 1},
        "m": [
            ["KSBlockGetterAd", "callbackAdShowBlock", 0, 0, 9, "[]", 95, "test.hint"],
            ["KSBlockGetterAd", "willGetAdBlock", 0, 0, 1, "nil", 95, "test.hint"],
        ],
    }
    block_model = runtime_model(block_pack, "com.example.blockret")
    for b_cls, b_sel in [("KSBlockGetterAd", "callbackAdShowBlock"),
                         ("KSBlockGetterAd", "willGetAdBlock")]:
        b_sug = im.evaluate_method(block_model, b_cls, b_sel, block_enc)
        check(b_sug is None, f"返回 block 的 getter 仍被推理出规则（精确线索也不例外）：{b_cls}.{b_sel} -> {b_sug}")
    te_m = (ROOT / "Patches/FLEXingTypeEncoding.m").read_text(encoding="utf-8")
    rm_m = (ROOT / "Patches/FLEXingRuleModel.m").read_text(encoding="utf-8")
    mirror_src = (ROOT / "tools/inference_mirror.py").read_text(encoding="utf-8")
    check("if (rtp[0] == '@' && rtp[1] == '?')" in te_m and
          '[tokens[0] isEqualToString:@"@?"]' in te_m and
          "FLEXingInferReturnIsBlock" in eng_m_txt and
          "if (FLEXingInferReturnIsBlock(enc)) return nil;" in eng_m_txt and
          "if (FLEXingInferReturnIsBlock(enc)) return NO;" in eng_m_txt and
          "def is_block_return(enc" in mirror_src and
          "if is_block_return(enc):\n        return None" in mirror_src and
          "if is_block_return(enc):\n        return False" in mirror_src and
          "if is_block_return(enc):\n        return True" in mirror_src,
          "返回 block 的方法未在类型编码/推理引擎/镜像三层同步拒绝")
    check("不支持返回 block 的方法（拦截返回 nil/空集合会让调用方调用 block 崩溃），请选其他方法" in rm_m and
          "不支持返回 block 的方法（拦截返回 nil/空集合会让调用方调用 block 时崩溃）" in te_m,
          "规则校验层未拦截返回 block 的方法")
    ps_m = (ROOT / "Shared/FLEXingPathSearch.m").read_text(encoding="utf-8")
    check("FLEXingRuleJSONString" in rm_m and
          "r.name               = FLEXingRuleJSONString(dict[kName]);" in rm_m and
          "r.note               = FLEXingRuleJSONString(dict[kNote]);" in rm_m and
          "r.className     = FLEXingRuleJSONString(dict[kClassName]);" in rm_m and
          "r.value         = FLEXingRuleJSONString(dict[kValue]);" in rm_m and
          "r.windowClass       = FLEXingRuleJSONString(dict[kWindowClass]);" in rm_m and
          "r.conditionKeyPath = FLEXingRuleJSONString(dict[kConditionKeyPath]);" in rm_m,
          "规则反序列化未把 JSON null 统一转成 nil（NSNull.length 搜索闪退回归）")
    check("if (![value isKindOfClass:NSString.class]) return;" in ps_m and
          "if (![path isKindOfClass:NSString.class] || path.length == 0) return @[];" in ps_m and
          "if (![query isKindOfClass:NSString.class] || query.length == 0) return @[];" in ps_m,
          "搜索层级构造未过滤非字符串字段（NSNull.length 搜索闪退回归）")
    # 网络规则搜索卡死 / 内存超限（EXC_RESOURCE 3072MB + 0x8badf00d）回归：
    # ① store 提供不拷贝规则对象的作用域列表与批量生效计数；
    # ② 子页预计算小写搜索文本、一次调用合并 query/hits 只刷一次表格；
    # ③ 父页每次按键只走网络分支，不再全量拷贝规则；header 高度改为直接测量，
    #    viewDidLayoutSubviews 不再对 tableHeaderView 调 systemLayoutSizeFittingSize。
    ns_store_h = (ROOT / "Shared/FLEXingNetworkRuleStore.h").read_text(encoding="utf-8")
    ns_store_m = (ROOT / "Shared/FLEXingNetworkRuleStore.m").read_text(encoding="utf-8")
    ns_child_m = (ROOT / "FLEXingManager/FLEXingAppNetworkRulesViewController.m").read_text(encoding="utf-8")
    ns_child_h = (ROOT / "FLEXingManager/FLEXingAppNetworkRulesViewController.h").read_text(encoding="utf-8")
    patch_list_m = (ROOT / "FLEXingManager/FLEXingPatchListViewController.m").read_text(encoding="utf-8")
    check("- (NSArray<NSString *> *)allScopedBundleIdentifiers;" in ns_store_h and
          "- (NSDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *)effectiveRuleCountsForBundles:" in ns_store_h and
          "- (NSArray<NSString *> *)allScopedBundleIdentifiers {" in ns_store_m and
          "- (NSDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *)effectiveRuleCountsForBundles:" in ns_store_m and
          "if (!sub.enabled) continue;" in ns_store_m and
          "[self _ensureLoadedLocked];" in ns_store_m,
          "网络规则 store 缺少轻量作用域列表 / 批量生效计数接口（搜索卡死回归）")
    check("- (void)applySearchQuery:(NSString *)searchQuery appSearchHits:(NSArray<NSDictionary *> *)appSearchHits;" in ns_child_h and
          "self.allRuleSearchTexts = [self searchTextsForRules:all];" in ns_child_m and
          "BOOL useCache = rules == self.allRules && self.allRuleSearchTexts.count == rules.count;" in ns_child_m and
          "if (!queryChanged && !hitsChanged) return;" in ns_child_m and
          "if (queryChanged && self.onCountsChanged) self.onCountsChanged();" in ns_child_m,
          "网络规则子页未合并搜索刷新 / 未预计算搜索文本（每次按键重复刷新回归）")
    # 「有规则」= 方法规则 ∪ 专属网络规则：任一存在即可进入测试台滚轮 / 首页已添加应用 / 应用选择「已选择」；
    # 全局网络规则（作用域为空 / * / all）不绑定具体 App，不得扩大范围把所有 App 都算进来。
    home_m = (ROOT / "FLEXingManager/FLEXingHomeViewController.m").read_text(encoding="utf-8")
    apps_m = (ROOT / "FLEXingManager/FLEXingAppsViewController.m").read_text(encoding="utf-8")
    loader_m = (ROOT / "FLEXingManager/FLEXingAppIconLoader.m").read_text(encoding="utf-8")
    check("for (NSString *scope in [networkStore allScopedBundleIdentifiers] ?: @[])" in patch_list_m and
          "for (NSString *bundleID in [[FLEXingNetworkRuleStore sharedStore] allScopedBundleIdentifiers] ?: @[])" in home_m and
          "[bundlesWithRules unionSet:self.scopedNetworkBundles];" in apps_m and
          "for (NSString *bundleID in [[FLEXingNetworkRuleStore sharedStore] allScopedBundleIdentifiers] ?: @[])" in loader_m and
          "name:FLEXingNetworkRuleStoreDidChangeNotification object:nil];" in loader_m,
          "只有网络规则的 App 未按「任一规则即可」进入测试台滚轮 / 首页 / 应用选择 / 图标缓存")
    # 应用加载已启用但没有任何方法规则 / 专属网络规则的 App：默认受全局网络规则影响，
    # 也必须进入测试台滚轮与搜索候选；启用集合变化（规则未变）时返回测试台要重建滚轮。
    cfg_h = (ROOT / "Shared/FLEXingConfig.h").read_text(encoding="utf-8")
    cfg_m = (ROOT / "Shared/FLEXingConfig.m").read_text(encoding="utf-8")
    check("NSArray<NSString *> *FLEXingEnabledBundleIdentifiers(void);" in cfg_h and
          "NSArray<NSString *> *FLEXingEnabledBundleIdentifiers(void) {" in cfg_m and
          "for (NSString *bundleID in FLEXingEnabledBundleIdentifiers() ?: @[])" in patch_list_m and
          "BOOL enabledBundlesChanged = !(self.lastBuiltEnabledBundleFingerprint == enabledFingerprint ||" in patch_list_m and
          "self.lastBuiltEnabledBundleFingerprint = [self _enabledBundleFingerprint];" in patch_list_m,
          "应用加载已启用但无规则的 App 未进入测试台滚轮 / 搜索（全局网络规则下搜不到回归）")
    check("[header systemLayoutSizeFittingSize:" not in patch_list_m and
          "- (CGFloat)headerHeightForWidth:(CGFloat)width" in patch_list_m and
          "- (void)updateHeaderHeightIfNeeded" in patch_list_m and
          "if (self.headerHeightUpdating) return;" in patch_list_m and
          "[self updateHeaderHeightIfNeeded];" in patch_list_m and
          "FLEXingPatchHeaderWheelHeight = 100.0;" in patch_list_m,
          "测试台 header 布局仍走 systemLayoutSizeFittingSize 全量拟合（网络规则搜索卡死回归）")
    check("if (self.displayMode == 1) {\n        // 网络规则模式下底层方法列表不渲染" in patch_list_m and
          "[self networkRuleCountsForBundles:matchedBundles]" in patch_list_m and
          "[self.networkRulesVC applySearchQuery:query appSearchHits:[hits copy]]" in patch_list_m and
          "NSArray<FLEXingNetworkRule *> *rules = [store displayRulesForBundle:bundleID] ?: @[];" not in patch_list_m and
          "self.networkRuleCacheRevision != revision" in patch_list_m,
          "测试台网络规则搜索仍按按键全量拷贝规则 / 未按 revision 缓存（搜索卡死回归）")
    # FLEX 面板刚打开的全局规则（如用户自加的 taobao.com）重启后自动关闭，而订阅规则正常：
    # ① 镜像导入不得用镜像里过期的 enabled 覆盖已存在的全局本地规则（面板对全局规则只写覆盖，
    #    镜像里的 enabled 只是上次读到的旧副本），专属规则只认属主自己最新镜像里的 enabled；
    # ② 镜像按时间从新到旧处理，覆盖表每个属主只取自己最新的镜像；
    # ③ 管理端任何写盘动作前先吸收比共享文件新的容器镜像，避免本次写盘生成更新 savedAt 把待导入镜像
    #    打成旧快照永久丢失；
    # ④ FLEX 面板批量启停写后逐条校验，不一致立刻重放一次并留诊断 trace。
    check("- (NSDictionary<NSString *, NSNumber *> *)_mergeLocalRulesLocked:(NSArray<FLEXingNetworkRule *> *)rules\n"
          "                                         preferIncomingEnabled:(BOOL)preferIncomingEnabled\n"
          "                                                    ownerBundle:(NSString *)ownerBundle;" in ns_store_m and
          "BOOL dedicatedToOwner = scope.length > 0 && ownerBundle.length > 0 &&" in ns_store_m and
          "if (preferIncomingEnabled && dedicatedToOwner) existing.enabled = incoming.enabled;" in ns_store_m,
          "镜像导入仍会用旧镜像的 enabled 覆盖全局本地规则 / 非属主专属规则（taobao.com 重启回关回归）")
    check("sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b)" in ns_store_m and
          "BOOL preferIncomingEnabled = [mirror[@\"newer\"] boolValue] && ownerNewest;" in ns_store_m and
          "[store _mergeLocalRulesLocked:rules\n                   preferIncomingEnabled:preferIncomingEnabled\n                              ownerBundle:owner];" in ns_store_m and
          "preferIncomingEnabled:preferIncomingEnabled ownerBundle:nil]" in ns_store_m,
          "镜像导入未按时间倒序取每个属主最新镜像 / 覆盖表可能取到旧镜像（开关被旧副本覆盖回归）")
    check("+ (void)absorbPendingMirrorsBeforeWrite {" in ns_store_m and
          "static BOOL gFLEXingNetImportInProgress = NO;" in ns_store_m and
          "if (gFLEXingNetImportInProgress) return;" in ns_store_m and
          "if (![self hasNewerPendingContainerMirror]) return;" in ns_store_m and
          "[self importPendingRulesFromContainers];" in ns_store_m and
          ns_store_m.count("[FLEXingNetworkRuleStore absorbPendingMirrorsBeforeWrite];") >= 12,
          "管理端写盘前未先吸收更新的容器镜像（写盘把 FLEX 面板改动打成旧快照永久丢失回归）")
    probe_m = (ROOT / "Patches/FLEXingNetworkProbe.m").read_text(encoding="utf-8")
    check('FLEXingTraceLaunch(@"netrules.batch"' in probe_m and
          'FLEXingTraceLaunch(@"netrules.batch.mismatch"' in probe_m and
          "- (NSArray<FLEXingNetworkRule *> *)rulesNotMatchingEnabled:(BOOL)enabled" in probe_m and
          "if ([store setRulesEnabled:enabled forRules:mismatched bundleID:self.bundleID error:&retryError])" in probe_m and
          "NSArray<FLEXingNetworkRule *> *mismatched = [self rulesNotMatchingEnabled:enabled from:targets];" in probe_m,
          "FLEX 面板批量启停缺少写后逐条校验 / 重放 / 不一致诊断（批量开关被旧快照压回回归）")
    # 3.10.7：FLEX 面板改动丢失的残余路径 —— 管理端写盘把共享文件 savedAt 刷得比待导入镜像还新时，
    # 旧逻辑把镜像整份当 stale 丢弃并删除；改为按「每属主镜像导入水位（mirrorImports）」判定待导入，
    # 并用镜像自带的 ownerBundle 兜底属主；同时启动重载写 netrules.store 诊断 trace。
    check("BOOL tableKnown = store.mirrorImportsKnown;" in ns_store_m and
          "BOOL pending = mirrorSavedAt > watermark + 0.0005;" in ns_store_m and
          "pending = mirrorSavedAt > sharedModified + 0.0005 || mirrorSavedAt + 600 >= sharedModified;" in ns_store_m and
          "if (mirrorSavedAt + 0.0005 < sharedModified) {" not in ns_store_m and
          "dict[@\"mirrorImports\"] = [self.mirrorImportStorage copy];" in ns_store_m and
          "mirrorImportsFound:&importsFound" in ns_store_m and
          "@\"mirrorImports\": [self.mirrorImportStorage mutableCopy]" in ns_store_m and
          "NSTimeInterval watermark = [store _mirrorWatermarkForOwner:owner];" in ns_store_m and
          "if (t > watermark + 0.0005) return YES;" in ns_store_m,
          "镜像导入未按属主水位判定待导入 / 管理端写盘后旧镜像被当 stale 丢弃（FLEX 面板改动永久丢失回归）")
    check("if (owner.length == 0) {\n            id ob = dict[@\"ownerBundle\"];" in ns_store_m and
          "NSString *ownerBundle = [[NSBundle mainBundle] bundleIdentifier] ?: @\"\";" in ns_store_m and
          "if (ownerBundle.length > 0) dict[@\"ownerBundle\"] = ownerBundle;" in ns_store_m,
          "容器镜像属主取不到时未用镜像自带 ownerBundle 兜底（覆盖表 / 专属启停被跳过回归）")
    ns_store_h = (ROOT / "Shared/FLEXingNetworkRuleStore.h").read_text(encoding="utf-8")
    net_runtime_m = (ROOT / "Patches/FLEXingNetworkFilterRuntime.m").read_text(encoding="utf-8")
    check("- (NSString *)diagnosticsTraceSummaryForBundle:(nullable NSString *)bundleID;" in ns_store_h and
          "- (NSString *)diagnosticsTraceSummaryForBundle:(NSString *)bundleID {" in ns_store_m and
          "localDetail=[%@]" in ns_store_m and
          "importsKnown=%d" in ns_store_m and
          'FLEXingTraceLaunch(@"netrules.store", [store diagnosticsTraceSummaryForBundle:bundleID]);' in net_runtime_m and
          'FLEXingTraceLaunch(@"netrules.import",' in ns_store_m,
          "启动重载缺少 netrules.store 状态诊断 trace（无法定位规则重启回关的具体原因）")
    check("BOOL returnsBlock = rtRaw && rtRaw[0] == '@' && rtRaw[1] == '?';" in ue_m and
          "返回 block 的方法（拦截返回 nil/空集合会让调用方调用 block 崩溃，已拦截安装）" in ue_m and
          "if (rt != '@' || blockReturn) return nil;" in ue_m and
          "retType[0] == '@' && retType[1] != '?'" in ue_m and
          "自动规则命中了系统框架类" in ue_m,
          "UnitEngine 未拦截返回 block 方法的规则安装 / FilterAdItems 未排除 @? / 系统框架类自动规则未中和")

    # ── 阶段六：备用启动跳过路径防崩溃加固 + 崩溃面包屑 ─────────────────────────
    check("gLATInFinishSplash" in lat_m_src and
          "gLATInForceTeardown" in lat_m_src and
          "((void (*)(id, SEL, id, id))objc_msgSend)(owner, sel, o0, nil)" in lat_m_src and
          '![selLow containsString:@"resetwindow"]) continue;' in lat_m_src and
          'FLEXingLATNote(@"launchterm.s1.call"' in lat_m_src and
          'FLEXingLATNote(@"launchterm.s2t.call"' in lat_m_src and
          'FLEXingLATNote(@"launchterm.s2.call"' in lat_m_src and
          'FLEXingLATNote(@"launchterm.ruleexit.call"' in lat_m_src and
          'if (img && strstr(img, "/System/Library/")) return;' in lat_m_src and
          'free((void *)img)' not in lat_m_src,
          "LAT 备用跳过收尾路径未加防重入/2 参回调收紧/调用前面包屑/系统类单例跳过")
    # 阶段六补丁：S1 不得把开屏视图当 SDK 内部对象塞进回调（七猫 splash_taskDidClose:isSkip: 崩溃）
    check("if (hasObjArg && !isDelegate && !isAppDelegate) continue;" in lat_m_src and
          "if (!isDelegate && !isAppDelegate &&\n"
          '                    ([selLow hasPrefix:@"on"] || [selLow containsString:@"did"] ||' in lat_m_src and
          '@"task", @"event", @"cache", @"expired", @"preload", @"download",' in lat_m_src and
          '只按优先级排进 owners，不登记为 delegate' in lat_m_src,
          "LAT S1 未收紧对象参数/内部回调形态调用（非 delegate 的 Manager 不应被塞开屏视图当参数）")
    # 阶段六补丁 3：黑屏加固 + 规则模式收尾提速
    # ① ForceTeardown 只在「除开屏窗口外另有已加载首页窗口」时隐藏/销毁开屏窗口，否则记 keep 保留；
    #    隐藏后 0.6s 复核仍无首页则恢复显示（ruleexit.restore），绝不卡黑屏（AI 采集 nodeCount==0）。
    # ② 规则把开屏广告本体 hidden 后外层壳仍盖在首页上：FindObstructionWindow 把「被规则隐藏的满屏
    #    开屏视图 + 下面已有首页窗口」也算遮挡，否则规则收尾监视器空转、只能等 App 原生计时（慢 ~2s）。
    # ③ 规则收尾监视器 0.2s 节拍、FinishSplash 0.28s 间隔、遮挡 3 拍（~0.6s）即升级强制收尾。
    check("static BOOL FLEXingLATAnyHomeContentVisibleExcluding(UIWindow *excluded) {" in lat_m_src and
          "static BOOL FLEXingLATAnyHomeContentVisible(void) {\n    return FLEXingLATAnyHomeContentVisibleExcluding(nil);\n}" in lat_m_src and
          'if ([selLow containsString:@"destroy"] && !FLEXingLATAnyHomeContentVisible()) continue;' in lat_m_src and
          "if (FLEXingLATAnyHomeContentVisibleExcluding(obsWin)) FLEXingLATCallVoid0Safe(owner, @\"destroySplashWindow\");" in lat_m_src and
          "BOOL homeReady = FLEXingLATAnyHomeContentVisibleExcluding(obsWin);" in lat_m_src and
          'FLEXingLATNote(@"launchterm.ruleexit.restore"' in lat_m_src and
          'FLEXingLATNote(@"launchterm.ruleexit.keep", @"home-not-ready");' in lat_m_src and
          "if (w && w.hidden && !FLEXingLATAnyHomeContentVisible()) {" in lat_m_src,
          "ForceTeardown 未加「另有首页窗口才隐藏/销毁 + 0.6s 复核恢复」黑屏安全闸")
    check("BOOL hiddenLaunchViewHit = NO;" in lat_m_src and
          "if (fullScreen && !FLEXingLATViewChainVisibleInWindow(v, w) &&\n                            FLEXingLaunchAdTerminatorViewHiddenByRule(v)) {" in lat_m_src and
          "otherHomeVisible = FLEXingLATAnyHomeContentVisibleExcluding(w);" in lat_m_src and
          "if (!shellHit && !visibleLaunchViewHit && !hiddenLaunchViewHit) continue;" in lat_m_src,
          "规则隐藏开屏视图后外层壳未被识别为遮挡（规则模式收尾监视器空转）")
    check("NSTimer *t = [NSTimer timerWithTimeInterval:0.2 repeats:YES block:^(NSTimer *timer) {" in lat_m_src and
          "if (nowUptime - gLATRuleExitLastRunAt >= 0.28) {" in lat_m_src and
          "if (gLATRuleExitBlockedTicks >= 3 && (nowUptime - gLATRuleExitLastEscalateAt) >= 0.9) {" in lat_m_src,
          "规则收尾监视器未提速（0.2s 节拍 / 0.28s FinishSplash / 3 拍升级）")
    # 阶段六补丁 4：取消安全模式 + 撤销 class_getImageName free（该指针归运行时所有，free 会闪退）
    # 补丁 5 同步清理：LaunchGuard 仅剩旧状态清理 + 稳定点记录，其余安全模式方法/枚举全部删除；
    # LaunchFlowSkipper 的冷却状态文件 / 变量 / 诊断字段整体删除；各模块不再引用安全模式。
    guard_m = (ROOT / "Patches/FLEXingLaunchGuard.m").read_text(encoding="utf-8")
    guard_h = (ROOT / "Patches/FLEXingLaunchGuard.h").read_text(encoding="utf-8")
    check("- (void)beginLaunchForBundle:(NSString *)bundleID {" in guard_m and
          "d[@\"safeMode\"] = @NO;" in guard_m and
          "d[@\"pending\"] = @YES;" in guard_m and
          "- (BOOL)isStableForBundle:(NSString *)bundleID {\n"
          "    NSDictionary *d = [self _loadForBundle:bundleID];\n"
          "    return ![d[@\"pending\"] boolValue];\n}" in guard_m and
          "shouldSkipAllRulesForBundle" not in guard_m and
          "FLEXingLaunchGuardState" not in guard_m and
          "FLEXingLaunchGuardState" not in guard_h and
          "shouldSkipAllRulesForBundle" not in guard_h and
          "exitSafeModeForBundle" not in guard_h and
          "ruleUUIDToDisableForBundle" not in guard_h and
          "recordMostRecentRuleUUID" not in guard_h,
          "LaunchGuard 安全模式废弃代码未清理干净（仍保留跳过/计数/枚举等死接口）")
    lfs_m = (ROOT / "Patches/FLEXingLaunchFlowSkipper.m").read_text(encoding="utf-8")
    check("gLFSCooldown" not in lfs_m and
          "gLFSDowngradeNote" not in lfs_m and
          "cooldownLastLaunch" not in lfs_m and
          "kLFSStateFileName" not in lfs_m and
          "FLEXingLaunchGuard" not in lfs_m and
          "FLEXingLFSApplyDowngradeCheckOnce" not in lfs_m and
          "FLEXingLFSMarkPendingOnce" not in lfs_m,
          "LaunchFlowSkipper 仍残留已废弃的自动冷却状态机 / 安全模式引用")
    for rel in ("Tweak.xm", "Patches/FLEXingAdConfigRewriter.m", "Patches/FLEXingRuleInstaller.m",
                "Patches/FLEXingAdVerification.m", "Patches/FLEXingLaunchFlowSkipper.m",
                "Patches/FLEXingNetworkFilterRuntime.m"):
        txt = (ROOT / rel).read_text(encoding="utf-8")
        check("shouldSkipAllRulesForBundle" not in txt,
              f"{rel} 仍引用已删除的安全模式跳过接口")
    check('FLEXingScoutHookedLabelSetText(id self, SEL cmd, id text) {\n    if (gOrigLabelSetText) ((void (*)(id, SEL, id))gOrigLabelSetText)(self, cmd, text);\n    if (!gFLEXingLaunchSkipArmed) return;\n    @try {' in scout_m_src and
          "FLEXingScoutDeferHookedView(UIView *view) {\n    if (!view || !FLEXingScoutHooksActive()) return;\n    // 钩子在 UILabel/UIButton/UIView 高频热路径上被调用" in scout_m_src and
          'FLEXingScoutHookedDidMoveToWindow(id self, SEL cmd) {\n    if (gOrigDidMoveToWindow) ((void (*)(id, SEL))gOrigDidMoveToWindow)(self, cmd);\n    if (!gFLEXingLaunchSkipArmed) return;\n    @try {' in scout_m_src,
          "Scout 事件钩子未包 @try 异常隔离（UIKit 热路径异常会直接崩宿主）")

    tweak_xm = (ROOT / "Tweak.xm").read_text(encoding="utf-8")
    check("FLEXingLaunchFlowSkipperShouldEnableForBundle(currentBundleIdentifier)" in tweak_xm,
          "Tweak.xm 早期开屏分支未接入 LaunchFlowSkipper 门禁")
    installer_m = (ROOT / "Patches/FLEXingRuleInstaller.m").read_text(encoding="utf-8")
    check("FLEXingLaunchFlowSkipperInstallForBundle(bundleID)" in installer_m and
          "FLEXingLaunchFlowSkipperTeardown();" in installer_m and
          "FLEXingLaunchFlowSkipperShouldEnableForBundle(bundleID)" in installer_m,
          "RuleInstaller 未接入 LaunchFlowSkipper 安装、调和、adskipOnly 与安全模式/卸载 teardown")
    check('FLEXingTraceLaunch(@"rules.store",' in installer_m and
          "launchRuleDiagnosticsLineForBundle:bundleID" in installer_m and
          "全部处于停用状态" in installer_m and
          "localRuleCountForBundle:" in installer_m and
          "- (NSString *)launchRuleDiagnosticsLineForBundle:(NSString *)bundleID {" in store_m and
          "- (NSUInteger)localRuleCountForBundle:(NSString *)bundleID {" in store_m and
          "stat(p.fileSystemRepresentation, &st)" in store_m,
          "启动 trace 未记录规则库自检（rules.store）或零启用规则摘要未区分「全部停用」")
    patch_list_m = (ROOT / "FLEXingManager/FLEXingPatchListViewController.m").read_text(encoding="utf-8")
    app_settings_m = (ROOT / "FLEXingManager/FLEXingAppSettingsViewController.m").read_text(encoding="utf-8")
    check("规则启停状态未写入规则文件" in patch_list_m and
          "规则启停状态未写入规则文件" in app_settings_m and
          "schedulePersistAfter:0.15\n                                              completion:" in patch_list_m,
          "管理端批量启停落盘失败仍静默（界面显示已启用、重启后读回旧文件变 0 条）")
    diag_m = (ROOT / "Patches/FLEXingAdDiagnostics.m").read_text(encoding="utf-8")
    check('@"launchFlowSkipper"' in diag_m and "FLEXingLaunchFlowSkipperDiagnostics()" in diag_m,
          "AdDiagnostics 未输出 launchFlowSkipper 诊断")
    app_set_m = (ROOT / "FLEXingManager/FLEXingAppSettingsViewController.m").read_text(encoding="utf-8")
    check("FLEXingPackHasLaunchFlowProfileForBundle" in app_set_m and "启动广告处理" in app_set_m,
          "AppSettingsViewController 未同步 launchFlow 默认开启状态与「启动广告处理」文案")

    installer_m = (ROOT / "Patches/FLEXingRuleInstaller.m").read_text(encoding="utf-8")
    check("[FLEXingPackRuntime startForBundle:bundleID];" in installer_m and "[FLEXingPackRuntime stop];" in installer_m,
          "RuleInstaller 未接入 PackRuntime start/stop")
    data_m = (ROOT / "FLEXingManager/FLEXingDataViewController.m").read_text(encoding="utf-8")
    check("FLEXingExternalImportKindSmartPack" in data_m and 'isEqualToString:@"packs"' in data_m,
          "DataViewController 缺少 packs 路由或 SmartPack 防误路由分流")

    # 推理引擎接入 ADS 与智能识别中心断言
    scout_m = (ROOT / "Patches/FLEXingGlobalAdScoutController.m").read_text(encoding="utf-8")
    check('import "FLEXingAdIntelligenceEngine.h"' in scout_m and
          "inferGlobalControlPointsForBundle:suggestionBundleID" in scout_m and
          "assessKeyElementForClassName" in scout_m, "ADS 未接入推理引擎的方法点或关键元素评估")
    check("inferenceConfidence >= 90.0" in scout_m, "ADS 默认勾选未利用高置信推理阈值")
    report_m = (ROOT / "Patches/FLEXingSmartReport.m").read_text(encoding="utf-8")
    check('import "FLEXingAdIntelligenceEngine.h"' in report_m and
          "enhanceMethodCandidates:merged" in report_m and "forView:view" in report_m and
          "assessKeyElementForClassName" in report_m, "SmartReport 未接入推理候选与关键元素标注")
    infer_m = (ROOT / "Patches/FLEXingAdIntelligenceEngine.m").read_text(encoding="utf-8")
    check("eligibleSelector:" in report_m and "controlEvidenceClasses" in report_m and
          "forSmartCenter:YES" in report_m and "candidate.requiresManualReview" in report_m and
          "a.requiresManualReview != b.requiresManualReview" in report_m and
          "a.requiresManualReview != b.requiresManualReview" in infer_m,
          "智能方法须保留明确广告语义的待确认候选，且在两次截断前优先保留有证据的方法")
    check("NSUInteger remainingReviewSlots = strongCandidateCount < 5 ? 5 - strongCandidateCount : 0;" in report_m and
          "candidate.priorityScore < 60" in report_m and "manualReview.count < 24" not in report_m and
          "FLEXingSmartIsSplashReviewSelector(selector)" in report_m and
          "FLEXingSmartIsSplashReviewSelector(candidate.selector)" in report_m,
          "智能识别只在有证据的方法不足五条时按评分补位，不在评分前截断待确认方法")
    check('hasDirectProfile' in report_m and 'FLEXingSmartHasLocalEvidence' in report_m and
          '|| [assess[@"hasProfile"] boolValue]' not in report_m and
          'node.hasRule || node.sdkName.length' not in report_m,
          "元素地图不能凭 SDK 前缀、已有规则或继承画像单独标为关键点")
    bridge_m = (ROOT / "Patches/FLEXingRuleBridge.m").read_text(encoding="utf-8")
    check("FLEXingRuleActionSkipAdInsertion" in bridge_m and 'rule.value = @"nil"' in bridge_m,
          "RuleBridge 未支持 SkipAdInsertion 或 Object nil 兜底")
    center_m = (ROOT / "Patches/FLEXingSmartCenterController.m").read_text(encoding="utf-8")
    check("inferenceConfidence" in center_m and "拦截广告插入" in center_m, "SmartCenter 未展示推理置信度与新动作")
    nav_m = (ROOT / "Shared/FLEXingNavigationController.m").read_text(encoding="utf-8")
    check("FLEXingToolbarNavigationController *nav = [[FLEXingToolbarNavigationController alloc] initWithRootViewController:center];" in bridge_m and
          "nav.disablesNavigationBarDismissSwipe = YES;\n    nav.modalPresentationStyle = UIModalPresentationFullScreen;" in bridge_m and
          "if (self.navigationBarDismissSwipe || self.disablesNavigationBarDismissSwipe) return;" in nav_m and
          "self.navigationItem.leftBarButtonItem" in center_m and
          "[self.navigationController dismissViewControllerAnimated:YES completion:nil];" in center_m,
          "智能识别中心须沿用 ADS 全屏导航、保留关闭按钮，不注册标题栏下滑")
    check('candidate.requiresManualReview ? @"待确认"' in center_m and
          '!c.requiresManualReview && c.inferenceConfidence >= 88.0' in bridge_m,
          "待确认方法须显示提示，且不得自动勾选")
    pvc_m = (ROOT / "FLEXingManager/FLEXingPackViewController.m").read_text(encoding="utf-8")
    check("isInferencePack = (intel.count > 0)" in pvc_m and "isInferencePack ? @" in pvc_m,
          "PackViewController 导入预览应以是否带 intelligence 决定自动开启推理")
    check("内置精选扩展包" not in pvc_m and "builtInItems" not in pvc_m and
          "一键安装内置智能增强包" not in pvc_m and
          "numberOfSectionsInTableView:(UITableView *)tableView { return 2; }" in pvc_m,
          "PackViewController 应移除独立「内置精选扩展包」分区与一键安装入口，内置包直接出现在已安装列表")
    check("FLEXingPackDetailViewController" not in pvc_m and "FLEXingPackAppPickerViewController" not in pvc_m and
          "installedSwitchChanged:" in pvc_m and
          "cell.selectionStyle = UITableViewCellSelectionStyleNone;" in pvc_m and
          "已安装扩展包只保留总开关，不进入详情子页" in pvc_m,
          "已安装扩展包列表必须移除详情子页/按 App 绑定入口，仅保留总开关")
    # 详情子页删除后遗留的 App 绑定文案与 App 名单字段必须同步清理
    check("按 App 方法线索" not in pvc_m and "涉及目标 App" not in pvc_m and
          "覆盖 %lu 个 App" not in pvc_m and "专属路径画像" not in pvc_m and
          "知识全局通用：不绑定任何 App" in pvc_m and
          "方法线索 %lu 条（来自 %lu 个 App 案例，全局复用）" in pvc_m and
          "画像/线索覆盖的 App 案例：%lu 个（仅作参考来源，不按 App 绑定）" in pvc_m and
          "线索 %lu 条（%lu 个 App 案例）" in pvc_m,
          "扩展包页/导入预览仍残留详情子页时代的按 App 文案（按 App 方法线索 / 涉及目标 App / 覆盖 N 个 App）")
    pm_src_clean = (ROOT / "Shared/FLEXingPackManager.m").read_text(encoding="utf-8")
    pm_hdr_clean = (ROOT / "Shared/FLEXingPackManager.h").read_text(encoding="utf-8")
    check('s[@"targetBundles"]' not in pm_src_clean and 'hasJailbreak' not in pm_src_clean and
          "targetBundlesForPackID" not in pm_src_clean and "targetBundlesForPackID" not in pm_hdr_clean and
          "setPackEnabled:(BOOL)enabled forBundleID:" not in pm_src_clean and
          "clearBundleOverrideForPackID" not in pm_src_clean and
          "bindJailbreakPackToBundles" not in pm_src_clean and
          "unbindJailbreakPackFromBundles" not in pm_src_clean and
          '@"bundleOverrides", @"jailbreakBindings"' not in pm_src_clean and
          "targetBundles" not in pm_hdr_clean,
          "PackManager 摘要/接口仍暴露已移除详情子页的 App 名单（targetBundles）或按 App 覆盖写入口")
    check("兼容读取旧索引残留的 bundleOverrides" in pm_hdr_clean and
          "isPackEnabled:(NSString *)packID forBundle:(NSString *)bundleID" in pm_src_clean,
          "PackManager 应保留旧索引 bundleOverrides 只读兼容（升级后残留状态不影响老包）")
    appdel_legacy = (ROOT / "FLEXingManager/FLEXingAppDelegate.m").read_text(encoding="utf-8")
    check('@"ad-intel-engine-cn", @"jailbreak-bypass-generic", @"jailbreak-bypass-abc"' in appdel_legacy and
          "uninstallPackWithID:legacyID" in appdel_legacy, "自动同步未清理被合并取代的旧拆分内置包")

    eng_m = (ROOT / "Patches/FLEXingAdIntelligenceEngine.m").read_text(encoding="utf-8")
    check("FLEXingInferHardBlocked" in eng_m and "class_copyMethodList" in eng_m and
          "class_getSuperclass" in eng_m and "[probe validationError]" in eng_m and
          "unsupportedReasonForTypeEncoding" in eng_m, "推理引擎缺少硬黑名单/安全反射/规则预检")
    check("class_getInstanceMethod(" not in eng_m and "class_getClassMethod(" not in eng_m,
          "推理引擎禁止调用会触发 resolveInstanceMethod 的类方法查询 API")
    check("isSubclassOfClass:" not in eng_m, "推理引擎不得向宿主自定义 Class 发送 isSubclassOfClass:（触发 +initialize）")
    check("FLEXingInferApplyFeedback(confidence, &evidence, fb)" in eng_m and
          "matchedHint == nil && confidence < 62" in eng_m,
          "泛化候选必须先应用运行期反馈并过滤低置信候选")
    report_tail = (ROOT / "Patches/FLEXingSmartReport.m").read_text(encoding="utf-8")
    enhance_block = report_tail.partition("FLEXingAdIntelligenceEngine enhanceMethodCandidates")[2].partition("[merged sortUsingComparator")[0]
    check("candidate.priorityScore" in report_tail and "priorityScore" in enhance_block and
          "inferenceConfidence" in enhance_block,
          "扩展包融合后仍需按当前关联、可控与推理证据计算排序分数")
    launch_term = (ROOT / "Patches/FLEXingLaunchAdTerminator.m").read_text(encoding="utf-8")
    install_entry = launch_term.partition("static FLEXingLATEntryResult FLEXingLATInstallEntry")[2].partition("#pragma mark")[0]
    for branch in ("!host) return FLEXingLATEntryClassMissing", "!m) return FLEXingLATEntryMethodMissing",
                   "!imp) return FLEXingLATEntryUnsupportedSignature", "!orig) return FLEXingLATEntryInstallFailed",
                   "containsObject:key]) return FLEXingLATEntryAlreadyInstalled"):
        check(branch in install_entry, f"开屏入口诊断缺少安装分支分类：{branch}")
    check('FLEXingLATNote(@"launchterm.s0.pending"' in launch_term and
          'FLEXingLATNote(@"launchterm.s0.retry"' in launch_term and
          launch_term.count("FLEXingLATPendingSummary(counts, samples)") == 2 and
          "examples.count < 2" in launch_term and "仍缺" not in launch_term,
          "首轮和重试必须输出分类统计，并限制每类代表项数量")
    network_probe = (ROOT / "Patches/FLEXingNetworkProbe.m").read_text(encoding="utf-8")
    network_runtime = (ROOT / "Patches/FLEXingNetworkFilterRuntime.m").read_text(encoding="utf-8")
    check("beginStartupCapture" in network_probe and
          "startForBundle" in network_runtime and "beginStartupCapture" in network_runtime,
          "授权启动时必须启动有界的内存网络快照，不应等用户打开 Net 页面")
    config_flow = (ROOT / "Patches/FLEXingDataFlowAnalyzer.m").read_text(encoding="utf-8")
    config_header = (ROOT / "Patches/FLEXingDataFlowAnalyzer.h").read_text(encoding="utf-8")
    config_hook = (ROOT / "Patches/FLEXingAdConfigRewriter.m").read_text(encoding="utf-8")
    check("FLEXingDataFlowObserveConfigTree(NSString * _Nullable bundleID" in config_header and
          "FLEXingDataFlowObserveConfigTree(gFLEXingAdRewriteBundleID" in config_hook and
          "gDFConfigByBundle" in config_flow and "(void)bundleID;" not in
              config_flow.partition("FLEXingDataFlowConfigSnapshotForBundle")[2].partition("#pragma mark - Cell")[0],
          "配置 JSON 观察和快照必须按目標 bundle 隔离")
    check("FLEXingDFConfigIsSubscriptionEntry" in config_flow and
          "subscriptions" in config_flow and "uuid" in config_flow and "url" in config_flow,
          "订阅结构中的 enabled/UUID/URL 不得产生广告配置候选")
    check("startupCaptureActive" in network_probe and "dispatch_source_set_timer" in network_probe and
          "20 * NSEC_PER_SEC" in network_probe and "sawStartup" in network_probe and
          "beginStartupCapture" in network_runtime and "entry.sawStartup" in network_probe and
          "entry.startupCount += 1" in network_probe and "entry.startupLastSource = source" in network_probe and
          "entry.realtimeCount += 1" in network_probe and "entry.realtimeCount > 0" in
              (ROOT / "Patches/FLEXingNetworkMonitorController.m").read_text(encoding="utf-8") and
          "if (entry.sawStartup) [startup addObject:entry];" in
              (ROOT / "Patches/FLEXingNetworkMonitorController.m").read_text(encoding="utf-8"),
          "启动网络活动必须与实时观测来源分开标记且仅保存在内存")
    smart_report = (ROOT / "Patches/FLEXingSmartReport.m").read_text(encoding="utf-8")
    check("candidate.priorityScore = MIN(100, base + evidence + effect + control);" in smart_report and
          "FLEXingAdIntelligenceEngine enhanceMethodCandidates" in smart_report,
          "智能报告候选必须融合当前视图关联证据与扩展包推理")
    # v2.1 能力接线：结构证据（父类/ivar/签名引用）、dyld 镜像过滤、规则检查反馈闭环、tokensNot
    check("FLEXingInferStructuralContext" in eng_m and "class_copyIvarList" in eng_m and
          "objc_copyClassNamesForImage" in eng_m and "_dyld_image_count" in eng_m and
          "FLEXingInferAuditFeedback" in eng_m and "FLEXingRuleAudit snapshotForBundle" in eng_m and
          'pat[@"tokensNot"]' in eng_m,
          "推理引擎缺少 v2.1 结构证据 / 镜像过滤 / 反馈闭环 / tokensNot 接线")
    check('@"tokensNot": tokensNot' in pm_m, "PackManager 未解析 methodPatterns.tokensNot")
    check('@"tokensNot": tokensNot' in pm_m, "PackManager 未解析 methodPatterns.tokensNot")
    check("bundleID.lowercaseString" in pm_m and "caseInsensitiveCompare:bundleID" in pm_m and "hintKeys" in pm_m,
          "PackManager _knowledgeForBundle: 缺少 bundleHints 小写/忽略大小写回退兼容")
    for token in ("FLEXingInferFeedSourceClassGate", "FLEXingInferIsFeedSourceSelector", "实战先验直通",
                  "信息流源头推理", "baseClassMap", "广告基类上溯", "扩展包基类源头推理", "mc.className = ownerName"):
        check(token in eng_m, f"推理引擎缺少 v2.3 信息流源头/基类因果推理实现：{token}")
    mirror_src = (HERE / "inference_mirror.py").read_text(encoding="utf-8")
    check("BAD_PREFIXES_V21" in mirror_src and "feedback_from_verdicts" in mirror_src and
          "tokensNot" in mirror_src and "referencedClasses" in mirror_src,
          "推理镜像缺少 v2.1 门禁 / 反馈 / tokensNot / 结构上下文对齐")

    mk = (ROOT / "Makefile").read_text(encoding="utf-8")
    check(mk.count("Shared/FLEXingPackManager.m") == 2 and "FLEXingManager/FLEXingPackViewController.m" in mk,
          "Makefile 未在两个编译集中加入 PackManager / PackViewController")
    check(mk.count("Patches/FLEXingAdIntelligenceEngine.m") == 1,
          "Makefile 应只在 Tweak（宿主注入侧）编译集中加入 AdIntelligenceEngine.m 一次")
    # 免手动导入链路：Makefile 显式落 SmartPacks + postinst 预置共享索引 + Manager 启动自动对齐
    check("FLEXingManager.app/SmartPacks" in mk and "__BUILTIN_PACK_VERSION__" in mk,
          "Makefile 必须在打包前显式复制内置 SmartPacks 并向 postinst 注入包版本")
    appdel_m = (ROOT / "FLEXingManager/FLEXingAppDelegate.m").read_text(encoding="utf-8")
    check("FLEXingManagerAutoSyncBuiltInPacks" in appdel_m and "builtInPacks" in appdel_m and
          "installPackData:data enableImmediately:hasIntelligence" in appdel_m,
          "FLEXingAppDelegate 未接入内置包后台自动安装/升级")
    check("unified" in appdel_m and "uninstallPackWithID:legacyID" in appdel_m,
          "AppDelegate 自动同步未清理旧拆分内置包")

    postinst_src = (ROOT / "postinst").read_text(encoding="utf-8")
    check("flexing-smart-pack-cn" in postinst_src and "0.0.0-seeded" in postinst_src,
          "postinst 未预置内置整合包到共享 Preferences")
    import shutil
    syn = subprocess.run(["bash", "-n", str(ROOT / "postinst")], capture_output=True, text=True)
    check(syn.returncode == 0, f"postinst shell 语法检查失败：{syn.stderr}")
    # 在沙箱工作区内模拟 postinst 全新安装预置段（改写 PREF_DIRS 与日志/权限命令，验证产出的 JSON 合法）
    with tempfile.TemporaryDirectory(dir=str(ROOT / "Packs"), prefix=".postinst_test_") as td:
        td_p = Path(td)
        app_dir = td_p / "FLEXingManager.app"
        (app_dir / "SmartPacks").mkdir(parents=True)
        shutil.copy2(ROOT / "FLEXingManager/Resources/SmartPacks/flexing-smart-pack-cn.fxpack",
                     app_dir / "SmartPacks/flexing-smart-pack-cn.fxpack")
        p1, p2 = td_p / "pref1", td_p / "pref2"
        p1s, p2s = str(p1).replace("\\", "/"), str(p2).replace("\\", "/")
        inner = postinst_src.split("if [ -n \"$PACK_SRC\" ]; then\n", 1)[1].split("\nelse\n    log \"built-in flexing-smart-pack-cn", 1)[0]
        inner = re.sub(r"PREF_DIRS=[^\n]+\n(?:    if \[ -n \"\$JBROOT\" \]; then\n        PREF_DIRS=[^\n]+\n    fi\n)?",
                       f'PREF_DIRS="{p1s} {p2s}"\n', inner, count=1)
        harness = (
            "set +e\n"
            "log() { :; }\n"
            f'PACK_SRC="{str(app_dir / "SmartPacks/flexing-smart-pack-cn.fxpack").replace(chr(92), "/")}"\n'
            + inner + "\n"
        )
        r = subprocess.run(["bash", "-c", harness], capture_output=True, text=True)
        check(r.returncode == 0, f"postinst 预置模拟执行失败：{r.stderr}")
        idx_files = list(p1.glob("com.github.devnoname120.flexing.packs.json"))
        check(len(idx_files) == 1 and (p2 / "com.github.devnoname120.flexing.packs.json").exists(),
              "postinst 模拟未在全部候选目录生成索引")
        idx_obj = json.loads(idx_files[0].read_text(encoding="utf-8"))
        entry = idx_obj["packs"].get("flexing-smart-pack-cn") or {}
        check(entry.get("enabled") is True and entry.get("version") == "0.0.0-seeded" and
              (p1 / "com.github.devnoname120.flexing.pack.flexing-smart-pack-cn.fxpack").exists(),
              "postinst 预置索引 entry 或 payload 不符合预期")

    raw_lines = [re.sub(r"#.*$", "", ln) for ln in mk.replace("\r\n", "\n").split("\n")]
    logical_lines: list[str] = []
    buf = ""
    for ln in raw_lines:
        stripped = ln.rstrip()
        if stripped.endswith("\\"):
            buf += stripped[:-1] + " "
        else:
            logical_lines.append(buf + ln)
            buf = ""
    target_vars = {"$(TWEAK_NAME)_FILES", "FLEXingManager_FILES"}
    sources_in_lists: list[str] = []
    sources_by_var: dict[str, list[str]] = {k: [] for k in target_vars}
    for line in logical_lines:
        m_start = re.match(r"^([^\s=+]+)\s*(?:\+=|=)\s*(.*)$", line)
        if m_start and m_start.group(1) in target_vars:
            for tok in m_start.group(2).split():
                if tok.endswith((".m", ".mm", ".xm")) and not tok.startswith("$"):
                    sources_in_lists.append(tok)
                    sources_by_var[m_start.group(1)].append(tok)
    check(sources_by_var["$(TWEAK_NAME)_FILES"].count("Patches/FLEXingLaunchFlowSkipper.m") == 1 and
          "Patches/FLEXingLaunchFlowSkipper.m" not in sources_by_var["FLEXingManager_FILES"],
          "LaunchFlowSkipper.m 必须只在 TWEAK 编译集出现 1 次，不进管理端编译集")
    missing_sources = sorted({t for t in sources_in_lists if not (ROOT / t).exists()})
    check(len(sources_in_lists) > 50, f"Makefile 源文件列表解析异常（只匹配到 {len(sources_in_lists)} 个源文件）")
    check(not missing_sources, f"Makefile 引用了不存在的源文件：{missing_sources}")

    assert_detail_and_icon_safety()
    objc_files = [
        "FLEXingManager/FLEXingAppIconLoader.h",
        "FLEXingManager/FLEXingAppIconLoader.m",
        "FLEXingManager/FLEXingAppDelegate.m",
        "FLEXingManager/FLEXingHomeViewController.m",
        "FLEXingManager/FLEXingAppsViewController.m",
        "FLEXingManager/FLEXingPatchListViewController.m",
        "Shared/FLEXingPackManager.h",
        "Shared/FLEXingPackManager.m",
        "FLEXingManager/FLEXingPackViewController.h",
        "FLEXingManager/FLEXingPackViewController.m",
        "FLEXingManager/FLEXingDataViewController.m",
        "Patches/FLEXingRuleStore.m",
        "Shared/FLEXingNetworkRuleStore.m",
        "Patches/FLEXingAdSDKPresets.m",
        "Patches/FLEXingAdLoadSpecs.h",
        "Patches/FLEXingAdLoadSpecs.m",
        "Patches/FLEXingElementPriors.m",
        "Patches/FLEXingGlobalAdScoutController.m",
        "Patches/FLEXingUnitEngine.m",
        "Patches/FLEXingLaunchAdTerminator.m",
        "Patches/FLEXingRuleInstaller.m",
        "Patches/FLEXingAdControlHeuristics.h",
        "Patches/FLEXingMethodAnalyzer.h",
        "Patches/FLEXingAdIntelligenceEngine.h",
        "Patches/FLEXingAdIntelligenceEngine.m",
        "Patches/FLEXingSmartReport.m",
        "Patches/FLEXingSmartCenterController.m",
        "Patches/FLEXingRuleBridge.m",
        "Patches/FLEXingLaunchFlowSkipper.h",
        "Patches/FLEXingLaunchFlowSkipper.m",
        "Patches/FLEXingAdDiagnostics.m",
        "FLEXingManager/FLEXingAppSettingsViewController.m",
        "Patches/FLEXingHookRegistry.h",
        "Patches/FLEXingHookRegistry.m",
        "Patches/FLEXingForwardEngine.m",
        "Patches/FLEXingTypeEncoding.h",
        "Patches/FLEXingTypeEncoding.m",
        "Patches/FLEXingAdConfigRewriter.m",
        "Shared/FLEXingConfig.m",
        "Shared/FLEXingImportInbox.h",
        "Shared/FLEXingImportInbox.m",
        "FLEXingManager/FLEXingImportClassifier.h",
        "FLEXingManager/FLEXingImportClassifier.m",
        "FLEXingManager/FLEXingImportPresenter.h",
        "FLEXingManager/FLEXingImportPresenter.m",
        "FLEXingManager/FLEXingImportCoordinator.h",
        "FLEXingManager/FLEXingImportCoordinator.m",
        "FLEXingManager/FLEXingImportPreviewViewController.h",
        "FLEXingManager/FLEXingImportPreviewViewController.m",
    ]
    for rel in objc_files:
        p = ROOT / rel
        assert_balanced(p)
        assert_no_bad_nested_message(p)
        assert_no_primitive_generics(p)
        assert_no_immutable_sort(p)
        assert_no_undeclared_runtime_functions(p)
        assert_no_free_of_runtime_owned_strings(p)
        for imp in re.findall(r'#import\s+"([^"]+)"', p.read_text(encoding="utf-8")):
            local_target = (p.parent / imp).resolve()
            root_target = (ROOT / imp).resolve()
            if not local_target.exists() and not root_target.exists() and "/" in imp:
                check(False, f"{rel}: 找不到 #import \"{imp}\"")

    # ── 百度网盘冷启动闪退审计回归（继承 Method 跨类污染 / 签名错配 / SetArgument 类型混淆 / JSON 热路径读盘）──
    hr_h = (ROOT / "Patches/FLEXingHookRegistry.h").read_text(encoding="utf-8")
    hr_m = (ROOT / "Patches/FLEXingHookRegistry.m").read_text(encoding="utf-8")
    fe_m = (ROOT / "Patches/FLEXingForwardEngine.m").read_text(encoding="utf-8")
    te_m = (ROOT / "Patches/FLEXingTypeEncoding.m").read_text(encoding="utf-8")
    ac_m = (ROOT / "Patches/FLEXingAdConfigRewriter.m").read_text(encoding="utf-8")
    cfg_m = (ROOT / "Shared/FLEXingConfig.m").read_text(encoding="utf-8")

    check("FLEXingHookRegistryEnsureOwnMethod(" in hr_h,
          "HookRegistry 头文件缺少 FLEXingHookRegistryEnsureOwnMethod 声明")
    install_idx = hr_m.find("IMP FLEXingHookRegistryInstall(Method method, Class cls, SEL sel")
    restore_idx = hr_m.find("BOOL FLEXingHookRegistryRestore(", install_idx)
    install_body = hr_m[install_idx:restore_idx] if install_idx != -1 and restore_idx != -1 else ""
    own_pos = install_body.find("method = FLEXingHookRegistryEnsureOwnMethod(cls, sel, method);")
    setimp_pos = install_body.find("method_setImplementation(method, hookIMP);")
    check(own_pos != -1 and setimp_pos != -1 and own_pos < setimp_pos and
          "chainedMethod != method" in install_body and "class_addMethod(cls, sel, imp, types)" in hr_m,
          "HookRegistryInstall 必须在改写 IMP 前落地本类 Method，且拒绝同 key 跨 Method 串链")

    check("method = FLEXingHookRegistryEnsureOwnMethod(lookupClass, sel, method);" in ue_m and
          "FLEXingRuleTokensMatchRuntime" in ue_m and
          "method_getNumberOfArguments(method)" in ue_m and
          "record.installedMethod = method;" in ue_m and
          "method_getImplementation(record.installedMethod) != record.installedHookIMP" in ue_m and
          "method_setImplementation(m, record.originalIMP)" not in ue_m,
          "UnitEngine 未使用本类 Method 安装/精确还原，或运行时签名校验仍只比对返回类型首字符")

    check("if ([argType1Token isEqualToString:@\"@?\"]) return nil;" in ue_m and
          "FLEXingSetArgumentObjectValueAllowed" in ue_m and
          "typedInstallUnsupportedReasonForTypeEncoding" in ue_m,
          "UnitEngine SetArgument 未拦截 Block(@?) 或特定模型类参数")

    check("method = FLEXingHookRegistryEnsureOwnMethod(lookupClass, sel, method);" in fe_m and
          "不能把字符串字面量当模型传入" in fe_m,
          "ForwardEngine 未在 _objc_msgForward 前落地本类 Method，或缺少 Block/特定模型参数保护")
    check("typedInstallUnsupportedReasonForTypeEncoding" in te_m and
          "for (NSInteger i = (NSInteger)FLEXingAIReturnTypeLength(enc); enc[i] != '\\0'; i++)" in te_m,
          "TypeEncoding 缺少安装期严格 typed 校验，或公共推荐方法被改动破坏 Python 镜像契约")

    check("st_mtimespec.tv_nsec" in cfg_m and "hasCachedStat" in cfg_m and
          "propertyListWithData:data" in cfg_m and
          "FLEXingLoadPreferences(void)" in cfg_m,
          "FLEXingLoadPreferences 缺少基于 stat 的缓存，JSON Hook 热路径仍会每次全量解析 plist")
    check("gFLEXingInsideJSONHook" in ac_m and "@finally" in ac_m and
          "FLEXingAdCompatibleReplacement" in ac_m and
          "id replacement = FLEXingAdCompatibleReplacement(value, FLEXingAdReplacementForEntry(entry));" in ac_m,
          "JSON 配置改写缺少线程局部防重入或原值/替换值类型一致性保护")

    # ── 3.9.0 补丁 6：L1 签名校验 off-by-one 修复 + 摇一摇 / 传感器互动广告识别与可选屏蔽 ──
    check("(NSUInteger)method_getNumberOfArguments(method) + 1 != runtimeTokens.count" in ue_m and
          "method_getNumberOfArguments(method) != (int)[FLEXingTypeEncoding typeTokensForTypeEncoding:cur].count" not in ue_m,
          "UnitEngine 运行时签名校验仍把 method_getNumberOfArguments 与 token 数直接相等比较"
          "（前者含 self/_cmd 不含返回类型，后者含返回类型，恒差 1，所有 L1 规则会误报 signatureMismatch）")

    ms_h = (ROOT / "Patches/FLEXingMotionAdShield.h").read_text(encoding="utf-8")
    ms_m = (ROOT / "Patches/FLEXingMotionAdShield.m").read_text(encoding="utf-8")
    heur_h = (ROOT / "Patches/FLEXingAdControlHeuristics.h").read_text(encoding="utf-8")
    heur_m = (ROOT / "Patches/FLEXingAdControlHeuristics.m").read_text(encoding="utf-8")
    appcfg_h = (ROOT / "Shared/FLEXingAppConfig.h").read_text(encoding="utf-8")
    appcfg_m = (ROOT / "Shared/FLEXingAppConfig.m").read_text(encoding="utf-8")
    installer_m = (ROOT / "Patches/FLEXingRuleInstaller.m").read_text(encoding="utf-8")
    ai_ctx_m = (ROOT / "Patches/FLEXingAIContextBuilder.m").read_text(encoding="utf-8")
    ai_spec_m = (ROOT / "Patches/FLEXingAIRuleSpec.m").read_text(encoding="utf-8")
    scout_m = (ROOT / "Patches/FLEXingGlobalAdScoutController.m").read_text(encoding="utf-8")
    settings_m = (ROOT / "FLEXingManager/FLEXingAppSettingsViewController.m").read_text(encoding="utf-8")
    mk_m = (ROOT / "Makefile").read_text(encoding="utf-8")

    # ADS 的普通全局扫描：使用实际源码词表跑正反样本，并核对过滤发生在截断之前。
    precision = re.search(r"static BOOL FLEXingADSGlobalSelectorEligible\(.*?\n\}", heur_m, re.S)
    precision_src = precision[0] if precision else ""

    def ads_terms(name):
        match = re.search(rf"\b{name} = @\[(.*?)\];", precision_src, re.S)
        return set(re.findall(r'@"([a-z]+)"', match[1])) if match else set()

    def ads_global_selector(selector, conditional_insertion=False):
        head = im.infer_token_list(selector.split(":", 1)[0])
        return bool(head and head[0] not in ads_terms("callbackPrefixes") and
                    not (set(head) & ads_terms("noise")) and
                    (conditional_insertion or set(head) & ads_terms("adTerms")))

    for selector in ("trackAdView:", "logAdRequest:", "reportAdImpression:", "monitorAdView:",
                     "adViewDidLoad:", "onAdLoaded:", "onAdReady:", "setupViews", "numberOfRowsInSection:",
                     "showLoadingView", "refreshRecommend", "updateAddress:"):
        check(not ads_global_selector(selector), f"ADS 全局方法误报：{selector}")
    control_match = re.search(r"\+ \(BOOL\)selectorLooksLikeAdControl:.*?\n\}", heur_m, re.S)
    existing_control_hints = re.findall(r'@"([a-z:]+)"', control_match[0]) if control_match else []
    for selector in ("requestAdWithCompletion:", "shouldShowAd", "loadAdWithNativeRequest:", "showAdView:",
                     "loadAdOnDemand", "setAdSlot:", "adList"):
        check(ads_global_selector(selector) and any(h in selector.lower() for h in existing_control_hints),
              f"ADS 全局方法漏报：{selector}")
    check(ads_global_selector("appendItems:", conditional_insertion=True) and
          ads_global_selector("insertAdItem:", conditional_insertion=True) and
          not ads_global_selector("appendAdImpression:", conditional_insertion=True),
          "ADS 条件式插入应保留数据入口，排除插入埋点记录的方法")

    for entry, mode in (("_suggestionsForClass:", "NO"), ("_insertionSuggestionsForClass:", "YES")):
        gate = f"if (adsGlobal && !FLEXingADSGlobalSelectorEligible(selector, {mode})) continue;"
        start = heur_m.find(f"*){entry}")
        body = heur_m[start:heur_m.find("\n}", start)] if start >= 0 else ""
        check(gate in body and body.find(gate) < body.find("[result addObject:s]"),
              f"ADS {entry} 未在类内配额前过滤弱候选")
    global_scan = heur_m.split("scanGlobalControlSuggestionsWithLimit:", 1)[1].split("free(classes);", 1)[0]
    check("maxCount:3 adsGlobal:adsGlobal" in global_scan and
          "maxCount:2 adsGlobal:adsGlobal" in global_scan and
          "!FLEXingClassNameLooksLikeLaunch(className)" in global_scan,
          "ADS 未分别接入普通方法/条件式插入过滤，或误改开屏链路")

    metadata = re.search(r"static NSString \*FLEXingScoutStaticAdMetadataEvidence\(.*?\n\}", scout_m, re.S)
    metadata_src = metadata[0] if metadata else ""
    check(all(field in metadata_src for field in ("class_copyProtocolList", "class_copyIvarList", "class_copyPropertyList")) and
          "FLEXingScoutNameLooksLikeStaticAdMetadata(name)" in metadata_src,
          "ADS 潜在类必须使用独立的运行时协议、属性或成员证据")
    metadata_match = re.search(r"static BOOL FLEXingScoutNameLooksLikeStaticAdMetadata\(.*?\n\}", scout_m, re.S)
    compound_terms = set(re.findall(r'@"([a-z]+)"', metadata_match[0])) if metadata_match else set()

    def ads_metadata_name(name):
        tokens = im.infer_token_list(name)
        return bool(compound_terms & (set(tokens) | {a + b for a, b in zip(tokens, tokens[1:])}))

    for name in ("_adView", "nativeAdList", "GDTAdDelegate", "_adRequest", "_sponsoredItem"):
        check(ads_metadata_name(name), f"ADS 潜在类未识别成员/协议证据：{name}")
    for name in ("_bannerImage", "_splashImage", "_address", "_adImpression", "_adTracker", "UITableViewDelegate"):
        check(not ads_metadata_name(name), f"ADS 潜在类误认成员/协议证据：{name}")

    static_stage = scout_m.split("- (void)_scanStageStaticClasses {", 1)[1]
    gate = "if (!metadataEvidence.length && !nameOnly) continue;"
    check("if (!fromPackProfile && !launchMeta)" in static_stage and
          0 <= static_stage.find(gate) < static_stage.find("[staticLaunchFamilies addObject:family]") and
          "group.nameOnly = nameOnly;" in static_stage and "if (isStatic && group.nameOnly) return NO;" in scout_m,
          "ADS 明确广告类名须能进入潜在类，但无运行时佐证的类不可勾选清扫")
    check("nameOnlyGroups.count < 40" not in static_stage and
          "NSUInteger remainingReviewSlots = supportedCount < 5 ? 5 - supportedCount : 0;" in scout_m and
          "if (group.nameOnly && remainingReviewSlots == 0) continue;" in scout_m and
          "if (group.nameOnly) remainingReviewSlots--;" in scout_m,
          "ADS 只在有证据的结果不足五条时补入排序靠前的只读潜在类")

    check("FLEXingMotionAdShield" in ms_h and
          "classNameLooksLikeMotionAd:" in ms_h and
          "analysisReport" in ms_h and
          "startForBundle:" in ms_h and
          "- (void)stop;" in ms_h,
          "FLEXingMotionAdShield 头文件缺少识别 / 分析报告 / 可选屏蔽入口声明")
    check("CMMotionManager" in ms_m and
          "startAccelerometerUpdatesToQueue:withHandler:" in ms_m and
          "startDeviceMotionUpdatesUsingReferenceFrame:toQueue:withHandler:" in ms_m and
          "motionEnded:withEvent:" in ms_m and
          "UIEventSubtypeMotionShake" in ms_m and
          "FLEXingIsAdMotionShieldEnabledForBundle" in ms_m and
          "FLEXingIsPatchesEnabled" in ms_m and
          "method_setImplementation(record.method, record.original)" in ms_m and
          "gMotionShieldEnabled = NO" in ms_m,
          "FLEXingMotionAdShield 缺少 CoreMotion / 摇动手势钩子、总开关门禁或关闭还原逻辑")
    check("classTokensForName" in ms_m and
          "FLEXingAdControlHeuristics classNameLooksLikeMotionAd:" in ms_m,
          "FLEXingMotionAdShield 未复用统一的类名运动语义判定（CamelCase 整词，避免 promotion 误判 motion）")

    check("classNameLooksLikeMotionAd:" in heur_h and
          "selectorLooksLikeMotionTrigger:" in heur_h and
          "motionAdSuggestionsWithLimit:" in heur_h and
          "FLEXingMotionAdTokens" in heur_m and
          "FLEXingMotionAdSDKPrefixes" in heur_m and
          '@"shake"' in heur_m and '@"gyro"' in heur_m and
          "摇一摇 / 陀螺仪互动广告" in heur_m and
          "FLEXingMotionAdTokens" in heur_m and
          "for (NSString *token in [FLEXingElementPriors classTokensForName:className])" in heur_m,
          "广告控制启发式缺少摇一摇/传感器互动识别（或未按 CamelCase 整词匹配，存在 promotion→motion 误判风险）")
    check("beizi" in heur_m and "qumeng" in heur_m and "ubix" in heur_m and
          "mvlion" in heur_m and "menta" in heur_m,
          "广告词表缺少国内聚合 SDK 前缀，BeiZi/QuMeng/UBiX/MVlion/Menta 的摇一摇类无法进入 ADS 清单")
    check("motionAdSuggestionsWithLimit:24" in scout_m and
          "_motionShieldTapped" in scout_m and
          "FLEXingSaveAdMotionShieldOverride" in scout_m and
          "FLEXingMotionAdShield sharedShield] startForBundle:" in scout_m and
          "self.motionShieldItem" in scout_m,
          "ADS 全局探索页未接入摇一摇识别建议或「摇一摇屏蔽」可选开关")

    check("kAdMotionShield" in appcfg_m and '@"AdMotionShieldEnabled"' in appcfg_m and
          "FLEXingIsAdMotionShieldEnabledForBundle" in appcfg_h and
          "FLEXingSaveAdMotionShieldOverride" in appcfg_h and
          "return override ? override.boolValue : NO;" in appcfg_m,
          "AppConfig 缺少摇一摇屏蔽的单 App 开关（默认必须关闭，属于可选屏蔽）")
    check("Patches/FLEXingMotionAdShield.m" in mk_m,
          "Makefile 未把 FLEXingMotionAdShield.m 加入 Tweak 编译集")
    check("[[FLEXingMotionAdShield sharedShield] startForBundle:bundleID]" in installer_m and
          "[[FLEXingMotionAdShield sharedShield] stop]" in installer_m,
          "规则安装器未在冷启动 / 热重载 / 卸载路径启动或还原摇一摇屏蔽")

    check('root[@"motionAd"] = [FLEXingMotionAdShield analysisReport]' in ai_ctx_m and
          '"motionAdIndex"' in ai_ctx_m and
          '@"motionAd"' in ai_spec_m and
          "CMMotionManager" in ai_spec_m,
          "AI 分析包 / 规则指南缺少 motionAd 识别导出或未禁止对 CMMotionManager 生成规则")
    check("motionShieldSwitchChanged:" in settings_m and
          "FLEXingSaveAdMotionShieldOverride" in settings_m and
          "摇一摇 / 传感器跳转屏蔽" in settings_m,
          "管理 App 设置页缺少摇一摇 / 传感器跳转屏蔽的可选开关")

    # ── 「用 FLEXing 打开」直接导入规则：系统注册 / 统一收件箱 / 自动判定与自动导入 ──
    import plistlib
    with (ROOT / "FLEXingManager/Resources/Info.plist").open("rb") as f:
        app_plist = plistlib.load(f)
    doc_types = app_plist.get("CFBundleDocumentTypes", [])
    declared_utis = set()
    doc_types_valid = len(doc_types) >= 6
    for dt in doc_types:
        if dt.get("CFBundleTypeRole") not in ("Editor", "Viewer"):
            doc_types_valid = False
        if dt.get("LSHandlerRank") not in ("Owner", "Default", "Alternate"):
            doc_types_valid = False
        # iOS 15+ 分享面板只认 LSItemContentTypes，遗留扩展名键不参与 UTI 匹配
        if "CFBundleTypeExtensions" in dt:
            doc_types_valid = False
        declared_utis.update(dt.get("LSItemContentTypes", []))
    check(doc_types_valid and
          {"public.json", "com.apple.property-list", "public.plain-text", "public.text",
           "com.apple.gzip", "org.gnu.gnu-zip-archive", "public.data",
           "com.github.devnoname120.flexing.fxpack"}.issubset(declared_utis),
          "Info.plist 必须按 UTI 逐条声明 CFBundleDocumentTypes 且不混用遗留扩展名键")
    postinst_src = (ROOT / "postinst").read_text(encoding="utf-8")
    check('"$UICACHE" -u "$candidate"' in postinst_src and
          '"$UICACHE" -p "$candidate"' in postinst_src and
          '"$UICACHE" -a -f' in postinst_src,
          "postinst 缺少 uicache -u/-p 强制重建文档类型注册与 -a -f 全量兜底")
    utis = app_plist.get("UTExportedTypeDeclarations", [])
    check(any(u.get("UTTypeIdentifier") == "com.github.devnoname120.flexing.fxpack" and
              "fxpack" in u.get("UTTypeTagSpecification", {}).get("public.filename-extension", [])
              for u in utis), "Info.plist 缺少 .fxpack 自定义 UTI 声明")
    check(app_plist.get("UIFileSharingEnabled") is True and
          app_plist.get("LSSupportsOpeningDocumentsInPlace") is True and
          "UISupportsDocumentBrowser" not in app_plist,
          "Info.plist 必须同时开启文件共享与原地打开，且不得设置 UISupportsDocumentBrowser")
    check(any("flexing" in u.get("CFBundleURLSchemes", [])
              for u in app_plist.get("CFBundleURLTypes", [])),
          "Info.plist 缺少 flexing:// URL scheme")

    inbox_h = (ROOT / "Shared/FLEXingImportInbox.h").read_text(encoding="utf-8")
    inbox_m = (ROOT / "Shared/FLEXingImportInbox.m").read_text(encoding="utf-8")
    class_h = (ROOT / "FLEXingManager/FLEXingImportClassifier.h").read_text(encoding="utf-8")
    class_m = (ROOT / "FLEXingManager/FLEXingImportClassifier.m").read_text(encoding="utf-8")
    pres_h = (ROOT / "FLEXingManager/FLEXingImportPresenter.h").read_text(encoding="utf-8")
    pres_m = (ROOT / "FLEXingManager/FLEXingImportPresenter.m").read_text(encoding="utf-8")
    coord_h = (ROOT / "FLEXingManager/FLEXingImportCoordinator.h").read_text(encoding="utf-8")
    coord_m = (ROOT / "FLEXingManager/FLEXingImportCoordinator.m").read_text(encoding="utf-8")
    appdel_m = (ROOT / "FLEXingManager/FLEXingAppDelegate.m").read_text(encoding="utf-8")
    tabbar_m = (ROOT / "FLEXingManager/FLEXingTabBarController.m").read_text(encoding="utf-8")
    preview_h = (ROOT / "FLEXingManager/FLEXingImportPreviewViewController.h").read_text(encoding="utf-8")
    preview_m = (ROOT / "FLEXingManager/FLEXingImportPreviewViewController.m").read_text(encoding="utf-8")
    settings_m = (ROOT / "FLEXingManager/FLEXingSettingsViewController.m").read_text(encoding="utf-8")

    check("FLEXING_ROOT_PATH_NS" in inbox_m and "FLEXingImportTokenAllowed" in inbox_m and
          "FLEXingImportInboxMaxFileSize" in inbox_m and "FLEXingImportInboxSniffedExtension" in inbox_m and
          "FLEXingImportInboxStoreFileURL" in inbox_h and "FLEXingImportInboxConsumeItem" in inbox_h,
          "FLEXingImportInbox 缺少 jbroot 路径、token 校验、大小上限或扩展名嗅探")
    # macOS 15 / Xcode 16 下 tweak 侧 ROOT_PATH_NS 必须显式导入 rootless.h，
    # 且不用 attributesOfItemAtURL:error:（SDK 可见性差异 + 宿主 hook NSFileManager）
    check("#import <rootless.h>" in inbox_m and
          "attributesOfItemAtURL" not in inbox_m and
          "stat(fsPath, &st)" in inbox_m,
          "FLEXingImportInbox.m 缺少 rootless.h 或回退到 attributesOfItemAtURL:error:")
    check("FLEXingClassifyImportedPayload" in class_h and "FLEXingParseMethodRulesData" in class_h and
          "FLEXingParseNetworkImportText" in class_h and "FLEXingExternalImportKindSmartPack" in class_m,
          "FLEXingImportClassifier 缺少统一分类 / 解析接口或 SmartPack 防误分流")
    check("externalImportAutoCommit" in pres_h and "commitMethodRules" in pres_h and
          "commitNetworkRules" in pres_h and "disableNewRules:YES" in pres_m and
          "showUnrecognizedFallbackWithRawData" in pres_m and "FLEXingShareResolveHost" in pres_m,
          "FLEXingImportPresenter 缺少自动导入开关、统一合并或新规则默认停用约束")
    # 外部打开默认跳导入预览（不自动落盘）；Coordinator 所有入队点统一读取开关
    check("== nil) return NO;" in pres_m and
          "autoCommit:YES" not in coord_m and
          "autoCommit:[FLEXingImportPresenter externalImportAutoCommit]" in coord_m and
          "默认关闭" in settings_m,
          "外部导入默认必须先进入预览，Coordinator 不得硬编码 autoCommit:YES")
    check("FLEXingImportSHA256Hex" in coord_m and "FLEXingImportDuplicateWindow" in coord_m and
          "pendingQueue" in coord_m and "uiReady" in coord_m and
          "handleFlexingURL:" in coord_h and "scanFallbackInboxes" in coord_h and
          "noteUIReady" in coord_h and "FLEXingImportPathAllowed" in coord_m,
          "FLEXingImportCoordinator 缺少去重、队列、UI 就绪门控、兜底扫描或路径白名单")
    # C 函数不能包在 ObjC 方括号里当语句调用（Ubuntu clang 11 会报 expected identifier）
    check("FLEXingImportInboxEnsureDirectory(&error);" in coord_m and
          "[FLEXingImportInboxEnsureDirectory(&error)]" not in coord_m,
          "FLEXingImportCoordinator.m 把 C 函数误写成 ObjC 方括号调用")
    check("UIApplicationLaunchOptionsURLKey" in appdel_m and
          "manager.import.probe.launch" in appdel_m and "manager.import.probe.openurl" in appdel_m and
          "enqueueFileURL:" in appdel_m and "handleFlexingURL:" in appdel_m and
          "0.25 * NSEC_PER_SEC" in appdel_m and "FLEXingManagerLaunchTasksCompleted" in appdel_m,
          "AppDelegate 未接入冷/热启动文件 URL、投递探针或 0.25s 首帧后兜底扫描")
    check("viewDidAppear" in tabbar_m and "noteUIReady" in tabbar_m,
          "TabBarController 未在首帧出现后通知导入协调器")
    check("onDismiss" in preview_h and "commitMethodRules" in preview_m and "cancelTapped" in preview_m,
          "导入预览页未接入模态取消与统一合并口径")
    check("autoImportSwitchChanged:" in settings_m and "FLEXingImportPresenter" in settings_m,
          "设置页缺少「用 FLEXing 打开直接导入」开关")
    check("FLEXingManager/FLEXingImportClassifier.m" in mk and
          "FLEXingManager/FLEXingImportPresenter.m" in mk and
          "FLEXingManager/FLEXingImportCoordinator.m" in mk and
          mk.count("Shared/FLEXingImportInbox.m") == 2,
          "Makefile 未把外部导入模块加入管理端与 Tweak 编译集")

    check("FLEXING_VERSION_LABEL" in mk and "CFBundleShortVersionString" in mk and
          "sys.argv[3]" in mk,
          "Makefile 缺少可选版本标签注入（关于页版本 TEST 标识）")

    # ─── 越狱源（Sileo / Zebra，gh-pages）发布链路 ───────────────────────────
    import contextlib as _contextlib
    import hashlib as _hashlib
    import io as _io
    import shutil as _shutil
    import tarfile as _tarfile
    import tempfile as _tempfile

    import build_repo as br  # noqa: E402

    check(br.version_compare("3.10.10", "3.10.8") > 0 and
          br.version_compare("1.0~beta1", "1.0") < 0 and
          br.version_compare("1:1.0", "2.0") > 0 and
          br.version_compare("3.10.8", "3.10.8") == 0,
          "build_repo.version_compare 不符合 dpkg 版本比较语义")

    def _fake_deb(path: Path, pkg: str, ver: str, arch: str) -> None:
        ctrl = (f"Package: {pkg}\nName: Test Pkg\nVersion: {ver}\nArchitecture: {arch}\n"
                "Depends: ellekit\nDescription: desc first line\n second line\n"
                "Maintainer: T\nSection: Tweaks\n").encode("utf-8")
        tb = _io.BytesIO()
        with _tarfile.open(fileobj=tb, mode="w:gz") as tar:
            info = _tarfile.TarInfo("./control")
            info.size = len(ctrl)
            tar.addfile(info, _io.BytesIO(ctrl))
        ctar = tb.getvalue()

        def _member(name: str, data: bytes) -> bytes:
            hdr = f"{name:<16}{0:<12}{0:<6}{0:<6}{'100644':<8}{len(data):<10}`\n".encode("ascii")
            return hdr + data + (b"\n" if len(data) % 2 else b"")

        path.write_bytes(b"!<arch>\n" + _member("debian-binary", b"2.0\n") +
                         _member("control.tar.gz", ctar))

    tmp_repo = Path(_tempfile.mkdtemp(prefix="flexing-repo-test-"))
    try:
        for ver in ("1.0", "1.1", "1.2"):
            _fake_deb(tmp_repo / f"com.test.p_{ver}_iphoneos-arm64e.deb",
                      "com.test.p", ver, "iphoneos-arm64e")
        _fake_deb(tmp_repo / "com.test.p_2.0_iphoneos-arm64.deb", "com.test.p", "2.0", "iphoneos-arm64")
        out_repo = tmp_repo / "repo"
        with _contextlib.redirect_stdout(_io.StringIO()):
            br.main(["--repo-dir", str(out_repo), "--keep", "2",
                     "--add", str(tmp_repo / "com.test.p_1.0_iphoneos-arm64e.deb"),
                     "--add", str(tmp_repo / "com.test.p_1.1_iphoneos-arm64e.deb"),
                     "--add", str(tmp_repo / "com.test.p_1.2_iphoneos-arm64e.deb"),
                     "--add", str(tmp_repo / "com.test.p_2.0_iphoneos-arm64.deb"),
                     "--repo-url", "https://example.github.io/FLEX_FSI/"])
        left = sorted(p.name for p in (out_repo / "debs").glob("*.deb"))
        packages = (out_repo / "Packages").read_text(encoding="utf-8")
        release = (out_repo / "Release").read_text(encoding="utf-8")
        index_html = (out_repo / "index.html").read_text(encoding="utf-8")
        check(left == ["com.test.p_1.1_iphoneos-arm64e.deb",
                       "com.test.p_1.2_iphoneos-arm64e.deb",
                       "com.test.p_2.0_iphoneos-arm64.deb"],
              "build_repo 未按 (Package, Architecture) 只保留最新 N 个版本")
        check("Filename: debs/com.test.p_1.2_iphoneos-arm64e.deb" in packages and
              "SHA256: " in packages and "Size: " in packages and
              " second line" in packages and
              packages.count("Package: com.test.p") == 3,
              "Packages 索引缺少 Filename / Size / SHA256 或丢多行 Description")
        check("Architectures: iphoneos-arm64 iphoneos-arm64e" in release and
              "Packages.gz" in release and "Packages.bz2" in release,
              "Release 缺少多架构或压缩索引条目")
        check("https://example.github.io/FLEX_FSI/" in index_html and
              "sileo://source/https://example.github.io/FLEX_FSI/" in index_html,
              "index.html 缺少源地址或 Sileo 一键添加链接")
        ok_hash = True
        rel_lines = release.splitlines()
        for idx, line in enumerate(rel_lines):
            if line != "SHA256:":
                continue
            j = idx + 1
            while j < len(rel_lines) and rel_lines[j].startswith(" "):
                h, size, name = rel_lines[j].split()
                data = (out_repo / name).read_bytes()
                if _hashlib.sha256(data).hexdigest() != h or int(size) != len(data):
                    ok_hash = False
                j += 1
        check(ok_hash, "Release 中 Packages 索引的 SHA256 / Size 与实际文件不一致")
        snapshot = {p.relative_to(out_repo).as_posix(): p.read_bytes()
                    for p in out_repo.rglob("*") if p.is_file()}
        with _contextlib.redirect_stdout(_io.StringIO()):
            br.main(["--repo-dir", str(out_repo), "--keep", "2",
                     "--add", str(tmp_repo / "com.test.p_1.2_iphoneos-arm64e.deb"),
                     "--repo-url", "https://example.github.io/FLEX_FSI/"])
        again = {p.relative_to(out_repo).as_posix(): p.read_bytes()
                 for p in out_repo.rglob("*") if p.is_file()}
        check(snapshot == again, "build_repo 重复生成不幂等（会产生无意义的 gh-pages 提交）")

        # extras 子源：--keep 0 保留全部版本；主源入口页自动发现子源并给出链接
        site_dir = tmp_repo / "site"
        with _contextlib.redirect_stdout(_io.StringIO()):
            br.main(["--repo-dir", str(site_dir / "extras"), "--keep", "0",
                     "--add", str(tmp_repo / "com.test.p_1.0_iphoneos-arm64e.deb"),
                     "--add", str(tmp_repo / "com.test.p_1.1_iphoneos-arm64e.deb"),
                     "--repo-url", "https://example.github.io/FLEX_FSI/extras/",
                     "--page-title", "FlexPatch 额外插件源"])
        sub_packages = (site_dir / "extras" / "Packages").read_text(encoding="utf-8")
        check(sub_packages.count("Package: com.test.p") == 2,
              "build_repo --keep 0 应保留同一插件的全部版本")
        with _contextlib.redirect_stdout(_io.StringIO()):
            br.main(["--repo-dir", str(site_dir), "--keep", "2",
                     "--add", str(tmp_repo / "com.test.p_2.0_iphoneos-arm64.deb"),
                     "--repo-url", "https://example.github.io/FLEX_FSI/"])
        root_html = (site_dir / "index.html").read_text(encoding="utf-8")
        check("其他源" in root_html and 'href="extras/"' in root_html and
              "https://example.github.io/FLEX_FSI/extras/" in root_html,
              "主源入口页缺少 extras 子源入口链接")
        sub_html = (site_dir / "extras" / "index.html").read_text(encoding="utf-8")
        check("其他源" not in sub_html and "FlexPatch 额外插件源" in sub_html,
              "extras 子源入口页不应再嵌套「其他源」或丢失自定义标题")
    finally:
        _shutil.rmtree(tmp_repo, ignore_errors=True)

    publish_sh = (ROOT / "tools/publish_repo.sh").read_text(encoding="utf-8")
    roothide_yml = (ROOT / ".github/workflows/build-roothide-deb.yml").read_text(encoding="utf-8")
    rootless_yml = (ROOT / ".github/workflows/build-rootless-deb.yml").read_text(encoding="utf-8")
    readme_text = (ROOT / "README.md").read_text(encoding="utf-8")
    check("\r\n" not in publish_sh and "gh-pages" in publish_sh and
          "build_repo.py" in publish_sh and "REPO_PUSH_TOKEN" in publish_sh,
          "publish_repo.sh 必须保持 LF 并引用 build_repo.py / gh-pages / REPO_PUSH_TOKEN")
    check("tools/publish_repo.sh" in roothide_yml and "tools/publish_repo.sh" in rootless_yml and
          "REPO_BRANCH: gh-pages" in roothide_yml and "REPO_BRANCH: gh-pages" in rootless_yml,
          "构建工作流缺少发布越狱源（gh-pages）步骤")
    check("https://small-white-rabbit.github.io/FLEX_FSI/" in readme_text,
          "README 缺少越狱源地址")

    # 三合一编排：rootless / roothide / rootful 一次构建、合并 Release + 同步越狱源
    rootful_yml = (ROOT / ".github/workflows/build-rootful-deb.yml").read_text(encoding="utf-8")
    all_yml = (ROOT / ".github/workflows/build-all-debs.yml").read_text(encoding="utf-8")
    check("\r\n" not in rootful_yml and "\r\n" not in all_yml,
          "build-rootful-deb.yml / build-all-debs.yml 必须保持 LF")
    check("workflow_call:" in rootful_yml and "THEOS_PACKAGE_SCHEME= ARCHS=arm64" in rootful_yml and
          "mobilesubstrate" in rootful_yml and "iphoneos-arm" in rootful_yml and
          "softprops/action-gh-release@v2" in rootful_yml and "tools/publish_repo.sh" in rootful_yml,
          "build-rootful-deb.yml 必须支持 workflow_call、rootful 元数据/构建校验与可选发布")
    for sub in ("build-rootless-deb.yml", "build-roothide-deb.yml", "build-rootful-deb.yml"):
        check("uses: ./.github/workflows/%s" % sub in all_yml,
              "build-all-debs.yml 缺少 %s 子工作流调用" % sub)
    check(all_yml.count("publish_release: false") == 3 and
          "needs: [rootless, roothide, rootful]" in all_yml and
          all(arch in all_yml for arch in ("iphoneos-arm64", "iphoneos-arm64e", "iphoneos-arm")) and
          "sha256sum ./*.deb > SHA256SUMS" in all_yml,
          "build-all-debs.yml 必须串行汇总三包并校验版本一致、三架构齐全与校验和")
    check("softprops/action-gh-release@v2" in all_yml and
          "tag_name: v${{ steps.verify.outputs.version }}-all-r${{ github.run_number }}" in all_yml and
          "REPO_PUSH_TOKEN: ${{ github.token }}" in all_yml and
          "bash tools/publish_repo.sh packages/*.deb" in all_yml,
          "build-all-debs.yml 必须把三个 deb 同时发布到 Releases 与 gh-pages 越狱源")
    check("build-all-debs.yml" in readme_text and "build-rootful-deb.yml" in readme_text,
          "README 缺少三合一与 rootful 工作流说明")

    publish_extras_sh = (ROOT / "tools/publish_extras.sh").read_text(encoding="utf-8")
    gitignore_text = (ROOT / ".gitignore").read_text(encoding="utf-8")
    check("\r\n" not in publish_extras_sh and "publish_repo.sh" in publish_extras_sh and
          "--mirror" in publish_extras_sh and "--subdir" in publish_extras_sh and
          "--refresh" in publish_extras_sh and
          "REPO_KEEP=0" in publish_extras_sh and "gh auth token" in publish_extras_sh,
          "publish_extras.sh 必须保持 LF，并通过 publish_repo.sh 镜像发布 extras 子源（keep 0 + gh 令牌兜底）")
    check("--subdir" in publish_sh and "--mirror" in publish_sh and "--allow-empty" in publish_sh and
          "--refresh" in publish_sh and "MIRROR_DIR" in publish_sh and "core.autocrlf false" in publish_sh,
          "publish_repo.sh 缺少 --subdir / --mirror / --allow-empty / --refresh 子源支持")
    check("/extras/" in gitignore_text, ".gitignore 未忽略本地 extras/ 文件夹")
    check("publish_extras.sh" in readme_text and
          "https://small-white-rabbit.github.io/FLEX_FSI/extras/" in readme_text,
          "README 缺少 extras 子源发布说明")

    # ── 2026-12-27 全项目代码审计回归：格式串、动态符号查找、已清理死代码 ──
    tweak_m = (ROOT / "Tweak.xm").read_text(encoding="utf-8")
    check("void *symHandle = handle ?: RTLD_DEFAULT;" in tweak_m and
          "dlsym(handle," not in tweak_m,
          "Tweak.xm 在 libFLEX 被其它 tweak 预加载时不得把 NULL handle 传给 dlsym")
    objc_sources = [ROOT / "Tweak.xm", ROOT / "SpringBoard.xm"]
    for rel in ("Shared", "Patches", "FLEXingManager"):
        objc_sources.extend(sorted((ROOT / rel).glob("*.m")))
    for src in objc_sources:
        code = src.read_text(encoding="utf-8")
        for m in re.finditer(r'\bNSLog\s*\(\s*(@"(?:\\.|[^"\\])*")\s*,', code):
            fmt = m.group(1)[2:-1]
            specs = [s for s in re.findall(r'%(?:%|[\d.*#+\- ]*[hlqLzjtf]*[@dDiuUxXoOfeEgGcCsSpaAF])', fmt) if s != "%%"]
            check(len(specs) > 0, f"{src.relative_to(ROOT)}: NSLog 格式串无占位符却传了额外参数")
    dead_symbols = (
        "FLEXingDisplayNameForCurrentProcess", "FLEXingCurrentBundleIdentifier",
        "FLEX4BetaPerformNoArg", "FLEXingScoutInvokeZeroArg", "FLEXingHealerMemoryReset",
    )
    for src in objc_sources:
        code = src.read_text(encoding="utf-8")
        for symbol in dead_symbols:
            check(symbol not in code, f"{src.relative_to(ROOT)}: 审计已确认的死代码 {symbol} 不得回退")

    # ── 2026-12-27 审计 P2-2：撤销链中间节点必须重链前驱，否则停用的 Hook 仍被执行 ──
    check("IMP FLEXingHookRelinkLocked(NSMutableDictionary *chain)" in hr_m and
          "IMP newTop = FLEXingHookRelinkLocked(chain);" in hr_m and
          "FLEXingHookChainOwnsIMPLocked(chain, method_getImplementation(m))" in hr_m and
          "method_setImplementation(m, newTop);" in hr_m and
          "BOOL isTop = (current == mine.installed);" not in hr_m,
          "HookRegistryRestore 撤销中间节点时只标 revoked、不重链前驱（停用后 Hook 仍会执行）")
    check("FLEXingHookRegistrySetPreviousSink(" in hr_h and
          "e.previousSink = sink;" in hr_m and
          "FLEXingHookRegistrySetPreviousSink(lookupClass, sel, rule.isClassMethod, registryOwner," in ue_m and
          "FLEXingHookRegistrySetPreviousSink(lookupClass, sel, isClassMethod, owner," in fe_m,
          "HookRegistry 前驱回写口未声明或未落地，规则引擎 / 转发引擎撤销中间节点后无法重链")
    for rel in ("Patches/FLEXingLaunchFlowSkipper.m", "Patches/FLEXingFeedAdDataFilter.m",
                "Patches/FLEXingDataFlowAnalyzer.m", "Patches/FLEXingPageAdSlotTakeover.m"):
        check("FLEXingHookRegistrySetPreviousSink(" in (ROOT / rel).read_text(encoding="utf-8"),
              f"{rel}: trampoline 每次读可变前驱，必须登记前驱回写口")

    # ── 2026-12-27 审计 P2-3：FLEXWindow 类缓存不得退回 NSClassFromString 热路径查找 ──
    uis_h = (ROOT / "Shared/FLEXingUIStyle.h").read_text(encoding="utf-8")
    check('objc_getClass("FLEXWindow")' in uis_h and 'NSClassFromString(@"FLEXWindow")' not in uis_h,
          "FLEXingIsFLEXWindow 必须用 objc_getClass 做自愈缓存，避免 libFLEX 未就绪时反复字符串查类")

    # ── 2026-12-27 新收集 deb/dylib/json/plist 逆向情报升级（包 2.4.0） ──
    collected_path = ROOT / "Packs" / "collected_intel.json"
    check(collected_path.is_file(), "缺少逆向情报语料 Packs/collected_intel.json")
    collected_obj = json.loads(collected_path.read_text(encoding="utf-8"))
    check(collected_obj.get("format") == "FLEXing.CollectedIntel/v1", "collected_intel.json 格式标识错误")
    check(collected_obj.get("dylibCount", 0) >= 240 and collected_obj.get("bundleCount", 0) >= 220,
          "collected_intel.json 逆向规模不足（应 >=240 dylib / >=220 bundle）")
    st = manifest_obj.get("buildStats") or {}
    for k in ("collected_intel_loaded", "collected_dylibs", "collected_bundles",
              "collected_ad_classes_added", "collected_launch_classes_added", "collected_hint_methods_added"):
        check(int(st.get(k) or 0) > 0, f"buildStats 缺少新逆向情报统计 {k}")
    check(collected_obj.get("adlayerRuleCount", 0) >= 5, "AdLayer 规则 JSON 未纳入逆向统计")
    engine_k = engine.get("knowledge") or {}
    engine_i = engine.get("intelligence") or {}
    check("BonSplashAD" in (engine_k.get("adClasses") or {}).get("cn.12306.rails12306", []),
          "12306 逆向广告类 BonSplashAD 未进入 knowledge.adClasses")
    check("MSAdSplash" in (engine_k.get("adClasses") or {}).get("net.qihoo.360mobilesafe", []),
          "360 手机卫士逆向开屏类 MSAdSplash 未进入 knowledge.adClasses")
    check("AHOpenADView" in (engine_k.get("adClasses") or {}).get("com.autohome", []),
          "汽车之家 AdLayer 规则类 AHOpenADView 未进入 knowledge.adClasses")
    check("BeiZiUnifiedSplash" in (engine_k.get("launchClasses") or {}).get("cn.12306.rails12306", []),
          "12306 开屏类 BeiZiUnifiedSplash 未进入 knowledge.launchClasses")
    new_hint_rows = [r for hb in (engine_i.get("bundleHints") or {}).values() for r in (hb.get("m") or [])
                     if len(r) >= 8 and r[7] == "逆向去广告包"]
    check(len(new_hint_rows) >= 60, f"逆向精确 hookPairs 线索过少：{len(new_hint_rows)}")
    check(all(r[3] in im.INTEL_ALLOWED_ACTIONS and 30 <= r[6] <= 100 for r in new_hint_rows),
          "逆向线索动作或权重超出引擎白名单")
    check(not any("破解" in str(r) or "VIP" in str(r) for r in new_hint_rows),
          "逆向线索不得夹带 VIP/破解语义")
    build_src = (ROOT / "tools" / "build_smartpacks.py").read_text(encoding="utf-8")
    check("apply_collected_intel" in build_src and "load_collected_intel" in build_src and
          "collected_intel.json" in build_src, "build_smartpacks.py 未接入逆向情报语料")
    check(engine_lf.get("bundleProfiles") == {}, "新包不得伪造未验证精确启动路由（bundleProfiles 仍须为空）")

    # ── 2026-12-27 广告 SDK 加载入口指纹（ADShield 逆向规格表：53 类 / 68 条）只读情报集成 ──
    spec_json_path = ROOT / "Packs" / "ad_load_specs.json"
    check(spec_json_path.is_file(), "缺少广告 SDK 加载指纹数据源 Packs/ad_load_specs.json")
    spec_obj = json.loads(spec_json_path.read_text(encoding="utf-8"))
    check(spec_obj.get("format") == "FLEXing.AdLoadSpecs/v1", "ad_load_specs.json 格式标识错误")
    spec_rows = spec_obj.get("specs") or []
    spec_sdks = spec_obj.get("sdkGroups") or []
    check(len(spec_rows) == 68, f"ad_load_specs.json 规格条数应为 68，实际 {len(spec_rows)}")
    spec_class_names = {r.get("className") for r in spec_rows}
    check(len(spec_class_names) == 53, f"ad_load_specs.json 去重类数应为 53，实际 {len(spec_class_names)}")
    check(len(spec_sdks) == 7 and {g.get("sdkKey") for g in spec_sdks} ==
          {"pangle", "gdt", "ks", "baidu", "admob", "applovin", "facebook"},
          "ad_load_specs.json SDK 分组应为 7 个（pangle/gdt/ks/baidu/admob/applovin/facebook）")
    spec_keys = [(r.get("className"), r.get("selector")) for r in spec_rows]
    check(len(set(spec_keys)) == len(spec_keys), "ad_load_specs.json 存在重复的 (className, selector)")
    check(all(0 <= int(r.get("signature", -1)) <= 4 for r in spec_rows) and
          all(0 <= int(r.get("completionArgumentIndex", -1)) <= 8 for r in spec_rows) and
          all(all(0 <= int(c.get("kind", -1)) <= 9 for c in (r.get("failureCallbacks") or [])) for r in spec_rows),
          "ad_load_specs.json signature / completionArgumentIndex / kind 越界")

    spec_inc_path = ROOT / "Patches/FLEXingAdLoadSpecsData.inc"
    check(spec_inc_path.is_file(), "缺少生成物 Patches/FLEXingAdLoadSpecsData.inc")
    spec_inc = spec_inc_path.read_text(encoding="utf-8")
    inc_callbacks = [(m.group(1), int(m.group(2))) for m in re.finditer(
        r'\{\s*"([^"]*)",\s*(\d+)\s*\}', spec_inc.split("kFLEXingAdLoadCallbacksRaw")[1].split("};")[0])]
    inc_sdks = [(m.group(1), m.group(2)) for m in re.finditer(
        r'\{\s*"([^"]*)",\s*"([^"]*)"\s*\}', spec_inc.split("kFLEXingAdLoadSdksRaw")[1].split("};")[0])]
    inc_specs = [m.groups() for m in re.finditer(
        r'\{\s*"([^"]*)",\s*"([^"]*)",\s*"([^"]*)",\s*(\d+),\s*(\d+),\s*(\d+),\s*"([^"]*)",\s*(\d+),\s*(\d+)\s*\}',
        spec_inc.split("kFLEXingAdLoadSpecsRaw")[1].split("};")[0])]
    expected_callbacks = [(c.get("selector"), int(c.get("kind", 0)))
                          for r in spec_rows for c in (r.get("failureCallbacks") or [])]
    expected_specs = [(r.get("sdkKey"), r.get("className"), r.get("selector"), str(r.get("signature")),
                       "1" if r.get("classMethod") else "0", str(r.get("completionArgumentIndex")),
                       r.get("delegateGetter") or "") for r in spec_rows]
    check(inc_callbacks == expected_callbacks and len(inc_callbacks) == 84,
          "FLEXingAdLoadSpecsData.inc 失败回调表与 JSON 不一致（应 84 项；改数据请重跑 tools/gen_ad_load_specs.py）")
    check(inc_sdks == [(g.get("sdkKey"), g.get("displayName")) for g in spec_sdks],
          "FLEXingAdLoadSpecsData.inc SDK 分组表与 JSON 不一致")
    check(len(inc_specs) == 68 and
          [(s[0], s[1], s[2], s[3], s[4], s[5], s[6]) for s in inc_specs] == expected_specs,
          "FLEXingAdLoadSpecsData.inc 规格表与 JSON 不一致（改数据请重跑 tools/gen_ad_load_specs.py）")
    check("kFLEXingAdLoadSpecCount = 68" in spec_inc and "kFLEXingAdLoadSdkCount = 7" in spec_inc,
          "FLEXingAdLoadSpecsData.inc 条数常量应为 68 条 / 7 个 SDK")
    # 回调偏移必须严格落在回调表范围内（越界即读脏内存）。
    cb_cursor = 0
    offsets_ok = True
    for s in inc_specs:
        start, count = int(s[7]), int(s[8])
        if start != cb_cursor:
            offsets_ok = False
            break
        cb_cursor += count
    check(offsets_ok and cb_cursor == len(inc_callbacks),
          "FLEXingAdLoadSpecsData.inc 回调偏移不连续或未覆盖整张回调表")

    specs_h = (ROOT / "Patches/FLEXingAdLoadSpecs.h").read_text(encoding="utf-8")
    specs_m = (ROOT / "Patches/FLEXingAdLoadSpecs.m").read_text(encoding="utf-8")
    check('#include "FLEXingAdLoadSpecsData.inc"' in specs_m and
          "objc_getClass(name)" in specs_m and
          "class_getClassMethod(cls, sel)" in specs_m and
          "class_getInstanceMethod(cls, sel)" in specs_m,
          "FLEXingAdLoadSpecs 必须只做运行时存在性核验（objc_getClass / class_getMethod，不触发 +initialize）")
    check(all(tok not in specs_m for tok in ("method_setImplementation", "class_replaceMethod",
                                             "method_exchangeImplementations", "MSHookMessageEx",
                                             "class_addMethod", "objc_msgSend")),
          "FLEXingAdLoadSpecs 只读情报模块不得安装任何 Hook / 替换 IMP")
    check("isKnownLoadSelector:" in specs_h and "presentSpecsForSDKKey:" in specs_h and
          "specCountForSDKKey:" in specs_h and "sdkDisplayNameForKey:" in specs_h,
          "FLEXingAdLoadSpecs.h 缺少按 SDK / selector 查询接口声明")
    check("Patches/FLEXingAdLoadSpecs.m" in sources_by_var["$(TWEAK_NAME)_FILES"] and
          "Patches/FLEXingAdLoadSpecs.m" not in sources_by_var["FLEXingManager_FILES"],
          "FLEXingAdLoadSpecs.m 必须编进 Tweak 编译集（管理 App 不依赖运行时类表）")
    presets_m = (ROOT / "Patches/FLEXingAdSDKPresets.m").read_text(encoding="utf-8")
    smart_h = (ROOT / "Patches/FLEXingSmartReport.h").read_text(encoding="utf-8")
    smart_m = (ROOT / "Patches/FLEXingSmartReport.m").read_text(encoding="utf-8")
    smart_c_m = (ROOT / "Patches/FLEXingSmartCenterController.m").read_text(encoding="utf-8")
    engine_m = (ROOT / "Patches/FLEXingAdIntelligenceEngine.m").read_text(encoding="utf-8")
    check("presentSpecsForSDKKey:sdkKey" in presets_m and "loadSpecCount" in presets_m and
          '@"facebook"' in presets_m and '@"Meta Audience Network"' in presets_m,
          "FLEXingAdSDKPresets 未把加载入口指纹接入 SDK 集成证据（或缺少 Meta Audience Network 分组）")
    check("loadSpecCount" in smart_h and "presentLoadSpecLines" in smart_h and
          "loadSpecSummaryText" in smart_h and "loadSpecSummaryText" in smart_m,
          "FLEXingSDKPresence 缺少加载入口指纹字段 / 摘要文案")
    check("_presentLoadSpecsForPresence:" in smart_c_m and "查看加载方法指纹…" in smart_c_m and
          "[presence loadSpecSummaryText]" in smart_c_m,
          "智能识别中心未展示加载方法指纹（列表状态 / 详情 action / 只读弹窗）")
    check("[FLEXingAdLoadSpecs presentSpecs]" in scout_m and "加载入口指纹命中" in scout_m and
          "FLEXingAdLoadSpecs.h" in scout_m,
          "ADS 全局探索未接入加载入口指纹（SDK 集成类集合 / 汇总文案）")
    check("loadSpecClassNames" in engine_m and "[FLEXingAdLoadSpecs allSpecs]" in engine_m,
          "广告智能识别引擎未把加载入口指纹类纳入全局控制点预选")

    toolbar_nav = (ROOT / "Shared/FLEXingNavigationController.m").read_text(encoding="utf-8")
    base_nav, _, toolbar_nav = toolbar_nav.partition("@implementation FLEXingToolbarNavigationController")
    bridge_source = (ROOT / "Patches/FLEXingRuleBridge.m").read_text(encoding="utf-8")
    probe_source = (ROOT / "Patches/FLEXingNetworkProbe.m").read_text(encoding="utf-8")
    check(bridge_source.count("[[FLEXingToolbarNavigationController alloc] initWithRootViewController:") == 3 and
          "setNavigationBarHidden:" not in base_nav and "setNavigationBarHidden:" in toolbar_nav,
          "智能识别中心和 Ads/Net 的导航栏保护应由专用容器提供")
    smart_center_entry = bridge_source.partition("- (void)presentSmartCenterForView:")[2].partition("- (void)_presentQuickAddSheetForView:")[0]
    check("nav.hidesBarsOnTap = NO;" in smart_center_entry and
          "nav.hidesBarsOnSwipe = NO;" in smart_center_entry,
          "智能识别中心须在展示前关闭系统点按和滑动隐藏栏")
    check("[[FLEXingToolbarNavigationController alloc] initWithRootViewController:center]" in smart_center_entry and
          "[self prioritizeTablePanForPage:self.topViewController]" in base_nav and
          "didShowViewController:" in base_nav and "[self prioritizeTablePanForPage:viewController]" in base_nav and
          "UITableViewController.class" in base_nav and
          "requireGestureRecognizerToFail:table.panGestureRecognizer" in base_nav and
          "recognizer != self.interactivePopGestureRecognizer" in base_nav and
          "requireGestureRecognizerToFail:table.panGestureRecognizer" not in toolbar_nav and
          "prioritizeToolbarTablePan:" not in probe_source,
          "公共导航容器应保护智能识别中心、Ads/Net 和切换后的列表，同时保留边缘返回手势")

    # ── 3.10.47 开关式越狱检测屏蔽（JailbreakShield）──
    jb_h = (ROOT / "Patches/FLEXingJailbreakShield.h").read_text(encoding="utf-8")
    jb_m = (ROOT / "Patches/FLEXingJailbreakShield.m").read_text(encoding="utf-8")
    usage_m = (ROOT / "FLEXingManager/FLEXingUsageViewController.m").read_text(encoding="utf-8")
    injdiag_m = (ROOT / "FLEXingManager/FLEXingInjectionDiagnosticsViewController.m").read_text(encoding="utf-8")
    pack_m = (ROOT / "Shared/FLEXingPackManager.m").read_text(encoding="utf-8")
    probes_h = (ROOT / "Shared/FLEXingJailbreakProbes.h").read_text(encoding="utf-8")
    probes_m = (ROOT / "Shared/FLEXingJailbreakProbes.m").read_text(encoding="utf-8")
    netfilter_m = (ROOT / "Patches/FLEXingNetworkFilterRuntime.m").read_text(encoding="utf-8")
    check("FLEXingJailbreakShield" in jb_h and
          "- (void)startForBundle:" in jb_h and "- (void)stop;" in jb_h and
          "- (NSDictionary<NSString *, id> *)diagnostics;" in jb_h,
          "FLEXingJailbreakShield.h 缺少开关式启停 / 诊断入口声明")
    check("FLEXingIsJailbreakShieldEnabledForBundle" in jb_m and
          "FLEXingPackRuntime startForBundle:" in jb_m and
          "method_setImplementation" in jb_m and
          "FLEXingJBSInstallObjCHooksLocked" in jb_m and
          "FLEXingJBSRestoreHooksLocked" in jb_m,
          "FLEXingJailbreakShield 缺少开关门禁、ObjC 钩子安装 / 还原逻辑")
    check(all(tok in jb_m for tok in ("fileExistsAtPath:", "canOpenURL:", "environment",
                                      "sysctl", "_dyld_get_image_name", "objc_copyImageNames",
                                      "presentViewController:animated:completion:")),
          "FLEXingJailbreakShield 屏蔽范围不完整（文件 / URL Scheme / 环境 / 镜像名 / 提示弹窗）")
    check("kJailbreakShield" in appcfg_m and '@"JailbreakShieldEnabled"' in appcfg_m and
          "FLEXingIsJailbreakShieldEnabledForBundle" in appcfg_h and
          "FLEXingSaveJailbreakShieldOverride" in appcfg_h and
          "FLEXingJailbreakShieldHiddenPaths" in appcfg_h and
          "FLEXingJailbreakShieldHiddenSchemes" in appcfg_h and
          "return override ? override.boolValue : NO;" in appcfg_m,
          "AppConfig 缺少越狱检测屏蔽的单 App 开关（默认必须关闭，属于可选屏蔽）")
    check("Patches/FLEXingJailbreakShield.m" in mk_m,
          "Makefile 未把 FLEXingJailbreakShield.m 加入 Tweak 编译集")
    check("[[FLEXingJailbreakShield sharedShield] startForBundle:bundleID]" in installer_m and
          installer_m.index("FLEXingLaunchFlowSkipperInstallForBundle(bundleID);") <
          installer_m.index("[[FLEXingJailbreakShield sharedShield] startForBundle:bundleID]") and
          "[[FLEXingJailbreakShield sharedShield] stop]" not in installer_m,
          "规则安装器未在 admission 门禁之前启动越狱检测屏蔽（或误放进 teardown 清单）")
    check("currentBundleAllowsJailbreakShield" in tweak_m and
          "FLEXingIsJailbreakShieldEnabledForBundle(currentBundleIdentifier)" in tweak_m and
          "if (currentBundleAllowsAdSkipFallback || currentBundleAllowsJailbreakShield)" in tweak_m,
          "Tweak.xm 门禁未允许「只开越狱检测屏蔽、未授权规则」的 App 进入安装流程")
    check("shieldOn" in pack_m and "FLEXingJailbreakShieldHiddenPaths()" in pack_m and
          "+ (void)stop {\n    @synchronized (self) { gJBCStarted = NO; }\n" in pack_m and
          "[self reload];" in pack_m,
          "PackRuntime 未把越狱检测屏蔽开关并入 C 层路径过滤（或 stop 会误清屏蔽开关的过滤表）")
    appsettings_m = (ROOT / "FLEXingManager/FLEXingAppSettingsViewController.m").read_text(encoding="utf-8")
    check("jailbreakShieldSwitch" in appsettings_m and
          "jailbreakShieldSwitchChanged:" in appsettings_m and
          "FLEXingSaveJailbreakShieldOverride" in appsettings_m and
          "越狱检测屏蔽" in appsettings_m and
          "return 6;" in appsettings_m,
          "管理 App 设置页缺少越狱检测屏蔽的可选开关（Hook 与加载分区第 6 行）")
    check("jbshield" in installer_m and "jbshield" in injdiag_m and
          "仅启用越狱检测屏蔽" in installer_m and "仅越狱检测屏蔽" in injdiag_m,
          "仅开越狱检测屏蔽的启动结论未接入注入诊断（jbshield）")
    check("越狱检测屏蔽" in usage_m and "1 + 6 + 规则 + 1 行" in usage_m,
          "使用说明未同步越狱检测屏蔽开关与单 App 设置行数")
    check(all(tok in jb_m for tok in ("faccessat", "fstatat", "readlink", "realpath", "statfs",
                                      "syscall", "fork", "openat",
                                      "objc_copyImageNames",
                                      "CFNetworkCopySystemProxySettings")),
          "FLEXingJailbreakShield 缺少常见越狱 / 代理检测入口（syscall 直调、fork、镜像枚举、代理设置伪装）")
    check(all(tok in jb_m for tok in ("createFileAtPath:contents:attributes:",
                                      "checkResourceIsReachableAndReturnError:",
                                      "writeToFile:atomically:encoding:error:",
                                      "writeToFile:options:error:",
                                      "contentsOfDirectoryAtURL:includingPropertiesForKeys:options:error:",
                                      "subpathsAtPath:", "isDeletableFileAtPath:",
                                      "openURL:options:completionHandler:",
                                      "connectionProxyDictionary")),
          "FLEXingJailbreakShield 缺少写入测试 / NSURL 可达性 / openURL / 代理配置等 ObjC 检测入口")
    check(all(tok in probes_m for tok in ("procursus", "trollstore", "palera1n", "checkra1n",
                                          "frida", "cycript", "substitute", "rocketbootstrap",
                                          "com.ikey.bbot", "/etc/master.passwd")),
          "探针目录内置隐藏路径未覆盖常见 rootless / 越狱工具探针（Dopamine / palera1n / TrollStore / Frida / Cycript 等）")
    # 3.10.51 稳定性重写：不得再 hook ObjC 运行时 / dyld / dlsym / dladdr 等自举热路径，
    # 也不得在启动期做全量类扫描（会触发 Swift 类元数据过早实例化 / 递归 dispatch_once）。
    check(all(bad not in jb_m for bad in ("gOrigObjcGetClass", "gOrigDlsym", "objc_getClassList",
                                          "gOrigClassGetImageName",
                                          "gOrigDlopen", "FLEXingJBSUIApplicationMain",
                                          "FLEXingJBSSelectorLooksLikeProxyCheck",
                                          "FLEXingJBSClassNameLooksLikeJailbreakDetector")),
          "越狱检测屏蔽仍包含高危运行时钩子或启动期全量类扫描（Swift App / 递归 dispatch_once 崩溃根因）")
    check("__atomic_load_n(&gJBSProxyEmptySettings, __ATOMIC_ACQUIRE)" in jb_m and
          "CFRetain(empty)" in jb_m,
          "代理设置伪装未使用预建空字典 + CFRetain（避免每次调用泄露 CFDictionary）")
    check("_MSSafeMode" in probes_m and "_SafeMode" in probes_m and
          "FLEXingJBProbeEnvShouldHide" in pack_m and
          'strcasestr(path, "reflex")' in pack_m,
          "C 层 getenv 过滤未使用共享环境变量判定或缺少 Reflex 路径豁免")
    # ── 3.10.50/3.10.51 rootless 调用方豁免：改为启动时预计算地址区间表（纯 C，无 dladdr） ──
    check("FLEXingJBCCallerShouldBypassPathHiding" in pack_m and
          "FLEXingJBCCallerShouldBypassPathHiding" in (ROOT / "Shared/FLEXingPackManager.h").read_text(encoding="utf-8") and
          "FLEXingJBCCallerShouldBypassPathHiding(caller)" in jb_m and
          "__builtin_return_address(0)" in jb_m and
          '"roothide"' in pack_m and '"libroot"' in pack_m and
          "gJBCExemptRanges" in pack_m and "FLEXingJBCBuildExemptRanges" in pack_m and
          "gJBCRawDladdr" not in pack_m and "dladdrFn" not in pack_m,
          "C 层路径过滤缺少调用方豁免区间表（rootless 下藏掉 /var/jb 会让 libroothide 的 jbroot() 断言 abort）")

    # ── 3.10.52 启动期类枚举安全门（途虎 7.85 Swift 崩溃：后台 objc_getClassList 与主线程竞争） ──
    cfg_h = (ROOT / "Shared/FLEXingConfig.h").read_text(encoding="utf-8")
    cfg_m = (ROOT / "Shared/FLEXingConfig.m").read_text(encoding="utf-8")
    df_m = (ROOT / "Patches/FLEXingFeedAdDataFilter.m").read_text(encoding="utf-8")
    hider_m = (ROOT / "Patches/FLEXingFeedAdHider.m").read_text(encoding="utf-8")
    lfs_m = (ROOT / "Patches/FLEXingLaunchFlowSkipper.m").read_text(encoding="utf-8")
    lat_m = (ROOT / "Patches/FLEXingLaunchAdTerminator.m").read_text(encoding="utf-8")
    check("FLEXingRuntimeIsReadyForClassScan" in cfg_h and
          "FLEXingRunWhenRuntimeReady" in cfg_h and
          "FLEXingRuntimeIsReadyForClassScan" in cfg_m and
          "FLEXingRunWhenRuntimeReady" in cfg_m and
          "gFLEXingRuntimeClassScanReady" in cfg_m and
          "dispatch_get_main_queue" in cfg_m and
          "UIApplicationDidFinishLaunchingNotification" in cfg_m and
          "UIApplicationDidBecomeActiveNotification" in cfg_m and
          'armDelay("fallback+4.0s", 4.0)' in cfg_m and
          'armDelay("didFinishLaunching+1.5s", 1.5)' in cfg_m and
          'armDelay("didBecomeActive+1.5s", 1.5)' in cfg_m and
          "0.35 * NS_PER_SEC" not in cfg_m and
          "if (scheduled) return;" in cfg_m and
          "FLEXingRuntimeReadyFlush" in cfg_m and
          'FLEXingTraceLaunch(@"runtime.ready"' in cfg_m,
          "FLEXingConfig 缺少启动期类枚举安全门（启动完成/激活通知后再静默 1.5s，4.0s 兜底，放行写 runtime.ready）")
    check("FLEXingRunWhenRuntimeReady" in df_m and
          "static void FLEXingDFScheduleScans(void) {\n    // 3.10.52" in df_m and
          "dispatch_async(dispatch_get_main_queue(), ^{\n            if (gDFEnabled) FLEXingDFScanAllClasses();" in df_m and
          "@[@2.0, @6.0]" in df_m and
          "dispatch_async(gDFQueue, ^{\n            if (gDFEnabled) FLEXingDFScanAllClasses();" not in df_m and
          "FLEXingRunWhenRuntimeReady" in hider_m and
          "NSArray<NSString *> *names = FLEXingFeedAdCollectClassNames();" in hider_m and
          "dispatch_async(gFeedAdScanQueue" not in hider_m and
          "gFeedAdScanQueue" not in hider_m,
          "启动期扫描（数据过滤 / 信息流兜底隐藏）仍把全量类枚举派到后台队列（须在主线程与 Swift 元数据实例化串行）")
    check("FLEXingRuntimeIsReadyForClassScan()" in lfs_m and
          "FLEXingRunWhenRuntimeReady" in lfs_m and
          "FLEXingRuntimeIsReadyForClassScan()" in lat_m and
          "FLEXingRunWhenRuntimeReady" in lat_m and
          "if (!FLEXingRuntimeIsReadyForClassScan()) return 0;" in lat_m,
          "启动流程跳过 / 开屏终结器仍在 %ctor 阶段直接 objc_getClassList")

    # ── 3.10.53 越狱检测屏蔽通用化：声明式探针目录 + 命中遥测 + 自定义路径 + 目录枚举过滤 ──
    check("FLEXingJBProbePresetPaths" in probes_h and "FLEXingJBProbePresetSchemes" in probes_h and
          "FLEXingJBProbePresetImageTokens" in probes_h and "FLEXingJBProbePresetAlertKeywords" in probes_h and
          "FLEXingJBProbeEnvShouldHide" in probes_h and "FLEXingJBProbeRecordHit" in probes_h and
          "FLEXingJBProbeHitSnapshot" in probes_h and "FLEXingJBProbeHitSummary" in probes_h and
          "FLEXingJBProbePresetPaths" in probes_m and "FLEXingJBProbeRecordHit" in probes_m and
          "__atomic_fetch_add" in probes_m and "__atomic_compare_exchange_n" in probes_m,
          "越狱探针目录 / 命中遥测模块接口不完整")
    check(mk_m.count("Shared/FLEXingJailbreakProbes.m") >= 2,
          "Makefile 未把 FLEXingJailbreakProbes.m 同时加入 Tweak 与管理 App 编译集")
    check(all(tok in probes_m for tok in ("procursus", "trollstore", "palera1n", "checkra1n",
                                          "frida", "cycript", "substitute", "rocketbootstrap",
                                          "com.ikey.bbot", "/etc/master.passwd",
                                          "/etc/fstab", "/var/lib/apt", "/Applications/Installous.app",
                                          "/evasi0n7", "/taurine", "/var/jailbreak.txt",
                                          "/private/vstb_writable_check")),
          "探针目录未覆盖常见 rootless / 越狱工具 / 旧越狱产物 / 写入测试探针")
    check(all(tok in probes_m for tok in ('"SHELL"', "_MSSafeMode", "_SafeMode", "ROOTHIDE", "ROOTLESS",
                                          "DYLD_", "JB_")),
          "环境变量探针未覆盖 SHELL / _MSSafeMode / ROOTHIDE 等")
    check("ifile://" in probes_m and "icy://" in probes_m and "installous://" in probes_m,
          "URL Scheme 探针未覆盖 ifile / icy / installous")
    check("FLEXingJBProbePresetPaths()" in appcfg_m and
          "FLEXingJBProbePresetSchemes()" in appcfg_m and
          "FLEXingJailbreakShieldCustomPaths" in appcfg_h and
          "FLEXingSaveJailbreakShieldCustomPaths" in appcfg_h and
          "JailbreakShieldExtraPaths" in appcfg_m and
          "FLEXingNormalizeJailbreakShieldPaths" in appcfg_m,
          "AppConfig 未把隐藏路径 / Scheme 切到声明式探针目录或缺少自定义隐藏路径接口")
    check(all(tok in jb_m for tok in ("FLEXingJBProbePresetImageTokens", "FLEXingJBProbePresetAlertKeywords",
                                      "FLEXingJBProbeEnvShouldHide", "FLEXingJBProbeRecordHit",
                                      "FLEXingJBProbeHitSnapshot", "FLEXingJBProbeHitSummary",
                                      "FLEXingJBProbeResetHits", "jbshield.hits",
                                      "FLEXingJBSBuildImageTokenTable")),
          "FLEXingJailbreakShield 未接入探针目录 / 命中遥测 / jbshield.hits 汇总")
    check(all(tok in jb_m for tok in ("readdir", "readdir_r", "FLEXingJBSDirEntryNameHidden",
                                      "FLEXingJBSRelativePathHidden", "FLEXingJBSFilterDirectoryResult",
                                      "enumeratorAtURL:includingPropertiesForKeys:options:errorHandler:",
                                      "attributesOfFileSystemForPath:error:", "resourceValuesForKeys:error:",
                                      "UIAlertView", "system", "popen", "chdir")),
          "FLEXingJailbreakShield 缺少目录枚举条目过滤 / 新检测面（UIAlertView、system/popen、chdir、NSURL 资源值）")
    check("FLEXingJBProbeEnvShouldHide" in pack_m and
          "FLEXingJBProbeRecordHit(FLEXingJBProbeKindPath, path)" in pack_m and
          "FLEXingJBProbeRecordHit(FLEXingJBProbeKindEnv, name)" in pack_m and
          "strlen(utf8) < 4" in pack_m,
          "C 层路径过滤未接入共享环境变量判定 / 命中遥测 / 4 字符自定义探针")
    check("FLEXingJBSAlertTextShouldSwallow" in jb_m and
          "FLEXingJBProbePresetAlertKeywords()" in jb_m and
          "FLEXingJBProbeRecordHit(FLEXingJBProbeKindAlert" in jb_m,
          "弹窗屏蔽未切到探针目录关键词或缺少命中遥测")
    check("showJailbreakShieldSettings" in appsettings_m and
          "showJailbreakShieldCustomPathsEditor" in appsettings_m and
          "FLEXingSaveJailbreakShieldCustomPaths" in appsettings_m and
          "FLEXingJBProbePresetPaths" in appsettings_m,
          "设置页缺少通用化说明或自定义隐藏路径入口")
    check("jbshield.hits" in injdiag_m and "越狱屏蔽命中" in injdiag_m and
          "越狱屏蔽命中" in usage_m and "自定义隐藏路径" in usage_m and
          "Docs/JAILBREAK_SHIELD.md" in usage_m,
          "注入诊断 / 使用说明未同步命中摘要与自定义路径说明")
    jailbreak_doc = ROOT / "Docs/JAILBREAK_SHIELD.md"
    check(jailbreak_doc.exists() and
          "检测面" in jailbreak_doc.read_text(encoding="utf-8") and
          "FLEXingJBProbePresetPaths" in jailbreak_doc.read_text(encoding="utf-8") and
          "jbshield.hits" in jailbreak_doc.read_text(encoding="utf-8"),
          "缺少越狱检测屏蔽通用化文档（检测面矩阵 / 探针目录 / 命中诊断）")

    # ── 3.10.54：符号解析兜底（加固进程里 dlsym 取不到 MSHookFunction）+ 命中即时 trace + .jbroot 目录项过滤 ──
    check("FLEXingFindSymbolInLoadedImages" in cfg_h and
          "FLEXingResolveMSHookFunction" in cfg_h and
          "FLEXingResolveSymbol" in cfg_h and
          "FLEXingFindSymbolInLoadedImages" in cfg_m and
          "FLEXingResolveMSHookFunction" in cfg_m and
          "FLEXingResolveSymbol" in cfg_m and
          "FLEXingSymbolInMachOImage" in cfg_m and
          "MH_DYLIB_IN_CACHE" in cfg_m and
          "__LINKEDIT" in cfg_m and
          "nlist_64" in cfg_m and
          "libsubstrate.dylib" in cfg_m and
          "FLEXING_ROOT_PATH_NS" in cfg_m,
          "FLEXingConfig 缺少不依赖 dlsym 的符号解析兜底（已加载镜像符号表 / jbroot dlopen 注入库）")
    check("FLEXingResolveMSHookFunction" in jb_m and
          "FLEXingResolveSymbol(" in jb_m and
          "FLEXingResolveMSHookFunction" in pack_m and
          "FLEXingResolveSymbol(" in pack_m and
          "FLEXingResolveMSHookFunction" in netfilter_m and
          'dlsym(RTLD_DEFAULT, "MSHookFunction")' not in jb_m and
          'dlsym(RTLD_DEFAULT, "MSHookFunction")' not in pack_m and
          'dlsym(RTLD_DEFAULT, "MSHookFunction")' not in netfilter_m,
          "C 层钩子安装仍直接 dlsym(MSHookFunction)（途虎等加固进程取不到会退化成 ObjC hooks only）")
    check("FLEXingJSDladdr" not in jb_m and
          "FLEXingJBSDladdr" in jb_m and
          "FLEXingJBSCImageHidden(info->dli_fname)" in jb_m and
          "FLEXING_JBS_HOOK_C(\"dladdr\"" in jb_m,
          "缺少 dladdr 反篡改屏蔽（dladdr(IMP) 会暴露 FLEXing / substrate 镜像）")
    check('"jbroot"' in jb_m and
          '"dopamine"' in jb_m and
          '"serotonin"' in jb_m and
          '"unc0ver"' in jb_m and
          '"checkra1n"' in jb_m and
          '"palera1n"' in jb_m and
          '"taurine"' in jb_m and
          '"odyssey"' in jb_m,
          "目录项过滤缺少 .jbroot-* / 旧越狱工具名（roothide 会向 App 暴露 .jbroot 目录）")
    check("jbshield.hit" in jb_m and
          "FLEXingJBSLogHotHit" in jb_m and
          'FLEXingJBSLogHotHit(@"path", path)' in jb_m and
          'FLEXingJBSLogHotHit(@"dir", name)' in jb_m and
          'FLEXingJBSLogHotHit(@"env", name)' in jb_m and
          'FLEXingJBSLogHotHit(@"scheme", absolute)' in jb_m and
          'FLEXingJBSLogHotHit(@"proxy"' in jb_m and
          'FLEXingJBSLogHotHit(@"alert"' in jb_m,
          "越狱屏蔽命中缺少即时 jbshield.hit trace（加固 App 启动即崩时看不到 4s 快照）")
    check("FLEXingJBSSanitizeProcessEnvironment" in jb_m and
          "extern char **environ;" in jb_m and
          "FLEXingJBProbeEnvShouldHide(name)" in jb_m and
          'strcasecmp(name, "JBROOT") == 0' not in jb_m and
          "unsetenv(names[i])" in jb_m and
          "FLEXingJBSSanitizeProcessEnvironment();" in jb_m and
          "getenv(kNames[i])" not in jb_m,
          "越狱屏蔽未在武装时遍历 environ 物理脱敏全部探针环境变量（含 JBROOT；3.10.54 用 getenv 判断会被自家 getenv 钩子返回 NULL 导致从未执行）")

    # ── 3.10.55：崩溃现场命中环形缓冲 + 镜像枚举补洞 + 环境直读补洞 ──
    check("FLEXingJBProbeWriteRecentCrashLines" in probes_h and
          "FLEXingJBProbeWriteRecentCrashLines" in probes_m and
          "crash.probe" in probes_m and
          "FLEXING_JB_RECENT_CAP" in probes_m and
          "FLEXingJBRecordRecent" in probes_m and
          "FLEXingJBProbeWriteRecentCrashLines(gFLEXingCrashTraceFD" in cfg_m,
          "崩溃处理器未把最近命中（含 C 钩子）写成 crash.probe trace 行（加固 App 0.5s 闪退时看崩溃前查了什么）")
    check("_dyld_get_image_header" in jb_m and
          "FLEXingJBSDyldGetImageHeader" in jb_m and
          "gJBSBenignImageHeader" in jb_m and
          "FLEXingJBSIteratePhdr" in jb_m and
          "FLEXingJBSPhdrTrampoline" in jb_m and
          "dl_iterate_phdr" in jb_m and
          "FLEXingJBSNSGetEnviron" in jb_m and
          "_NSGetEnviron" in jb_m and
          "gJBSFilteredEnviron" in jb_m and
          "FLEXingJBSScandir" in jb_m and
          "FLEXingJBSBuildFilteredEnviron" in jb_m and
          "FLEXING_JBS_HOOK_C(\"_dyld_get_image_header\"" in jb_m and
          "FLEXING_JBS_HOOK_C(\"dl_iterate_phdr\"" in jb_m and
          "FLEXING_JBS_HOOK_C(\"_NSGetEnviron\"" in jb_m and
          "FLEXING_JBS_HOOK_C(\"scandir\"" in jb_m,
          "镜像枚举 / 环境直读仍有缺口：缺 _dyld_get_image_header 替换、dl_iterate_phdr 过滤、_NSGetEnviron 过滤或 scandir 过滤")
    check("appCaller = strstr(callerInfo.dli_fname" in jb_m and
          "if (!appCaller) return rc;" in jb_m and
          "gOrigDladdr(caller, &callerInfo)" in jb_m,
          "dladdr 钩子未对系统库调用方豁免（会破坏 libsystem_c backtrace / 崩溃栈变 0 帧）")

    # ── 3.10.56：JBROOT 物理脱敏 + 镜像 header/slide 成对伪装且仅限 App 调用方 + kern.procargs2 + 缺失符号日志 ──
    check("FLEXingJBSCallerIsAppCode" in jb_m and
          "if (!FLEXingJBSCallerIsAppCode(__builtin_return_address(0))) return header;" in jb_m and
          "gJBSBenignImageSlide" in jb_m and
          "FLEXingJBSDyldGetImageSlide" in jb_m and
          'FLEXING_JBS_HOOK_C("_dyld_get_image_vmaddr_slide"' in jb_m and
          "return __atomic_load_n(&gJBSBenignImageSlide, __ATOMIC_ACQUIRE);" in jb_m,
          "dyld header/slide 伪装未成对且未限定 App 调用方（3.10.55 全局换 header 会让 libunwind 校验 FDE 失败、崩溃栈 0 帧；只换 header 不换 slide 会算出越界地址）")
    check("FLEXingJBSScrubProcArgs" in jb_m and
          "KERN_PROCARGS2" in jb_m and
          "FLEXingJBSScrubProcArgs(*oldlenp, oldp);" in jb_m and
          "sysctl:kern.procargs2" in jb_m and
          "memchr(bytes + start, '=', probeLimit)" in jb_m,
          "sysctl 钩子未清理 kern.procargs2 原始环境块（可绕过 getenv/environ 直读 JBROOT、DYLD_*）")
    check('missing=%@",' in jb_m and
          "[missing addObject:@(symbolName)]" in jb_m and
          '[missing componentsJoinedByString:@","]' in jb_m and
          "installed=%d missing=%@",
          "jbshield.c-hooks 未列出解析失败的符号名（无法定位 23/24 缺的是哪个补洞钩子）")

    # ── 3.10.57：共享缓存库符号解析兜底（dl_iterate_phdr）+ 坏 PC 崩溃现场寄存器/帧指针回溯 + syscall(SYS_sysctl) 补洞 ──
    check("kSharedCacheLibs" in cfg_m and
          '"/usr/lib/libdyld.dylib"' in cfg_m and
          '"/usr/lib/libobjc.A.dylib"' in cfg_m and
          "dlsym(handle, symbolName)" in cfg_m and
          "FLEXingResolveSymbol" in cfg_m,
          "FLEXingResolveSymbol 未通过 dlopen 共享缓存库（libdyld / libobjc）兜底解析（3.10.56 missing=dl_iterate_phdr 一直装不上，App 直调 dl_iterate_phdr 仍见 .jbroot 镜像路径）")
    check("crash.signal.ctx" in cfg_m and
          "crash.walk.frame" in cfg_m and
          "uc->uc_mcontext->__ss.__pc" in cfg_m and
          "uc->uc_mcontext->__ss.__lr" in cfg_m and
          "uc->uc_mcontext->__ss.__fp" in cfg_m and
          "uc->uc_mcontext->__ss.__sp" in cfg_m and
          "FLEXingCrashWriteStackFrame" in cfg_m and
          "info->si_addr" in cfg_m and
          "<sys/ucontext.h>" in cfg_m,
          "崩溃处理器未在 backtrace 0 帧时输出 ucontext 寄存器（pc/lr/fp/sp）与帧指针回溯（途虎 SIGBUS 跳 0xeee1 时 libunwind 返回 0 帧，拿不到崩点）")
    check("SYS_sysctl" in jb_m and
          "syscall:sysctl:kern.procargs2" in jb_m and
          "syscall:sysctl:kern.proc" in jb_m and
          "FLEXingJBSScrubProcArgs(*ctlOldLen, ctlOld)" in jb_m,
          "syscall 钩子未处理直调 SYS_sysctl（可绕过 sysctl 钩子读取 kern.procargs2 原始环境块 / P_TRACED）")
    check("FLEXingJBSDyldGetAllImageInfos" in jb_m and
          'FLEXING_JBS_HOOK_C("_dyld_get_all_image_infos"' in jb_m and
          "dyld_all_image_infos" in jb_m and
          "inCallerCheck" in jb_m,
          "缺少 dyld_all_image_infos 探针或 FLEXingJBSCallerIsAppCode 重入保护")

    # ── 3.10.58：kern.procargs2 mib 分支顺序修正 + $INODE64 目录枚举钩子 + NSFileManager 枚举器过滤 ──
    check("name[2] == KERN_PROCARGS2" in jb_m and
          "ctlName[2] == KERN_PROCARGS2" in jb_m and
          "name[1] == KERN_PROCARGS2" not in jb_m and
          "ctlName[1] == KERN_PROCARGS2" not in jb_m and
          jb_m.find("name[2] == KERN_PROCARGS2") < jb_m.find("} else if (name[1] == KERN_PROC)") and
          jb_m.find("ctlName[2] == KERN_PROCARGS2") < jb_m.find("} else if (ctlName[1] == KERN_PROC)"),
          "sysctl/syscall 钩子未先判断 name[2]==KERN_PROCARGS2（KERN_PROCARGS2 是 KERN_PROC 的子选择器，按旧顺序永远进不了 scrub 分支，原始环境块继续泄漏 JBROOT/DYLD_*）")
    check('FLEXING_JBS_HOOK_C("readdir$INODE64"' in jb_m and
          'FLEXING_JBS_HOOK_C("readdir_r$INODE64"' in jb_m and
          'FLEXING_JBS_HOOK_C("scandir$INODE64"' in jb_m and
          'FLEXING_JBS_HOOK_C("__getdirentries64"' in jb_m and
          "FLEXingJBSGetDirentries64" in jb_m and
          "entry->d_reclen" in jb_m and
          "memmove(bytes + written, bytes + offset, reclen)" in jb_m,
          "目录枚举未挂 $INODE64 变体与 __getdirentries64（现代 SDK 编译的 App 调 readdir$INODE64，裸 readdir 钩子拦不到，.jbroot-<hash> 目录项直接漏出）")
    check("FLEXingJBSFilteredEnumerator" in jb_m and
          "initWithEnumerator:result urlMode:NO" in jb_m and
          "initWithEnumerator:result urlMode:YES" in jb_m and
          "- (id)nextObject" in jb_m and
          "flexing_skipDescendentsOfEnumerator" in jb_m,
          "NSFileManager enumeratorAtPath:/enumeratorAtURL: 返回值未包过滤枚举器（只检查根路径，逐项枚举仍会吐出 .jbroot-* 目录项）")
    check("code=%d" in cfg_m and "info->si_code" in cfg_m,
          "crash.signal.ctx 未记录 si_code（无法判断 SIGBUS 是坏地址跳转还是对齐/对象错误）")

    # ── 3.10.59：镜像伪装封面表 + libdyld 共享缓存路径 + procargs 自检 + alert.seen + autoShow 抑制 ──
    check("FLEXING_JBS_COVER_MAX" in jb_m and
          "FLEXingJBSCoverNameForIndex" in jb_m and
          "FLEXingJBSCoverHeaderForIndex" in jb_m and
          "FLEXingJBSCoverSlideForIndex" in jb_m and
          "gJBSCoverImageCount" in jb_m and
          "const char *cover = FLEXingJBSCoverNameForIndex(index);" in jb_m and
          "const void *cover = FLEXingJBSCoverHeaderForIndex(index);" in jb_m and
          "return FLEXingJBSCoverSlideForIndex(index);" in jb_m,
          "隐藏镜像仍全部伪装成同一个 Foundation / 同一个 header（镜像名重复 + 名字与 LC_ID_DYLIB 不符即可被反推 hook），缺少按 index 分配的真实系统库封面表")
    check('"/usr/lib/system/libdyld.dylib"' in cfg_m and
          "FLEXingCrashHandlerIsActive" in cfg_h and
          "int FLEXingCrashHandlerIsActive(void)" in cfg_m,
          "FLEXingResolveSymbol 未补 /usr/lib/system/libdyld.dylib（dl_iterate_phdr / _dyld_get_all_image_infos 仍 missing），或未导出崩溃上下文探测接口")
    check("jbshield.audit" in jb_m and
          "procargsLeak=%d imageCovers=%d" in jb_m and
          "FLEXingJBSAuditNativeProcArgsLeak" in jb_m and
          "KERN_PROCARGS2" in jb_m,
          "缺少 kern.procargs2 原始环境残留自检日志（procargsLeak / imageCovers）")
    check("jbshield.alert.seen" in jb_m and
          "FLEXingJBSLogAlertSeen" in jb_m and
          '@"%@ | %@ | %@"' in jb_m and
          "NSStringFromClass(object_getClass(presenter))" in jb_m,
          "未被吞掉的 UIAlertController 未记录 presenter/标题/正文（jbshield.alert.seen），无法判断工行是否弹过风险提示")
    check("currentBundleJailbreakShieldEnabled" in tweak_m and
          "currentBundleJailbreakShieldEnabled = currentBundleAllowsJailbreakShield;" in tweak_m and
          "jbShieldAutoShowBlocked" in tweak_m and
          "flex.autoshow.skipped" in tweak_m and
          "currentBundleShouldAutoShow && !jbShieldAutoShowBlocked;" in tweak_m,
          "Tweak.xm 未在越狱屏蔽开启时抑制启动自动弹出 FLEX 面板（工行 autoShow=YES 1.48s 弹出 level=1999 窗口，7.9s 退后台、8.4s 静默退出）")

    # ── 3.10.60 热修复：回滚 3.10.59 引入农行新闪退的两项高危改动 ──
    # 1) 不再原地覆写 environ 字符串（仅 unsetenv，保留 3.10.58 已验证行为）
    check("memset(entry, 'x', total)" not in jb_m and
          "rawEntries[count]" not in jb_m and
          "for (int i = 0; i < count; i++) unsetenv(names[i]);" in jb_m and
          "3.10.60 回滚说明" in jb_m,
          "3.10.60 未回滚 environ 原地 memset：缓存了 JBROOT/DYLD_* 指针的加载器或风控 SDK 会读到垃圾串崩溃")
    # 2) 不再 hook exit/_exit/abort/kill/raise（恢复 3.10.58 的 25 个 C 钩子集合）
    check('FLEXING_JBS_HOOK_C("exit"' not in jb_m and
          'FLEXING_JBS_HOOK_C("_exit"' not in jb_m and
          'FLEXING_JBS_HOOK_C("abort"' not in jb_m and
          'FLEXING_JBS_HOOK_C("kill"' not in jb_m and
          'FLEXING_JBS_HOOK_C("raise"' not in jb_m and
          "FLEXingJBSLogProcDeath" not in jb_m,
          "3.10.60 未移除 exit/_exit/abort/kill/raise 退出取证钩子：非异步信号安全的 backtrace/ObjC trace 会引入新闪退")

    # ── 3.10.61：工行风控弹窗特征词（3.10.60 真机 jbshield.alert.seen 原文）──
    check(all(k in probes_m for k in ('@"设备环境存在"', '@"隐私信息泄露"',
                                     '@"非法信息攻击"', '@"其他安全设备上使用"')) and
          "3.10.61：工行风控弹窗原文" in probes_m,
          "弹窗关键词表未补工行 3.10.60 真机文案「您的设备环境存在隐私信息泄露和非法信息攻击等风险，为了保护您的账户及资金安全，请您在其他安全设备上使用。」，该弹窗会继续以 jbshield.alert.seen 放行并触发风控主动退出")
    check('@"安全提示"' not in probes_m and '@"账户及资金安全"' not in probes_m,
          "弹窗关键词表混入了银行日常也会使用的宽泛词（安全提示 / 账户及资金安全），会误吞正常业务弹窗")

    # ── 3.10.62：工行「吞掉一个 UIAlertController 后屏幕仍有提示」纯取证（不改屏蔽行为）──
    check("jbshield.present.seen" in jb_m and
          "FLEXingJBSLogPresentedSeen" in jb_m and
          "FLEXingJBSLogPresentedSeen(selfObj, presented)" in jb_m,
          "未吞的非 UIAlertController presented 控制器未记录（jbshield.present.seen）：无法区分自定义 VC 弹窗与 UIWindow 直接显示")
    check("gJBSProcargs2ScrubCount" in jb_m and
          "procargs2Scrub=%d" in jb_m and
          jb_m.count("__atomic_fetch_add(&gJBSProcargs2ScrubCount, 1, __ATOMIC_RELAXED)") == 3,
          "kern.procargs2 经 libc 三处接口（sysctl / sysctlbyname / syscall(SYS_sysctl)）被读取的计数未完整接入 jbshield.hits")
    check("window.level.probe" in tweak_m and
          "currentBundleJailbreakShieldEnabled && self.windowLevel >= 2000" in tweak_m,
          "jbShield 开启 App 的高层級非 FLEX 窗口（level>=2000）未记录 window.level.probe：独立 UIWindow 提示仍不可见")

    # ── 3.10.63：RootHide 黑名单思路对齐（Mach 服务 / sandbox_check / 进程表剔除 / LSApplicationWorkspace）──
    check('FLEXING_JBS_HOOK_C("sandbox_check", FLEXingJBSandboxCheck, gOrigSandboxCheck)' in jb_m and
          'FLEXING_JBS_HOOK_C("bootstrap_look_up", FLEXingJBSBootstrapLookUp, gOrigBootstrapLookUp)' in jb_m and
          'FLEXING_JBS_HOOK_C("proc_pidpath", FLEXingJBSProcPidPath, gOrigProcPidPath)' in jb_m and
          "FLEXingJBSMachServiceNameHidden" in jb_m and
          '"cy:"' in jb_m and '"lh:"' in jb_m and
          "BOOTSTRAP_UNKNOWN_SERVICE 1102" in jb_m,
          "缺少 sandbox_check / bootstrap_look_up / proc_pidpath 钩子：cy:/lh: Mach 服务探测与按 pid 查路径仍裸露")
    check("FLEXingJBSProcCommHidden" in jb_m and
          "*oldlenp = kept * sizeof(struct kinfo_proc);" in jb_m and
          "procs[kept] = procs[i];" in jb_m,
          "sysctl(KERN_PROC) 仍只清 P_TRACED、未从 kinfo_proc 数组压缩剔除 sshd/frida-server 等越狱进程并扣减 oldlenp")
    check('NSClassFromString(@"LSApplicationWorkspace")' in jb_m and
          "FLEXingJBSSchemeTokenShouldHide" in jb_m and
          "applicationsAvailableForHandlingURLScheme:" in jb_m,
          "未 hook LSApplicationWorkspace（canOpenURL / applicationsAvailableForHandlingURLScheme），App 可绕过 UIApplication 查越狱 scheme")
    check('gOrigOpen(rhPathC, O_RDONLY, 0)' in jb_m and
          '@"jbshield.roothide"' in jb_m and
          'RootHideConfig.plist' in jb_m and
          'FLEXING_JBS_HOOK_C("exit"' not in jb_m and
          'FLEXING_JBS_HOOK_C("kill"' not in jb_m and
          "memset(entry, 'x'" not in jb_m,
          "RootHideConfig.plist 未走 gOrigOpen 绕开自家路径隐藏（或引入退出钩子/进程环境原地覆写回退）")

    print(f"\n智能扩展包测试：通过 {passed} 项断言，失败 {len(failures)} 项；Packs/ 方法规则总数 {total_method_rules}（内置整合包 0 静态规则，知识全部以 xapp-* 跨 App 通用模式表达）。")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
