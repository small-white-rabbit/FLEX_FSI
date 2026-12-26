# FlexPatch

[![Build roothide DEB](https://github.com/small-white-rabbit/FLEX_FSI/actions/workflows/build-roothide-deb.yml/badge.svg)](https://github.com/small-white-rabbit/FLEX_FSI/actions/workflows/build-roothide-deb.yml)
[![Build rootless DEB](https://github.com/small-white-rabbit/FLEX_FSI/actions/workflows/build-rootless-deb.yml/badge.svg)](https://github.com/small-white-rabbit/FLEX_FSI/actions/workflows/build-rootless-deb.yml)
[![Platform](https://img.shields.io/badge/platform-iOS%2015%2B-blue)](#requirements)
[![Version](https://img.shields.io/badge/version-3.9.0-green)](https://github.com/small-white-rabbit/FLEX_FSI/releases/latest)
[![License](https://img.shields.io/badge/license-BSD--3--Clause-lightgrey)](Licenses/FLEXing_LICENSE)

**FLEX4 UI inspection × Flex3-style runtime method hooks × ad blocking — a jailbroken iOS tweak with its own manager app.**
**FLEX4 UI 探查 × Flex3 式方法 Hook × 去广告 —— 越狱 iOS 插件 + 独立管理 App。**

[English](#english) · [中文简介](#中文简介) · [详细文档](#详细文档中文)

---

## English

### What it is

FlexPatch is a jailbreak tweak for iOS 15 and later. It injects into a target app only when you authorise it, and gives you three capabilities in one place:

1. **FLEX4 inspection** — the full FLEX debugger (view hierarchy, element picker, globals) inside the app you are debugging.
2. **Flex3-style runtime rules** — skip methods, override return values, rewrite arguments, hide views, filter ad arrays, collapse blank rows.
3. **An ad-blocking pipeline** — a scored global ad scout, launch-ad fallback skipping, feed-ad filtering at the data layer, and a placeholder healer that reclaims the empty rows ads leave behind.

Two products ship in one `.deb`: the injected tweak (`Tweak.xm`, `SpringBoard.xm`, `Patches/`, `Shared/`) and the standalone manager app **FLEXing** (home · test bench · import/export · settings), plus a share extension.

### Who it is for

Reverse engineers and app developers who need to inspect UI they own or are authorised to debug, and who want repeatable, file-backed rules instead of one-off debugging hacks.

### Highlights

| Area | What you get |
| --- | --- |
| FLEX integration | Three-finger long press (~0.5 s) to open, optional auto-show, four `FlexPatch` entries in FLEX Globals plus `ads` and `net` buttons in the FLEX toolbar. Panel text, tint and bar appearance are normalised so the host app's `UIAppearance` cannot make the panel unreadable. |
| Rule engine | **21 actions across 3 layers** — method (skip / return value / set argument / call-orig-then-override), view (hide / alpha / disable interaction / remove / countdown to zero / activate skip control / collapse `contentView`), data (ad-array filtering / subview sweep / persistent hidden / WKWebView CSS hiding). Legacy layout actions are kept for compatibility only. |
| Conditions | Any rule can be gated on up to **8 conditions** (all-of / any-of): key paths on `self`, or the Nth argument itself or its properties, with equals / contains / prefix / suffix / greater / less / truthy / falsy / empty / non-empty / is-kind-of. |
| Global ad scout | One pass over every window, **14 weighted dimensions**, thresholds 30 / 60 / 80, optional 45-second deep observation window, one-tap clean-up persisted as per-app rules. |
| Launch ads | Opt-in fallback that recognises and taps skip controls within the first 10 seconds of a cold start, then remembers the normalised position and pre-fires it next launch — with validation, so a mis-tap is never persisted. |
| Feed ads | Data-layer filtering removes ad objects before the list builds a row; a view-layer fallback hides ad style subclasses that no rule sampled; the F6 placeholder healer reclaims the leftover height across four sizing channels. |
| AI analysis bundle | A single tree JSON (schema v3) with view tree, class index, evidence fusion, list structures, data flow, lifecycle diff and full-page ad slots — plus a validated rule round-trip. |
| Diagnostics | Injection trace, a few-KB identification report, a "hit ≠ effective" rule audit, a hook arbitration registry, and hot-path performance budgets. |
| Manager app | Per-app switches, rule CRUD / bulk edit, an app-wheel test bench, four import sources, three export channels, a share-extension inbox and per-app ad-family memory. |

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
                                        ├─ ad scout + data-layer filter
                                        └─ F6 placeholder healer (sizing layer)
```

Rules live in each app's own container. The injected process never read-modify-writes shared preferences, so configuration written by the manager app is never clobbered.

### Requirements

- Jailbroken iOS 15.0+ device. Packages build for **roothide** (`iphoneos-arm64e`), **rootless** and **rootful**.
- [ellekit](https://github.com/evelyneee/ellekit) (Substrate-compatible layer).
- To build: [Theos](https://github.com/theos/theos) (roothide users: [roothide/theos](https://github.com/roothide/theos)) on macOS with Xcode clang — the roothide package needs the versioned ptrauth arm64e ABI.

### Install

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
```

The Makefile applies four text patches to the vendored FLEX submodule (batch selection, snapshot nil guard, `ads` and `net` toolbar entries) and regenerates `FLEXing.plist` before packaging. If you change either, read the maintenance rules in [从源码构建](#从源码构建) first.

### Repository

The tweak is `Tweak.xm` + `Patches/` (rule engine, ad scout, healer, AI bundle) + `Shared/` (config, path search, share); the app is `FLEXingManager/` and its extension `FLEXingShare/`. 160 source files, about 69k lines (repo name `FLEX_FSI`). FLEX and Reflex are vendored as git submodules.

### Disclaimer & license

For debugging apps you develop or are authorised to test. FlexPatch does not unlock paid tiers, memberships or VIP entitlements and will not be extended to do so. Licensed under **BSD-3-Clause**; third-party licences are in [Licenses](Licenses).

---

## 中文简介

FlexPatch 是面向 iOS 15 及以上越狱设备的插件：**按 App 授权注入**，把三件事放在同一个入口里。

1. **FLEX4 探查** —— 完整的 FLEX 调试器（视图层级、元素选取、Globals），只在你授权的 App 里加载。
2. **Flex3 式运行时规则** —— 跳过方法、覆盖返回值、改写参数、隐藏视图、过滤广告数组、坍陷空白行。
3. **去广告链路** —— 全局广告探索打分、启动广告备用跳过、信息流数据层过滤，以及把广告残留空白行收掉的占位自愈。

一个 `.deb` 里有两个产物：注入侧插件（`Tweak.xm`、`SpringBoard.xm`、`Patches/`、`Shared/`）和独立管理 App **FLEXing**（首页 · 测试台 · 导入导出 · 设置）。

### 关键能力

| 分区 | 内容 |
| --- | --- |
| FLEX 集成 | 三指长按约 0.5 秒呼出，可配置进入即开；Globals 并列四个 `FlexPatch` 入口，工具栏新增 `ads`（全局广告探索）与 `net`（网络监控）。面板字体、tint、导航栏外观统一写死，宿主 App 的 `UIAppearance` 改不动它。 |
| 规则引擎 | **三层 21 个动作**：方法层（跳过 / 覆盖返回值 / 改参数 / 先调原实现再覆盖）、视图层（隐藏 / 透明 / 禁交互 / 移出视图树 / 倒计时归零 / 触发跳过控件 / 坍陷 `contentView`）、数据层（广告数组过滤 / 子视图清扫 / 持久隐藏 / 网页 CSS 隐藏）。旧布局动作仅兼容保留。 |
| 命中条件 | 单条规则最多 **8 条条件**（全部满足 / 任一满足），可看 `self` 的键路径，也可看第 N 个参数本身或它的属性：等于 / 包含 / 开头 / 结尾 / 大于 / 小于 / 为真 / 为假 / 为空 / 非空 / 类型是。 |
| 全局广告探索 | 一次扫描全部窗口，**14 维组权重评分**，分档 30 / 60 / 80，可选 45 秒深度观察窗，一键清扫并落盘为按 App 隔离的持久规则。 |
| 启动广告 | 备用跳过只有单 App 开关：冷启动 10 秒窗口内识别并点掉跳过控件，成功后自动记录坐标并学习规律（稳定就记忆与识别交替，周期性移动就按周期预测，没规律只用识别）；坐标只有验证成功才落盘，点歪不固化。 |
| 信息流广告 | 数据层在建行之前就把广告对象剔掉；视图层兜底隐藏规则没采到的样式子类；F6 占位自愈在四条尺寸通道上收回残留行高。 |
| AI 分析包 | 单个树形 JSON（schema v3）：视图树、类索引、证据融合、列表结构、数据流、生命周期差异、整页广告位，外加校验过的规则回导。 |
| 诊断 | 注入 trace、几 KB 的识别诊断、「命中 ≠ 有效」的规则检查、钩子仲裁登记表、热路径性能预算。 |
| 管理 App | 按 App 开关、规则增删改与批量编辑、App 图标滚轮测试台、四种导入来源、三条导出通道、分享收件箱；广告类族记忆改为后台公共资料库，不再占设置入口。 |

### 五条不妥协的约定

- **先授权再注入**：`Applications` 里没有条目的 App，连 libFLEX 都不 `dlopen`，规则安装链一条都不跑。
- **尺寸钩子里不碰 UIKit**：`cellForRowAtIndexPath:` / `visibleCells` 在主线程会递归；自愈先过线程内重入闸。
- **可复用 Cell 绝不写 hidden / alpha / 交互**：只坍陷 `contentView`，且只对已确认的广告 cell。
- **后台线程不做全类表方法查找**：只用 `objc_getClassList` + `class_copyMethodList` 比对，避免 `+initialize` 抢跑。
- **规则只增不改**：升级不会自动停用或改写旧规则，schema 恒为 1，旧客户端仍能读新文件。

### 环境与安装

已越狱 iOS 15.0+，依赖 ellekit；构建用 Theos + macOS/Xcode clang。安装后 respring，在 **FLEXing** 里添加目标 App，再**从后台彻底退出该 App** 重新打开（仅切前后台不会重新加载）。

### 许可

BSD-3-Clause，第三方组件许可见 [Licenses](Licenses)。仅用于调试自己开发或已获授权的 App，不提供会员 / 付费权益绕过。

---

# 详细文档（中文）

版本号以 [control](control) 为单一来源；**逐版本更新内容随编译产物一起发布在 GitHub Releases**，本文件只描述项目本身。

## 外部情报库：默认空库，用户主动导入

插件源码默认不编译任何第三方 App 专属广告类、selector、开屏规则或数据层过滤规则。需要使用外部情报时，在目标 App 的「全局广告探索」页点击顶部的外部情报提示，选择「从文件导入 JSON / plist」。导入文件会复制到该 App 自己的 `Library/Preferences/flexing.externalrules.plist`，不会自动作用于其它 App。

支持两种格式：
- 原始提取格式：`FLEXing.ExternalAdRules/v2`。导入时只提取通用 SDK 类名、带「广告」标签且绑定 bundle 的类名、数据层过滤模板，以及红果专章中的广告类 / 广告配置键；不导入破解、会员、越狱检测和第三方插件开关，也不会把原始 selector 列表直接变成可执行规则。
- 归一化格式：`FLEXing.ExternalAdLexicon/v1`，字段包括 `version`、`sdkClasses`、`apps`、`splash`、`strong`、`filters`、`adConfigKeys`、`gates`。模板见 [`docs/FLEXing.ExternalAdLexicon-v1.template.json`](docs/FLEXing.ExternalAdLexicon-v1.template.json)。

外部情报只用于候选发现与草稿生成；由情报生成的规则始终以**停用状态**保存，需逐条人工核对。项目仍保留通用广告 SDK 识别预设（用于 SDK 指纹和方法签名校验），它们不是导入的 App 专属规则库。
近期重心是**全局广告探索**、**列表占位自愈**、**AI 分析包导出与回导**、**启动广告备用跳过 + 位置记忆抢跑**，以及**注入诊断与稳定性**：全局广告探索已升级到 14 维组权重评分（分档 30 / 60 / 80）、45 秒深度扫描观察窗与混合容器防误杀；广告被隐藏后残留的空白行由「列表占位自愈」（F6）在尺寸层收掉；网页广告改为纯 CSS 选择器隐藏，域名拦截入口已下线。

> **免责声明**：本项目仅用于调试自己开发或拥有授权的 App。项目不提供、也不支持会员 / VIP / 付费权益解锁等绕过付费的功能。请勿将本工具用于侵犯他人权益或违反当地法律法规的场景。

---

## 智能扩展包（.fxpack）

「智能扩展包」的核心定位是 **ADS 全局广告探索与智能识别中心的“识别与推理情报包”**——资料只用来离线提炼 selector 先验、方法模式与类画像，运行时通过多证据推理提升「快速、准确找到广告关键元素与关键方法」的确定性，**而不是往里塞几千条预置 Hook 规则**。凡最终落盘的规则都是标准 L1/L2 规则（`schemaVersion = 1`），仍由现有规则引擎执行，且必须由用户在 ADS 勾选确认或在智能识别中心点击采纳后才写入。

- **入口**：管理 App「导入导出」顶部「智能扩展包」（与订阅管理并列），支持路由 `flexing://packs`。在普通规则导入里误选了 `.fxpack` 或 `FLEXing.Pack/v1` JSON 也会自动转入扩展包安装预览，不会污染本地规则。
- **广告识别与推理增强（核心）**：
  - **ADS 全局广告探索**：推理引擎（`FLEXingAdIntelligenceEngine`）按「本 App 精确线索核验 + 泛化模式/参数类型信号/selector 先验融合」输出带置信度（`inferenceConfidence`）与依据的方法控制点建议，候选显示 `🧠 推理最高 xx%` / `〔xx%〕`；画像与类类型图补充关键元素候选（只列当前进程已加载类、进入潜在档供确认）。只有 `inferenceConfidence >= 90%` 的非启动链高置信项才默认勾选，**绝不自动安装**。
  - **智能识别中心**：选中任意元素后，从宿主 VC/Cell、响应链、子树、dataSource 与关联 model 对象图中推理控制显示的关键方法，**不受类名必须含英文 `Ad` 的限制**；关键元素在元素地图上标注 `🧠 扩展包关键元素识别`，批量选择时自动预选 `>= 88%` 置信度的前 6 条未添加候选供一键采纳。
  - **安全门禁**：硬黑名单拦截生命周期、布局/约束、VIP/支付（含 `paid/paywall`）、静音（`mute`）与直接关闭广告类 selector；参数类型与返回类型经完整 typeEncoding 解析与签名预检；泛化推理不对倒计时 `tick/countdown` void 方法做 Skip 防止冻住倒计时；全程纯 C 安全反射（不向宿主自定义类发 `isSubclassOfClass:`、不在全类表调 `class_getInstanceMethod:`）。
- **启停与安全边界**：
  - 只要包带 `intelligence` 推理模型，安装即推荐开启。内置整合包**随 deb 打包进 `FLEXingManager.app/SmartPacks/`，无需单独导入**：其 `intelligence` + `knowledge` 已由 `tools/build_smartpacks.py` 同步生成 `Shared/FLEXingBuiltInPackData.h` 编译进二进制，作为 ADS / 智能识别中心的常驻基线，**不依赖管理端安装或开关**；`postinst` 在装包时预写共享目录与初始索引（全新安装即开启），管理 App 每次启动也会后台自动安装/对齐版本并默认开启（保留用户手动关闭的状态），直接显示在「已安装的扩展包」列表，管理端不再单列「内置精选扩展包」分区或一键安装入口。开启推理只增强推荐、不自动 Hook 任何广告方法；**不含推理模型的纯规则包安装后默认关闭**，按需启用或按 App 覆盖。
  - 包格式 `FLEXing.Pack/v1`（标准 gzip，兼容明文 JSON，解压上限 64MB）；支持包总开关（切换即清空按 App 覆盖 `bundleOverrides`）与按 App 单独覆盖；对某 App 生效还需该 App 已授权注入（安全模式已取消，规则启停只看开关与逐条规则）。
  - **不包含 VIP/会员/付费破解、不内嵌 dylib、不执行脚本**。包内预置规则归属 `subscriptionID = pack:<id>`（不进网络订阅表、不联网更新），手动删过的规则升级不复活，卸载只删本包归属规则。
- **全盘只产出 1 个扩展包文件**：`flexing-smart-pack-cn.fxpack`（约 38KB gzip）同时放在 `Packs/` 与 App 内置 `SmartPacks/`（同一份文件，不再生成 `measured-ad-rules-cn` / `flex3-ad-patches-cn` 等额外规则包 `.fxpack`）。它把广告识别推理（613 个先验、19 个模式、1,464 条经 v2.1 三重噪音过滤后的线索、475 个广告类/237 个开屏类画像，**0 条广告拦截规则、0 网络规则**）与越狱兼容合并到一个包里——包内 26 条预置规则与专属 C 路径只对农行 `com.bankabc.iphonerelease` 生效，通用越狱模板与通用 C 路径只有手动绑定 App 后才生效；安装成功后还会自动卸载旧版曾拆开的 3 个内置包 ID。
- **离线量化验证**：用与 ObjC 逐一对齐的 Python 镜像做留一 App（LOO）交叉验证：未见 App 泛化 clean GT 方法召回 **83.0%**（44/53）、关键类覆盖 **87.5%**（28/32），开启本 App 线索后召回 **100%**（88/88），负样本套件 **0 误报**，全部线索 100% 可被引擎安全采纳。

格式规范、存储隔离细节、运行原理与离线构建命令见 [`Docs/SMART_PACKS.md`](Docs/SMART_PACKS.md)；重建与测试脚本为 `tools/build_smartpacks.py` 和 `tools/test_smartpacks.py`。

---

## 目录

- [English](#english)
- [中文简介](#中文简介)
- [外部情报库：默认空库，用户主动导入](#外部情报库默认空库用户主动导入)
- [智能扩展包（.fxpack）](#智能扩展包fxpack)
- [功能特性](#功能特性)
- [注入侧入口地图](#注入侧入口地图)
- [规则引擎](#规则引擎)
- [全局广告探索](#全局广告探索)
- [启动广告备用跳过与位置记忆](#启动广告备用跳过与位置记忆)
- [AI 分析包与规则回导](#ai-分析包与规则回导)
- [分享（Share Extension 与三通道导出）](#分享share-extension-与三通道导出)
- [网页广告](#网页广告)
- [规则同步与全站搜索](#规则同步与全站搜索)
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

- 内置 FLEX4（基于 [FLEXTool/FLEX](https://github.com/FLEXTool/FLEX)），按 App 决定是否加载，支持窗口就绪 / 首次手势两种 UI 加载时机。
- 三指长按屏幕约 0.5 秒呼出 FLEX 面板；也可以配置为进入 App 自动打开。
- 可直接在 FLEX 面板中查看视图层级、选取元素、创建规则；视图树选中高亮与快照空窗口崩溃修复由构建期补丁提供。
- FLEX Globals 里并列注册四个入口：`FlexPatch 规则`、`FlexPatch — 导出AI分析包`、`FlexPatch — 识别诊断`、`FlexPatch — 规则检查`；FLEX 底部工具栏新增 `ads` 按钮进入全局广告探索，`net` 按钮进入当前 App 的网络监控 / 状态页（实时 DNS / URL 探测、命中状态、一键加规则）。
- **统一外观（与宿主 App 解耦）**：FLEX 是注入进目标 App 的，宿主进程里的 `UIAppearance` 全局设置（`UILabel` 字体、`UIBarButtonItem` 前景色、全局 `tintColor`、透明导航栏 appearance）会把 FLEX 面板里的文字换成 App 的自定义字体，甚至让「全选 / 批量 / 全部 / 添加所选」这类按钮变成透明。现在这些按钮统一为固定系统字体（普通 15 medium / Done 15 semibold）+ 统一色板（与 `FLEXColor` 一致的系统蓝 / labelColor），并显式写死 normal / highlighted / disabled 等全状态 `titleTextAttributes`；导航栏与工具栏使用独立的 iOS 13+ `UINavigationBarAppearance` / `UIToolbarAppearance`（明确不透明底色），FLEX 窗口内文本再做字体族归一与透明色兜底，宿主 App 自身的 UI 一律不改动。实现集中在 `Shared/FLEXingUIStyle.h`（纯 `static inline` 头文件，零编译单元 / 零链接符号）；新增按钮时调用 `FLEXingStyleBarButtonItem(item, nil)`，新增页面时在 `viewDidLoad` / `viewWillAppear` 调用 `FLEXingApplyUniformAppearance(self)`。
- **提示与二次确认**：`Shared/FLEXingNoticePanel`（`FLEXingShowNotice` / `FLEXingShowConfirm`）用自绘不透明卡片 + 独立 `UIWindowLevelAlert + 100` 窗口，绕开「系统 `UIAlertController` 在 FLEX 透明窗口上只剩几个字」和「广告 SDK 悬浮窗层级更高盖住弹窗」两个问题；需要输入框的场景仍用系统 alert。

### 规则引擎

- **L1 方法层**：跳过方法、覆盖返回值、修改参数、先调用原实现再覆盖返回值。
- **L2 视图层**：隐藏、透明、禁用交互、移出视图树、倒计时归零、触发跳过控件、持久隐藏（抗 cell 复用）、坍陷信息流广告 cell 的 `contentView`（F5）。
- **L3 布局层（旧版，仅兼容保留）**：约束归零、frame 归零、列表行高归零 —— F6 已在尺寸层接管行高，新建规则不要再选，详见[动作复核](#f6-完善后动作还留着哪些1723-复核)。
- **条件拦截**：通过 `conditionKeyPath` / `conditionValue` 只在指定条件下生效，避免误伤；一条规则可带多条命中条件（最多 8 条，全部满足 / 任一满足），条件可以看 self 的属性、也可以看第 N 个参数本身或它的属性（等于 / 不等于 / 包含 / 开头 / 结尾 / 大于 / 小于 / 为真 / 为假 / 为空 / 非空 / 类型是）。看第 2 个以后参数、或第 1 个参数不是对象时，typed 包装拿不到参数，会自动改用转发引擎以兼容模式安装（较慢，无需任何开关）；旧版本管理 App 保存过的多条件规则会明确显示「条件丢失」而不是变成无条件生效。
- **规则管理**：启用/停用、置顶、搜索筛选、批量删除、批量设置动作、单条详情编辑、安装状态回显。

### 去广告

- **全局广告探索（ads）**：一次性扫描全部窗口的视图树，按 14 维组权重评分，只把高置信项列入清单，一键清扫并落盘为按 App 隔离的持久规则；详见 [全局广告探索](#全局广告探索)。
- **启动 / 插屏备用跳过**：只有单 App 开关的可选功能，冷启动 10 秒窗口内以事件钩子 + 有界扫描识别并触发跳过控件，成功后自动记录坐标并学习规律（稳定 / 周期 / 无规律分别处理），关闭开关即清除已学位置；详见 [启动广告备用跳过与位置记忆](#启动广告备用跳过与位置记忆)。
- **信息流广告**：广告标记 getter 覆盖（`isAd` / `isAdvertisement` / `isPromoted` 等）、数据层广告数组过滤（`FilterAdItems`，Swift 模型不支持 KVC 时按模型类名兜底）、共用 Cell 场景只坍陷 `contentView` 而不写 `hidden` / `alpha`，避免复用带走状态。
- **广告类族记忆（自动积累的跨 App 公共资料库）**：自动判定一定有判歪的时候，尤其是数据层删条目这种重动作，所以这套判定不是单向的。本 App 的「已经证实是广告的类」写在**目标 App 自己的容器**里（`Library/Preferences/…admemory.plist`，注入进程写自己的容器，不碰共享配置）：来源有三类——类名硬证据（数据层确实剔掉过广告条目）、全局清扫里用户逐条确认执行过的广告类、旧版本手动标记。**批量测试时加的规则不算证据**（那类规则常常连作用都不确定，拿它扩宽自动判定会把误判固化成长期结论）。管理 App 在启动 / 回前台时把所有 App 记忆里的**强标识类**（Swift 模块限定名、已知广告 SDK 类前缀、数据层类名硬证据）汇总进共享公共库 `com.github.devnoname120.flexing.adlibrary.plist`，注入 App 只读；短通用类名只留在本 App，避免跨 App 重名误伤。下次同一个广告位换样式子类（大图 / 竖图 / 视频 / 图集 / 各渠道变体）时，**按类族（父链）直接命中**，不再依赖类名词表。本 App 的白名单（「这不是广告」）优先级最高：自身或父层命中即否决，公共库也不能盖过它。这套记忆不再有显式设置分区或管理页，后台学习、后台生效。
- **识别诊断（几 KB 的判定证据）**：广告漏判时不用再导几十 MB 的分析包。FLEX → Globals →「FlexPatch — 识别诊断」会把这次运行的三件事打成一份小 JSON：哪些类被当成广告处理了（含祖先链）、数据出口接管了几个 / 剔掉几条 / 出口有没有「接管了却一条没剔」、以及**类名不含广告语义却被规则藏掉的类**（词表缺口最强的线索）。整份报告只有判定证据、不含完整视图树。
- **规则检查（命中 ≠ 有效）**：规则列表里的「命中 N 次」只说明钩子匹配上了，不代表广告真的消失。这一页在每次视图层命中后 0.6 秒回看一眼那个视图，给出三种结论：**有效**（看不见了、也没留空白）、**空白**（藏住了但列表行还占着高度——`hidden` 只影响绘制，行高由 delegate / layout 决定）、**无效**（命中后仍看得见，多半被列表复用重新显示）。判为空白 / 无效时会再等 2.4 秒复查一次，占位自愈把行收掉就改判有效，不会把已经修好的报成问题。只观察、不改视图；问题优先排序，点进去能看到这条规则到底做了什么、藏掉的是不是广告类。批量加过一堆说不清作用的规则时，用它把「真的在干活」和「什么都没改变」分开。FLEX 全局菜单第 5 个入口，管理 App「设置 → 数据与诊断 → 规则检查」可跨 App 看落盘结果。**2.3.23 增强**：列表直接合并各 App 容器 hits.json 的 `status`，显示每条规则的注入/装载状态（已安装 / 已装载·待触发 / 待安装 / 类未加载 / 方法不存在 / 签名不符 / 未装上 / 未上报），「全部 App」页以「规则库 ∪ 审计结果 ∪ 命中统计」并集展示（L1 方法规则不再消失）；可见性样本因滚动 / Cell 复用记为「未判定」时不再覆盖已有有效结论；只要命中过就徽标显示绿色「已命中」（方法层 / 非可见性动作命中即生效），概览单独统计「已命中(未采样可见性)」，排序为问题 → 有效 → 已命中 → 未装上 → 未命中 → 未上报。有两处判定会让结论反过来，现已修正：宿主行从视图**自身**开始找（`隐藏 XXCell` 这类规则原本会被误报「有效」，实际留着整行空白）；复查时若 cell 已复用成别的 indexPath，按「未判定」记，不再把复用后的可见当成「规则无效」。管理 App 的「清除」现在会真正删掉目标 App 容器里的落盘文件。**2.3.24 增强（方法层效果证据）**：方法层规则没有「某个视图不见了」的可见性样本，改为用三类证据判定——① 直接效果：`过滤广告条目` 实际移除的条数、`拦截广告插入点` 拦截次数、`自动清扫广告子视图` 清扫个数、`触发已验证的结束/跳过` 是否真的调用了结束方法；② 返回值对照：对 0 参数 BOOL 纯谓词（`is/has/should/can…`）抽样调一次原实现，比较「原返回值」与「规则改写值」是否不同（最多 3 次，不改原流程）；③ 屏幕旁证：命中后 0.6~2.4s 扫描窗口是否仍有可见的广告语义视图。据此方法层规则显示 有效 / 疑似有效（旁证）/ 疑似无效（返回值对照全同、数据层命中却零效果、命中后屏幕仍见广告类视图）/ 仅命中（钩子跑过但无效果证据），概览与排序同步区分；详情页给出逐项证据数字与解释，仍只观察、不改规则。
- **信息流广告数据层过滤**：比隐藏更彻底的一层——直接把「喂给列表的数组」里的广告条目剔掉，列表根本不会为它建行（也就没有空白占位、没有隐藏后被复用的时序问题）。不认具体 App 的类名，启动时在后台枚举运行时类，接管几类「返回数组」的列表数据出口：`IGListBindingSectionController` 的 `sectionController:viewModelsForObject:`（item 级）、`IGListAdapterDataSource` 的 `objectsForListAdapter:`（section 级）、以及业务列表适配器的 `generate*ListViewData:`（虎扑 `HPADBaseRowViewModelAdapter`）。判据只认硬证据：驼峰边界上的 `AD` 整词（`HCMainListADViewModel` / `GDTNativeAd`）与广告 SDK 前缀（`HCAD` / `GDT` / `BUAD` / `CSJ` / `Pangle` / `Noah` / `Sigmob` …），**刻意不用 `recommend` / `banner` / `sponsor` 这类宽松词**——那一层是「选锚点」，判错只影响一条规则；这里删对象，判宽了会把正常推荐条目整屏删光。返回非数组（或数组里没有广告）一律原样返回，保持对象身份。跟随「去广告 / Hook 规则」总开关，零常驻扫描。
- **信息流广告视图兜底隐藏**：规则锚点只能覆盖「采样到的那一种广告样式类」，同一广告位换个素材类型（大图 / 竖图 / 图集 / 视频）就换一个子类渲染，规则随之失效——表现为「大多数时候能屏蔽，偶尔又冒出来一个」。本模块不认具体类，启动时在后台枚举运行时类，只挑「类名带广告语义」且不是 Cell 的 `UIView` 子类族根，给 `didMoveToSuperview` 装类级钩子：这类视图一旦进入某个带 `contentView` 的 Cell 子树就 hidden 掉自己，行高由 F6 在尺寸层收掉（内容回来自动还原）。广告 Cell 类一律跳过（共用 Cell 被 `hidden` 后复用到普通行会整行消失，那是 F5 受控坍陷的职责）；全屏广告视图挂不到 Cell 上，不归本模块管。跟随「去广告 / Hook 规则」总开关，零常驻扫描。
- **列表占位自愈（F6）**：广告藏起来之后那块空白由它在**尺寸层**收掉——不识别广告、也不依赖规则，只看「整行确实什么都看不到却仍占高度」。四条尺寸通道：`preferredLayoutAttributesFittingAttributes:`（collection self-sizing）、`systemLayoutSizeFitting:`（UITableView 自适应行高）、`collectionView:layout:sizeForItemAtIndexPath:`（IGListKit `IGListCollectionViewLayout` / 固定尺寸 FlowLayout 这类**根本不问 cell 要尺寸**的布局）、`tableView:heightForRowAtIndexPath:`（delegate 直接给行高的 UITableView —— 此时 cell 的 self-sizing 完全不参与布局，只装 cell 钩子收不掉，必须接管 delegate）。后两条按列表实例 + indexPath 记账，确认后返回 0 高并主动让布局重排，数据快照变化时逐条验下标，宁可短暂还原也不误收真实内容。**隐藏即收**：规则 / 兜底隐藏亲手藏掉某行内容的瞬间，会直接把这一行登记成「已确认空白」（扫描只看可见 cell，被藏掉的行走完 3 次确认要 1.8s，滚过去就先看到一块空白），下一帧布局高度就归零（表格行也走这条，不再跳过 `UITableViewCell`）。绝不压 `contentView`；连续判空才收紧、内容一出现立刻还原，可重新播放/滚动不闪烁；启动后先按 0.2s 连扫 6 轮压缩首屏空窗；扫描按容器去抖、列表容器带弱引用缓存（不再每 0.6s 重走整棵视图树），重排请求也按列表去抖并延到下一 runloop，避免信息流滚动掉帧。默认开启，只有单 App 开关（没有全局总开关），在应用设置里开关。**整屏单页不碰**：照片浏览器 / 全屏翻页器刚弹出时，图片还在下载，内部 `scrollView` 尺寸为 0，这一行与「空白占位」长得一模一样；一旦被收成 0.01 高，图片加载完也没有机会再长回来（表现为「点开大图，全屏显示一秒后自己消失」）。所以这一行只要「高度接近整屏」或「所在列表是满屏横向翻页器（`pagingEnabled` + 横向 FlowLayout / 只有一屏内容）」就一律放行；cell 子树里带可缩放 `scrollView`（捏合放大）的也放行——空白只代表图片还没下载完。

  **F6 准入闸门与自锁修复**：「什么行不许收」收进唯一准入闸门，五条尺寸出口 + 三条记账入口一律先过它，避免判据散落多处、每加一条通道就漏复制。修掉「收成 0.01 后子视图被压成 0 高、判空把坍陷结果当成没内容、行再也长不回来」的自锁；行记录带 45 秒存活期 + cell 类名校验（下拉刷新 / 顶部插入导致 indexPath 错位时立刻撤销旧记录，不会把正常帖子收掉）；诊断包 `protectedBy` 写明这一轮被哪条判据放行了几次。尺寸来源钩子先登记记录再换 IMP，并校验方法参数个数，避免接管瞬间退到父类尺寸或 ABI 不匹配。

  **热路径性能护栏**：曾出现的卡顿根因是主线程定时器跑全类表扫描 + 批量替换第三方 SDK 的通用动词方法，叠加高频布局遍历且没有上限。现在给所有热路径加了预算与可观测性：单轮 F6 扫描超过 4ms 就自动跳过接下来 2 轮（快扫阶段不跳，首屏消闪不受影响），用户拖动 / 惯性滚动时绝不重走整棵视图树（沿用弱引用容器缓存），扫描抛异常只记账不把宿主 App 带崩；诊断包 `modules.placeholderHealer.perf` 输出 `lastTickMs` / `maxTickMs` / `overBudgetTicks` / `budgetSkips` / `scrollSkips` / `tickExceptions`。另有几处针对性优化：`PersistentHidden` 的类级 `layoutSubviews` 钩子把同一实例重复排队的占位回收合并成一个主队列任务；`AutoCleanAdSubviews` 与 `FilterAdItems` 的类名判定按「类名 + 关键词」缓存；Swift 模型 KVC 全失败的类确认一次后直接走类名兜底。整类枚举（视图兜底 / 数据层过滤）都在专用串行后台队列，不在主线程。

  **整链答案表与失效凭证**：像「2、9、1、0、3 比大小」比熟了一眼就能套答案 —— 只要数字没变就不必逐个重比。信息流数据层把判定结论按类名缓存，稳态下每个数组元素只剩一次缓存查询。答案表按「输入会不会变」拆成两层：
  - **第 1 层 · 纯类名硬证据**（自身 + 父类链 3 层）：输入只有类名，词表编译期写死、继承链运行时不变，答案**永不失效**、也**不跟随 App**（`HCADxxx` 在哪个 App 都像广告），任何时候都不清空。
  - **第 2 层 · 整链结论**（白名单 → 类名硬证据 → 记忆族兜底）：依赖本 App 的记忆快照，带「记忆版本号」。用户标记「这不是广告」/ 撤销白名单 / 插件新学到一个族根，版本号自增，旧答案整体作废重算；重算只重走白名单和记忆查表，第 1 层直接套用。只有**真的换了 bundle** 才清第 2 层：注入进程是一个进程一个 App，管理 App 是独立进程、不编译数据层，切换目标 App 不会碰到它；关掉再打开数据层开关属于同一个 App，答案原样保留。
  - **命中路径无锁、命中率可见**：三张表都用线程安全的 `NSCache`。类名硬证据与族根判定均按类缓存，新学到的族根对进程内已判过 NO 的类下一次判定即生效，无需等冷启动；F6 的「隐藏广告信号」类判定同样按类缓存。诊断里 `modules.feedAdDataFilter.answerTable`（`countLimit` / `hits` / `misses` / `hitRatePercent` / `memoryGeneration` / `nameAnswerHitRatePercent`）与 `modules.placeholderHealer.perf.classVerdictHits/Misses` 能看到命中率随使用上升。
  - **关于冷启动**：跨启动、按 App 落盘的「熟练度」是 `admemory.plist`（换 App 不清、撤销不加回），答案表只负责进程内不重复算；冷启动后要重算的只是每个类一次的类名分词，几百个类合计毫秒级，不值得为省这点开销再落盘一份结论、引入新的失效管理与文件权限处理。
  - **明确不做**：不把「规则检查判为无效」自动写成答案，不把 F6 的「这一行是空白」跨启动缓存，也不新增任何全类表扫描或常驻定时器 —— 热路径仍受 4ms 预算与滚动期护栏约束。

  **外部情报词库与详细类种子**：外部情报生成器读取词库顶层 App 专章，把人工复核过的 `adClasses` 并入 app 类名词库、`adConfigKeys` 并入数据层字段词库，不因标签写成「界面净化」而整段丢掉；词库诊断输出 `bundleAdConfigKeyCount`，容器热更新同样支持 `adConfigKeys`。学习型判据自动把这些配置键加入候选池，由分离轮次决定是否真正进入过滤。`FLEXingAIContextBuilder` 的详细类种子包含「外部词库 App 广告类 + 已有规则里的广告类」，即使当前页面没引用也不会被详细类上限裁掉，使数据层插入广告能进入智能识别与 AI 校验；数据模板只生成草稿 / AI 上下文，不自动加入行为引擎。

  **钩子仲裁、跨启动降级与防误伤**：`FLEXingHookRegistry` 做全局钩子仲裁 —— 以 `(class, selector, isClassMethod)` 为 key 记录 baseIMP 与 owner 栈，安装返回「安装前实现」保持链式调用，卸载只摘自己的 owner；不在链顶时先标记 revoked，绝不把别人的钩子覆盖成过期实现，诊断 `modules.hookRegistry.conflictCount` 可直接看到多模块踩同一 selector。开屏终结、整页广告位接管、数据层过滤三处已接入。整页广告位接管按「模块 + App + 版本」落盘 `disabledClasses` 与 pending/stable 状态，装钩后 8 秒内异常退出则下次冷启动停用该模块，版本升级后自动重试（主动 stop 不算崩溃）。S2 定时器 fire 前校验 action 语义（`countdown/tick/remain/left/time/timer` 白名单），并在屏上能看到倒计时时要求数字真的变小才继续，避免把埋点 / 轮询 / 心跳的 1 秒重复定时器连续触发。外部情报库支持容器热更新：`flexing.externalrules.plist` 的 version 高于内嵌表且 sdkClasses 为非空数组才覆盖，否则继续用内嵌兜底，诊断输出 `overrideLoaded / overrideVersion`。规则健康检查按 App 版本累计无效次数（`badRuns`），连续 2 版无效或单版本无效占多数时标「待复查 / 建议停用」，规则检查列表支持左滑一键停用；右上角「清理」支持自动停用 / 删除无效规则、清理已删除规则的残留记录、清空检查记录。数据层判据加线上影子采样：新判据 YES、旧判据 NO 的类按类名去重计数写入 `modules.feedAdDataFilter.shadowSamples`。

  **启动广告的时间层控制点**：`countdown / remainingTime / adTime / skipSeco / tick / timerFire` 等选择器进入方法控制点识别；setter 支持浮点参数置 0，getter 返回 0；`void` 的 tick / countDown 计时驱动不生成建议（跳过会把倒计时冻住、开屏永不结束），但 `skipCountdown / endCountdown` 这类「立刻结束」动作保留，对象型返回也不自动生成。根除层补充 `requestLaunch / loadLaunch / launchAdRequest / fetchAd / startRequest / shouldLaunchAd` 等请求 / 预加载命名。开屏类方法控制点统一抬权并排在最前（全局扫描有 120 条上限，避免开屏建议被信息流数据层建议截断），每个类多留 3 条建议以避免「倒计时」被 maxCount=3 截断。清扫时若存在真正的开屏根除点（倒计时归零 / 拦截请求 / 结束动作），启动广告不再写类级隐藏规则，改为自动并入这些方法级 L1 规则并落盘（只拦埋点、纯统计的 helper 不计入，仍保留隐藏兜底）。`FLEXingLaunchLifecycleAnalyzer` 覆盖 `timeUp / countdownEnd / countdownFinish / skipAd / closeAd` 等「倒计时走完即结束」落点。

  **开屏判定与候选分级**：开屏判定不绑死「独立窗口 / 高层级」—— 整屏（面积 ≥0.72、不在滚动列表、不在 Cell 内）且带跳过 / 倒计时，或类名命中开屏命名，即归为 `Launch`，主 window 里铺满整屏渲染的开屏也能出现在「启动广告」分组；开屏类名补充 `StartView / StartAD / StartPage / OpenAd / ColdStart` 等国内命名。广告 SDK 类 + 广告标识文本叠加会获得加成，消除临界分数抖动。只有几何 / 形态证据（横幅尺寸、悬浮小窗、贴边、大图、异构模板）而没有任何语义 / SDK / 文本 / 跳过证据的候选被钳制到推荐线以下，只留观察档。开屏候选不因「混合内容宿主 / 通用复用模板 / 广告与正文混排」被误扣分。

  **启动跳过的收尾与注入范围**：跳过窗口的最后一轮先 `disarm` 再继续把这一轮扫描 + 合成点击跑完，窗口结束立即 `return`，未武装时入口直接返回 `NO` —— 避免动作落在用户已经开始下滑的首页信息流上。关闭词 / 无文字右上角按钮 / 广告类名关闭方法 / OCR 坐标点击 / HID 只对「提升层级窗口 / 广告类名窗口 / 盖在主窗口上的铺满整屏开屏容器」生效，且任一滚动容器处于拖动 / 减速 / 跟踪时一律不注入，避免误点信息流里的横幅「×」。HID 兜底按公开签名构造事件（`IOHIDEventCreateDigitizerEvent` / `…FingerEventWithQuality` 的参数个数与 `IOHIDFloat` 在 64 位上的 `double` 类型），签名错位会造出坏事件、等于没点。

  **占位收回后不再「又出现」**：空白占位塌陷收回后再度出现，根因是 F6 行记录有三条会被瞬时状态误删的路径（删掉记录等于把刚收掉的行还原成空白、下一轮再收一次）：条目由多变少时不再整批清空，只删「新下标已越界」的记录；`reloadData` / 数据源重建 / 切频道读到 0 个分区这类瞬时空快照先跳过本轮校验，等非空快照再验；被规则藏掉的广告在素材刷新或 cell 复用重绑时闪现一帧可见，不再当成「内容回来了」，只有可见内容里出现广告类视图时才保留坍陷并刷新记录存活时间。

  **关闭开关立即还原规则效果**：撤销授权不只卸载规则表与还原方法 IMP，还遍历窗口树把已经写在视图实例上的 `hidden` / `alpha` / 交互状态按原值还原、并撤销占位坍陷（规则隐藏前记录原值，兜底隐藏模块同样登记）；否则仍留在屏幕上的旧视图继续保持被规则改过的样子。备用跳过是独立的单 App 开关（2.3.49 起已脱离 `PatchesEnabled` 闸门与首页总开关），只有该 App 的备用跳过开关关闭时才会停止扫描与合成点击。

  **首页总开关与网络遗留状态**：首页 App 开关是真正的总开关，同时写入 `Enabled`（FLEX UI）与 `PatchesEnabled`（规则），两者都开启才显示「已启用」；关闭后 FLEX 和规则都停止准入，有规则的 App 仍保留在首页便于重新开启。部分 App 曾因 FLEX 的 `+load` 读取宿主里遗留的 `com.flex.FLEXNetworkObserver.enableOnLaunch=YES` 而持续安装网络钩子导致无网络；现在在首次 `dlopen(libFLEX)` 前一次性清为 NO 并用独立标记保证只清一次，不删除 FLEX 网络功能，之后手动开关不受影响。

  **网络监控策略**：完整保留 FLEX 自带的 `Network History` / `FLEXNetworkObserver` 及其手动开关，只移除插件自己添加的启动自动开启链路（不调用 `setNetworkDebuggingEnabled:YES`，不读写相关偏好键），旧共享 `NetworkMonitoring` 键也不再读取。FLEX 自身功能与宿主网络行为不因插件被额外拦截或禁用。

  **首页排序、准入展示与首帧**：首页顺序是持久化的自定义顺序，不随 Updated / 异步刷新乱动；支持长按整行拖动，新 App 只追加末尾，纯排序不发 Darwin 热重载。首页展示为「有规则 ∪ 应用加载勾选」，`PatchesEnabled=NO` 只表示未启用、不从列表消失。滚轮 cell 在创建和 `willDisplayCell` 阶段就应用中心距离对应的缩放 / 透明度，避免首帧先大后小。智能识别中心不在后台线程遍历 UIView / CALayer、读取列表 delegate / dataSource 或对宿主对象执行 KVC，报告构建在主线程并延至 loading 首帧之后，避免 UIKit 竞态闪退。网络监控默认关闭且忽略旧自动开启值（见上）。

  **FLEX 符号冲突防护**：多个 App 曾出现主线程 `EXC_BAD_ACCESS / SIGBUS / KERN_PROTECTION_FAILURE`，栈顶是 `FLXWindowClass + 0`。根因是动态符号冲突：`FLXWindowClass` 为跨编译单元 `extern` 而声明成非 `static`，被导出进动态符号表；当 FLEX 已被其他 tweak 预先加载，`dlsym(RTLD_DEFAULT, "FLXWindowClass")` 会先命中本 dylib 自己的同名数据对象而非 libFLEX 的函数，把变量地址当函数指针调用即触发 NX 保护。修复是给 `FLXWindowClass` 加 `visibility("hidden")`，保留同 dylib 内跨编译单元链接但不导出，`dlsym` 只命中 libFLEX 真函数。

  **跨语言符号链接**：`.m`（C 链接）与 `.xm`（C++ 链接）跨编译单元引用自由函数时，声明与定义需要 `extern "C"` 包裹，否则名字修饰不一致导致 undefined symbols。已对 `FLEXingShowNotice` / `FLEXingShowConfirm`、`FLEXingSetPatchRulesActive`、`FLEXingFLEXUIDidBecomeAvailable`、`FLEXingInstallStatusBarEntryHooksOnce` 等跨语言引用统一处理，写法与 `FLEXingConfig.h` / `FLEXingAppConfig.h` 一致；`FLEXingProcessIdentity.h` 全是 `static inline`（不产生外部符号）。

  **采集页与诊断的几处修正**：采集页进度定时器用 `timerWithTimeInterval:`（不自动入 RunLoop）只手动加一次 CommonModes，避免 default 与滚动 tracking 下每周期触发两次让「已用时」走得飞快、20 秒上限提前命中。海报拦截 `shouldSuppressViewController` 装在 `UIViewController` 上、每次 present 都判，改用 `class_getName` 的 C 字符串做大小写不敏感子串匹配（类名是纯 ASCII），热路径零分配。启动诊断 trace 默认开启，写入各 App 容器供排查；管理 App「设置 → 数据与诊断 → 注入诊断」按每次冷启动显示启动结果（时间 / App / 是否成功 / 规则条数）。

  **注入范围、Hook 写法与越狱兼容**：`Tweak.xm` / `SpringBoard.xm` 的 `%hook` 全部收进 `%group`，`%ctor` 第一条语句判分享进程并直接返回，其余钩子只在通过准入门禁后由幂等的 `…HooksOnce` 函数 `%init`（重复 `%init` 会让 `%orig` 指向自身而无限递归），FLEX 延迟载入路径也走这些入口。WKWebView init 替换放在 `+initialize` 之后的 `armHooksIfAllowed`，进程范围（`.appex` / `PlugIns` / `.xpc` / 未授权 bundle）由 `Shared/FLEXingProcessIdentity.h` 统一判定，注入侧与管理侧共用语义。热重载与停机全部回主线程：规则重载后台只读盘 + 分类、主线程翻转钩子，`FLEXingPullPosterGuard` / `FLEXingPlaceholderHealer` / `FLEXingViewEngine` 的 stop / 还原钩子自动切主线程；钩子入口把原始 IMP 读进局部变量再调用，持久规则查表放进 `_lock`。注入进程绝不 read-modify-write 共享偏好：启动日志、元素选取消费、启动守卫状态都写本进程容器 `~/Library/Preferences/`（安全模式已取消，启动守卫只清理旧状态并记录 launchOnly 稳定点）。Hook 写法上，`OBJC_ASSOCIATION_ASSIGN` 裸挂视图改弱引用盒，`object_getIvar` 解引用改 KVC + `@try`，给类装方法先 `class_addMethod` 再替换、绝不改到父类，广告 SDK 预设校验用 `class_copyMethodList` 沿父链比对（不触发 `+initialize`），dyld 新镜像回调去抖 0.3 秒、挂起规则不设重试上限。越狱兼容上，`postinst` 优先 `uicache -p /Applications/FLEXingManager.app` 精确注册（失败才回退 `-a`），`lsd` / `SpringBoard` 用 SIGTERM 而非 `-9`，探测 `JBROOT`、每步失败原因打到 stderr；`Makefile` 打包前核对 `control` 的 `Architecture` 与 scheme 一致。

  **准入判据与 F6 护栏**：补丁只走 `Applications` 条目；历史 Force Open 勾选写入的 `Enabled` 仍走兜底准入。trace 的 `settings` 带 `admitReason=`（`granted:PatchesEnabled` / `denied:Enabled=NO` …），首页只列已准入的 App。F6 自愈在冷启动与热重载两条路径都改成有启用规则才启动、规则清空即 stop 并还原尺寸钩子，模块内部还有自己的规则闸（`_bundleHasEnabledRules`，启动时判一次、每 3s 复查）。判据上，加载中豁免（子树有 `UIActivityIndicatorView` / `UIRefreshControl`、正在运行的图层动画、或类名带 skeleton/shimmer/loading/placeholder 的行）一律放行 —— 这类「整行看不到内容」是内容还没到，收掉它会让分页阈值与插入记账错位；单容器坍陷上限 12 行；表格空更新在拖动 / 惯性期延后到停稳后重试，避免搅乱 UIKit 批量更新事务。诊断新增 `ruleGate`（`passed` / `stops`）与 `guards`（`loadingSkips` / `rowLimitHits` / `maxConfirmedRowsPerContainer`）。

  **统一停机与恢复路径**：撤销授权、全部卸载两条路径共用一份 `_teardownAllModules` 清单（卸 L1/L2/L3、关网络层、停自愈 / 兜底隐藏 / 数据层过滤 / 海报拦截 / 命中统计、清 onViewAppear 队列）。视图层只做 `hidden`、被藏出来的高度只有 F6 会收，两者同门槛启动、同门槛停止、模块内部各有规则闸（`FLEXingRuleStore hasEnabledRulesForBundle:` 统一口径）。F6 的 stop / 卸载后要把收掉的行「长回去」，统一走 `_requestInvalidate:`（保证主线程 + 容器在窗口上，表格空更新滚动中延后 + `@try`），不从后台串行队列直接 `beginUpdates/endUpdates`／`invalidateLayout`。网页广告钩子的进程范围加闸：`.appex` / `PlugIns` / `Extensions` / `.xpc` / 未授权 bundle 一概不装。`flexpatchRulesActive` 按「授权 + 确有启用规则」两条件计算，并通过 weak 回调 `FLEXingSetPatchRulesActive(BOOL)` 在热重载 / 卸载时同步翻转。

  **整页广告位（结构性留白）**：小说翻页时某些页夹的全屏广告即使隐藏仍整页空白 —— 根源是广告独占一「页」，页槽位由 `pageDataSource` 决定，视图层 `hidden` 与 F6 的 cell 行高坍陷都碰不到它。分析包顶层 `fullPageAdSlots` 标出页容器 / 滚动容器 / 铺满整页的广告覆盖视图 / `bodyContainerCount` / `f6Applicable:false` / `remedy`，规则检查把落在整页广告位上的隐藏判为 `blank`。边界：插件不改 `contentOffset` 做自动跳页（翻页器有进度记账，强改偏移可能跳章或来回弹），真正解法是数据层把该页从页序列剔除；插件不提供通用整页跳过能力。另修了 FLEX `FLEXTabList` 转场中把 nil 快照塞进 `NSMutableArray` 导致的 `SIGABRT`（`flex-snapshot-nil-fix.patch` 给预览图与 tab 列表加双保险），采集页「一句话描述」的多行 `UITextView` 加了「完成」工具条、点空白 / 拖动收键盘、键盘高度补进 `contentInset`。

  **不做通用整页跳过（铁律）**：判断「这一页是广告页」只能靠 App 私有方法名 / getter 词表 / 广告类名猜（F6 能通用是因为它完全不认广告、不认 App，只判 UIKit 结构），整页广告两轮实测都没修好。更严重的是后台串行队列遍历 `objc_getClassList` 并逐类调 `class_getInstanceMethod` 会触发 `resolveInstanceMethod:` / `+initialize`，导致启动期 `EXC_BAD_ACCESS` 与 `dispatch_once` 互等的 watchdog 超时；该模块已彻底删除，只保留纯采集、无 hook 的 `fullPageAdSlots` 诊断及其「结构性留白」结论。**铁律**：后台线程绝不对全类表调 `class_getInstanceMethod`；安全替代是 `objc_getClassList` 只取类指针 + 字符串过滤 + `class_copyMethodList` 比对方法名。可行的只有两条不通用方向：针对具体 App 的页序列做定向数据层剔除，或停用「隐藏该整页广告视图」的规则让广告正常渲染（拿不掉页槽位时，显示广告至少比翻到整页空白好）；插件不自动停用或改写任何旧规则。

  **显式准入（规则侧 opt-in）**：`FLEXingIsPatchesEnabled` 对 `Applications` 里没有条目的 bundle 不再默认返回 `YES` —— 否则每个被注入的 UIKit 进程都会跑完整规则安装链（后台全类表扫描、hook、通知监听），哪怕用户从没勾选过它、也没有任何规则，这正是崩溃能波及多个 App 的根本放大器。`FLEXingIsBundleAdmittedForPatches` 的判据：`Applications` 无条目 = 拒绝 → 显式 `PatchesEnabled` 优先 → 否则看应用加载勾选 `Enabled` → 都没有则拒绝。`%ctor` 的 `currentBundleAllowsPatches`、`installForCurrentBundle`、`_performReloadRules`、`_flushOnViewAppearQueue`、`FLEXingPullPosterGuard` 五处统一改用它；未授权 App 在 `%ctor` 走 `skip.disabled` 直接 return，连 libFLEX 都不 dlopen。兼容上，管理 App 启动与首页刷新各做一次 `FLEXingRegisterBundlesForPatches` 迁移，把「有规则但 `Applications` 无条目」的 bundle 补登记为 `{Enabled:NO, AutoShow:NO, PatchesEnabled:YES}`（只补不覆盖、不改变 FLEX 面板行为），保证升级后旧规则不失效。勾选 = 用户显式授权；取消勾选会同时关掉 `PatchesEnabled`（无规则分支）彻底停用。首页右侧开关是「规则开关」，与应用加载页的 FLEX 面板开关是两回事。

- **下拉海报广告拦截**：下拉刷新越过阈值后弹出的全屏海报广告（虎扑推荐页 `HCADManager.HCPullPosterADV2ViewController`，自带「摇一摇」跳转）会被直接拦掉——刷新保留，广告不展示。两层拦截：类级把 `showFromViewWithSourceView:` 变成空实现，另有 `presentViewController:animated:completion:` 兜底，类还没加载也拦得住；拦下后调用广告自己的 `closeClosure`，让下拉头 / 刷新态正常复原。跟随「去广告 / Hook 规则」总开关，关掉补丁就不拦。
- **网页广告**：WKWebView DOM 坐标探测生成精确 CSS 选择器 + document-start UserScript / evaluate 双路径隐藏；**进程启动 3 秒内绝不调用 `evaluateJavaScript:`**（已验证的崩溃防护）。域名拦截动作与自定义域名设置入口已下线，只为兼容旧规则保留枚举与 API，不再注册任何拦截；详见 [网页广告](#网页广告)。
- **常见广告 SDK 一键预设**、按 App 归类规则与命中统计。

### AI 分析包

- FLEX 全局菜单【FlexPatch — 导出AI分析包】：导出**单个树形 JSON**，包含完整视图树、全部已加载类索引、关注类的完整方法与成员、ViewController 内部对象、规则规范 / 枚举 / 正反示例。
- **广告链路类会自动补全**：除关注类外，还会把关注类的**整个广告类族**（同一广告基类的全部样式子类：大图 / 竖图 / 图集 / 视频 / 各渠道变体）和关注类所在**广告模块的全部类**（自营广告 SDK 的 ViewModel / SectionController / Adapter / Presenter）一并以完整方法元数据导出，并在类索引里标 `inAdChain`。信息流广告换个素材类型就换一个视图子类，只导出「关注类」会看不到数据层、也无法覆盖同族样式。广告已被规则藏掉、页面上根本看不到广告视图时，还会按「模块广告密度」（模块内类名带广告语义的占比 ≥ 50%）自动挑出自营广告模块整体导出。
- 采集页只保留「关注目标 / 一句话描述 / 截图开关 / 脱敏开关」，分阶段采集、带进度 / 耗时 / 取消 / 超时，不联网、不上传。编辑描述时键盘上方有「完成」按钮，也可点空白 / 拖动收起；键盘高度会补进滚动区，底部导出按钮始终可滚动到。
- **schemaVersion 3：关系证据**（旧字段全部保留）。分析包不再只回答「页面上有什么」，还回答「广告数据从哪来、经过谁、在哪显示」：
  - `evidenceSummary` / `evidenceFusion`：由采集结果直接计数的证据概览，五个问题分开回答（是不是广告视图 / 广告数据模型 / 数据入口 / 显示位置 / 屏蔽是否误伤），`protectedNeighbors` 标出广告行相邻、必须保留的正常行，`recommendedNextCapture` 给出下一步该采什么。
  - `listStructures`：每个 `UITableView` / `UICollectionView` 的 dataSource / delegate / 宿主 VC / 分区行数，可见 Cell 的 indexPath、reuseIdentifier、绑定模型；视图树 Cell 节点带 `listCell`。
  - `dataFlow`：数据出口事件（首次出现 / 数量变化 / 新增对象及下标）、数组快照、过滤前后数量、Cell↔Model 绑定、对象关系（`relationKind` 区分 declaredReference / runtimeObservedReference / viewBinding / dataFlowEdge）。
  - `lifecycle`：与「基线快照」或上一次导出的差异（新增 / 消失的类、列表行数、Cell 换位）。`controlChains`：列表链是否真的被调用 + UIControl target/action。`ruleEffects`：规则命中、对列表 Cell 做视图层隐藏的规则警告、误伤嫌疑行、F6 放行原因、配置改写逐路径审计。
  - 详细类改为**分类别配额**（focus → 列表数据层 → 视图引用 → 广告链路 → 外部情报 → 其余），`coverage.classQuota` 记录每类请求 / 收录 / 丢弃。
- 采集页新增两个**多阶段采集**按钮（不是采集字段，不改变 intent）：「记录生命周期基线」（广告出现前点一次）与「列表运行时观察 30 秒」（对当前可见列表的 dataSource / delegate 装只读钩子，记录 indexPath → Cell → 模型、行数变化与点击，到期经 `FLEXingHookRegistry` 自动摘除）。
- `fullPageAdSlots` 会自动标出「广告独占翻页器一页」的结构（小说 / 漫画 / 图集常见）：给出页容器、滚动容器、铺满整页的广告覆盖视图与 `bodyContainerCount`，并注明 `f6Applicable:false`。这类结构隐藏广告后必然整页空白，视图层动作无效，别再堆隐藏 / 归零规则。
- 规则回导与 `FLEXingRules-*.json` 同构（顶层数组、数值枚举、schema=1）；导入时校验类 / 方法 / typeEncoding / 视图树节点，规则默认禁用、高风险动作逐条二次确认；详见 [AI 分析包与规则回导](#ai-分析包与规则回导)。

### 诊断与稳定性

- **注入诊断（每次冷启动的启动结果）**：`%ctor` 在启动链各退出点写 trace，trace 落在各 App 自己的沙盒容器（`Library/Preferences`，兜底容器 `tmp`）。管理 App「设置 → 数据与诊断 → 注入诊断」把每个 App 的每次冷启动汇总成一行结果：单行排版——**时间（精确到秒）· App 名 · 注入状态 · 成功数/总数**同一排紧挨排布（如 `14:05:32 高德地图 注入成功 3/3`；成功数加粗着色：全部装上为绿、有未装上为橙，`/总数` 为次要灰；跳过类显示 `已跳过 未授权` / `已跳过 未启用` 等精简状态；空间不足时优先截断状态尾部、保住 App 名），顶部是今日概览（注入成功 / 跳过 / 中断），按天分组、全局按时间倒序；**已跳过默认折叠**（可一键展开）。点开一行看本次启动的 L1 成功 / 未装上、L2-L3 注册、规则总数以及按耗时排列的启动步骤（`ctor.reached` → `guard.process` → `settings` → `install.rules.loaded` → `install.l1.done` → `install.view.done` → `launch.summary` → `launch.result` → `install.stable`）。写入侧除旧 `launch.summary` 中文结论（原样保留以兼容旧日志）外，追加机器可读的 `launch.result` 行（`launch=<id> status=ok rules=3 l1_ok=2 l1_fail=0 l2l3=1 adskip=0`），并用同一条 `launch=<id>` 在 `ctor.reached` 里给本次启动打标；读侧优先用 `launch.result`，没有时回退解析旧 `launch.summary`；日志裁剪按记录条数封顶：单文件超过 **400 行**或 **256KB** 触发裁剪，按整行边界保留最近 **300 行**（留 100 行余量避免频繁重写）并在文件开头写 `trace.trimmed droppedLines= keptLines= droppedBytes= keptBytes=` 标记（读侧跳过标记行，不混进启动步骤）。仅开「开屏处理（备用跳过）」的 App 判为 `注入成功 · 仅开屏备用跳过`，不再误显示「未授权」。页尾「排查」页只给结构化摘要：概览（启动记录数 / trace 文件数与总大小）、精简路径自检（存在/可写/可新建，不再输出不存在的读错误）、按修改时间倒序的 trace 文件清单、最近 3 个文件末尾 30 行原始日志（其余省略并指路）。记录启动 trace 恒开（2.3.62 起不再有总开关，也不再读取历史偏好里的 `FLEXingDiagnosticsEnabled` 旧值，旧版关过也会恢复写入）。
- **路径诊断**：查看规则 / 偏好文件的实际落盘路径、容器规则文件自检、从目标 App 容器导入规则、清理或重建诊断文件。
- trace、规则、学习坐标都由注入进程写**本进程容器** `Library/Preferences/`，管理 App 扫描全部容器读取；不会 read-modify-write 共享 plist 覆盖管理 App 刚写的配置。
- 启动窗口统一使用 `FLEXingProcessElapsedSinceLaunch()`（`mach_absolute_time` + constructor 基准），不使用 `NSProcessInfo.systemUptime`（设备开机时长）。
- **方法候选规则联动**：智能识别中心的「全部方法候选」与首页方法候选同源同序，按当前 App 的规则去重键显示「✅已添加 / ⚠️已停用」，规则热重载后自动同步；概览已移除 14 维评分明细展开区，「列表与数据证据」分区也已移除。
- **控制链线索只读**：智能识别中心的广告控制链以只读方式枚举 UIControl 的 target/action，只有识别到候选时才显示该分区；候选需二次确认才进入规则编辑器，不执行 action、不模拟点击、不自动落规则，实际屏蔽由用户在规则编辑器确认目标、范围和动作。

### 独立管理 App「FLEXing」

固定四页：**首页 / 测试台 / 导入导出 / 设置**，规则导入导出只在第三页。

- **首页**：运行状态（已授权 App、已启用方法规则、已启用网络规则）、已添加应用列表（真实图标、名称、总开关），右上角「+」进入应用选择/搜索。
- **应用设置**：FLEX 状态、自动打开 FLEX、Hook 引擎策略、FLEX UI 加载时机、单 App 备用跳过开关（开启即自动学习位置，关闭即清除）、单 App 列表占位自愈开关、该应用全部规则、备注；右上角「+」直接启动目标 App。这两个开关没有全局总开关。
- **测试台**：顶部 App 图标滚轮只列出有规则的 App，首次进入停在最后一条规则所属的 App；**正中间的图标才是选中项**，App 多时首尾相接循环滚动，少时整组居中对称平铺；再点一次已选中的图标直接启动该 App。此后按**规则内容指纹**实时感知「哪个 App 的规则刚变过」并自动切过去（无论变动来自本页、应用设置页、导入还是目标 App 内新建），概况行会说明「已自动切到本 App」几秒；搜索中 / 多选编辑中不抢焦点。滚轮下方有可收起的 FLEX 快速开关（与首页的 FLEX 状态共用配置）。下方的规则列表只显示该 App 的规则，默认展开；导航栏搜索框常驻且只在当前选中 App 的规则内检索，切换 App 会清空关键词——**当前 App 0 命中但其它 App 有命中时**，空态会直接列出那些 App，点一行就切过去且保留当前关键词。每个 App 分组头右侧的「…」菜单可**收纳该组 / 倒序显示规则 / 删除该 App 未置顶规则（保留置顶规则）**：倒序时非置顶规则按添加倒序排列（最新加的排最前，置顶仍固定最上），带勾选态且自动记忆，下次进入沿用。左滑规则可**创建副本或删除**，置顶也在左滑菜单里（置顶行浅橙底），长按复制规则 JSON。多选沿用 iOS 原生交互（两指拖动 / 编辑态沿勾选框滑选）。
- **导入导出**：页面顶部是「订阅管理」与「智能扩展包」入口（扩展包支持总开关、按 App 覆盖、越狱模板绑定、导出与卸载，详见 [智能扩展包](#智能扩展包fxpack)），下方用「方法规则 / 网络规则」分段控件分页：方法规则分页可从剪贴板 / 文件（支持 `.json.gz`，自动解压）/ Flex3 补丁 plist / 目标 App 沙盒 / **分享收件箱**导入，导出为文件或复制 JSON 到剪贴板；网络规则分页含网络规则管理、匹配测试与网络规则 / 订阅的剪贴板 / 文件导入导出。导出统一为紧凑 JSON（省略与缺省值相同的字段、不缩进，读回值不变，约为完整字段 + 缩进的一半），导出范围选择页可开启 gzip 压缩输出 `.json.gz`（体积约 1/10，导入时按文件头自动解压）；导出后可走系统分享面板或「存储到文件」，见 [分享](#分享share-extension-与三通道导出)。
- **设置**：默认规则（Hook 引擎、FLEX UI 加载时机）、应用列表、数据与诊断（本地规则 / 偏好文件路径、**规则检查（含自动清理）**、**注入诊断（每次冷启动的启动结果与规则条数）**）、关于（版本、使用说明）。启动广告备用跳过 / 列表占位自愈不再有全局总开关，只在单 App 设置里开关；广告类族记忆不再有单独分区与入口（公共资料库自动积累）。

---

## 注入侧入口地图

| 入口 | 位置 | 用途 |
| --- | --- | --- |
| `FlexPatch 规则` | FLEX → Globals | 当前 App 的规则编辑器 |
| `FlexPatch — 导出AI分析包` | FLEX → Globals（与规则入口并列） | 导出分析树 / 导入 AI 规则 |
| `FlexPatch — 识别诊断` | FLEX → Globals | 几 KB 的判定证据（漏判排查） |
| `FlexPatch — 规则检查` | FLEX → Globals | 看每条规则命中后广告是否真的消失 |
| `ads` | FLEX 底部工具栏（views 之后） | 全局广告探索 |
| `net` | FLEX 底部工具栏（ads 之后） | 网络监控：当前 App 的实时网络活动、命中状态、搜索与多选批量拦截 / 允许 / 复制、一键添加拦截 / 允许规则 |
| 智能识别中心 | 选中元素后 | 概览 / 元素地图 / 广告控制链（仅有识别结果时显示） / 方法候选（含规则联动） / 全局类 / 广告 SDK 一站式识别（另有 45 秒深度行为观察；列表与数据证据分区已移除） |
| 启动广告备用跳过 | 探索页右上 / 单 App 设置 | 无需手动操作，冷启动自动生效 |

---

## 规则引擎

| 层级 | 作用对象 | 常用动作 |
| --- | --- | --- |
| L1 | Objective-C 方法 | 跳过方法、覆盖返回值、修改参数、先调用原实现再覆盖、数组广告过滤、自动清扫广告子视图、持久隐藏、WKWebView CSS 隐藏（虚拟类 `FLEXingWebAdHider`） |
| L2 | UIView | 隐藏、透明、禁用交互、从视图树移除、倒计时归零、触发原生跳过控件、坍陷 `contentView`（F5） |
| L3 | Auto Layout / frame / 行高 | 约束归零、frame 归零、列表行高归零（**旧版，仅兼容保留**） |

L1 规则需要填写类名、selector、是否类方法，以及返回值类型（BOOL / 整数 / 小数 / 字符串 / 对象 / nil）。带条件的规则在不满足条件时会走原实现，适合「只处理某一种数据」的去广告场景。

### F6 完善后：动作还留着哪些

F6 接管的是「**已看不见的行，把行高收掉**」，它不负责隐藏视图、不删数据、不拦方法。所以只有**同样在争行高**的旧动作失去意义，其余照旧。判定口径统一放在 `FLEXingRuleModel.h` 的两个内联函数里（`FLEXingRuleActionIsSuperseded` / `FLEXingRuleActionAdvisory`），编辑器、规则检查、识别诊断包三处共用，不会出现一处说弃用、另一处还在推荐。

| 结论 | 动作 | 理由 |
| --- | --- | --- |
| **弃用，仅兼容旧规则** | `ReclaimFrame`（frame 归零） | 实现就是 `FLEXingCollapseSpaceForViewDepth` + `layoutIfNeeded`，与「隐藏元素」自带的占位回收**完全重复** |
| | `ReclaimConstraints`（约束归零） | F6 已在尺寸层收行高；它还会改 App 自己的约束并同步布局，对可复用 cell 风险更高 |
| | `ReclaimRowHeight`（行高归零） | 配对的 L1 规则与 F6 的 `tableView:heightForRowAtIndexPath:` **抢同一个方法**，会互相覆盖 IMP；且它把所有行返回 0，F6 只收已确认空白行 |
| | `BlockAdHosts`（域名拦截） | 本就下线，installer 恒传空名单 + NO |
| **保留，但有限定** | `PersistentHidden`（隐藏抗复用） | F6 不隐藏视图，抗复用仍需要；**绝不能装在可复用 Cell 类上**（类级钩子每帧写 hidden，复用到普通行会整行消失） |
| | `CollapseAdCell`（F5） | 只对 `UITableView` 有效；`UICollectionView` / IGListKit 由 layout 决定尺寸，结构性无效，交给 F6 |
| | `AlphaZero` | `alpha=0` 被 F6 判为内容不可见，现在会**连带收掉行高**，不再「保留占位」 |
| | `Skip`（跳过原实现） | 只用于确认无副作用的广告专用方法；跳过 SDK 生命周期/析构方法会让状态机错乱并引发卡顿 |
| **保留，核心路径** | `Hidden` | 隐藏视图 + 顺带压掉非列表的专用槽位；列表行高交 F6 |
| | `FilterAdItems` / `SkipAdInsertion` / `AutoCleanAdSubviews` / `HideWebAd` | 数据层 / 清扫 / 网页 DOM，F6 完全不覆盖 |
| | `FinishCountdown` / `ActivateControl` / `InvokeAdFinish` / `DisableInteraction` / `RemoveFromSuperview` | 启动广告跳过、禁误触、摘视图，职责不重叠 |
| | `ReturnValue` / `SetArgument` / `CallOrigThenOverride` | 方法层基础能力 |

**兼容第一**：插件不会自动停用、改写或删除任何旧规则；规则检查页给这些行标「⚠ 旧动作」，点开有取舍建议，识别诊断包的 `modules.ruleAudit.supersededActions` 会逐条列出。想清理就自己停用/删除。

> `FLEXingRuleActionBlockAdHosts`（域名拦截）与自定义域名名单入口已下线：installer 每次都传空名单 + NO，保留 API 只为兼容旧规则 / 旧配置。**不要再向用户承诺域名拦截可用。**

---

## 全局广告探索

入口固定为 FLEX 底部工具栏 `ads` → `FLEXingRuleBridge` → `FLEXingGlobalAdScoutController`。

- **三块分区**：视图控制点 / 全局方法·数据控制点 / 潜在广告类（静态类名候选，默认不勾选、不参与顶部「全选清单」）。滚动到「潜在广告类」分区时左下角出现「全选潜在广告类」按钮，只勾本区尚未添加规则的候选，已有规则的类跳过；再点一次可取消本区全选。
- **14 维组权重评分**（`Patches/FLEXingAdEvidenceModel.h/.m`）：类名与 SDK 指纹、祖先链、内部元素配方、标准广告位尺寸、窗口层级、子树形态、兄弟复现、页面切换 / 生命周期时序、跨页面复现、文本、交互反射、采纳率历史，加 D14 保护闸门。分档阈值统一为 `FLEXingAdScoreThresholdSuspect/KeyPoint/Recommend` = **30 / 60 / 80**；业务正向词钳制 ≤40、保护名单精确类钳制 ≤15。
- **深度扫描**：右上角手动开启 45 秒有界观察窗（0.5 秒采样），采集宿主 VC 切换、生灭重载、倒计时递减、自动消失；关闭页面 / 手势下滑 / 点「停止观察」立即掐断，不常驻、不 swizzle。未覆盖 ≥2 个宿主页面时整组记「未采集」，绝不反向扣分。
- **防误杀**：宽内容宿主 / 通用容器 / 混合容器不进清单、不生成类级规则，改为下钻到最浅的广告子视图锚点重新打分；Cell 内锚点强制走 F5 折叠 `contentView`。共用 Cell 类不生成类级规则。
- **清单准入**：只收 ≥80（Recommend）、非冲突、非 Temporary / DataLayerOnly 的高置信项，默认全勾选；观察 / 可疑 / 冲突项不进清单。点「清扫选中」即时处理并落盘为按 bundleID 隔离的持久规则，备注 `[全局广告探索]`、名称前缀 `全局广告清扫 ·`。**撤销能力已移除**，需要回退请到管理 App 删除对应规则。
- **三类候选分区**（最后一个分区，只读、不参与全选 / 清扫）：视图 / 数据 / 配置分别计算置信度，14 维评分只用于视图类。数据类来自数据出口事件与快照、列表运行时观察的疑似广告行、可见 Cell 绑定的「像广告」模型（`isAd` 等字段为真或类名带广告语义）；配置类逐路径列出广告配置改写的原始值 / 改写值 / 命中次数，点一下即可按路径停用或恢复，做 A/B 验证。视图分组新增「类别」行，列表 Cell 组会提示优先改用数据层。
- 清扫采纳与删除规则会写入独立的 `outcome-history.json`（注入侧只写本进程容器，管理 App 扫容器合并），同一指纹样本 ≥2 次才参与后续评分。

---

## 启动广告备用跳过与位置记忆

- 开关 `AdSkipFallbackEnabled` 只保留 `Applications[bundleID]` 级（不再有 root 总开关；未设置时按外部情报库的开屏条目决定默认值），且不改落盘规则动作（启动 / 插屏仍是 `PersistentHidden`）。入口：探索页右上角「备用跳过」、单 App 设置「Hook 与加载」。只开此开关而关掉 FLEX / 规则时，`%ctor` 也会单独调度 installer，不加载 FLEX UI、不装规则。
- 冷启动 10 秒内：UILabel / UIButton 文字 setter 与 UIView `didMoveToWindow` 事件钩子（`method_setImplementation`，延迟到下一 runloop 等视图入窗）即时触发，另有每 0.3 秒一次的有界扫描兜底；文本采集覆盖 UIKit 属性、自定义组件 KVC、`CATextLayer.string`、accessibility 文案四条通道。触发手段包括合成触摸、WKWebView JS、Vision OCR（dlopen）、IOKit HID，均带进程内次数上限。
- 命中后进入 pending 验证：下一轮复核锚点是否真的消失，确认成功才收尾并换族重试，打偏一次不会永久停掉后续识别。**WKWebView 启动 3 秒内绝不 `evaluateJavaScript:`**，这段窗口靠 OCR + HID 覆盖。
- **自动学习 + 自动纠错**：开关打开期间每次验证成功都把坐标追加进历史（`hist`，归一化坐标 + 屏幕尺寸 + 方向，最多 12 个点），打偏坐标永不固化。下次冷启动按历史决定怎么走：位置几乎不变 → 记忆与识别交替（`mf` 连续 3 次记忆后强制 1 次纯识别核对）；位置隔几次变一次 → 在历史里找 2~4 的周期并预测下一点；找不到规律 → 只用识别，不按记忆盲点。识别通道始终全程兜底，新坐标自动追加，位置变化可自愈。每次抢跑会依次校验主点位 + 最近 2 个不重复的历史点位（多点位记忆，换开屏模板时也能命中）。
- 关闭这个 App 的开关会自动清除它已学习的位置（`FLEXingClearAdSkipLearnedPoint` 逐个容器文件删除该 bundle 的键），不再需要手动「清除已学习的位置」入口。诊断页 `adskip.learned.*` trace 可核对 decide / probe / unstable / tap / save / miss。
- **自研广告 SDK 开屏的跳过入口（2.3.51）**：七猫（`com.yueyou.cyreader`）开屏走自研 `QMAd`（`QMAd.YYSplashWindow` / `QMAd.YYSplashRootVC` / `QMAd.YYSkipTimerView`），跳过入口是 `QMAd.YYSkipTimerView - tapSkip`（0 参 void），而旧关闭方法白名单只有 `closeAd/skipAd` 一套命名，`tapSkip` 与 `JADSplashView - removeSplashView` 都命中不了，导致关闭方法通道完全失效。现在白名单补齐 `tapSkip / tapToSkip / skipTap / removeSplashView / skipSplashView / dismissSplashView / closeAdView / removeAdView / closeIconTap`，并沿父类链最多 4 层查找继承来的关闭方法；候选表对广告类名里带 skip / close 的视图（`QMAd.YYSkipTimerView` / `QMAd.YYAdCloseView` / `QMAd.CloseIconView`）不设 30 个候选上限。S1 评分在拥有者类本身命中开屏命名时也认可 `close/dismiss/finish/skip/remove/hide/end` 结束词（不再要求 selector 里也带 splash/ad）；S2 定时器 target 白名单加入 `*skiptimer* / *skipbutton* / *adclose* / *closeicon* / *splashbutton*`，action 白名单加入 `skip / count`，可快进 `tapSkip` 类倒计时定时器；S0 增加 `QMAdSDK.QMSplashAd / QMAd.YYQMSplashAd / QXMAdSDK.QMSplashAd / QMAd.YYSplashAdLoader / QMAd.YYSplashVirtuallyAdLoader / QXMAdSDK.QXMAdLoader / QMAppAd.YYAdLaunchBridge` 的 `loadAd / loadAdData / loadSplashAd` 探测（类或方法不存在自动跳过）。
- **OCR 像素兜底真正生效（2.3.52）**：七猫冷启动固定有两个 `UITextEffectsWindow`（层级高于 Normal），旧扫描把系统浮层窗口当提升层级广告窗口跑完三阶段，OCR 的 5 次进程内预算每轮被空烧 2 次，开屏出来时已经没 OCR 了；现在 `TrySkipVisibleLaunchAd` 跳过 `FLEXingScoutIsSystemOverlayWindow`（TextEffects / Keyboard / StatusBar / Shim / FLEX）。OCR 命中后的坐标此前被丢弃（把 `hitTest` 视图交给统一触发链，合成触摸与 HID 都落在 hitView 中心，自绘开屏的 hitView 是整屏画布，等于点在广告画面中央）；现在新增按坐标触发链 `FLEXingScoutRunSkipTriggerChainAtPoint`：命中点下可交互控件 target → 按 OCR 坐标合成触摸 → 关闭方法 → 按 OCR 坐标投 HID，学习点位也改记 OCR 文字坐标而不是 hitView 中心。阶段 3 门禁补上 `hasFullScreenAdOverlay`（主窗口铺满整屏的开屏容器没有可读文案时此前进不了 OCR），截图改 `afterScreenUpdates:YES`，OCR 上限 8 次并新增 `adskip.ocr.run` 诊断 trace。
- **消除备用跳过的时快时慢 / 偶发失效（2.3.53）**：`HasLaunchAdContext` 与位置记忆抢跑此前都没有跳过系统浮层窗口，`UITextEffectsWindow` 层级高于 Normal 且常驻全屏，导致「有开屏广告上下文」整个进程恒为 YES；一旦学习过坐标，0.12 秒抢跑会拿学习点打到系统浮层或首页右上角控件（`corner` 几何判定会把首页搜索 / 会员图标也当成跳过小按钮），抢跑失败/误点会占用 pending 轮次甚至把 watcher 提前确认收尾。现在两处都跳过 `FLEXingScoutIsSystemOverlayWindow`，且抢跑除跳过文案外还要求所在窗口是提升层级/广告类窗口，或命中视图（含 4 层父链）是广告/开屏类；`ValidatePendingSkip` 的 S3 判据补「铺满窗口 ≥70% 的广告/开屏类容器仍可见 → 开屏仍在」，避免锚点恰好是倒计时会重建的临时标签时被误判广告已消失而提前 disarm（下一次启动又正常的间歇性）。OCR 改为 0.5 秒间隔 + 窗口内 12 次上限，不再在开屏空白帧阶段把次数烧光导致稍后出现跳过文案时无 OCR 可用。
- **按识别结果排优先级 + 多点位/策略记忆 + 扩大 OCR 配额（2.3.54）**：触发顺序改为由识别结果决定——① 位置记忆（多点位校验后抢跑）；② 找到明确跳过 / 关闭组件 → 直接点（手势 target / 合成触摸 / 白名单关闭方法 / HID），不再让结束信号层在前 4 轮无条件抢先空转；③ 没点到组件时按「是否识别到倒计时 + 上次成功通道记忆」排结束信号层与 OCR 的先后；④ 跳过计时（S2）只统计真正让倒计时递减的 fire，打空不再虚报成功拖慢后续轮次。位置记忆除最新 / 周期预测点外，额外校验最近 2 个不重复历史点位，抢跑上限 2→3 次；成功通道写入 `ch` 作为下次的策略提示。OCR 配额从 12 次/0.5 秒间隔提升到 30 次/0.12 秒间隔（≈每个 0.3 秒轮次都允许 OCR）。
- **修复备用跳过的「频闪」与「5 秒倒计时后自动进入」（2.3.55）**：七猫每次冷启动竞价到的开屏模板不同（自研 QMSplashView / 第三方聚合 / 倒计时圆环），旧实现有三处会把成功拖成失败或把跳过打成闪烁：① `FLEXingScoutTriggerSkipTarget` 对 `UIControl` 同时 `sendActions` 又直接投 `touchesEnded`，手势分支也补投合成触摸——跳过被触发两次，第一次已开始退场、第二次落在退场动画/底层页面上，就是「广告频闪后进入」；② 触发后下一轮（0.3s 后）不等动画落定就立刻换下一族（target→touch→close→HID）或再调 S1/S2，退场动画被反复打断；现在加 0.45 秒效果等待期（扫描、事件钩子、S3 结束层统一遵守），退场期间不再叠加触发；③ 右上角跳过按钮只显示秒数（「5」/「5s」）没有「跳过/关闭」字样时，文本路径与 OCR 都不认；像素 OCR、候选排序与 `TryCloseAdObject` 都补上「广告上下文 + 右上角倒计时」判定。另外候选改为按「显式跳过文案 > 关闭文案 > 可交互角落按钮（含倒计时角标）> 广告类名关闭方法」排序，同分取面积更小者；整轮 6 次通道全失败过的锚点记入弱引用失败表，后续扫描换下一个候选（不再死磕排在前面的误判容器），全失败后再清空重来；阶段 2b 只在「本次看到可读倒计时且上次不是靠 OCR 成功」时让结束层优先，其余情况先 OCR；事件钩子增加开屏上下文校验（非提升层级/广告/开屏窗口、无广告祖先链且无广告上下文的「跳过」不触发）。诊断 trace 新增 `adskip.ocr.text ... cornerCountdown=`、`adskip.skiptext score=`、`adskip.failed.reset`。
- **兜底链路重构：让 OCR 与坐标记忆抢跑真正跑得起来（2.3.80）**：用户反馈 2.3.79 实测仍无效、且原本能跳的 UBiX 开屏也没用了，并质疑「不是有 OCR + 坐标记忆抢跑兜底吗」。新分析包 `FLEXingAIAnalysis-com.yueyou.cyreader-20261219-2127.json` 抓到的是 **UBiX 广告显示时**（928 节点 / 2 窗口 / 968 详细类）：`UBiXSplashAdView → UBiXSkipTextView (313,56,63,28) → UILabel("跳过 2")`，底部 `UILabel("UBIX广告")`；`UBiXSkipView` 实现 `touchesEnded:withEvent:`，`UBiXSplashAdView` 有 `callback_didSkip:`、`_createSkipViewWithStyle:duration:`，`QMAd.YYSplashWindow` 还 swizzle 了 `hitTest:withEvent:`。复核代码后确认**兜底是被系统性饿死，不是能力缺失**：① 直达通道在窗口循环最前，一登记 pending 就 `triggered=YES; break`，当轮 OCR / 组件 / HID 全不执行；效果等待期 0.32s 又大于 watcher 的 0.3s 轮间隔，下一轮开头直接 return，形成「每两轮才有一轮扫描」；② OCR 触发链与组件触发链**共用同一套通道族冷却与游标**，组件在广告正中打空一次后 OCR 拿到精确像素坐标也被判「本轮已试过」；③ `mayInject` 只认 `elevatedWindow || adClassWindow`，与总闸 / 直达通道的 `FLEXingScoutIsLaunchAdWindow` （含 splash 窗口类名与顶层开屏 VC）口径不一致，OCR / 组件 / HID / 结束信号层可能整窗被拒；④ 记忆抢跑返回 YES 时 watcher 整轮跳过 `FLEXingScoutTrySkipVisibleLaunchAd`，连开头的 pending 复核一起跳过，而确认又被 `FLEXingScoutSplashStillActive`（开屏窗口 / VC 常驻）拖住，`adskip.confirmed` 与 `FLEXingScoutPersistLearnedPoint` 迟迟不发生 → **学习坐标永不落盘**，下次冷启动 `FLEXingAdSkipLearnedPoint` 读不到记录，抢跑直接返回 NO；⑤ 两类模板共同的响应者错配：合成触摸把 `UITouch.view` 设成不可交互的文字标签（UILabel / GDTDLLabel），从它开始沿父链投递且 `withEvent:nil`，而真正实现 `touchesEnded:withEvent:` 的是 `UBiXSkipView` / `GDTDLRootView`，SDK 在回调里比对 touch.view / event 时不认这个外来 touch。修复：① `kFLEXingPendingGraceSeconds` 0.32→0.28（小于 0.3s 轮间隔），新增 `FLEXingScoutRunOCRFallbackPass` 放在窗口循环**之外**作为每轮独立兜底，不受直达通道 break / triggered 影响，自带独立节奏与仅 0.10s 同帧保护，OCR 进程内预算 30→60；② 通道族扩为 8 槽，组件族（0~3）与 OCR 坐标族（`ocr.*`，4~7）独立冷却、OCR 链固定顺序不再读写组件游标；③ `mayInject` 统一到 `FLEXingScoutIsLaunchAdWindow`，所有底层点击仍逐个过注入总闸；④ 新增 `FLEXingScoutValidateLaunchSkipPendingOnly`，记忆抢跑命中那一轮仍单独复核 pending，`validate` 增加 `contextConfirmedGone`（触发前见过广告文案、现在文案信号消失）跳过 S3 反复补信号，让确认与坐标落盘不再被常驻开屏窗口拖死；⑤ 新增 `FLEXingScoutTouchResponderAtPoint`，用 `class_copyMethodList` 从 hitTest 落点沿父链找第一个本类直接实现触摸回调的第三方视图，以它作为 `UITouch.view` 与投递起点，并给 UIView 父链传构造好的 `UIEvent`（此前恒 nil）；⑥ 诊断补 `adskip.touch.responder`、`adskip.fallback.*`、`adskip.validate.contextGone`，`adskip.scan.done` 增加 `inject=` / `ocrReady=`。全部改动不回退 2.3.74~2.3.79 的任何保护，不改写 / 不停用旧规则。
- **证据驱动修复优量汇 DL 模板开屏漏跳：自定义手势路径 + HID 成对点击（2.3.79）**：用户抓到广告**正在显示**时的分析包 `FLEXingAIAnalysis-com.yueyou.cyreader-20261219-2108.json`（927 视图节点 / 968 详细类 / 140 候选 selector），根因既不是「图层太高」也不是「窗口口径」，而是**所有点击通道都打不中 GDT DL 动态布局模板**。证据：广告在独立窗口 `QMAppAd.QMSplashWindow`（`accessibilityIdentifier=splash_ad`，继承 `QMAd.YYSplashWindow → UIWindow`）里，`GDTSplashDLView → GDTDLRootView → UIView → GDTDLLabel("跳过") / GDTDLLabel("2")` 全是自绘类；跳过区在右上角（绝对约 (330,88,30,27) 与 (368,88,10,27)），底部 `QMAd.YYAdLogoView` 的 `UILabel("优量汇广告")`；三条已有规则均 `enabled=false`、`hitsThisRun=0`，备用跳过是唯一手段。整棵树**没有 UIControl、没有 `GDTSplashSkipView`、没有 `UITapGestureRecognizer`、没有 tapSkip/skip/close 白名单方法**；唯一触摸入口是 `GDTDLRootView` 上的 `GDTSystemGestureRecognizer : UIGestureRecognizer`（只实现 touchesBegan/Moved/Ended/Cancelled），配合 `GDTCustomGestureRecognizerDelegate` 回调 `customGestureRecognizer:endedWithTouches:andEvent:` 分发 `GDTDLRootView -doAction:` 模板动作；`GDTSplashViewController` 的方法全是 `GDTfunction*` 混淆名，2.3.78 的 skip/close 词表、带 sender 入口与 S0 运行时发现（load/show/display/present/request/start）一个都命中不了。四道点击通道逐一对不上：① `FLEXingScoutSkipTarget` 沿父链拿到的是整屏 `GDTDLRootView`，`FLEXingScoutTriggerSkipTarget` 降级按 **target 中心**投合成触摸，一击落在广告画面正中而非右上角；② 合成触摸只沿 UIView 父链投 `touchesBegan:/touchesEnded:` 且 event=nil，**UIGestureRecognizer 根本收不到**，DL 手势的 delegate 回调永不发生；③ `_targets/_action` 手势通道只认 `UITapGestureRecognizer`，白名单关闭方法通道无匹配；④ HID 兜底只投一个 `touch=1` 的 digitizer 事件，只有「按下」没有「抬起」，`TouchUpInside`、手势结束回调、模板结束动作全不发生。修复：① 新增 `FLEXingScoutTriggerSkipTargetAtPoint`，触发链 target 族、OCR 坐标链与记忆抢跑统一使用**跳过文字的真实坐标**，不再用整屏画布中心；② 新增 `FLEXingScoutDeliverTouchesToCustomGestures` 与 `FLEXingScoutSyntheticEventForTouches`，合成触摸在 Began/Ended 两个相位把同一组 touches（含构造的 `UIEvent`）按真实顺序投给祖先链上的**第三方自定义 UIGestureRecognizer 子类**（排除系统手势与 `UITapGestureRecognizer`）；③ HID 补 `touch=0` 的抬手事件形成完整按下—抬起序列，trace 增加 `ended=`；④ `adskip.skiptext` 增加 `gest=`（父链自定义手势类名），新增 `adskip.dl.gesture` trace。所有新增投递仍受统一注入总闸、备用跳过武装窗口、通道族冷却与 `@try` 保护，**不回退** 2.3.74~2.3.78 的任何保护，不改写、不停用旧规则。
- **继续修复七猫优量汇开屏漏跳：统一口径 + 带参入口 + 运行时入口发现（2.3.78）**：2.3.77 实测依旧无效，复核后找到三处确定性的代码层缺口。① **口径不一致**：直达通道 `splashWindow` 认顶层开屏 VC（`launchVC`），而统一注入总闸 `FLEXingScoutIsLaunchAdWindow` 只认 `windowLevel` 与窗口类名；优量汇用「普通 `UIWindow` 类名 + Normal 层级 + `GDTSplashViewController` 等开屏 VC + 深视图树」的窗口，直达通道进得来，但其中每次方法调用、以及所有 target/touch/close/HID 通道都在最后一道总闸被 `adskip.guard.noSplash` 拒掉 —— 这正是「通道跑了却跳不过去」的直接原因。现在 `FLEXingScoutIsLaunchAdWindow` 补顶层 VC 开屏语义，与直达通道完全同口径；同时抽出 `FLEXingScoutIsDedicatedLaunchAdWindow`（只看 level / 窗口类名）专门决定是否放宽跳过词表，主窗口里 present 的开屏 VC 不因此重新允许 `>>` 弱符号，虎扑误点保护不回退；总闸的全放行分支也补上业务动作控件负面证据。② **只认零参**：`FLEXingScoutFindSdkSkipEntryMethod` / `FindZeroArgMethod` / `TryCloseAdObject` 一律要求零参，而第三方 SDK 的跳过 handler 普遍是 `-onSkipTapped:(id)sender` 这类带 1 个对象参数的方法，或挂在 `UITapGestureRecognizer` 的 target/action 上；新增 `FLEXingScoutFindSdkSenderEntryMethod`（mode 1，仅 1 个对象参数，启发式含 tap/click）、`FLEXingScoutInvokeSdkSkipEntry`（按真实签名调用，sender 传视图自身）与 `FLEXingScoutFireSkipGestureActions`（直接调 SDK 自己注册的手势 handler，绕开 `GDTAdViewClickWithAntiSpamChecker` 对合成 `UITouch` / `sendActions` 的校验，且不补投触摸避免频闪），接在跳过视图、包装对象 `InvokeWrapperEnd` 与角色视图识别上。③ **S0 固定方法名表全落空**：新增 `FLEXingLATInstallDiscoveredEntries`，用 `objc_getClassList` + `class_copyMethodList`（不碰 `class_getInstanceMethod`）在 `GDT*Splash*` / `*Preload*` 类上自动发现 load/show/display/present/request/start 语义的入口并装 kind=3，规模硬上限 40 类 / 每类 3 方法 / 共 24 hook，且在 0.4/1.2/2.5/4s 四个时点重新枚举以覆盖按需加载的动态 framework。④ 新增诊断 trace `adskip.direct.window`（窗口类名/level/splash/launchVC/adWindow/root/skipViews）与 `adskip.direct.methods`（每类跳过视图的真实方法清单含参数个数）、`launchterm.discover*` —— 后续漏跳可直接据 trace 定位，不再靠猜 selector。**不回退** 2.3.74 / 2.3.75 / 2.3.76 / 2.3.77，不改写、不停用任何旧规则。
- **修复七猫竞价到优量汇开屏时备用跳过失效（2.3.77）**：用户观察到「只要是优量汇（GDT）的广告就跳不过去」，怀疑图层太高无法触击。核对后**不是层级太高够不到**：窗口按 `windowLevel` 降序扫描，高层级窗口在注入总闸里本来就是全放行的独立开屏窗口。真正的缺口是开屏直达通道 `FLEXingScoutRunDirectSplashFunnel` 的 `splashWindow` 判据只看「窗口类名带广告/开屏语义 || 顶层 VC 类名带开屏语义 || 主窗口 ≤3 层浅探测」，**不看 windowLevel**；优量汇用普通 `UIWindow` 类名 + 很高的 `windowLevel` 承载开屏（GDT 侧有 `GDTSmartSplashWindowUtils` / `GDTSplashSkipView` / `GDTSplashViewController` / `GDTSplashAdPreloadManager`），窗口类名与 rootVC 都没有广告语义 → 直达通道直接 `return NO`，最可靠的「直接调 SDK 跳过/结束方法」路径完全不跑，只剩逻辑点击；而优量汇跳过视图是自绘 + 点击反作弊（`GDTAdViewClickWithAntiSpamChecker` / `GDTAdClickStateTracker`），`sendActions` / 合成 `UITouch` 常被判无效，HID 又只有 3 次进程内预算。另：S0 结束信号层此前只拦 `GDTSplashAd` 的 `loadAd*` 加载入口，聚合 App 预加载开屏（`GDTSplashAdPreloadManager`）后冷启动只调展示入口，广告照常出现。修复：① 直达通道与总闸 `FLEXingScoutIsLaunchAdWindow` 同口径，提升层级的独立窗口一律认作开屏窗口完整遍历；② 新增 `FLEXingScoutFindSdkSkipEntryMethod`，在已确认的开屏作用域内按方法名启发式补找第三方 SDK 的零参 skip / close / dismiss / end 入口（只走 `class_copyMethodList`，排除 setter / 生命周期 / 结构体返回），跳过角色视图、包装对象识别与 `InvokeWrapperEnd` 白名单同步泛化；③ S0 补 `GDTSplashAd / Imp / Mediator / PreloadManager / ViewController` 的 `showAd` / `showView` / `showSplashAd` / `loadSplash` 等展示与预加载入口，并支持 SDK 动态加载下的 4 次延迟重试安装（teardown 后不再装钩）；④ 已确认的开屏作用域内 HID 上限 3→6，主窗口整屏开屏容器子树内的 hitTest 落点不再额外要求自身跳过语义（虎扑主窗口无 overlay 仍被 `adskip.guard.noSplash` 拦死）。**不回退** 2.3.74 / 2.3.75 / 2.3.76 的任何保护，不改写、不停用旧规则。
- **举一反三：备用跳过不再「触击首页」误点业务按钮（2.3.76）**：虎扑 8.2.70 在 2.3.74/2.3.75 之后仍有一类残留 —— 开启备用跳过进入首页时会被合成触摸 / HID「触击首页」，并刚好点中「内容反馈」按钮弹出业务弹窗。根因是各注入通道（扫描组件、事件钩子、记忆抢跑、OCR 坐标、系统级 HID、WebView JS、直达通道、清扫即时动作）各自维护一套上下文启发式，只要有一条在主窗口漏过就会替用户点业务 UI；其中 `runComponents` 的 `score>=80` 分支不看 `mayInject`，主窗口没有整屏开屏容器时也会发起 target/touch/close/hid 触发链；`FLEXingScoutTextContainsAdSkipWord` 把 `>>` 当跳过词，首页信息流卡片右上的箭头 / 更多符号足以入选；HID / 合成触摸按坐标投递时命中测试还会把这一击交给坐标下的另一个业务控件。修复不再逐个通道打补丁，而是抽出**统一注入总闸** `FLEXingScoutInjectionScopeAllows`：① 独立开屏广告窗口（提升层级 / 广告类名窗口）按原有启发式全放开，七猫 `QMAppAd.QMSplashWindow` 不受影响；② 主窗口与首页共存时，必须存在「当前可见 + 位于最上层 + 铺满 ≥85% 整屏 + 带广告/开屏语义」的容器（≤3 层浅探测 + hitTest 落点校验），被点视图必须在该容器子树内，且不能是业务动作控件（反馈 / 举报 / 频道 / 分享 / 收藏 / 设置 / more… 文案与无障碍标签负面证据）；③ 点击类通道额外要求目标具备跳过语义（显式跳过词、广告类名带 skip/close、广告上下文中的关闭词 / × / 右上角可交互控件）。总闸接在**所有真正代点的底层函数**上：合成触摸、系统级 HID（按屏幕坐标 hitTest 复核实际落点）、统一触发链（scan./hook.）、OCR 坐标链、记忆抢跑、WebView JS（主窗口只注入开屏容器子树内的 WKWebView）、直达通道与清扫即时动作；拒绝记 `adskip.guard.noSplash / outside / business / semantics` 与 `adskip.learned.guard` trace。同时补齐两处判据：`runComponents` 组件通道要求 `mayInject`，主窗口候选与事件钩子 / 记忆抢跑不再认 `>>` 弱符号（独立广告窗口仍认），直达通道主窗口分支的 seeds 不再包含 window / rootVC / top 首页对象。**不改写、不停用任何旧规则**，2.3.74 的结构容器保护与 2.3.75 的开屏窗口放行均保留。
- **修复 2.3.74 误伤七猫开屏窗口隐藏规则（2.3.75）**：2.3.74 的结构容器保护把 `UIWindow` 也列进禁区，而七猫（`com.yueyou.cyreader` 8.11.20）开屏屏蔽靠的正是「隐藏 `QMAppAd.QMSplashWindow`」(action=4) 与「持久隐藏 `QMAppAd.QMSplashWindow`（仅此处）」(action=15) 两条规则 —— 该类继承 `QMAd.YYSplashWindow → UIWindow`，两条都被 `rule.guard.structural` 拒绝（分析包三条规则 `hitsThisRun=0`），开屏广告重新出现。现在把保护范围收窄到真正的病根「**主界面窗口里**的 VC 根视图 / UIKit 转场容器」：① `UIWindow` 自身一律放行（`window.hidden=YES` 让整窗退出 hitTest 链，不会留下吞触摸的隐形遮罩，是独立开屏窗口最干净的关闭手段）；② 视图所在窗口类名命中统一开屏判据 `FLEXingLaunchAdTerminatorClassLooksLaunch`（`QMAd.YYSplashWindow` / `QMAppAd.QMSplashWindow` 命中，`YYReader.YYAppWindow` / `HPNativeWebWindow` 不命中）时，窗口内部视图也不做结构保护 —— 主界面在另一个窗口，隐藏广告窗口里的任何一层都不会让主界面失去触摸。虎扑那条泛化 UIView 规则命中 `HPNativeWebWindow` 内 `HCClassicNavigationSortViewController` 根视图仍被拦，2.3.74 的修复不回退；规则生成端（RuleBridge / 全局清扫）共用 `+isProtectedInteractionContainer:` 同口径放行，用户可再次选中开屏窗口建规则。
- **修复开启「启动广告备用跳过」后个别 App 触控全部失效（2.3.74）**：根因是「备用跳过注入误触发 + 泛化 UIView 精准规则命中页面根视图」的连锁反应（虎扑 8.2.70 实测）。① 主窗口的「整屏开屏容器」判据原先只看尺寸与类名/文案，不看可见性与层级：首页里被规则藏掉的下拉海报 `HCADManager.HCPullPosterADView`（390×844、hidden=YES、y=-845）也能把主窗口判成「可注入」，于是首页右上角带 `UITapGestureRecognizer` 的频道按钮落在「跳过角落」几何里被当成跳过按钮点开，弹出「全部频道」面板；② 用户此前选中开屏容器存下的 L2 规则「隐藏 UIView（仅此处）」（`ancestorSignature=UITransitionView>HPNativeWebWindow`、`sameClassIndex=0`、`windowClass=HPNativeWebWindow`）的结构签名被之后弹出的 `HCClassicNavigationSortViewController` 根视图（同样是 `UITransitionView` 的第 0 个 `UIView` 子视图）复用，根视图被 `hidden=YES`，承载它的 `UITransitionView` 仍在窗口最上层参与 hitTest 并吞掉全部触摸 —— 画面停在首页但整页点不动，只有独立窗口的 FLEX 面板还能三指唤出。修复分两条防线（**不改写、不停用任何旧规则**）：① 规则运行时 `FLEXingViewEngine` 新增 `+isProtectedInteractionContainer:`，把 `UIViewController` 根视图与 UIKit 转场/容器（`UITransitionView` / `UIDropShadowView` / `UILayoutContainerView` / `UINavigationTransitionView` / `UIViewControllerWrapperView` / `UIWindow`）列为隐藏/透明/禁用交互/移除/持久隐藏的禁区，`_applyRuleCore` 拒绝并记 `rule.guard.structural` trace（异步动作入队后再核一次），类级 `layoutSubviews` 持久隐藏钩子同样拒绝；仅放行 `preciseTargeting=NO` 的类级持久隐藏（开屏宿主整页隐藏）。`FLEXingRuleBridge` 在快捷建规则 / 组合规则 / 批量建规则三个入口用同口径拦住并提示改选广告元素本身，`FLEXingGlobalAdScoutController` 的全局清扫不再为通用结构类生成泛化规则、锚点是结构容器时直接不落盘。② 备用跳过收紧注入范围：主窗口的开屏容器必须「可见 + hitTest 命中点在它子树内」，注入候选限定在该容器子树内（OCR 坐标同理，越界记 `adskip.ocr.outside`），直达通道的遍历根也从整窗改为容器本身；隐藏/透明子树不再贡献广告文本信号（首页被藏掉的「广告」角标此前让主窗口恒有 `windowAdSignal`），`HasLaunchAdContext` 同步跳过隐藏视图。
- **三点菜单恢复系统原生列表（2.3.73）**：2.3.71 起的自定义卡片菜单像弹窗、反而不如原来的系统菜单，现移除 `FLEXingActionMenu`，三点「…」恢复系统原生 `UIMenu`：字体 / 行高 / 图标由系统统一渲染，与系统菜单观感一致。仅做轻度优化：`…` 图标 18pt 半粗、各操作均为单行短标题避免截断、使用与功能匹配的 SF Symbol，操作项顺序不变；「停用无效规则（N）」仍仅在检测到重复规则或装不上（Hook 失败 / 方法不存在 / 签名不符等）时出现。2.3.72 的管理端设计 Token 与各页面风格统一保留。
- **管理端 UI 一致化：设计 Token + 三点菜单风格回正（2.3.72）**：新增 `FLEXingManager/FLEXingDesignSystem.h` 统一管理端色板 / 字体层级 / 圆角 / 遮罩 / 动效 Token（底色 systemGroupedBackground、卡片 secondarySystemGroupedBackground、弹窗 systemBackground；圆角 16 连续曲率；遮罩 0.45；面板 0.18s 淡入 + 1.03→1 缩放）；三点「…」菜单按提示面板 / 分享面板同一套语言重做：去掉彩色图标底座与大阴影弹跳，改为单色 SF Symbol（普通次要色 / 删除红 / 勾选蓝）+ 16pt 行标题 + 12pt 副标题 + 12pt 等宽数字角标（橙色 12% 底）+ 0.5pt 描边 + 轻微阴影（阴影 0.12），行高 44 / 54pt、圆角 16、遮罩 0.45、0.18s/0.16s 与其它面板一致；首页状态卡圆角 14→16 并统一指标字体；首页 / 测试台 / 单 App 设置 / 应用加载 / 数据 / 导入预览 / 导出 / 设置 / 使用说明 / 注入诊断 / AppDelegate 全部改用 Token（切换浅绿 0.15、浅红 0.12、浅橙 0.12 底色与分组头 13/12 字号统一）。
- **测试台「…」菜单改为精致卡片菜单（2.3.71）**：系统 UIMenu 的字体 / 行高 / 图标大小不可调，换成自定义卡片浮层（`FLEXingActionMenu`）：圆角 18 卡片 + 阴影、遮罩淡入与弹性缩放；标题区显示 App 图标 + 名称 + 「N 条规则 · 生效 M 条」；操作行统一 16pt 标题 + 12pt 副标题说明 + 30pt 着色圆角图标底座（15.5pt 符号，按操作着色：启用绿 / 关闭橙 / 定位紫 / 导出蓝 / 删除红）；「倒序」带勾选态、「停用无效规则」带右侧数字角标与动态明细副标题、分组间细分隔线；行高 46/56pt 自适应，内容超过屏幕高度时卡片内可滚动，点外部收起。菜单项顺序与功能不变，仍只在检测到重复 / 装不上时显示「停用无效规则」。
- **测试台「…」菜单直接停用无效规则（2.3.70）**：2.3.69 新增的「清理未成功规则」子页面取消，改为菜单项 **「停用无效规则（N）」**——不再是入口，而是直接生效的停用操作：仅在后端检测到重复规则或装不上（Hook 失败 / 方法不存在 / 签名不符等明确失败上报）时出现，点击后二次确认（显示「重复 X 条 · 装不上 Y 条」），确认即批量停用这两类规则；停用的规则保留在列表里可随时再启用，重启目标 App 后不再注入，界面按批量停用高亮与合并落盘刷新。`FLEXingRuleCleanupViewController` 与设置页残留的清理入口已删除。
- **清理入口移入测试台「…」菜单 + 清理页排版重做（2.3.69）**：① 移除 App 设置页里的「规则清理」分区行，入口改到**测试台**应用分组头右侧「…」菜单里的 **「清理未成功规则（N）」**；仅在后端检测到**重复规则**或**装不上**（Hook 失败 / 方法不存在 / 签名不符等明确失败上报）时才出现，N 为可清理条数；命中统计在后台加载完成后自动刷新各组菜单。② 清理页行样式统一为「圆角图标 + 15pt 标题 + 12pt 说明 + 右侧勾选圈」：图标 16pt 符号 / 28pt 底框按类别着色（重复橙、装不上红、等待中靛、无状态灰、待触发绿），标题单行优先、说明可换行，勾选圈 21pt，行高约 56pt 自适应；操作行带图标与副说明（停用蓝 / 删除红）。
- **清理默认勾选再收紧：只选重复 / 装不上（2.3.68）**：2.3.67 把「未装载」纳入默认勾选有问题——「未装载」实际是“没有任何安装状态”，目标 App 未启动过、或规则是上次启动后新增的，全部规则都会落到这一类，一进页面就默认全选。现在默认只勾选确定没有生效可能的两类：**重复规则**（同方法多条，多余副本永不生效）与**装不上**（有明确失败上报：方法不存在 / Hook 失败 / 签名不符等）。原「未装载」改名 **「无状态 / 未检测」** 且永不默认勾选（可能大量是有效规则）；「等待中」「已装载 · 待触发」同样默认不勾，需要时手动点选。设置页「可清理 N 条」同步只统计重复 + 装不上；概览摘要改为「默认勾选 N 条（重复 · 装不上）/ 默认不勾：无状态 · 等待中 · 已装载待触发」。
- **清理默认勾选收紧：只选没有生效可能的规则（2.3.67）**：清理页默认勾选改为只勾「重复规则」「装不上」「未装载」三类——这三类没有生效可能；「等待中」（类未加载 / 等页面出现 / 需重启 / 未校验）可能之后生效，「已装载 · 待触发」已装载成功，这两类**默认不勾选**（需要时可手动点选），避免把有效但暂未触发/尚未检测到的规则一并清掉。设置页「规则清理」行的「可清理 N 条」同步只统计这三类；概览摘要改为「默认勾选 N 条（重复 · 装不上 · 未装载）/ 默认不勾：等待中 · 已装载待触发」；分类名「未上报 / 待安装」改为「未装载」。
- **规则清理入口 + 重复规则识别（2.3.66）**：管理 App → 应用 → 选择 App → 「规则清理」新增「清理未成功规则」页（本地规则区上方）。① 按安装结果分类计数：**重复规则**（同一 L1 类 + selector + 是否类方法的多条记录引擎只装第一条，多出的副本永不生效；每组保留已安装的那条，没有则保留第一条）、**装不上**（方法不存在 / Hook 失败 / 签名不一致 / 签名不支持 等明确失败）、**等待中**（类未加载 / 等页面出现 / 需重启 / 未校验）、**未上报 / 待安装**（App 未运行过或未被当前 Hook 引擎装载）、**已装载 · 待触发**（不算失败）；点击分类行勾选，默认勾选前四类、已装载待触发默认不勾。② 底部「停用所选规则 / 删除所选规则」带数量与分类明细二次确认：停用只改 enabled 可随时恢复，删除为不可撤销（一次整表重写）；完成后回设置页自动刷新。③ 设置页「规则清理」行实时显示「可清理 N 条」，安装状态读取中不可点。
- **注入诊断列表排版优化：紧凑状态 + 成功数/总数（2.3.65）**：① 列表不再显示长文案「注入成功 · 规则 3 条」——规则进度改为「成功数/总数」（`rules - l1Fail` / `rules`），成功数 14pt semibold 着色（全部装上绿、有未装上橙），`/总数` 次要灰弱化；0 规则显示 `注入成功 暂无规则`，备用跳过显示 `备用跳过 未加载规则`，跳过类精简为 `已跳过 未授权 / 未启用 / 非 UI 进程 / 管理 App 自身`、`已暂停 安全模式`，长状态不再挤掉 App 名。② 行内布局从 UIStackView 改为 leading 链固定 8pt 间距（时间 → App → 状态）紧挨排布、行尾留弹性空白，修掉 App 名与状态被拉开、状态自动右移缩进不一致的问题；App 名压缩阻力（751）高于状态（750），空间不够时先截断状态尾部；三列基线对齐，行高约 45pt 自适应 Dynamic Type。
- **注入诊断列表单行排版 + 时间精确到秒（2.3.64）**：列表行由系统 subtitle 两行（`HH:mm App` / 结论）改为自定义单行 `FLEXingDiagSessionCell`——`14:05:32  高德地图  注入成功 · 规则 3 条` 同排展示；时间用等宽数字（13pt，次要色，固定不压缩），App 名半粗体（16pt semibold），结论 14pt medium 按状态着色（成功绿 / 中断橙 / 跳过灰），宽度不足时先截断 App 名以优先完整显示结论；行高 48pt 起自适应 Dynamic Type；复制列表与点开后的启动步骤同步显示到秒。
- **trace 按条数封顶 + 排查页精简（2.3.63）**：① trace 裁剪从「仅 >512KB 时按字节裁到 200KB」改为按记录条数封顶：每次追加前检查尾部窗口，超过 **400 行**或 **256KB** 即保留最后 400 行（整行边界）并在开头写 `trace.trimmed droppedLines= keptLines= droppedBytes= keptBytes=` 标记行，文件大小不再随启动次数持续增长；读侧解析跳过 `trace.trimmed` 行，裁剪标记不会再被当成某次启动的步骤。② 「排查」页重做：顶部刷新时间 + 概览（识别出的启动会话数、trace 文件数与合计大小）；路径自检改为每路径一行状态（存在·可写 / 不存在·可新建 / errno），不再对不存在的文件打印「读错误」，字节数改用 stat；容器发现合并为一行；新增按修改时间倒序的 trace 文件清单；原始日志从「每个文件整段 64KB 全贴」改为最近 3 个文件各末尾 30 行，其余省略并提示完整日志路径。
- **注入诊断 trace 改为恒开（2.3.62）**：真机实测「暂无启动记录」的根因是共享偏好 `FLEXingDiagnosticsEnabled=OFF`——1.7.32 的「注入诊断 trace」总开关在 2.3.0 重构设置页时连 UI 一起删除，但注入侧仍读该键，曾被关过的设备从此所有 App 一条 trace 都不写（诊断页底部「排查」显示 `诊断开关=OFF`、721 个候选容器 0 个 trace 文件，而页面没有入口再打开）。现在 `FLEXingTraceLaunch` 不再检查历史开关、`FLEXingDiagnosticsEnabled()` 恒返回 YES，删除 `FLEXingSetDiagnosticsEnabled`；旧的 `FLEXingDiagnosticsEnabled=OFF` 残留直接忽略，升级后冷启动目标 App 即有记录，无需任何手动操作；「排查」页自检文案改为 `诊断 trace=恒开（2.3.62 起忽略历史开关）`，占位说明同步修正。
- **注入诊断改造：启动结果页 + 结构化 `launch.result`（2.3.61）**：把注入诊断做成每次冷启动自动产出的启动结果页（不做独立观察项）——行样式 `14:05 高德地图 ✅ 注入成功 · 规则 3 条`，按打开后才看 L1 成功 / 未装上、L2-L3 注册与本次启动步骤。Phase 1（只改读侧，旧日志立即生效）：诊断页拆为独立 `FLEXingInjectionDiagnosticsViewController`，重新接回「设置 → 数据与诊断」；跨 App 全局按时间倒序、按天分组（今天 / 昨天 / MM-dd），默认折叠已跳过（顶部可展开并显示计数），顶部今日概览，原始日志与写入路径自检收进页尾「排查」；每容器只读尾部 64KB 按行对齐，不再把所有容器拼成一份再整体截断；多路径重复文件/重复行去重，旧 `launch.summary` 7 种文案全部兼容并可反解规则条数。Phase 2（写入侧，向后兼容）：`ctor.reached` 详情追加 `launch=<id>`；新增 `launch.result` 行（`status=ok/adskip/unauthorized/safemode/not_enabled/non_ui/manager` 与 `rules/l1_ok/l1_fail/l2l3/adskip`），旧 `launch.summary` 原样保留；仅开「开屏处理（备用跳过）」的 App 改判 `注入成功 · 仅开屏备用跳过`（不再误写「未授权」）；日志裁剪改按行边界并在开头写 `trace.trimmed`（丢弃字节数）标记行。读侧优先 `launch.result`、缺失时回退解析旧中文长句；不涉及规则 schema / 准入 / hook 改动。
- **导出 JSON 体积优化：紧凑字段 + 可选 gzip（2.3.60）**：2.3.16 的紧凑序列化此前只用于落盘，导出仍是完整字段 + `PrettyPrinted`（实测 2277 条规则 2.31MB）。现在所有规则导出（「导入导出」页的导出文件与复制到剪贴板、测试台分组菜单的单 App 导出）统一走 `FLEXingRuleExporter`：与落盘共用 `compactDictionary`（省略 `enabled` / `installPhase` / `scope` / `singleHookOwner` / `recoverable` / `isClassMethod` / `abiValidated` / `argumentIndex` / `sameClassIndex` / `needsVersionReview` / `adType` / `strategyRank` / `detectionConfidence` / `executionSafety` / `verificationResult` 等与 `fromDictionary` 缺省值相同的字段，读回值一致，旧客户端同样按缺省值还原）+ 不缩进、不转义斜杠，同一份 2277 条样本降到 1.20MB（-48%）。导出范围选择页新增「gzip 压缩（.json.gz）」开关：规则字段与全局探索写的中文说明重复度很高，gzip -9 后只有约 130KB（-94%）；导入端（从文件、用 FLEXing 打开、分享收件箱）按 gzip 魔数自动解压，并设 128MB 解压上限防压缩炸弹；普通 JSON 原样走原链路。单条「复制规则 JSON」保持完整字段 + 缩进，方便直接贴给 AI 当格式样例。
- **备用跳过与规则同时命中启动广告的仲裁 + 广告记忆改公共资料库（2.3.59）**：① 规则（隐藏 / 透明 / 移除 / 持久隐藏）命中开屏本体、顶层开屏 VC 或开屏窗口时打统一标记：备用跳过立即让路，不再点击、OCR 或按记忆抢跑，也不把规则的效果记成自己跳成功或固化坐标；只补一次 S1/S2 结束信号（规则只藏视图时 App 仍在等倒计时）。② 规则动作「触发结束（InvokeAdFinish）」与 S1 结束层共用已结束对象登记，同一对象只调一次结束方法，避免双 dismiss / 双回调。③ 开屏 S0 与 L1 规则钩到同一个方法时改走统一 `FLEXingHookRegistry` 安装与卸载，不再互相覆盖。④ 广告类族记忆改为跨 App 公共资料库：管理 App 启动 / 回前台把各 App 记忆里的强标识类（Swift 模块限定名 / 已知 SDK 前缀 / 数据层硬证据）汇总到共享 `adlibrary.plist`，注入 App 只读并与本地记忆合并判定，本 App 白名单始终优先；去掉了设置「记忆」分区与「广告类族记忆」管理页。
- **规则检查加入自动清理（2.3.58）**：规则检查页右上角新增「清理」菜单：①「自动清理无效规则（N）」汇总启用中且检查结果有足够反证的规则（连续多版本无效 / 无效占多数 / 方法层疑似无效 / 视图层无效占多数），确认框列出规则名与原因后可选择「仅停用（推荐）」或「删除规则」，并同步移除对应审核与命中记录；弃用的旧动作仍只标注不纳入自动清理。②「清理已删除规则的残留记录」按规则库有效 UUID 剔除孤儿记录。③「清空检查记录」清空当前范围（当前 App 或全部 App）的审核与命中数据，规则本身不变。设置「数据与诊断」去掉静态的「命中条件自检」与长期无变化的「注入诊断」入口，只保留规则/偏好设置文件路径与规则检查；底层启动 trace 写入保持不变。
- **开屏直达通道：直接调跳过视图 `tapSkip` / 包装对象 `timerEnd`（2.3.57）**：2.3.56 真机复测仍是「秒进 / 延迟 / 5 秒自然结束」三种表现并存，说明继续在「找候选 → 猜手势 / 合成触摸 / 等冷却」这条启发式链上微调治不了根：七猫每次冷启动竞价到的开屏模板不同（自研 `QMAd.YYSplashWindow + QMAd.YYSkipTimerView`、`QXMAdSDK.QMSkipTimerView`、`QMAppAd.QMSplashWindow`、美数 `MSSplashAd` 及 GDT / CSJ / KS / 百度 / 优量汇等聚合模板），旧链路有两个硬伤——① 常规扫描深度 ≤10 层、每窗 ≤400 节点、候选上限 30 个，深层 / 大树的第三方模板里真正的跳过控件根本进不了候选表；② 即便进了候选，也是先走 `target`（手势 action 可能校验 gesture.state）/ 合成触摸（直接沿 superview 投 `touchesBegan/Ended`，只能命中自己实现触摸的控件）/ HID，失败了再等 0.6~1.0 秒冷却换下一族，5 秒广告经不起几轮空试。另外开屏包装对象统一实现的 `timerEnd`（与倒计时归零同一条关闭路径）此前只有 S1 碰巧沿 delegate 找到才可能被调。现在新增「开屏直达通道」，每轮扫描在一切文本 / 几何 / OCR 启发式之前先跑：对开屏窗口（广告类窗口 / 开屏 VC / 主窗内铺满 ≥70% 的广告容器）做深度 ≤24、≤3000 节点的完整遍历，① 命中跳过角色视图（类名含 `skiptimer / skipbutton / skipview / adclose / closeicon` 等，或实现 `tapSkip`）就直接调它的 0 参 `tapSkip / skip / skipAd / skipSplash / close / dismiss` 等（按优先级，不依赖文案、几何、候选上限与手势 state）；② 从跳过视图 / 开屏容器 / 开屏 VC / 开屏窗口的对象 ivar 找到开屏包装对象（如 `QMAd.YYBaseSplashAd` 各 adapter 子类，响应 `timerEnd` / `skipClickWithTime:`），调 `timerEnd`（没有才退回按真实参数类型调用 `skipClickWithTime:`）。同一对象冷却 0.9 秒后才允许重调、进程内上限 24 次，并在每次调用后走原有 pending 验证流程；常规扫描深度同步放宽到 22 层、每窗 1600 节点、总 4000 节点、候选 60；等待期 0.45→0.32 秒、target/touch/close 冷却 1.0→0.6 秒、HID 2.8→1.6 秒、pending 尝试上限 6→10。诊断 trace 新增 `adskip.direct.skipview` 与 `adskip.direct.wrapper`。
- **5 秒开屏有跳过文字却仍等到倒计时结束的修复（2.3.56）**：补充实测——5 秒那种开屏右上角是有「跳过」文案的，失败原因不是没识别到，而是识别到之后反复点空且重试被锁死：① 开屏刚挂出时 `setText:` / 入窗事件钩子抢先触发，此时跳过按钮/手势/回调还没就绪，`SyntheticTapOnView` 仍返回「已触发」，而旧 `ChannelFamilyTried` 按 pending 的 channel 字符串把该族整轮锁死；一轮 6 次尝试每次触发后还要等 0.45 秒效果期，合计约 3.6~4.2 秒才重置，5 秒倒计时开屏等于只有第一拍机会；② HID 不参与换族去重，后续每轮重投 HID，1 秒多就把进程内 3 次 HID 预算全打在同一个点上；③ OCR / 结束层写在 `if (!componentTriggered)` 里，只要跳过文字候选每轮返回「已触发」（哪怕没效果），OCR 整轮不跑，等重置后再跑时其他族已标记试过、HID 也用完了，OCR 命中坐标同样点不动；④ 位置记忆抢跑只投原始 `touchesBegan/Ended`，对 `UIControl` addTarget / 手势 target 无效，还忽略 `RegisterPendingSkip` 返回值白占一轮。现在通道族改为 1.0 秒冷却（HID 2.8 秒）+ 轮转游标，不再整轮锁死、HID 预算分散到整个 10 秒窗口；上一击没生效的轮次先让 OCR 像素通道按坐标核对，再走组件重试与结束层；记忆抢跑改走 `TriggerSkipTarget`（`sendActions` / 手势 action）并尊重登记结果；关闭方法与原始触摸的祖先链回溯从 6 层放宽到 8 层。

---

## AI 分析包与规则回导

- 采集页字段固定为：关注目标（可选取当前页面 UI 或搜索添加类，写入 `focus.viewNodes`）、一句话描述、截图开关、文本脱敏开关、类引用开关。**不要再加其它字段**；「记录生命周期基线」「列表运行时观察」是独立动作按钮，不写入 intent。
- 输出为单个树形 JSON（`FlexPatchAIAnalysisTree`，schemaVersion 3，兼容 2），不是 ZIP；采集硬预算 + 分阶段可取消：绝不 `object_getIvar` 解引用任意 ivar、ivar 只声明式读取、集合递归有界、视图树分批让出主线程、JSON 紧凑序列化。
- **唯一例外**（schemaVersion 3）：Cell↔Model 绑定只解引用 Cell 类链上 **strong / copy 属性的后备 ivar**（Cell 存活期间必为有效对象），weak / assign / 无属性声明的 ivar 仍只记指针；模型上只读少量「广告语义」标量字段与 ≤40 字的字符串字段，不调用任何 getter。
- 回导入口在采集页右上「导入规则」，必须基于本页刚导出的分析树；AI 输出与 `FLEXingRules-*.json` 同构：顶层数组、数值枚举、`FLEXingRule -toDictionary` 固定字段、schema=1，**禁止旧 envelope / 字符串枚举 / methodRef / targetRef / evidence / confidence / risk**。
- `FLEXingAIRuleValidator` 运行时重校验类 / 方法 / typeEncoding / 视图树节点 / 规则字段；AI 规则一律默认禁用、高风险动作逐条二次确认，需真机验证后手动启用。普通规则导出保持原 JSON 与系统分享交互，不改成 ZIP。

---

## 分享（Share Extension 与三通道导出）

管理 App 里所有「分享」都走统一出口 `Shared/FLEXingShareCenter`，不再各页面裸调 `UIActivityViewController`：

| 通道 | 实现 | 适用 |
| --- | --- | --- |
| 系统分享面板 | `UIActivityViewController` | 微信 / QQ / AirDrop / 拷贝 |
| 存储到「文件」App | `UIDocumentPickerViewController`（ExportToService） | 20–28 MB 的 AI 分析包、规则 JSON 落盘到本机或网盘 |
| 拷贝到剪贴板 | `UIPasteboard` | 规则 JSON、路径报告、使用说明这种文本 |

- **为什么不是只有系统面板**：点开后的「更多」一层由系统 ShareSheetUI 自己渲染，是本机最容易崩的一层（管理 App 是 `platform-application` + `no-sandbox` 的非常规 App，没有沙盒容器也没有 Scene 清单）。所以分享改成先出一个自绘的不透明菜单（`FLEXingPresentShareMenu`），把三条通道都摆出来；菜单窗口完全收起后才 `dispatch_async` 去弹系统面板，避免两层窗口同时转场。面板弹不出来时用 `FLEXingShowNotice` 明确告知并给出替代通道，不静默失败。
- **不再提供「分享到 FLEXing / 用 FLEXing 打开」入口**（3.7.25 移除）：此前尝试过分享扩展（Share Extension）与文档类型（`CFBundleDocumentTypes`）两条路径，前者受系统扩展进程限制、后者在文件管理器里入口不稳定，长期无法做到点一下就直接进导入。现已整体删除：App 不再注册 `CFBundleDocumentTypes` / `LSSupportsOpeningDocumentsInPlace`，也不再处理文件 URL 的 `openURL`；规则统一走「导入导出 → 从文件导入规则 / 从剪贴板导入规则」。`flexing://` 路由（注入侧 FLEX 面板「在管理端打开」）保留。
- **注入侧不再碰分享进程**：`%ctor` 在 `isLikelyUIProcess()` 之前先跑 `FLEX4BetaIsShareServiceProcess()`（`.appex` / `/PlugIns/` / `.xpc` / `com.apple.share*` / `com.apple.ShareSheet*` / `com.apple.UIKit.activityviewservice` / `com.apple.FileProvider*` 等）直接返回，不读共享偏好、不写 trace、不 `dlopen` FLEX。Logos 的 `%hook` 全部收进 `%group`，只在 `%ctor` 通过上述判定与准入门禁之后由幂等的 `…HooksOnce` 函数 `%init` —— 分享进程里一个钩子都不会装；其余钩子也都有 `initialized` / `flexpatchRulesActive` 门禁。
- **崩溃可定位**：管理 App 启动即装 `NSSetUncaughtExceptionHandler`，异常名 / reason / 前 12 帧调用栈写进同一条启动 trace（`crash.exception`）；分享面板弹出 / 结束也各埋一条（`share.sheet.present` / `share.sheet.finish`）。「更多」闪退已按崩溃日志定点修掉（见 FAQ）：没有 GPU 的进程里由 `FLEXingCIContextGuard` 接管 `_MI_sharedIconCompositorContext` 并强制软件渲染，日志里会留下 `ci.iconctx` / `ci.guard` / `ci.guard.soft` 三条状态。
- 安装包带 `postinst`：优先 `uicache -p /Applications/FLEXingManager.app` 精确注册（不可用或失败才回退 `uicache -a`），再以 SIGTERM 重启 `lsd` / `SpringBoard`（不用 `killall -9`，避免打断 LaunchServices 写注册表），否则桌面图标与 LaunchServices 注册信息不会更新。每一步的失败原因都打到 stderr，脚本整体仍以 0 退出（注册失败不该让 dpkg 判安装失败，按日志手动 `uicache -p` 即可）。

---

## 网页广告

- 解决方案：在 FLEX 里点选屏幕坐标 → `probeAdAtScreenPoint:` 只读 DOM 命中探测（返回精确 CSS 选择器、rect、outerHTML 片段，最长 3 秒兜底）→ 生成 `HideWebAd` 规则 → WKWebView CSS 注入隐藏。
- 稳定期保存 / 修改规则近乎即时生效；核心隐藏靠 `evaluateJavaScript:`，新 WebView 另挂 document-start UserScript。**启动 3 秒窗口内只登记延迟任务、窗口后才注入**；绝不全局 swizzle WKWebView 的 `initWithFrame:configuration:` / `loadRequest:` / `loadHTMLString:` / `loadFileURL:`。
- 域名探测与自定义拦截（`FLEXingDomainProbeURLProtocol` / `CustomBlockedHosts` / `CustomDomainBlockEnabled`）已从 Manager 设置与规则动作下线，installer 恒传 NO / 空名单，探测**绝不自动写名单或自动开拦截**。WKWebView 子资源本身也看不到主机名。

---

## 规则同步与全站搜索

- 规则保存在各 App 数据容器 + 共享目录，注入侧与管理 App 通过容器镜像双向同步；跨进程命中统计在规则列表展示「命中 N 次 · 多久之前」或「本次未命中」。
- 导入合并去重（同 UUID 或同目标），保留本地启停与置顶状态；支持导出为文件分享到微信 / QQ / AirDrop。

所有 FLEXing 自研搜索框（测试台、应用选择、导出范围、类/方法选择器、全局类扫描、AI 关注目标）共用 `Shared/FLEXingPathSearch`：

- 用**空格**分隔多个词，按顺序对应不同层级，语义类似 XPath 的 `//a//b//c`：`feed table` = 上层含 `feed`、其后层含 `table`；`a b c` 即三级。
- **允许跳级**（层级不必相邻），但**不允许倒序**；同一行内的多个词也按出现顺序命中。
- `>` 同样视为分隔符，可直接粘贴 `ancestorSignature` 的 `A>B>C` 路径来搜。
- 大小写不敏感；只输入一个词时与原来的子串搜索完全一致。
- 各页层级定义：规则 = 窗口 → 祖先链各级 → 类 → 方法 → 名称 / 备注 / 动作；应用 = 名称 → Bundle ID → 可执行文件名；AI 关注目标 = 视图树祖先链 → 当前类。
- 并列字段较多的「全局类扫描」额外保留「不限顺序的 AND」兜底；测试台搜索严格限定在**当前选中 App 已添加的规则**内，切换 App 会自动清空关键词。

> `libflex/FLEX` 是 vendored 上游库，其自带浏览器（对象/网络/文件等）的搜索未接入本匹配器。

---

## 环境要求

**设备**

- 已越狱的 iOS 15.0 及以上设备。
- 支持 **roothide**（`iphoneos-arm64e`）、rootless（`iphoneos-arm64`）与 rootful 三种包格式；三种包各装各的设备，本地 `make` 不带参数只出 rootless 包。
- 依赖 ellekit 提供的 Substrate 兼容层。

**构建**

- [Theos](https://github.com/theos/theos)（roothide 用户建议使用 [roothide/theos](https://github.com/roothide/theos)）。
- macOS + Xcode clang：roothide CI 固定用 Intel macOS runner，因为 Xcode clang 产出的 versioned ptrauth arm64e ABI 才能通过校验；Linux 的 clang 11 工具链会产出旧 ABI 并失败。
- Python 3（构建时只运行 `tools/flex4-autoflex-option-a.py` 生成 `FLEXing.plist`；历史兼容脚本已清理，效果已固化进源码）。
- Git 子模块：[FLEX](https://github.com/FLEXTool/FLEX)、[Reflex](https://github.com/FLEXTool/Reflex)。

---

## 安装

从 [Releases](https://github.com/small-white-rabbit/FLEX_FSI/releases) 下载 `.deb`：

1. 使用 Sileo / Zebra / Filza 安装，或执行：

   ```bash
   apt install ./com.roothide.flexpatch_<version>_iphoneos-arm64e.deb
   ```

2. 安装完成后 respring。
3. 打开桌面上的 **FLEXing** App，在首页右上角「+」添加需要加载 FLEX 的应用。
4. **从后台彻底退出目标 App** 再重新打开（仅切后台不会重新加载插件）。
5. 可选：在单 App 设置（或目标 App 探索页右上角）打开这个 App 的「启动广告备用跳过」；它独立于 FLEX 与规则开关，开启后自动学习跳过位置，关闭即清除。

> 安装前建议使用 Release 中的 `SHA256SUMS` 校验文件。

---

## 快速上手

1. **添加应用**：首页右上角「+」→ 搜索或点击应用。
2. **启用 FLEX**：进入应用设置，打开「FLEX 状态」；需要进入即弹面板时再打开「自动打开 FLEX」。
3. **呼出面板**：在目标 App 中三指长按约 0.5 秒。
4. **创建规则**：在 FLEX 面板中选取元素，用智能识别中心或快捷添加；也可以从 FLEX Globals 的 `FlexPatch 规则` 进入编辑器。
5. **一键探广告（推荐）**：点 FLEX 底部工具栏 `ads` → 等基础扫描结束 → 需要时开「深度扫描」观察 45 秒 → 核对清单 → 「清扫选中」落盘为持久规则。
6. **验证效果**：彻底退出并重开目标 App；规则列表会显示命中次数与最近命中时间。
7. **维护规则**：支持行内开关、左滑删除、左滑置顶、点击进入详情；置顶规则排在列表最前。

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

# 4. 或构建 roothide 包（必须显式传 scheme，产物 iphoneos-arm64e，装到 roothide 设备用这个）
make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide ARCHS=arm64

# 5. 或构建 rootful 包（scheme 置空走 Theos 经典布局，产物 iphoneos-arm64）
make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME= ARCHS=arm64

# 注意：三种设备各装各的包：本地 make 不带参数只会出 rootless 包，装到 roothide 设备路径对不上。
#   control 里的 `Architecture: iphoneos-arm64` 只是 Theos 占位符，打包时按 scheme 覆盖成
#   iphoneos-arm64 / iphoneos-arm64e，不要手改它来切换包格式（打包日志会打印 scheme 与最终 Architecture）。

# 6. 模拟器构建（可选）
make clean package SIMULATOR=1
```

产物位于 `packages/`。Makefile 同时构建 tweak 与 `FLEXingManager` 两个目标，并在构建期自动：

- 对 FLEX 子模块应用三个文本补丁：`tools/flex-batch-add.patch`（批量选取）、`tools/flex-snapshot-nil-fix.patch`（快照空窗口 / 视图树选中高亮）、`tools/flex-global-ad-scout.patch`（底部工具栏 `ads` 入口）；
- 由 `tools/flex4-autoflex-option-a.py` 覆盖生成 `FLEXing.plist`（Filter 保持 `Bundles: UIKit / UIKitCore`）。构建期不再对 `Tweak.xm` / `Shared` 做文本注入：历史一次性兼容脚本已删除，它们注入的代码早已固化在源码里。

维护约定（踩过坑，改代码前请先看）：

- **改 `FLEXing.plist` 必须同步改构建脚本里的 `plist_text`**，否则下次 `make` 会被覆盖回去。
- **改 `libflex/FLEX` 源文件必须同步重生成对应 patch**：CI 拉的是干净子模块，本地 gitlink 改动不会进 CI，靠 `git apply` 三个 patch 复现。
- **新增 `.m` 必须加进 Makefile 对应编译清单**：tweak 用 `$(TWEAK_NAME)_FILES`（`TWEAK_NAME = FLEXing`），管理 App 用 `FLEXingManager_FILES`；新增文件还要显式 `git add`（`git add -u` 不含未跟踪文件），否则 CI 链接失败。
- **版本号只改 `control`**，打包时会同步写入 `FLEXingManager/Resources/Info.plist`。
- 所有「启动后 N 秒」判定用 `FLEXingProcessElapsedSinceLaunch()` 或自记武装时刻的差值，绝不用 `NSProcessInfo.systemUptime`。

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
├── Patches/                     # 规则引擎、安装器、命中统计、广告探索与评分
│   ├── FLEXingGlobalAdScoutController.m   # 全局广告探索（扫描 / 清单 / 清扫 / 深度扫描）
│   ├── FLEXingAdEvidenceModel.h/.m        # 14 维组权重评分、观察窗、采纳率历史
│   ├── FLEXingPlaceholderHealer.h/.m      # F6 列表占位自愈（尺寸层收紧空白行）
│   ├── FLEXingRuleAudit.h/.m              # 规则检查（命中后回看：有效 / 空白 / 无效）
│   ├── FLEXingRuleBridge.m                # FLEX 全局菜单与 ads 入口桥接
│   ├── FLEXingAICapture*.m / FLEXingAI*  # AI 分析包采集、上下文、规则规范与校验
│   └── FLEXingNetworkAdBlocker.m          # WKWebView CSS 隐藏 + DOM 只读探测
├── Shared/                      # tweak 与管理 App 共用配置 / 枚举 / 路径搜索
│   ├── FLEXingAppConfig.h/.m   # 按 App 配置、备用跳过开关、学习坐标与容器读取
│   ├── FLEXingConfig.h/.m      # 路径、trace 落盘、进程启动单调时钟
│   ├── FLEXingNoticePanel.h/.m # 自绘提示 / 二次确认面板（不透明、独立高层级窗口）
│   ├── FLEXingShareCenter.h/.m # 统一分享出口：自绘三通道菜单 + 系统面板 + 文档导出
│   └── FLEXingPathSearch.h/.m  # 全站空格分层搜索匹配器
├── FLEXingManager/              # 独立管理 App（首页/测试台/导入导出/设置）
│   ├── FLEXingUsageViewController.m       # 设置 → 使用说明（App 内文档）
│   ├── FLEXingAppWheelView.m              # 测试台 App 图标滚轮
│   └── Resources/               # App 图标与 Info.plist
├── postinst                     # 安装后注册 App：uicache -p（回退 -a）+ SIGTERM 重启 lsd / SpringBoard
├── tools/                       # 三个 FLEX .patch、plist 生成脚本、CI 辅助
├── libflex/                     # FLEX 子模块（vendored）
├── libreflex/                   # Reflex 子模块
├── Licenses/                    # 第三方许可证
├── 资料/                        # 逆向资料：报告 / 规则 json / 解包脚本与备份源码
│   ├── reports/                 # 广告探索方案、三方插件规则报告、打分标准
│   ├── rules/                   # 规则样本与外部广告规则库
│   └── _reverse/                # 解包脚本、分析数据、备份快照（extracted/ 二进制不入库）
├── _reverse/                    # 顶层解包 / 规则生成脚本
└── .github/workflows/           # CI：roothide / rootless / 通用 deb 构建
```

---

## 持续集成

仓库包含四个 GitHub Actions 工作流：

| 工作流 | 说明 |
| --- | --- |
| `build-roothide-deb.yml` | 构建 `iphoneos-arm64e` roothide 包，校验补丁已应用、App 与 entitlements、遗留设置面板已移除、arm64e ABI |
| `build-rootless-deb.yml` | 构建 rootless 包（`THEOS_PACKAGE_SCHEME=rootless`） |
| `build-rootful-deb.yml` | 构建 rootful 包（`THEOS_PACKAGE_SCHEME=` 置空，走 Theos 经典布局） |
| `build-all-debs.yml` | 仅手动触发：以可复用工作流依次构建 rootless / roothide / rootful，校验恰好三个 `.deb` 后合并发布同一个 Release |

推送代码或手动触发后会构建并上传 `.deb`，同时生成 `SHA256SUMS`。**roothide 工作流在每次 push 都会自动新建 Release**（tag `roothide-v<版本>-r<run 号>`，`make_latest: true`），手动触发由 `publish_release` 开关控制；artifact 保留 30 天。清理历史构建产物可用 `tools/cleanup-github-builds.sh`（默认 DRY-RUN，`APPLY=1` 才真正删除，需要已登录的 `gh`）。

---

## 独立网络规则与订阅（3.1.0）

网络规则与方法 Hook 规则完全分离：单独的数据模型（`Shared/FLEXingNetworkRuleModel`）、单独的存储文件（`com.roothide.flexpatch.networkrules.json`）与单独的执行引擎（`Patches/FLEXingNetworkFilterRuntime`）。

**规则类型与动作**

- 类型：域名（Domain）、域名后缀（DomainSuffix）、关键词（Keyword）、IP/CIDR（IPv4 / IPv6）、URL 正则（URLRegex）、Hosts（域名 → IP）。
- 域名后缀语义：`example.com` 同时匹配 `example.com` 与任意子域名（`123456.example.com`、`a.b.example.com`）；从网络监控 / 网络规则页一键「拦截此域名后缀」时按基域名（eTLD+1）生成规则，例如对 `123456.xxx.com` 生成后缀 `xxx.com`，覆盖该域下所有随机前缀子域名（支持 `com.cn` / `co.uk` / `com.hk` 等二级公共后缀）。
- 动作：拦截（Block）/ 允许（Allow），支持优先级（数值越大越优先，默认 100）、去重键（appScope + type + pattern + hostsIP）、App 作用域（留空或 `*` = 全部 App，否则精确 Bundle ID）。
- 匹配优先级：优先级高者优先 → 同优先级允许先于拦截 → 类型精确度（域名 > Hosts > URL 正则 > 后缀 > 关键词 > IP/CIDR）。

**分层覆盖范围**

- DNS 层（`getaddrinfo`）：域名、域名后缀、关键词、IP/CIDR、Hosts；命中拦截返回 `EAI_NONAME`，覆盖 App 原生 `NSURLSession` / `NSURLConnection` / 第三方网络库的域名解析。URL 正则不在 DNS 层生效。
- URL Loading 层（`NSURLProtocol`）：在 DNS 规则之外额外覆盖 URL 正则；命中拦截返回合成 204 空响应，避免错误码重试风暴。
- WebView 层：向 `WKWebView` 挂载 `WKContentRuleList`（子资源拦截），主框架导航命中拦截规则时直接取消；原有 CSS 选择器隐藏继续保留。`url-filter` 受 WebKit 语法限制（仅 ASCII 子集：不支持 `|` 分支、`\d`/`\w`/`\s`、`\b`、环视、`(?i)`、`{n,m}` 与非 ASCII 字符），域名 / 后缀 / 关键词由我们生成合规 filter，URL 正则中 WebKit 不支持的部分只跳过 WebView 层（仍由 DNS / URLProtocol 层生效）。
- 旧实验性 `BlockAdHosts` 域名拦截保持关闭，仅保留兼容，不再与新引擎混淆。

**管理界面**

- 首页：状态卡片显示运行状态（已授权 App、已启用方法规则、已启用网络规则）、订阅数量与更新失败数（不显示规则总数，空态提示到「导入导出」页管理）。**3.2.0 起首页不再放功能入口**，只在导入导出页统一收口。
- 测试台：**3.2.0 起恢复方法规则单一模式**，导航栏不再有「方法规则 / 网络规则」分段控件，也不再以浮层方式叠加网络规则页（此前的浮层会顶到导航栏下面，导致网络规则页顶部内容显示不全、被分段栏遮挡）。
- 导入导出：**功能入口统一收口在本页**「网络规则与订阅」分组——依次为「网络规则管理」（既有网络规则列表页，支持启停、新增、编辑、左滑删除本地规则、进入匹配测试）、「网络规则匹配测试」、「订阅管理」（复用既有订阅管理页），以及原有的剪贴板 / 文件导入、导出统一 JSON 包与复制 JSON。所有入口都是正常 push 既有页面，不再新造页面，也不再有覆盖在导航栏上的浮层。
- 订阅管理：独立订阅源列表，显示网络 / 方法规则数量、更新状态、上次 / 下次更新与错误信息；支持新增、编辑、启停、删除、单个立即更新与全部立即更新、下拉刷新；自动到期刷新（启动 / 回前台 / 每分钟检查），失败保留旧规则并 15 分钟后重试。3.7.0 起订阅内容自动识别类型：网络规则进网络规则库，方法规则（FLEXing 规则 JSON / Flex3 patches.plist）进方法规则库并标记「订阅」，两者同时存在时分别导入；订阅详情可分别查看网络规则与方法规则，删除记录统一清除。
- 底部保留原有四个导航入口：首页 / 测试台 / 导入导出 / 设置。

**3.2.0：独立联网权限**

- `FLEXingManager.entitlements` 增加 `com.apple.security.network.client`、`com.apple.security.network.server` 与 `com.apple.CommCenter.fine-grained = [spi]`。缺少这些项时独立 App 发起的 `NSURLSession` 会被系统直接拒绝，表现为订阅更新报 `A data connection is not currently allowed.`；`CommCenter.fine-grained` 让首次联网正常弹出「允许 FLEXing 使用无线数据？」。
- `Info.plist` 增加 `NSAppTransportSecurity.NSAllowsArbitraryLoads = YES`，允许订阅源使用明文 HTTP；订阅下载遇到 `NSURLErrorNotConnectedToInternet` 或上述错误文案时，会提示用户检查系统联网权限 / 允许 FLEXing 联网。
- CI 打包后校验二进制里带有 `com.apple.security.network.client`，防止 CODESIGN_FLAGS 失效后静默回归。

**3.2.1：蜂窝数据 / WLAN 权限补全（设置列表里出现 FLEXing）**

- 根因：`FLEXingManager.app` 由 dpkg 装进 `/Applications`、ldid 签名，不走 App Store / installd 安装流程，系统可能不会为它建立 CommCenter 的 per-app 蜂窝数据策略记录。结果是系统「设置 → 蜂窝网络 / WLAN → 使用 WLAN 与蜂窝网络的 App」里看不到 FLEXing（用户无处开启或关闭），同时蜂窝网络下的订阅更新被 CommCenter 拒绝，报 `A data connection is not currently allowed.`。
- 新增 `FLEXingManager/FLEXingNetworkPermission`：
  - 用公共 API `CTCellularData` 监听系统蜂窝数据权限状态（尚未授权 / 受限（仅 WLAN 或已关闭）/ 已允许），状态变化时发 `FLEXingNetworkPermissionDidChangeNotification`；
  - 用私有 `FTNetworkSupport -dataActiveAndReachable` 主动触发「允许 FLEXing 使用数据？」授权弹窗；
  - 用私有 `_CTServerConnectionCreateOnTargetQueue`（连接名 `com.apple.Preferences` 字面量）+ `_CTServerConnectionSetCellularUsagePolicy`（bundleID 必须字面量）让 CommCenter 为 FLEXing 建立 / 刷新 `kCTCellularUsagePolicyDataAllowed = YES` 策略记录，使其出现在系统设置列表并可切换 WLAN / 蜂窝数据；启动、回前台、订阅下载被拒时都会自动执行一次。
- 订阅下载：`NSURLSessionConfiguration` 显式打开 `allowsCellularAccess`、`allowsExpensiveNetworkAccess`、`allowsConstrainedNetworkAccess` 与 `waitsForConnectivity`（等网络 / 授权就绪，不再立刻失败）；失败提示按 `CTCellularData` 当前状态给出可操作步骤（去设置切「WLAN 与蜂窝网络」，或先点「刷新网络权限」）。
- 设置页新增「网络权限」分组：显示当前蜂窝数据权限状态、刷新网络权限（重新登记 + 触发授权询问）、打开蜂窝网络设置、打开 WLAN 设置；订阅管理页脚与错误提示同步引导用户到这里处理。
- `FLEXingManager.entitlements` 的 `com.apple.CommCenter.fine-grained` 扩展为 `spi / cellular-plan / data-usage / data-allowed-write / preferences-write`（系统「设置」同款），CI 同步校验该 key 存在。

**3.3.0：网络规则多格式解析（Loon / Surge / Shadowrocket / Clash / AdGuard / sing-box 等）**

订阅更新与「导入导出 → 网络规则导入」共用 `FLEXingNetworkRulesFromText`，现在按内容自动识别格式，不再局限于 Quantumult X / Surge 的 `TYPE,value,policy` 行：

| 格式 | 识别方式 | 映射 |
| --- | --- | --- |
| Loon `.module` / Surge `.sgmodule` / Shadowrocket `.module` | 只解析 `[Rule]` 段，`#!name=` 等元数据与 `[URL Rewrite]` / `[Script]` / `[MITM]` / `[General]` 等段跳过；`TYPE,value,POLICY[,options]`，`pre-matching` / `extended-matching` / `no-resolve` 等选项忽略 | `DOMAIN` / `DOMAIN-SUFFIX` / `DOMAIN-KEYWORD` / `IP-CIDR` / `URL-REGEX` → 对应规则类型；`REJECT*` / `BLOCK*` 拦截，`DIRECT` / `PROXY` / `ALLOW` 允许，无策略默认拦截 |
| Surge DOMAIN-SET `.list` | 每行 `.domain` / `+.domain` / `*.domain` | 域名后缀拦截 |
| Surge RULE-SET / Quantumult X `.list` | `TYPE,value[,no-resolve]`（无策略列） | 同类型规则，默认拦截 |
| Clash / Mihomo YAML（`payload:` 或 `rules:` 列表） | `- 'domain'`（精确域名）、`- '+.domain'`（后缀）、`- 'DOMAIN-SUFFIX,x'` / `- 'IP-CIDR,...'` 等 Classical 行 | 对应规则类型，默认拦截 |
| AdGuard / AdGuard Home `.txt` | `||domain^`（忽略 `$` 修饰符）、`@@||domain^` 白名单、`*keyword*`；`!` 注释 | 域名后缀 / 关键词 |
| hosts（含 RouterOS AdList） | `0.0.0.0 host`、`:: host`、`::1 host` 等 | 空路由 IP（`0.0.0.0` / `::` / `127.0.0.1` / `::1`）拦截，其他 IP 为 Hosts 允许 |
| Dnsmasq `.conf` | `address=/domain/#`（支持 `/a/b/#` 多域名与目标 IP） | 域名后缀拦截；目标为具体 IP 时生成 Hosts 规则 |
| SmartDNS `.conf` | `address /domain/#`、`address /-.domain/#` | 域名后缀拦截 |
| mosDNS / geosite `.txt` | `full:`（精确）、`domain:`（后缀）、`keyword:`（关键词），以及裸域名行 | 对应规则类型 |
| sing-box `.json` | `{"rules":[{"domain":[],"domain_suffix":[],"domain_keyword":[],"domain_regex":[],"ip_cidr":[]}]}`，支持 logical 嵌套；`action: reject` 拦截、`allow` / `direct` 允许，`resolve` / `sniff` 与指向代理出站的规则跳过 | 对应规则类型 |

- 订阅下载新增 gzip 自动解压；`.mrs`（Clash / Mihomo 的 zstd 压缩二进制规则集，文件头 `28 B5 2F FD`）无法在当前依赖（仅 zlib）下解压，订阅与文件导入都会给出明确提示，引导改用 YAML / Classical 文本版本或把远程 URL 添加为订阅源。
- 解析失败提示与导入确认弹窗同步列出支持的格式。

**3.9.0：智能扩展包升级「启动广告流程级跳过」（`intelligence.launchFlow`），冷启动直达首页**

- 智能扩展包在 `intelligence.launchFlow` 中新增四类关键方法定位模式（`adGate` 开屏准入判断 / `stageEntry` 阶段入口 / `homeTransition` 回首页路由 / `completion` 结束回调特征），并支持第三方或学习包通过 `bundleProfiles` 提供 App 级精确 `stages` / `gates` / `homes` / `completions` / `classes` 方法地图；包本身只负责寻找、定位关键方法，不伪造未验证的精确路由。
- 新增运行期模块 `FLEXingLaunchFlowSkipper`（全部经 `FLEXingHookRegistry` 仲裁）：准入判断直接返回 NO 走宿主原生无广告分支；阶段入口跳过不耗额外点击，异步按序执行「安全 completion block（至多 2 个）→ 未进首页则调 delegate 完成/失败回调（至多 1 个）→ 0.12s 后仍未进首页则调严格 0 参 homeTransition（每次推进最多 1 个）」，支持多套开屏顺序衔接的场景；另配窄门禁 `presentViewController:` / `setRootViewController:` 拦截。
- 开关与优先级：用户显式关闭 `AdSkipFallbackEnabled` > 安全模式 > 精确 `stages/gates` profile（默认开启）> 通用模式跟随单 App「启动广告处理」开关（原「启动广告备用跳过」，底层键名不变）。只跳过流程、不落常驻规则；提供窗口期、跳过上界、回调去重与上次未稳定自动冷却一次（下次启动自动恢复）保护。
- 内置整合包升级 `2.3.1`（含 9 条通用 `launchFlow` 定位模式，`bundleProfiles` 为空对象；保持 613 先验、19 模式、1,464 线索、26 条农行 ABC 越狱规则、**0 广告规则、0 网络规则**）。离线回归测试覆盖 launchFlow、原生启动协同优化与信息流源头深挖（共 **30,813** 项断言通过）。
- **启动广告原生链路优化（直接修改 `FLEXingLaunchFlowSkipper`、`FLEXingLaunchAdTerminator`、`FLEXingPackManager`，不只改扩展包）**：
  - **精确线索多角色源头阻断**：`bundleHints` 不再只收 `action=1` 的 `stageEntry`，原生按真实 ABI 与强开屏上下文映射多角色——`ReturnValue(Boolean NO)` → `adGate`（返回 NO 走宿主无开屏分支）、`ReturnValue(Object/Null = nil)` 且返回 `@` 的加载/请求入口 → 原生内部执行角色 `sourceLoad`（返回 nil 并推进首页）、`Skip` → `stageEntry`（void）或强开屏类 `adGate`（BOOL）。通用模式不再二次淘汰这些已验证线索。
  - **开屏源头与门控模式补全、回调防误钩**：新增 `lf-stage-generic-ad-verb`（强开屏上下文下 `loadAd` / `showVideoAd` / `loadAdData` 等通用广告动词入口）与 `lf-gate-is-ad-valid`（`isAdValid` 素材有效性门控）；`stageEntry` 模式统一排除 `success/fail/did/will` 汇报 token，回调形态 selector 一律不装钩（强开屏类上的 `fail/error/close/end/finish/cancel/timeup` 回调名仅加入 delegate 完成回调查找表，绝不把 `LoadSuccess`/`DidLoad` 当结束信号调用）。
  - **LFS 与 `LaunchAdTerminator` 协同去重、防卡启动**：LFS 先装且具备完整首页推进状态机；`LaunchAdTerminator` 的 S0 kind 3/4 命中同一 `Method` 时让位给 LFS（不再叠 S0 不调用前序 IMP 的钩子架空推进、也不因缺 delegate fail selector 只拦截不推进而卡启动页），反向 LFS 装钩前也检查 `FLEXingLaunchAdTerminatorHasInstalledMethod`。Terminator 统一以 `FLEXingLATFindMethod` 沿 `class_copyMethodList` 继承链输出的声明类作为 `FLEXingHookRegistry` 的登记类，修复「子类 host 查方法、父类声明类改 IMP」导致 key 不一致、卸载互相覆盖的问题。
  - **继承防误伤、首页可见性与画像准确性**：继承自共同基类的方法钩子（`ownerClass != host`）在热路径增加 `selfGate` 接收者上下文复核；`HomeAlreadyVisible` 跳过隐藏/低透明度窗口与「普通 root + 顶层开屏 modal」场景；`PackManager` 把本 App 精确 `hintClassTypes == 1`（排除 `*` 通配与他包）并入 `launchClasses`，并将 `bundleProfiles` 查找补齐小写与忽略大小写回退。
- **根治「广告已不可见、但在开屏 logo 后台卡计时结束才进首页」（直接修改 LAT / Scout / UnitEngine / 推理引擎，通用机制无 App 专用类名）**：
  - **根因**：规则只把外层独立 `splashWindow` 里的开屏广告 View 隐藏了，窗口本身与 GCD timer（非 `NSTimer`）计时状态机仍在跑；LAT 够不到不在 responder chain 上的开屏 Manager 且打分误杀 `skip...Click` / `closeBtnClick`；Scout 让路没确认遮挡消失就标记完成并停 watcher，且 `gFLEXingTerminatorAttempts` 全进程从不重置；ADS 历史自动规则还把倒计时结束（如 `countdownFinish`）与失败回调 Skip 掉，掐断了关窗出口。
  - **13:56 实测复盘二次补强（用户删旧规则全选新版 ADS 后仍卡计时）**：新分析包显示 ADS 泛化 `load-ad-void` / `show-ad-void` 又把缓存加载完成回调（`adView:didFinishLoadingUsingCache:`）和 setter（`setIsShowPopviewAd:`）判成 `Skip`——Manager 收不到加载完成通知去执行展示，广告 View 停在 0 高度、外层 `splashWindow` 与 logo 常驻干等计时；且该 App 无外部开屏情报 → 「启动广告处理」默认关，导致第一轮 Scout/LAT 让路根本没启动，S2T 又被 `(ended==0)` 门控饿死。
  - **源头不再误杀加载完成回调与 setter**：自毁谓词 `SelectorIsExitCriticalCallback` 扩入 `didFinishLoading` / `didCompleteLoading`、`noti` 完成通知与开屏类 `viewdisplay`；新增 setter 判定 `SelectorIsSetterName`，泛化 Skip 出口与 `UnitEngine` 存量中和同时拦截 setter 的 `Skip`（参数改写 `SetArgument NO` 保留且豁免），并在模式匹配时禁止 `skipVoid` 抢 setter（同步 Python 镜像）。setter 建议因此正常走 `SetArgument` 而非跳过赋值。
  - **主动走原生退出与计时到点入口（S2 → S2T → S1）**：S2T 改为每轮无条件执行（1.2s 冷却），直调开屏 Manager 的 `fireSplashDurationTimer` 走原生关窗状态机；S1 将 `resetWindow` 提前判 31 分（修正 `resetWindow:animated:` 被 `animat` 噪声词误杀的问题）优先于泛 `close/skip`，并排除 AppDelegate `onAdClose:` 等只改标记不关窗的回调接收器；`TypedVoid` 支持 0~2 个 `@/B/c` 参数精确调用并按 selector 2s 冷却跨轮换招；Manager 发现补齐全局开屏 Manager 类的 `share*/default*` 单例 getter 枚举（兼容类方法拼写差异）。
  - **不依赖任何开关的规则收尾监视器**：LAT 新增 `NotifyLaunchRuleTouched`（由 L1 规则安装与开屏 View 被规则隐藏时直接唤醒，无需开启「启动广告处理」），0.4s 节拍最长 14s 有界运行，遮挡仍在时每 0.55s 调 `FinishSplash`；约 1.6s 仍推不掉则直接对原生 Manager 调 `resetWindow:animated:` / `fireSplashDurationTimer` / `splashDelegate onAdClose:` / `destroySplashWindow` 与宿主 `handleLaunchSplashDidFinish` 并隐藏外层开屏 `UIWindow` 本体露出首页；`Teardown` 与安全模式立即停止监视器。Scout 让路闭环仍保留（以 `HasVisibleLaunchObstruction()` 为完成标准，0.45s 节流最多 12 轮）。
  - **自毁式毒规则存量中和（免手动删）**：`UnitEngine installRule:` 自动拦截中和**已落盘**的 `[全局广告探索]` 无条件自毁 Skip（含上述加载完成回调与 setter Skip，在 13:56 包的 415 条规则中精准命中 26 条且不误伤 `SetArgument`），规则列表 `installStatus` 显示「已安全停用…」。真机观察 trace：`launchterm.s2t.fire`、`launchterm.ruleexit.run` → `launchterm.ruleexit.done` 或 `launchterm.ruleexit.force`；LAT 诊断看 `timerFinishCalls` / `ruleExitRuns` / `ruleExitEscalations`。
- **信息流广告「关键类 → 基类 → 源头方法」深层探测（直接修改原生引擎与 PackManager，不限于扩展包）**：
  - 修复实测根因：构建期 `bundleHints` 键被强制转小写，导致 `com.feng.New.WPForumClient` 等混合大小写 bundleID 的精确线索在运行期全部查不到（如用户实测有效的 `CQAdBaseAd` 下 `loadSession`）。构建期改为保留 bundleID 原始大小写，PackManager 读取增加小写与忽略大小写回退以兼容已安装旧包。
  - 原生推理引擎新增两条强因果分支：① **强画像先验直通**（`ctxLevel == 2` 的广告类中，`support >= 2` 的安全先验无需 `methodPatterns` 先命中即可产出建议）；② **信息流源头方法识别**（广告关键类/基类上的会话或数据加载入口，如 `loadSession`：返回对象给 `nil`、BOOL 给 `NO`、无 block 参数的安全 void 给 `Skip`）。镜像脚本 `inference_mirror.py` 同步对齐。
  - 因果约束：规则落在哪个类至关重要——只认强广告画像类或类名带 ad 核心 token 的关键基类；普通业务类（如 `UserManager`）同名 `loadSession` 一律不推荐；排除 UIViewController / UIView 子类，排除参数带 block（`@?`）的方法以防跳过回调导致宿主 loading 卡死；未实测泛化候选置信度封顶 88/86（<90 不触发 ADS 默认勾选），本 App 实测线索保持高置信。
  - ADS 全局探索新增**广告基类上溯**（沿广告子类父类链向上找非系统广告基类并作为独立种子类扫描，让规则挂在真正声明 `loadSession` 的基类上）；智能识别中心补充声明基类源头候选（`className` 修正为声明基类名并标注覆写子类风险）。
- 版本 3.9.0（control / Info.plist / README 徽章+章节）。说明：本机为 Windows 离线环境，已完成 Python 回归与 ObjC 静态检查，Objective-C 编译与真机验证需经 macOS Theos / GitHub Actions CI 完成。详见 [`Docs/SMART_PACKS.md`](Docs/SMART_PACKS.md)。

**3.9.0 补丁：修复「ADS 自动规则导致冷启动闪退」与「开启备用启动跳过导致闪退」**

- **返回 block（`@?`）的 getter 永远不可拦截（五层统一拒绝）**：15:18 七猫分析包显示 ADS「全局广告探索」把 `ReturnValue(nil)` / `ReturnValue(JSON [])` / `FilterAdItems` 装到了 11 条 `@?16@0:8` 方法上（`CSJAdNetworkRequest successCompletionBlock`、`CSJNativeViewTracker showCheck` / `showEvent`、`KSAdSplashLoader willGetAdBlock`、`KSAdSplashEndCardComponent` / `KSAdSplashPlayCardComponent` / `KSAdInterstitialCardComponent` 的 `callbackAdShowBlock`、`KSAdInterstitialView` 的 `callbackAdShowBlock` / `callbackAdSkipBlock`、`KSDrawAdView` / `KSFeedAdView` 的 `callbackAdShowBlock`）——调用方 `block = obj.xxxBlock; block(...)` 时拿到 `nil` 或 `NSArray` 直接 `EXC_BAD_ACCESS`，`@try` 拦不住，冷启动即闪退。现在 `FLEXingTypeEncoding`（typed / forward 两个入口）、`FLEXingRuleModel validationError`、`FLEXingAdIntelligenceEngine`（`FLEXingInferReturnIsBlock`，签名门禁 + 评估入口，精确 hint 同样拦）、`FLEXingUnitEngine`（`installRule:` 用 `method_copyReturnType` 兜底拒装、`_makeIMPForRule:` 的 `id` 分支收紧为 `retType[0]=='@' && retType[1]!='?'`、`_makeFilterAdItemsIMPForRule:` 增加 `blockReturn` 判定）与 `tools/inference_mirror.py`（`is_block_return` 三处同步）全部拒绝；已落盘的历史规则安装时会被拒装并标为「不支持：返回 block 的方法…已拦截安装」。
- **系统框架类自动规则中和**：`UnitEngine installRule:` 对 `note` 带 `[全局广告探索]` 的本地规则，类镜像在 `/System/Library/` 或类名前缀 `UI`/`_UI`/`NS`/`WK` 时直接中和停用（15:18 包里 ADS 把 `CMHeadphoneMotionManager` 误判为广告类生成 6 条 Skip）。`NotifyLaunchRuleTouched` 从 `installRule:` 开头挪到「安装成功」处，被拒规则不再触发规则收尾监视器。
- **备用启动跳过闪退加固（LAT / Scout）**：`FLEXingLaunchAdTerminator` 增加 `gLATInFinishSplash` / `gLATInForceTeardown` 重入保护；`FLEXingLATInvokeTypedVoid` 2 对象参数改为第 2 参传 `nil`；`InvokeEndMethods` 对非 delegate owner 不再调用 2 参数方法（`resetWindow` 例外）；单例 getter 枚举与开屏 Manager 候选类跳过 `/System/Library/` 镜像类；调用前落 `launchterm.s1.call` / `s2t.call` / `s2.call` / `ruleexit.call` 面包屑 trace 便于定位末次调用。Scout 的 5 个 UIKit 热路径钩子（`UILabel setText:/setAttributedText:`、`UIButton setTitle:forState:/setAttributedTitle:forState:`、`UIView didMoveToWindow`）与 `FLEXingScoutDeferHookedView` / `FLEXingScoutNotifyLaunchAdUIChanged` 的 block 全部 `@try` 隔离，插件异常不再冒泡到 UIKit。
- 镜像清洗后内置包线索 1,476 → 1,464、先验 621 → 613、类类型 412 → 408（gzip 38,316 B / raw 221,833 B，包版本仍 `2.3.1`）；离线回归 **30,686** 项断言通过、0 失败；未在 macOS 真编译，真机验证需经 Theos / CI。详见 [`Docs/SMART_PACKS.md`](Docs/SMART_PACKS.md)。

**3.9.0 补丁 2：备用跳过 S1 不再伪造 SDK 内部回调 + 规则库启动自检 trace**

- 16:29 七猫实测 trace 显示闪退前最后执行的代码是 LAT S1 的 `UbiXMSplashAdManager -splash_taskDidClose:isSkip:`（首参本应是 SDK 自己的 task 对象，却被塞进了开屏视图）：`FLEXingLATOwnersForAnchor` 不再把单例扫描到的 Manager 登记为 delegate；`FLEXingLATInvokeEndMethods` 对非 delegate / 非 AppDelegate 对象只允许无对象参数的结束方法（如 `resetWindow:animated:`），并拒绝 `on*` / `did*` / `handle` / `notify` / `receive` / `callback` / `event` / `task` 等内部回调形态 selector；`ScoreEndSelector` 坏词表补 `task` / `event` / `cache` / `expired` / `preload` / `download` / `image` / `url` / `handle` / `notify` / `receive` / `callback`（`splash_taskDidClose:isSkip:`、`removeSDWebImageAtURL:`、`removeExpiredSplashData` 均不再被调用）。
- 「启用规则后注入诊断显示无规则」定位工具：`FLEXingRuleStore` 新增 `launchRuleDiagnosticsLineForBundle:` / `localRuleCountForBundle:`，启动 trace 落 `rules.store`（本 App 规则总数 / 启用 / 停用 + 共享文件候选与容器镜像的存在性、大小、mtime、可写性）；零启用规则摘要区分「已有 N 条但全部停用」与「0 条规则」；管理端批量启停落盘失败由静默改为弹「保存失败」提示（旧版界面显示已启用、重启读回旧文件变 0 条）。
- 离线回归 **30,689** 项断言通过、0 失败；未在 macOS 真编译，真机验证需经 Theos / CI。

**3.9.0 补丁 3：开屏黑屏安全闸 + 规则模式收尾提速**

- **黑屏安全闸**：开启备用跳过 + 规则触发某类开屏时，首页还没加载好就被 `ForceTeardown` 隐藏开屏窗口（或 S1 提前 `destroySplashWindow`）→ 整屏黑掉且 AI 分析包报「无法采集当前屏幕」（`nodeCount == 0`）。现在新增 `FLEXingLATAnyHomeContentVisibleExcluding(UIWindow *)`：`destroySplashWindow` 与 `obsWin.hidden = YES` 仅在「除该开屏窗口外另有已加载且可见的首页窗口」时执行，否则记 `launchterm.ruleexit.keep home-not-ready` 保持显示、0.9s 后重试；隐藏后 0.6s 复核仍无首页则恢复窗口（`launchterm.ruleexit.restore`）；排除自身同时避免把「主窗口里藏着规则隐藏的开屏子视图」的主窗口自己隐藏。
- **规则模式慢 ~2s**：规则把开屏广告本体 hidden 后外层开屏壳（普通类名 UIWindow / logo VC）仍在等原生计时，旧版 `FindObstructionWindow` 只看可见视图会判成「无遮挡」，规则收尾监视器空转。现在把「被规则隐藏的满屏开屏视图 + 下面已有首页窗口」也识别为遮挡；监视器节拍 0.4s → 0.2s、`FinishSplash` 间隔 0.55s → 0.28s、遮挡 3 拍（~0.6s，旧版 1.6s）即升级强制收尾，首页未就绪时 0.9s 重试。
- 误加的 `class_getImageName` 返回值 `free` 已在补丁 4 撤销；离线回归 **30,692** 项断言通过、0 失败；未在 macOS 真编译，真机验证需经 Theos / CI。

**3.9.0 补丁 4：取消安全模式 + 修复单开备用跳过闪退**

- **单开备用跳过闪退**：补丁 3 误给 `class_getImageName` 返回值加了 `free((void *)img)`，该字符串归运行时/镜像所有，释放即崩；已恢复为只读判断（不再 `free`）。
- **彻底取消安全模式**：`FLEXingLaunchGuard` 的 `checkStateForBundle:` 恒返回 `Normal` 并自动清除旧版本留下的 `safeMode` / `pending` / `unstableCount` 状态（老设备升级后下一次启动自动恢复，无需手动退出）；`shouldSkipAllRulesForBundle:` 恒返回 `NO`；`isStableForBundle:` 恒返回 `YES`。之前「连续 3 次未到稳定点 → 暂停全部规则 10 分钟」会把用户快速划掉 App / 排查期崩溃误判为规则故障，导致单开规则时显示「已暂停 · 安全模式」、规则一条不注入；现在规则是否生效只由单 App 开关、总开关与逐条启停决定。同步取消 LaunchFlowSkipper 的「上次未稳定本次自动冷却一次」，管理端文案去掉安全模式提示。
- 离线回归 **30,693** 项断言通过、0 失败；未在 macOS 真编译，真机验证需经 Theos / CI。

**3.9.0 补丁 5：清理安全模式废弃代码**

- 补丁 4 取消安全模式后同步清理所有废弃接口与死分支：`FLEXingLaunchGuard` 删除 `FLEXingLaunchGuardState` 枚举与 `shouldSkipAllRulesForBundle:` / `exitSafeModeForBundle:` / `ruleUUIDToDisableForBundle:` / `recordMostRecentRuleUUID:`，改为 `beginLaunchForBundle:`（清旧 `safeMode` 状态 + 标记 pending）与 `markStableForBundle:` / `isStableForBundle:`（仅服务 `launchOnly` 规则清理）；`RuleInstaller` 删除不可达安全模式分支与热重载拦截；`Tweak.xm` / `AdConfigRewriter` / `AdVerification` 移除相关引用；`LaunchFlowSkipper` 整体删除一次性冷却状态机（`launchflow.plist`、`gLFSCooldown`、`gLFSDowngradeNote`、`cooldown`/`downgradeNote` 诊断字段）；同步更新各模块注释与扩展包说明并重建 `.fxpack`（gz 38,307 B / raw 221,820 B）。诊断页对旧 trace 的 `safemode` 字样保留只读兼容显示。
- 离线回归 **30,699** 项断言通过、0 失败；未在 macOS 真编译，真机验证需经 Theos / CI。

**3.9.0 补丁 6：修复全部 L1 规则误报「签名不一致」+ ADS 识别摇一摇/传感器互动广告并可选择屏蔽**

- **修复 L1 签名校验恒差 1**：`FLEXingUnitEngine installRule:` 3.9.0 补丁 5 引入的二次校验把 `method_getNumberOfArguments(method)` 与 `[FLEXingTypeEncoding typeTokensForTypeEncoding:cur].count` 直接比相等——前者是「含 self + `_cmd`、不含返回类型」的个数，后者是「含返回类型 + self + `_cmd` + 用户参数」的 token 数，两者恒差 1，导致所有带 `typeEncoding` 的 L1 方法规则安装时都误报 `signatureMismatch`（规则列表显示「签名不一致」）。现改为 `method_getNumberOfArguments(method) + 1 == runtimeTokens.count`，并继续逐 token 校验参数类型。
- **ADS 识别摇一摇 / 传感器互动广告**：`FLEXingAdControlHeuristics` 新增 `classNameLooksLikeMotionAd:` / `selectorLooksLikeMotionTrigger:` / `motionAdSuggestionsWithLimit:`：按「广告语境（广告词表 / SDK 画像 / 广告 SDK 前缀：CSJ、GDT、BeiZi、QuMeng、UBiX、MVlion、Menta、MSAd、BaiduMob、BDNC…）+ CamelCase 运动/传感器整词（shake / yaoyao / gyro / accelerometer / deviceMotion / motion / twist / tilt / sensor）」识别 App 自身镜像里的摇一摇广告类，排除 `promotion→motion`、`MotionBlur`、`ReducedMotion`、系统 `CMMotionManager` 等误判。ADS 全局探索页专项补扫这些类，把停止传感器监测 / 摇动触发的入口并入方法控制点清单；AI 分析包新增顶层 `motionAd`（classes[].signals / triggers[] / shieldEnabled / recommendations），`ruleGuide` 明确禁止对 CoreMotion 系统类生成规则。
- **可选屏蔽「摇一摇屏蔽」**（默认关闭，按 App 开关）：管理端 App 设置页「Hook 与加载」新增「摇一摇 / 传感器跳转屏蔽」，ADS 页右上角新增「摇一摇」按钮即时切换同一开关（配置键 `AdMotionShieldEnabled`）。开启后 `FLEXingMotionAdShield` 在本 App 进程内把 `CMMotionManager` 的加速度计 / 陀螺仪 / 设备运动启动入口置空实现，并吞掉 `UIResponder -motionEnded:withEvent:` 的 `UIEventSubtypeMotionShake`；关闭 / 撤销授权 / 热重载即还原全部钩子。不写常驻规则、不拦广告展示本身；因会影响依赖传感器的正常功能，必须用户显式开启。
- 离线回归 **30,767** 项断言通过、0 失败；未在 macOS 真编译，真机验证需经 Theos / CI。

**3.8.0：新增智能扩展包（`.fxpack`）与广告识别推理引擎**

- 管理端「导入导出」新增「智能扩展包」入口（`flexing://packs`）：支持包总开关、按 App 覆盖、越狱模板绑定、导出与卸载；包格式 `FLEXing.Pack/v1`（gzip / 明文 JSON，解压上限 64MB），误选 `.fxpack` 会自动转入扩展包安装预览，不污染本地规则。
- 内置整合包 `flexing-smart-pack-cn.fxpack` 随 deb 打包进 `FLEXingManager.app/SmartPacks/`，`postinst` 预写共享目录与初始索引，App 启动自动对齐版本；含 613 个 selector 先验、19 个模式、1,464 条线索与 475 个广告类 / 237 个开屏类画像，**0 条广告拦截规则、0 网络规则**，仅对农行 `com.bankabc.iphonerelease` 的 26 条预置规则与通用手动绑定模板生效；不含 VIP/付费破解、不内嵌 dylib、不执行脚本。
- 推理引擎 `FLEXingAdIntelligenceEngine`：ADS 全局广告探索输出带置信度的方法控制点建议（仅 `>= 90%` 非启动链高置信项默认勾选，绝不自动安装）；智能识别中心从宿主 VC/Cell、响应链、子树与 dataSource/model 对象图推理关键方法，不受类名含 `Ad` 限制，并带生命周期 / 布局 / 支付 / 静音 / 关闭广告等安全黑名单与签名预检。
- 离线量化验证：留一 App 泛化 clean GT 方法召回 83.0%（44/53）、关键类覆盖 87.5%（28/32），开启本 App 线索后召回 100%（88/88），负样本 0 误报。格式与构建命令见 [`Docs/SMART_PACKS.md`](Docs/SMART_PACKS.md)。
- 版本 3.8.0（control / Info.plist / README 徽章+章节）。

**3.7.25：移除「分享到 FLEXing / 用管理端打开」入口，统一改用「导入导出 → 从文件导入」**

- 删除分享扩展 `FLEXingShare.appex`（源码、target、PlugIns 打包、entitlements、postinst 里的扩展说明）与 `Shared/FLEXingShareInbox`；管理端不再注册 `CFBundleDocumentTypes` / `LSSupportsOpeningDocumentsInPlace`，文件管理器的「打开方式 / 分享」里不会再出现 FLEXing。
- 管理端移除文件 URL 的 `openURL` / `launchOptions` 处理、`Documents/Inbox` 扫描、分享收件箱自动导入，以及「导入导出」页的「分享收件箱」行；保留 `flexing://` 路由（network / subscriptions / test）供注入侧 FLEX 面板「在管理端打开」使用。
- 规则导入入口保持为「从文件导入规则」「从剪贴板导入规则」（文件选择器仍按内容自动识别方法规则 / 网络规则并分流）。
- 版本 3.7.25（control / Info.plist / README 徽章+章节）。

**3.7.24：修复分享进来的文件没有扩展名导致只显示文件 URL、打不开/不自动导入**

- 根因：分享扩展从 `loadFileRepresentationForTypeIdentifier:` 拿到的是系统临时文件，文件名可能是无扩展名的随机名；落盘到分享收件箱后没有 `.json` 等扩展名，管理端按扩展名预检时判为不可导入，只弹「文件已保存 / 文件位置：<URL>」，自动导入也被跳过。
- 修复：`FLEXingShareInbox` 新增 `FLEXingShareInboxStoreItemAtURLWithName:nameHint:error:`：优先用分享项 `suggestedName` 命名，仍无扩展名时按文件头魔数补齐（gzip → `.json.gz`、`bplist`/`<plist` → `.plist`、`{`/`[` 开头 → `.json`、其余 → `.txt`）；扩展保存时传入 `provider.suggestedName`。
- 管理端去掉按扩展名硬拦：分享收件箱文件统一走内容分类（`FLEXingClassifyImportedPayload`），自动导入前先按内容判断是否可识别（图片等无关文件不自动弹窗）。
- 版本 3.7.24（control / 两个 Info.plist / README 徽章+章节）。

**3.7.23：分享面板点 FLEXing 即自动导入——不再需要手动点「保存到收件箱」再手动打开管理端**

- 分享扩展进入后自动保存（无需再点按钮），保存成功立即唤起 FLEXingManager 并收起扩展；管理端回前台自动切到「导入导出」并弹出导入预览，体感就是「点 FLEXing 直接跳导入」。
- 唤起管理端按可靠性依次尝试：SpringBoardServices `SBSLaunchApplicationWithIdentifier` → `LSApplicationWorkspace -openApplicationWithBundleID:` → `NSExtensionContext` 私有 `openURL:completionHandler:`（`flexing://import` 路由）；全部失败时才显示「已保存，请手动打开 FLEXing」，文件仍在收件箱、打开后同样自动进预览。
- 新增 `flexing://import` 路由：管理端收到后直接接住分享收件箱最新文件进预览（空 host / `share` 同义）。
- 扩展界面改为状态页：进入即显示「正在导入到 FLEXing」，仅在保存失败时露出「重试」按钮，保留「关闭」。
- 版本 3.7.23（control / 两个 Info.plist / README 徽章+章节）。

**3.7.22：修复分享扩展无法启动（点「分享 → FLEXing」屏幕暗一下弹回、无任何界面）；分享后打开管理端自动进入导入预览**

- 根因：分享扩展 `FLEXingShare.appex` 用 Theos `bundle.mk` 默认参数（`-dynamiclib`）构建，二进制类型是 **MH_DYLIB**；系统拉起 App Extension 是直接 `exec` 扩展二进制，MH_DYLIB 无法执行，所以分享面板里点 FLEXing 后扩展进程瞬间失败、界面闪退回原 App（trace 里也不会有任何记录，因为根本没进入扩展代码）。
- 修复（`FLEXingShare/Makefile`）：`FLEXingShare_DYNAMIC_LIBRARY = 0` 去掉 `-dynamiclib`，并加 `-Wl,-e,_NSExtensionMain` 指定 Foundation 的扩展入口，产出标准 MH_EXECUTE appex。
- 扩展补诊断 trace：`share.ext.load` / `share.ext.saved` / `share.ext.save-failed` / `share.ext.complete`，便于下次确认扩展是否真的被拉起、内容写进哪个收件箱目录。
- 管理端回前台新增 `manager.shareinbox.auto`：检测分享收件箱里最新一条可导入文件，自动切到「导入导出」并弹出导入预览（同一路径只自动弹一次，取消后不反复打扰）；与「用 FLEXing 打开」的 `Documents/Inbox` / `openURL` 交付 3 秒内互斥，避免一次操作推出两层预览。
- 版本 3.7.22（control / 两个 Info.plist / README 徽章+章节）。

**3.7.21：修复全类扫描枚举越界导致的宿主 App 闪退（EXC_BAD_ACCESS / SIGBUS）；延迟规则补装增加 15 秒重扫**

- 修复 `MbapMPaaS` 闪退（崩溃线程 `com.flexpatch.feedad.datafilter`，栈顶 `objc_class::demangledName` ← `FLEXing.dylib`）：`objc_getClassList` 第二次调用返回的是「当前类总数」，可能大于传入缓冲区容量；原代码直接用它作为循环上界，并发新增类时会越界读到垃圾 `Class` 指针，`class_getName` 解引用即 SIGBUS。已在全部 6 处调用点（`FLEXingFeedAdDataFilter`、`FLEXingFeedAdHider`、`FLEXingAdSDKPresets`、`FLEXingLaunchAdTerminator`、`FLEXingMethodAnalyzer`、`FLEXingGlobalAdScoutController`）按容量截断返回数量。
- 规则延迟补装除首屏 2 秒 / 5 秒外，增加 15 秒重扫，覆盖首屏之后才通过 `class_addMethod` 或延迟加载框架出现的方法；仍提示「方法不存在」的规则说明目标 App 当前版本确实没有该方法（逆向插件同样会跳过，不影响已生效的绕过规则）。
- 版本 3.7.21（control / 两个 Info.plist / README 徽章+章节）。

**3.7.20：规则引擎支持返回 JSON 对象字面量（空容器/字典）与通配签名；方法延迟出现时自动重试；越狱绕过规则对齐逆向插件**

- 规则返回值新增 `valueType=9`（JSON 对象字面量）：`value` 写 JSON 文本（`[]`、`{}`、`{"checked":false,"detail":[],"action":0}`），typed 引擎与转发引擎解析后返回真正的 NSArray / NSDictionary。此前对象返回只支持 nil / 字符串字面量，越狱检测 SDK 的信息类方法（应返回空数组/空字典）与代理检测方法（应返回 `{checked,detail,action}` 字典）只能返回 nil，调用方可能把 nil 当成异常/检测命中，导致绕过失败。
- 规则 `typeEncoding` 支持通配 `?`：安装时跳过签名预检，取到目标方法后采用运行时真实签名分派（BOOL/整型返回 0，对象返回 nil 或 JSON 字面量，void 跳过），解决混淆方法签名靠猜导致「签名不一致」装不上的问题。规则模型校验允许 JSON 规则搭配 `?` 签名。
- 修复「方法不存在」不重试：目标方法来自延迟加载的分类 / 动态框架时，以前只标 `methodNotFound` 不再尝试；现在与 `classNotFound` 一样进入待重扫队列，dyld 加载新镜像 / 首屏后自动重试（最多 30 次）。
- 重新生成 `_re_abc/rules.json`（25 条，`com.bankabc.iphonerelease`）：`BLmgPetnGFQjbndi` 5 个信息方法改为返回 `[]`/`{}`，`RiskStub` 两个代理/VPN 检测方法改为返回 `{"checked":false,"detail":[],"action":0}`，应用专属方法统一使用通配签名 `?`，`NSFileManager -fileExistsAtPath:` 与 `UIViewController -presentViewController:animated:completion:` 保持精确签名。
- 外部打开兜底：管理端回前台时扫描容器 `Documents/Inbox`（系统「打开方式 / 共享到 FLEXing」把文件拷进来的位置），发现文件即走同一套自动识别导入链路并在读取后清理；Info.plist 增加 `LSSupportsOpeningDocumentsInPlace`，同时保留原地打开与拷贝到 Inbox 两种方式。
- 版本 3.7.20（control / 两个 Info.plist / README 徽章+章节）。

**3.7.19：「用 FLEXing 打开」外部文件自动识别方法规则 / 网络规则；修复冷启动打开文件偶尔无反应**

- 自动识别：`FLEXingDataViewController` 新增内容分类（`FLEXingClassifyImportedPayload`），读取外部文件（含 `.json.gz` 自动解压）后自动判断是**方法规则**（FLEXing 方法规则 JSON 数组 / 单对象 / `{"rules":[...]}`、Flex3 patches.plist）还是**网络规则 / 订阅**（FLEXing 网络规则与订阅导出 JSON、sing-box JSON，以及 Loon / Surge / Clash / AdGuard / hosts / Dnsmasq 等文本规则）：方法规则切到「方法规则」分页并进预览勾选导入；网络规则切到「网络规则」分页并进网络规则确认导入；无法识别时给出包含支持格式的提示。文件选择器（含分享收件箱导入）同样先自动识别，选错入口也能正确导入。
- 修复「打开文件完全没反应」：`FLEXingAppDelegate` 的 `openImportedFileURL:` 在冷启动 / 转场期间根控制器尚未就绪时以前直接 `return`，现在短间隔重试最多 2 秒并写入 `manager.openfile.received` / `manager.openfile.root-not-ready` 启动 trace；导入链路补充 `manager.importfile.received` / `manager.importfile.classified` / `manager.importfile.read-failed` trace，便于诊断文件是否送达 App 以及被识别成哪类规则。
- 版本 3.7.19（control / 两个 Info.plist / README 徽章+章节）。

**3.7.18：修复宿主越狱检测插件 hook fileExistsAtPath: 导致 FLEX 面板打不开、规则读不到**

- 根因：越狱检测绕过插件（如 ABCJailbreakBypass）会 hook `-[NSFileManager fileExistsAtPath:]`，把路径中含 `/var/jb`、`.jbroot` 等子串的查询一律返回 NO。FLEXing 自身文件（libFLEX.dylib、共享规则/偏好、收件箱等）在 rootless / roothide 下都位于 jbroot 内，`%ctor` 与延迟加载用它检查 libFLEX.dylib 存在性时被误判为不存在，于是跳过 `dlopen`，FLEX 面板无法打开；规则文件、网络规则、启动 trace 的存在性检查也一并失效。
- 修复：`FLEXingConfig` 新增 `FLEXingPathExists` / `FLEXingPathExistsAndIsDirectory`（直接走 `stat(2)`，不经过 NSFileManager），并替换注入侧与管理端自身代码中全部 `fileExistsAtPath:` 存在性检查（Tweak.xm、FLEXingLazyLoadController、FLEXingRuleStore、FLEXingConfig、FLEXingAppConfig、FLEXingNetworkRuleStore、FLEXingAdMemory、FLEXingAdCaseStore、FLEXingShareInbox、FLEXingAppEnumerator）。宿主 App 自己的检测调用仍由绕过插件正常拦截，FLEXing 不再受宿主 hook 影响。
- 版本 3.7.18（control / 两个 Info.plist / README 徽章+章节）。

**3.7.17：移除智能分析跳过与批量启用弹窗提醒；修复测试台列表底部附近开关规则突然下跳；修正交互风险归因（开屏广告控制器生命周期 Skip）**

- 回退画蛇添足：METHODS 智能分析批量添加规则恢复为不跳过任何候选、不追加「交互高风险」计数提示（`FLEXingRuleBridge _commitMethodCandidates:` 移除 `riskSkippedCount` 与跳过分支，结果文案恢复「跳过 N 条（重复 / 不支持）」）；「启用全部非置顶规则」不再弹窗列出可疑规则（`setAllRulesEnabled:forBundleID:` 保留 3.7.16 的置顶排除与空提示，移除 `riskyRules` 收集与提醒弹窗）；使用说明同步去掉弹窗提醒描述。
- 修复测试台列表「离页面底部不太远时手动关规则 / 刷新后突然下跳」：
  - 根因：拨开关（含半自动定位转手动后手动关规则）落盘约 1.6 秒后，回声通知 `rulesDidSync:` 重读规则；由于 `FLEXingRuleChangeFingerprint` 含 `enabled`，而就地刷新没有更新 `lastBuiltRulesFingerprint`，被误判为规则内容变化 → 整表 `reloadData`。`reloadData` 后 `contentSize` 先用 `estimatedRowHeight = 64` 估算，规则行真实高度是 70，列表在底部附近时 `restoreScrollOffset:` 把恢复的 offset 钳到偏小的 `maxY`，页面于是突然下跳；离底部远时不会触发钳制，所以只有底部附近复现。
  - 修复一：`_refreshRulePresentation` 就地刷新可见行 / 分组头 / 概况后同步 `lastBuiltRulesFingerprint`，回声通知走轻量刷新，不再整表 `reloadData`；`setRule:enabled:`（左滑 / 长按菜单开关）也改为与拨开关一致的就地刷新路径。
  - 修复二：实现 `tableView:estimatedHeightForRowAtIndexPath:` 返回与真实行高一致的值（规则行 70、搜索命中行 56），`estimatedRowHeight` 同步改为规则行高，任何 `reloadData` 路径都不会再因估算高度偏小在底部附近钳小 offset。
- 修正交互风险归因：实测导致「页面无法划动点击」的不是上一轮推测的 contentOffsetY / cellHeight / 触摸手势类规则，而是对 `TBCCommercialAdSplashViewController` 的 `beganSplashAd`、`init`、`splashAdProcessFinishedWithAnimation:` 任意一条做 Skip（均为置顶规则）——开屏广告流程被打断，开屏页或透明遮罩 / 窗口残留在最上层吞掉触摸。`interactionRiskWarning` 改为优先识别：L1 对 `init` / `initWith…` 做 Skip / 覆盖返回值；对含 splash / beganAd / adProcess / processFinished / adFinished 等开屏广告流程方法做 Skip / 覆盖；对 `*ViewController` / `*Controller` 的生命周期方法（loadView、viewDidLoad、viewWillAppear:、viewDidAppear:、viewWillDisappear:、viewDidDisappear:、viewDidLayoutSubviews、dealloc 等）做 Skip / 覆盖。AI 分析包 `ruleEffects.interactionWarnings`、`evidenceFusion.questions[actionRisk]`、`coverage.recommendations` 与说明文字同步改为优先提示这类生命周期 / 开屏收尾风险；该预判只用于导出分析包归因，不阻止安装、不跳过智能分析候选、不弹窗。
- 版本 3.7.17（control / 两个 Info.plist / README 徽章+章节）。

**3.7.16：批量启停与半自动定位排除置顶规则；AI 分析包增加交互风险归因并修复导出卡顿；智能分析跳过会破坏滚动 / 触摸的候选**

- 范围调整：测试台分组头菜单「启用全部规则 / 关闭全部规则」改名为「启用全部非置顶规则 / 关闭全部非置顶规则」，只切换非置顶规则，置顶规则保持原状；`FLEXingRuleStore` 新增 `applyEnabled:toNonPinnedRulesForBundle:`（`_applyEnabledLocked` 增加 `skipPinned` 参数）。半自动定位开始 / 继续 / 取消 / 结束各路径统一只处理非置顶规则；只有置顶规则时给出明确提示，不再静默无反应。
- 交互风险预判：`FLEXingRule` 新增 `interactionRiskWarning`，识别可能破坏页面滚动 / 触摸 / 选择的规则（覆盖 `contentOffsetY` / `cellHeight` / 分组头尾高度 / `numberOfRows` 返回 0、关闭 `userInteractionEnabled` / `scrollEnabled` / `allowsSelection`、跳过触摸 / 手势清理与布局方法、对通用 `UIView` / `UIWindow` / 模态容器链 `UIDropShadowView` / `UITransitionView` 做隐藏或禁用交互等）。
- 批量启用提醒：点「启用全部非置顶规则」时若包含上述高嫌疑规则，弹窗列出前几条名称与目标类，提示先停用这些规则再复测。
- 智能分析防呆：METHODS 智能分析批量添加规则时直接跳过交互高风险候选，并在结果里计数提示，不再生成「置0 contentOffsetY / cellHeight」「跳过 removeSimulateTouchGestureHandler」这类会弄坏整页交互的规则。
- AI 分析包归因：`ruleEffects` 新增 `interactionWarnings`（覆盖全部规则，不受 `rules` 明细条数上限影响）、`summary`（总数 / 启用 / 停用 / 置顶 / 交互风险 / Cell 风险计数），`rules[]` 增加 `pinned` 与 `interactionRisk`；`evidenceFusion.questions[actionRisk]`、`evidenceSummary`、`coverage.recommendations` 同步纳入交互风险；`note` 说明「规则禁用时命中数为 0 属正常，要归因请启用后复现或直接看 interactionWarnings」。同时修复 `rules` 明细 300 条上限会漏掉排在后面的危险规则（如「隐藏 UIView（仅此处）」）的问题。
- 导出卡顿修复：去掉 `dataForBundle:` 里对 10 万+ 字典的 `isValidJSONObject:` 全量预校验（只在序列化失败时才走安全化兜底，且兜底保留已加载类 / 详细类数组不被 3000 条上限截断）；序列化改用 `NSJSONWritingWithoutEscapingSlashes` 并在 `QOS_CLASS_UTILITY` 后台线程 + `@autoreleasepool` 执行；生成期间保持计时器与提示更新、禁用导出按钮防止重复采集，不再停在「正在生成 JSON 文件…」像卡死。同步瘦身 JSON：方法行去掉重复的 `implementationImagePath`（约 5 MB，类级 `imagePath` / `isSystemImage` 保留在 `detailedClasses[]`），`loadedClasses` 中系统类省略 `imagePath`（约 4 MB，附 `loadedClassesNote` 说明），单包体积由约 32 MB 降到约 22 MB。
- 使用说明同步更新批量启停 / 半自动定位范围与交互风险提醒。
- 版本 3.7.16（control / 两个 Info.plist / README 徽章+章节）。

**3.7.15：修复「启用全部规则后实际仍只有半自动定位转手动时开启的规则生效」，批量启停自动清除半自动定位记录**

- 行为调整：测试台分组头菜单点「启用全部规则 / 关闭全部规则」时，自动清除该 App 的半自动定位进度记录（`FLEXingRuleBisectSession_<bundleID>`，含「转手动测试」留下的 manual 记录）；若该 App 当前正有进行中的定位会话，一并结束并重置内存状态。菜单不再残留「继续半自动定位（剩余 N 条）」，也不会因误续定位把启停改回旧的二分分组。
- 修复一：`setAllRulesEnabled:forBundleID:` 通过新增的 `FLEXingRuleStore markEnabledStateDirty` 强制把当前内存整表标记为待落盘。即使内存里已经全是目标状态（例如共享规则文件此前被其它进程或旧镜像改回了旧分组），点「启用全部规则」也会重新写盘并广播 `FLEXingRulesChangedNotification`，不再出现「页面显示全部启用、目标 App 仍是旧分组」且再点也无反应的死锁。
- 修复二：注入进程 `persistCurrentRulesWithError:` 在共享目录不可写、但容器镜像写成功时也清除「待落盘启停」标记（之前只在共享写成功时清除，标记会永久卡在 YES，之后每次 `reloadFromDisk` 都拿内存里的旧 `enabled` 覆盖共享文件里新读到的规则）。
- 修复三：注入进程 `reloadFromDisk` 发现共享文件修改时间晚于本进程最近一次启停改动时，丢弃内存里已过期的待落盘标记，以共享文件为准。
- 使用说明同步补充「启用 / 关闭全部规则会结束定位并自动清除进度记录」。
- 版本 3.7.15（control / 两个 Info.plist / README 徽章+章节）。

**3.7.14：修复「半自动定位转手动后再启用全部规则，页面显示全部启用但实际只有转手动时开启的规则生效」**

- 根因：注入进程读规则时会把目标 App 沙盒里的进程本地镜像（`Library/Preferences/com.roothide.flexpatch.rules.json`）无条件按 UUID 覆盖到共享规则之上，不看两份文件谁更新。目标 App 在 FLEX 面板里保存过规则（例如用 Explorer 添加规则、或转手动测试时在面板里拨过开关）后镜像里就留下了当时那份 `enabled` 旧快照；管理 App 后来在共享文件里「启用全部规则」时，注入进程热重载读到的仍是镜像里的旧启停状态，于是只有镜像里当时开着的那几条生效。同时管理端容器导入在「导入条数 0」时直接返回、不清理旧镜像，旧镜像会一直留着继续覆盖共享文件。
- 修复一：`FLEXingRuleStore` 的 `_loadRulesFromCandidates:localPath:` 比较共享文件与本进程镜像的修改时间，只有镜像比共享文件更新（注入侧刚在 FLEX 面板里改动、共享目录写不进去）时才用镜像覆盖共享规则；共享文件更新时整份忽略旧镜像，以共享文件为准。
- 修复二：管理端 `importRulesFromApplicationContainersDetailed` 在导入 0 条（镜像与共享一致或镜像更旧）时也顺手删除容器镜像，避免旧快照残留继续干扰注入侧与复活已删除规则。
- 版本 3.7.14（control / 两个 Info.plist / README 徽章+章节）。

**3.7.13：修复首页已添加应用图标「打开后要过一会儿才显示」**

- 根因一：首页首次刷新时应用信息（含 `.app` 路径）还在后台扫描，图标请求只带 `nil` 路径发出，直接跳过本地文件快路径，落到 `LSApplicationProxy iconDataForVariant:` / UIKit 私有图标接口 / SpringBoardServices 等慢速兜底链；多款应用并发时每个都要走完整条链，图标因此要等数秒才陆续出现。
- 根因二：启动预热与首页刷新同时触发 `FLEXingAppEnumerator installedApplications` 时会各自跑一遍全量目录扫描，两份扫描互相拖慢应用信息到位时间。
- 修复：`FLEXingAppEnumerator` 用串行队列合并并发扫描（后到调用直接命中缓存），新增 `bundlePathForBundleIdentifier:` 单应用路径快速查询（先查枚举缓存，再走 `LSApplicationProxy.bundleURL`）；首页图标后台任务在路径为空时先快速解析真实 `.app` 路径再交给图标加载器，优先走本地 PNG / `Assets.car` 快路径。
- 图标加载器 `FLEXingIconFromBundleAssets` 补充读取 Info.plist 的 `CFBundleIconName` / `CFBundleIconFiles` 作为资源名候选，资源目录型 App 不再全部落到慢速兜底链。
- 首页图标加载改为令牌化请求：应用信息到位后作废旧请求并按真实路径重载，占位图按真实应用名重建；单次失败会用最新路径立即重试，仍失败最多自动补试 2 次（间隔 0.8s），避免某次过早请求失败后长期停在文字占位。
- 版本 3.7.13（control / 两个 Info.plist / README 徽章+章节）。

**3.7.12：修复 3.7.11 方法搜索页编译错误**

- `FLEXingMethodPickerController.m` 中 `lastTokenC` 的回退值误写成 Objective-C 字符串 `@""`，与 `const char *` 类型不兼容导致 arm64 编译失败；改回 C 字符串 `""`。

**3.7.11：修复方法搜索页搜索卡顿、保存规则后返回按钮数秒无响应，并过滤 FLEX 自身类**

- 过滤自身类：方法搜索页枚举类列表时排除本 tweak / FLEX 自身的类（`FLEXing*`、`FLEX*`、`FlexPatch*`，以及镜像位于 `FLEXing.dylib` / `libFLEX.dylib` 的类），搜索类名或方法名时不再出现 `FLEXing...` 这些自己的类和它的一堆方法。
- 搜索卡顿优化：后台搜索队列改为 Utility QoS，去抖 0.12s→0.20s；单关键词查询用 C 字符串预筛直接判定，不再为每个候选方法建数组走通用层级匹配；同一查询词 + 同一范围（如从快速确认页保存后返回、搜索框重新聚焦）直接复用已有结果，不再重跑全量类/方法扫描；输入过程中结果未变时不再反复 `reloadData`。
- 保存后返回卡顿优化（主线程热重载减负）：热重载时若 L2/L3 视图规则未变化（只新增/修改了 L1 方法规则），跳过 deferred/persistent 钩子整套卸载重装和整棵可见视图树的递归重扫；网络规则引擎 `reload`（读规则文件、重建 matcher、生成 WebKit 规则 JSON）改到后台队列；`FLEXingHitReporter startForBundle:` 同一 App 定时器已运行时不重复停表 + 同步写盘 + 重建；`FLEXingFeedAdDataFilter` 热重载触发的全类扫描 10 秒内限流一次；规则落盘整表只序列化一次（镜像与共享文件写同一份 JSON）。
- 版本 3.7.11（control / 两个 Info.plist / README 徽章+章节）。

**3.7.10：修复方法搜索页后台扫描类时触发 WebKit 非主线程初始化导致的闪退**

- 根因：`FLEXingMethodPickerController` 的后台搜索队列 `com.flexing.methodPicker.search` 会遍历全量类并构造方法条目，条目里的 `ownerClass` 是 `weak Class` 属性，赋值会调用 `objc_storeWeak`。当搜索词命中系统 WebKitLegacy 的类（例如搜 `ad` 命中 `UIWebDocumentView` 等）时，这个弱引用写入会触发该类的首次 `+initialize`；`+[UIWebDocumentView initialize]` 会去初始化 WebKit，而 `StartWebThread()` 要求在主线程执行，在后台队列上直接 `WTFCrashWithInfo` → `SIGTRAP`（崩溃日志 faulting thread 为 `com.flexing.methodPicker.search`）。
- 修复：`_FLEXingMethodEntry.ownerClass` 由 `weak` 改为 `assign`。`Class` 对象本身不会被释放，不需要弱引用；这样后台搜索只读取运行时方法列表，不再产生任何 `objc_storeWeak` 调用，也不会在非主线程触发任意类的 `+initialize`。
- 版本 3.7.10（control / 两个 Info.plist / README 徽章+章节）。

**3.7.9：修复「仅此 App 启停」覆盖表被其它 App 的旧镜像整表替换，以及写入后立即回读旧快照导致的开关弹回**

- 真正根因（3.7.5~3.7.8 未覆盖）：每个 App 容器镜像里都带一份**完整的** `appOverrides` 覆盖表，但那份表只是该 App 上次读盘时的**旧副本**。管理端导入时如果拿某个镜像当权威快照并「整表替换」覆盖表，该镜像里**别的 App** 的旧条目（例如 `bundle=X, rule=K, NO`）就会把 X 刚切换好的开关覆盖回关闭。谁的镜像恰好更新取决于时序，所以「只有部分 App 出问题」「删规则重加也没用」「怎么点都自动关闭」。
- 修复一：容器镜像按**属主 App** 归属（`LSApplicationWorkspace` 的 `bundleIdentifier`，目录扫描兜底读容器元数据 `MCMMetadataIdentifier`）。导入时每份镜像的覆盖表**只替换它自己那个 App 的那一份**（`_replaceOverridesLockedForBundle:map:`），其它 App 的覆盖原样保留，彻底消除跨 App 互相覆盖。
- 修复二：`reloadFromDisk` 增加「本进程写入优先」判定 —— 本进程最近一次成功写盘后（`lastWriteStamp`），若磁盘上没有任何比该次写入更新的快照，直接沿用内存，不再重读。此前 FLEX 面板切换开关后立刻 `reloadFromDisk`，会被并发导入的中间态 / 同时间戳的旧文件回读成旧值，于是开关弹回并弹出「启停未生效 / 被另一份较新的快照覆盖」。现在切换后内存即权威，开关稳定保持，随后由管理端导入收敛到共享文件。
- 修复三：管理端导入的基准时间取「共享文件全部候选」与「本进程刚写入的快照时间」的较大值，避免刚在管理端改完就被更旧的镜像判成过期。
- 版本 3.7.9（control / 两个 Info.plist / README 徽章+章节）。

**3.7.8：修复管理端导入把共享快照时间刷成 now 导致「FLEX 面板开关打开后又被旧状态压回关闭」**

- 根因：管理端 `importPendingRulesFromContainers` 导入容器镜像后写共享文件时，`_snapshotDictionaryLocked` 用「当前时间 now」作为新 `savedAt`（比刚写入的容器镜像还新）。注入侧下一次 `reloadFromDisk` 会认为共享文件是更新的一份，于是用导入前的旧状态（旧 enabled / 旧 `appOverrides`）把刚打开的开关压回去；而它自己写出的新镜像又因为比共享文件旧，被后续导入永久忽略 → 无论重试多少次、删除重加都没用，且只影响有残留覆盖 / 镜像的 App。
- 修复：`_snapshotDictionaryLocked` 支持指定 `savedAt`，管理端导入落盘沿用「参与合并的最新快照时间」（共享文件与镜像里的最大时间戳），不再把导入时刻写成新快照时间；注入侧刚写入的镜像始终保持最新，管理端导入后共享文件与镜像时间一致，仲裁结果稳定。
- 容器扫描排除共享文件本身：系统 App 的 `dataContainerURL` 可能是 `/var/mobile`，拼出的镜像路径正好是共享文件；之前会把它当镜像读取，导致每轮同步都误判有镜像而写盘，甚至可能把共享文件当镜像删掉。
- 旧镜像整份忽略：比共享文件旧的镜像不再合并 / 补规则，避免已删除的规则被旧镜像补回（「删除规则没用」）。
- 新建开启规则时清理同键残留覆盖：`saveLocalRule:` 对新建规则（或规则自身 enabled 变化）统一清理各 App 旧覆盖，避免重新添加后仍被旧覆盖关着。
- 管理端网络规则同步改串行队列，导入完成后再解除排队标记，期间到达的 Pending 通知补跑一轮，避免并发导入读到过期基准时间互相覆盖。

**3.7.7：修复同键重复规则导致的「管理端已开启、FLEX 面板仍关闭 / 开关弹回」并加固同步竞态**

- 3.7.6 后仍有反馈复现，且 FLEX 面板弹出「规则状态被另一份较新的规则快照覆盖」提示。复查定位到：
  - **同一条规则被重复保存成多条**：管理端「新建网络规则」保存时只按 UUID 替换，不按去重键去重；同一域名 / 作用域反复添加（或在管理端与 FLEX 面板各加一次）会在存储里留下多条去重键相同、UUID 不同、启停状态不同的规则。FLEX 面板会把它们逐条列出，只切换其中一条时另一条仍是关闭，校验按去重键命中的又可能是另一条，于是表现为开关弹回并提示被快照覆盖。现在：`reloadFromDisk` 会按去重键合并重复规则（保留更新时间较新的一条，启停取并集）；`saveLocalRule:` 遇到同键规则复用已有 UUID 覆盖，不再新增重复项；`effectiveRulesForBundle:` 也按去重键去重；切换专属规则时同键规则一并同步。
  - **同步竞态**：管理端 `importPendingRulesFromContainers` 扫描全部容器镜像耗时较长，若扫描期间注入侧 / 管理端刚写了更新的共享文件或镜像，导入结束时会用旧合并结果覆盖共享文件，并删掉刚写入的新镜像。现在导入写盘前重新核对共享文件快照时间，发现期间被更新则放弃本次写盘并保留镜像；导入后只删除与实际读到的版本时间一致的镜像，新镜像留给下一轮导入。
  - **savedAt 单调性**：`_snapshotDictionaryLocked` 生成的 `savedAt` 现在严格大于本进程已见过的最大快照时间（读取时记录），保证刚写入的修改在共享文件 / 容器镜像仲裁里一定是最新的一份。
- FLEX 面板切换规则后若实际生效状态仍不一致，会立即用更新的快照重放一次写入再校验；仍失败时 `netrules.toggle.mismatch` 注入诊断日志会附带 `where/enabled/scope/override/sharedAt/mirrorAt/usedMirror/sharedPath` 完整现场（`FLEXingNetworkRuleStore.diagnosticsSummaryForBundle:ruleKey:`）。
- 提示文案保留，用于极端情况下（如磁盘权限异常）明确告知用户。

**3.7.6：继续修复「管理端规则已开启、FLEX 面板里显示关闭且打开后自动关闭」**

- 3.7.5 之后仍有用户反馈同样现象，复查确认还有三处会直接造成该表现：
  - **专属规则的残留覆盖压住开关**：`appScope == 当前 App` 的规则在 FLEX 面板 / 管理端 App 规则页切换时，原逻辑只改规则自身 `enabled`，从不清理 `appOverrides` 里该 App 的旧覆盖；而解析生效状态时覆盖又优先于规则自身 `enabled`。一旦该 App 存在同键的旧停用覆盖，开关就会「一拨立刻弹回关闭」。现在：专属规则只认自身 `enabled`（解析与持久化都忽略 / 清理对应覆盖），`_applyRuleEnabledLocked:` 在专属分支会同步删掉该 App 残留覆盖。
  - **按 UUID 查找失败导致开关弹回**：`_applyRuleEnabledLocked:` 原来只按 `ruleUUID` 找存储里的规则，镜像合并换过 UUID 或旧数据缺 UUID 时返回 NO，界面表现为「保存失败」并弹回。现在按 UUID 找不到时用 `dedupeKey` 兜底匹配。
  - **文件 mtime 比较不可靠**：注入侧与管理端用文件修改时间判断共享文件 / 容器镜像哪份更新，在原子写、同秒写入、多挂载点候选路径下会平局或倒挂；管理端写盘还只写第一个可写候选路径，可能出现管理端写 A 路径、注入进程读 B 路径。现在每份快照写入 `savedAt`（Unix 秒、双精度）并按快照内时间比较（旧文件回退 mtime），写共享文件时把全部候选路径写一致。
- 管理端「网络规则管理」页的总开关（`setRuleEnabled:uuid:subscriptionID:error:`）与编辑保存（`saveLocalRule:`）在规则自身 `enabled` 发生变化时，同步清掉该规则在各 App 的旧覆盖，保证「管理端开启」就是「所有 App 实际生效」；未改总开关时保留各 App 的独立覆盖。
- 所有会落盘的写操作（含订阅更新、导入合并、批量启停）统一改为落盘前先 `reloadFromDisk`，避免注入侧 / 管理端用过期内存快照覆盖另一侧刚写入的状态。
- FLEX 面板切换规则时新增 `netrules.toggle` / `netrules.toggle.mismatch` 注入诊断日志（bundle、uuid、dedupeKey、作用域、期望值、结果），若写入后实际生效状态仍不一致会明确提示，不再无声弹回。

**3.7.5：修复部分 App 网络规则「管理端已启用、FLEX 面板里打开后自动关闭且不生效」**

- 现象：有的 App 在管理端规则是启用状态，但目标 App 的 FLEX 面板「网络规则」里该规则开关是关的；在 FLEX 面板里打开后开关立刻弹回关闭，规则始终不生效。
- 根因（`FLEXingNetworkRuleStore` 的注入侧 / 管理侧同步口径不一致，三处叠加）：
  - 注入侧 `reloadFromDisk` 把容器镜像**无条件叠加**在共享文件之上：镜像里的旧 `enabled` 覆盖共享文件里管理端刚打开的状态；镜像里的旧 `appOverrides` 也逐键叠加在共享覆盖表上。
  - 「仅此 App 启停」覆盖表只有「叠加合并」没有「删除」：在 FLEX 面板里把全局规则打开，本质是从覆盖表里删掉该 App 的停用 override 并写回镜像；注入进程通常写不了共享文件，重载时共享文件里旧的 `override = NO` 又叠回内存 → 实际生效状态仍是停用，开关自动弹回关闭，且管理端导入镜像时同样是叠加合并，这条停用 override 永远删不掉。
  - 开关落盘前不重新读盘：注入侧内存若落后于共享文件，落盘会用旧快照把管理端改动写回去。
- 修复：
  - 注入侧 `reloadFromDisk` 改为「谁新听谁」：共享文件与容器镜像各是一份完整快照，同一条规则的 `enabled` 与整张 `appOverrides` 覆盖表以 mtime 更新的那份为准；较旧文件只补它独有的新规则（保证 FLEX 面板新增的规则不丢），不再把旧 override / 旧 enabled 叠回来。
  - 管理端 `importPendingRulesFromContainers`：先收集所有容器镜像，比共享文件新且 mtime 最大的镜像作为权威快照——采用它的 `enabled` 并**整表替换** `appOverrides`（删掉的 override 才真正消失）；其余镜像只补新规则，不覆盖已有规则的启停。
  - `setRuleEnabled:forRule:bundleID:error:` / `setRulesEnabled:forRules:bundleID:error:` / `setRuleEnabled:uuid:subscriptionID:error:` / `saveLocalRule:` / `deleteLocalRuleWithUUID:` 落盘前先 `reloadFromDisk`，避免用过期内存快照覆盖共享文件的最新状态。

**3.7.4：修复 WebView 网络规则编译失败（netrules.webview.compile.failed / WKErrorDomain 6）**

- 现象：注入诊断出现 `netrules.webview.compile.failed 未能完成操作。（WKErrorDomain 错误 6。）`，WebView 层 `WKContentRuleList` 整份规则列表编译失败，网页子资源拦截完全不生效（诊断页「WebView 规则」显示「未编译」）。
- 根因：`WKContentRuleList` 的 `url-filter` 并不是完整正则，而是 WebKit `URLFilterParser` 解析成确定自动机的 ASCII 受限子集：不支持 `|` 分支、`\d` / `\w` / `\s` 等内置字符类、`\b`、反向引用、环视与内联修饰符 `(?i)`、`{n,m}` 量词、非 ASCII 字符；`^` 只能在整个 filter 最开头、`$` 只能在最末尾；且不能匹配空串（`.*` / `a*` 会被判为 MatchesEverything）。只要有一条 `url-filter` 不被接受，整份列表就编译失败（WKErrorDomain 6）。我们生成的域名 / 域名后缀规则写成 `^https?://host(:[0-9]+)?([/?#]|$)` 含 `|` 分支，**每条域名规则都会让编译失败**；关键词规则含中文（非 ASCII）、URL 正则规则直接透传 ICU 正则（`|` / `\d` / 环视 / `{n,m}` 等）也会触发。
- 修复（`Shared/FLEXingNetworkRuleModel`）：
  - 域名 / Hosts 精确规则改为 `^https?://host([:/?#].*)?$`，域名后缀规则改为 `^https?://([^/?#:]*\.)?base([:/?#].*)?$`：用「可选分隔符 + `.*` + 行尾锚点」代替 `|` 分支，保持「精确主机 / 基域名及全部子域名」语义，且不会误匹配 `example.com.evil.com` 或跨进路径 / 查询。
  - 关键词规则：ASCII 部分照旧转义正则元字符，非 ASCII 字符（如中文）按 URL 中的 UTF-8 百分号编码（`%XX`）写入，配合大小写不敏感匹配 URL 里实际的编码形式。
  - URL 正则规则：新增 `FLEXingNetURLFilterSupportedByWebKit` 按 WebKit 同一套语法做保守校验，不支持的规则整条跳过（仍由 DNS / NSURLProtocol 层生效），不再一颗老鼠屎拖垮整个 WebView 规则列表；非 ASCII 域名（IDN）同样跳过。
- `FLEXingNetworkAdBlocker`：编译失败日志补充 `domain=` / `code=` / `len=` 便于定位；失败后清掉本次 JSON 去重记录，后续 reload 会重新尝试编译，而不是被去重逻辑永久跳过；同时修正「编译失败后清空规则」时旧列表摘除被早退跳过的边界。

**3.7.3：修复「拦截此域名后缀」对随机前缀子域名不生效**

- 根因：网络监控页 / 网络规则页对某条记录点「拦截此域名后缀」时，直接把该条记录的完整主机名（如 `123456.xxx.com`）当作后缀规则，结果只拦截 `123456.xxx.com` 自身及其子域名，同一广告域下换了随机前缀（`789012.xxx.com`）就不再命中，看起来像「拦截域名没效果」。
- 修复：新增 `FLEXingNetworkSuffixPatternForHost`（`Shared/FLEXingNetworkRuleModel`），按基域名（eTLD+1）推导后缀规则内容：`123456.xxx.com` → `xxx.com`，`a.b.example.com.cn` → `example.com.cn`，IP / 单标签主机原样保留；网络监控页与网络规则页的「拦截…后缀」一键添加改为使用基域名，菜单标题同步显示实际生效的后缀（如「拦截 xxx.com 后缀（含全部子域名）」）。
- 规则编辑页（管理端新建 / 编辑网络规则）按当前类型动态显示内容占位提示（域名后缀显示「同时匹配 example.com 与全部子域名」），页脚补充后缀规则匹配范围说明；手动填写 `123456.example.com` 作为后缀时仍按字面后缀生效，不做隐式改写。
- 重新核查并加固域名拦截执行链（此前「感觉没作用」的几处真实缺口）：
  - NSURLSession 覆盖：只靠 `+[NSURLProtocol registerClass:]` 对 NSURLSession 并不可靠（会话配置的 `protocolClasses` 在创建时已定型，App 早期创建的会话或显式设置过 `protocolClasses` 的配置不会带上本协议）。新增 `-[NSURLSessionConfiguration protocolClasses]` 钩子，把所有配置的协议列表最前面插入拦截协议（不命中时返回 `NO` 继续走系统协议），保证 NSURLSession 与 NSURLConnection 两条路都被覆盖；同时支持 `ws` / `wss`。
  - DNS 钩子：`MSHookFunction` / `getaddrinfo` 符号暂时缺失时不再永久标记已安装，后续每次 reload 重试；补充挂钩 `gethostbyname`，覆盖老式解析路径。
  - WebView 层：`WKContentRuleList` 编译完成后自动补挂到已存在的在屏 WKWebView（规则往往是 App 运行中才添加，旧 WebView 之前拿不到规则列表）；规则变更时先 `removeContentRuleList:` 旧列表再挂新列表，清空规则时摘掉旧列表，避免删掉的拦截残留。
  - 诊断可视化：`FLEXingNetworkFilterRuntime +diagnosticsSummary` 汇总「拦截引擎是否运行 / 当前 App 是否授权 / 生效规则与拦截规则数 / DNS 钩子是否安装 / NSURLSession 是否注入 / WebView 规则是否编译」，显示在 FLEX「net」网络监控页状态头与「网络规则」页首节页脚，便于直接在设备上确认每一层是否就绪。

**3.7.2：修复 ads 潜在广告类加入规则后列表不刷新；网络规则页补齐手势多选；不可选行不再出现勾选框**

- ads（全局广告探索）「潜在广告类」加入规则后原列表不变化：根因是清扫阶段把「属于启动链路 / 已有方法根治」的类级规则抑制套用到了潜在广告类上，用户勾选的静态候选被静默跳过；现在该抑制只作用于当前界面真实出现的视图项，潜在广告类勾选后必定生成 L2 类级规则。保存后立即按 store 内存快照重算「已加入」状态、清掉已加入行的勾选、刷新页头摘要与分区标题里的「已加入 N」，不再依赖 0.15s 后的热重载通知；完成弹窗如实列出「已有规则被跳过 / 无法生成被跳过」条数，全部已存在时不再显示「新增 0 条」的含糊成功文案。
- 规则存储（`FLEXingRuleStore`）保存失败不再假装成功：注入进程共享目录与容器镜像两边都写失败时 `saveLocalRule:` / `saveLocalRulesMerged:` 返回 `NO` 并带出错误，避免调用方提示成功、随后热重载读回旧文件把刚加的规则抹掉。
- 网络页补齐手势批量选择：FLEX 面板「网络监控」页支持两指按住记录拖动进入多选并连续勾选；管理端「网络规则」页（含订阅过滤模式）新增右上角「选择」/「完成」、两指拖动自动进入多选、编辑态隐藏开关可沿勾选框滑选、底部工具栏批量启用 / 停用 / 删除（本地规则与订阅规则分别走批量接口，订阅规则删除记入删除记录）。
- 举一反三修复多选列表里不可选行仍出现勾选框：ads 页（证据分区 / 已加入 / 仅停用 / 冲突 / 低分数据层 / 混合宿主 / 启动链路抑制行，`canEditRow` + `willSelect` + `shouldIndent` 与勾选框、全选、计数同一口径）；「从 Explorer 选取方法」方法列表（签名完全无法安装的方法不可勾选、不参与全选 / 计数 / 批量添加）；方法选择树批量态（类行 / 占位行不出现勾选框）；测试台方法规则列表（仅规则行可勾选，App 搜索行 / 跨 App 命中行 / 占位行不出现勾选框）；单 App 设置页（编辑态非规则分区行返回 `nil`）；全局类批量选择（空态行 / 「显示全部低分候选」行不可勾选）；子视图选择器与智能方法选择器（占位行 / 已释放行不可勾选、不显示箭头）；网络监控页（规则入口行 / 空态占位行不出现勾选框）。

**3.7.1：首页运行状态卡只展示已启用规则**

- 首页「运行状态」状态卡移除「规则总数」指标，改为「已授权 App / 已启用方法规则 / 已启用网络规则」三列；方法规则含订阅导入的方法规则，网络规则含本地规则与启用订阅里启用的条目。
- 状态卡下方网络状态行不再显示网络规则总数，只显示订阅数量与更新失败数（无订阅但有本地规则时显示「仅本地规则」）；同步收紧卡片内间距并把表头高度由 196 调整为 172。

**3.7.0：订阅源自动区分网络规则与方法规则**

- 订阅刷新（`FLEXingNetworkSubscriptionManager`）按内容自动识别类型：JSON 数组 / `{"rules":[...]}` / `{"methodRules":[...]}` / 单条规则对象且带 `bundleIdentifier` 与方法规则特征字段（`className` / `selector` / `layer` / `action` / `ruleUUID` / `schemaVersion`）→ 按方法规则解析；Flex3 `patches.plist`（二进制 / XML plist）→ 按方法规则解析；其余文本 / JSON 走既有 `FLEXingNetworkRulesFromText` 解析网络规则；同一份订阅里同时包含 `networkRules` 与方法规则时两者都导入。更新结果提示分别显示「网络规则 N 条 · 方法规则 M 条」。
- 方法规则模型（`FLEXingRule`）新增 `FLEXingRuleSourceSubscription` 来源枚举与 `subscriptionID` / `subscriptionName` 字段（`toDictionary` / `fromDictionary` / `compactDictionary` 持久化）；`FLEXingRuleStore` 重载时保留订阅来源与归属，容器镜像导入与进程本地镜像合并不再复活共享文件里已移除的订阅规则。
- 规则存储新增 `replaceSubscriptionRules:subscriptionID:subscriptionName:subscriptionEnabled:deletedKeys:error:`（按 `deduplicationKey` 保留已有规则的 UUID / 启停 / 置顶，按订阅整体替换，一次落盘、失败回滚）、`deleteSubscriptionRulesWithID:error:`、`applyEnabled:toSubscriptionRulesWithID:` 与订阅规则查询 / 计数方法；订阅开关同步启停其方法规则，删除订阅同时移除其方法规则，订阅改名同步更新方法规则的订阅名；「创建副本」明确落为本地规则，不继承订阅归属。
- 订阅模型（`FLEXingNetworkSubscription`）新增 `deletedMethodRuleKeys`：用户删除订阅方法规则时由 `FLEXingRuleStore` 删除路径记录去重键，后续更新跳过，订阅详情「清除已删除记录」同时清空网络与方法规则删除记录；`mergeSubscriptions:` 合并两侧删除记录。
- UI：订阅详情「规则数量」显示网络 / 方法条数与启用数，有方法规则时新增「查看方法规则（N 条）」入口（逐条启停、左滑删除）；订阅列表显示网络 / 方法数量；测试台方法规则列表对订阅规则显示「订阅」标记；添加订阅弹窗与页脚说明同步更新。导入导出页的方法规则导入仍统一转为本地规则并清空订阅归属。

**3.6.9：方法规则左滑移除「副本」；订阅网络规则支持删除**

- 测试台方法规则左滑操作只保留「删除」「置顶 / 取消置顶」，移除「副本」（长按菜单里的「创建副本」保留）；同步更新页脚与使用说明文案。
- 订阅网络规则支持删除：`FLEXingNetworkSubscription` 新增 `deletedRuleKeys`（按去重键记录用户删除过的订阅规则，随订阅持久化）；订阅更新、合并导入与重新加载都会跳过这些键，删掉的域名 / IP 规则不会被下次更新带回来。存储新增 `deleteSubscriptionRuleWithUUID:subscriptionID:error:`、`deleteSubscriptionRulesWithUUIDs:subscriptionID:error:` 与 `restoreDeletedRulesForSubscriptionID:error:`。
- 测试台「网络规则」、网络规则管理页、订阅规则列表与 FLEX 面板「网络规则」页均支持删除订阅规则（左滑 / 详情页删除 / 多选批量删除，批量按订阅合并落盘）；订阅详情新增「清除已删除记录（N 条）」，清除后下次订阅更新会重新加入这些规则。

**3.6.8：测试台网络规则支持手势批量选择；精简设置页网络权限入口**

- 测试台「网络规则」子页（`FLEXingAppNetworkRulesViewController`）：补齐与「方法规则」一致的多选手势——两指拖动自动进入多选并滑选、编辑态沿左侧勾选框单指滑选；修复编辑态 `editingAccessoryType` 被覆盖导致勾选框异常的问题；两指手势进入多选时测试台右上角自动切到「完成」，结束后恢复「+ / 选择」；退出多选后开关恢复显示与可交互。
- 设置页「网络权限」分组移除「打开蜂窝网络设置」「打开 WLAN 设置」两行，仅保留权限状态与「刷新网络权限」；同步删除 `FLEXingNetworkPermission` 中不再使用的 `openCellularSettings` / `openWiFiSettings` 及跳转辅助方法。

**3.6.7：修复代码审查发现的性能、内存与可维护性问题**

- 网络监控 / 网络规则页（`FLEXingNetworkMonitorController`、`FLEXingNetworkProbeViewController`）：缓存编译后的 `FLEXingNetworkMatcher`，规则或探测记录未变化时跳过重建与整表刷新（存储新增内存版本号 `revision`，探测新增变化版本号 `activityVersion`）；探测页定时器不再每 1.5 秒同步读盘，读盘只由通知 / 下拉刷新 / 本地修改触发，定时器仅比对快照指纹。
- 探测采集热路径（`FLEXingNetworkProbe`）：增加观测引用计数，只有监控页 / 探测页可见期间才采集域名与 URL，离开页面即停止；同一 URL 重复请求不再重新分配样本数组；监控页 / 探测页空 Bundle ID 时拒绝新增「仅当前 App 生效」规则，避免 `appScope` 为空退化成全局规则误伤其它 App。
- 规则导入合并（`FLEXingNetworkRuleStore`）：`importPendingRulesFromContainers` 改为全部合并完成后统一落盘一次（失败整体回滚），不再每个容器镜像各写一次磁盘；订阅详情页改为持有订阅快照，不再每次读取属性都读盘；订阅编辑弹窗保存回调改用弱引用。
- 通知面板（`FLEXingNoticePanel`）：新通知在已有面板 / 关闭动画期间排队依次展示，不再重叠或丢帧；查找 key window 改用 connectedScenes 遍历，移除已废弃的 `UIApplication.keyWindow`。
- 启动期备用跳过观察器（`FLEXingRuleInstaller`）：75 个 `dispatch_after` 改为 2 个主线程 `NSTimer`，逻辑与追踪输出保持不变。
- 管理端性能与稳定性：首页图标改为占位图先显示、后台加载真实图标后局部更新 cell；占位图首字按组合字符序列截取，避免截断 emoji / 代理对；`dlopen` 句柄改为 `dispatch_once` 缓存；导出 gzip 压缩 / 解压改为分块喂输入并限制解压扩容步长不超过 128MB 上限；分享收件箱删除前做路径规范化并校验父目录，清空收件箱只广播一次通知。
- 可维护性：`openApplicationWithBundleID:` 从设置页与测试台两处抽取为共享的 `FLEXingAppLauncher`；删除未使用的公开 API（`compactDictionary`、`detailSummary`、`rulesForSubscriptionID:`、`isRuleEnabled:forBundle:`、`enabledLocalRuleCount`、头文件中暴露的 `storePathCandidates`），`displayRulesForBundle:` 改为 `effectiveRulesForBundle:` 的别名，导出包去掉重复的 `localRules` 字段；监控页状态头只在文本变化时重建；订阅请求 User-Agent 改为读取 App 版本号。

**3.6.6：修复代码审查发现的高优先级并发 / 状态一致性问题**

- 订阅刷新改为纯异步（`FLEXingNetworkSubscriptionManager`）：去掉串行队列上的 `dispatch_semaphore_wait` 阻塞等待，避免 45 秒超时后与 `completionHandler` 并发读写同一组 `__block` 变量，也不再卡住其它订阅刷新；请求超时由 `NSURLSession` 自身的 20s / 40s 配置保证。
- 网络规则编辑页（`FLEXingNetworkRuleEditorViewController`）：动作分段控件与启用开关改为只创建一次并持有，切换规则类型触发 `reloadSections:` 时不再被按旧值重建，用户已改的动作 / 启停不再丢失。
- 网络规则存储（`FLEXingNetworkRuleStore`）：所有会修改内存并落盘的写操作（启停规则、批量启停、删除规则 / 订阅、保存规则 / 订阅的覆盖分支、订阅启停、订阅更新结果、覆盖表合并、批量合并）在写盘失败时回滚内存状态，修复写盘失败后内存与磁盘不一致、重启后回退或已删订阅复活的问题。

**3.6.5：修复导入导出页点击网络规则管理闪退**

- 修复 3.6.4 中 `FLEXingDataViewController` 的 `setDisplayMode:` 与 `displayMode` 属性自动生成的 setter 重名，`self.displayMode = ...` 变成无限递归、栈溢出（`EXC_BAD_ACCESS` / SIGSEGV）的问题：方法改名为 `applyDisplayMode:`，路由切换与外部文件打开逻辑保持不变。

**3.6.4：导入导出页改版——订阅管理独立入口 + 方法规则 / 网络规则分页**

- 导入导出页顶部单独放「订阅管理」入口（显示订阅源数量），不再混在网络规则操作列表里。
- 下方改为与测试台一致的「方法规则 / 网络规则」分段控件分页展示：方法规则分页含从剪贴板导入规则、从文件导入规则、导出本地规则（文件）、复制规则 JSON 到剪贴板、分享收件箱；网络规则分页含网络规则管理、网络规则匹配测试、从剪贴板 / 文件导入网络规则与订阅、导出网络规则与订阅（文件）、复制网络规则 JSON 到剪贴板。分页直接切换本页数据源并回到顶部，不走覆盖层，避免测试台此前出现过的错位问题。
- `flexing://test`、`flexing://network` 等路由在推入功能页前自动切到网络规则分页；「用 FLEXing 打开」外部文件时切回方法规则分页。分享扩展、使用说明中的入口文案同步更新。

**3.6.3：修复注入侧网络规则容器镜像路径拼错导致手动新增规则不同步到管理端**

- 修复 `net` 里「生效规则 1001 / 启用 1001」但管理端 App 网络规则列表只有 997、手动加入的规则不显示的问题：注入侧 `processLocalStorePath` 把 `Library/Preferences/...` 相对路径又拼在 `Library` 目录下，实际写到 `<容器>/Library/Library/Preferences/com.roothide.flexpatch.networkrules.json`，而管理端扫描容器找的是 `<容器>/Library/Preferences/...`，导致容器镜像永远导入不到（目标 App 自己读共享 + 这个错位镜像所以计数 1001，管理端只有共享文件里的 997）。
- 修复：注入侧镜像路径改为 `<容器>/Library/Preferences/…`；启动时把旧版误写路径的镜像自动迁移到正确路径并清理；管理端容器扫描同时兼容新旧两个路径，旧版镜像无需等目标 App 启动也能导入合并。

**3.6.2：修复测试台网络规则页错位与 FLEX 侧新增规则不同步**

- 修复测试台切到「网络规则」后一直往下滚动会变成方法规则、排版异常，以及从别的 App 切回时网络规则页露出顶部「滚轮 + 分段控件」与分组头「FLEX 三段式开关」那一行的问题：网络规则页是叠在测试台自身 `tableView`（`self.view`）上的子视图，旧实现既没锁住底层方法列表滚动、又用可见坐标（`convertRect`）去设置滚动视图内容坐标系下的 frame，滚动 / 切回前台后覆盖层就会错位。现在进入网络规则模式会锁住底层列表滚动并固定回顶部、隐藏底层全部分组 / 行（含分组头三段式开关）只保留顶部概况 + 滚轮 + 分段控件，覆盖层按内容坐标系重新定位并置顶；切回方法规则时恢复滚动与下拉刷新，返回页面 / 回前台时自动重新校准位置。
- 修复在目标 App 的 FLEX 面板（`net` 网络监控 / 网络规则页）新加入的网络规则不出现在管理端 App 网络规则列表内的问题：注入侧此前只在共享文件写失败时才写容器镜像，共享写成功时管理端（受 jbroot 前缀与后台挂起影响）可能读不到新规则。现在注入侧每次落盘都会同时写容器镜像（共享文件优先、镜像后写并放开 0666/0777 权限，启动时也会修正旧镜像权限）并广播 Pending，管理端扫描各 App 容器导入合并（镜像比共享文件新时同步 `enabled` 与「仅此 App 启停」覆盖，成功后清理镜像）；注入侧读取共享文件时改为取最新候选，避免多候选路径读到旧副本。

**3.6.1：网络监控页支持搜索与多选批量操作**

- `net` 网络监控页新增顶部搜索框（与其它列表页一致：导航栏内 `UISearchController`，搜索时保持导航栏可见）：按域名、URL 样本、命中状态（已拦截 / 允许 / 未命中）与来源过滤，多个关键词用空格分隔且需全部命中；分区标题显示「匹配 x / 共 y」，无匹配时给出空态提示，1.5 秒自动刷新与搜索过滤叠加生效。
- 右上角新增「选择」进入多选（与测试台网络规则一致：右上角「选择 / 完成」互换、左侧关闭按钮隐藏、底部工具栏出现）：支持「全选 / 全不选」与批量 **拦截 / 允许 / 复制**——拦截与允许按所选域名各生成一条仅当前 App 生效的域名规则（一次合并落盘、一次广播，保留已有规则的 UUID 与启停状态，自动去重并提示新增 / 更新 / 跳过条数），复制则把所选域名按行写入剪贴板；完成后自动退出多选。多选期间自动刷新按域名保留已勾选记录，搜索词变化时清空已选避免错位。
- `ads` 潜在广告类规则同步补齐：除 L2 类级隐藏规则（含停用）与精准规则外，作用于该类的 L1 方法规则（如「全局类」选择器 / 规则编辑器添加）也计为「已加入」，行标题显示 `【已加入·方法】`，详情注明「已加入规则（方法级 · 启用中）」；L2 规则匹配扩展到透明 / 移出视图树 / 禁用交互 / 坍陷 Cell 等全部视图层动作，分区标题与「全选潜在类」计数同步。同源项目 Flex_4 同步。

**3.6.0：FLEX 工具栏「net」网络监控 + ads 页头精简与规则同步修复**

- FLEX 底部工具栏在 `ads` 后新增第 7 个入口 `net`（`Patches/FLEXingNetworkMonitorController`，经 `FLEXingRuleBridge presentNetworkMonitorFromHost:` 运行时桥接，构建期由 `tools/flex-network-monitor.patch` 注入 FLEX 子模块，工具栏按 7 项重新均分宽度）。页面展示当前 App 的实时网络活动（DNS 解析 + URL 请求，1.5 秒自动刷新，只存内存）、每条域名的命中状态（已拦截（类型 pattern）/ 允许 / 未命中）与统计（已探测域名数、生效规则数、启用数、拦截 / 允许 / 未命中条数），点记录可一键添加拦截域名、拦截域名后缀、白名单、URL 正则拦截或复制域名 / URL（默认 `appScope = 当前 App`，保存后立即热重载并同步到管理端），右上角「规则」进入完整网络规则页（逐条独立开关 / 编辑 / 新增）。
- 「智能识别中心」移除原「网络活动」分区及其定时器 / 通知监听，网络侧能力统一收敛到 FLEX 工具栏 `net` 入口。
- 全局广告探索（`ads`）页头大幅精简：只保留扫描状态、耗时、已扫描视图数与「广告类 N 个（视图 X · 方法 Y）· 潜在广告类 Z 个（已加入 W）」；扫描中 / 深度观察中的进度文案同样压缩为一行状态，不再拼接外部情报长说明。
- 修复 `ads` 清单与规则不同步、不体现「是否已加入规则」：已加入 / 已停用状态改为基于含停用项的完整本地规则列表（`localRulesForBundle:`）计算，潜在广告类分区标题显示「已加入 N / 已停用 M」，方法组显示「已添加 a/b（停用 c）」，视图 / 潜在广告类行标题前缀 `【已加入】` / `【已加入·仅此位置】` / `【已停用】` 并同步 `editingAccessoryType`（本页常驻多选编辑态，此前勾选标记不显示）；回到前台与规则热重载后自动补同步；外部情报草稿与清扫也改用完整规则列表，避免把停用规则当作不存在而重复生成。同源项目 Flex_4 同步修复本项。
- 管理端使用说明同步更新 `net` 入口与 `ads` 页头说明。

**3.5.0：测试台网络规则支持搜索与多选批量操作**

- 测试台「网络规则」模式保留顶部搜索框：可搜索 App 名称 / Bundle ID、域名 / 后缀 / 关键词、IP、URL 正则、规则类型、动作、来源（本地规则 / 订阅名）、作用域与备注，多个关键词用空格分隔且需全部命中；搜索词命中 App 时列表上方出现「匹配的应用」分区，点选即切换滚轮并保留关键词，新 App 的网络规则同样按该关键词过滤。搜索无命中时区分「没有匹配的网络规则」与「此 App 还没有生效的网络规则」。
- 测试台「网络规则」模式右上角保留「+」与「选择」：「+」直接新建本地网络规则并预填当前 App 作用域（清空表示全部 App，保存后即时刷新）；「选择」进入多选（编辑态隐藏行内开关，行前显示勾选），底部工具栏提供 **启用 / 停用 / 删除**：批量启停按当前 App 解析（专属规则改自身开关，全局 / 订阅规则只影响当前 App），批量删除仅删除本地规则、自动跳过订阅规则并提示，完成后自动退出多选并恢复右上角按钮。切换「方法规则 / 网络规则」时自动退出正在进行的多选。
- 存储层新增 `setRulesEnabled:forRules:bundleID:error:`：批量按 App 启停一次落盘、一次广播通知。

**3.4.0：网络规则按 App 独立开关 + 测试台网络规则页 + 智能识别中心网络监控**

- 存储模型（`FLEXingNetworkRuleStore`）新增「仅此 App 启停」覆盖表 `appOverrides`（`bundleID → dedupeKey → BOOL`），随网络规则文件一起持久化；注入侧容器镜像会带上覆盖表，管理端 `importPendingRulesFromContainers` 一并合并。`effectiveRulesForBundle:` / `displayRulesForBundle:` 返回的副本 `enabled` 已按该 App 解析（覆盖优先于规则自身 `enabled`），DNS / URL / WebView 引擎无需改动即可生效。新增 `setRuleEnabled:forRule:bundleID:error:`：规则本身只属于该 App 时直接改自身开关；全局规则（全部 App）与订阅规则则只写该 App 的独立覆盖，不影响其它 App。
- 管理端「测试台」：App 滚轮下方新增「方法规则 / 网络规则」分段控件。切到「网络规则」后，下方列表（`FLEXingAppNetworkRulesViewController`）展示对当前选中 App 生效的全部网络规则（本地规则 + 已启用订阅，含全局规则与该 App 专属规则），每条可独立开关、点行编辑（订阅规则只读）、本地规则左滑删除；滚轮仍可左右滑动切换 App。概况行新增「网络 启用/总数」。作用域为具体 App 的网络规则，其 App 也会自动进入滚轮。
- 注入侧 FLEX 面板「FlexPatch — 网络规则」：当前生效规则的开关改为按 App 独立启停（含订阅规则），全局规则 / 订阅规则切换只影响当前 App；规则详情标注「仅当前 App」或「全局规则 · 开关仅影响当前 App」。
- FLEX「智能识别中心」新增「网络活动」分区：实时监控当前 App 的网络侧（DNS 解析 + NSURLSession / NSURLConnection 请求，1.5 秒自动刷新，只存内存），显示探测到的域名、命中状态（已拦截 / 允许 / 未命中）与 URL 样本；点域名可一键添加拦截域名 / 后缀 / 白名单 / URL 正则（默认仅当前 App 生效），点首行进入完整网络规则页查看全部活动并逐条开关。

**3.2.0：FLEX 侧网络探测与双向通信**

- 注入侧新增 `Patches/FLEXingNetworkProbe`：网络引擎在 DNS 层（`getaddrinfo` 钩子）与 URL 加载层（`NSURLProtocol` 的 `canInitWithRequest:`）记录本进程真实发生的域名 / URL（WebView 主框架导航也记录），最多 400 个主机、每主机保留 3 条 URL 样本，只存内存、不写盘不上传；即使没有任何拦截规则也保持注册（只观测、不接管请求）。
- FLEX 全局菜单新增第 6 个入口「FlexPatch — 网络规则」：显示当前 App、探测到的网络活动（命中状态：已拦截 / 允许 / 未命中、次数、URL 样本，点击可一键添加域名拦截、后缀拦截、白名单、URL 正则拦截或复制）、当前生效的网络规则（本地规则可启停 / 删除）。添加的规则自动限定为当前 App（`appScope = 当前 bundleID`），写入后立即热重载生效。
- 双向通信：注入进程写不了共享规则文件时，退写到自己的容器镜像 `Library/Preferences/com.roothide.flexpatch.networkrules.json` 并广播 `FLEXingNetworkRulesPendingNotification`；管理 App 监听 `Changed` / `Pending`（自身写盘回声按 1.2s 时间窗忽略），去抖后扫描各 App 容器导入合并回共享文件并删除镜像，再刷新页面。注入进程读取时以共享文件为底、叠加容器镜像里的本地规则，避免加一条规则把订阅规则冲掉。
- `flexing://` 路由：`flexing://network` 打开网络规则管理、`flexing://subscriptions` 打开订阅管理、`flexing://test` 打开匹配测试；FLEX 面板页内也可直接唤起管理端。规则页 / 导入导出页监听 `FLEXingNetworkRuleStoreDidChangeNotification` 自动刷新。

**MITM 后续规划（本次不纳入，默认关闭，不影响现有网络规则引擎）**

- 独立代理服务与 `CONNECT` 隧道，独立开关，默认关闭。
- CA 根证书生成 / 安装 / 信任状态检测，动态站点证书签发与缓存。
- HTTPS 请求与响应解析、广告内容过滤与改写（配合 URL 正则与响应体关键词）。
- 逐 App 接入策略、证书固定（pinning）检测、安全旁路（银行 / 支付 / 系统更新等）与故障自动恢复（代理异常时立即回退直连）。
- 独立 MITM 引擎与现有 DNS + URL Loading 引擎解耦，不改变非 MITM 场景的过滤行为。

---

## 诊断与常见问题

**修改后没有生效？**
插件在目标 App 启动时加载。请从后台彻底退出目标 App（上划关闭）再重新打开，仅切回前台不会重新加载。备用跳过也只在冷启动的 10 秒窗口内工作。

**某些 App（如淘宝、中国移动）里 FLEX 完全不出现，也没有任何报错？**
先检查越狱环境是否对该 App **关闭了 tweak 注入**：roothide 的 App 级「tweak 注入」开关一旦把目标 App 勾上（禁用 / 排除），注入器根本不会把任何 tweak 加载进该进程，`dlopen` 都不执行，所以不崩溃、不报错、也没有任何日志。这与 FLEX 面板、规则逻辑、`FLEXing.plist` 的 Filter 都无关，改插件侧配置无法解决，需要在 roothide 里取消对该 App 的勾选，再从后台彻底退出并重新打开 App。

**启动 trace 在哪里 / 怎么判定注入失败？**
打开「FLEXing → 设置 → 数据与诊断 → 注入诊断」，首屏就是每次冷启动的结果行（时间 · App · 注入成功·规则条数 / 已跳过 / 注入中断）。点开一行看本次启动步骤，最后停在 `ctor.reached` 说明启动链中途崩溃；列表里完全没有某个 App 的记录，说明 tweak 没进该进程，先查 roothide 是否对其关闭了 tweak 注入（或诊断总开关被关闭）；页面底部「排查」里有各容器最近 64KB 原始 trace、路径自检与日志位置。trace 文件位于各 App 容器 `Library/Preferences/com.github.devnoname120.flexing.launchtrace.log`（兜底容器 `tmp`）。

**备用跳过没生效 / 跳过位置不准？**
确认这个 App 的开关已打开、从后台彻底退出后冷启动；在启动 trace 日志里看 `adskip.config.*` / `adskip.hooks.*` / `adskip.scan.*` / `adskip.learned.*`。只有**确认广告消失**后才会记录坐标，打偏不会固化；位置记忆会自动学习与纠错（连续不稳定就退回只用识别），需要从头学时把开关关掉再打开即可（关闭即清除学习记录）。

**网页广告规则导致闪退？**
启动期 `evaluateJavaScript:` 是已验证的信号级崩溃源（`@catch` 拦不住）。当前实现保证进程启动 3 秒内绝不 evaluate，只登记延迟任务；3 秒内的 H5 开屏靠 OCR + HID 覆盖。若仍崩溃，请回传启动 trace 日志里的 `webad.*` / `adskip.*` trace。

**分享面板点「更多」就闪退？**
已定位到确切原因并修复。崩溃日志显示：点「更多」后系统要列出全部分享目标，每条都带 App 图标，于是第一次触发本进程的 MobileIcons 图标合成器 —— `+[CIContext _MI_sharedIconCompositorContext]` → `-[CIContext initWithOptions:]` → `CI::GLContext::GLContext()`，而管理 App 是 `platform-application` + `no-sandbox` 的非常规 App，`IOServiceOpen` 打开 IOAccelDevice 返回 `kIOReturnNotPermitted`（日志里 `No Metal renderer available.`），CoreImage 退回 EAGL 后在系统构造函数里调空指针（`pc=0`）直接段错误 —— 这段全在系统代码里，`@try` 抓不到。
现在的做法（`FLEXingManager/FLEXingCIContextGuard`）：进程拿不到 Metal 设备时，① 接管 `+[CIContext _MI_sharedIconCompositorContext]` 返回自建的软件渲染 CIContext；② 兜底给所有 `CIContext` 补 `kCIContextUseSoftwareRenderer`，不再走 EAGL。有 GPU 的进程两层都不生效，行为不变。
若仍闪退，查看容器内启动 trace 日志末尾，把 `ci.iconctx` / `ci.guard` 的 `state=` 与 `share.sheet.present` 之后有没有 `share.sheet.finish`、`crash.exception` 的 reason 发出来即可定位。日常仍可优先用「存储到文件」「拷贝到剪贴板」，不依赖系统面板。分享面板里看不到「分享到 FLEXing」时，确认安装后已重启 `SpringBoard`（包的 `postinst` 会执行 `uicache -p` 注册 App 并重启 `lsd` / `SpringBoard`）。

**找不到「自定义域名拦截」设置？**
已下线。域名拦截动作与名单入口不再注册拦截，网页广告改走 WKWebView CSS 选择器隐藏；旧规则 / 旧配置仅为兼容保留。

**规则显示「本次未命中 / 未上报」？**
先在目标 App 的实际界面里滑动或重新进入对应页面，让规则匹配到目标；再打开规则检查看「注入」状态：`未上报` = 目标 App 本次未运行、tweak 未注入或规则未装载；`类未加载 / 方法不存在 / 签名不符 / 不支持` = 规则装不上，看对应原因修正或停用；`已装载·待触发` = 规则已装上但对应界面还没出现。`仅命中` 表示钩子确实跑过，但不等于有效：方法层规则看效果证据——`有效` = 过滤/拦截/清扫到广告数据、结束方法调用成功或返回值与原实现对照不同；`疑似有效` = 仅屏幕旁证未见广告类视图；`疑似无效` = 返回值与原实现对照全相同 / 数据层动作命中却零效果 / 命中后屏幕仍见广告类视图；`仅命中` = 还没有任何效果证据（继续刷新/滚动让规则作用到广告数据，或改到数据源过滤 / 插入点拦截 / 结束流程上）。也确认目标应用已启用、Hook 引擎策略正确、规则条件满足；部分权益/数据由服务端校验，本地改动可能不会生效。

**提示没有权限写入 Preferences？**
管理 App 需要 `platform-application` 与 `com.apple.private.security.no-sandbox` 签名。请使用 Release 中的正式包，不要自行重签丢失 entitlements。

**FLEX 快照页闪退 / 视图树不选中的深色高亮？**
已由 `tools/flex-snapshot-nil-fix.patch` 在构建期修复；请确认使用最新构建，且 CI 的「Verify build-time patches were applied」步骤通过。

**如何排查规则保存位置？**
打开「FLEXing → 设置 → 数据与诊断」，可查看本地规则文件路径、偏好设置文件路径，并进入规则检查（含自动清理无效规则与残留记录）或注入诊断（每次冷启动的时间 / App / 是否成功 / 规则条数，点开看明细与步骤）。

---

## 贡献

- 提交问题前请先搜索已有 [Issues](https://github.com/small-white-rabbit/FLEX_FSI/issues)。
- 提交 PR 时请说明复现步骤、目标 iOS 版本与设备架构（roothide / rootless）。
- 代码风格保持与现有文件一致；修改版本号请只改 `control`。
- 涉及 `libflex/FLEX` 的改动请同步重生成 `tools/*.patch`；新增源文件请同步 Makefile 编译清单并显式 `git add`。
- 本机若没有 iOS SDK / Theos，请以 CI 编译结果为准，并注明尚未真机验证。

---

## 许可证与致谢

本项目代码使用 **BSD-3-Clause** 许可证，详见 [Licenses/FLEXing_LICENSE](Licenses/FLEXing_LICENSE)。第三方组件许可证见 [Licenses](Licenses) 目录。

特别感谢：

- [FLEXTool/FLEX](https://github.com/FLEXTool/FLEX) 与 [FLEXTool/Reflex](https://github.com/FLEXTool/Reflex)
- [Theos](https://github.com/theos/theos) 与 [roothide/theos](https://github.com/roothide/theos)
- [ellekit](https://github.com/evelyneee/ellekit) 及所有开源越狱社区贡献者
