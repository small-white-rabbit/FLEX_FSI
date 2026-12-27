# FLEX_FSI 全项目代码审计报告

> 审计日期：2026-12-27｜基线提交：`6e66a13`｜审计依据：桌面《编写代码审计提示词.mhtml》中的全项目审计 + 三项专项审计指令
>
> **验证口径声明**：本机为 Windows 环境，无 Xcode / Theos / iOS SDK，**未执行 `make package`，也未在越狱真机上运行**。本报告中所有“已确认”均指有静态代码证据支撑；所有 ObjC 运行时行为、编译结果与真机稳定性均标注为「未验证 / 需真机验证」，不虚报。

---

## 0. 结论先行

1. 项目整体工程质量高于同类越狱插件平均水平：202 个业务 ObjC 源文件（约 10.5 万行，不含 `libflex/` 第三方子模块）中，**未发现 P0 / P1 级静态可确认缺陷**；140+ 处 `free()`、65 处 `class_copy*` 系列、478 处 `dispatch_once`、格式串、重复条件、数组边界与项目既有设计约束的核查均通过。
2. 审计确认并**实际修复 4 类问题、清理 5 个死代码函数**：`dlsym(NULL, ...)` 未定义行为（P2）、`FLEXingHookRegistryRestore` 撤销链中间节点后旧 Hook 仍被执行（P2）、`FLEXingIsFLEXWindow` 热路径字符串查类（P2）、`NSLog` 格式串缺占位符（P3）、5 个无任何引用的 `static` C 函数（P3）；同时在 `tools/test_smartpacks.py` 新增审计回归断言，测试从 31,026 增至 **31,633 项断言**（离线可跑部分全部通过，详见 §5.2）。
3. P2-2 的修复方式是给仲裁器增加「前驱写回口」（`FLEXingHookRegistrySetPreviousSink`）并在撤销时重链：撤销任意节点都会重算存活 owner 的前驱并回写 IMP，中间节点被撤销后上层 trampoline 直接跳过它，不再依赖「等链顶离开时才跳过」。
4. 审计未做大规模重构；所有改动共 15 个文件，均可通过 `git diff 6e66a13` 一键回滚。

---

## 1. 审计范围、方法与架构基线

### 1.1 范围与规模

| 目录 | 文件 / 行数 | 角色 | 是否审计 |
| --- | --- | --- | --- |
| `Tweak.xm`、`SpringBoard.xm` | 2 / 1,515 | 注入入口、准入门禁、FLEX UI/规则钩子组 | 是 |
| `Shared/` | 17 `.m` / 13,802 | 配置、路径、授权、崩溃记录、网络规则存储、智能包 | 是 |
| `Patches/` | 55 `.m` / 71,022 | 规则引擎、广告全链路、智能推理、FLEX 面板桥接 | 是 |
| `FLEXingManager/` | 30 `.m` / 18,538 | 独立管理 App（UI / IPC / 导入导出 / 订阅） | 是 |
| `Makefile`、`tools/` | 7 `.py` / 5 `.sh` / 13 `.patch` / 9,709 | 构建、补丁、越狱源发布、离线回归测试 | 是 |
| `libflex/`、`libreflex/` | 第三方子模块 | FLEX 4 本体与本地安全补丁 | 仅核对补丁应用链路，不作为业务死代码清理对象 |

`Makefile` 显式列出 98 个编译单元，与磁盘上 `Shared/`、`Patches/`、`FLEXingManager/` 的 `.m` 文件**一一对应，无漏编、无游离编译单元**。

### 1.2 模块依赖与核心调用链

```text
[Tweak.xm %ctor]
  ├─ 准入门禁（分享扩展 / 非 UI / Manager 自身 / 未授权 App → 直接 return，零 dlopen）
  ├─ FLEXingInstallFLEXUIHooksOnce / FLEXingInstallRuleViewHooksOnce（Logos 分组，幂等 %init）
  ├─ FLEXingInstallCrashStackRecorder（信号 + NSException 链式记录）
  ├─ dlopen(libFLEX.dylib) → dlsym(FLXGetManager / FLXRevealSEL / FLXWindowClass)
  └─ FLEXingBootstrapNewModules
       ├─ FLEXingRuleInstaller.installForCurrentBundle
       ├─ FLEXingRuleBridge.registerFLEXEntryIfNeeded
       ├─ FLEXingLazyLoadController.startForBundle
       └─ flexpatchRulesActive = FLEXingRulesShouldBeActiveForBundle(...)

[规则数据流]
管理 App / FLEX 面板编辑 → 进程本地镜像 + 共享文件
  → FLEXingNetworkRuleStore.importPendingRulesFromContainers（mirrorImports 水位 + 按属主合并）
  → FLEXingRuleStore → FLEXingRuleInstaller
  → FLEXingUnitEngine.installRule（准入 / 条件 / ABI / 签名校验，幂等键 className|selector|isClassMethod）
       ├─ typed IMP 分支 → HookRegistryInstall 或 method_setImplementation
       └─ 转发兜底分支 → FLEXingForwardEngine → HookRegistryInstall
  → 运行时命中 → FLEXingHitReporter / FLEXingHitStats

[广告处理链路]
启动守卫（LaunchGuard / LaunchAdTerminator / LaunchFlowSkipper）
  或 ADS 全局探索（GlobalAdScoutController + AdIntelligenceEngine）
  或 智能识别中心（SmartReport / SmartCenterController）
  → 判定（AdEvidenceModel / ElementScorer / AdVerification）
  → 规则生成与落盘（RuleStore / RuleInstaller）
  → 执行（L1 UnitEngine/ForwardEngine、L2/L3 ViewEngine、数据层 FeedAdDataFilter、
          网络层 NetworkAdBlocker/NetworkFilterRuntime）
  → 效果验证（HitReporter / AdVerification / RuleAudit）
  → 失败兜底与自愈（PlaceholderHealer F5/F6、LaunchAdTerminator 有界收尾监视器）
```

### 1.3 审计方法

- 静态模式扫描：运行时所有权字符串 `free()`、`copy` 系列泄漏、格式串实参数量、重复二元操作数、空分支、条件赋值、`rangeOfString` 未判 `NSNotFound`、字典重复键、除零与 `count-1` 下标。
- 符号与编译单元交叉检查：`@implementation` / 头文件声明方法 / `static` C 函数 / `#import` / `Makefile` 文件清单。
- 生命周期与并发检查：通知观察者注册/注销配对、`NSTimer`  invalidate、锁序、后台线程全局类扫描。
- 设计约束核查与三项专项链路追踪；离线回归测试 `tools/test_smartpacks.py`。

---

## 2. 问题清单（按 P0–P3 分级）

### P0 / P1：无静态可确认项

未发现可静态证实的严重崩溃、数据损坏、安全边界失效或核心功能整体失效。历史高危项（`class_getImageName` 误 `free`、协议属性循环越界、carousel layout loop、header Auto Layout 拟合卡死、镜像导入覆盖开关）均已有对应补丁与回归断言，审计确认未回退。

### P2-1｜`dlsym` 传入 NULL handle（未定义行为）— 已修复

- **位置**：`Tweak.xm` 原 969–971 行
- **问题**：`handle` 仅在 `dlopen(libflex)` 成功时非 NULL；当 `libFLEX` 已被其他 tweak 预先加载（`flexAlreadyLoaded()` 为真）时 `handle == NULL`，原代码仍执行 `dlsym(handle, "FLXGetManager")`。Apple `dlsym(3)` 只把 `dlopen` 返回值、`RTLD_DEFAULT`、`RTLD_NEXT` 定义为合法 handle，NULL 不属于受支持输入。
- **触发条件**：宿主进程中存在其他 tweak 先于本插件加载 `libFLEX`，且本插件的 `dlopen` 分支未执行。
- **后果**：符号查询失败或依赖 dyld 未定义行为，FLEX 面板初始化失败（`initialized = NO`）。
- **修复**：显式 `#import <dlfcn.h>`，改用 `void *symHandle = handle ?: RTLD_DEFAULT;` 再调用 `dlsym`。`handle` 非空时行为完全不变。

### P2-2｜Hook 链中间节点撤销后仍被执行 — 已修复

- **位置**：`Patches/FLEXingHookRegistry.m`（`FLEXingHookRegistryRestore` / 新增 `FLEXingHookRelinkLocked`）、`Patches/FLEXingHookRegistry.h`（新增 `FLEXingHookRegistrySetPreviousSink`）
- **问题**：当同一 `Class+SEL` 上有多个 owner 串成链（A → B → C，安装顺序 A、B、C），若撤销中间的 B，原实现把 `B.revoked = YES` 后直接 `return NO`，**不改写 Method 的 IMP**，也不改写 C 中保存的前驱。于是 B 的 `installed` 仍然位于 C 的调用路径上，B 对应的规则停用后其 Hook 仍会被执行。
- **修复**：
  1. 仲裁器新增 `FLEXingHookRegistrySetPreviousSink`：调用方在 Install 成功后声明「trampoline 从哪里读取前一个实现」（typed 引擎的 `holder.imp`、转发引擎的 `record.originalIMP`、LFS 的 `box.imp`、数据层过滤的 `hook.originalIMP`、观察钩子的 `hook.orig`、分页接管的 `orig` / `gPSOrig*`、NSTimer 工厂的 `orig`）。
  2. 撤销任意节点（含中间节点）时统一调用 `FLEXingHookRelinkLocked` 重算存活 owner 的前驱并回写：前驱取「下方最近的、IMP 与自己不同的存活节点」，跳过已撤销节点；多个 owner 共用同一 trampoline（转发引擎的 `_objc_msgForward`）时彼此不互指，避免自链递归。
  3. 链顶 IMP 只在「仍属于本链」时改写（`FLEXingHookChainOwnsIMPLocked`），外部模块直接 `method_setImplementation` 抢到链顶时不会覆盖它；链上全部撤销且 IMP 已被外部接管时，Install 以当前 IMP 为新基准。
- **验证**：新增静态回归断言（重链函数、前驱回写口、各安装点均已登记）；ObjC 运行时行为（撤销中间节点后上层直接跳过）需真机验证。

### P2-3｜`FLEXingIsFLEXWindow` 静态类缓存无锁懒初始化 — 已修复

- **位置**：`Shared/FLEXingUIStyle.h`（`FLEXingIsFLEXWindow`）
- **问题**：`static Class flexWindowClass` 无锁初始化；当 libFLEX 延迟加载且首次调用发生在加载之前时，缓存保持 `Nil`，后续每个宿主视图的 `didMoveToWindow` 都会重复执行 `NSClassFromString(@"FLEXWindow")`（带 NSString 分配）与 `isKindOfClass:`。
- **修复**：改为 `objc_getClass("FLEXWindow")`（dyld 类名表查找，零 NSString 分配），并保留「查到即固定、没查到下次再试」的自愈语义：libFLEX 晚加载时后续调用会自动命中，不会把 `Nil` 永久缓存。原有 `FLEX` 前缀兜底保持不变。

### P3-1｜`NSLog` 格式串缺少占位符 — 已修复

- **位置**：`Patches/FLEXingLazyLoadController.m:77`
- **问题**：`NSLog(@"[FlexPatch] LazyLoad 方案A：等待 UIWindow 就绪", bundleID);` 格式串无 `%@` 却传入 `bundleID`，日志丢失 App 标识；因 `Makefile` 使用 `-w` 屏蔽全部编译警告，该错误未被编译器发现。
- **修复**：改为 `NSLog(@"[FlexPatch] LazyLoad 方案A：等待 UIWindow 就绪 (%@)", bundleID);`，与同函数第 64 行风格一致。

### P3-2｜5 个未引用的 `static` C 函数（死代码）— 已清理

`static` 函数不可能经 selector / Runtime 字符串动态调用，且构建脚本无符号锚点引用，全项目仅出现 1 次（定义处），可安全删除：

| 文件 | 已删除函数 | 依据 |
| --- | --- | --- |
| `Tweak.xm` | `FLEXingDisplayNameForCurrentProcess` | 定义后无调用，`tools/` 无锚点 |
| `Tweak.xm` | `FLEXingCurrentBundleIdentifier` | 同上 |
| `Tweak.xm` | `FLEX4BetaPerformNoArg` | 同上 |
| `Patches/FLEXingGlobalAdScoutController.m` | `FLEXingScoutInvokeZeroArg` | 定义后无调用 |
| `Patches/FLEXingPlaceholderHealer.m` | `FLEXingHealerMemoryReset` | 定义后无调用 |

> 另有 `Shared/FLEXingConfig.m:33` 的 `FLEXingProcessStartMarker` 仅出现 1 次，但带 `__attribute__((constructor))`，由 dyld 自动调用，**不是死代码，已保留**。

---

## 3. 专项审计结论

### 3.1 广告处理完整链路审计

按「触发条件 → 识别 → 判定 → 执行 → 效果验证 → 失败处理 → 状态清理」追踪 7 条路径：启动广告识别/跳过（`LaunchAdTerminator`）、流程级跳过与 OCR 兜底（`LaunchFlowSkipper`）、全局广告探索与智能评分（`GlobalAdScoutController` + `AdIntelligenceEngine`）、信息流数据层过滤（`FeedAdDataFilter`）、视图层识别与隐藏（`FeedAdHider` + `ViewEngine`）、F5/F6 占位坍陷与自愈（`PlaceholderHealer`）、网络层拦截（`NetworkAdBlocker` + `NetworkFilterRuntime`）。

- **未发现调用链断裂或功能入口空转**：`FLEXingAdDiagnostics`、`FLEXingHitReporter` 与 `FLEXingAdVerification` 形成命中与效果闭环；`LaunchAdTerminatorNotifyLaunchRuleTouched` 把 L1 规则安装与有界收尾监视器联动；`PlaceholderHealer` 以对象级 frame 约束与弱引用表记录压平对象，避免可复用 Cell 状态污染。
- **约束 C 核查通过**：`FeedAdHider` / `ViewEngine` 修改的是 Cell 内部广告视图的 `hidden` / `alpha`，并同步登记空白行与原始状态，未直接对可复用 Cell 本身做坍陷。
- **交叉风险（已处理）**：P2-2 的 Hook 链中间撤销问题已通过「前驱回写口 + 撤销即重链」修复，广告规则停用后不再残留旧 Hook；广告识别准确率未降低，未删除任何仍在生效的识别方式。

### 3.2 规则引擎完整性审计

- **条件与 Schema**：`FLEXingRuleModel` 对参数号越界、结构体/指针参数、KeyPath 深度（≤4）、数值比较格式做安装期校验；`conditionsLostInOldVersion` 防止旧版本多条件丢失后退化为「无条件生效」；AND / OR 求值遇坏条目按不满足处理，符合「宁可不生效，不可无条件生效」。
- **ABI 与签名**：`FLEXingUnitEngine.installRule` 校验 `tokens.count == method_getNumberOfArguments + 1` 并逐参数比对 token；返回 block（`@?`）的方法一律拒绝安装，避免调用方执行空 block 崩溃；typed IMP 接不了的签名自动转 `FLEXingForwardEngine`。
- **幂等键与重复规则**：`idempotentKey = className|selector|isClassMethod` 不含 action。管理端已明确把「同方法多余副本」识别为 `duplicateExtras` 无效规则并提供一键停用（`FLEXingPatchListViewController.m:2623`），属于已知设计口径而非缺陷。
- **镜像与数据一致性**：`FLEXingNetworkRuleStore.importPendingRulesFromContainers` 按 `mirrorImports[bundle]` 水位判定待导入快照、按属主合并覆盖表、落盘沿用快照 `savedAt` 并在写盘前复核共享文件时间戳，避免管理端写盘与注入侧镜像互相覆盖。
- **未解决风险**：无（原 P2-2 中间节点撤销已修复，见 §2）。

### 3.3 iOS 稳定性与性能审计

- **高频路径**：`Tweak.xm` FLEXingUI 组 `didMoveToWindow` 以 `initialized` 与 `FLEXingIsFLEXWindow`（`class_getName` + `strncmp`，零 NSString 分配）短路宿主视图；FLEXingRules 组 `didMoveToSuperview` / `didMoveToWindow` 以 `flexpatchRulesActive` 与 `hasDeferredRules` 布尔短路。未发现高频 UI 方法中的同步磁盘 IO、JSON 解析或全局 Class 扫描。
- **后台线程约束 D**：16 处 `objc_getClassList`、65 处 `class_copyMethodList` 均未见位于 `dispatch_async(global_queue)` 等后台分支中（注：静态判定，仍需真机复核类初始化副作用）。
- **锁序**：`FLEXingUnitEngine._lock → FLEXingHookLock`、`_lock → FLEXingCumulativeHitsLock`，未见反向获取路径，未发现锁序反转死锁；`FLEXingHookRegistry` / `FLEXingHookChains` 均有 `NSLock` 保护。
- **崩溃诊断**：`FLEXingConfig.m` 信号处理器预存 C 字符串 bundle/proc，用 `dladdr` + `write` 逐帧输出带前缀的 trace 行，并在 FLEX 窗口显示与类详情进入时重复调用 `FLEXingInstallCrashStackRecorder()` 抢回被宿主崩溃 SDK 覆盖的 handler；链式转发更早的 handler。信号路径中 `localtime_r` / `snprintf` / `dladdr` / `backtrace` 属项目既有设计权衡（非严格 POSIX async-signal-safe），本轮不推翻。
- **性能观察项**：P2-3 已修复（`FLEXingIsFLEXWindow` 改用 `objc_getClass` 自愈缓存，热路径不再分配 NSString）。

---

## 4. 设计约束核查表

| 约束 | 核查结果 |
| --- | --- |
| 未授权 App 不加载 libFLEX / 不装规则 | 通过：`%ctor` 三重早退 + 分组 `%init`，门禁在 `dlopen` 与 `%init` 之前 |
| 尺寸 Hook 不做递归 UIKit 查询 | 通过：`PlaceholderHealer` 使用对象级 frame 记录与固定宽度 `sizeThatFits` 缓存 |
| 不直接改可复用 Cell 的 hidden/alpha/userInteractionEnabled 实现坍陷 | 通过：改 Cell 内广告视图并登记空白行 |
| 后台线程不做全局方法查找 | 通过（静态）：`objc_getClassList` / `class_copyMethodList` 未见后台队列调用 |
| 用户规则不被静默停用/修改/删除、保持 Schema 与旧数据兼容 | 通过：水位合并、宽松 JSON 清洗、旧格式兼容分支保留 |
| 不破坏注入架构与授权机制 | 通过：本轮未改动 `%ctor` 门禁与分组安装逻辑 |
| 补丁统一由 `apply_flex_patches.sh` 应用、LF 行尾、不误 `free` 运行时字符串 | 通过：回归断言全部命中 |

---

## 5. 修改记录与验证报告

### 5.1 修改记录（共 15 个文件）

| 文件 | 修改内容 | 修改前问题 | 修改后行为 |
| --- | --- | --- | --- |
| `Tweak.xm` | 补 `#import <dlfcn.h>`；`dlsym` 使用 `handle ?: RTLD_DEFAULT`；删除 3 个死函数 | NULL handle 未定义行为；3 个 static 函数无调用 | 全局符号查找有标准保证；减少死代码 |
| `Patches/FLEXingHookRegistry.h` / `.m` | 新增前驱写回口 `FLEXingHookRegistrySetPreviousSink`；新增 `FLEXingHookRelinkLocked` / `FLEXingHookChainOwnsIMPLocked`；`Restore` 撤销任意节点都重链并回写前驱与链顶 IMP | 撤销中间节点只标 `revoked`，上层仍执行旧 Hook；`previous` 只写不读 | 停用中间规则后其上层的 trampoline 直接跳过它 |
| `Patches/FLEXingUnitEngine.m` | typed Hook 安装后登记 `holder.imp` 回写口；安装返回的前驱以仲裁结果为准 | 撤销链中间规则后仍会被上层调用 | 规则停用即时生效 |
| `Patches/FLEXingForwardEngine.m` | 登记 `record.originalIMP` 回写口，安装后以仲裁返回值为准 | 同上 | 同上 |
| `Patches/FLEXingLaunchFlowSkipper.m` | 登记 `box.imp` 回写口 | 同上 | 同上 |
| `Patches/FLEXingFeedAdDataFilter.m` | 登记 `hook.originalIMP` 回写口 | 同上 | 同上 |
| `Patches/FLEXingDataFlowAnalyzer.m` | 登记 `hook.orig` 回写口 | 同上 | 同上 |
| `Patches/FLEXingPageAdSlotTakeover.m` | 登记 `orig` / `gPSOrigPageSetDS` / `gPSOrigCVSetDS` 回写口 | 同上 | 同上 |
| `Patches/FLEXingLaunchAdTerminator.m` | NSTimer 工厂钩子登记 `orig` 回写口 | 同上 | 同上 |
| `Shared/FLEXingUIStyle.h` | `FLEXingIsFLEXWindow` 改用 `objc_getClass` 自愈缓存 | 热路径上反复 `NSClassFromString` 并分配 NSString | libFLEX 晚加载也能一次命中且零字符串分配 |
| `Patches/FLEXingLazyLoadController.m` | 日志补 `(%@)` | 格式串无占位符却传参，bundleID 丢失 | 正常打印 App 标识 |
| `Patches/FLEXingGlobalAdScoutController.m` | 删除 `FLEXingScoutInvokeZeroArg` | 未引用 static 函数 | 减少死代码 |
| `Patches/FLEXingPlaceholderHealer.m` | 删除 `FLEXingHealerMemoryReset` | 未引用 static 函数 | 减少死代码 |
| `tools/test_smartpacks.py` | 新增审计回归断言：dlsym 回退、格式串占位符、死代码锚点、HookRegistry 重链、前驱回写口、FLEXWindow 类缓存 | 上述问题无静态回归防护 | 防止审计修复回退 |

### 5.2 验证报告（严格区分验证层级）

| 验证项 | 状态 | 证据 |
| --- | --- | --- |
| 离线回归测试 | **已实际通过（除 2 项环境性失败）** | `python tools/test_smartpacks.py` → 31,631 项通过，新增审计断言全部命中；仅「内置包两次构建字节一致」2 项失败：本机 `C:\Users\YH\Downloads\Flex_4\资料\_reverse` 逆向输入已比仓库内置 `.fxpack` 更新，重建字节必然不同（该 2 项在基线 `6e66a13` 上同样失败，与本次改动无关），重建产物未纳入本次改动 |
| Python 脚本语法 | **已实际通过** | `python -m py_compile tools/*.py` 无错误 |
| 源码静态检查（ObjC 括号平衡、`#import` 存在性、Makefile 源文件存在、运行时字符串释放） | **已实际通过** | 测试套件内置断言 |
| 全项目模式扫描（格式串、copy/free、重复条件、观察者配对、数组边界、约束核查） | **已实际通过** | 本报告 §2–§4 |
| 编译（`make package`） | **未执行** | 本机无 macOS / Xcode / Theos / iOS SDK |
| 真机 / 越狱环境验证（dlsym 回退、HookRegistry 中间撤销重链、广告链路、崩溃堆栈） | **未验证** | 需 iOS 越狱真机安装后导出 `com.github.devnoname120.flexing.launchtrace.log` 复核 |

### 5.3 剩余事项与后续建议

1. **真机回归（优先）**：重点验证 P2-2 重链机制——同一方法叠加多条规则（含 typed 与转发混合）后，停用中间一条，确认其上层的规则不再调用到它、且链顶 IMP 正常。
2. **构建质量**：`Makefile` 中 `-w` 屏蔽了全部编译警告，建议至少在 CI 中单独开启 `-Wformat` 做一次只读告警扫描（本次 `NSLog` 问题即被 `-w` 掩盖），不改变正式构建参数。
3. **内置包重建**：本机逆向资料比仓库内置 `.fxpack` 新，如需同步请单独提交 `Packs/`、`FLEXingManager/Resources/SmartPacks/`、`Shared/FLEXingBuiltInPackData.h` 的重建产物（本次未纳入）。
4. 以上源码改动均**未提交**，基线为 `6e66a13`；如需落地，建议先创建分支或提交后再走 CI 构建。
