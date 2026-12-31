# FlexPatch（FLEXing）

> **越狱源（Sileo / Zebra）**：<https://small-white-rabbit.github.io/FLEX_FSI/>
>
> 在 Sileo / Zebra 添加该源后刷新即可安装与更新，无需手动下载 deb；入口页带一键添加按钮与源地址复制。

[![Build roothide DEB](https://github.com/small-white-rabbit/FLEX_FSI/actions/workflows/build-roothide-deb.yml/badge.svg)](https://github.com/small-white-rabbit/FLEX_FSI/actions/workflows/build-roothide-deb.yml)
[![Build rootless DEB](https://github.com/small-white-rabbit/FLEX_FSI/actions/workflows/build-rootless-deb.yml/badge.svg)](https://github.com/small-white-rabbit/FLEX_FSI/actions/workflows/build-rootless-deb.yml)
[![Platform](https://img.shields.io/badge/platform-iOS%2015%2B-blue)](#环境要求)
[![Version](https://img.shields.io/badge/version-3.10.63-green)](https://github.com/small-white-rabbit/FLEX_FSI/releases/latest)
[![License](https://img.shields.io/badge/license-BSD--3--Clause-lightgrey)](Licenses/FLEXing_LICENSE)

**FLEX4 UI inspection × Flex3-style runtime method hooks × ad blocking — a jailbroken iOS tweak with its own manager app.**
**FLEX4 UI 探查 × Flex3 式方法 Hook × 去广告 —— 越狱 iOS 插件 + 独立管理 App。**

[English](#english) · [中文简介](#中文简介) · [详细文档](#详细文档中文)

---

## English

### What it is

FlexPatch is a jailbreak tweak for iOS 15 and later. It injects into a target app only when you authorise it, and gives you four capabilities in one place:

1. **FLEX4 inspection** — the full FLEX debugger (view hierarchy, element picker, globals) inside the app you are debugging.
2. **Flex3-style runtime rules** — skip methods, override return values, rewrite arguments, hide views, filter ad arrays, collapse blank rows.
3. **An ad-blocking pipeline** — a scored global ad scout, launch-ad handling (flow-level skip, fallback skip, position memory), feed-ad filtering at the data layer, and a placeholder healer that reclaims the empty rows ads leave behind.
4. **Smart packs & AI analysis** — an offline-built `.fxpack` inference pack for the ad scout and smart recognition centre, plus a single-tree JSON analysis bundle with a validated rule round-trip.

Two products ship in one `.deb`: the injected tweak (`Tweak.xm`, `SpringBoard.xm`, `Patches/`, `Shared/`) and the standalone manager app **FLEXing** (home · test bench · import/export · settings).

### Highlights

| Area | What you get |
| --- | --- |
| FLEX integration | Three-finger long press (~0.5 s) to open, optional auto-show; five `FlexPatch` entries in FLEX Globals (rules, AI bundle, recognition diagnostics, rule audit, network rules) plus `ads` and `net` buttons in the FLEX toolbar. Panel text, tint and bar appearance are normalised so the host app's `UIAppearance` cannot make the panel unreadable. |
| Rule engine | **19 actions across 3 layers** — method (skip / return value / set argument / call-orig-then-override / filter ad items / skip insertion / invoke finish / clean subviews / hide web ad), view (hide / alpha / disable interaction / remove / persistent hide / collapse ad cell), data/legacy. Four legacy layout/domain actions are kept for compatibility only. |
| Conditions | Any rule can be gated on up to **8 conditions** (all-of / any-of): key paths on `self`, or the Nth argument itself or its properties, with equals / contains / prefix / suffix / greater / less / truthy / falsy / empty / non-empty / is-kind-of. |
| Global ad scout | One pass over every window, **14 weighted dimensions**, thresholds 30 / 60 / 80, optional 45-second deep observation window, one-tap clean-up persisted as per-app rules. |
| Launch ads | Per-app `启动广告处理` switch: `launchFlow` flow-level skipping (`adGate` / `stageEntry` / `homeTransition` / `completion`), S0/S1/S2 end-signal layers, and a fallback that recognises and taps skip controls within a 10-second cold-start window, remembers normalised positions, and never persists a mis-tap. |
| Feed ads | Data-layer filtering removes ad objects before the list builds a row; a view-layer fallback hides ad style subclasses that no rule sampled; the F6 placeholder healer reclaims leftover height across four sizing channels; a cross-app ad-family memory library learns confirmed ad classes. |
| Motion ads | Optional per-app shield that stops CoreMotion start calls and swallows shake gestures, so "shake to jump" ads no longer leave the app. |
| Smart packs | Built-in `flexing-smart-pack-cn.fxpack` (613 selector priors, 19 patterns, 1,464 hints, 475 ad-class / 237 launch-class profiles, 9 launchFlow patterns, 0 ad rules, 0 network rules); its intelligence + knowledge baseline is compiled into the binary. |
| AI analysis bundle | A single tree JSON (schema v3) with view tree, class index, evidence fusion, list structures, data flow, lifecycle diff, full-page ad slots and motion-ad detection — plus a validated rule round-trip. |
| Diagnostics | Injection trace, a few-KB identification report, a "hit ≠ effective" rule audit, a hook arbitration registry, and hot-path performance budgets. |
| Manager app | Four fixed tabs — home, test bench, import/export, settings. Per-app switches, rule CRUD / bulk edit / bisection, app-wheel test bench, method & network rule import/export, three share channels, and per-app ad-family memory. |

### Design invariants

These are enforced by the code, not aspirations:

- **Admission first.** No `Applications` entry means no `dlopen` of libFLEX and no rule installation at all — an unauthorised process runs none of the rule chain.
- **No UIKit queries inside sizing hooks.** `cellForRowAtIndexPath:` / `visibleCells` there recurse into the main thread; the healer passes a thread-local re-entry gate before anything else.
- **Never touch reusable cells.** No `hidden` / `alpha` / `userInteractionEnabled` on a reusable cell class; only `contentView` may be collapsed, and only for confirmed ad cells.
- **No runtime class sweep on background threads.** Discovery uses `objc_getClassList` + `class_copyMethodList`, never `class_getInstanceMethod` over the full class table (it triggers `+initialize` / `resolveInstanceMethod:`).
- **Rules are never silently disabled or rewritten.** The rule schema stays at version 1, so older clients keep reading files written by newer builds.

### How it works

```text
FLEXingManager.app ──writes per-app rules──▶  target app container
        ▲                                              │
        │  scans containers for traces / rules         ▼
        └──────────────────────────── FLEXing.dylib (injected on demand)
                                        ├─ FLEX4 (loaded lazily)
                                        ├─ L1 method rules / L2 view rules
                                        ├─ ad scout + data-layer filter + F6 healer
                                        ├─ LaunchFlowSkipper + fallback ad skip
                                        └─ smart-pack inference baseline
```

Rules live in each app's own container. The injected process never read-modify-writes shared preferences, so configuration written by the manager app is never clobbered.

### Requirements

- Jailbroken iOS 15.0+ device. Packages build for **roothide** (`iphoneos-arm64e`), **rootless** and **rootful**.
- [ellekit](https://github.com/evelyneee/ellekit) (Substrate-compatible layer).
- To build: [Theos](https://github.com/theos/theos) (roothide users: [roothide/theos](https://github.com/roothide/theos)) on macOS with Xcode clang — the roothide package needs the versioned ptrauth arm64e ABI. Python 3 is used by build scripts.

### Install

Add the jailbreak repo in Sileo / Zebra and install **FlexPatch Beta** from there (updates are delivered on refresh):

```text
https://small-white-rabbit.github.io/FLEX_FSI/
```

Or install a `.deb` manually:

```bash
apt install ./com.roothide.flexpatch_<version>_iphoneos-arm64e.deb
```

Respring, open **FLEXing**, add the target app, then **fully quit that app from the app switcher and relaunch it**. A background/foreground cycle does not reload the tweak.

### Build

```bash
git clone --recursive https://github.com/small-white-rabbit/FLEX_FSI.git
cd FLEX_FSI
export THEOS=/opt/theos

make clean package FINALPACKAGE=1                                           # rootless
make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide ARCHS=arm64  # roothide
make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME= ARCHS=arm64          # rootful
```

The Makefile applies **13** text patches to the vendored FLEX submodule through `tools/apply_flex_patches.sh`, regenerates `FLEXing.plist` with `tools/flex4-autoflex-option-a.py`, stages the built-in `.fxpack`, and syncs the version from `control` into the app's `Info.plist`. See [从源码构建](#从源码构建) for maintenance rules.

### Repository

The tweak is `Tweak.xm` + `Patches/` (rule engine, ad scout, healer, AI bundle, smart-pack runtime) + `Shared/` (config, path search, share centre, network model); the app is `FLEXingManager/`. About 190 source files and 100k lines excluding the generated `FLEXingBuiltInPackData.h` (repo name `FLEX_FSI`). FLEX and Reflex are vendored as git submodules.

### Disclaimer & license

For debugging apps you develop or are authorised to test. FlexPatch does not unlock paid tiers, memberships or VIP entitlements and will not be extended to do so. Licensed under **BSD-3-Clause**; third-party licences are in [Licenses](Licenses).

---

## 中文简介

FlexPatch 是面向 iOS 15 及以上越狱设备的插件：**按 App 授权注入**，把四件事放在同一个入口里。

1. **FLEX4 探查** —— 完整的 FLEX 调试器（视图层级、元素选取、Globals），只在你授权的 App 里加载。
2. **Flex3 式运行时规则** —— 跳过方法、覆盖返回值、改写参数、隐藏视图、过滤广告数组、坍陷空白行。
3. **去广告链路** —— 全局广告探索打分、启动广告处理（流程级跳过 + 备用跳过 + 位置记忆）、信息流数据层过滤，以及把广告残留空白行收掉的占位自愈。
4. **智能扩展包与 AI 分析包** —— 离线构建的 `.fxpack` 推理情报包，以及单树 JSON 分析包与校验过的规则回导。

一个 `.deb` 里有两个产物：注入侧插件（`Tweak.xm`、`SpringBoard.xm`、`Patches/`、`Shared/`）和独立管理 App **FLEXing**（首页 · 测试台 · 导入导出 · 设置）。

### 关键能力

| 分区 | 内容 |
| --- | --- |
| FLEX 集成 | 三指长按约 0.5 秒呼出，可配置进入即开；Globals 并列五个 `FlexPatch` 入口（规则 / 导出AI分析包 / 识别诊断 / 规则检查 / 网络规则），工具栏新增 `ads`（全局广告探索）与 `net`（网络监控）。面板字体、tint、导航栏外观统一写死，宿主 App 的 `UIAppearance` 改不动它。 |
| 规则引擎 | **三层 19 个动作**：方法层（跳过 / 覆盖返回值 / 改参数 / 先调原实现再覆盖 / 过滤广告条目 / 拦截广告插入点 / 触发结束 / 自动清扫广告子视图 / 网页广告 CSS 隐藏）、视图层（隐藏 / 透明 / 禁交互 / 移出视图树 / 持久隐藏 / 广告 Cell 受控坍陷）、布局层与域名拦截仅兼容保留。 |
| 命中条件 | 单条规则最多 **8 条条件**（全部满足 / 任一满足），可看 `self` 的键路径，也可看第 N 个参数本身或它的属性：等于 / 包含 / 开头 / 结尾 / 大于 / 小于 / 为真 / 为假 / 为空 / 非空 / 类型是等。 |
| 全局广告探索 | 一次扫描全部窗口，**14 维组权重评分**，分档 30 / 60 / 80，可选 45 秒深度观察窗，一键清扫并落盘为按 App 隔离的持久规则。 |
| 启动广告处理 | 单 App 开关：扩展包 `launchFlow` 流程级跳过（`adGate` / `stageEntry` / `homeTransition` / `completion`）、S0/S1/S2 结束信号层，以及冷启动 10 秒窗口内的备用点击与位置记忆（稳定 / 周期 / 无规律分别处理，打偏坐标不落盘）。 |
| 信息流广告 | 数据层在建行之前把广告对象剔掉；视图层兜底隐藏规则没采到的样式子类；F6 占位自愈在四条尺寸通道上收回残留行高；广告类族记忆跨 App 公共资料库按父链命中。 |
| 摇一摇广告 | 单 App 可选屏蔽（默认关闭）：停掉 CoreMotion 启动调用并吞掉摇动手势，不写常驻规则，关闭即还原。 |
| 越狱检测屏蔽 | 单 App 可选屏蔽（默认关闭，独立于规则授权）：启动最早期屏蔽文件 / 路径 / 写入测试、越狱 URL Scheme 与 openURL、注入与安全模式环境变量、`syscall` 直调 / `statfs` / `fork`、`P_TRACED`、dyld 镜像名伪装、代理设置伪装、越狱提示弹窗，不写常驻规则，关闭即还原。 |
| 智能扩展包 | 内置 `flexing-smart-pack-cn.fxpack`（v2.5.1：580 个先验、27 个模式含 8 条跨 App 复用 `xapp-*`、1,483 条线索、727 个广告类 / 372 个开屏类画像、9 条 launchFlow 模式，0 条静态规则、0 条网络规则、0 按 App 约束）；其 intelligence + knowledge 基线已编译进二进制常驻。 |
| AI 分析包 | 单个树形 JSON（schema v3）：视图树、类索引、证据融合、列表结构、数据流、生命周期差异、整页广告位、摇一摇广告，外加校验过的规则回导。 |
| 诊断 | 注入 trace、几 KB 的识别诊断、「命中 ≠ 有效」的规则检查、钩子仲裁登记表、热路径性能预算。 |
| 管理 App | 固定四页「首页 / 测试台 / 导入导出 / 设置」：按 App 开关、规则增删改与批量编辑、半自动定位、App 图标滚轮测试台、方法 / 网络规则导入导出、三条分享通道。 |

### 五条不妥协的约定

- **先授权再注入**：`Applications` 里没有条目的 App，连 libFLEX 都不 `dlopen`，规则安装链一条都不跑。
- **尺寸钩子里不碰 UIKit**：`cellForRowAtIndexPath:` / `visibleCells` 在主线程会递归；自愈先过线程内重入闸。
- **可复用 Cell 绝不写 hidden / alpha / 交互**：只坍陷 `contentView`，且只对已确认的广告 cell。
- **后台线程不做全类表方法查找**：只用 `objc_getClassList` + `class_copyMethodList` 比对，避免 `+initialize` 抢跑。
- **规则只增不改**：升级不会自动停用或改写旧规则，schema 恒为 1，旧客户端仍能读新文件。

### 环境与安装

已越狱 iOS 15.0+，依赖 ellekit；构建用 Theos + macOS/Xcode clang（Python 3 供构建脚本使用）。安装后 respring，在 **FLEXing** 里添加目标 App，再**从后台彻底退出该 App** 重新打开（仅切前后台不会重新加载）。

### 许可

BSD-3-Clause，第三方组件许可见 [Licenses](Licenses)。仅用于调试自己开发或已获授权的 App，不提供会员 / 付费权益绕过。

---

# 详细文档（中文）

版本号以 [control](control) 为单一来源；逐版本更新内容随构建产物发布在 [GitHub Releases](https://github.com/small-white-rabbit/FLEX_FSI/releases)，本文只描述当前代码的功能与边界。

## 目录

- [功能特性](#功能特性)
- [注入侧入口地图](#注入侧入口地图)
- [规则引擎](#规则引擎)
- [全局广告探索](#全局广告探索)
- [启动广告处理：流程级跳过、备用跳过与位置记忆](#启动广告处理流程级跳过备用跳过与位置记忆)
- [信息流广告、占位自愈与广告类族记忆](#信息流广告占位自愈与广告类族记忆)
- [摇一摇 / 传感器互动广告](#摇一摇--传感器互动广告)
- [网页广告与外部情报库](#网页广告与外部情报库)
- [网络规则与订阅](#网络规则与订阅)
- [智能扩展包（.fxpack）](#智能扩展包fxpack)
- [AI 分析包与规则回导](#ai-分析包与规则回导)
- [分享与导出](#分享与导出)
- [独立管理 App「FLEXing」](#独立管理-appflexing)
- [环境要求](#环境要求)
- [安装](#安装)
- [快速上手](#快速上手)
- [从源码构建](#从源码构建)
- [项目结构](#项目结构)
- [持续集成](#持续集成)
- [诊断与常见问题](#诊断与常见问题)
- [贡献](#贡献)
- [许可证与致谢](#许可证与致谢)

---

## 功能特性

### FLEX UI 集成

- 内置 FLEX4（基于 [FLEXTool/FLEX](https://github.com/FLEXTool/FLEX)），按 App 决定是否加载，支持「窗口就绪 / 首次手势」两种 UI 加载时机。
- 三指长按屏幕约 0.5 秒呼出 FLEX 面板；也可配置为进入 App 自动打开。
- FLEX Globals 并列注册五个入口：`FlexPatch 规则`、`FlexPatch — 导出AI分析包`、`FlexPatch — 识别诊断`、`FlexPatch — 规则检查`、`FlexPatch — 网络规则`；底部工具栏新增 `ads`（全局广告探索）与 `net`（网络监控 / 状态页）。
- **统一外观**：`Shared/FLEXingUIStyle.h` 把面板按钮统一为固定系统字体与色板，显式写死各状态 `titleTextAttributes`，导航栏 / 工具栏使用独立 `UINavigationBarAppearance` / `UIToolbarAppearance`，并对 FLEX 窗口内文本做字体族归一与透明色兜底；宿主 App 自身的 UI 一律不改动。
- **提示与二次确认**：`Shared/FLEXingNoticePanel` 用自绘不透明卡片 + 独立高层级窗口，避免被系统透明弹窗或广告悬浮窗遮挡。
- **符号冲突防护**：`FLXWindowClass` 加 `visibility("hidden")`，防止与其他 tweak 预载的 FLEX 冲突导致 `dlsym` 命中本 dylib 的数据对象。

### 规则引擎

- **L1 方法层**：覆盖返回值、跳过原实现、修改参数、先调用原实现再覆盖返回值、过滤广告条目、拦截广告插入点、触发结束 / 跳过、自动清扫广告子视图、网页广告 CSS 隐藏。
- **L2 视图层**：隐藏、透明、禁用交互、移出视图树、持久隐藏（抗复用）、广告 Cell 受控坍陷（F5）。
- **L3 布局层（旧版，仅兼容保留）**：约束归零、frame 归零、列表行高归零 —— 行高已由 F6 在尺寸层接管，新建规则不要再选。
- **条件拦截**：一条规则最多 8 条条件，全部满足 / 任一满足；可看 `self` 或第 N 个参数（含属性），支持等于 / 不等于 / 包含 / 开头 / 结尾 / 大于 / 大于等于 / 小于 / 小于等于 / 为真 / 为假 / 为空 / 非空 / 类型是。看第 2 个以后参数、或第 1 个参数不是对象时自动改走转发引擎安装（兼容模式，无需开关）。旧版保存过的多条件规则若丢失条件会明确显示「条件丢失」，不会退化成无条件生效。
- **规则管理**：启用 / 停用、置顶、搜索筛选、批量删除 / 启停 / 设置动作、单条详情编辑、安装状态回显。**插件绝不自动停用、改写或删除旧规则**。

### 去广告

- **全局广告探索（ads）**：14 维评分、45 秒深度观察、三类候选分区、一键清扫落盘，见[全局广告探索](#全局广告探索)。
- **启动广告处理**：单 App 开关，覆盖流程级跳过（`launchFlow`）、S0/S1/S2 结束信号、备用跳过与位置记忆，见[启动广告处理](#启动广告处理流程级跳过备用跳过与位置记忆)。
- **信息流广告**：数据层数组过滤、视图层兜底隐藏、F5 受控坍陷、F6 占位自愈、广告类族记忆，见[信息流广告、占位自愈与广告类族记忆](#信息流广告占位自愈与广告类族记忆)。
- **摇一摇广告**：ADS 识别 + 可选屏蔽开关，见[摇一摇 / 传感器互动广告](#摇一摇--传感器互动广告)。
- **网页广告**：WKWebView DOM 探测生成 CSS 选择器 + document-start UserScript / evaluate 双路径隐藏，见[网页广告与外部情报库](#网页广告与外部情报库)。
- **识别诊断**：几 KB 的判定证据 JSON，回答「哪些类被当成广告、数据出口剔了几条、哪些类像广告却没被覆盖、哪些旧动作已弃用」。
- **规则检查**：每次视图层命中后 0.6 秒回看，判为有效 / 空白 / 无效；方法层用直接效果、返回值对照、屏幕旁证三类证据判定；只观察、不改规则。支持右上角「清理」自动停用 / 删除无效规则、清理残留记录与清空检查记录。
- **广告 SDK 预设**：按 App 归类规则与命中统计；SDK 指纹与方法签名校验走 `class_copyMethodList`，不触发 `+initialize`。

### 智能扩展包与 AI 分析

- **智能扩展包**：管理端「导入导出 → 智能扩展包」，内置整合包随 deb 安装且其推理基线编译进二进制常驻，见[智能扩展包](#智能扩展包fxpack)。
- **AI 分析包**：FLEX → Globals →「FlexPatch — 导出AI分析包」，单个树形 JSON（schemaVersion 3），见[AI 分析包与规则回导](#ai-分析包与规则回导)。

### 诊断与稳定性

- **注入诊断**：每次冷启动写一条 `launch.result` 与启动步骤 trace，管理端「设置 → 数据与诊断 → 注入诊断」按时间倒序、按天分组展示；已跳过默认折叠。trace 恒开，单文件超过 400 行或 256KB 时按整行边界保留最近 300 行，并在文件头写 `trace.trimmed` 标记。
- **路径诊断**：查看规则 / 偏好文件落盘路径、容器自检、清理或重建诊断文件。
- 注入进程只写**本进程容器** `Library/Preferences/`，管理 App 扫描各容器读取；启动窗口统一使用 `FLEXingProcessElapsedSinceLaunch()`（`mach_absolute_time` + constructor 基准），不用 `NSProcessInfo.systemUptime`。
- 已取消安全模式：规则是否生效只由单 App 开关、总开关与逐条启停决定；旧 trace 中的 `safemode` 字样仅保留只读兼容显示。

### 独立管理 App「FLEXing」

固定四页：**首页 / 测试台 / 导入导出 / 设置**，规则导入导出只在第三页。

- **首页**：运行状态（已授权 App、已启用方法规则、已启用网络规则）与订阅数量；已添加应用列表（真实图标、名称、总开关、规则数 / 启用数、Bundle ID）；长按整行拖动排序，顺序持久化；右上角「+」进入应用选择 / 搜索。
- **应用设置**：四个分区 —— 基本控制（FLEX 状态三段式「关闭 / 开启 / 自动打开」）、Hook 与加载（Hook 引擎策略、FLEX UI 加载时机、启动广告处理、列表占位自愈、摇一摇 / 传感器跳转屏蔽）、规则（启用 / 停用、详情、左滑删除 / 置顶、批量操作）、备注。右上角「+」直接启动目标 App 并切到「自动打开」。
- **测试台**：App 图标滚轮只列出有规则的 App，正中为选中项；再点一次已选中图标直接启动。按规则内容指纹自动切到刚变动的 App。规则列表只显示当前 App，导航栏搜索常驻；分组头「…」菜单提供倒序（勾选态记忆）、启用 / 关闭全部非置顶规则、半自动定位、导出该应用规则、删除该应用未置顶规则，检测到重复或装不上时额外出现「停用无效规则（N）」。支持左滑删除 / 置顶、长按创建副本 / 复制 JSON、L2 快速修改元素、拖动排序与原生多选。
- **导入导出**：顶部「订阅管理」与「智能扩展包」入口；下方「方法规则 / 网络规则」分段：方法规则分页有剪贴板导入、文件导入（`.json` / `.json.gz` / `.plist`）、导出本地规则、复制规则 JSON；网络规则分页有网络规则管理、匹配测试、剪贴板 / 文件导入网络规则与订阅、导出网络规则与订阅、复制 JSON。导出统一走 `FLEXingRuleExporter` 紧凑 JSON（可选 gzip），导入先预览勾选、按同 UUID 或同目标合并去重并保留本地启停与置顶。
- **设置**：五个分区 —— 默认规则（Hook 引擎策略、FLEX UI 加载时机）、应用列表（添加应用、全部关闭）、网络权限（蜂窝数据权限状态、刷新网络权限）、数据与诊断（本地规则文件、偏好设置文件、规则检查、注入诊断）、关于（版本、使用说明）。

---

## 注入侧入口地图

| 入口 | 位置 | 用途 |
| --- | --- | --- |
| `FlexPatch 规则` | FLEX → Globals | 当前 App 的规则编辑器 |
| `FlexPatch — 导出AI分析包` | FLEX → Globals | 导出分析树 / 导入 AI 规则 |
| `FlexPatch — 识别诊断` | FLEX → Globals | 几 KB 的判定证据（漏判排查） |
| `FlexPatch — 规则检查` | FLEX → Globals | 看每条规则命中后广告是否真的消失 |
| `FlexPatch — 网络规则` | FLEX → Globals | 当前 App 的网络探测与规则管理 |
| `ads` | FLEX 底部工具栏 | 全局广告探索 |
| `net` | FLEX 底部工具栏 | 网络监控：实时活动、命中状态、搜索与多选批量拦截 / 允许 / 复制 |
| 智能识别中心 | 选中元素后 | 概览 / 元素地图 / 广告控制链 / 方法候选 / 全局类 / 广告 SDK / 45 秒深度行为观察 |
| 启动广告处理 | ADS 页右上「备用跳过」/ 单 App 设置 | 流程级跳过 + 备用跳过 + 位置记忆，冷启动自动生效 |
| 摇一摇屏蔽 | ADS 页右上「摇一摇」/ 单 App 设置 | 可选屏蔽摇一摇 / 传感器跳转，默认关闭 |

---

## 规则引擎

规则动作枚举共 19 个（`Patches/FLEXingRuleModel.h`），其中 4 个旧版动作仅兼容保留：

| 层级 | 动作 |
| --- | --- |
| L1 方法层 | 覆盖返回值、跳过原实现、修改参数、先调用原实现再覆盖返回值、过滤广告条目、自动清扫广告子视图、拦截广告插入点、触发结束 / 跳过、网页广告 CSS 隐藏（虚拟类 `FLEXingWebAdHider`） |
| L2 视图层 | 隐藏、透明、禁用交互、从视图树移除、持久隐藏、广告 Cell 受控坍陷（F5） |
| L3 布局层（仅兼容） | 约束归零、frame 归零、列表行高归零 |
| L1 域名拦截（仅兼容） | `BlockAdHosts`：installer 恒传空名单 + NO，不再注册拦截 |

- **返回类型与签名**：L1 规则填写类名、selector、是否类方法、返回值类型（BOOL / 整数 / 小数 / 字符串 / 对象 / nil / JSON 对象字面量），支持通配签名 `?`；返回 block（`@?`）的方法永远拒绝安装。
- **F6 后的动作取舍**：弃用的是与 F6 抢行高的旧动作（frame 归零 / 约束归零 / 行高归零 / 域名拦截）；`PersistentHidden` 仍保留但绝不能装在可复用 Cell 类上；`CollapseAdCell`（F5）只对 `UITableView` 有效，`UICollectionView` / IGListKit 交给 F6；`AlphaZero` 会连带被 F6 收掉行高。判定口径集中在 `FLEXingRuleModel.h` 的 `FLEXingRuleActionIsSuperseded` / `FLEXingRuleActionAdvisory`，编辑器、规则检查、识别诊断三处共用。
- **兼容第一**：插件不会自动停用、改写或删除任何旧规则；规则检查页给旧动作标「⚠ 旧动作」，识别诊断包 `modules.ruleAudit.supersededActions` 逐条列出。

---

## 全局广告探索

入口固定为 FLEX 底部工具栏 `ads` → `FLEXingRuleBridge` → `FLEXingGlobalAdScoutController`。

- **四个分区**：视图控制点 / 全局方法·数据控制点 / 潜在广告类（静态类名候选，默认不勾选、不参与顶部「全选清单」，滚到本区才出现「全选潜在类」）/ 三类候选（视图 / 数据 / 配置，只读，不参与清扫）。
- **14 维组权重评分**（`Patches/FLEXingAdEvidenceModel.h/.m`）：类名与 SDK 指纹、祖先链、内部元素配方、标准广告位尺寸、窗口层级、子树形态、兄弟复现、页面切换 / 生命周期时序、跨页面复现、文本、交互反射、采纳率历史，加保护闸门。分档阈值 `30 / 60 / 80`（疑似 / 较高概率 / 高置信）；业务正向词钳制 ≤40、保护名单精确类钳制 ≤15。
- **深度扫描**：右上角手动开启 45 秒有界观察窗（0.5 秒采样），采集宿主 VC 切换、生灭重载、倒计时递减、自动消失；关闭页面 / 手势下滑 / 点「停止观察」立即掐断，不常驻、不 swizzle。
- **防误杀**：宽内容宿主 / 通用容器 / 混合容器不进清单、不生成类级规则，改为下钻到最浅的广告子视图锚点重新打分；Cell 内锚点强制走 F5 折叠 `contentView`；共用 Cell 类不生成类级规则。
- **清单准入**：只收 ≥80（Recommend）、非冲突、非 Temporary / DataLayerOnly 的高置信项，默认全勾选；点「清扫选中」即时处理并落盘为按 bundleID 隔离的持久规则（备注 `[全局广告探索]`、名称前缀 `全局广告清扫 ·`）。撤销能力已移除，回退请到测试台删除规则。
- **数据出口观察与配置候选**：`dataFlow` 只读观察 JSON 解析路径得出配置候选；配置分组逐路径列出改写原始值 / 改写值 / 命中次数，可逐条停用或恢复做 A/B 验证；列表运行时观察对可见列表的 dataSource / delegate 装只读钩子，到期经 `FLEXingHookRegistry` 自动摘除。
- 清扫采纳与删除规则写入独立的 `outcome-history.json`，同一指纹样本 ≥2 次才参与后续评分。
- 右上角还有「摇一摇」与「备用跳过」快捷开关，与单 App 设置共用配置。

---

## 启动广告处理：流程级跳过、备用跳过与位置记忆

单 App 开关，界面上叫「启动广告处理」（ADS 页右上「备用跳过」是同一配置的快捷入口），没有全局总开关。只开此开关而关掉 FLEX / 规则时，`%ctor` 也会单独调度 installer，不加载 FLEX UI、不装规则。

- **流程级跳过（`FLEXingLaunchFlowSkipper`）**：消费扩展包 `intelligence.launchFlow`（四类定位角色 `adGate` / `stageEntry` / `homeTransition` / `completion`）与 App 精确 `bundleProfiles`；准入判断直接返回 NO 走宿主原生无广告分支，阶段入口跳过并异步按序执行 completion block → delegate 完成 / 失败回调 → 0.12 秒后仍未进首页则调严格 0 参 `homeTransition`；另配 `presentViewController:` / `setRootViewController:` 窄门禁。默认 12 秒窗口 / 8 次预算，只跳过流程、不落常驻规则。
- **S0/S1/S2 与 LAT**：拦截已知 SDK 开屏加载 / 展示（S0）、推进倒计时与调用结束方法（S1/S2T）、规则隐藏开屏后的收尾监视器（LAT）；与规则同时命中时统一经 `FLEXingHookRegistry` 仲裁，规则命中开屏本体 / 顶层开屏 VC / 开屏窗口时备用跳过立即让路，不抢点、不记坐标。
- **备用跳过与位置记忆**：冷启动 10 秒窗口（最长 20 秒）内，UILabel / UIButton 文字 setter 与 UIView 入窗事件钩子即时触发，另有每 0.3 秒一次的有界扫描兜底；触发手段包含合成触摸、自定义手势投递、WKWebView JS、Vision OCR、IOKit HID，均带进程内次数上限。命中后进入 pending 验证，确认广告消失才收尾；成功坐标写入历史（归一化坐标 + 屏幕尺寸 + 方向，最多 12 个点），下次按历史决定记忆与识别交替 / 周期预测 / 纯识别，打偏坐标永不固化。
- **注入总闸**：`FLEXingScoutInjectionScopeAllows` 限定所有代点通道只在提升层级 / 广告类名窗口，或主窗口中当前可见、位于最上层、铺满 ≥85% 整屏且带广告语义的容器子树内生效，并排除业务动作控件；任一滚动容器拖动 / 减速 / 跟踪时不注入。
- **默认值与关闭**：带精确 `launchFlow` `bundleProfiles` 的 App 默认开启流程直达；其余未设置时按外部情报库开屏条目决定默认值，手动覆盖优先。关闭开关会停用全部启动广告处理并清除本 App 已学习的位置。
- 诊断 trace 前缀 `adskip.*` / `launchflow.*` / `launchterm.*`；`FLEXingAdDiagnostics` 报告含 `launchFlowSkipper` 字段。

---

## 信息流广告、占位自愈与广告类族记忆

### 数据层过滤（`FLEXingFeedAdDataFilter`）

- 在后台枚举运行时类，接管几类「返回数组」的列表数据出口：`IGListBindingSectionController` 的 `sectionController:viewModelsForObject:`（item 级）、`IGListAdapterDataSource` 的 `objectsForListAdapter:`（section 级）、业务列表适配器的 `generate*ListViewData:`。
- 判据只认硬证据：驼峰边界上的 `AD` 整词与广告 SDK 前缀（`HCAD` / `GDT` / `BUAD` / `CSJ` / `Pangle` / `Noah` / `Sigmob` …），不用 `recommend` / `banner` / `sponsor` 这类宽松词；返回非数组或数组里没有广告时原样返回，保持对象身份。
- 结论按类名做两层缓存：纯类名硬证据永不失效；整链结论（白名单 → 类名硬证据 → 记忆族兜底）带记忆版本号，记忆变化即整体作废重算。命中路径无锁（`NSCache`），诊断 `modules.feedAdDataFilter.answerTable` 可见命中率。

### 视图兜底隐藏（`FLEXingFeedAdHider`）

只挑「类名带广告语义」且不是 Cell 的 `UIView` 子类族根，给 `didMoveToSuperview` 装类级钩子：进入带 `contentView` 的 Cell 子树即 hidden 自己，行高由 F6 收掉；广告 Cell 类一律跳过（共用 Cell 由 F5 受控坍陷负责）。

### 列表占位自愈（F6，`FLEXingPlaceholderHealer`）

- 不识别广告、不依赖规则，只看「整行确实什么都看不到却仍占高度」，在四条尺寸通道收行高：`preferredLayoutAttributesFittingAttributes:`、`systemLayoutSizeFitting:`、`collectionView:layout:sizeForItemAtIndexPath:`、`tableView:heightForRowAtIndexPath:`。
- **隐藏即收**：规则 / 兜底隐藏藏掉行内容的瞬间直接登记「已确认空白」，下一帧布局高度归零；连续判空才收紧、内容出现立刻还原；行记录带 45 秒存活期与 cell 类名校验，数据快照变化时逐条验下标。
- **准入闸门**：加载中（菊花 / 刷新控件 / skeleton 类）、整屏单页翻页器、可缩放图片行、高度接近整屏的行一律放行；单容器坍陷上限 12 行；诊断 `guards` / `protectedBy` 记录放行原因。
- **性能护栏**：单轮扫描超 4ms 跳过后续 2 轮（快扫阶段不跳）；拖动 / 惯性滚动期间不重走整棵视图树；容器带弱引用缓存、重排请求按列表去抖；诊断 `modules.placeholderHealer.perf` 输出耗时与跳过计数。
- 默认开启，只有单 App 开关；无启用规则的 App 不启动，规则清空即 stop 并还原尺寸钩子。关闭总开关 / 撤销授权时还原已改的 `hidden` / `alpha` / 交互状态与坍陷的行。

### 广告类族记忆（`FLEXingAdMemory`）

- 证据只有三类：数据层确实剔掉过广告条目的类名硬证据、全局清扫里用户逐条确认执行过的广告类、旧版本手动标记；批量测试加的规则不算证据。
- 本 App 记忆写在目标 App 自己的容器（`…admemory.plist`）；管理 App 启动 / 回前台把各 App 记忆里的强标识类（Swift 模块限定名、已知 SDK 类前缀、数据层硬证据）汇总到共享 `com.github.devnoname120.flexing.adlibrary.plist`，注入 App 只读。短通用类名只在本 App 生效。
- 判定顺序：本 App 白名单（「这不是广告」）优先级最高，自身或父层命中即否决；其次是本 App 确认类与公共库确认类（沿父链命中族根）。不再有设置「记忆」分区或管理页。

---

## 摇一摇 / 传感器互动广告

- **识别**：`FLEXingAdControlHeuristics` 按「广告语境 + CamelCase 运动 / 传感器整词（shake / gyro / accelerometer / deviceMotion / motion / twist / tilt / sensor）」识别 App 自身镜像里的摇一摇广告类，排除 `promotion→motion`、`MotionBlur`、系统 `CMMotionManager` 等误判；ADS 全局探索专项补扫并把停止传感器监测 / 摇动触发的入口并入方法控制点清单；AI 分析包顶层 `motionAd` 输出 `classes[].signals` / `triggers[]` / `shieldEnabled` / `recommendations`，`ruleGuide` 禁止对 CoreMotion 系统类生成规则。
- **可选屏蔽（`FLEXingMotionAdShield`）**：单 App 开关，默认关闭，配置键 `AdMotionShieldEnabled`；开启后在本 App 进程内把 `CMMotionManager` 加速度计 / 陀螺仪 / 设备运动启动入口置空，并吞掉 `UIResponder -motionEnded:withEvent:` 的 `UIEventSubtypeMotionShake`；不写常驻规则、不拦广告展示，关闭 / 撤销授权 / 热重载即还原全部钩子。入口：单 App 设置「Hook 与加载」、ADS 页右上「摇一摇」按钮。

---

## 越狱检测屏蔽（`FLEXingJailbreakShield`）

带越狱检测的 App 往往点开即闪退、界面进不去，规则也无从添加。这里沿用「摇一摇屏蔽」的开关式做法：单 App 开关，默认关闭，配置键 `JailbreakShieldEnabled`，入口在单 App 设置「Hook 与加载 → 越狱检测屏蔽」。它**独立于规则授权**：只开这个开关、不授权去广告 / Hook 规则、不加载 FLEX UI，注入侧也会在 `%ctor` 最早期（admission 门禁之前）武装屏蔽钩子，启动结论记为 `jbshield`。

- **文件与路径**：`NSFileManager` 存在性 / 可读可写 / 可删除 / 目录枚举（`contentsOfDirectoryAtPath:`、`contentsOfDirectoryAtURL:`、`subpathsAtPath:`）/ 属性查询 / 符号链接目标 / `createFileAtPath:contents:attributes:`，`NSURL -checkResourceIsReachableAndReturnError:`，`NSString -writeToFile:atomically:encoding:error:` 与 `NSData -writeToFile:options:error:` 写入测试，以及 C 层 `open` / `openat` / `faccessat` / `fstatat` / `readlink` / `realpath` / `syscall`（`SYS_stat` / `SYS_stat64` / `SYS_lstat` / `SYS_access` / `SYS_open` / `SYS_openat` / `SYS_faccessat` / `SYS_fstatat` 等直调包装）与 `FLEXingPackRuntime` 的 `stat` / `lstat` / `access` / `fopen` / `opendir` / `getenv` 过滤表，对内置越狱路径返回不存在或失败。内置路径覆盖 `/var/jb`、`.jbroot`、Dopamine / palera1n / checkra1n / unc0ver / Taurine / Odyssey、Cydia / Sileo / Zebra / Filza、Substrate / Substitute / ElleKit / libhooker / TweakInject、TrollStore / TrollHelper、Frida / Cycript、ssh / apt / dpkg 痕迹、`/etc/master.passwd`、越狱启动项等；全部子串匹配且不区分大小写。
- **环境与运行态**：`getenv` 与 `NSProcessInfo.environment` 去掉 `DYLD_*` / `JB_*` / `JBROOT` / `_MSSafeMode` / `_SafeMode`；`sysctl` / `sysctlbyname` 清除 `P_TRACED`；`statfs("/")` 伪装为只读挂载；`fork` 返回失败；`UIApplication -canOpenURL:` 对越狱工具 scheme 返回 NO，`-openURL:` / `-openURL:options:completionHandler:` 直接吞掉越狱工具 scheme。
- **`_dyld_get_image_name` 对越狱 / 注入镜像返回真实系统库「封面」（`name` / `header` / `slide` 三者来自同一个非隐藏系统镜像，按 index 取模分配，避免全部伪装成同一个 Foundation 被反推 hook；不改索引与计数）**；`objc_copyImageNames` 过滤隐藏镜像名；`CFNetworkCopySystemProxySettings` 返回预建空字典、`NSURLSessionConfiguration -connectionProxyDictionary` 返回 nil（隐藏系统代理 / VPN 配置）。
- **提示弹窗**：`UIAlertController` 标题或正文含越狱 / 设备风险 / 代理 / VPN / 模拟器 / 注入等关键词时吞掉 present（FLEXing 自己的弹窗放行）；旧式 `UIAlertView -show` 同样按关键词吞掉。
- **3.10.60 稳定性回滚**：3.10.59 为追查工行静默退出新增的 `environ` 原地覆写与 `exit` / `_exit` / `abort` / `kill` / `raise` 取证钩子，在农行上引入了 3.10.58 没有的新闪退，已回滚；进程环境恢复「仅 `unsetenv`」、C 钩子恢复 3.10.58 的 25 个符号，镜像封面表 / `jbshield.alert.seen` / 启动自动面板抑制保留。详见 `Docs/JAILBREAK_SHIELD.md` §4.7。
- **3.10.63 RootHide 黑名单思路对齐**：逆向 `RootHide Manager 1.4.1` 与 `roothide/Bootstrap` 开源源码（`launchdhook` / `roothidehooks(lsd, cfprefsd, springboard)` / `libroothide`），确认黑名单生效核心是「launchd 登记黑名单 pid + 收回 jbroot 沙盒扩展 + 守护进程（launchd/lsd/cfprefsd/SpringBoard）按客户端 pid 过滤越狱 job/pid/URL scheme/插件/UTI」，而非 App 内普通路径 hook。为此在 jbShield 进程内补齐可对齐的四面：`sandbox_check`（`cy:`/`lh:` mach-lookup 与越狱路径 file-* 返回 EPERM）、`bootstrap_look_up`（越狱 Mach 服务返回 `BOOTSTRAP_UNKNOWN_SERVICE` 1102）、`sysctl(KERN_PROC)` 从 `kinfo_proc` 数组压缩剔除 sshd/dropbear/frida-server 等越狱进程并扣减 `oldlenp` + `proc_pidpath` 隐藏越狱路径、私有 `LSApplicationWorkspace` 的 `canOpenURL:` / `applicationsAvailableForHandlingURLScheme:` 过滤；并新增只读 `RootHideConfig.plist` 感知 trace（`jbshield.roothide`，经 `gOrigOpen` 绕开自家路径钩子读取），全部纯返回值过滤、不覆写进程环境、不加退出钩子。详见 `Docs/ROOTHIDE_BLACKLIST_REVERSE.md`。
- **3.10.61 工行风控弹窗收敛**：3.10.60 真机验收中农行已全程存活（`installed=25`，`jbshield.alert.swallowed`），工行则在 +1.782s 写出 `jbshield.alert.seen`「安全提示 / 您的设备环境存在隐私信息泄露和非法信息攻击等风险，为了保护您的账户及资金安全，请您在其他安全设备上使用。」——该文案不含任何既有弹窗关键词，因此未被吞掉并继续触发主动退出。关键词表补入 `设备环境存在` / `隐私信息泄露` / `非法信息攻击` / `其他安全设备上使用` 四个特征短语，不加 `安全提示` / `账户及资金安全` 等银行日常也会用的宽泛词以免误吞正常弹窗；纯数据表改动，不新增钩子、不写进程内存。途虎本轮无诊断 / 日志属启动 trace 全局单文件的 400 行 / 256KB 裁剪与「无崩溃即无 crash.* 行」所致。详见 `Docs/JAILBREAK_SHIELD.md` §4.8。
- **3.10.62 工行残余弹窗取证**：3.10.61 真机中工行已 `jbshield.alert.swallowed`（关键词生效）、首次写出 `jbshield.hits (4s)` 并存活到 +9.248s 之后，但屏幕上仍出现提示且本轮无新的 `alert.seen` —— 说明提示不走 `UIAlertController` present。本版只加取证、不改屏蔽行为：① 未吞的非 `UIAlertController` presented 控制器写 `jbshield.present.seen`（类名，上限 8 条）；② `jbShield` 开启的 App 在 `-[UIWindow setHidden:]` 中记录 level>=2000 的非 FLEX 窗口 `window.level.probe`（去重、最多 20 种）；③ `jbshield.hits` detail 末尾附 `procargs2Scrub=N`（libc 三处 `kern.procargs2` 清洗计数，C 钩子内仅原子加），用于判定 jbroot 哈希是否经 libc `sysctl` 泄漏。详见 `Docs/JAILBREAK_SHIELD.md` §4.9。
- **通用化（3.10.53）**：检测面不再写死在屏蔽模块里，而是集中到声明式探针目录 `Shared/FLEXingJailbreakProbes.{h,m}`（`FLEXingJBProbePresetPaths` / `PresetSchemes` / `PresetImageTokens` / `PresetAlertKeywords` / `EnvPrefixes` / `EnvNames`），ObjC 钩子与 C 钩子共用；新增目录枚举条目过滤（`readdir` / `readdir_r` 与 `NSFileManager` 枚举数组，跳过 `cydia` / `sileo` / `dpkg` / `apt` 等越狱条目）、`system` / `popen` / `chdir`、`NSFileManager -attributesOfFileSystemForPath:error:`、`NSURL -resourceValuesForKeys:error:`、`enumeratorAtURL:...`；单 App 设置页新增「自定义隐藏路径…」（共享键 `JailbreakShieldExtraPaths`，规范化后 4–160 字符、上限 100 条）；命中通过纯 C 原子计数遥测汇总为启动 trace `jbshield.hits`（`total=… path=31(/var/jb) env=4(…) …`），注入诊断页显示「越狱屏蔽命中」。详见 `Docs/JAILBREAK_SHIELD.md`。
- **镜像封面表、environ 原地覆写、退出取证与启动面板抑制（3.10.59）**：3.10.58 三份 trace 结论：① 农行（`autoShow=NO`、存活）正常；② 工行 `autoShow=YES`，`flex.window.shown`（level=1999）在 1.49s 弹出，7.5s 宿主抢回 key、7.9s 退后台、8.4s 后无任何 `crash.signal`/`crash.exception` 静默消失，属 App 风控检测到注入窗口后的主动退出；③ 途虎仍 SIGBUS 跳 `0xfa`，`crash.probe` 仍含 `.jbroot-<hash>` 精确哈希与 `.thebootstrapped`。3.10.59 改动：① 镜像伪装改为「封面表」——启动时从真实系统库（`/usr/lib`、`/System/Library` 下非隐藏）挑最多 16 个互不相同的封面，隐藏镜像按 index 取模取用，`_dyld_get_image_name` / `_dyld_get_image_header` / `_dyld_get_image_vmaddr_slide` 成对返回同一真实镜像的 name/header/slide（`imageCovers=` 写入 trace）；② 环境脱敏在 `unsetenv` 前把 environ 命中条目整条原地 `memset` 为 `'x'`，抹掉内核 `kern.procargs2` 仍可读到的原始栈字符串，并在 `jbshield.audit` 自检输出 `procargsLeak=<原始 sysctl 读到的探针环境项数> imageCovers=<封面数>`；③ `FLEXingResolveSymbol` 的共享缓存库列表补 `/usr/lib/system/libdyld.dylib`（`dl_iterate_phdr` / `_dyld_get_all_image_infos` 真实安装名）；④ 新增 `exit`/`_exit`/`abort`/`kill`/`raise` 退出取证钩子，记 `jbshield.procdeath`（调用方镜像+偏移+backtrace 前 6 帧，最多 12 条，崩溃处理器上下文内跳过以免 `raise` 重发递归）；⑤ 未被吞掉的 `UIAlertController` 记 `jbshield.alert.seen`（presenter 类 + 标题 + 正文，最多 6 条）；⑥ **开启越狱检测屏蔽的 App 启动阶段不再自动弹出 FLEX 面板**（写 `flex.autoshow.skipped`，仍可用状态栏长按 / 手势调出）。**3.10.60 回滚**：其中 ② 的 environ 原地覆写与 ④ 的 5 个退出取证钩子因农行新闪退已移除，仅保留 ①③⑤⑥ 与 `procargsLeak` 观测自检。
- **`$INODE64` 目录枚举补洞与 `kern.procargs2` 分支修正（3.10.58）**：3.10.57 的途虎 / 农行 / 工行 trace 里 `jbshield.c-hooks` 仍有 `missing=_dyld_get_all_image_infos,dl_iterate_phdr`（两者在 iOS 上确实未导出，属正常），但途虎 `crash.probe` 仍出现精确的 `.jbroot-<hash>/usr/lib/TweakInject/*.plist` 探测与 `runtime:sysctl:kern.proc`、`crash.signal.ctx` 全为 `0xfa`。定位到两处漏点：① `sysctl` / `syscall(SYS_sysctl)` 钩子按 `name[1] == KERN_PROC` 先判，而 `KERN_PROCARGS2` 是 `KERN_PROC` 的子选择器（`{CTL_KERN, KERN_PROC, KERN_PROCARGS2, pid}`），永远进不了 `FLEXingJBSScrubProcArgs` 分支，`unsetenv` 改不了内核保存的原始栈上环境块，App 仍能从 `kern.procargs2` 读到 `JBROOT` / `DYLD_INSERT_LIBRARIES` 中的精确 jbroot 哈希，还会被误当 `kinfo_proc` 数组清位破坏字符串；② 现代 SDK 编译的 App 调用带 `$INODE64` 后缀的 `readdir$INODE64` / `readdir_r$INODE64` / `scandir$INODE64` 或 libc 私有入口 `__getdirentries64`，只 hook 裸 `readdir` 拦不到，`/var/containers/Bundle/Application/.jbroot-*` 目录项直接漏出；另外 `NSFileManager -enumeratorAtPath:` / `-enumeratorAtURL:` 只检查了根路径、未过滤逐项枚举结果。3.10.58 改动：`sysctl` / `syscall` 钩子先判断 `name[2] == KERN_PROCARGS2` 再走 `kern.proc`；新增 `readdir$INODE64` / `readdir_r$INODE64` / `scandir$INODE64` / `__getdirentries64` 钩子（`__getdirentries64` 在返回缓冲区内就地压缩移除隐藏条目，符号解析失败时记入 `missing=`，同一地址别名不重复安装）；`NSFileManager` 两个 enumerator 方法返回值包一层 `FLEXingJBSFilteredEnumerator` 代理（`nextObject` 跳过越狱条目并 `skipDescendents`，其余目录枚举方法转发）；`crash.signal.ctx` 追加 `code=`（`si_code`）便于区分坏地址跳转与对齐/对象错误。
- **共享缓存符号兜底与坏 PC 崩溃现场（3.10.57）**：3.10.56 的途虎 trace 显示 `jbshield.c-hooks installed=24 missing=dl_iterate_phdr` —— `dl_iterate_phdr` 导出在 `libdyld.dylib`，3.10.54 的符号解析只查 `dlsym(RTLD_DEFAULT)`、进程内非共享缓存镜像符号表与 `libSystem` 句柄，加固进程里全局 `dlsym` 不可用、`libSystem` 也不导出它，所以 `dl_iterate_phdr` 过滤从 3.10.55 起就**一直没装上**；App 直调它能拿到原始 `.jbroot-<hash>` 镜像路径并据此探测 `.jbroot-…/TweakInject/*.plist`、`.thebootstrapped`（与 `crash.probe` 完全吻合）。3.10.57 改动：① `FLEXingResolveSymbol` 对共享缓存库逐个 `dlopen` 句柄兜底（`libSystem.B` / `libdyld` / `libobjc.A` / `libsystem_c` / `libsystem_kernel` / `libsystem_platform`），`dl_iterate_phdr` 正常解析安装；② 崩溃处理器改用 `siginfo` + `ucontext`：先写 `crash.signal.ctx`（`pc=… lr=… fp=… sp=… fault=…`，lr 就是「谁跳到坏地址」），`backtrace()` 返回不足 2 帧时（途虎 SIGBUS 跳 `0xeee1`，libunwind 找不到展开信息直接 0 帧）用帧指针链朴素回溯写 `crash.walk.frame`；③ `FLEXingJBSCallerIsAppCode` 加重入保护；④ `syscall` 钩子新增 `SYS_sysctl` 处理（直调 `syscall(SYS_sysctl, …)` 同样清 `P_TRACED` / `kern.procargs2`）；⑤ 新增 `_dyld_get_all_image_infos` 探针钩子（命中记 `image:dyld_all_image_infos`，暂只观测不伪造）。
- **JBROOT 物理脱敏与崩溃栈恢复（3.10.56）**：3.10.55 的途虎 `crash.probe` 显示，App 依次枚举 dyld 镜像（8 个隐藏镜像已被替换为占位名）、查 `DYLD_IMAGE_SUFFIX` / `DYLD_INSERT_LIBRARIES`、然后直接去探 `.jbroot-<hash>/usr/lib/TweakInject/OSAnalytics.plist` 等 4 个 plist 与 `.thebootstrapped`、再查 `sysctl kern.proc`，随后 `SIGBUS`；但 `crash.signal` 后又没有栈帧。结论：App 拿到了精确的 jbroot 哈希，只可能来自物理环境里残留的 `JBROOT`（直接读 `environ` 符号 / `kern.procargs2` 绕过 `_NSGetEnviron` 与 `getenv` 钩子）；且 3.10.55 全局替换 `_dyld_get_image_header` 让 `backtrace()` 用「Foundation header + FLEXing slide」校验 FDE 失败，崩溃栈退回 0 帧。3.10.56 改动：① 环境脱敏连 `JBROOT` 一起物理 `unsetenv`（`getenv` 钩子本就对 `JBROOT` 返回 NULL，`jbroot()` 在 dyld 加载期已缓存根路径）；② `sysctl` / `sysctlbyname` 钩子新增 `KERN_PROCARGS2` 原始环境块清理（把探针环境项整项覆写为无 `=` 填充串）并记 `runtime:sysctl:kern.procargs2` 命中；③ `_dyld_get_image_header` 替换只对 App 自身代码（`/Bundle/Application/`）生效，系统库（libunwind / backtrace / dyld 内部）拿真实 header，并新增成对的 `_dyld_get_image_vmaddr_slide` 钩子（隐藏镜像返回无害镜像自己的 slide，避免「Foundation header + jbroot slide」算出越界地址）；④ `jbshield.c-hooks` 追加 `missing=…` 列出解析失败的符号名（3.10.55 途虎 `installed=23/24` 但无法定位缺的是哪个补洞钩子）。
- **加固 App 启动闪退现场取证（3.10.55）**：途虎 7.85 在 3.10.54 下 C 钩子已全部装上（`jbshield.c-hooks MSHookFunction resolved; installed=20`、`cPathFilter=YES`），仍在启动约 0.5s 崩在奇数地址 `0xeee1`（ARM64 PC 对齐异常 → SIGBUS），且崩溃 trace 只剩一行空 backtrace。3.10.55 改动：① 崩溃处理器新增 `crash.probe` 系列行，把最近 48 条越狱屏蔽命中（**含 C 钩子的 stat/open/getenv/镜像枚举命中**）按顺序直接 `write()` 落到 trace——加固 App 0.5s 就崩、4s 命中快照写不出来时，靠它看清「崩溃前它到底查了什么」；② 镜像枚举补洞：新增 `_dyld_get_image_header` 钩子（隐藏镜像替换为 Foundation / libobjc 等无害镜像头，防解析 `LC_ID_DYLIB` 绕过名字伪装）、`dl_iterate_phdr` 钩子（回调里跳过隐藏镜像）；③ 环境直读补洞：武装时直接遍历 `environ` 物理抹掉全部探针环境变量（`DYLD_*` / `JB_*` / `SHELL` / `ROOTHIDE` 等，保留 `JBROOT` 给 roothide 运行时），新增 `_NSGetEnviron` 钩子返回过滤快照（连 `JBROOT` 也不暴露）；④ 目录枚举补 `scandir` 结果过滤（libc 内部枚举可能绕过 `readdir` 钩子）；⑤ 修复 3.10.54 环境脱敏用 `getenv` 判断被自家 `getenv` 钩子返回 NULL 导致 `unsetenv` 从未执行的 bug；⑥ `dladdr` 钩子只对 App 自身代码（`/Bundle/Application/`）隐藏，系统库内部调用（`libsystem_c` 的 `backtrace` 逐帧 `dladdr`）放行——3.10.54 里 FLEXing 帧被隐藏后 `backtrace()` 直接返回 0 帧，崩溃栈变空。
- **加固 App 适配（3.10.54）**：途虎 7.85 在 3.10.53 下仍于 `%ctor` 后约 0.2–0.7s 崩在非法地址 `0xeee1`（`Tuhu+0x8d4c80` 自带崩溃处理器链到 FLEXing），而 trace 显示 `jbshield.c-hooks MSHookFunction unavailable; ObjC hooks only` —— 加固进程里 `dlsym(RTLD_DEFAULT, "MSHookFunction")` 取不到注入库，`stat`/`access`/`open`/`getenv`/`_dyld_get_image_name` 等 C 层路径与镜像隐藏整体失效。3.10.54 新增：`FLEXingResolveMSHookFunction` / `FLEXingResolveSymbol`（`dlsym` → 扫描已加载非共享缓存 Mach-O 的 `nlist_64` 符号表 → 从 jbroot / rootless 路径 `dlopen` libsubstrate / libsubstitute / libellekit / libhooker），`MSHookFunction` 取不到时不再永久放弃、后续重载会重试；C 钩子补上 `dladdr`（`dladdr(IMP)` 命中隐藏镜像词返回 0，避免反篡改看出 IMP 落在 FLEXing）；目录项过滤补 `.jbroot-*`（roothide 会把 `.jbroot-<hash>` 暴露在 `/var/containers/Bundle/Application` 下）与 dopamine / serotonin / unc0ver / checkra1n / palera1n / taurine / odyssey；武装时把 `DYLD_INSERT_LIBRARIES` / `DYLD_PRINT_LIBRARIES` 从 environ 抹掉（C `getenv` 钩子不可用时的兜底）；ObjC 钩子命中立刻同步写 `jbshield.hit`（去重、最多 24 条），加固 App 启动即崩也能在诊断页看到崩溃前最后被隐藏的探针。
- **启动期类枚举安全门（3.10.52 / 3.10.53）**：信息流数据过滤、信息流兜底隐藏、启动流程跳过、开屏终结器在 `%ctor`/dyld 初始化器阶段不再直接 `objc_getClassList`/`objc_copyClassList`；统一经 `FLEXingRunWhenRuntimeReady` 推迟执行。3.10.53 起不再固定「runloop 启动 + 0.35s」：改为等 `UIApplicationDidFinishLaunchingNotification` 或 `UIApplicationDidBecomeActiveNotification` 之后再静默 1.5s（非 UIKit / 通知错过时 runloop 启动 4.0s 兜底），放行时写 `runtime.ready` trace。同时**全量类枚举一律回到主线程同步执行**：数据过滤的扫描（不再投 `gDFQueue`）与信息流兜底隐藏的类名收集（不再投 `gFeedAdScanQueue`）都改在主队列，避免与主线程 Swift 类元数据实例化并发。原因：3.10.52 推后到 0.35s 但仍在后台队列扫，途虎 7.85 的 `.ips` 主线程仍在 `swift_getObjCClassMetadata / swift_conformsToProtocol`，农行 `MbapMPaaS` 的进程内崩溃栈为「dispatch 队列 → `FLEXingDFScanAllClasses` → `libobjc` → `SIGSEGV` / 跳到 `0xeee1`」，两个 App 都是被后台 `objc_getClassList` 带崩（农行表现为弹窗已被屏蔽后又闪退，看起来像「屏蔽失效且没有日志」）。
- **稳定性（3.10.51 重点收敛）**：不再 hook `objc_getClass` / `objc_lookUpClass` / `objc_getClassList` / `objc_copyClassList` / `NSClassFromString` / `class_getImageName` / `dlsym` / `dladdr` / `dlopen` / `posix_spawn` / `getifaddrs` / `UIApplicationMain` 等运行时自举热路径，也不在启动期扫描全量类、不按方法名自动替换 App 检测方法。原因：类枚举会迫使 Swift 类元数据在 dyld 初始化器 / 早期并发阶段实例化导致 SIGSEGV（途虎 7.85）；在类查找钩子里调用 ObjC / `dispatch_once` 会在 `+[NSCalendar initialize]` 期间造成递归 `dispatch_once` 崩溃（农行 11.3）。C 层路径过滤的调用方豁免改为启动时一次性预计算「镜像地址区间表」（纯 C 指针比较，无 `dladdr`、无锁），豁免 FLEXing / libreothide / ellekit / systemhook / dyld / libsystem 等，避免 rootless 下隐藏 `/var/jb` 让 `jbroot()` 断言 abort，宿主 App 自身调用照常隐藏。被去掉的「App 自身越狱命名方法 / 类名检测器 / 代理检测方法」覆盖请用规则补充。

---

## 网页广告与外部情报库

### 网页广告

- 在 FLEX 里选中元素 → 动作菜单「探测网页广告 → 存为规则」→ `probeAdAtScreenPoint:` 只读 DOM 命中探测（返回 CSS 选择器、rect、outerHTML 片段，最长 3 秒兜底）→ 生成 `HideWebAd` 规则 → WKWebView CSS 注入隐藏；新 WebView 另挂 document-start UserScript。
- **进程启动 3 秒内绝不调用 `evaluateJavaScript:`**（已验证的崩溃防护），窗口内只登记延迟任务；绝不全局 swizzle WKWebView 的 `initWithFrame:configuration:` / `loadRequest:` 等。
- 域名拦截动作与自定义域名入口已下线，installer 恒传 NO / 空名单，仅保留枚举与 API 兼容旧规则。

### 外部情报库

- **默认空库**：源码不编译任何第三方 App 专属广告类、selector、开屏规则或数据层过滤规则（`Shared/FLEXingExternalAdLexicon.inc` 为空表）。
- 在目标 App 的 ADS 页点顶部外部情报提示，从文件导入 JSON / plist；导入文件复制到该 App 自己的 `Library/Preferences/flexing.externalrules.plist`，不自动作用于其它 App。
- 支持 `FLEXing.ExternalAdRules/v2`（只提取通用 SDK 类名、带广告标签且绑定 bundle 的类名、数据层过滤模板与广告配置键，不导入破解 / 会员 / 越狱检测 / 插件开关）与归一化 `FLEXing.ExternalAdLexicon/v1`（字段 `version`、`sdkClasses`、`apps`、`splash`、`strong`、`filters`、`adConfigKeys`、`gates`）。
- 外部情报只用于候选发现与草稿生成；由情报生成的规则始终以**停用状态**保存，需逐条人工核对。容器热更新要求 `version` 高于内嵌表且 `sdkClasses` 为非空数组。

---

## 网络规则与订阅

网络规则与方法 Hook 规则完全分离：独立模型 `Shared/FLEXingNetworkRuleModel`、独立存储 `com.roothide.flexpatch.networkrules.json`、独立执行引擎 `Patches/FLEXingNetworkFilterRuntime`。

- **类型与动作**：域名、域名后缀、关键词、IP/CIDR、URL 正则、Hosts；动作拦截 / 允许；支持优先级（数值越大越优先，默认 100）、去重键与 App 作用域（留空或 `*` = 全部 App）。匹配优先级：优先级高者优先 → 同优先级允许先于拦截 → 类型精确度（域名 > Hosts > URL 正则 > 后缀 > 关键词 > IP/CIDR）。
- **域名后缀**：`example.com` 同时匹配自身与全部子域名；一键「拦截此域名后缀」按基域名（eTLD+1）生成，支持 `com.cn` / `co.uk` / `com.hk` 等二级公共后缀。
- **三层执行**：DNS 层（`getaddrinfo` / `gethostbyname`，命中返回 `EAI_NONAME`）、URL Loading 层（`NSURLProtocol` + `NSURLSessionConfiguration protocolClasses` 钩子，命中返回合成 204）、WebView 层（`WKContentRuleList` 子资源拦截，主框架导航命中直接取消；`url-filter` 按 WebKit 语法校验，不支持的 URL 正则只跳过 WebView 层，仍由前两层生效）。
- **多格式解析**（`FLEXingNetworkRulesFromText`）：

  | 格式 | 映射 |
  | --- | --- |
  | Loon `.module` / Surge `.sgmodule` / Shadowrocket `.module` | 只解析 `[Rule]` 段，`REJECT*` / `BLOCK*` 拦截，`DIRECT` / `PROXY` / `ALLOW` 允许，无策略默认拦截 |
  | Surge DOMAIN-SET `.list`、RULE-SET / Quantumult X `.list` | 域名后缀 / 同类型规则，默认拦截 |
  | Clash / Mihomo YAML | `domain` 精确、`+.domain` 后缀、Classical 行，默认拦截 |
  | AdGuard / AdGuard Home `.txt` | `||domain^` 后缀、`@@||domain^` 白名单、`*keyword*` |
  | hosts（含 RouterOS AdList） | 空路由 IP 拦截，其它 IP 为 Hosts 允许 |
  | Dnsmasq / SmartDNS `.conf` | 域名后缀拦截；具体 IP 生成 Hosts 规则 |
  | mosDNS / geosite `.txt` | `full:` / `domain:` / `keyword:` 与裸域名 |
  | sing-box `.json` | `domain` / `domain_suffix` / `domain_keyword` / `domain_regex` / `ip_cidr`，支持 logical 嵌套 |

- `.mrs` 二进制规则集暂不能解压，导入时会提示改用 YAML / Classical 文本或远程 URL 订阅；订阅下载支持 gzip 自动解压。
- **订阅**：自动区分网络规则与方法规则（FLEXing 规则 JSON / Flex3 patches.plist），同一订阅可同时导入两者；支持到期自动刷新（启动 / 回前台 / 每分钟检查），失败保留旧规则并 15 分钟后重试；删除记录记入订阅，后续更新不恢复，可在详情里「清除已删除记录」。
- **规则源参考**：网络规则 / 订阅格式兼容常见开源去广告规则集，可直接把其订阅链接添加到「订阅管理」：[TG-Twilight/AWAvenue-Ads-Rule](https://github.com/TG-Twilight/AWAvenue-Ads-Rule)（AdGuard / Loon 等格式的秋风广告规则）、[217heidai/adblockfilters](https://github.com/217heidai/adblockfilters)（AdGuard / Clash / Surge / hosts 等多格式去广告规则）。方法规则示例见 [`Docs/FLEXingRules-8个应用-示例.json`](Docs/FLEXingRules-8个应用-示例.json)（8 个 App 的 FLEXing 规则 JSON，顶层数组、`schemaVersion = 1`，可通过「导入导出 → 方法规则 → 文件导入」或直接用 FLEXing 打开导入）。
- **联网权限**：`FLEXingManager.entitlements` 含 `network.client` / `network.server` / `CommCenter.fine-grained`（`spi / cellular-plan / data-usage / data-allowed-write / preferences-write`）；`FLEXingNetworkPermission` 负责蜂窝权限状态、触发授权询问与登记 CommCenter 策略，设置页「网络权限」提供状态与「刷新网络权限」。

---

## 智能扩展包（.fxpack）

「智能扩展包」是 ADS 全局广告探索与智能识别中心的**识别与推理情报包**：离线提炼 selector 先验、方法模式与类画像，运行时多证据推理；不是几千条预置 Hook 规则。最终落盘的规则都是标准 L1/L2 规则（`schemaVersion = 1`），由用户在 ADS 勾选确认或智能识别中心采纳后才写入。

- **入口**：管理 App「导入导出」顶部「智能扩展包」（与订阅管理并列），支持路由 `flexing://packs`；普通规则导入里误选 `.fxpack` 或 `FLEXing.Pack/v1` JSON 会自动转入扩展包安装预览。
- **内置整合包 `flexing-smart-pack-cn.fxpack`**：同时放在 `Packs/` 与 `FLEXingManager/Resources/SmartPacks/`，随 deb 安装到 `FLEXingManager.app/SmartPacks/`。`intelligence` + `knowledge` 由 `tools/build_smartpacks.py` 同步生成 `Shared/FLEXingBuiltInPackData.h` 编译进二进制，作为 ADS / 智能识别中心的常驻基线，**不依赖管理端安装或开关**；包内规则落盘与 C 层路径隐藏仍只由已安装且总开关开启的包驱动。`postinst` 预写共享目录与初始索引，管理 App 启动时后台对齐版本并默认开启（保留用户手动关闭状态）。
- **内容（包版本 2.5.1，知识化）**：580 个 selector 先验、27 个方法模式（其中 **8 条 `xapp-*` 跨 App 通用知识**：5 条农行越狱检测形态抽象 + 3 条 226 个 App 逆向语料提炼的广告控制点模式，全部 `tokensAll`/子串整词匹配、与策展模式去重）、1,483 条线索（90 个 bundle / 553 个类类型，含新逆向精确 hookPairs 线索）、727 个广告类 / 372 个开屏类画像、9 条 `launchFlow` 通用模式（`bundleProfiles` 为空）、2 条通用越狱模板定义、21 条通用 C 路径；**0 条方法规则、0 条网络规则、0 个按 App 专属 `jailbreak.profiles`、0 按 App 约束**。gzip 约 40KB。知识按「同类事件特征形态 → 通用解法」表达，任意 App 出现同类真实类/方法签名即复用或关联发散，不按 bundleId 锁死。新增情报来自 `Packs/collected_intel.json`（247 个去广告 dylib / 226 个 bundle 的全量逆向，详见 `Docs/COLLECTED_SAMPLES_REPORT.md`）。
- **`launchFlow`（启动流程级跳过）**：`intelligence.launchFlow` 提供 `adGate` / `stageEntry` / `homeTransition` / `completion` 四类定位模式，外部包可用 `bundleProfiles` 给出 App 精确方法地图；由 `FLEXingLaunchFlowSkipper` 消费，只寻找、定位关键方法，不伪造未验证的精确路由。
- **启停与隔离**：带 `intelligence` 的推理包安装即推荐开启，开启只增强推荐、不自动 Hook 任何广告方法；不含推理模型的纯规则包安装后默认关闭。「智能扩展包」页已安装列表**只保留包总开关**，不再进入详情子页、不设按 App 生效开关；知识对所有已授权注入的 App 通用，按真实类/方法签名命中复用。对某 App 生效还需该 App 已授权注入。外部包内预置规则归属 `subscriptionID = pack:<id>`，手动删过的规则升级不复活，卸载只删本包归属规则。
- **安全边界**：不包含 VIP / 会员 / 付费破解，不内嵌 dylib，不执行脚本；推理硬黑名单拦截生命周期、布局 / 约束、VIP / 支付、静音与直接关闭广告类 selector；**关闭/退出类动作**（`adClose` / `closeAd` / `dismissAd` / `splashAdClosed:` / `handleSkipVideo` / `removeAdView` 等）在推理引擎、ADS 建议、方法候选、外部情报草稿与扩展包构建全链路硬拦截，绝不生成 Skip 或改写规则（跳过它们会让广告关不掉、一直留在屏幕上）；参数与返回类型经完整 typeEncoding 解析与签名预检，泛化推理不对 `tick/countdown` void 方法做 Skip。
- **离线量化验证**：留一 App 交叉验证泛化 clean GT 方法召回 84.9%（45/53）、关键类覆盖 90.6%（29/32），开启本 App 线索后召回 100%（84/84），负样本 0 误报。
- 格式规范、存储隔离、运行原理与离线构建命令见 [`Docs/SMART_PACKS.md`](Docs/SMART_PACKS.md)；重建与测试脚本为 `tools/build_smartpacks.py` 和 `tools/test_smartpacks.py`。改内置包后必须重跑 `build_smartpacks.py` 重新生成 `FLEXingBuiltInPackData.h`。

---

## AI 分析包与规则回导

- 入口：FLEX → Globals →「FlexPatch — 导出AI分析包」。采集页字段固定为：关注目标（当前页面 UI 或搜索添加类）、一句话描述、截图开关、文本脱敏开关、类引用开关；「记录生命周期基线」「列表运行时观察 30 秒」是独立动作按钮，不写入 intent。
- 输出为单个树形 JSON（`FlexPatchAIAnalysisTree`，schemaVersion 3，兼容 2），不是 ZIP；分阶段采集、带进度 / 耗时 / 取消 / 超时，不联网不上传；视图树分批让出主线程，绝不 `object_getIvar` 解引用任意 ivar（唯一例外是 Cell 类链上 strong / copy 属性的后备 ivar）。
- **schemaVersion 3 关系证据**：`evidenceSummary` / `evidenceFusion`、`listStructures`、`dataFlow`、`lifecycle`、`controlChains`、`ruleEffects`、`fullPageAdSlots`、`motionAd`；广告链路类自动补全（整个广告类族与所在广告模块全部类，类索引标 `inAdChain`）；详细类按分类别配额收录（focus → 列表数据层 → 视图引用 → 广告链路 → 外部情报 → 其余）。
- `fullPageAdSlots` 标出「广告独占翻页器一页」的结构并注明 `f6Applicable:false`：页槽位由 `pageDataSource` 决定，隐藏 / 归零 / F6 都收不掉；插件不提供通用整页跳过能力，也不自动停用或改写旧规则。
- 规则回导在采集页右上「导入规则」，必须基于本页刚导出的分析树；`FLEXingAIRuleValidator` 运行时重校验类 / 方法 / typeEncoding / 视图树节点 / 规则字段；输出须与 `FLEXingRules-*.json` 同构（顶层数组、数值枚举、schema=1）；AI 规则一律默认禁用，高风险动作逐条二次确认，真机验证后手动启用。

---

## 分享与导出

管理 App 所有「分享」统一走 `Shared/FLEXingShareCenter`，先出自绘不透明菜单，三条通道：

| 通道 | 实现 | 适用 |
| --- | --- | --- |
| 系统分享面板 | `UIActivityViewController` | 微信 / QQ / AirDrop / 拷贝 |
| 存储到「文件」App | `UIDocumentPickerViewController`（ExportToService） | 分析包、规则 JSON 落盘到本机或网盘 |
| 拷贝到剪贴板 | `UIPasteboard` | 规则 JSON、路径报告、使用说明等文本 |

- 菜单窗口完全收起后才弹系统面板，避免两层窗口同时转场；面板弹不出来时用 `FLEXingShowNotice` 给出替代通道。
- **「用 FLEXing 打开」直接导入规则**：管理 App 注册 `CFBundleDocumentTypes`、`.fxpack` 自定义 UTI、`UIFileSharingEnabled` 与 `LSSupportsOpeningDocumentsInPlace`，并处理冷启动 `launchOptions` 与 `openURL` 的文件 URL 及 `flexing://import` 路由（支持 `src=clipboard` / `inbox` / `path` / `url`、`token`、`auto=0`）。文件先同步复制进 `<jbroot>/var/mobile/Library/Preferences/FLEXingImportInbox`（目录即持久化队列），再由 `FLEXingImportCoordinator` 在首帧后交给 `FLEXingImportPresenter` 按内容自动判定并**直接弹出导入预览 / 确认页**：方法规则进入可逐条勾选的导入预览页（**默认不自动落盘**）、网络规则 / 订阅弹确认框、智能扩展包走三选一安装预览、无法识别时提供「按方法规则 / 按网络规则」强制导入兜底。设置页「默认规则 → 用 FLEXing 打开自动落盘」默认关闭，打开后才自动合并（新方法规则默认停用）；手动「从文件导入」始终走预览。投递 / 去重 / 消费全链路写 `manager.import.probe.*` 与 `manager.import.*` trace。设计详见 `Docs/OPEN_WITH_FLEXING.md`。
- 「文件」App 的「On My iPhone → FLEXing → Import」也是独立入口：把规则文件存进去后打开 FLEXing 会自动导入，不依赖系统「打开方式」列表。若真机原地打开读取异常，把 `Info.plist` 的 `LSSupportsOpeningDocumentsInPlace` 改为 `NO` 可退回系统复制到 `Documents/Inbox` 的模式，代码无需改动。
- `flexing://` 路由（`packs` / `network` / `subscriptions` / `test` / `import`）保留，供注入侧面板直达管理端。
- 注入侧 `%ctor` 在准入判定之前先跳过分享进程（`.appex` / `/PlugIns/` / `.xpc` / `com.apple.share*` / `com.apple.ShareSheet*` / `com.apple.UIKit.activityviewservice` / `com.apple.FileProvider*` 等），分享进程里一个钩子都不装。
- 管理 App 启动即装 `NSSetUncaughtExceptionHandler`，异常名 / reason / 前 12 帧调用栈写进启动 trace（`crash.exception`）；无 GPU 进程里由 `FLEXingCIContextGuard` 接管图标合成器并强制软件渲染。
- 安装包带 `postinst`：优先 `uicache -p` 精确注册（失败回退 `-a`），再以 SIGTERM 重启 `lsd` / `SpringBoard`，并预置内置智能扩展包。

---

## 独立管理 App「FLEXing」

固定四页：**首页 / 测试台 / 导入导出 / 设置**。

- **首页**：状态卡显示已授权 App、已启用方法规则、已启用网络规则（含订阅导入的方法规则与启用订阅里启用的网络规则）与订阅数量；列表展示「有规则 ∪ 应用加载勾选」的 App，保留未启用项；长按拖动排序，顺序持久化、纯排序不触发热重载；图标由 `FLEXingAppIconLoader` 异步预热并持久缓存，不阻塞 `cellForRow`。
- **应用设置**：四区 1 + 5 + 规则 + 1 行 —— 基本控制 / Hook 与加载（含「启动广告处理」「列表占位自愈」「摇一摇 / 传感器跳转屏蔽」）/ 规则 / 备注；右上角「+」启动目标 App 并切到「自动打开」。
- **测试台**：App 图标滚轮只列有规则的 App，正中为选中项，首尾循环 / 少时居中平铺；点已选中图标直接启动；规则内容指纹变化自动切到对应 App；搜索常驻且只在当前 App 内检索，0 命中但其它 App 有命中时列出其它 App 可直接切过去并保留关键词；分组头「…」菜单六项（倒序、启用 / 关闭全部非置顶规则、半自动定位、导出该应用规则、删除该应用未置顶规则）+ 条件项「停用无效规则（N）」；左滑删除 / 置顶、长按创建副本 / 复制 JSON / 快速修改元素、拖动排序、原生多选。
- **半自动定位**：对当前 App 至少 2 条非置顶规则二分定位，置顶规则保持原状；每轮等落盘成功再进入下一轮，可转手动测试或取消并恢复；批量启停视为结束定位并清除进度记录。
- **导入导出**：顶部订阅管理与智能扩展包；方法规则 / 网络规则分页；导入预览逐条勾选、按同 UUID 或同目标合并去重并保留本地启停与置顶；导出紧凑 JSON，可选 gzip 压缩（`.json.gz`，导入按文件头自动解压）。
- **设置**：五个分区（默认规则 / 应用列表 / 网络权限 / 数据与诊断 / 关于）；规则检查支持跨 App 视图与自动清理；注入诊断汇总每次冷启动结果（`launch.result` 优先，旧 `launch.summary` 回退解析）。

---

## 环境要求

**设备**

- 已越狱的 iOS 15.0 及以上设备。
- 支持 **roothide**（`iphoneos-arm64e`）、rootless（`iphoneos-arm64`）与 rootful 三种包格式；三种包各装各的设备，本地 `make` 不带参数只出 rootless 包。
- 依赖 ellekit 提供的 Substrate 兼容层。

**构建**

- [Theos](https://github.com/theos/theos)（roothide 用户建议使用 [roothide/theos](https://github.com/roothide/theos)）。
- macOS + Xcode clang：roothide 包需要 versioned ptrauth arm64e ABI（CI 默认 `macos-15`，Ubuntu 的 clang 11 会产出旧 ABI 并失败）。
- Python 3（构建期运行 `tools/flex4-autoflex-option-a.py` 生成 `FLEXing.plist`；重建扩展包运行 `tools/build_smartpacks.py`）。
- Git 子模块：[FLEX](https://github.com/FLEXTool/FLEX)、[Reflex](https://github.com/FLEXTool/Reflex)。

---

## 安装

### 越狱源（推荐，Sileo / Zebra 直接更新）

在 Sileo / Zebra 添加源地址：

```text
https://small-white-rabbit.github.io/FLEX_FSI/
```

也可以直接打开入口页 <https://small-white-rabbit.github.io/FLEX_FSI/>，点「在 Sileo 中添加 / 在 Zebra 中添加」或复制源地址。

- 每次 `main` 分支构建成功（以及手动触发三合一 / 单独发布 rootless、rootful 包）后，CI 自动把 `.deb` 推送到 `gh-pages` 分支并重建 `Packages` / `Release` 索引；在源里刷新后点「更新 / 升级」即可，无需再下载 deb。
- 三种越狱环境共用同一个源，按设备架构自动匹配：`iphoneos-arm64e`（roothide）、`iphoneos-arm64`（rootless）、`iphoneos-arm`（rootful）；每个包（按包名 + 架构）只保留最新 2 个版本，旧 deb 自动清理。
- 首次安装完成后 respring，然后打开桌面上的 **FLEXing** App。

### 手动安装（Releases / Filza）

从 [Releases](https://github.com/small-white-rabbit/FLEX_FSI/releases) 下载 `.deb`：

1. 使用 Sileo / Zebra / Filza 安装，或执行：

   ```bash
   apt install ./com.roothide.flexpatch_<version>_iphoneos-arm64e.deb
   ```

2. 安装完成后 respring。
3. 打开桌面上的 **FLEXing** App，在首页右上角「+」添加需要加载 FLEX 的应用。
4. **从后台彻底退出目标 App** 再重新打开（仅切后台不会重新加载插件）。
5. 可选：在单 App 设置打开「启动广告处理」/「列表占位自愈」/「摇一摇 / 传感器跳转屏蔽」；前两者只有单 App 开关，关闭即清除已学内容。

> 安装前建议使用 Release 中的 `SHA256SUMS` 校验文件。

### 往源里加自己搜集的插件（extras 子源）

想把自己搜集的第三方 `.deb` 也放进同一个 Pages 站点，用独立的 `extras` 子源（不影响 FlexPatch 主源和 CI 自动发布）：

1. 把 `.deb` 放进仓库根目录的 `extras/` 文件夹（可建子目录分类；该目录已 `.gitignore`，不会进 `main` 分支）。
2. 在本机执行（需要已登录 `gh`，或设置 `REPO_PUSH_TOKEN`）：

   ```bash
   tools/publish_extras.sh
   ```

3. 手机上在 Sileo / Zebra 添加第二个源：`https://small-white-rabbit.github.io/FLEX_FSI/extras/`（入口页 <https://small-white-rabbit.github.io/FLEX_FSI/extras/>）。

- **镜像同步**：`extras/` 里有什么，源里就有什么；删掉某个 `.deb` 再跑一次脚本即从源下架；删空后加 `--allow-empty` 可整体移除 `extras` 子源。
- **全部版本保留**：`publish_extras.sh` 以 `--keep 0` 发布，同一插件的多个版本都保留，方便在 Sileo / Zebra 里降级。
- **按架构匹配**：`Architecture: iphoneos-arm64e` 给 roothide 设备、`iphoneos-arm64` 给 rootless 设备、`iphoneos-arm` 是 rootful 包（rootless / roothide 设备装不了，别混进去）。
- 主源入口页会自动发现 `extras/` 并在「其他源」卡片里给出链接；主源 CI 发布只重建根目录索引，不会动 `extras/`。
- 想把某个 deb 直接混进主源（例如自编译的 FlexPatch 变体）：`REPO_PUSH_TOKEN=$(gh auth token) tools/publish_repo.sh path/to/xxx.deb`，会出现在主源里，受每包保留最新 2 个版本约束。
- 注意：deb 的 `postinst` 以 root 运行，只放你信任来源的包。

---

## 快速上手

1. **添加应用**：首页右上角「+」→ 搜索或点击应用。
2. **启用 FLEX**：进入应用设置，打开「FLEX 状态」；需要进入即弹面板时再选「自动打开」。
3. **呼出面板**：在目标 App 中三指长按约 0.5 秒。
4. **创建规则**：在 FLEX 面板中选取元素，用智能识别中心或快捷添加；也可以从 FLEX Globals 的 `FlexPatch 规则` 进入编辑器。
5. **一键探广告（推荐）**：点 FLEX 底部工具栏 `ads` → 等基础扫描结束 → 需要时开「深度扫描」观察 45 秒 → 核对清单 → 「清扫选中」落盘为持久规则。
6. **启动广告**：单 App 设置打开「启动广告处理」，冷启动自动按流程级跳过 → 结束信号 → 备用点击与位置记忆处理。
7. **验证效果**：彻底退出并重开目标 App；规则列表会显示命中次数与最近命中时间，规则检查页看是否真的有效。

---

## 从源码构建

```bash
# 1. 克隆（包含子模块）
git clone --recursive https://github.com/small-white-rabbit/FLEX_FSI.git
cd FLEX_FSI

# 如果之前没有递归克隆
git submodule update --init --recursive

# 2. 指向你的 Theos
export THEOS=/opt/theos

# 3. 构建 rootless 包（Makefile 默认 scheme，产物 iphoneos-arm64，安装到 /var/jb）
make clean package FINALPACKAGE=1

# 4. 或构建 roothide 包（必须显式传 scheme，产物 iphoneos-arm64e）
make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide ARCHS=arm64

# 5. 或构建 rootful 包（scheme 置空走 Theos 经典布局，产物 iphoneos-arm64）
make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME= ARCHS=arm64

# 6. 模拟器构建（可选）
make clean package SIMULATOR=1
```

产物位于 `packages/`。`control` 里的 `Architecture: iphoneos-arm64` 只是占位符，打包时按 scheme 覆盖，不要手改它来切换包格式。

Makefile 同时构建 tweak 与 `FLEXingManager` 两个目标，并在构建期自动：

- 通过 `tools/apply_flex_patches.sh` 给 FLEX 子模块按序应用 **13 个补丁**（`flex-batch-add`、`flex-snapshot-nil-fix`、`flex-hierarchy-layout`、`flex-snapshot-texture-i18n`、`flex-global-ad-scout`、`flex-network-monitor`、`flex-swipe-back`、`flex-preview-safety`、`flex-class-detail-safety`、`flex-metadata-safety`、`flex-protocol-safety`、`flex-detail-trace`、`flex-carousel-safety`）；脚本用 mkdir 目录锁串行、按每补丁独有标记行判重，失败即中止构建；
- 由 `tools/flex4-autoflex-option-a.py` 覆盖生成 `FLEXing.plist`；
- 把内置 `flexing-smart-pack-cn.fxpack` 装进 `FLEXingManager.app/SmartPacks/`，缺失即报错；
- 把 `control` 的版本号同步写入 `FLEXingManager.app/Info.plist`。

维护约定（改代码前先看）：

- **改 `FLEXing.plist` 必须同步改构建脚本里的 `plist_text`**，否则下次 `make` 会被覆盖回去。
- **改 `libflex/FLEX` 源文件必须同步重生成对应 patch**：CI 拉的是干净子模块，靠补丁复现；新增补丁在 `tools/apply_flex_patches.sh` 末尾加 `apply_one`，并在 `tools/test_smartpacks.py` 的 `expected_order` 登记；`.patch` / `.sh` 保持 LF。
- **新增 `.m` 必须加进 Makefile 对应编译清单**（tweak 用 `$(TWEAK_NAME)_FILES`，管理 App 用 `FLEXingManager_FILES`）并显式 `git add`。
- **版本号只改 `control`**，打包时会同步写入 App 的 `Info.plist`。
- **改内置扩展包后必须重跑 `python3 tools/build_smartpacks.py`** 重新生成 `Shared/FLEXingBuiltInPackData.h` 与两个位置的 `.fxpack`，再跑 `tools/test_smartpacks.py`。
- 所有「启动后 N 秒」判定用 `FLEXingProcessElapsedSinceLaunch()` 或自记武装时刻的差值，绝不用 `NSProcessInfo.systemUptime`。
- ObjC runtime 内存：`class_getImageName` 返回的 C 字符串归运行时所有，绝不 `free`；`method_copyReturnType` / `method_copyArgumentType` 等 `copy` 前缀函数才需要 `free`。

---

## 项目结构

```text
FLEX_FSI/
├── Tweak.xm                     # 注入侧主逻辑（%ctor 门禁、启动链、诊断埋点）
├── SpringBoard.xm               # SpringBoard 相关注入
├── Interfaces.h                 # 私有接口声明
├── FLEXing.plist                # 构建期由 tools/flex4-autoflex-option-a.py 生成
├── control                      # Debian 包信息（版本号单一来源）
├── Makefile                     # tweak + FLEXingManager 双目标构建
├── Patches/                     # 规则引擎、安装器、命中统计、广告探索与推理、AI 采集
│   ├── FLEXingRuleModel.h/.m              # 规则模型、动作枚举与弃用口径
│   ├── FLEXingGlobalAdScoutController.m   # 全局广告探索（扫描 / 清单 / 清扫 / 深度扫描）
│   ├── FLEXingAdEvidenceModel.h/.m        # 14 维组权重评分、观察窗、采纳率历史
│   ├── FLEXingAdIntelligenceEngine.h/.m   # 扩展包推理引擎
│   ├── FLEXingPlaceholderHealer.h/.m      # F6 列表占位自愈
│   ├── FLEXingLaunchFlowSkipper.h/.m      # 启动广告流程级跳过
│   ├── FLEXingLaunchAdTerminator.h/.m     # S0/S1/S2 与规则收尾监视器
│   ├── FLEXingMotionAdShield.h/.m         # 摇一摇 / 传感器跳转屏蔽
│   ├── FLEXingRuleAudit.h/.m              # 规则检查（命中后回看：有效 / 空白 / 无效）
│   ├── FLEXingRuleBridge.m                # FLEX 全局菜单、ads / net 入口与智能识别中心
│   ├── FLEXingAICapture*.m / FLEXingAI*   # AI 分析包采集、上下文、规则规范与校验
│   └── FLEXingNetworkAdBlocker.m          # WKWebView CSS 隐藏 + DOM 只读探测
├── Shared/                      # tweak 与管理 App 共用配置 / 枚举 / 路径搜索 / 分享 / 网络模型
│   ├── FLEXingAppConfig.h/.m              # 按 App 配置、开关、学习坐标与容器读取
│   ├── FLEXingConfig.h/.m                 # 路径、trace 落盘、进程启动单调时钟
│   ├── FLEXingBuiltInPackData.h           # 内置扩展包基线（生成文件）
│   ├── FLEXingNoticePanel.h/.m            # 自绘提示 / 二次确认面板
│   ├── FLEXingShareCenter.h/.m            # 统一分享出口：自绘三通道菜单 + 系统面板 + 文档导出
│   ├── FLEXingPathSearch.h/.m             # 全站空格分层搜索匹配器
│   ├── FLEXingNetworkRuleModel.h/.m       # 网络规则模型与多格式解析
│   └── FLEXingNetworkRuleStore.h/.m       # 网络规则与订阅存储
├── FLEXingManager/              # 独立管理 App（首页 / 测试台 / 导入导出 / 设置）
│   ├── FLEXingUsageViewController.m       # 设置 → 使用说明（App 内文档）
│   ├── FLEXingPatchListViewController.m   # 测试台
│   ├── FLEXingDataViewController.m        # 导入导出
│   ├── FLEXingSettingsViewController.m    # 设置
│   ├── FLEXingInjectionDiagnosticsViewController.m  # 注入诊断
│   └── Resources/SmartPacks/              # 内置扩展包与 Info.plist
├── Packs/                       # 扩展包产物与 build-manifest.json
├── Docs/SMART_PACKS.md          # 智能扩展包格式、运行原理与构建说明
├── Docs/OPEN_WITH_FLEXING.md    # 「用 FLEXing 打开」导入链路设计
├── Docs/FLEXingRules-8个应用-示例.json  # 8 个 App 的 FLEXing 方法规则 JSON 示例
├── tools/                       # FLEX 补丁、补丁应用脚本、plist / 扩展包构建、越狱源发布（build_repo.py / publish_repo.sh / publish_extras.sh）与测试脚本
├── libflex/                     # FLEX 子模块（vendored）与 libFLEX 包装
├── libreflex/                   # Reflex 子模块（vendored）
├── Licenses/                    # 第三方许可证
├── postinst                     # 安装后注册 App、重启 lsd / SpringBoard、预置内置扩展包
├── depiction                    # 包管理器展示页
└── .github/workflows/           # CI：三合一（build-all-debs.yml）+ roothide / rootless / rootful 构建
```

---

## 持续集成

仓库包含五个 GitHub Actions 工作流：

| 工作流 | 触发 | 说明 |
| --- | --- | --- |
| `build-all-debs.yml` | 仅手动触发（三合一） | 并行调用下面三个可复用工作流，校验三包版本一致且三种架构齐全，生成合并 `SHA256SUMS`，发布**一个合并 Release**（tag `v<版本>-all-r<run 号>`），并一次性把三个 deb 同步推送到越狱源 |
| `build-roothide-deb.yml` | push 到 `rootless` / `main` / `master`（忽略文档路径）、手动触发、可复用工作流 | 构建 `iphoneos-arm64e` roothide 包；校验构建期补丁已应用、产物架构与 roothide 布局、独立 App 与 entitlements（联网与 CommCenter）、旧设置面板已移除、内置扩展包已装；生成 `SHA256SUMS`；artifact 保留 30 天 |
| `build-roothide-deb-ubuntu.yml` | 仅手动触发（仅 Actions 页面 Run workflow，不随 push 触发） | 与 `build-roothide-deb.yml` 同样的 roothide 构建命令与校验项，但跑在 `ubuntu-22.04` + roothide/theos Linux 工具链（clang 11 + 自带 ldid）；独立并发组（不取消其它工作流）、独立 theos 缓存 key、artifact 名 `flexing-roothide-deb-ubuntu-<run 号>`；同样发布 Release（tag `roothide-v<版本>-ubuntu-r<run 号>`）并推送越狱源，但 **macOS 优先**：同版本已有 macOS 的 Release 或 gh-pages 同名 deb 时跳过对应发布，否则由 Ubuntu 发布 |
| `build-rootless-deb.yml` | 仅手动触发 / 可复用工作流 | 构建 `iphoneos-arm64` rootless 包，校验架构，上传 artifact，可选发布 Release |
| `build-rootful-deb.yml` | 仅手动触发 / 可复用工作流 | 将 control 的 `Depends` 改为 `mobilesubstrate`、`Architecture` 改为 `iphoneos-arm`，用 `THEOS_PACKAGE_SCHEME=` 构建 rootful 包，校验架构与依赖，上传 artifact，可选发布 Release |

- 要一次性发齐三种类型的插件：GitHub → Actions → **Build all DEBs and Release** → Run workflow。三个包会同时进入同一个 Release（含各自的 `.deb` 与 `SHA256SUMS`）和越狱源，无需逐个触发。三合一调用子工作流时传 `publish_release: false`，避免重复发版与并发推源。
- roothide 工作流在 push 时**自动发布 Release**（tag `roothide-v<版本>-r<run 号>`，`make_latest: true`）；单独手动触发由 `publish_release` 开关控制（默认开启）。rootless / rootful 手动发布 tag 分别为 `rootless-<run 号>` / `rootful-v<run 号>`。
- `build-roothide-deb-ubuntu.yml` 是独立的 Ubuntu 手动构建：不挂 push / 不被其它工作流调用，`concurrency` 单独分组且 `cancel-in-progress: false`，theos 缓存 key 带 `-ubuntu-manual-` 前缀，因此手动运行既不会取消正在跑的 push 构建，也不会被 push 构建取消或抢占缓存；它会像主工作流一样把 deb 发布到 GitHub Releases（tag `roothide-v<版本>-ubuntu-r<run 号>`，正文 Runner 标注 Ubuntu）并推送到越狱源 `gh-pages`，但遵循 **macOS 优先**：发布前先检查同版本的 Release（`roothide-v<版本>-r<run 号>`、三合一 `v<版本>-all-r<run 号>` 或 Ubuntu 自己的 `roothide-v<版本>-ubuntu-r<run 号>`）和 `gh-pages/debs/` 里的同名 deb，只要同版本已经存在就不改写、不重复发布；只有该版本还没有 macOS 发布时才由 Ubuntu 构建发布。手动触发可用 `publish_release` 开关（默认开启）关闭发布，产物仍可在 Actions artifact 下载（保留 30 天）。
- 发布 Release 之后执行 `tools/publish_repo.sh`：把 deb 推到 `gh-pages` 分支，用 `tools/build_repo.py` 重建 Sileo / Zebra 源（`Packages` / `Packages.gz` / `Packages.bz2` / `Release` / `index.html`，每个包按包名 + 架构保留最新 2 个版本）。GitHub Pages 源为 `gh-pages` 分支根目录，地址 `https://small-white-rabbit.github.io/FLEX_FSI/`；并发发布 push 被拒时会自动重新拉取重试。
- 个人搜集的第三方插件由本机 `tools/publish_extras.sh` 镜像发布到 `gh-pages` 的 `extras/` 子目录（源地址 `https://small-white-rabbit.github.io/FLEX_FSI/extras/`），与 CI 发布的主源互不干扰，见[往源里加自己搜集的插件](#往源里加自己搜集的插件extras-子源)。
- 清理历史构建产物可用 `tools/cleanup-github-builds.sh`（默认 DRY-RUN，`APPLY=1` 才真正删除，需要已登录的 `gh`）。

---

## 诊断与常见问题

**修改后没有生效？**
插件在目标 App 启动时加载。请从后台彻底退出目标 App（上划关闭）再重新打开，仅切回前台不会重新加载。启动广告处理只在冷启动窗口内工作。

**某些 App（如淘宝、中国移动）里 FLEX 完全不出现，也没有任何报错？**
先检查越狱环境是否对该 App **关闭了 tweak 注入**：roothide 的 App 级「tweak 注入」开关一旦把目标 App 勾上（禁用 / 排除），注入器根本不会把任何 tweak 加载进该进程，`dlopen` 都不执行，所以不崩溃、不报错、也没有任何日志。这与 FLEX 面板、规则逻辑、`FLEXing.plist` 的 Filter 都无关，需要在 roothide 里取消对该 App 的勾选，再从后台彻底退出并重新打开 App。

**系统应用支持？**
已全面移除（3.10.46）。`FLEXing.plist` 只保留 `com.apple.UIKit` / `com.apple.UIKitCore` 框架过滤器，不再枚举或写入任何系统应用 bundle id；注入侧 `%ctor` 与 `isLikelyUIProcess()` 对 `com.apple.*` 进程（含 SpringBoard 与内置 App）零副作用直接拒绝；应用列表只枚举第三方 App（扫描目录去掉 `/System/Applications`、rootfs `/Applications`、`/System/Cryptexes`、`/System/Library/CoreServices`，LS 回退跳过 `com.apple.*`），设置页去掉「显示系统应用」开关，「添加应用」拒绝 `com.apple.*`，旧偏好里残留的 `com.apple.*` 条目在读取时自动剔除。`FLEXing.dylib` 不依赖越狱库（`Patches/FLEXingNativeHook.m` 用 libobjc 原生 API 实现 `MSHookMessageEx`，`-dead_strip_dylibs` 剥掉 substrate 依赖）。

**启动 trace 在哪里 / 怎么判定注入失败？**
打开「FLEXing → 设置 → 数据与诊断 → 注入诊断」，首屏是每次冷启动的结果行（时间 · App · 注入成功·规则数 / 已跳过 / 注入中断）。点开一行看本次启动步骤，最后停在 `ctor.reached` 说明启动链中途崩溃；列表里完全没有某个 App 的记录，说明 tweak 没进该进程，先查 roothide 是否对其关闭了 tweak 注入。页面底部「排查」有各容器 trace 文件清单、路径自检与最近 3 个文件的末尾 30 行原始日志。trace 文件位于各 App 容器 `Library/Preferences/com.github.devnoname120.flexing.launchtrace.log`（兜底容器 `tmp`），恒开，单文件超过 400 行或 256KB 时保留最近 300 行。

**启动广告处理没生效 / 跳过位置不准？**
确认这个 App 的「启动广告处理」开关已打开、从后台彻底退出后冷启动；在启动 trace 里看 `launchflow.*` / `adskip.*` / `launchterm.*`。只有**确认广告消失**后才会记录坐标，打偏不会固化；位置记忆会自动学习与纠错（连续不稳定就退回只用识别），需要从头学时把开关关掉再打开即可（关闭即清除学习记录）。规则已命中开屏本体 / 开屏窗口时备用跳过会主动让路，这是预期行为。

**网页广告规则导致闪退？**
启动期 `evaluateJavaScript:` 是已验证的信号级崩溃源（`@catch` 拦不住）。当前实现保证进程启动 3 秒内绝不 evaluate，只登记延迟任务；3 秒内的 H5 开屏靠 OCR + HID 覆盖。若仍崩溃，请回传启动 trace 里的 `webad.*` / `adskip.*`。

**分享面板点「更多」就闪退？**
已由 `FLEXingCIContextGuard` 修复：进程拿不到 Metal 设备时接管 `+[CIContext _MI_sharedIconCompositorContext]` 返回软件渲染上下文，并给所有 `CIContext` 补 `kCIContextUseSoftwareRenderer`；有 GPU 的进程行为不变。若仍闪退，查看启动 trace 末尾 `ci.iconctx` / `ci.guard` 的 `state=` 与 `crash.exception` 的 reason。日常也可用「存储到文件」「拷贝到剪贴板」绕开系统面板。

**「用 FLEXing 打开」列表里没有 FLEXing / 打开后没反应？**
按顺序排查：① 确认装的是 3.10.0+ 的包，且 `/Applications/FLEXingManager.app/Info.plist` 含 `CFBundleDocumentTypes`（`plutil -p /Applications/FLEXingManager.app/Info.plist | grep -A 8 CFBundleDocumentTypes`）；② **越狱下 LaunchServices 常沿用旧记录，必须注销后重注册**：`uicache -u /Applications/FLEXingManager.app && uicache -p /Applications/FLEXingManager.app && killall lsd SpringBoard`（roothide 若提示路径不存在，把路径换成 `$JBROOT/Applications/FLEXingManager.app`，或直接 `uicache -a -f`；`uicache -i com.github.devnoname120.flexing.manager` 可核验注册信息），`postinst` 在安装时已自动执行这套流程；③ 在「文件」App 里对 `.json` / `.txt` / `.plist` 点分享验证，部分 App（如微信内置预览）不提供系统级「用其它应用打开」，需先「存储到文件」再分享；④ 看启动 trace 里的 `manager.import.probe.launch` / `manager.import.probe.openurl` / `manager.import.received` 与 `manager.import.drain` / `manager.import.presented`：有 `probe` / `received` 无 `drain` 是读取或界面就绪问题，连 `probe` 都没有说明系统没把文件交给 FLEXing；⑤ 系统「打开方式」不通时，用「文件」App →「存储到文件 → On My iPhone → FLEXing → Import」再打开 FLEXing，或保持设置里「用 FLEXing 打开自动落盘」关闭（默认）以进入预览确认。

**找不到「自定义域名拦截」设置？**
已下线。域名拦截动作与名单入口不再注册拦截，网页广告改走 WKWebView CSS 选择器隐藏；旧规则 / 旧配置仅为兼容保留。

**规则显示「本次未命中 / 未上报」？**
先在目标 App 的实际界面里滑动或重新进入对应页面，让规则匹配到目标；再打开规则检查看「注入」状态：`未上报` = 目标 App 本次未运行、tweak 未注入或规则未装载；`类未加载 / 方法不存在 / 签名不符 / 不支持` = 规则装不上，看对应原因修正或停用；`已装载·待触发` = 规则已装上但对应界面还没出现。`仅命中` 表示钩子确实跑过，但不等于有效：方法层规则看效果证据——`有效` = 过滤 / 拦截 / 清扫到广告数据、结束方法调用成功或返回值与原实现对照不同；`疑似有效` = 仅屏幕旁证未见广告类视图；`疑似无效` = 返回值与原实现对照全相同 / 数据层动作命中却零效果 / 命中后屏幕仍见广告类视图；`仅命中` = 还没有任何效果证据。部分权益 / 数据由服务端校验，本地改动可能不会生效。

**提示没有权限写入 Preferences？**
管理 App 需要 `platform-application` 与 `com.apple.private.security.no-sandbox` 签名。请使用 Release 中的正式包，不要自行重签丢失 entitlements。

**FLEX 快照页闪退 / 视图树选中不显示深色高亮？**
已由构建期补丁 `tools/flex-snapshot-nil-fix.patch` 等修复；请确认使用最新构建，且 CI 的「Verify build-time patches were applied」步骤通过。

**如何排查规则保存位置？**
打开「FLEXing → 设置 → 数据与诊断」，可查看本地规则文件路径、偏好设置文件路径（点行复制），并进入规则检查（含自动清理无效规则与残留记录）或注入诊断。

---

## 贡献

- 提交问题前请先搜索已有 [Issues](https://github.com/small-white-rabbit/FLEX_FSI/issues)。
- 提交 PR 时请说明复现步骤、目标 iOS 版本与设备架构（roothide / rootless）。
- 代码风格保持与现有文件一致；修改版本号请只改 `control`。
- 涉及 `libflex/FLEX` 的改动请同步重生成 `tools/*.patch` 并在 `apply_flex_patches.sh` 登记；新增源文件请同步 Makefile 编译清单并显式 `git add`；改内置扩展包请重跑 `tools/build_smartpacks.py` 与 `tools/test_smartpacks.py`。
- 本机若没有 iOS SDK / Theos，请以 CI 编译结果为准，并注明尚未真机验证。

---

## 许可证与致谢

本项目代码使用 **BSD-3-Clause** 许可证，详见 [Licenses/FLEXing_LICENSE](Licenses/FLEXing_LICENSE)。第三方组件许可证见 [Licenses](Licenses) 目录。

特别感谢：

- [FLEXTool/FLEX](https://github.com/FLEXTool/FLEX) 与 [FLEXTool/Reflex](https://github.com/FLEXTool/Reflex)
- [Theos](https://github.com/theos/theos) 与 [roothide/theos](https://github.com/roothide/theos)
- [ellekit](https://github.com/evelyneee/ellekit) 及所有开源越狱社区贡献者
