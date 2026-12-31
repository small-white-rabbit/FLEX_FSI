# 越狱检测屏蔽（JailbreakShield）通用化说明

> 版本基线：3.10.57（3.10.47 引入单 App 开关，3.10.48–3.10.52 逐步重构稳定性与启动期类枚举安全门，
> 3.10.53 收敛为「声明式探针目录 + 命中遥测 + 自定义隐藏路径 + 目录枚举过滤」的 App 通用实现，
> 3.10.54 补加固进程的符号解析兜底、`.jbroot` 目录项过滤、环境脱敏与命中即时 trace，
> 3.10.55 补崩溃现场命中环形缓冲 `crash.probe`、`_dyld_get_image_header` / `dl_iterate_phdr` /
> `_NSGetEnviron` / `scandir` 钩子，并修复 `dladdr` 系统调用方误伤导致崩溃栈为空、环境脱敏从未执行，
> 3.10.56 把 `JBROOT` 一并物理脱敏、清理 `kern.procargs2` 原始环境块、镜像 header/slide 改为成对且仅对
> App 调用方伪装（恢复崩溃栈帧）、`jbshield.c-hooks` 列出缺失符号名，
> 3.10.57 为 `FLEXingResolveSymbol` 增加共享缓存库句柄兜底（`dl_iterate_phdr` 终于装上）、崩溃现场补
> `crash.signal.ctx` 寄存器与 `crash.walk.frame` 帧指针回溯、`syscall(SYS_sysctl)` 补洞、`_dyld_get_all_image_infos` 探针，
> 3.10.58 修正 `kern.procargs2` 的 mib 子选择器判断顺序、补齐 `$INODE64` 目录枚举变体与 `__getdirentries64`、
> `NSFileManager` 枚举器逐项过滤，3.10.59 引入镜像伪装「封面表」、environ 原地覆写与 `kern.procargs2` 自检、
> 进程退出取证（`exit`/`_exit`/`abort`/`kill`/`raise`）、未吞弹窗记录 `jbshield.alert.seen`、以及屏蔽开启时
> 抑制启动自动弹出 FLEX 面板，3.10.60 回滚 environ 原地覆写与退出取证钩子，恢复 3.10.58 已验证的进程环境处理与 25 个 C 钩子集合）。
> 本文只描述机制、维护方式与边界，不针对任何具体 App 写死行为。

---

## 1. 定位与原则

`FLEXingJailbreakShield` 是一个**单 App 开关**（共享偏好键 `JailbreakShieldEnabled`，默认关闭）：

- 打开后，仅对该 App 按需武装一套进程内屏蔽钩子；关闭 / 撤销授权 / 热重载即还原（`stop`）。
- 与「去广告 / Hook 规则授权」解耦：带越狱检测的 App 常常一进就闪退、规则无从添加，所以只要开关打开，
  即使未启用 FLEX、未授权规则，`%ctor` 也会进入 `FLEXingRuleInstaller` 最早期把屏蔽钩子武装起来。
- 屏蔽目标不是某个 App 的某条检测，而是**一整类常见检测面**：越狱路径探测、敏感文件读取 / 写入测试、
  目录枚举、环境变量、URL Scheme、镜像（dyld）枚举、调试 / 沙盒行为、代理 / VPN 设置、风险提示弹窗。
- 自身路径永远豁免（`flexing` / `flexpatch` / `libflex` / `flex.framework` / `reflex`），避免把工具自己的
  配置、规则与 libFLEX 也藏掉。

---

## 2. 模块分工

| 文件 | 职责 |
| --- | --- |
| `Shared/FLEXingJailbreakProbes.h/.m` | **声明式探针目录**（路径 / URL Scheme / 镜像词 / 弹窗关键词 / 环境变量前缀与精确名）+ 纯 C 命中遥测（原子计数 + 首次样本，无分配、不碰 ObjC） |
| `Shared/FLEXingAppConfig.h/.m` | 单 App 开关、内置隐藏路径（`FLEXingJBProbePresetPaths` + 自定义路径）、隐藏 Scheme（`FLEXingJBProbePresetSchemes`）、自定义路径规范化与持久化（共享键 `JailbreakShieldExtraPaths`） |
| `Shared/FLEXingPackManager.m` | C 层路径过滤（`stat`/`lstat`/`stat64`/`lstat64`/`access`/`fopen`/`opendir`/`getenv`）与过滤表发布；`shieldOn` 时并入内置 + 自定义隐藏路径；调用方豁免区间表 `gJBCExemptRanges` |
| `Patches/FLEXingJailbreakShield.h/.m` | 开关门禁、ObjC 钩子安装 / 还原、C 层附加钩子（`open`/`openat`/`faccessat`/`fstatat`/`readlink`/`realpath`/`statfs`/`syscall`/`fork`/`system`/`popen`/`readdir`/`readdir_r`/`chdir`/`sysctl`/`sysctlbyname`/`_dyld_get_image_name`/`objc_copyImageNames`/`CFNetworkCopySystemProxySettings`）、目录枚举过滤、弹窗吞没、命中汇总写 trace |
| `Shared/FLEXingConfig.h/.m` | 启动 trace（`ctor.reached`、`jbshield.start`、`jbshield.hits`、`runtime.ready`）、进程内崩溃堆栈记录、**启动期类枚举安全门** `FLEXingRuntimeIsReadyForClassScan` / `FLEXingRunWhenRuntimeReady` |
| `FLEXingManager/FLEXingAppSettingsViewController.m` | 单 App 设置页的「越狱检测屏蔽」开关、通用化说明弹窗、自定义隐藏路径编辑入口 |
| `FLEXingManager/FLEXingInjectionDiagnosticsViewController.m` | 注入诊断页展示最近一条 `jbshield.hits` 摘要（「越狱屏蔽命中」） |
| `FLEXingManager/FLEXingUsageViewController.m` | 使用说明第十节「越狱检测屏蔽」 |

---

## 3. 检测面矩阵

「命中遥测」列对应 `FLEXingJBProbeKind`，写入 `FLEXingJBProbeHitSnapshot()` / `FLEXingJBProbeHitSummary()`。

| 检测面 | 常见检测手段 | 屏蔽方式 | 落点 | 命中遥测 |
| --- | --- | --- | --- | --- |
| 越狱路径探测 | `stat` / `lstat` / `stat64` / `lstat64` / `access` / `fopen` / `opendir` / `getenv` 探测 `/var/jb`、`/Applications/Cydia.app` 等 | 过滤表命中即返回 `ENOENT` / `NULL` | `Shared/FLEXingPackManager.m` `FLEXingJBCShouldHidePath` | `path` |
| 直接文件 API | `open` / `openat` / `faccessat` / `fstatat` / `readlink` / `realpath` / `chdir` / `syscall(SYS_stat…)` | 命中路径返回 `ENOENT` / `-1` / `NULL` | `Patches/FLEXingJailbreakShield.m` C 钩子 | `path` |
| 目录枚举 | `readdir` / `readdir_r` 或 `NSFileManager` 枚举 `/Applications`、`/var/lib` 找 `cydia` / `sileo` / `dpkg` | 目录项名过滤（整词 / 前缀 / 专有词子串），跳过命中条目 | `FLEXingJBSReaddir`、`FLEXingJBSReaddirR`、`FLEXingJBSFilterDirectoryResult` | `path` |
| ObjC 文件 API | `NSFileManager` 存在性 / 可读可写可执行 / 目录枚举 / 属性 / 符号链接目标；`NSURL` 可达性 / 资源值；`NSString` / `NSData` 写入 | 隐藏路径：`fileExists` 返回 `NO`、枚举返回 `nil` 或过滤后数组、属性查询写 `NSFileReadNoSuchFileError` | `FLEXingJBSInstallObjCHooksLocked` | `path` |
| 写入测试 | 往 `/private/jailbreak.txt`、`/private/vstb_writable_check`、`/private/masbog.txt` 等写文件成功即判越狱 | 写入路径命中隐藏表即失败（返回 `NO` / 抛错） | 同上 + C 层过滤表 | `path` |
| 环境变量 | `getenv` / `NSProcessInfo.environment` 检查 `DYLD_INSERT_LIBRARIES`、`JB_*`、`_MSSafeMode`、`SHELL` 等 | 统一走 `FLEXingJBProbeEnvShouldHide`：前缀 `DYLD_` / `JB_` + 精确名 `JBROOT`、`_MSSafeMode`、`_SafeMode`、`ROOTHIDE`、`ROOTLESS`、`SHELL` | `FLEXingHookedGetenv`、`NSProcessInfo -environment` 钩子 | `env` |
| URL Scheme | `canOpenURL:` / `openURL:` 探测 `cydia://`、`sileo://`、`filza://`、`ifile://`、`activator://` 等 | 命中隐藏 Scheme 返回 `NO`，`openURL:options:completionHandler:` 吞掉并回调 `NO` | `UIApplication` 钩子 + `FLEXingJailbreakShieldHiddenSchemes` | `scheme` |
| dyld / ObjC 镜像枚举 | `_dyld_get_image_name`、`objc_copyImageNames` 查找越狱 dylib | 命中镜像词返回真实系统库「封面」名（3.10.59 起按 index 从封面表取，name/header/slide 来自同一系统镜像）或从列表过滤；**不改索引 / 计数** | `FLEXingJBSDyldGetImageName`、`FLEXingJBSCopyImageNames` | `image` |
| 调试 / 沙盒行为 | `sysctl` 查 `P_TRACED`、`statfs("/")` 看根分区可写、`fork()` | 清掉 `P_TRACED`；根分区补 `MNT_RDONLY`；`fork` 返回 `EPERM` | `FLEXingJBSSysctl`、`FLEXingJBSStatfs`、`FLEXingJBSFork` | `runtime` |
| 命令执行探测 | `system` / `popen` 执行 `ls /bin/bash` 等 | 一律按失败返回（`-1` / `NULL`，`EPERM`） | `FLEXingJBSSystem`、`FLEXingJBSPopen` | `runtime` |
| 代理 / VPN 检测 | `CFNetworkCopySystemProxySettings`、`NSURLSessionConfiguration.connectionProxyDictionary` | 返回预建空 CFDictionary（`CFRetain` 所有权正确）/ `nil` | `FLEXingJBSCopySystemProxySettings`、`connectionProxyDictionary` 钩子 | `proxy` |
| 风险提示弹窗 | `UIAlertController` / `UIAlertView` 提示「设备风险 / 越狱 / 非正版 / VPN / 抓包 / Frida…」 | 关键词命中即吞掉 `presentViewController:` / `-show`，不展示 | `FLEXingJBSAlertShouldSwallow`、`FLEXingJBSCAlertViewText` | `alert` |

---

## 4. 探针目录（`Shared/FLEXingJailbreakProbes.m`）

所有「认什么算越狱痕迹」的数据都是**编译期静态表**，ObjC 侧返回静态 `NSArray`，C 热路径使用文件内静态 C 表，
不创建任何 ObjC 对象。

| 接口 | 内容 | 消费方 |
| --- | --- | --- |
| `FLEXingJBProbePresetPaths()` | 隐藏路径 / 路径子串：越狱根与包管理器、旧越狱产物（evasi0n / pangu / taig / taurine / xcon 等）、沙盒写入测试路径、注入 / hook 框架痕迹、rootless / 越狱工具词、逆向工具词 | `FLEXingJailbreakShieldHiddenPaths()` → `PackRuntime` 过滤表 + `FLEXingJailbreakShield` 内置路径表 |
| `FLEXingJBProbePresetSchemes()` | `cydia://`、`sileo://`、`filza://`、`activator://`、`ifile://`、`icy://`、`installous://` 等 | `FLEXingJailbreakShieldHiddenSchemes()` |
| `FLEXingJBProbePresetImageTokens()` | 镜像路径隐藏词（`/var/jb`、`.jbroot`、`tweakinject`、`substrate`、`ellekit`、`flexing`、`libflex`、`roothide`、`libkrw` 等） | `FLEXingJBSBuildImageTokenTable()` → `FLEXingJBSCImageHidden` |
| `FLEXingJBProbePresetAlertKeywords()` | 弹窗关键词（越狱 / 设备风险 / 非正版 / 破解版 / 代理检测 / vpn / 抓包 / 模拟器 / frida / 注入 / root / hook / 多开 / 分身 等） | `FLEXingJBSAlertTextShouldSwallow` |
| `FLEXingJBProbePresetEnvPrefixes()` / `FLEXingJBProbePresetEnvNames()` | 环境变量前缀 `DYLD_` / `JB_`，精确名 `JBROOT`、`_MSSafeMode`、`_SafeMode`、`ROOTHIDE`、`ROOTLESS`、`SHELL` | `FLEXingJBProbeEnvShouldHide`（ObjC 与 C 共用同一判定） |
| `FLEXingJBProbeRecordHit` / `FLEXingJBProbeResetHits` / `FLEXingJBProbeHitSnapshot` / `FLEXingJBProbeHitSummary` | 命中遥测：每类一个槽（原子计数 + 首次样本 CAS 写入 160 字节） | 全部钩子 + `diagnostics` + 启动 trace |

维护约定：

- **新增一个路径探针**：直接加进 `FLEXingJBProbePresetPaths()`；带 `/` 的写法按子串匹配整条路径，专有词（如 `roothide`、
  `ellekit`）也按不区分大小写子串匹配。系统运行时 / rootless 加载器调用方由 `FLEXingJBCCallerShouldBypassPathHiding`
  的预计算地址区间表豁免，不需要在表里排除。
- **新增一个环境变量**：同时改 `FLEXingJBProbePresetEnvNames()` 与文件内 `kFLEXingJBProbeEnvNames[]`（两处保持同步）。
- **新增一个目录项过滤词**：改 `FLEXingJBSDirEntryNameHidden` 的 `prefixOnly`（要求整词或 `.` / `-` / `_` 前缀，
  如 `apt`、`dpkg`、`xcon`）或 `substrings`（专有词不区分大小写子串）。
- **不要**把通用英文单词（如 `phone`、`test`）加进 `substrings`，否则会把宿主 App 自己的正常文件从目录枚举里藏掉。
- 探针表由 `pthread_once` 在首次武装时构建成 C 字符串表（`FLEXingJBSBuildPathTable` / `FLEXingJBSBuildImageTokenTable`），
  钩子热路径只读原子计数与静态表。

### 自定义隐藏路径（`JailbreakShieldExtraPaths`）

- 设置页路径：FLEXing 管理 App → 应用设置 → 越狱检测屏蔽 →「自定义隐藏路径…」。
- 共享偏好键：`JailbreakShieldExtraPaths`（字符串数组，随 `_saveRootKey` 持久化）。
- 规范化 `FLEXingNormalizeJailbreakShieldPaths`：按逗号 / 分号拆分、去首尾空白、长度 4–160 字符、过滤
  `flexing` / `flexpatch` / `libflex` / `flex.framework` / `reflex` 自身路径、去重、上限 100 条。
- 生效范围：`FLEXingJailbreakShieldHiddenPaths()` = 内置探针目录 + 自定义路径；被 `PackRuntime` 过滤表与
  `FLEXingJailbreakShield` 内置路径表共同使用。C 层过滤表对单条探针的最短长度要求为 4（允许如 `dpkg` 的短探针）。

---

## 4.1 加固进程适配（3.10.54）

`Tuhu` 等带加固（`JMCodeProtectKit`）的 App 在 trace 里表现为
`jbshield.c-hooks  MSHookFunction unavailable; ObjC hooks only`：进程内没有可被
`dlsym(RTLD_DEFAULT, "MSHookFunction")` 取到的注入库，C 层 `stat / access / open /
getenv / _dyld_get_image_name` 路径与镜像隐藏全部失效，只剩 ObjC 钩子。3.10.54 的处理：

1. **符号解析兜底**：`FLEXingResolveMSHookFunction` 依次 `dlsym(RTLD_DEFAULT)` → 扫描已加载的
   非共享缓存 Mach-O 镜像（`_dyld_image_count` + `nlist_64`，跳过 `MH_DYLIB_IN_CACHE`，兼容前导
   下划线 `_MSHookFunction`）→ 从 `jbroot()` 与 `/var/jb`、`/usr/lib` 常见路径 `dlopen`
   `libsubstrate.dylib` / `libsubstitute.dylib` / `libellekit.dylib` / `libhooker.dylib`。
   成功结果缓存，失败**不**缓存，后续 `reload` 仍可重试。`FLEXingResolveSymbol` 对 `stat` / `access` /
   `open` / `getenv` 等 C 符号做同样兜底（最后落到 `libSystem.B.dylib` 句柄）。
2. **`dladdr` 屏蔽**：C 钩子补 `dladdr`，`dladdr(IMP)` 命中隐藏镜像词（含 `flexing` / `libflex` /
   `substrate` / `ellekit` / `.jbroot` 等）时返回 0，避免反篡改通过 IMP 归属判断注入。
3. **`.jbroot-*` 目录项**：roothide 会在 `/var/containers/Bundle/Application` 下暴露
   `.jbroot-<hash>` 目录；目录项过滤补 `jbroot` 与 dopamine / serotonin / unc0ver / checkra1n /
   palera1n / taurine / odyssey，`readdir` 与 `NSFileManager` 枚举数组都会跳过。
4. **环境脱敏**：`startForBundle:` 武装时把 `DYLD_INSERT_LIBRARIES` / `DYLD_PRINT_LIBRARIES`
   从 `environ` 抹掉（`%ctor` 阶段、App `main` 之前），即使 C `getenv` 钩子没装上，最经典的
   `getenv("DYLD_INSERT_LIBRARIES")` 也取不到；不碰 `JBROOT` 等 roothide 运行时依赖。
5. **命中即时 trace**：ObjC 钩子每次命中同步写一行 `jbshield.hit`（`path:…` / `dir:…` / `env:…` /
   `scheme:…` / `proxy:…` / `alert:…`，去重、最多 24 条、带线程局部防重入）。加固 App 启动
   0.2–0.5s 即崩时，诊断页看到的就是崩溃前最后被隐藏的探针；`jbshield.hits` 4s 快照仍然保留。

## 4.2 3.10.55：崩溃现场取证与镜像 / 环境补洞

3.10.54 的途虎 trace 已显示 `MSHookFunction resolved; installed=20`、`cPathFilter=YES`，
但仍在启动约 0.5s 崩在 `0xeee1`（奇数地址，ARM64 取指未对齐 → `SIGBUS`），且
`crash.signal` 后没有任何栈帧。3.10.55 的针对性改动：

1. **`crash.probe` 命中环形缓冲**：`FLEXingJBProbeRecordHit` 额外把最近 48 条样本按发生
   顺序写入无锁环形数组（`Shared/FLEXingJailbreakProbes.m`）；崩溃信号处理器在写
   `crash.signal` 后立刻调用 `FLEXingJBProbeWriteRecentCrashLines()`，把整圈以
   `crash.probe.total` / `crash.probe` 行 `write()` 到同一个 trace fd（纯 C，不分配、
   不碰 ObjC）。加固 App 启动 0.5s 就崩时，4s 的 `jbshield.hits` 快照永远写不出来，
   `crash.probe` 就是崩溃前它查过哪些路径 / 镜像 / 环境变量的直接证据。
2. **镜像枚举补洞**：
   - `_dyld_get_image_header`：隐藏镜像的 header 替换成预先选好的无害系统镜像头
     （`libsystem_kernel.dylib` / `libobjc.A.dylib` / `Foundation`），防止加固 SDK 解析
     内存 Mach-O 的 `LC_ID_DYLIB` 拿到注入库安装名，绕过 `_dyld_get_image_name` 的名字伪装；
   - `dl_iterate_phdr`：回调里跳过隐藏镜像（`dlpi_name` 会直接暴露 `.jbroot` /
     `systemhook-*` / `FLEXing` 路径，是加固 SDK 最常用的镜像枚举入口之一）。
3. **环境直读补洞**：
   - 3.10.54 的脱敏函数用 `getenv(name)` 判断是否要 `unsetenv`，但 `FLEXingPackRuntime`
     的 `getenv` 钩子已经把这些名字全部返回 `NULL` → `unsetenv` 从未执行。3.10.55 改为
     直接遍历 `environ` 取变量名，物理 `unsetenv` 所有探针变量（`DYLD_*` / `JB_*` /
     `SHELL` / `ROOTHIDE` / `ROOTLESS` / `_MSSafeMode`…），只保留 `JBROOT`（roothide 的
     `jbroot()` 运行时依赖）；
   - 新增 `_NSGetEnviron` 钩子：返回一份过滤后的 `environ` 快照（连 `JBROOT` 也不暴露），
     防止 App 绕过 `getenv` / `NSProcessInfo.environment` 直接扫描环境变量数组。
4. **`scandir` 结果过滤**：libc 内部枚举可能不经过 `readdir` 公开符号，`scandir` 直接返回
   整份目录项数组；钩子对结果做后置过滤并 `free` 被隐藏条目，防止 `.jbroot-*` / cydia
   等条目从 `scandir` 漏出。
5. **`dladdr` 系统调用方豁免**：3.10.54 的 `dladdr` 钩子对隐藏镜像一律返回 0，但
   `libsystem_c` 的 `backtrace()` 在信号处理器里逐帧调用 `dladdr`，第一帧就在
   `FLEXing.dylib`（隐藏镜像）→ 整条栈返回 0 帧。3.10.55 只对调用方位于
   `/Bundle/Application/`（App 自身代码）的 `dladdr` 隐藏，系统库内部调用返回真实结果。

## 4.3 3.10.56：JBROOT 物理脱敏、镜像 header/slide 成对伪装与崩溃栈恢复

3.10.55 的途虎 `crash.probe`（最近 48 条，按时间顺序）给出了完整检测序列：
`image:` 8 个隐藏镜像 → `env:DYLD_IMAGE_SUFFIX` / `proxy:…` / `env:DYLD_INSERT_LIBRARIES` →
`path:…/.jbroot-<hash>/usr/lib/TweakInject/{OSAnalytics,Polyfills,Speedster,lockdown2}.plist`、
`path:…/.thebootstrapped` → `runtime:sysctl:kern.proc` → `crash.signal SIGBUS`（仍无栈帧）。
两条结论：① App 拿到了精确的 jbroot 哈希，来源只可能是物理进程环境里残留的 `JBROOT`（直接读
`environ` 符号，或通过 `kern.procargs2` 读原始环境块，都绕过了 `getenv` 与 `_NSGetEnviron` 钩子）；
② 3.10.55 全局替换 `_dyld_get_image_header` 后，信号处理器里的 `backtrace()` 用「Foundation 的
header + FLEXing 的 slide」校验 FDE 失败，崩溃栈再次退回 0 帧。3.10.56 改动：

1. **`JBROOT` 物理脱敏**：`FLEXingJBSSanitizeProcessEnvironment` 不再跳过 `JBROOT`，与 `DYLD_*` / `JB_*` /
   `ROOTHIDE` / `SHELL` 一样 `unsetenv`。`getenv` 钩子自 3.10.54 起本来就对 `JBROOT` 返回 `NULL`，
   roothide 的 `jbroot()` 在 dyld 加载期已缓存根路径，运行期物理删除不影响它。
2. **`kern.procargs2` 清理**：`sysctl` / `sysctlbyname` 钩子在 `CTL_KERN` + `KERN_PROCARGS2`（或以
   `kern.procargs2` 名称查询）时调用 `FLEXingJBSScrubProcArgs`：按 NUL 切分返回的原始字符串块，
   把名字命中 `FLEXingJBProbeEnvShouldHide` 的环境项整项覆写为不含 `=` 的 `x` 填充串，并记
   `runtime:sysctl:kern.procargs2` 命中。`kern.proc` 的 `P_TRACED` 清理保持原样且只对 `kern.proc*` 生效。
3. **镜像 header / slide 成对伪装且限定 App 调用方**：
   - `FLEXingJBSDyldGetImageHeader` 只在调用方位于 `/Bundle/Application/`（`FLEXingJBSCallerIsAppCode`，
     用 `gOrigDladdr` 判定）时对隐藏镜像返回无害镜像头；系统库（libunwind / backtrace / dyld 内部）
     拿真实 header。
   - 新增 `_dyld_get_image_vmaddr_slide` 钩子 `FLEXingJBSDyldGetImageSlide`：与 header 同一调用方判定，
     隐藏镜像返回该无害镜像自己的 slide（`gJBSBenignImageSlide`，选无害镜像时一并记录），避免加固 SDK
     用「Foundation header + jbroot 镜像 slide」算出越界地址或触发读崩溃。
   - header / slide 钩子不再记探针命中样本（`_dyld_get_image_name` 钩子已经记过同一批镜像），避免一次
     枚举把 48 条 `crash.probe` 环形缓冲冲掉。
4. **缺失符号可观测**：`FLEXING_JBS_HOOK_C` 解析失败时把符号名放进 `missing` 数组，
   `jbshield.c-hooks` 输出 `installed=N missing=a,b`（全成功为 `missing=none`），用于定位加固进程里
   究竟是哪个补洞钩子没装上（3.10.55 途虎只有 `installed=23`，20+ 个符号无从判断缺谁）。

## 4.4 3.10.57：共享缓存库符号兜底（`dl_iterate_phdr` 终于装上）与坏 PC 崩溃现场

3.10.56 的途虎 / 农行 trace 都显示 `jbshield.c-hooks installed=24 missing=dl_iterate_phdr`：
`dl_iterate_phdr` 导出在 `libdyld.dylib`，而 `FLEXingResolveSymbol` 只查 `dlsym(RTLD_DEFAULT)`、
进程内非共享缓存镜像的 `nlist_64` 符号表和 `libSystem.B.dylib` 句柄；加固进程里全局
`dlsym` 不可用、`libSystem` 也不导出 `dl_iterate_phdr` → 3.10.55 加的 `dl_iterate_phdr`
过滤**从未安装成功**。App 直接调用 `dl_iterate_phdr` 就能拿到原始
`/private/var/containers/Bundle/Application/.jbroot-<hash>/usr/lib/...` 镜像路径，据此探测
`.jbroot-…/usr/lib/TweakInject/OSAnalytics.plist` 等 4 个 plist 与 `.thebootstrapped`
（与 3.10.56 途虎 `crash.probe` 顺序完全吻合）。3.10.57 改动：

1. **共享缓存库句柄兜底**：`FLEXingResolveSymbol` 在全局 `dlsym` / 镜像符号表之后，逐个
   `dlopen` + `dlsym` 兜底：`/usr/lib/libSystem.B.dylib`、`/usr/lib/libdyld.dylib`、
   `/usr/lib/libobjc.A.dylib`、`/usr/lib/system/libsystem_c.dylib`、`libsystem_kernel.dylib`、
   `libsystem_platform.dylib`（句柄缓存、原子发布）。`dl_iterate_phdr` 与
   `_dyld_get_all_image_infos` 都能在加固进程里解析并安装。
2. **坏 PC 崩溃现场**：途虎 SIGBUS 是跳到未映射的奇数地址（`0xeee1`），`libunwind` 在坏 PC
   帧找不到展开信息时 `backtrace()` 直接返回 0 帧（农行等正常崩溃仍能出帧，说明 3.10.56 的
   header/slide 调用方豁免已生效）。崩溃处理器现在使用 `siginfo_t` 与 `ucontext_t`：
   - 先写 `crash.signal.ctx`：`pc=0x… lr=0x… fp=0x… sp=0x… fault=0x…`（`lr` 即「谁跳到坏地址」，
     `fault` 为 `si_addr`）；写入前先 `crash.probe`，写后继续 `backtrace()`；
   - `backtrace()` 帧数 `< 2` 时退回**帧指针链朴素回溯**写 `crash.walk.frame`：帧 0 = 崩溃 pc、
     帧 1 = lr，之后沿 `fp` 读 `[fp]`（上一帧 fp）与 `[fp+8]`（saved lr）；`fp` 必须 8 字节对齐、
     位于 `sp..sp+4MB` 栈范围内且逐帧递增，越界即停。只读栈内存 + `write()`，不依赖 libunwind。
3. **`syscall(SYS_sysctl, …)` 补洞**：`FLEXingJBSSyscall` 增加 `SYS_sysctl` 分支，直调系统调用
   读写 `kern.proc` / `kern.procargs2` 时与 `sysctl` 钩子一样清 `P_TRACED`、清原始环境块并记
   `syscall:sysctl:*` 命中。
4. **`_dyld_get_all_image_infos` 探针**：只观测不拦截，命中记 `image:dyld_all_image_infos`；
   `dyld_all_image_infos` 结构体的 `imageFilePath` 绕过所有镜像枚举钩子，若该命中出现再实现伪造过滤。
5. **重入保护**：`FLEXingJBSCallerIsAppCode` 内 `gOrigDladdr` 调用期间加线程局部重入标志，
   防止 `dladdr` 内部回调被 hook 的 dyld API 造成无限递归。

## 4.5 3.10.58：`kern.procargs2` 子选择器修正与 `$INODE64` 目录枚举补洞

3.10.57 的途虎 / 农行 / 工行 trace 有两处关键事实：

- `jbshield.c-hooks` 为 `installed=24 missing=_dyld_get_all_image_infos,dl_iterate_phdr`：这两个符号在 iOS
  上并未导出，`missing=` 属正常，不是补洞失效；
- 途虎 `crash.probe` 仍能探 `.jbroot-<hash>/usr/lib/TweakInject/*.plist` 与 `.thebootstrapped`，
  说明 jbroot 哈希仍然泄漏；`crash.signal.ctx` 全为 `0xfa`（新增 `code=` 便于后续判断 `si_code`）。

定位到两个互相独立的漏点：

1. **`kern.procargs2` mib 判断顺序错误**：`sysctl` 钩子先判断 `name[1] == KERN_PROC`，而
   `KERN_PROCARGS2` 是 `KERN_PROC` 的子选择器（mib = `{CTL_KERN, KERN_PROC, KERN_PROCARGS2, pid}`），
   永远进不了 `FLEXingJBSScrubProcArgs` 分支（`syscall(SYS_sysctl)` 分支同样写错）。`unsetenv` 只改用户态
   `environ` 数组，内核 `KERN_PROCARGS2` 读的是进程原始栈上的 argv/env 字符串，App 从这里仍能拿到
   `JBROOT` / `DYLD_INSERT_LIBRARIES` 中的精确 jbroot 哈希；更糟的是通用分支把 procargs 字符缓冲区当成
   `kinfo_proc` 数组去清 `P_TRACED` 位，会随机破坏原始字符串。修正为先判断 `name[2] == KERN_PROCARGS2`。
2. **目录枚举变体漏钩**：现代 iOS SDK 编译的 App 调用 `readdir$INODE64` / `readdir_r$INODE64` /
   `scandir$INODE64`，以及 libc 私有入口 `__getdirentries64`；只 hook 裸 `readdir` 拦不到，枚举
   `/var/containers/Bundle/Application` 时 `.jbroot-<hash>` 目录项直接漏出。另外
   `NSFileManager -enumeratorAtPath:` / `-enumeratorAtURL:` 之前只检查了根路径，逐项返回的结果未过滤。

3.10.58 改动：

- `sysctl` / `syscall(SYS_sysctl)` 的 `kern.procargs2` 分支顺序修正（`sysctl:kern.procargs2` /
  `syscall:sysctl:kern.procargs2` 命中才可观测）；
- 新增 `readdir$INODE64`、`readdir_r$INODE64`、`scandir$INODE64`、`__getdirentries64` 钩子；
  `__getdirentries64` 在返回的 dirent 缓冲区就地压缩，移除隐藏条目并按压缩后的字节数返回，
  不改动调用方传入的任何其他状态；同一地址的符号别名不重复 `MSHookFunction`；
- `NSFileManager` 两个 enumerator 方法返回值包 `FLEXingJBSFilteredEnumerator` 代理：`-nextObject`
  跳过越狱条目并调用 `skipDescendents`，`fileAttributes` / `directoryAttributes` / `level` /
  `skipDescendents` 等目录枚举方法转发给被包装的 `NSDirectoryEnumerator`；
- `crash.signal.ctx` 追加 `code=`（`siginfo.si_code`）。

## 4.6 3.10.59：镜像封面表、environ 原地覆写与退出取证

3.10.58 的三份 trace（农行正常、工行闪退、途虎闪退）给出的关键事实：

- **农行**（`autoShow=NO`，全程存活）：`jbshield.c-hooks installed=25`，`jbshield.alert.swallowed`，
  `jbshield.hits total=1233 path=481(.thebootstrapped) env=54 image=226 proxy=207 alert=1 runtime=264`，
  说明屏蔽本身工作正常，且没有自动弹出 FLEX 面板；
- **工行**（`autoShow=YES`）：1.49s `flex.window.shown key=NO top=47.0 level=1999`（FLEX 面板在启动阶段就
  成为窗口），7.5s `flex.key.stolen`，7.9s 退后台，8.4s `pageslot.stable` 后进程消失，**没有任何
  `crash.signal` / `crash.exception` 行** —— 不是内存崩溃，而是进程自己退出（或风控触发主动退出）；
- **途虎**：仍 SIGBUS 跳 `0xfa`，`crash.probe` 仍能列出精确 `.jbroot-21BD8F4D03E55CE4/usr/lib/TweakInject/*.plist`
  与 `.thebootstrapped`，且 `autoShow` 为上次冷启动未到稳定点后的 `pageslot.downgrade`（整页广告位接管被停用）。

3.10.59 改动：

1. **镜像「封面表」**：此前所有隐藏镜像的 `_dyld_get_image_name` 统一返回
   `/System/Library/Frameworks/Foundation.framework/Foundation`，`_dyld_get_image_header` / `slide`
   也全指向同一个无害镜像 —— 加固 SDK 检查「镜像名重复 / 名字与 header 的 `LC_ID_DYLIB` 不符 / 两个 index
   拿到同一个 header」即可反推 hook。武装时从真实系统库（`/usr/lib/`、`/System/Library/` 下、非隐藏、不重名）
   挑最多 16 个封面，隐藏镜像按 index 取模分配，name / header / slide 三者始终来自**同一个真实镜像**；
   无封面可用时退回原有单例无害镜像。`jbshield.audit` 输出 `imageCovers=<封面数>`。
2. **environ 原地覆写**：`unsetenv` 只摘掉用户态 `environ` 数组里的条目，内核 `kern.procargs2` 读取的原始
   栈字符串仍然在内存里（内联 `svc` 直调 `sysctl` 可绕过钩子）。脱敏时在读条目阶段记住指针，`unsetenv`
   之前把命中条目整条 `memset(entry, 'x', strlen(entry))`（长度不变、不动 argv 与其它变量）。
   新增 `FLEXingJBSAuditNativeProcArgsLeak`：用 `gOrigSysctl`（绕开自家钩子）读一次 `kern.procargs2`，统计仍以
   `NAME=VALUE` 形式出现的探针环境项数，`jbshield.audit` 输出 `procargsLeak=<N>`（`>0` 表示仍有残留，`-1` 取不到）。
3. **共享缓存库路径补全**：`FLEXingResolveSymbol` 的 `kSharedCacheLibs` 追加
   `/usr/lib/system/libdyld.dylib`（iOS 共享缓存中 libdyld 的安装名），让 `dl_iterate_phdr` /
   `_dyld_get_all_image_infos` 能解析到。
4. **进程退出取证**：新增 `exit` / `_exit` / `abort` / `kill` / `raise` 钩子，转发前写 `jbshield.procdeath`
   （`fn=… caller=<镜像>+0x<偏移> #0=… #1=…`，最多 12 条，含前 6 帧）。崩溃处理器内 `gFLEXingCrashHandling`
   为真时（含 `raise(sig)` 重发信号）跳过记录，直接转发。用于区分「App 风控主动 `exit()`」与「被系统杀」。
   `FLEXingConfig` 新增 `FLEXingCrashHandlerIsActive()` 供跨模块判断。
5. **未吞弹窗记录**：`UIViewController -presentViewController:` 未吞掉的 `UIAlertController` 写
   `jbshield.alert.seen`（`presenterClass | title | message`，截断 200 字符，最多 6 条，跳过 `FLEX*` 类 presenter）。
6. **启动自动面板抑制**：`Tweak.xm` 在 `-[UIWindow becomeKeyWindow]` 的自动展示分支增加
   `currentBundleJailbreakShieldEnabled` 判断 —— 开了「越狱检测屏蔽」的 App 启动阶段不再自动弹出 FLEX 面板
   （写 `flex.autoshow.skipped`），状态栏长按 / 手势仍可调出。依据：农行 `autoShow=NO` 正常、工行 `autoShow=YES`
   1.49s 就被检测到 level=1999 的额外窗口后静默退出。

注：途虎 trace 首行 `pageslot.downgrade` 表示上一轮冷启动没有走到 `pageslot.stable`，整页广告位接管已自动停用；
它与闪退的因果关系仍需下一轮 trace（`crash.signal.ctx` / `crash.probe` / `jbshield.audit`）区分。

## 4.7 3.10.60：农行新闪退回归定位与最小回滚

### 4.7.1 三份 3.10.59 真机 trace 的对照结论

| App | 时间 | 关键证据 | 与 3.10.58 对比 |
| --- | --- | --- | --- |
| 途虎养车 | 12-31 02:51:41 | `installed=30`、`procargsLeak=-1 imageCovers=16`；`crash.probe` 命中 `env:DYLD_IMAGE_SUFFIX`、`env:DYLD_INSERT_LIBRARIES`、`proxy:…`、`path:…/.thebootstrapped`、`runtime:sysctl:kern.proc`；`crash.signal SIGBUS`，`pc=lr=fp=fault=0xfa code=1`（`BUS_ADRALN`），`crash.walk.frame #0/#1 0xfa` | 加固壳既有的坏 PC 跳转，3.10.58 已存在（`0xeee1` / `0xfa`），非 3.10.59 新增 |
| 中国工商银行 | 12-31 08:54:47 | `installed=30`、`objcHooks=27`、`autoShow=YES`；+0.819s 起命中与农行完全相同的 22 条越狱路径黑名单 | 3.10.58 已在 8.4s 静默退出，非 3.10.59 新增 |
| 中国农业银行 | 12-31 08:54:51 | `installed=30`、`objcHooks=27`、`autoShow=NO`；+0.663s 起命中同样的 22 条路径黑名单（含完整 `.jbroot-21BD8F4D03E55CE4` 前缀），随后闪退 | **3.10.58 全程存活（`installed=25`），属于 3.10.59 引入的唯一新回归** |

`installed=30` 与 3.10.58 的 `installed=25` 相差恰好 5 个符号，即 3.10.59 新增的 `exit` / `_exit` / `abort` / `kill` / `raise`；
`missing` 仍为 5 个 iOS 未导出符号（`readdir$INODE64`、`readdir_r$INODE64`、`_dyld_get_all_image_infos`、`dl_iterate_phdr`、`scandir$INODE64`），与 3.10.58 一致。
三份 trace 都仍出现精确 jbroot 哈希，说明 `dl_iterate_phdr` / `_dyld_get_all_image_infos` 未装上是 jbroot 泄漏主因（加固进程里 /usr/lib/system/libdyld.dylib 兜底仍未解析到这两个符号），并非环境的原地覆写奏效。

### 4.7.2 根因排序与回滚决策

1. **environ 原地覆写（3.10.59 `memset(entry, 'x', total)`，最高风险，已回滚）**：`FLEXingJBSSanitizeProcessEnvironment` 在 `%ctor` 阶段把 `environ` 中的 `JBROOT` / `DYLD_*` / `SHELL` 字符串字节原地改成 `'x'`。
   - 3.10.56–3.10.58 只调用 `unsetenv`（摘掉 `environ` 指针数组条目、**不改动原字符串字节**），农行全程存活；roothide 加载器与宿主风控 SDK 可能在 `%ctor` 之前就缓存了 `JBROOT` / `DYLD_*` 字符串指针，原地覆写会让这些缓存指针读到无 `'='` 的垃圾串，在解析 jbroot 路径或环境变量时崩溃。
   - 3.10.59 的 `jbshield.audit procargsLeak=-1` 说明 `gOrigSysctl(..., NULL, &size, ...)` 在真机上取不到长度，原地覆写的效果**从未被验证**，却引入了确定性写入副作用。
2. **5 个退出取证钩子（3.10.59 `exit` / `_exit` / `abort` / `kill` / `raise`，次高风险，已回滚）**：`FLEXingJBSLogProcDeath` 在任意线程、任意调用点（含 `kill` 信号送达路径、进程退出/销毁阶段）调用 `backtrace()` 与 ObjC `FLEXingTraceLaunch`（`NSDate` / `NSString` / `@synchronized` / `open`+`write`），不满足异步信号安全；在风控 App 的 `kill`/`raise` 路径上可能在写出 `jbshield.procdeath` 之前就崩溃或死锁。
3. **镜像伪装封面表（3.10.59 `imageCovers=16`，只读、未回滚）**：仅改变 `_dyld_get_image_name` / `_dyld_get_image_header` / `_dyld_get_image_vmaddr_slide` 的返回值，不写进程内存、不新增钩子，name/header/slide 三者来自同一真实系统镜像；保留作为加固进程的反检测改进。若下一轮农行仍闪退，再单独把封面表切换回 3.10.58 的单 Foundation 封面做 A/B 验证。

### 4.7.3 回滚范围与预期 trace

- `Patches/FLEXingJailbreakShield.m`：`FLEXingJBSSanitizeProcessEnvironment` 恢复仅 `unsetenv`；移除 `exit` / `_exit` / `abort` / `kill` / `raise` 钩子及 `FLEXingJBSLogProcDeath`；保留封面表、`jbshield.alert.seen`、`FLEXingJBSAuditNativeProcArgsLeak` 与 `jbshield.audit`。
- 预期农行下一轮 trace：`jbshield.c-hooks installed=25 missing=readdir$INODE64,readdir_r$INODE64,_dyld_get_all_image_infos,dl_iterate_phdr,scandir$INODE64`（与 3.10.58 一致），`jbshield.audit procargsLeak=2~3 imageCovers=16`（`procargsLeak>0` 属安全模式预期，仅作观测，不代表需要重新启用原地覆写）。
- 真机验收顺序：先验证农行恢复正常 → 再观察工行 / 途虎是否仍为 3.10.58 既有崩溃 → 若需继续收敛途虎，应优先补 `dl_iterate_phdr` / `_dyld_get_all_image_infos`（堵住 jbroot 哈希泄漏），而不是恢复进程内存原地覆写或退出类钩子。

## 4.8 3.10.61：3.10.60 真机验收结论与工行风控弹窗收敛

### 4.8.1 三份 3.10.60 真机 trace 的验收结果

| App | 时间 | 关键证据 | 判定 |
| --- | --- | --- | --- |
| 中国农业银行 | 12-31 10:11:29 | `installed=25`、`objcHooks=27`、`cPathFilter=YES`、`procargsLeak=-1 imageCovers=16`；+1.424s `jbshield.alert.swallowed`；三次 `jbshield.hits`（+5.719s `background` total=1530、+7.085s `4s` total=1544、+34.375s `terminate` total=2167，`path=481(.thebootstrapped) env=55(DYLD_IMAGE_SUFFIX) image=435(roothideinit.dylib) proxy=224 alert=1 runtime=971(sysctl:kern.proc)`）；+2.921s `runtime.ready` | 3.10.59 引入的唯一新回归已消除，3.10.60 回滚达成目标 |
| 中国工商银行 | 12-31 10:11:20 | 同配置（`installed=25`、`objcHooks=27`、`procargsLeak=-1 imageCovers=16`）；+1.693s `flex.autoshow.skipped jbShield=YES`；+1.782s `jbshield.alert.seen UIViewController \| 安全提示 \| 您的设备环境存在隐私信息泄露和非法信息攻击等风险，为了保护您的账户及资金安全，请您在其他安全设备上使用。`；**无 `jbshield.alert.swallowed`**；+1.871s `flex.window.shown key=NO top=47.0 level=1999`、+1.864s `flex.safearea.fixed top=0.0→47.0`、+5.929s `flex.key.stolen`；trace 到此结束，无 `crash.signal` / `crash.exception` / `jbshield.hits` | 仍为 3.10.58 既有的静默退出；自动面板抑制生效但风控判定已完成 |
| 途虎养车 | — | 本轮无诊断条目、无日志行 | 见 §4.8.3 |

`procargsLeak=-1` 与 §4.7.3 预期的 `2~3` 不符，说明 `FLEXingJBSAuditNativeProcArgsLeak` 在真机仍取不到 `kern.procargs2` 长度；`-1` 只表示自检不可用，不改变 25 个 C 钩子集合与农行存活的结论。

### 4.8.2 工行与农行的唯一行为差异：弹窗是否被吞

- 两者的 C 钩子集合、`objcHooks=27`、`jbshield.audit`、同一批 22 条越狱路径黑名单命中（带完整 `.jbroot-21BD8F4D03E55CE4` 前缀）、`proxy:NSURLSessionConfiguration.connectionProxyDictionary` 命中完全一致；农行遥测里 `path=481` / `env=55` / `image=435` / `runtime=971` 也说明路径、环境、镜像、sysctl 各面都持续被拦。路径 / 镜像 / 环境面的屏蔽不是分水岭。
- `FLEXingJBSAlertTextShouldSwallow` 把 title 与 message 拼接后 `lowercaseString`，对 `FLEXingJBProbePresetAlertKeywords()` 逐词 `containsString`。工行文案含「风险」「安全」字样，但不构成既有的 `设备风险` / `环境风险` / `安全检测` / `环境异常` 等词条，因此 `FLEXingJBSAlertShouldSwallow` 返回 NO，`-[UIViewController presentViewController:animated:completion:]` 原样放行，只写一条 `jbshield.alert.seen`；风控流程得以继续到主动退出。农行弹窗命中关键词被 `return` 吞掉，对应 `jbshield.alert.swallowed` 与全程存活。
- **3.10.61 改动**：`FLEXingJBProbePresetAlertKeywords()` 增加 4 个特征短语 `设备环境存在` / `隐私信息泄露` / `非法信息攻击` / `其他安全设备上使用`。命中后走既有分支：`FLEXingJBProbeRecordHit(FLEXingJBProbeKindAlert, "UIAlertController")`、`FLEXingJBSLogHotHit`、`jbshield.alert.swallowed`，然后 `return`（不调用原 IMP）。不加入 `安全提示` 与 `账户及资金安全`（银行日常提示也会使用，误吞正常业务弹窗）。纯数据表改动：不新增钩子、不写进程内存、不改窗口逻辑。
- 本轮不改的独立观察点：`flex.autoshow.skipped` 只挡住 `-[UIWindow becomeKeyWindow]` 分支里的 `[manager performSelector:show]`（`shouldAutoShow` 条件含 `!jbShieldAutoShowBlocked`），而 `flex.window.shown` 由 `-[UIWindow setHidden:NO]` 且 `FLEXingIsFLEXWindow(self)` 触发，与 `shouldAutoShow` 无关；因此启动期 level=1999 的 FLEX 窗口依然存在（+1.871s），窗口成为非 key 时仍会走 `FLEXingReclaimKeyForFLEXIfNeeded` 并写 `flex.key.stolen`（+5.929s）。这是 3.10.59 自动面板抑制未覆盖的路径。

### 4.8.3 途虎「诊断没有、日志也没有了」的成因

- trace 是全局单文件 `com.github.devnoname120.flexing.launchtrace.log`：`FLEXingTraceLaunch` 取 `FLEXingLaunchTraceWritePaths()` 里第一个写成功的路径并缓存到 `gFLEXingLaunchTraceWorkingPath`，所有 App 的启动行混排；诊断页按 launch 分组展示，不是每个 App 一份文件。
- `FLEXingTrimLaunchTraceIfNeeded` 在每次追加前检查：行数超过 400 或文件超过 256KB 即触发，从尾部保留最近 300 行并写一行 `trace.trimmed` 标记；同时按时间丢弃 7 天前的记录（`FLEXingLaunchTraceRetentionSeconds`）。途虎一次崩溃启动约 60 行（22 条 `jbshield.hit` + `crash.signal` + 16 条 `crash.probe` + `crash.walk.frame` 等），工行 / 农行每次 30~40 行；连续多轮验收后，途虎那次启动的整段行会被裁出保留窗口，诊断页不再生成该 App 的 session。解析时 `trace.trimmed` 标记行被跳过且不归属任何 session，`partial` 只在 `launch.result` / `launch.summary` 幸存时标注，因此不会留下「途虎记录残缺」的提示。
- 3.10.60 已移除 `jbshield.procdeath`；`crash.signal` / `crash.probe` / `crash.walk.frame` 只在进程确实收到致命信号时由 `FLEXingCrashWriteTimestampedLine` 写出，`jbshield.hits` 只在 runtime 就绪后 4s / 进后台 / 即将退出三个时机之一写出。途虎本轮若未冷启动或不再崩溃，这三类行都不会产生。
- 区分动作：冷启动一次途虎后立刻看诊断页；出现新的 `ctor.reached` / `launch.result` 会话即注入仍生效，若同时无 `crash.signal` 则闪退已消失；若连新会话都没有，用 `FLEXingLaunchTraceWriteTestReport()` 核对可写路径与 `FLEXingClearLaunchTrace()` 是否被触发过，而不是据此判断屏蔽失效。

### 4.8.4 验收标准与后续顺序

1. 工行下一轮 trace 应出现 `jbshield.alert.swallowed`，且不再出现该「安全提示」文案的 `jbshield.alert.seen`；进程应越过 +5.929s 并写出 `jbshield.hits` 快照。
2. 若工行仍退出且 `flex.window.shown` 仍在启动期出现，按 §4.8.2 末段在 `setHidden:` 路径上做 A/B（只抑制屏蔽开启且非用户主动调出的启动期 FLEX 窗口），不动 C 钩子与进程环境。
3. 途虎与 jbroot 哈希泄漏的收敛仍是补 `dl_iterate_phdr` / `_dyld_get_all_image_infos`，不恢复 environ 原地覆写或退出取证钩子。

## 4.9 3.10.62：工行「吞掉弹窗后仍有提示」取证与 jbroot 哈希来源判定

### 4.9.1 3.10.61 真机结果（工行 12-31 10:36:06，pid=29772）

- 配置与屏蔽装配未变：`installed=25`、`objcHooks=27`、`cPathFilter=YES`、`procargsLeak=-1 imageCovers=16`，`autoShow=YES`，+0.710s 起仍命中同一批 22 条越狱路径黑名单。
- **3.10.61 改动生效**：+1.585s `flex.autoshow.skipped` 后，+1.668s 出现 `jbshield.alert.swallowed jailbreak alert suppressed`，关键词表补入的特征短语成功吞掉一个 `UIAlertController`；本轮**没有任何新的 `jbshield.alert.seen`**，即没有其它未被吞掉的 `UIAlertController`。
- 存活窗口延长：+1.942s `flex.window.shown`、+3.371s `runtime.ready`、**+7.377s 首次写出 `jbshield.hits` `(4s)`**、+9.248s `flex.key.stolen`。对比 3.10.60 在 +5.929s 就静默消失，进程至少多活了 3.3s 且跨过了 4s 快照点。4s 快照内容：`total=1040 path=369(.../.thebootstrapped) scheme=2(cydia://) env=74(DYLD_IMAGE_SUFFIX) image=418(.../roothideinit.dylib) proxy=166(...) alert=1(UIAlertController) runtime=10(sysctl:kern.proc)`。
- 结论：吞掉第一个 `UIAlertController` 并未终止风控流程；用户屏幕上仍能看到提示，说明还存在**非 `UIAlertController` present 路径**的提示载体，或提示后仍有独立的退出逻辑。

### 4.9.2 遥测与路径泄漏的正确读法（避免误判）

- **sample 只记录第一次命中**：`FLEXingJBProbeRecordHit` 用 `__atomic_compare_exchange_n` 抢占首次写入，`image=418(.../roothideinit.dylib)` 只表示第一次被隐藏的镜像名是它，不代表 App 拿到了这个名字——后续 418 次 `_dyld_get_image_name` 命中的返回值都被替换成了封面库名（`FLEXingJBSDyldGetImageName`）。
- **App 构造的路径本身已带精确哈希**：`path=369` 的样本是 App 传给文件接口的原始路径参数 `.../.jbroot-21BD8F4D03E55CE4/.thebootstrapped`，不是钩子返回的结果。钩子能让这些路径返回 ENOENT（`FLEXingJBSCPathHidden`），但无法阻止 App 把带哈希的路径**拼出来**。
- **为什么钩子拦不住哈希来源**：jbroot 根路径字符串只可能来自进程启动时的环境/加载信息副本（如 `JBROOT`、`DYLD_INSERT_LIBRARIES` 的值），而 `FLEXingJBSScrubProcArgs` 只清洗经 libc 的 `sysctl` / `sysctlbyname` / `syscall(SYS_sysctl)` 读出的缓冲区；加固 SDK 若用内联 `svc` 直接发起 `sysctl`，或宿主/roothide 在 `%ctor` 之前已缓存 `jbroot()` / `environ` 指针，用户态钩子与后置清洗都观测不到。这同时解释了 3.10.59 的 environ 原地覆写为何**既没减少哈希泄漏（+0.13s 的 `startForBundle` 时机晚于加载期缓存）又破坏了农行缓存指针**。

### 4.9.3 3.10.62 改动（纯取证，零屏蔽行为变化）

1. **非 `UIAlertController` 的 presented 控制器取证**：`FLEXingJBSLogPresentedSeen` 在 `presentViewController:` 未吞分支对所有 `presented` 调用——是 `UIAlertController` 仍走原 `jbshield.alert.seen`（上限 6 条，格式不变），其它控制器写 `jbshield.present.seen`（`presentedClass | from presenterClass`，上限 8 条，跳过 `presenter` / `presented` 任一类名带 `FLEX` 前缀者）。
2. **独立高层级 `UIWindow` 取证**：在 `Tweak.xm` 既有 `-[UIWindow setHidden:]` 的非 FLEX 分支，当 `currentBundleJailbreakShieldEnabled && self.windowLevel >= 2000` 时写 `window.level.probe`（`window=<窗口类> level=<level> root=<rootViewController类> key=YES/NO`），按 `窗口类|level|rootVC类` 去重、最多 20 种。不改窗口显示/隐藏行为。
3. **`kern.procargs2` libc 读取计数**：新增 `gJBSProcargs2ScrubCount` 原子计数，在 `FLEXingJBSSysctl`、`FLEXingJBSSysctlbyname`、`FLEXingJBSSyscall(SYS_sysctl)` 三处 `KERN_PROCARGS2` 清洗分支各 `__atomic_fetch_add` 一次（C 钩子内不调 ObjC）；`FLEXingJBSWriteHitSnapshot` 在 `jbshield.hits` detail 末尾写 `procargs2Scrub=<N>`（位于 reason 之前），快照去重按含该计数的完整 detail 比较，计数变化会触发新快照。

### 4.9.4 下一轮 trace 判读对照（未判读前不加新的屏蔽行为）

| 下一轮现象 | 结论 | 对应下一步动作 |
| --- | --- | --- |
| 出现 `jbshield.present.seen`（业务类名） | 屏幕提示是自定义控制器经 `present` 弹出 | 针对该类名的精确规则或扩充特征（先确认不误伤正常业务页） |
| 无 `present.seen`，出现 `window.level.probe` 且 `root=` 非系统/FLEX 类 | 屏幕提示来自独立 `UIWindow`（level>=2000）直接显示 | 定点处理该窗口载体，而不是继续改 `UIAlertController` 关键词 |
| 两者都无（且仍见用户描述的风控弹窗） | 提示是 `UIView` 直接加到既有窗口层级，不经 present / 新窗口 | 再做定点层级取证；不预先 hook 全局 `addSubview:` 热路径 |
| `procargs2Scrub=0` 且 `path` 样本仍含 `.jbroot-<hash>` | 哈希来自内联 svc 或 `%ctor` 前缓存 | 不再尝试擦除进程环境；转向阻断「判定 → 提示 → 退出」执行链 |
| `procargs2Scrub>0` 且 `path` 样本仍含 `.jbroot-<hash>` | libc 接口确实被读，但 `FLEXingJBSScrubProcArgs` 未覆盖对应字符串形式 | 修正 `FLEXingJBSScrubProcArgs` 解析，不触碰 `environ` 原地内存 |

### 4.10 3.10.63：RootHide 黑名单逆向与四面进程内对齐

- 完整逆向报告：`Docs/ROOTHIDE_BLACKLIST_REVERSE.md`（基于 `com.roothide.manager_1.4.1` deb 解包与 `Bootstrap-basebin` 官方源码交叉核对）。
- 核心结论：RootHide 黑名单能骗过工行而 Choicy 全禁注入不能，是因为前者在 launchd/lsd/cfprefsd/SpringBoard 守护进程层按客户端 pid 过滤越狱 job/pid/coalition/URL scheme/插件/UTI，并收回 jbroot 沙盒扩展、取消 `cy:`/`lh:` 的 `mach-lookup` 自动放行；途虎闪退则是检测注入加载链本身（Choicy 非全禁下允许/禁用 FLEXing 都崩）。
- 进程内对齐（全部纯返回值过滤、无环境覆写、无退出钩子）：
  1. `sandbox_check`（新增 C 钩子，预期 `installed=28`）：`mach-lookup` 查 `cy:`/`lh:`/越狱服务名返回 EPERM；`file-*` 查内置隐藏路径返回 EPERM（模拟无 jbroot 沙盒扩展）。
  2. `bootstrap_look_up`（新增 C 钩子）：上述服务名返回 `BOOTSTRAP_UNKNOWN_SERVICE`（1102）并置空端口。
  3. `sysctl(KERN_PROC)` 进程表压缩：剔除 `kp_proc.p_comm` 为 `sshd`/`dropbear`/`frida`/`cydia`/`sileo`/`zebra`/`substrated`/`ellekit`/`jailbreakd`/`bootstrapd` 前缀的条目并扣减 `*oldlenp`（`KERN_PROCARGS2` 分支不受影响）；新增 `proc_pidpath` 钩子隐藏越狱路径。
  4. `LSApplicationWorkspace`：`canOpenURL:` 与 `applicationsAvailableForHandlingURLScheme:` 过滤越狱 scheme，兜住绕过 `UIApplication` 的私有查询。
  5. 新增 `jbshield.roothide` trace：用 `gOrigOpen` 绕开自家路径钩子读取 `<jbroot>/var/mobile/Library/RootHide/RootHideConfig.plist`，输出 `blacklisted=` 与 `blacklistDisabled=`，只读不改配置。

## 5. 命中遥测与诊断（`jbshield.hits` / `crash.probe`）

- 每条命中路径都会在热路径内调用 `FLEXingJBProbeRecordHit(kind, sample)`：`__atomic_fetch_add` 计数 +
  `__atomic_compare_exchange_n` 抢到「首次样本」后 `memcpy`，**不分配内存、不调用 ObjC、不加锁**。
- 汇总时机（`FLEXingJBSScheduleHitReport`，经 `FLEXingRunWhenRuntimeReady` 延迟到启动完成之后注册）：
  - 运行时安全门放行后 4.0s 在主队列快照一次；
  - `UIApplicationDidEnterBackgroundNotification`；
  - `UIApplicationWillTerminateNotification`。
- 摘要格式（`FLEXingJBProbeHitSummary`）：

  ```
  total=37 path=31(/var/jb) env=4(DYLD_INSERT_LIBRARIES) image=2(...) proxy=0 alert=0 runtime=0 scheme=0
  ```

  同一份摘要不重复写；写入的 trace 事件名为 `jbshield.hits`，detail 末尾附触发原因 `(4s)` / `(background)` / `(terminate)`。
- 注入诊断页读取最近一条 `jbshield.hits`，在越狱检测屏蔽状态段下方展示「越狱屏蔽命中：…」。
- 进程内诊断字典（`-[FLEXingJailbreakShield diagnostics]`）包含 `enabled`、`bundle`、`hooks`、
  `cPathFilterActive`、`hits`（按 kind 的 `{count, sample}`）与 `hitSummary`。
- 启动 trace 相关事件：`jbshield.start`（`bundle=… objcHooks=N cPathFilter=YES/NO`）、`jbshield.c-hooks`
  （`MSHookFunction` 不可用时降级为仅 ObjC 钩子）、`jbshield.audit`（3.10.59，`procargsLeak=… imageCovers=…`；3.10.60 起 `procargsLeak>0` 属安全模式预期，仅作观测）、
  `jbshield.alert.seen`（3.10.59，未吞掉的 `UIAlertController` 原文）、`jbshield.alert.swallowed`、`flex.autoshow.skipped`
  （3.10.59，屏蔽开启跳过启动自动面板）、`jbshield.present.seen`（3.10.62，未吞掉的非 `UIAlertController` presented 控制器）、
  `window.level.probe`（3.10.62，`Tweak.xm` 记录 level>=2000 非 FLEX 窗口）、`jbshield.stop`、`jbshield.hits`
  （3.10.62 起 detail 末尾附 `procargs2Scrub=<N>`）。

---

## 6. 稳定性原则（为什么这样写）

1. **不 hook 自举热路径**：不再 hook ObjC 运行时（`objc_getClass` / `objc_lookUpClass` / `class_getImageName`）、
   `dlsym`、`dladdr`、`dlopen`、`posix_spawn` 等；不在类查找钩子里调用 ObjC / `dispatch_once`（`+initialize` 期间会递归
   `dispatch_once` 崩溃）；不做启动期全量类扫描。
2. **C 钩子内纯 C**：`FLEXingJBSOpen` / `stat` 系列 / `readdir` 等钩子只做原子读标志、静态表子串比较、
   原子计数与 `memcpy`，不创建 ObjC 对象、不分配内存、不加锁。
3. **调用方豁免用预计算地址区间表**：`FLEXingJBCCallerShouldBypassPathHiding` 只查启动时构建的
   `gJBCExemptRanges`（rootless 加载器 / 注入框架 / 系统运行时 / 自身镜像），不在热路径 `dladdr`。
4. **启动期类枚举安全门**：`%ctor` / dyld 初始化器阶段不允许任何全量类枚举。`FLEXingRunWhenRuntimeReady` 把
   扫描排到「`UIApplicationDidFinishLaunchingNotification` 或 `UIApplicationDidBecomeActiveNotification` 之后再静默 1.5s」
   执行（非 UIKit 进程或通知已错过时，主队列 runloop 启动 4.0s 后兜底），放行时写一条 `runtime.ready` trace。
   **放行后的全量类枚举也必须在主线程同步执行**（数据过滤、信息流兜底隐藏已改）：3.10.52 在放行后仍把
   `objc_getClassList` 派到后台队列，与主线程 Swift 类元数据实例化并发，农行 `MbapMPaaS`（`dispatch 队列 →
   FLEXingDFScanAllClasses → libobjc → SIGSEGV`）与途虎 7.85（主线程 `swift_getObjCClassMetadata`）都在启动约
   0.5–1s 崩溃；主队列串行后不存在跨线程抢运行时状态的问题。
   原因：大型 Swift App 启动后 1s 左右仍有后台线程实例化 Swift 类元数据，此时 `objc_getClassList` 会与 Swift 运行时
   竞争并崩在随机地址（EXC_BAD_ACCESS / SIGBUS）。
5. **命中汇总只在主队列快照**：C 钩子不碰 `NSString` / `NSMutableString`；快照与 trace 写入只在通知回调 / 延迟块里做。

---

## 7. 边界与已知限制

- 只影响**被注入的宿主 App 进程内**的检测；服务端风控、设备指纹上报后的云端判定、系统级 / 内核级检测不在范围内。
- 只屏蔽「探测与提示」，不伪造设备状态：例如不会改变 App 自己的完整性校验（代码签名 / 反调试 ptrace 检测等），
  也不会隐藏 FLEXing 自身以外的第三方注入库的真实行为。
- 隐藏路径 / 目录项过滤按子串匹配；如某个 App 的正常资源名恰好包含专有探针词（如 `zebra`），该文件也会被隐藏，
  可把对应词从探针表移除或在自定义路径里规避。
- 进程环境脱敏采用「仅 `unsetenv`」安全模式：用户态 `environ` 指针数组已摘除探针变量，但内核 `kern.procargs2` 可见的原始栈字符串字节不擦除（`jbshield.audit procargsLeak>0` 即由此而来）；这是为避免原地覆写破坏 roothide 加载器 / 风控 SDK 缓存指针而做的稳定性取舍。
- 镜像名伪装只替换名字（3.10.59 起返回封面表中的真实系统库名），不改变 dyld 的镜像索引 / 计数；App 自身调用
  `_dyld_get_image_header` / `_dyld_get_image_vmaddr_slide` 时隐藏镜像成对返回同一封面镜像的 header 与
  slide，系统库（libunwind / backtrace / dyld 内部）仍拿真实值，避免误伤栈展开与符号化。
  封面数量最多 16 个（`imageCovers=`），隐藏镜像多于封面时会出现重名，但 name/header/slide 始终自洽。
- 弹窗关键词过滤仅针对文本包含风险类关键词的 `UIAlertController` / `UIAlertView`，且不吞 FLEXing 自己的弹窗；3.10.61 起关键词表补入工行风控文案的 4 个特征短语（见 §4.8.2），刻意不使用 `安全提示` / `账户及资金安全` 等银行日常也会使用的宽泛词。
- 开关关闭 / 撤销授权时只还原 ObjC 方法 IMP；C 层 `MSHookFunction` 钩子保留但受 `gJBSActive` 原子标志门禁，
  过滤表按 `reload` 结果回落为仅扩展包画像。

---

## 8. 相关文件索引

- `Shared/FLEXingJailbreakProbes.h` / `Shared/FLEXingJailbreakProbes.m`
- `Shared/FLEXingAppConfig.h` / `Shared/FLEXingAppConfig.m`
- `Shared/FLEXingPackManager.h` / `Shared/FLEXingPackManager.m`
- `Shared/FLEXingConfig.h` / `Shared/FLEXingConfig.m`
- `Patches/FLEXingJailbreakShield.h` / `Patches/FLEXingJailbreakShield.m`
- `Patches/FLEXingRuleInstaller.m`（在 admission 门禁之前 `startForBundle:`）
- `Tweak.xm`（`currentBundleAllowsJailbreakShield` 门禁）
- `FLEXingManager/FLEXingAppSettingsViewController.m`
- `FLEXingManager/FLEXingInjectionDiagnosticsViewController.m`
- `FLEXingManager/FLEXingUsageViewController.m`
- `tools/test_smartpacks.py`（3.10.53 通用化 + 3.10.54 加固适配 + 3.10.55 崩溃取证 + 3.10.56 环境直读与镜像成对伪装 + 3.10.57 共享缓存符号兜底与坏 PC 回溯 + 3.10.58 枚举补洞与 procargs2 修正 + 3.10.59 封面表 / 自动面板抑制 + 3.10.60 农行回滚断言组 + 3.10.61 工行弹窗关键词断言组 + 3.10.62 弹窗与 procargs2 取证断言组）
