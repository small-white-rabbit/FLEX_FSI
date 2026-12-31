# RootHide Manager 黑名单模式逆向分析与 FLEX 共存路线

> 日期：2026-12-31 · 对应版本：3.10.63
> 分析对象：`com.roothide.manager_1.4.1_iphoneos-arm64e.deb`（SHA 包内 `RootHide` 402,432 字节，arm64e）
> 交叉核对源码（均为官方开源仓库，HEAD 拉取）：
> - `github.com/roothide/RootHideManagerApp`（配置端）
> - `github.com/roothide/Bootstrap`（`AppEnabler.m`、`AppViewController.m`）
> - `github.com/roothide/Bootstrap-basebin`（`launchdhook`、`roothidehooks`、`dyldhook`、`preload`、`uicache`、`common`）
>
> 本地逆向中间产物在 `_re_roothide/`（已加入 `.gitignore`，不入库、不推送）。

---

## 1. deb 解包结论：管理器本身不注入任何东西

`com.roothide.manager_1.4.1` deb 内**只有** `Applications/RootHide.app/RootHide`（UI 管理器）和图标、本地化、`varCleanRules.json`，**不包含任何动态库或钩子可执行体**。

- `postinst`：仅 `uicache -p /Applications/RootHide.app`、杀 `RootHide`、修正 `/var/mobile/Library/RootHide` 权限为 `501:501`。
- 配置读写（`RootHide/AppDelegate.m` 第 18–30 行）：
  - 文件：`<jbroot>/var/mobile/Library/RootHide/RootHideConfig.plist`
  - 键：`appconfig`（字典：`bundleID -> Bool`）、`blacklistDisabled`（Bool）、`settings`（内含 `whitelistMode`）。
- 黑名单开关动作（`RootHide/BlacklistViewController.m` 第 306–394 行）：
  1. 若 `blacklistDisabled == YES`，直接提示不支持；若存在 `<jbroot>/.thebootstrapped` 则提示「当前环境默认已将应用加入黑名单，只需在 Bootstrap 的 AppList 中关闭此应用的插件注入」。
  2. 若 `<UUID>/` 下存在 `.appbackup`、`App.app.appbackup` 或 `App.app/.jbroot`，直接拒绝开启并提示：「此应用已通过 Bootstrap 启用插件注入，请先在 Bootstrap 的 AppList 中关闭它。」
  3. 通过后只做一件事：写 `appconfig[bundleID] = switch.on`，然后 `killAllForBundle(app.bundleURL)` 杀掉该 App。

**结论：真正的隐藏全部由 roothide 系统底座（launchdhook + jailbreakd + 各系统守护进程内插件）根据 `RootHideConfig.plist` 与进程黑名单表执行，管理器只改一个 plist。**

---

## 2. 为什么 Choicy「禁止插件注入」≠ RootHide「黑名单」

真机对照实验（2026-12-31）：

| 环境设置 | 工商银行 ICBC | 途虎 Tuhu |
|---|---|---|
| Choicy 对该 App **完全禁止注入** | **仍检测到越狱** | **正常可用** |
| Choicy **自定义白名单**（无论允许还是禁用途虎的勾选） | — | **都闪退** |
| RootHide Manager **黑名单**指定该 App | **正常可用** | — |

这两条现象拼出了精确因果：

1. **途虎检测的是「注入加载机制本身」，不是 FLEXing。**
   Choicy 自定义白名单下，即使勾掉 `FLEXing.dylib`，roothide 的注入链（launchd `posix_spawn` 插入的 `DYLD_INSERT_LIBRARIES`、ellekit / `libinjector` / `roothideinit` 预载链）仍然进入进程。途虎加固壳探测到这条注入链存在，就执行坏 PC 自毁（此前 trace 中 `pc=lr=fp=fault=0xfa`、`code=1` 的 `BUS_ADRALN`）。只有 Choicy 彻底关闭注入（`DYLD_INSERT_LIBRARIES` 为空或不含注入器）才正常。**因此途虎不应继续在 FLEXing jbShield 里修。**

2. **工行检测的是「越狱系统环境对客户端暴露的面」，Choicy 只关了 dylib 注入，没关这些面。**
   Choicy 只控制「往不往进程里塞 tweak dylib」。它不会让 launchd / lsd / cfprefsd / SpringBoard 把工行当成「不可信黑名单客户端」过滤查询结果，也不会收回 launchd 对 `cy:`/`lh:` 的 `mach-lookup` 沙盒自动放行。RootHide 黑名单恰好是**改系统守护进程与沙盒层行为**，所以 Choicy 全禁治不了工行，黑名单能治。

---

## 3. RootHide 注入模式（AppList 开启）的物理与加载机制

理解黑名单前，先看它「允许插件注入」时怎么干（源码：`Bootstrap/AppEnabler.m`、`Bootstrap/AppViewController.m`、`uicache/exepatch.c`、`launchdhook/main.m`、`preload/prelib.m`、`dyldhook/src/main.c`）：

1. **改 App 包目录**：
   - 备份原包为 `App.app.appbackup` 并写同级 `.appbackup` 版本标记；
   - 创建软链接 `App.app/.jbroot` → 真实 jbroot 根目录（`AppEnabler.m` 第 193、216 行）；
   - 放置 `.prelib`（`preload.dylib` 二进制）与 `.rebuild`（含 `sb_token` 沙盒扩展 token 的 plist）。
2. **Mach-O 二进制级 patch（`uicache/exepatch.c`）**：
   - 生成 `.tweaked` 与 `.original`：在 Mach-O `__LINKEDIT` 与 load commands 中**插入一条 `LC_LOAD_DYLIB` 命令，库名为 `@loader_path/.prelib`**（`BOOTSTRAP_INSTALL_NAME`），放在 `first_dylib` 位置，并把后续所有库的 ordinal、chained fixups import 表、indirect symbol 表的 `lib_ordinal` 全部 +1，最后重签名（`appatch`）。**这意味着注入入口是主二进制的加载命令，不是普通 DYLD 列表。**
3. **launchd `posix_spawn` 拦截（`launchdhook/main.m` `new_posix_spawn`）**：
   - 若存在 `.tweaked` 且 `.original`：先用 `clonefile(tweaked, path, 0)` 临时把可执行文件替换成 `.tweaked`，`posix_spawn` 后再用 `link(.original, path)` 恢复。
   - 把 `<App目录>/.prelib` 放到 `DYLD_INSERT_LIBRARIES` 最前面，设置 `__SANDBOX_EXTENSIONS`（`generate_sandbox_extensions` 生成的对 `<jbroot>` 的读与执行扩展 token）。
4. **进程内极早期执行（`.prelib` 与 `dyldhook`）**：
   - `dyldhook_init` 在 dyld 主入口前从内核参数 `envp` 里读 `__SANDBOX_EXTENSIONS` 调 `__sandbox_ms("Sandbox", 6, ...)` 消费，**让 App 沙盒放行读取 jbroot**。
   - `.prelib` 构造函数读 `.rebuild` 里的 `sb_token` 再 `unsandbox`，并 `dlopen("@executable_path/.jbroot/basebin/bootstrap.dylib")` 加载 roothide 路径拦截层（`common/interpose.c` 通过 `S_INTERPOSING` section 重绑定）。

---

## 4. RootHide 黑名单模式到底屏蔽了什么（逐条源码级清单）

黑名单生效前提：**Bootstrap AppList 对该 App 关闭**（恢复原包、去掉 `App.app/.jbroot`、`.prelib`、`.tweaked`）+ **`RootHideConfig.plist` `appconfig[bundleID]=YES`**。

此时在 launchd 与系统守护进程里发生以下七件事：

| 层面 | 机制 | 源码位置 |
|---|---|---|
| ① 沙盒（内核 MAC 层） | 黑名单进程没有 `.prelib` / `bootstrap.dylib`，launchd 仍会因 `is_tweaked_app` 判断加 `.prelib`，但 App 包已还原所以 `is_tweaked_app=NO` → 不设置 `__SANDBOX_EXTENSIONS`、不插 `.prelib`。**没有 jbroot 沙盒扩展，内核对 `.jbroot-XXXX` 的所有 `open/stat/getattrlist` 直接拒绝（EPERM/ENOENT）**，内联 `svc` 也过不去。 | `launchdhook/main.m` `new_posix_spawn`；`preload/prelib.m` |
| ② 黑名单 pid 登记 | `isBlacklistedPath(path)` 读 `RootHideConfig.plist` 命中后，`allocBlacklistProcessId()` 把 `posix_spawn` 输出的 pid 先写到堆指针，`commitBlacklistProcessId` 按 `pid + proc_get_pidversion` 记入全局黑名单进程表。守护进程用 `isBlacklistedPid` 或 `isBlacklistedToken(audit_token_t*)` 查询。同时 unset `_SafeMode`/`_MSSafeMode`。 | `launchdhook/main.m`、`common/blacklist.cpp`、`common/blacklist.m` |
| ③ codesign flags 不伪装 | `csops` / `csops_audittoken`（`CS_OPS_STATUS`）里：非平台二进制若非黑名单且 teamid 为 TrollStore（`T8ALTGMVXN`）会伪造 `CS_VALID` + `CS_PLATFORM_BINARY`；**黑名单进程不伪造**，直接返回原始 csflags。 | `launchdhook/main.m` |
| ④ Mach 服务沙盒放行取消 | `sandbox_check_by_audit_token` 中，非黑名单客户端查 `mach-lookup` 若名字以 `cy:` 或 `lh:` 开头**直接 `return 0` 放行**；**黑名单客户端跳过该放行**，交回原始沙盒判定（即拒绝）。 | `launchdhook/main.m` `new_sandbox_check_by_audit_token` |
| ⑤ launchd XPC 结果过滤 | 在 `xpc_pipe_routine_reply` / `xpc_dictionary_create_reply` 按客户端 audit_token 判断是否黑名单：<br>• `subsystem=2, routine=708`（按名字查 launchd job）：非自身且非安全 bundle 的请求里把 `name` 改成 `""` → 查不到越狱守护任务。<br>• `subsystem=6, routine=301`（按 pid 查进程信息）：目标 pid 路径在 jbroot 内或非安全 bundle 时，把请求 `pid` 改成 `INT_MAX` → 查不到越狱进程。<br>• `subsystem=3, routine=829`（coalition 信息回复）：非自身非安全 coalition 清掉 `cid`/`name`/`bundle_identifier`/`resource-usage-blob` 并把 `error` 设为 `3`。 | `launchdhook/xpc_hook.m` |
| ⑥ LaunchServices（lsd）过滤 | 按 `NSXPCConnection.processIdentifier` 是否黑名单：<br>• `_LSCanOpenURLManager canOpenURL:publicSchemes:...` 与 `getIsURL:`：若 scheme 对应的处理 App 的 `bundleURL` 在越狱路径（`isJailbreakBundlePath`），强制 `canOpenURL=NO`、`hasHandler=NO`、`isCheckable=NO`（打关联对象标签）。<br>• `_LSDOpenClient` `openURL:` / `openApplicationWithIdentifier:`：对越狱 scheme / App 拒绝打开。<br>• `_LSQueryContext -_resolveQueries:XPCConnection:error:`：从结果里**删除 `containingBundle` 在越狱路径下的 `LSPlugInKitProxy` 插件**（同时删 `_pluginUnits`）。**这就是「黑名单 App 扩展被禁用」警告的来源**（lsd 过滤插件查询会影响扩展匹配）。<br>• `UTType` 系列钩子：黑名单客户端查 UTI 时开 `g_utrHide`，丢弃 `utrUnitIsJailbreak` 的类型并强制 `_LSSchemaCache` 不读不写（防缓存脏数据）。 | `roothidehooks/lsd.x` |
| ⑦ SpringBoard 与 cfprefsd | SpringBoard（`springboard.x`）：`openApplication:withOptions:` 若请求方 pid 在黑名单，打拒绝标签，对越狱 App 拒绝启动。<br>cfprefsd（`cfprefsd.x`）：`CFPrefsGetPathForTriplet` 本会把第三方 `/var/mobile/Library/Preferences/*.plist` 重定向到 `jbroot(...)`，**若客户端 pid 在黑名单则跳过重定向**，让其读取 rootfs 真实偏好而不触碰 `.jbroot` 路径。 | `roothidehooks/springboard.x`、`cfprefsd.x` |

安全 bundle 白名单逻辑见 `common/commlib.m` `is_safe_bundle_identifier`：主要是 `com.apple.*`（非 internal）与已登记的普通 App 标识；`isJailbreakBundlePath` 判断 `.app` 是否在 `<jbroot>` 下。

---

## 5. 与当前 FLEXing jbShield 的差距对照（3.10.62 基线）

| 检测面 | RootHide 黑名单 | 3.10.62 jbShield（进程内） | 缺口影响 |
|---|---|---|---|
| jbroot 沙盒访问 | **内核沙盒扩展层面真没有权限** | 有沙盒扩展（否则读不到 `libFLEX.dylib` 和 3.3MB 规则 json）；`sandbox_check` 未 hook，返回 0（允许） | App 一句 `sandbox_check(getpid(), "file-read-data", PATH, jbroot路径)` 即知沙盒被开了洞 |
| `cy:`/`lh:` Mach 服务 | launchd `sandbox_check` 不放行 + 沙盒拒查 | **未 hook `bootstrap_look_up` 与 `sandbox_check`** | `bootstrap_look_up` 或 `sandbox_check(mach-lookup)` 直接命中越狱服务 |
| 进程列表 / job | launchd XPC 708/301/829 隐藏越狱 job/pid/coalition | `sysctl(KERN_PROC)` **只清 `P_TRACED`，不删越狱进程条目**；无 `proc_pidpath` | `kinfo_proc` 里能看到 `sshd`/`frida-server`/`dropbear`；`proc_pidpath` 能拿到 jbroot 路径 |
| scheme 查询 | lsd 内按 pid 过滤 `canOpenURL` / `openURL` / `LSPlugInKitProxy` / UTI | 只 hook 了 `UIApplication -canOpenURL:` / `openURL:`（trace 里 `scheme=2(cydia://)` 证明只覆盖了这一路） | App 直接调私有 `LSApplicationWorkspace` 绕过 `UIApplication` |

---

## 6. 结构性硬约束：为什么「FLEX 跑在 App 进程里」与「RootHide 黑名单」存在根本张力

必须诚实说明以下四点物理限制，任何用户态方案都无法同时消除：

1. **黑名单之所以能过工行，前提之一是「进程里没有 tweak dylib」。**
   一旦 `FLEXing.dylib` + `libFLEX.dylib` 注入进去：
   - `DYLD_INSERT_LIBRARIES` 字符串仍留在进程栈原始 `environ` 内存里（加固壳内联 `svc` 直读 `sysctl` 或读栈，我们的 `procargs2Scrub=0` 已证明它不走 libc `sysctl`）；
   - `dyld_all_image_infos` 全局结构体在内存里可直接遍历，不调用 `_dyld_get_image_name`（我们 hook 函数拦不住内存直读）。
2. **FLEX 的数据与库在 jbroot 里，而黑名单 App 的卖点恰恰是「沙盒里摸不到 jbroot」。**
   `libFLEX.dylib`、3.3MB 规则文件 `com.roothide.flexpatch.rules.json` 都在 `<jbroot>/var/mobile/Library/...` 或 jbroot 库目录。黑名单进程无 jbroot 沙盒扩展，**FLEXing 自己就读不到规则库和 libFLEX**；若为了读它们再给进程发沙盒扩展，第 5 表的「沙盒被开洞」特征就又回来了。
3. **`App.app/.jbroot` 软链接**（AppList 开启注入时由 `AppEnabler.m` 创建）物理位于 App 自己的 bundle 目录内。它的存在本身就是「这个 App 被 Bootstrap 改造过」的铁证（RootHide 官方自己的管理器就用它判断「此应用已被 Bootstrap 注入」）。

**推论**：如果加固壳只查「环境对系统服务暴露的面」，「RootHide 黑名单 + Choicy 最小放行 FLEXing」有希望能共存；如果加固壳连「进程里多出一个 FLEXing.dylib 载荷」都能感知，那**任何把 FLEX 代码常驻注入到该 App 进程内的做法都无法达到纯黑名单的隐藏等级**。

---

## 7. 3.10.63 已落地的进程内对齐（不碰内存覆写、不加退出钩子）

在 `Patches/FLEXingJailbreakShield.m` 中新增以下改动（均为返回值过滤，可热关闭）：

1. **`sandbox_check` C 钩子**（`FLEXingJBSandboxCheck`）：
   - `operation == "mach-lookup"` 且服务名命中 `cy:`、`lh:` 前缀或 `cydia`/`saurik`/`roothide`/`libhooker`/`frida` 子串 → 返回 `1`（EPERM），记录 `runtime` 命中 `sandbox:mach-lookup`。
   - `operation` 以 `file-` 开头且路径被 `FLEXingJBSCPathHidden` 命中（含 `/var/jb`、`.jbroot` 等内置越狱路径，已豁免 flexing 自身路径）→ 返回 `1`（EPERM），模拟「无 jbroot 沙盒扩展」的内核回答。
   - 其余调用原样透传给 `gOrigSandboxCheck`。
2. **`bootstrap_look_up` C 钩子**（`FLEXingJBSBootstrapLookUp`）：
   - 同样命中上述服务名时，`*port` 置 `MACH_PORT_NULL` 并返回 `BOOTSTRAP_UNKNOWN_SERVICE`（`1102`，已用 XNU 常量核对），记录 `bootstrap:look_up`。
3. **进程列表与路径清理**：
   - `FLEXingJBSClearTracedFlag` 在原有清 `P_TRACED` 基础上，把 `kp_proc.p_comm` 以 `sshd` / `dropbear` / `frida` / `cydia` / `sileo` / `zebra` / `substrated` / `ellekit` / `jailbreakd` / `bootstrapd` 开头的条目**从 `kinfo_proc` 数组中原地压缩剔除并扣减 `*oldlenp`**，记录 `sysctl:proc-list`。`KERN_PROCARGS2` 分支仍优先返回、不受影响。
   - 新增 `proc_pidpath` C 钩子：返回的路径若命中隐藏路径表则置空串、设 `errno = ENOENT` 并返回 `0`。
4. **`LSApplicationWorkspace` 私有接口钩子**：
   - 运行时 `NSClassFromString` 获取（必要时 `dlopen` 已加载的 `CoreServices.framework`），经 `FLEXingJBSInstallMethodHookLocked` 安装（方法不存在自动跳过，随 `stop` 一起还原）：
     - `canOpenURL:`：命中现有越狱 scheme 表返回 `NO`；
     - `applicationsAvailableForHandlingURLScheme:`：命中越狱 scheme token 返回 `@[]`。
5. **只读感知 RootHide 黑名单状态（`jbshield.roothide`）**：
   - 读取 `<jbroot>/var/mobile/Library/RootHide/RootHideConfig.plist` 时**刻意使用 `gOrigOpen` 绕开我们自己的 `open` 路径隐藏**（否则含 `.jbroot` 的配置路径会被自家钩子返回 ENOENT），解析 `appconfig[bundleID]` 与 `blacklistDisabled`，写 trace：
     `jbshield.roothide  config=YES blacklisted=YES/NO blacklistDisabled=YES/NO`（文件不存在为 `config=absent`）。
   - 不修改 `RootHideConfig.plist`，不调用 launchd 内部黑名单接口。

验证：`tools/test_smartpacks.py` 断言 **33814 项全过，0 失败**（新增 4 条 3.10.63 断言）。

---

## 8. 下一步真机实验矩阵与分支决策（不再盲目叠钩子）

在工行（`com.icbc.iphoneclient`）上做两组严格隔离实验：

### 实验 A（纯黑名单对照基线）
- RootHide Manager：工行黑名单开关 **开**
- Bootstrap AppList：工行插件注入 **关**（若提示已 tweak 先还原）
- Choicy：工行设为 **禁止注入**
- 预期：工行正常可用（复现已知结论）。

### 实验 B（核心共存测试：RootHide 黑名单 + 最小单 dylib 注入）
- RootHide Manager：工行黑名单 **保持开**
- Bootstrap AppList：工行 **关**
- Choicy：工行设为 **自定义白名单，只勾选 `FLEXing.dylib`**（`libFLEX.dylib` 由 FLEXing 自己 `dlopen` 加载，无需单独勾；`Afixroothide.dylib` / `AutoPatches` / `AppFixGuard` 等其它 tweak 一律不勾）
- 彻底杀掉工行后台后冷启动，观察并拉取诊断 trace：

| 分支 | 现象 | 结论与下一步 |
|---|---|---|
| **B1** | 工行正常进入不弹风险窗；trace 有 `jbshield.roothide config=YES blacklisted=YES`、`launch.result status=ok`，且存活越过 4s 快照 | **共存可行！** 说明工行检测全在守护进程/沙盒层，最小 FLEXing 载荷没被感知。下一步可在该模式下做「RootHide 黑名单协同精简配置」，去掉与系统守护进程重复的激进钩子 |
| **B2** | 工行仍弹「安全提示」（或 trace 出现 `jbshield.alert.swallowed` 后退出）或闪退 | 加固壳能感知**最小单 dylib 进程内载荷本身**（镜像内存扫描或注入加载器链）。此时停止在 jbShield 上叠任何钩子 |

若落入 **B2**，对「规则需要常驻生效」与「只想用 FLEX 看界面」要分开处理：
- **只想用 FLEX 看界面/查视图层级**：用双态切换——需要分析时开 Bootstrap 注入跑 FLEX，日常使用时恢复 RootHide 黑名单纯净环境（可写脚本半自动化，但不能让 L1 去广告规则在无注入态生效）。
- **必须同时「规则生效 + 黑名单级隐藏」**：在 B2 前提下**进程内方案无解**，只能研究非持久载荷（如通过 roothide `TaskPortHaxx` 临时 `task_for_pid` 执行后卸载）——工程成本高且加固壳通常监控异常 task port 访问，需单独立项评估，不在本次承诺范围内。
