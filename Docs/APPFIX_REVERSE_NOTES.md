# AppFix（cn.llld.appfix 1.2.21）逆向分析：它如何进入系统 App

分析对象：`cn.llld.appfix_1.2.21_iphoneos-arm64.deb`（应用修改器，作者「来了老弟」）。
方法：deb → ar → control.tar.gz / data.tar.lzma → Mach-O（fat/arm64、chained fixups）解析 + ObjC 类/方法表提取 + capstone 反汇编 + 字符串/符号交叉引用。全程只读离线分析。

---

## 1. 包结构与定位

| 文件 | 说明 |
| --- | --- |
| `/var/jb/Applications/appfix.app/appfix` | 管理 App（thin arm64，1,002,400 B，57 个 ObjC 类） |
| `/var/jb/Library/MobileSubstrate/DynamicLibraries/AppFixGuard.dylib` | 注入端（fat arm64/arm64e，724,800 B，12 个 ObjC 类） |
| `/var/jb/Library/MobileSubstrate/DynamicLibraries/AppFixGuard.plist` | 注入过滤器（二进制 plist） |
| `control` | `Depends: firmware (>= 14.0), ellekit \| mobilesubstrate`，`Architecture: iphoneos-arm64` |
| `postinst` / `prerm` | 只建目录、chown mobile、`uicache -p`，**没有任何注入相关的脚本动作** |

定位：Flex3 思路重写的运行时修改器（规则 = 类/方法 + 参数改写 + 返回值改写 + 自研脚本引擎 + 视图层级解析 + Flex3 配置导入），并附带「防注入加固」（写 Choicy 配置）。

---

## 2. 进入系统 App 的核心答案

### 2.1 过滤器：只有 `com.apple.UIKit` 一个条目

`AppFixGuard.plist` 反序列化后**全部内容**就是：

```plist
{ Filter = { Bundles = ( "com.apple.UIKit" ); }; }
```

没有 `Executables`，没有 `Classes`，没有枚举任何系统应用 bundle id（没有 `com.apple.Preferences` / `com.apple.mobilephone` / `com.apple.springboard` …）。

而 AppFix 确实在系统应用里工作：`control` 描述明写「系统应用，用户应用，越狱应用的调整工具」；更新日志里有「把电话的 keypadTab 改成 NO」「解析在桌面（SpringBoard）自己的进程里进行」「应用列表补上 /System/Library/CoreServices 扫描，SpringBoard 等系统应用可以选中了」。

**结论：在这个越狱环境（roothide / ellekit 系 TweakLoader）里，`Filter.Bundles` 里的 `com.apple.UIKit` 就是「所有链接了 UIKit 的进程」的通配过滤器**——系统应用同样链接 UIKit，所以一样会被加载。AppFix 根本不靠「按 bundle id 枚举系统应用」进入系统 App。

> 对照本工程：`FLEXing.plist` 第一行就已经是 `com.apple.UIKit`（`tools/flex4-autoflex-option-a.py` 注释也写着 "rootless-safe UIKit/UIKitCore framework filter"），3.10.42~3.10.44 又追加了 40+ 系统应用 id。也就是说：**过滤器这一层本工程早就满足了**；系统 App 里没有 `ctor.reached`，问题不在「注入器没匹配到」。

### 2.2 注入端（AppFixGuard.dylib）的设计

**零越狱库依赖**（`LC_LOAD_DYLIB` 全部是系统库）：

```
/usr/lib/libobjc.A.dylib
Foundation / CoreFoundation / UIKit / AudioToolbox / CoreGraphics / libSystem.B
```

没有 `libsubstrate`、`libellekit`、`libhooker`。导入的运行时符号清一色 libobjc 原生 API：

```
method_setImplementation        imp_implementationWithBlock
class_addMethod                 class_getInstanceMethod
class_getMethodImplementation   class_getImageName
class_copyMethodList / class_copyIvarList / class_copyPropertyList
method_getName / method_getTypeEncoding / method_copyReturnType / sel_getName
```

**入口**：没有 `+load`，只有 `__init_offsets` 里的一个 constructor（`0x5e50`），依次调用
`[[AFXGuardOverride sharedOverride] startIfEnabled]` 和 `[[AFXGuardDumper sharedDumper] startIfRequested]`。

**Hook 手法**（`AFXGuardForward`）：
`installOnClass:selector:strategy:returnKind:returnValue:argumentOverrides:conditions:imageFit:imageScale:hitHandler:actionScript:logHandler:reason:`
与 `takeOverForwardInvocationOnClass:className:classMethod:reason:` —— 用 `class_addMethod` + `imp_implementationWithBlock` + `method_setImplementation` 接管 `forwardInvocation:` 一类转发路径来实现「替换实现 / 原方法后改返回值 / 只统计调用 / 改参数 / 命中条件」，**完全绕开 MSHookMessageEx**。

**自我门禁**：guard 在任意 UIKit 进程里加载后只读自己的配置（`dictionaryWithContentsOfFile:`），
`resolveBundleID` 取 `NSBundle.mainBundle.bundleIdentifier`（带路径回退），没有该 bundle 的规则就直接返回，什么都不做。所以「全局注入」是安全的。

**多候选路径（关键）**：

| 用途 | 候选路径 |
| --- | --- |
| 配置 | `/var/jb/var/mobile/Library/Preferences/cn.llld.appfix.plist`、`/var/mobile/Library/Preferences/cn.llld.appfix.plist` |
| 状态 | `/var/jb/var/lib/appfix/status`、`/var/lib/appfix/status`、自身容器 `Library/Caches/appfix-status`、`/var/mobile/Library/Caches/appfix-status` |
| dump | `/var/jb/var/lib/appfix/dumps`、`/var/lib/appfix/dumps`、容器 `Library/Caches/appfix-dump`；App 侧还会扫 `/var/mobile/Library/Caches`、`/var/mobile/tmp`、`/private/var/mobile/tmp`、`/tmp` |
| verbose | `/var/jb/var/lib/appfix/verbose`、`/var/lib/appfix/verbose` |

**跨进程协作**：
- Darwin 通知 `cn.llld.appfix.dump` / `cn.llld.appfix.respring`；
- 回跳 `openURL:("appfix://dump-done")` / `appfix://?bundle=..&token=..`；
- 解析结果分块落盘（`classes.plist` / `views.plist` / `meta.plist` / `attempt.plist`、`classes-%lu.plist`），「注入端分 4 轮补装」，大进程（SpringBoard）最多真扫两次后停手，避免反复注销/OOM；
- 状态文件三阶段：`classes/plist/windows/attempts/finished/stage/giveUp`。

### 2.3 管理 App 侧：容器发现 + 权限 + 进程控制

**显式覆盖系统应用容器**（字符串原文）：

```
/var/mobile/Containers/Data/Application
/var/mobile/Containers/Data/InternalApplication
/var/mobile/Containers/Data/SystemApplication
.com.apple.mobile_container_manager.metadata.plist
MCMMetadataIdentifier
```

即：扫 `Data/Application`、`Data/InternalApplication`、`Data/SystemApplication` 三处容器，读容器内
`.com.apple.mobile_container_manager.metadata.plist` 的 `MCMMetadataIdentifier` 反推容器属主 bundle id；
配合 `dataContainerRootForBundleID:` / `candidateDirsForBundleID:` / `containerStatusDirectoryForBundleID:` / `promoteDumpAtDirectory:bundleID:` / `metaForBundleID:` 等把注入端写在容器里的状态/dump 汇总回来。

**entitlements（从主二进制内嵌 XML 提取，比本工程多出 7 项）**：

```
get-task-allow
application-identifier = cn.llld.appfix
platform-application
com.apple.private.security.no-container = true
com.apple.private.security.container-required = false
com.apple.private.security.container-manager = true
com.apple.private.security.storage.AppDataContainers = true
com.apple.security.exception.files.absolute-path.read-write = [ "/" ]
com.apple.private.skip-library-validation = true
com.apple.lsapplicationworkspace.rebuildappdatabases = true
com.apple.private.mobileinstall.allowedSPI = [ Browse, Install ]
```

`files.absolute-path.read-write = /` + `container-manager` + `AppDataContainers` 正是它能跨进系统应用容器（`SystemApplication`）读写状态文件、能读别的 App 容器 metadata 的前提；`rebuildappdatabases` 用于刷新应用数据库。

**进程控制（`AFXProcessControl`）**：
`sysctlProcessIDsForBundleID:bundlePath:`（sysctl 找 pid）、`springBoardServicesPIDForBundleID:`、
`killBundleID:bundlePath:relaunchAfter:verifiedCompletion:`、`launchBundleID:`（`launchAppWithBundleID:` / `openApplicationWithBundleID:`）、`requestSpringBoardRespring`（+ guard 内 `_relaunchSpringBoardNow`）、`refusalReasonForBundleID:` / `canKillBundleID:`。
「解析/生效」流程 = 写配置 → 结束目标 App → 拉起 → guard 在目标进程里读配置、装规则、写状态 → 管理 App 从候选目录汇总。

**Choicy 集成（`AFXChoicyManager`）**：读写 `com.opa334.choicyprefs.plist` 的
`appSettings` / `customTweakConfigurationEnabled` / `allowDenyMode` / `deniedTweaks`，
原配置备份到 `cn.llld.appfix.choicy`；`hardenBundleID:error:` / `hardenBundleIDs:error:` / `clearBundleID:error:` / `unprotectedFrom:denied:` / `deniedNamesToAdd` / `choicyStatus`。
这是「防注入加固」：把目标 App 配成白名单，只允许 AppFixGuard 进入，其它 tweak 全部拦掉。

**注入工具/反调试探测**：工具名 `flex.dylib / flexall / flexing / flexlist / flexloader / libflex / fridagadget / frida-agent / libfrida / cycript / cynject / revealserver / dumpdecrypted / classdump / class-dump / headerdump`；可疑类 `FLEXManager / FLEXExplorerViewController / FLEXWindow / FLEXNetworkObserver / FLEXLoader / FLEXing / FLEXListManager / FLEXListLoader / RDTRevealLoader / CycriptManager`；原因字段 `debuggerAttached / suspiciousImage / suspiciousClass / injectionListHit / markerDetection / ordinaryTweakIgnored`；还检查 `ptrace` / `DYLD_INSERT_LIBRARIES`。

**脚本引擎**：自研安全求值器（`AFXGuardScriptParser/Program/Engine`，1.2.4 起弃用 JavaScriptCore），
支持 `let / if / forEach / vibrate() / toast() / log() / call() / prop() / hide()` 等，禁用 `runCmd / killApp / relaunchApp`。

---

## 3. 与本工程的逐项对照

| 维度 | AppFix | FLEXing（3.10.44） | 差异影响 |
| --- | --- | --- | --- |
| 注入过滤器 | 仅 `com.apple.UIKit` | `com.apple.UIKit` + `UIKitCore` + springboard + 40+ 系统 App id | 过滤器都已满足「UIKit 通配」，**枚举系统 App id 无额外收益** |
| 注入端依赖 | 仅系统库，零 substrate/ellekit | `Makefile` 强链接 `-lsubstrate` | 系统 App 进程里若 `libsubstrate.dylib` 解析/加载失败 → 整个 dylib 不加载 → 连 `ctor.reached` 都没有 |
| Hook 方式 | libobjc `method_setImplementation` / `imp_implementationWithBlock` / `class_addMethod` + forwardInvocation 接管 | `MSHookMessageEx`（substrate）+ 弱符号兜底 | 同上；libobjc 原生 API 不依赖越狱库 |
| 配置读取 | 多候选：jbroot 路径 + 真实 `/var/mobile/...` 路径 | tweak 侧 `ROOT_PATH_NS`（单一 jbroot 路径） | 系统 App 进程里 jbroot 路径若解析/沙盒不同 → 读不到「已启用」→ 不弹面板 |
| 状态/诊断落盘 | 自身容器 + 共享目录多候选；管理端扫 `Data/Application`、`Data/InternalApplication`、`Data/SystemApplication`，用 `MCMMetadataIdentifier` 反推属主 | 写自身容器 + 共享兜底；管理端只扫 `Data/Application`（`FLEXingConfig.m` L129/L764、`FLEXingAppContainerPreferencePaths` L126-135） | 即便系统 App 进程**已注入并写了 trace**，管理端也扫不到 → 诊断页「零记录」 |
| 管理 App 权限 | +`container-manager`、+`files.absolute-path.read-write=/`、+`skip-library-validation`、+`rebuildappdatabases`、+`mobileinstall.allowedSPI`、`container-required=false`、`get-task-allow` | `platform-application`、`no-sandbox`、`AppBundles`、`AppDataContainers`、网络/CommCenter | 读 `Data/SystemApplication` 容器可能被沙盒 EACCES 拦下 |
| 进程控制 | sysctl + SBS + kill/relaunch + respring 通知 | 有 `FLEXingAppLauncher`（打开 App），但无「杀进程/强拉/注销」组合拳 | 系统 App 冷启动验证更麻烦 |
| 防注入/反探测 | Choicy 加固 + 工具探测 + 反调试 | 无（也不需要） | 非本次问题 |

---

## 4. 可学习的改造建议（按性价比排序）

### 优先级 1：让 tweak 能在系统 App 进程里「活下来」
- `FLEXing.dylib` **去掉 `-lsubstrate` 强链接**（或改为弱链接 + 运行时 `dlsym` 兜底），Hook 安装改走 libobjc 原生
  `method_setImplementation` / `imp_implementationWithBlock` / `class_addMethod`（`Patches/FLEXingUnitEngine.m` 已有 `MSHookMessageEx` 弱声明先例）。
- 这样 dylib 的 `LC_LOAD_DYLIB` 只剩系统库，与 AppFixGuard 一致，系统 App 进程 dlopen 成功率最高。

### 优先级 2：把「诊断盲区」补上（能立刻判断到底有没有注入）
- `FLEXingConfig.m` 的 trace 扫描根 `containerRoots`（L129、L764、L768）与 `FLEXingAppContainerPreferencePaths`（L126-135）追加：
  `/var/mobile/Containers/Data/SystemApplication`、`/var/mobile/Containers/Data/InternalApplication`（及其 `/private/var/...` 变体）；
  扫到容器后读 `.com.apple.mobile_container_manager.metadata.plist` 的 `MCMMetadataIdentifier` 反推 bundle id，用于「五、已启用但没有注入记录的 App」匹配。
- 手动一锤定音的验证：打开某个系统 App（如「设置」）后，直接用 Filza/SSH 看
  `/var/mobile/Containers/Data/SystemApplication/*/Library/Preferences/com.github.devnoname120.flexing.launchtrace.log`
  是否存在。**有 → 注入成功，只是管理端扫不到/UI 没加载；没有 → 进程里根本没加载 dylib，唯一变量就是 `-lsubstrate`。**

### 优先级 3：tweak 侧配置读取走多候选
- `FLEXingPreferencesPath()` 之外，在 `FLEXingIsBundleEnabled` / `FLEXingShouldAutoShowBundle` / 规则存储读取时按
  「jbroot 路径 → 真实 `/var/mobile/Library/Preferences/...` 路径」顺序回退（与 AppFixGuard 的双路径一致），
  避免系统 App 进程里 jbroot 解析差异导致「已启用」读成未启用。

### 优先级 4：管理 App entitlements 补齐（视越狱环境是否放行）
- `FLEXingManager.entitlements` 追加：`com.apple.private.security.container-manager`、`com.apple.security.exception.files.absolute-path.read-write = ["/"]`、`com.apple.private.skip-library-validation`、`com.apple.private.security.container-required = false`、`com.apple.private.security.no-container`、`com.apple.lsapplicationworkspace.rebuildappdatabases`（`get-task-allow` / `mobileinstall.allowedSPI` 视签名方式取舍）。
- 注意：roothide 下这些 entitlement 能否生效取决于安装时是否被授予（平台签名/自签差异），需要真机验证；补了也不会更差。

### 优先级 5：过滤器不用再枚举
- `FLEXing.plist` 保留 `com.apple.UIKit` / `com.apple.UIKitCore` / `com.apple.springboard` 即可；
  40+ 系统 App id 与 `syncSystemAppInjectionFilter` 可以保留（无害），但不应再当作「注入失败」的原因去排查。

### 可选（体验/稳定性）
- 学 AppFix 的「4 轮补装 + 分块落盘 + 大进程最多扫两次就停手」防止 SpringBoard 解析时反复注销；
- 学「进程控制」组合拳：sysctl 找 pid → 杀目标 App → 拉起 → 回读状态文件；
- 学「状态写自身容器 + 共享目录多候选，管理端按候选收集」。

---

## 5. 结论

1. **AppFix 进入系统 App 没有黑魔法**：注入器（roothide/ellekit TweakLoader）对 `com.apple.UIKit` 过滤器就是「所有 UIKit 进程」通配；本工程 `FLEXing.plist` 早就包含这一条。
2. AppFix 比本工程强在「进入之后」：**注入端零越狱库依赖（不链 substrate，改用 libobjc 原生 API）**、**配置/状态多候选路径**、**管理端显式扫系统应用容器 + MCMMetadataIdentifier**、**管理 App 权限更宽**。
3. 因此系统 App「无面板、无诊断」最可能的两个断点：
   - 断点 A：`FLEXing.dylib` 因 `-lsubstrate` 在系统 App 进程里加载失败 → 连 `%ctor` 都没进；
   - 断点 B：dylib 已加载但（a）管理端扫不到 `Data/SystemApplication` 容器里的 trace，（b）tweak 侧读不到 jbroot 下的「已启用」偏好 → 不加载 FLEX UI。
4. 建议先用「优先级 2」的手动检查（直接看系统 App 容器里有没有 launchtrace.log）区分 A/B；再决定是否按优先级 1~4 做最后一轮改造，或按原约定全面放弃系统应用注入并清理相关入口。
