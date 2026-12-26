# 「用 FLEXing 打开」直接导入规则：可行方案与实施设计

> 版本：设计稿（已落地于 3.10.0 `test` 分支）｜对应工程版本 3.9.0｜日期：2026-12-26
>
> 目标读者：维护 `FLEXingManager`、`Shared/` 与打包脚本的开发者。本文只给方案与接口设计，不包含已落地的代码改动；按 §10 的阶段实施，每个阶段都可以单独发布、单独回滚。
>
> **落地行为修正（3.10.0）**：本文 §15.5 曾建议把外部打开默认设为「自动完成导入」；实际落地时按用户要求改为**默认只跳导入预览 / 确认页，不自动写入**：`FLEXingImportPresenter.externalImportAutoCommit` 默认 `NO`，`FLEXingImportCoordinator` 所有入队点统一读取该开关；自动落盘仅作为设置页「用 FLEXing 打开自动落盘」可选开关（默认关），开启后新方法规则仍默认停用。

---

## 0. 结论先行

「用 FLEXing 打开 → 直接就是导入规则」之前做不成，**不是系统不允许，也不是 `CFBundleDocumentTypes` 配错了**，而是旧实现把「接收文件」和「驱动 UI」直接焊在了 `AppDelegate` 里，再叠加 `launchOptions`、`openURL`、`Documents/Inbox` 兜底扫描、分享扩展收件箱四路投递，靠固定延时（0.3s / 0.1s×20）和 2 秒同路径去重来维持秩序，任何一路时序变化都会表现成「没反应 / 推两层 / 反复弹」。

建议换一个结构，而不是继续修旧代码：

1. **核心只做一件事：统一导入收件箱（`FLEXingImportInbox`）+ 单一消费者（`FLEXingImportCoordinator`）**。所有入口只负责把文件/数据「投递」进收件箱，`AppDelegate` 不碰任何 UI；收件箱本身就是持久化队列，进程被杀也不丢。
2. **展示层用独立模态导航栈（`FLEXingImportPresenter`）**，不依赖当前在哪个 Tab、导航栈多深、有没有弹窗；宿主解析复用现成的 `FLEXingShareResolveHost()`。
3. **入口分阶段接入，不要一次铺满**：
   - P0：先加 `flexing://import?src=clipboard`（只改路由，不改 Info.plist），当天就能验证「打开即导入」；
   - P1：收件箱 + 协调器 + 展示层 + 文件 URL `openURL` / `Documents/Inbox` 兜底扫描（核心闭环）；
   - P2：`Info.plist` 文档类型 + Files 文件夹投放（`UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`）；
   - P3（可选）：恢复精简版分享扩展，只负责搬运文件，不解析、不弹 UI。
4. **「用 FLEXing 打开」不出现时要有不依赖 LaunchServices 的替代路径**：Files 文件夹（存到「On My iPhone → FLEXing → Import」再打开 FLEXing）和 `flexing://import`。文档类型是「锦上添花」，不能是唯一入口。

> **复核提示（重要）**：本文初稿有三处缺口会导致达不到「从别的 App 打开 → 自动判定 → 自动完成导入」的预期效果：① 没有先验证系统是否真的把文件送进 App；② `LSSupportsOpeningDocumentsInPlace` 的配置与「Inbox 兜底」互相冲突；③ 默认停在预览 / 确认页，并未「自动完成导入」。落地前请先读 **§15 可靠性评审与修正**，并按其中的实施顺序执行。

---

## 1. 目标与非目标

### 目标

- 在文件 App、微信 / QQ 的「用其他应用打开」、AirDrop 等位置选择 FLEXing 后，**打开即进入该文件的导入预览页**（方法规则预览 / 网络规则确认 / 扩展包三选一），不需要用户再进「导入导出」Tab 手动找入口。
- 冷启动（App 被杀）与热启动（App 在后台 / 前台 / 正弹着别的页面）行为一致，只弹一次。
- 支持现有全部可导入格式，复用现有解析与合并逻辑，不新增第二套规则写入路径：
  - 方法规则：FLEXing 规则 JSON（数组 / 单对象 / `{"rules":[...]}`）、Flex3 `patches.plist`、`.json.gz`；
  - 网络规则 / 订阅：FLEXing 网络规则导出 JSON、Loon / Surge / Shadowrocket / Quantumult X / Clash / AdGuard / hosts / sing-box 文本或 JSON；
  - 智能扩展包：`.fxpack`（gzip）、`FLEXing.Pack/v1` 明文 JSON。
- 提供 `flexing://import` 路由，供快捷指令、Safari、注入侧 FLEX 面板、其它工具调用。
- 全链路可诊断：每次投递 / 去重 / 展示都写现有 `FLEXingTraceLaunch` 格式的 trace，能在「设置 → 数据与诊断」里看到。

### 非目标

- 不做「无确认直接写入」。导入仍保留预览勾选 / 网络规则确认 / 扩展包三选一；`auto=1` 只作为显式可选参数，默认关闭。
- 不改变规则合并语义：同 UUID 或同目标覆盖、保留本地启停与置顶（`FLEXingImportPreviewViewController` 现有行为）。
- 不恢复旧的「分享收件箱」UI 与自动弹窗逻辑（3.7.25 已移除）；收件箱只作为内部中转，不再作为用户可见功能页。
- 不引入 App Group（roothide 下不稳定），跨进程目录继续走 `jbroot` 共享路径。

---

## 2. 现状与历史：为什么之前「始终做不到」

### 2.1 当前代码状态（3.9.0）

- `FLEXingManager/Resources/Info.plist` 已无 `CFBundleDocumentTypes`、无 `LSSupportsOpeningDocumentsInPlace`、无 `UIFileSharingEnabled`；只保留 `flexing` URL scheme（`Info.plist:30-42`）。
- `FLEXingManager/FLEXingAppDelegate.m:275-283` 的冷启动只处理 `flexing://`；`:305-313` 的 `application:openURL:options:` 只处理 `flexing://`，文件 URL 直接返回 `NO`；`:289-303` 的 `applicationDidBecomeActive:` 不做任何文件扫描。
- `FLEXingTabBarController.m:67-78` 的 `openRoute:` 只接受 host 字符串（`network` / `subscriptions` / `packs` / `test`），**会丢掉 URL 的 query**。
- `FLEXingDataViewController.m` 里的导入入口都要求用户已经在「导入导出」页：`importFromFileTapped`（`:249-256`）、`documentPicker:didPickDocumentsAtURLs:`（`:258-288`）、`importJSONData:sourceName:`（`:529-611`）、`importNetworkText:sourceName:`（`:339-444`）、`routeImportedPayload:...`（`:491-527`）。
- 分类函数 `FLEXingClassifyImportedPayload` 是 `FLEXingDataViewController.m:66-121` 的**文件内 static 函数**，页面外拿不到。
- 方法规则预览页 `FLEXingImportPreviewViewController.m:187-239` 的导入完成后写死 `[navigationController popViewControllerAnimated:YES]`，直接当模态根控制器用会「导入完卡在预览页」。

### 2.2 旧实现时间线（已从 git 历史确认）

| 版本 / 提交 | 做了什么 | 留下的痕迹说明什么 |
| --- | --- | --- |
| 2.3.48 `fc3a439` | 首次支持「用 FLEXing 打开」：注册 `CFBundleDocumentTypes`（json / plist / text / data）、`AppDelegate` 处理冷启动与 `openURL`、2 秒同路径去重、先收弹窗再切页、固定 0.3s 延时 | 一开始就是 AppDelegate 直接驱动 TabBar / DataVC 推预览 |
| 3.7.20 `2be5836` | 增加 `Documents/Inbox` 兜底扫描；读完即删；文件已不存在时静默返回 | 说明 `openURL` 回调**并非总来**，同一文件会被多路投递；删除与扫描存在竞态 |
| 3.7.22 `6e2e946` | 修分享扩展以 `MH_DYLIB` 构建导致点分享后屏幕暗一下弹回；打开管理端自动导入收件箱最新文件 | 分享扩展打包成本高；收件箱自动导入又要与文件打开做 3 秒互斥 |
| 3.7.25 `a90fbcc` | 整体移除分享扩展、文档类型、`openURL`、分享收件箱，共删 1176 行；统一走从文件 / 剪贴板导入 | 维护成本与稳定性不划算，入口全部回退到手动选择文件 |

### 2.3 根因拆解（五条）

1. **入口层直连 UI**：`AppDelegate` 里做 `dispatch_after(0.3s)`、root 未就绪重试 20×0.1s、dismiss 当前弹窗后再切 Tab 推页。冷启动首帧超过 2 秒、转场中、系统弹窗（蜂窝权限 / 粘贴授权）在屏上时都会失败；旧 trace 事件 `manager.openfile.root-not-ready` 就是真机失败证据。
2. **多路投递没有单一状态机**：`launchOptions`、`openURL`、`Documents/Inbox` 扫描、分享收件箱自动导入四路都可能触发；靠「2 秒同路径」「3 秒互斥」「NSUserDefaults 记录最后自动弹出路径」三套去重，边界组合多，容易漏弹或重弹。
3. **固定延时假设设备够快**：首帧慢的机器上 2 秒重试窗口不够，直接放弃且只写 trace，用户看到的就是「点了没反应」。
4. **系统入口本身不受控**：文件类型「打开方式」列表由 LaunchServices 根据 `CFBundleDocumentTypes` 生成；越狱 App 经 `postinst` 的 `uicache -p` + `killall lsd/SpringBoard` 注册，刷新可能滞后或不完整；微信 / QQ 等来源 App 还可能按自己的白名单或文件 UTI 过滤列表。用户看到的「列表里没有 FLEXing」不全是代码问题，需要有不依赖它的入口兜底。
5. **一次铺三层**：文档类型 + 分享扩展 + 分享收件箱 + `flexing://import` 同时上，任何一层出问题都表现为「打不开 / 没反应」，排查面过大，最后只能整体删掉。

---

## 3. 系统机制速览（iOS 15，当前工程无 `UIApplicationSceneManifest`）

当前 `FLEXingManager` 使用传统 `UIApplicationDelegate` 生命周期（Info.plist 无 scene manifest），所以文件 URL 与 `flexing://` 都走 `AppDelegate` 的 `launchOptions`（冷启动）与 `application:openURL:options:`（热启动）。如果以后引入 scene manifest，必须改为 `scene:willConnectToSession:`（`connectionOptions.URLContexts`）与 `scene:openURLContexts:`，否则所有打开入口都会静默失效。

| 入口 | 用户操作 | 依赖 | 受 LaunchServices 影响 | 成本 | 建议阶段 |
| --- | --- | --- | --- | --- | --- |
| 文档类型「用 FLEXing 打开」 | 文件 → 分享 / 打开方式 → FLEXing | `CFBundleDocumentTypes` + `openURL` | 是（注册、来源 App 过滤） | 低 | P1 + P2 |
| Files 文件夹投放 | 分享 → 存储到文件 → On My iPhone → FLEXing → Import，再打开 FLEXing | `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace` + 前台扫描 | 否 | 低 | P2 |
| `flexing://import` | 快捷指令 / Safari / 注入侧面板调用 | `CFBundleURLTypes`（已有 `flexing`） | 否 | 低 | P0 |
| 分享扩展 | 分享面板直接点「FLEXing」 | `PlugIns/*.appex` + `NSExtension` + 打包 | 扩展注册靠 pluginkit，但与文档类型无关 | 高 | P3（可选） |
| 用户自建快捷指令 | 共享表单快捷指令：复制/存文件 → 打开 `flexing://import` | 用户配置 | 否 | 零代码 | 可作为 P0 的测试手段 |

### 3.1 文档类型的两个细节

- `CFBundleDocumentTypes` 里同时写 `LSItemContentTypes`（现代 UTI）和 `CFBundleTypeExtensions`（旧扩展名列表）最稳：前者给 Files / 现代分享面板，后者照顾仍用 `UIDocumentInteractionController` 的 App（部分微信 / QQ 版本）。
- `LSSupportsOpeningDocumentsInPlace = YES` 时，系统把**原文件 URL**（带 security scope）交给 App，**不会**复制到 `Documents/Inbox`；为 `NO` 时系统会把文件复制进 App 的 `Documents/Inbox` 再回调。两种都可能出现（来源 App 或系统版本不同），代码必须都处理：
  - 不管哪种，**拿到 URL 后立刻复制进自己的收件箱**（`startAccessingSecurityScopedResource` → 读数据 → 写收件箱 → `stop`），再继续后续流程；
  - 若 URL 位于自己的 `Documents/Inbox` 下，复制成功后删除原文件，避免下次前台扫描重复入队。
- `UIFileSharingEnabled = YES` 且 `LSSupportsOpeningDocumentsInPlace = YES` 时，App 的 `Documents` 会出现在「文件」App 的「On My iPhone → FLEXing」下，用户可以直接把规则文件存进去。**不要**设置 `UISupportsDocumentBrowser`（那是给基于 `UIDocumentBrowserViewController` 的文档 App 用的，会改变启动行为并要求文档浏览器作为根控制器）。

---

## 4. 推荐架构：统一收件箱 + 单一消费者

```
┌───────────────────────────── 入口层（只投递，不碰 UI）─────────────────────────────┐
│  ① 系统「用 FLEXing 打开」   ② Files 文件夹投放      ③ flexing://import        ④ 分享扩展(P3) │
│     launchOptions / openURL     Documents/Import        clipboard / inbox /        PlugIns/appex │
│     Documents/Inbox 兜底扫描    + 启动/回前台扫描        path / url                (可选)        │
└───────────────────────────────────────┬───────────────────────────────────────────┘
                                        │ 复制 + 嗅探扩展名 + 内容哈希
                                        ▼
                     ┌──────────────────────────────────────────┐
                     │  FLEXingImportInbox（共享目录，持久化）     │
                     │  <jbroot>/var/mobile/Library/Preferences/ │
                     │      FLEXingImportInbox/<token>-<name>    │
                     │  · 目录本身就是待处理队列                   │
                     │  · 跨进程 Darwin 通知                      │
                     └──────────────────────────────────────────┘
                                        │ 读取 / 消费
                                        ▼
                     ┌──────────────────────────────────────────┐
                     │  FLEXingImportCoordinator（Manager 单例）   │
                     │  · 队列、去重（内容哈希 + 时间窗）            │
                     │  · UI ready gate（首帧/激活后才消费）        │
                     │  · 每次只展示一个，展示成功才消费             │
                     │  · 全链路 trace                            │
                     └──────────────────────────────────────────┘
                                        │ payload + sourceName
                                        ▼
                     ┌──────────────────────────────────────────┐
                     │  FLEXingImportPresenter（Manager）          │
                     │  分类 → 方法规则预览 / 网络规则确认 /          │
                     │        扩展包三选一 / 无法识别提示             │
                     └──────────────────────────────────────────┘
```

### 六条设计原则

1. **`AppDelegate` 只入队，不碰 UI**：`didFinishLaunchingWithOptions:` / `openURL:` 只做「把文件复制进收件箱 + 入队」，不切 Tab、不 push、不 dismiss、不 `dispatch_after` 固定秒数。
2. **先落盘，再异步**：security-scoped URL 与 `Documents/Inbox` 文件都可能失效或被清理；收到后同步复制进自己的收件箱（规则文件通常几 KB 到几 MB，同步耗时 < 50ms；超过上限直接提示，不复制）。
3. **收件箱即队列，天然持久化**：App 被杀后重启，收件箱里的文件还在，`Coordinator` 启动后扫描到就继续消费，不依赖 `NSUserDefaults` 里的临时标记。
4. **单一消费者 + 幂等去重**：只有 `Coordinator` 读队列；同一份内容（SHA-256）在短时间窗（3 秒）内只入队一次，解决 `launchOptions` + `openURL` + Inbox 扫描并发命中同一文件；已消费的 token 直接从收件箱删除。
5. **展示用独立模态导航栈**：`FLEXingNavigationController` 包住预览页，`FLEXingShareResolveHost(nil)` 取当前最上层宿主；不依赖 Tab 选中项、导航栈深度、`presentedViewController` 状态。
6. **每一步都能在 trace 里对上**：`manager.import.received` → `enqueued` / `duplicate` → `drain` → `presented` / `failed`，全部使用现有 `FLEXingTraceLaunch(event, detail)`，格式不变。

---

## 5. 模块设计

### 5.1 `Shared/FLEXingImportInbox.{h,m}`（共享层）

放在 `Shared/`，同时编进 `FLEXingManager` 与注入侧（方便注入侧面板、未来分享扩展直接投递）。实现可以直接从旧 `Shared/FLEXingShareInbox.{h,m}`（`git show a90fbcc^:Shared/FLEXingShareInbox.m`）瘦身，保留其中已经验证过的逻辑：

- 文件名清洗（去路径分隔符与非法字符、长度上限 80、保留中文）；
- 无扩展名时按内容嗅探补齐扩展名（gzip → `.json.gz`；`bplist` → `.plist`；`{` / `[` → `.json`；`<` 且含 `plist` → `.plist`；否则 `.txt`）；
- 删除前的路径规范化校验（父目录必须恰好是收件箱目录，防 `..` 绕过）。

建议接口：

```objc
// Shared/FLEXingImportInbox.h
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 收件箱变化（Darwin 通知，跨进程）。投递方写完即发，管理端收到后尝试消费。
extern NSString * const FLEXingImportInboxDidChangeNotification;

/// <jbroot>/var/mobile/Library/Preferences/FLEXingImportInbox
/// 必须用 FLEXING_ROOT_PATH_NS() 解析，保证 roothide / rootless / rootful 一致。
NSString *FLEXingImportInboxDirectory(void);

/// 待处理条目，按修改时间升序（FIFO）。每项：token / path / name / size / modifiedDate。
NSArray<NSDictionary *> *FLEXingImportInboxPendingItems(void);

/// 写入一份数据，返回 token（即收件箱内文件名）；失败返回 nil。
NSString * _Nullable FLEXingImportInboxStoreData(NSData *data,
                                                 NSString * _Nullable nameHint,
                                                 NSError **error);

/// 从任意文件 URL 复制进收件箱（内部处理 security scope 与扩展名嗅探）。
/// 不删除源文件；源文件在 Documents/Inbox 时由调用方复制成功后删除。
NSString * _Nullable FLEXingImportInboxStoreFileURL(NSURL *url,
                                                    NSString * _Nullable nameHint,
                                                    NSError **error);

/// 按 token 读取内容（token 必须是收件箱内的单层文件名，拒绝路径分隔符）。
NSData * _Nullable FLEXingImportInboxReadItem(NSString *token, NSError **error);

/// 消费一条：删除收件箱内文件并广播通知。只允许删除收件箱内条目。
BOOL FLEXingImportInboxConsumeItem(NSString *token);

/// 清理超过 maxAge 的残留（默认 7 天），启动时调用一次。
NSUInteger FLEXingImportInboxCleanup(NSTimeInterval maxAge);

NS_ASSUME_NONNULL_END
```

实现要点：

- 目录权限 `0755`，文件权限 `0644`；`FLEXingPathExistsAndIsDirectory` 与 `NSFileManager` 的用法沿用 `FLEXingShareInbox.m`。
- token 命名：`<毫秒时间戳>-<4 位随机十六进制>-<清洗后的文件名>`，例如 `1735123456789-ab12-FLEXingRules.json`。时间戳保证排序，随机串避免同毫秒覆盖。
- 单文件上限：原始数据 32MB；gzip 解压后 128MB（在 Coordinator 里检查，防 zip bomb）。超过时 `StoreData` / `StoreFileURL` 返回错误，UI 提示「文件过大」。
- `FLEXingImportInboxReadItem` 校验 token：`token.length > 0`、不含 `/`、`stringByStandardizingPath` 后父目录等于收件箱目录（与旧 `RemoveItemInternal` 同一套校验）。

### 5.2 `FLEXingManager/FLEXingImportCoordinator.{h,m}`（协调层）

```objc
// FLEXingManager/FLEXingImportCoordinator.h
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingImportCoordinator : NSObject

+ (instancetype)sharedCoordinator;

/// 入口层调用：同步复制进收件箱，然后主线程入队并尝试消费。
- (void)enqueueFileURL:(NSURL *)url source:(NSString *)source;
- (void)enqueueData:(NSData *)data suggestedName:(NSString *)name source:(NSString *)source;
- (void)enqueueClipboardWithSource:(NSString *)source;

/// 处理 flexing://import...；返回 YES 表示已识别为导入路由（其它 flexing:// 路由返回 NO）。
- (BOOL)handleFlexingURL:(NSURL *)url;

/// 扫描 Documents/Inbox、Documents/Import 以及共享收件箱残留，补充入队。
- (void)scanFallbackInboxes;

/// UI 已就绪（TabBar viewDidAppear / applicationDidBecomeActive / 模态关闭后）时调用。
- (void)noteUIReady;

@end

NS_ASSUME_NONNULL_END
```

内部状态（全部主线程访问，`enqueue*` 允许在任意线程调用但内部只做复制，然后 `dispatch_async(dispatch_get_main_queue())`）：

- `NSMutableArray<NSString *> *pendingTokens`：待消费 token（FIFO）；
- `BOOL draining`：正在展示一条，防止重入；
- `BOOL uiReady`：TabBar 首帧已出现且 App 处于 `UIApplicationStateActive`；
- `NSMutableDictionary<NSString *, NSNumber *> *recentDigests`：内容 SHA-256 → 最近入队时间（只保留 5 秒，定期清理）。

关键流程：

```objc
- (void)enqueueData:(NSData *)data suggestedName:(NSString *)name source:(NSString *)source {
    if (data.length == 0) return;
    if (data.length > 32 * 1024 * 1024) { /* 提示过大，trace */ return; }

    NSString *digest = FLEXingImportSHA256Hex(data);
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSNumber *last = self.recentDigests[digest];
    if (last && now - last.doubleValue < 3.0) {
        FLEXingTraceLaunch(@"manager.import.duplicate",
                           [NSString stringWithFormat:@"source=%@ hash=%@", source, digest]);
        return; // 同一份内容 3 秒内重复投递（冷启动 launchOptions + openURL + 扫描）
    }
    self.recentDigests[digest] = @(now);

    NSError *err = nil;
    NSString *token = FLEXingImportInboxStoreData(data, name, &err);
    if (token.length == 0) { /* trace + 提示 */ return; }
    FLEXingTraceLaunch(@"manager.import.enqueued",
                       [NSString stringWithFormat:@"source=%@ token=%@ bytes=%lu",
                        source, token, (unsigned long)data.length]);
    [self appendTokenAndDrain:token];
}

- (void)noteUIReady {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ [self noteUIReady]; }); return; }
    self.uiReady = (UIApplication.sharedApplication.applicationState == UIApplicationStateActive);
    [self drainIfPossible];
}

- (void)drainIfPossible {
    if (!self.uiReady || self.draining || self.pendingTokens.count == 0) return;
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;

    UIViewController *host = FLEXingShareResolveHost(nil);
    if (!host || host.isBeingPresented || host.isBeingDismissed) {
        // 宿主还在转场：交给下一次 noteUIReady / 0.2s 后重试，不丢队列。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [self drainIfPossible]; });
        return;
    }

    NSString *token = self.pendingTokens.firstObject;
    [self.pendingTokens removeObjectAtIndex:0];
    NSData *raw = FLEXingImportInboxReadItem(token, nil);
    if (raw.length == 0) { [self drainIfPossible]; return; }

    self.draining = YES;
    NSError *gunzipError = nil;
    NSData *payload = FLEXingGunzipIfNeeded(raw, &gunzipError) ?: raw;
    if (payload.length > 128 * 1024 * 1024) { /* 提示过大，消费并继续 */ }

    FLEXingExternalImportKind kind = FLEXingClassifyImportedPayload(payload);
    FLEXingTraceLaunch(@"manager.import.drain",
                       [NSString stringWithFormat:@"token=%@ kind=%ld bytes=%lu",
                        token, (long)kind, (unsigned long)payload.length]);

    __weak typeof(self) weakSelf = self;
    [FLEXingImportPresenter presentPayload:payload
                                sourceName:FLEXingImportSourceNameFromToken(token)
                                      kind:kind
                                  onPresented:^(BOOL presented) {
        FLEXingImportCoordinator *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.draining = NO;
        if (presented) {
            FLEXingImportInboxConsumeItem(token); // 展示成功即消费，避免重启后反复弹
        } else {
            // 展示失败（宿主不可用等）：放回队首，等下一次 UI ready 重试。
            [strongSelf.pendingTokens insertObject:token atIndex:0];
        }
        [strongSelf drainIfPossible];
    }];
}
```

`sourceName` 取 token 去掉时间戳前缀后的原始文件名（找不到就用 token 本身），用于预览页脚注「来源：xxx」。

**启动恢复**：`Coordinator` 初始化（或 `scanFallbackInboxes`）时，把 `FLEXingImportInboxPendingItems()` 里的 token 依次加入 `pendingTokens`（跳过已在本进程队列里的）；这样 App 被杀后重启，未消费的文件会继续进入预览。

### 5.3 `FLEXingImportClassifier` 与 `FLEXingImportPresenter`

**分类器**：把 `FLEXingDataViewController.m:66-121` 的 `FLEXingClassifyImportedPayload` 原样搬到 `FLEXingManager/FLEXingImportClassifier.{h,m}`，同时把 `FLEXingExternalImportKind` 枚举从 `.m` 挪到头文件。方法规则的解析（`importJSONData:` 里的 JSON → `FLEXingRule` 数组、Flex3 plist 解析、跳过计数）也抽成：

```objc
// FLEXingManager/FLEXingImportClassifier.h
typedef NS_ENUM(NSInteger, FLEXingExternalImportKind) {
    FLEXingExternalImportKindUnknown = 0,
    FLEXingExternalImportKindMethodRules = 1,
    FLEXingExternalImportKindNetworkRules = 2,
    FLEXingExternalImportKindSmartPack = 3,
};

FLEXingExternalImportKind FLEXingClassifyImportedPayload(NSData *payload);

/// 解析方法规则（JSON 数组 / 单对象 / {"rules":[...]} / Flex3 plist）。
/// 返回 nil 表示格式不支持；rules 为空数组表示没有可导入规则，skipped 为跳过数。
NSArray<FLEXingRule *> * _Nullable FLEXingParseMethodRulesData(NSData *payload,
                                                               NSUInteger *outSkipped,
                                                               NSString * _Nullable * _Nullable outErrorTitle,
                                                               NSString * _Nullable * _Nullable outErrorMessage);
```

**展示器**：`FLEXingManager/FLEXingImportPresenter.{h,m}`

```objc
@interface FLEXingImportPresenter : NSObject
+ (void)presentPayload:(NSData *)payload
            sourceName:(NSString *)sourceName
                  kind:(FLEXingExternalImportKind)kind
           onPresented:(void (^)(BOOL presented))onPresented;
@end
```

按 `kind` 分流：

| kind | 目标页面 | 呈现方式 | 备注 |
| --- | --- | --- | --- |
| `MethodRules` | `FLEXingImportPreviewViewController` | 模态 `FLEXingNavigationController`（`UIModalPresentationFullScreen`） | 需要给预览页加 `onFinish` 与「取消」按钮，见下 |
| `NetworkRules` | 现有 `importNetworkText:` 的确认流程 | 抽成 `FLEXingNetworkRuleImporter`，用 `FLEXingShowConfirm` 在 `FLEXingShareResolveHost(nil)` 上弹确认 | 可选升级为网络规则导入预览页（与旧版「确认框」一致，先复用） |
| `SmartPack` | `FLEXingPackViewController presentImportPreviewForData:sourceName:host:onInstalled:` | 复用现有三选一弹窗 | `host` 传 `nil`，内部会走 `FLEXingShareResolveHost(host)` |
| `Unknown` | `FLEXingShowNotice(@"无法识别的文件", ...)` | 提示后 `onPresented(YES)` | 文案复用 `FLEXingDataViewController.m:514-517` |

**预览页适配模态**（`FLEXingImportPreviewViewController`）：

- 新增初始化参数与回调：

```objc
- (instancetype)initWithRules:(NSArray<FLEXingRule *> *)rules
                   sourceName:(NSString *)sourceName
                 skippedCount:(NSUInteger)skippedCount
                     onFinish:(void (^ _Nullable)(BOOL imported))onFinish;
```

- 原有 `initWithRules:sourceName:skippedCount:` 保留，内部转发 `onFinish:nil`，保证现有 push 用法不变。
- `importTapped` 导入成功后的确认回调里：若 `onFinish` 存在，先调 `onFinish(YES)`（由 Presenter 负责 dismiss），否则沿用 `popViewControllerAnimated:`。
- 模态呈现时（`self.navigationController.modalPresentationStyle == UIModalPresentationFullScreen` 或 `self == nav.viewControllers.firstObject`）把左上角「全选 / 取消全选」移到表格分区头或底部工具栏，左上角改为「取消」调 `onFinish(NO)`；push 呈现保持现状。
- 不要在这里直接 `dismissViewControllerAnimated:` 自己，交给 `onFinish` 的调用方（Presenter / Coordinator），避免「dismiss 正在转场的控制器」告警与卡死。

**网络规则导入抽取**（`FLEXingManager/FLEXingNetworkRuleImporter.{h,m}`）：

- 把 `FLEXingDataViewController.m:339-444` 的 `importNetworkText:sourceName:` 拆成「解析与统计（纯函数）→ 确认文案 → 合并写入 → 完成提示」四步；
- `DataViewController` 的手动剪贴板 / 文件导入改为调用同一份 importer，保证外部打开与手动导入行为完全一致；
- Presenter 调用时传入 `host:nil`，内部同样用 `FLEXingShareResolveHost` 找宿主；用户取消确认时 `onPresented(YES)`（文件已展示过，消费掉，避免下次再弹）。

**方法规则导入的「直接」程度**：默认仍进入预览页（用户可勾选、看覆盖提示），只是**打开 App 后第一屏就是它**；如果希望彻底一步到位，可在 `flexing://import` 增加 `auto=1`（仅方法规则直接合并，跳过预览；默认关闭），不建议作为默认行为。

### 5.4 `FLEXingDataViewController` 与 `FLEXingTabBarController` 的改动

- `FLEXingDataViewController` 保留现有手动入口（剪贴板 / 文件 / 导出），内部改为调用 `FLEXingImportClassifier`、`FLEXingImportPresenter` / `FLEXingNetworkRuleImporter`，删除重复的 static 分类函数与网络解析逻辑。
- `handleRoute:` 增加 `import`：`flexing://import` 由 `AppDelegate` 直接交给 `Coordinator`，不需要经过 `TabBar.openRoute:`；`openRoute:` 保持只处理 `network / subscriptions / packs / test`。
- `FLEXingTabBarController` 增加：

```objc
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [[FLEXingImportCoordinator sharedCoordinator] noteUIReady];
}
```

- 外部打开时**不再切 Tab**：预览页以模态覆盖当前页面；用户取消或导入完成后回到打开前的页面。若希望导入完成后落到「导入导出」页，可在 `onFinish(YES)` 里先 `self.selectedIndex = 2` 再 dismiss，但这是可选 UX，不影响主链路。

### 5.5 `FLEXingAppDelegate` 的改动

保持现有启动性能优化不变（`FLEXingManagerLaunchTasksCompleted`、`0.25 * NSEC_PER_SEC` 首帧后任务、trace 格式），只增加入口接线：

```objc
// didFinishLaunchingWithOptions: 末尾，替换现有只处理 flexing:// 的分支
NSURL *launchURL = launchOptions[UIApplicationLaunchOptionsURLKey];
if ([launchURL isKindOfClass:NSURL.class]) {
    if (launchURL.isFileURL) {
        [[FLEXingImportCoordinator sharedCoordinator] enqueueFileURL:launchURL source:@"launch-file"];
    } else if ([launchURL.scheme.lowercaseString isEqualToString:@"flexing"]) {
        if (![[FLEXingImportCoordinator sharedCoordinator] handleFlexingURL:launchURL]) {
            dispatch_async(dispatch_get_main_queue(), ^{ [self openRouteURL:launchURL]; });
        }
    }
}

- (BOOL)application:(UIApplication *)application
            openURL:(NSURL *)url
            options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options {
    if (url.isFileURL) {
        [[FLEXingImportCoordinator sharedCoordinator] enqueueFileURL:url source:@"open-url"];
        return YES;
    }
    if ([url.scheme.lowercaseString isEqualToString:@"flexing"]) {
        if ([[FLEXingImportCoordinator sharedCoordinator] handleFlexingURL:url]) return YES;
        [self openRouteURL:url];
        return YES;
    }
    return NO;
}

- (void)applicationDidBecomeActive:(UIApplication *)application {
    if (!FLEXingManagerLaunchTasksCompleted) return;
    // ……现有同步逻辑不变……
    [[FLEXingImportCoordinator sharedCoordinator] scanFallbackInboxes];
    [[FLEXingImportCoordinator sharedCoordinator] noteUIReady];
}
```

注意：

- `enqueueFileURL:` 内部同步复制（`startAccessingSecurityScopedResource` → 读 → 写收件箱 → `stop`），**必须在 `openURL` 返回前完成**；不要把 URL 本身丢到后台队列稍后读，security scope 可能已经失效。
- 冷启动时 `launchOptions` 里是文件 URL 时不会回调 `openURL`；热启动只回调 `openURL`。两条路径都只入队，由 `viewDidAppear` 后的 `noteUIReady` 统一消费。
- `didBecomeActive` 在冷启动时早于首帧后的启动任务触发（现有 `FLEXingManagerLaunchTasksCompleted` 守卫已处理）；`scanFallbackInboxes` 放在守卫之后，避免首帧前扫盘。**冷启动还要在现有 `0.25 * NSEC_PER_SEC` 的首帧后任务块里补一次 `scanFallbackInboxes`**（`viewDidAppear` 早于该任务块时也能靠这一次扫描覆盖「系统把文件拷进 `Documents/Inbox` 但没回调 `openURL`」的兜底场景），然后再由 `viewDidAppear` 的 `noteUIReady` 消费：
  ```objc
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
      FLEXingManagerLaunchTasksCompleted = YES;
      // ……现有启动任务……
      [[FLEXingImportCoordinator sharedCoordinator] scanFallbackInboxes];
  });
  ```
- 若 App 被系统在后台挂起期间收到文件打开请求，`openURL` 会把 App 拉回前台并触发 `didBecomeActive`；`noteUIReady` 会重新置 `uiReady` 并消费。

### 5.6 `scanFallbackInboxes` 扫描范围

按修改时间升序扫描以下目录，对每个普通文件调用 `enqueueFileURL:source:`（内部做内容哈希去重，不会与 `openURL` 重复）：

1. `<App 容器>/Documents/Inbox/`：`LSSupportsOpeningDocumentsInPlace = NO` 时系统自动复制进来的文件；若 `openURL` 没回调（旧版本真机出现过），这是兜底。入队复制成功后删除该文件。
2. `<App 容器>/Documents/Import/`：Files 文件夹投放目录（P2）。入队复制成功后删除该文件（源文件在用户的 Files 位置仍有副本；如需保留可改为移动到 `Documents/Import/.processed/`，但不建议，避免下次扫描重复入队）。
3. 共享收件箱 `<jbroot>/var/mobile/Library/Preferences/FLEXingImportInbox/`：由注入侧 / 分享扩展 / 外部工具投递的条目；由 `pendingTokens` 恢复逻辑统一处理，不在这里重复入队。

目录在 `didFinishLaunching` 首帧后任务里 `createDirectoryAtPath:withIntermediateDirectories:` 创建一次（`Documents/Import` 与共享收件箱）。

### 5.7 `Info.plist` 改动（P2）

在 `FLEXingManager/Resources/Info.plist` 的 `CFBundleIdentifier` 之后、`CFBundleInfoDictionaryVersion` 之前加入（顺序不影响解析，保持文件可读即可）：

```xml
<!-- 「用 FLEXing 打开」：声明可接收规则 JSON / plist / 文本 / 扩展包。
     同时写 LSItemContentTypes 与 CFBundleTypeExtensions：前者给 Files 与现代分享面板，
     后者照顾仍用 UIDocumentInteractionController 的来源 App。 -->
<key>CFBundleDocumentTypes</key>
<array>
    <dict>
        <key>CFBundleTypeName</key>
        <string>FLEXing 规则文件</string>
        <key>CFBundleTypeRole</key>
        <string>Editor</string>
        <key>LSHandlerRank</key>
        <string>Alternate</string>
        <key>LSItemContentTypes</key>
        <array>
            <string>public.json</string>
            <string>com.apple.property-list</string>
            <string>public.plain-text</string>
            <string>com.github.devnoname120.flexing.fxpack</string>
            <string>public.data</string>
        </array>
        <key>CFBundleTypeExtensions</key>
        <array>
            <string>json</string>
            <string>gz</string>
            <string>plist</string>
            <string>txt</string>
            <string>list</string>
            <string>conf</string>
            <string>yaml</string>
            <string>yml</string>
            <string>fxpack</string>
        </array>
    </dict>
</array>
<!-- 智能扩展包的自定义 UTI：让 Files 正确显示类型并稳定关联到 FLEXing。 -->
<key>UTExportedTypeDeclarations</key>
<array>
    <dict>
        <key>UTTypeIdentifier</key>
        <string>com.github.devnoname120.flexing.fxpack</string>
        <key>UTTypeDescription</key>
        <string>FLEXing 智能扩展包</string>
        <key>UTTypeConformsTo</key>
        <array>
            <string>public.data</string>
        </array>
        <key>UTTypeTagSpecification</key>
        <dict>
            <key>public.filename-extension</key>
            <array>
                <string>fxpack</string>
            </array>
            <key>public.mime-type</key>
            <string>application/x-flexing-fxpack</string>
        </dict>
    </dict>
</array>
<!-- 让 FLEXing 的 Documents 出现在「文件」App 的 On My iPhone 下（「存储到文件」可直接选 FLEXing）。
     两个键需要同时为 YES；不要设置 UISupportsDocumentBrowser（那是文档浏览器 App 专用）。 -->
<key>UIFileSharingEnabled</key>
<true/>
<key>LSSupportsOpeningDocumentsInPlace</key>
<true/>
```

`flexing` URL scheme 已有（`Info.plist:30-42`），不需要改。

**关于 `public.data` 的取舍**：它让 FLEXing 出现在几乎所有文件的「打开方式」里，兼容性最好，但列表里会显得杂（图片 / 视频 / 压缩包也能选 FLEXing，进去后提示无法识别）。如果更在意列表干净，可以去掉 `public.data`，只保留具体类型（json / plist / text / fxpack）与扩展名列表；代价是部分把文件 UTI 标成 `public.data` 的来源 App 不再显示 FLEXing。建议先保留 `public.data`，P2 真机验证后再决定是否收窄。

### 5.8 `flexing://import` 路由协议

`AppDelegate` 现有的 `openRouteURL:`（`:316-337`）只把 `url.host` 传给 `TabBar.openRoute:`，会丢掉 query。改为先交给 `Coordinator.handleFlexingURL:`，返回 `NO` 再走旧逻辑。

| 参数 | 取值 | 说明 |
| --- | --- | --- |
| `src` | `inbox`（默认）/ `clipboard` / `path` / `url` | 来源类型 |
| `token` | 收件箱条目文件名 | `src=inbox` 时指定条目；省略则取最新一条 |
| `path` | percent-encoded 绝对路径 | 仅允许收件箱、`Documents/Inbox`、`Documents/Import` 下的普通文件 |
| `url` | percent-encoded `http(s)://` | 可选（P2 再做）：下载后导入，限 32MB，复用订阅下载能力 |
| `auto` | `0`（默认）/ `1` | 可选：`1` 时方法规则跳过预览直接合并；扩展包仍走三选一；网络规则仍确认 |

示例：

```
flexing://import                                   # 导入共享收件箱里最新一条
flexing://import?src=clipboard                     # 导入剪贴板文本（规则 JSON / 网络规则文本）
flexing://import?src=inbox&token=1735123456789-ab12-FLEXingRules.json
flexing://import?path=%2Fvar%2Fmobile%2FLibrary%2FPreferences%2FFLEXingImportInbox%2Fxxx.json
flexing://import?src=url&url=https%3A%2F%2Fexample.com%2Frules.json
```

`handleFlexingURL:` 解析用 `NSURLComponents` 的 `queryItems`（自动 percent-decode），要求 `host.lowercaseString == @"import"`；其它 host 返回 `NO`。`src=clipboard` 读 `UIPasteboard.generalPasteboard.string`（iOS 16+ 首次会弹系统粘贴授权，属正常现象），转 UTF-8 `NSData` 后 `enqueueData:suggestedName:@"剪贴板"`。`src=path` 必须过白名单校验：

```objc
static BOOL FLEXingImportPathAllowed(NSString *path) {
    NSString *resolved = [[path stringByStandardizingPath] stringByResolvingSymlinksInPath];
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
    NSArray<NSString *> *roots = @[
        [FLEXingImportInboxDirectory() stringByStandardizingPath],
        [[docs stringByAppendingPathComponent:@"Inbox"] stringByStandardizingPath],
        [[docs stringByAppendingPathComponent:@"Import"] stringByStandardizingPath],
    ];
    for (NSString *root in roots) {
        if (root.length == 0) continue;
        if ([resolved isEqualToString:root]) return NO; // 目录本身不行
        if ([resolved hasPrefix:[root stringByAppendingString:@"/"]]) {
            BOOL isDir = NO;
            if (!FLEXingPathExistsAndIsDirectory(resolved, &isDir) || isDir) return NO;
            return YES;
        }
    }
    return NO;
}
```

安全说明：`FLEXingManager` 有 `no-sandbox`，`path` 参数如果不设白名单等于开放任意文件读取（虽然只能读进规则解析器，但仍应最小化）。白名单只覆盖「投递目录」，其它路径一律拒绝并写 trace。

### 5.9 分享扩展（P3，可选）

如果确实想要「分享面板第一层直接出现 FLEXing」，再恢复分享扩展，但**只做文件搬运**：

- 目录 `FLEXingShare/`，`Info.plist`：`CFBundlePackageType = XPC!`，`NSExtensionPointIdentifier = com.apple.share-services`，`NSExtensionPrincipalClass = FLEXingShareViewController`，`NSExtensionActivationRule` 至少支持文件 / 文本 / URL。
- 构建（旧 `FLEXingShare/Makefile` 已验证过的关键点，别再踩）：
  - `FLEXingShare_DYNAMIC_LIBRARY = 0` + `FLEXingShare_LDFLAGS += -Wl,-e,_NSExtensionMain`，保证产物是 `MH_EXECUTE`（3.7.21 的现象是点分享后屏幕暗一下弹回，根因是 Theos `bundle.mk` 默认 `-dynamiclib` 产出 `MH_DYLIB`，系统无法 exec）；
  - `-DFLEXING_MANAGER_APP=1`（扩展也在 App 沙盒内，不能硬链 `libroothide.dylib`）；
  - 签名用 `platform-application` + `no-sandbox` entitlements，否则写不进 jbroot 收件箱；
  - 打进 `FLEXingManager.app/PlugIns/FLEXingShare.appex`，根 Makefile 的 `before-package` 做规范化与校验（旧实现有完整脚本可参考 `git show a90fbcc^:Makefile`）。
- 逻辑：进入扩展后遍历 `extensionContext.inputItems` 的 `NSItemProvider`，`loadFileRepresentationForTypeIdentifier:@"public.data"`（或 `loadItemForTypeIdentifier`）拿到临时 URL 与 suggestedName，调用 `FLEXingImportInboxStoreFileURL`（新接口，内部做扩展名嗅探）落盘；全部完成后尝试 `[self.extensionContext openURL:flexing://import?token=... completionHandler:]` 唤起管理端。
- 兜底：扩展内 `openURL` 在部分系统 / 越狱环境不稳定；失败时不报错，界面显示「已存入收件箱，请打开 FLEXing」，用户打开 FLEXing 后 `Coordinator` 会自动消费收件箱。
- 不要把解析、预览、导入逻辑放进扩展：扩展内存上限约 120MB，大文件 / gzip 解压容易被杀；保持「复制文件 + 提示」即可。

### 5.10 注入侧 FLEX 面板（可选增强）

注入侧已经有「在管理端打开」的 `flexing://` 用法。可以在导出规则 / AI 分析包后增加「用 FLEXing 导入」：

- 注入进程没有 `no-sandbox`，但共享收件箱路径在 jbroot 下且权限 `0777`? 目前共享 Preferences 是注入侧可写的；收件箱目录建在共享 Preferences 下（`<jbroot>/var/mobile/Library/Preferences/FLEXingImportInbox`），注入侧按同样路径写文件（权限 `0644` 可能对管理端可读即可；若管理端以 platform-application 运行，读没问题）。
- 写完后 `openURL:flexing://import?token=...`（注入侧在宿主 App 内调 `UIApplication openURL:` 会被系统限制，通常需要 `LSApplicationWorkspace` 或 `openURL` 私有 API；更稳妥的是只写收件箱 + 发 Darwin 通知，由管理端下次前台消费）。文档里作为可选，不纳入 P0–P2 的验收。

---

## 6. 关键时序

### 6.1 冷启动（App 被杀，从文件「用 FLEXing 打开」）

```
系统 → FLEXing 进程启动
  AppDelegate didFinishLaunching
    → enqueueFileURL(launchURL, @"launch-file")
        同步复制到收件箱（或从 Documents/Inbox 移入）
        SHA-256 去重 → token 入 pendingTokens
    → 建 window / TabBar（现有逻辑）
  0.25s 后：首帧启动任务（现有逻辑）
    → scanFallbackInboxes（Documents/Inbox、Documents/Import 兜底）
  TabBar viewDidAppear
    → Coordinator noteUIReady → drainIfPossible
        host = FLEXingShareResolveHost(nil)
        read token → gunzip → classify
        presentPayload(...) 模态预览
        present 完成 → consume(token)
```

`applicationDidBecomeActive` 在冷启动时早于 `viewDidAppear`，此时 `FLEXingManagerLaunchTasksCompleted == NO`，直接 return（现有守卫），不会抢跑；`viewDidAppear` 一定在首帧后，是可靠的消费时机。

### 6.2 热启动（App 在后台 / 前台）

```
系统 → application:openURL:options: (fileURL)
  → enqueueFileURL(url, @"open-url") 同步复制 → pendingTokens
  → return YES
系统 → applicationDidBecomeActive
  → 现有同步任务
  → scanFallbackInboxes（Documents/Inbox、Documents/Import；内容哈希去重）
  → noteUIReady → drainIfPossible（若当前有弹窗，FLEXingShareResolveHost 追到最上层）
```

### 6.3 前台且已有模态弹窗

`FLEXingShareResolveHost(nil)` 沿 `presentedViewController` 追到最上层（`Shared/FLEXingShareCenter.m:56-76`，上限 16 层），预览模态会叠在它上面；如果宿主正在 `isBeingPresented` / `isBeingDismissed`，`drainIfPossible` 延迟 0.2s 重试，不消费、不丢队列。

### 6.4 启动时收件箱有残留（上次被杀 / 崩溃）

`Coordinator` 初始化时把 `FLEXingImportInboxPendingItems()` 全部加入 `pendingTokens`；`noteUIReady` 后按 FIFO 逐个消费。每条展示成功即删除，所以不会无限循环；用户取消后想再次导入，从来源文件重新打开即可。

### 6.5 用户取消 / 导入完成

- 预览页「取消」→ `onFinish(NO)` → Presenter dismiss → Coordinator `onPresented(YES)` → `consume(token)`（文件已从收件箱删除，不会下次再弹）。
- 预览页「导入」→ 写入规则 → 确认框 → `onFinish(YES)` → dismiss → consume。
- 网络规则确认框「取消」/「导入」→ 同样 consume。
- 扩展包三选一：`presentImportPreviewForData` 是异步弹窗（无 completion 回调），`onPresented(YES)` 在调用后立即返回；弹窗关闭后由 `Coordinator` 的下一次 `noteUIReady` 继续消费下一条。

---

## 7. 文件格式与目标页映射

| 文件内容 | 识别方式 | 目标页面 / 动作 |
| --- | --- | --- |
| 方法规则 JSON 数组 / 单对象 / `{"rules":[...]}` | 对象含 `bundleIdentifier` / `ruleUUID` / `typeEncoding` / `className+selector` | 模态 `FLEXingImportPreviewViewController`（逐条勾选 → 合并写入） |
| Flex3 `patches.plist` | JSON 解析失败后 `rulesFromFlex3PlistData:` 命中 | 同上（来源名「Flex3 补丁」或文件名） |
| `.json.gz` | 魔数 `1F 8B`，`FLEXingGunzipIfNeeded` 自动解压 | 按解压后内容分类 |
| FLEXing 网络规则 / 订阅导出 JSON | `FLEXingNetworkRulesFromJSONObject` / `subscriptionsFromJSONObject` 命中 | 网络规则确认框 → `mergeLocalRules:` / `mergeSubscriptions:` |
| sing-box JSON | 网络规则解析器命中 | 同上 |
| Loon / Surge / Shadowrocket / Quantumult X / Clash YAML / AdGuard / hosts / Dnsmasq 等文本 | `FLEXingNetworkRulesFromText` 命中 | 同上 |
| `.fxpack`（gzip JSON）或 `FLEXing.Pack/v1` 明文 | `format == FLEXingPackFormatIdentifier` | `FLEXingPackViewController presentImportPreviewForData:` 三选一 |
| 其它 / 空文件 / 损坏 gzip | `Unknown` / 解压失败 | `FLEXingShowNotice` 提示；文件已消费，不反复弹 |

---

## 8. 去重、清理与错误处理

| 场景 | 策略 |
| --- | --- |
| 冷启动同一文件同时出现在 `launchOptions` 与 `Documents/Inbox` | 复制进收件箱时算 SHA-256，3 秒窗口内同哈希只入队一次；`Documents/Inbox` 原文件复制成功后立即删除 |
| 用户连续两次打开同一文件 | 超过 3 秒窗口后允许再次入队（新 token），正常弹预览；符合「重新导入」预期 |
| 收件箱残留（被杀 / 崩溃） | 启动时扫描并消费；展示成功即删，不会反复弹 |
| 未知格式 | 提示后消费删除；trace 记 `manager.import.unknown` |
| 超大文件（>32MB 原始 / >128MB 解压后） | 拒绝入队并提示；不读入内存；trace 记 `manager.import.too-large` |
| 损坏 gzip | `FLEXingGunzipIfNeeded` 返回 nil → 提示「解压失败」；消费删除 |
| 收件箱清理 | 启动时 `FLEXingImportInboxCleanup(7 * 86400)`；只清理收件箱目录内、非当前 pending 的旧文件 |
| 路径安全 | token 校验拒绝 `/` 与 `..`；`src=path` 白名单 + 解析符号链接后校验 + 普通文件校验 |

---

## 9. 安全与稳定性清单

- **不自动启用导入规则**：方法规则沿用预览页勾选与合并语义；网络规则沿用确认框；扩展包沿用三选一。`auto=1` 只跳过方法规则预览，不改变启用状态继承逻辑。
- **不覆盖用户本地状态**：复用 `FLEXingImportPreviewViewController.m:196-211` 的合并逻辑（同 UUID / 同目标覆盖，保留 `enabled` / `pinned`）。
- **路径与大小限制**：见 §5.8、§8；`flexing://import?path=` 仅白名单目录。
- **线程**：`enqueueFileURL:` 在调用线程同步复制（`AppDelegate` 主线程，文件小）；`pendingTokens` / `draining` / `uiReady` 只在主线程读写；收件箱文件操作可在主线程（几 KB）完成，超过 1MB 的读取可放后台但需先复制完成。
- **生命周期**：不依赖固定延时；`noteUIReady` 在 `viewDidAppear` 与 `didBecomeActive` 都触发；宿主转场中延迟重试，不丢队列。
- **不引入 scene 兼容问题**：当前无 scene manifest；若未来添加，必须同步实现 `scene:openURLContexts:` 与 `scene:willConnectToSession:` 的 URL 处理，并在本文档补充。
- **trace 格式**：新增事件必须符合 `FLEXingTraceLaunch` 的「`时间 | pid=.. | bundle=.. | proc=.. | event | detail`」格式，detail 内不要出现换行；建议事件见 §11.3。
- **构建约束**：新文件加入 `Makefile` 的 `FLEXingManager_FILES`（共享层如同时给 tweak 用，也要加入 `$(TWEAK_NAME)_FILES`）；不要破坏 `tools/test_smartpacks.py` 现有断言（特别是 `FLEXingManagerLaunchTasksCompleted`、`0.25 * NSEC_PER_SEC`、`FLEXingManagerAutoSyncBuiltInPacks`、内置包相关断言）。
- **`.patch` / `.sh` 约定**：本方案不改 `Patches/` 与补丁脚本，无需调整 `expected_order`。

---

## 10. 分阶段实施计划

### P0：`flexing://import?src=clipboard`（最小验证，不改 Info.plist）

改动：

- `FLEXingManager/FLEXingImportCoordinator.{h,m}`（先只实现 `handleFlexingURL:` 的 `clipboard` 分支 + `enqueueData:` + `noteUIReady` / `drain` 骨架）；
- `FLEXingManager/FLEXingImportPresenter.{h,m}`（先只支持方法规则预览）；
- `FLEXingAppDelegate.m`：`openURL` / `launchOptions` 的 `flexing://` 先交给 Coordinator，返回 NO 再走 `openRouteURL:`；
- `FLEXingTabBarController.m`：`viewDidAppear` 调 `noteUIReady`；
- `FLEXingImportPreviewViewController.{h,m}`：加 `onFinish` 与模态取消按钮；
- `Makefile`：加入新源文件。

验收：复制一份规则 JSON → 用快捷指令或 Safari 打开 `flexing://import?src=clipboard` → App 冷启动 / 热启动都直接出现导入预览；导入后规则生效；trace 有 `manager.import.*`。

### P1：收件箱 + 协调器 + 文件 URL 打开（核心闭环）

改动：

- `Shared/FLEXingImportInbox.{h,m}`（从旧 `FLEXingShareInbox` 瘦身）；
- `FLEXingManager/FLEXingImportClassifier.{h,m}`（搬 `FLEXingClassifyImportedPayload` + 方法规则解析）；
- `FLEXingManager/FLEXingNetworkRuleImporter.{h,m}`（抽 `importNetworkText:`）；
- 完成 `FLEXingImportCoordinator`（队列、SHA-256 去重、启动恢复、`scanFallbackInboxes`、`src=inbox` / `path`）；
- `FLEXingAppDelegate.m`：`launchOptions` / `openURL` 的文件 URL → `enqueueFileURL:source:`；`didBecomeActive` 扫描；
- `FLEXingDataViewController.m`：手动入口复用 classifier / importer / presenter，删除重复代码；
- `FLEXingImportPresenter` 补齐网络规则、扩展包、unknown 分支。

验收：

- 把规则文件放进 `<App 容器>/Documents/Inbox/`（或用 Filza 放到共享收件箱）→ 冷启动 FLEXing → 直接弹对应预览；
- 模拟 `openURL`（`uiopen` 或文件 App「打开方式」若已可见）→ 冷/热启动都只弹一次；
- 连续投递两份文件 → 依次弹两个预览（第一个处理完再弹第二个）；
- 未知文件 / 损坏 gzip / 超大文件提示正确且不反复弹。

### P2：Info.plist 文档类型 + Files 文件夹投放

改动：

- `FLEXingManager/Resources/Info.plist`：按 §5.7 增加 `CFBundleDocumentTypes`、`UTExportedTypeDeclarations`、`UIFileSharingEnabled`、`LSSupportsOpeningDocumentsInPlace`；
- `FLEXingImportCoordinator`：启动时创建 `Documents/Import`；`scanFallbackInboxes` 扫描 `Documents/Import`；
- `postinst`：保持现有 `uicache -p` + `killall lsd/SpringBoard`；可选增加安装后自检日志（`plutil -extract CFBundleDocumentTypes xml1 -o - "$APP/Info.plist"` 非空才打印 OK）；
- `tools/test_smartpacks.py`：新增 plist 与入口断言（见 §11.1）；
- `README.md`：更新「分享与导出」与 FAQ（当前第 415、617 行明确写着已移除；实现后改为说明新入口与「找不到入口」排查步骤）。

验收：

- 「文件」App 长按规则 JSON → 分享 → 列表出现 FLEXing（可能在「更多」里），点击后冷启动直达预览；
- 「文件」App 的「On My iPhone → FLEXing」可见；把文件存到 `Import` 文件夹后打开 FLEXing → 自动弹预览；
- 微信 / QQ「用其他应用打开」出现 FLEXing（不同版本可能只在「更多」里）；
- 未出现时按 §12.2 排查，能通过 Files 文件夹或 `flexing://import` 正常使用。

### P3（可选）：精简分享扩展

按 §5.9 恢复 `FLEXingShare.appex`，只做「复制到收件箱 + 尝试打开管理端」。验收：分享面板点 FLEXing 后自动保存并打开管理端预览；`openURL` 失败时提示「已存入收件箱，请打开 FLEXing」，手动打开 FLEXing 能自动弹出。若排期紧张，P3 可以长期不做，P1 + P2 已覆盖「用 FLEXing 打开」的主诉求。

---

## 11. 测试计划

### 11.1 静态断言（`tools/test_smartpacks.py` 新增）

- `FLEXingManager/Resources/Info.plist`：
  - 含 `CFBundleDocumentTypes`，`LSItemContentTypes` 至少包含 `public.json`、`com.apple.property-list`、`public.plain-text`、`public.data`；`LSHandlerRank == Alternate`；`CFBundleTypeRole == Editor`；
  - 含 `UTExportedTypeDeclarations`，`UTTypeIdentifier == com.github.devnoname120.flexing.fxpack`，扩展名 `fxpack`；
  - `UIFileSharingEnabled == true`、`LSSupportsOpeningDocumentsInPlace == true`；
  - **不含** `UISupportsDocumentBrowser`；
  - `CFBundleURLTypes` 仍包含 `flexing`。
- `FLEXingAppDelegate.m`：
  - 同时处理 `UIApplicationLaunchOptionsURLKey` 的 `isFileURL` 与 `application:openURL:options:` 的 `isFileURL`，且都调用 `FLEXingImportCoordinator` 的入队方法；
  - `openURL` 中 `flexing://` 先尝试 `handleFlexingURL:`，返回 NO 再走 `openRouteURL:`；
  - 不含固定 `0.3 * NSEC_PER_SEC` / `attempt < 20` 这类旧延时重试；
  - 仍保留 `FLEXingManagerLaunchTasksCompleted` 与 `0.25 * NSEC_PER_SEC`（现有断言不能回归）。
- `Shared/FLEXingImportInbox.m`：
  - 使用 `FLEXING_ROOT_PATH_NS` 解析目录；
  - 存在 token 路径校验（`stringByStandardizingPath` + 父目录等于收件箱目录）；
  - 存在大小上限常量（32MB）与扩展名嗅探函数。
- `FLEXingManager/FLEXingImportCoordinator.m`：
  - 有内容哈希去重时间窗（`3.0`）、`pendingTokens` 恢复、`noteUIReady` / `drainIfPossible`、`scanFallbackInboxes`；
  - 没有 `dispatch_after` 固定 0.3s 才展示的旧逻辑（0.2s 重试仅用于宿主转场，可保留）。
- `Makefile`：新增文件同时出现在 `FLEXingManager_FILES`（以及需要时的 `$(TWEAK_NAME)_FILES`），且不改变补丁脚本 `expected_order`。

### 11.2 真机矩阵

| 维度 | 用例 |
| --- | --- |
| 入口 | `openURL` 文件、`launchOptions` 文件、`Documents/Inbox` 兜底、`Documents/Import`、`flexing://import?src=clipboard`、`src=inbox&token=`、`src=path=` |
| 进程状态 | 冷启动（上划杀掉）、后台挂起、前台无弹窗、前台有模态、系统权限弹窗在屏上 |
| 文件类型 | 方法规则 JSON（数组 / 单对象 / `{"rules":[]}`）、`.json.gz`、Flex3 plist、网络规则 JSON、Clash / Loon / hosts 文本、`.fxpack`、`FLEXing.Pack/v1` JSON、未知二进制、空文件、损坏 gzip、无扩展名文件、中文 / 空格 / emoji 文件名 |
| 交互 | 预览全选 / 取消全选 / 单条取消 / 导入 / 取消；网络规则确认 / 取消；扩展包三选一；导入完成提示 |
| 边界 | 同一文件 2 秒内多路投递只弹一次；超过 3 秒再次打开会再弹；批量两份依次弹；预览中杀进程后重启不再重复弹（已消费）或按预期恢复（未消费）；超大文件提示 |
| 环境 | roothide、rootless、rootful 各至少一台；iOS 15 / 16 / 17 至少覆盖两台 |

### 11.3 Trace 事件建议

| 事件 | detail 示例 |
| --- | --- |
| `manager.import.received` | `source=open-url name=FLEXingRules.json bytes=12345 state=1 inPlace=1` |
| `manager.import.enqueued` | `source=open-url token=1735...-ab12-FLEXingRules.json bytes=12345` |
| `manager.import.duplicate` | `source=launch-file hash=<sha256 前 16 位>` |
| `manager.import.drain` | `token=... kind=1 bytes=12345` |
| `manager.import.presented` | `token=... kind=1 host=FLEXingTabBarController` |
| `manager.import.failed` | `token=... reason=read-failed` / `too-large` / `unknown` |

排查命令（真机 shell）：

```sh
plutil -p /Applications/FLEXingManager.app/Info.plist | grep -A12 CFBundleDocumentTypes
uicache -p /Applications/FLEXingManager.app && killall lsd SpringBoard   # 入口不出现时刷新注册
uiopen "flexing://import?src=clipboard"                                  # 有 uiopen 时直接测路由
ls -l /var/mobile/Library/Preferences/FLEXingImportInbox                 # roothide 下路径带 .jbroot 前缀
# roothide 下共享路径带 .jbroot 前缀；管理端 trace 通常落在 FLEXing 自己容器的
# Library/Preferences/com.github.devnoname120.flexing.launchtrace.log（或 jbroot 共享 Preferences），
# 以「设置 → 数据与诊断 → 注入诊断」显示为准
grep 'manager.import' /var/mobile/Library/Preferences/com.github.devnoname120.flexing.launchtrace.log | tail -20
```

（`FLEXingTraceLaunch` 的候选路径见 `Shared/FLEXingConfig.m:155-191`：管理端优先写自己容器的 `Library/Preferences`，注入侧优先写宿主容器；诊断页会汇总显示，无需手动找路径。）

---

## 12. 风险、备选方案与排查

### 12.1 方案对比

| 方案 | 冷/热启动稳定性 | 用户步数 | 是否受 LaunchServices 影响 | 工作量 | 结论 |
| --- | --- | --- | --- | --- | --- |
| 旧方案：AppDelegate 直连 UI + 多路去重 | 低（固定延时 / 多路竞态） | 1 | 是 | 中 | 已证明不可维护，不回到老路 |
| 本文：收件箱 + 单一消费者 + 模态展示 | 高（队列持久化、无固定延时） | 1 | 是（文档类型入口） | 中 | **推荐主线** |
| Files 文件夹投放（P2） | 高（不依赖文档类型匹配） | 2–3（存储到文件 → 打开 FLEXing） | 否 | 低 | **必备兜底** |
| `flexing://import`（P0） | 高 | 1（快捷指令 / 链接） | 否 | 低 | **先做，验证链路** |
| 分享扩展（P3） | 中（扩展打包 / pluginkit 注册 / 内存限制） | 1 | 否（但依赖扩展注册） | 高 | 可选增强，不作核心 |
| 用户自建快捷指令 | 高 | 2（共享表单 → 运行） | 否 | 零代码 | 可作为 P0 的临时用法写进说明 |

### 12.2 「用 FLEXing 打开」入口不出现 / 没反应时的排查顺序

1. **确认安装包里的 plist 有文档类型**：`plutil -p /Applications/FLEXingManager.app/Info.plist | grep -A8 CFBundleDocumentTypes`。没有 → 打包/安装的是旧版本或 plist 未更新。
2. **刷新 LaunchServices**：`uicache -p /Applications/FLEXingManager.app && killall lsd SpringBoard`（或重装 deb / 重启桌面）。越狱环境下 `postinst` 的注册可能滞后。
3. **确认来源 App 是否过滤**：换「文件」App 长按 → 分享测试；微信 / QQ 的「用其他应用打开」可能只列特定类型，文件没有扩展名或被标成未知 UTI 时不会出现 FLEXing。把文件先存到「文件」App 再试。
4. **看 trace**：有没有 `manager.import.received`。没有 → 系统根本没把文件交给 FLEXing（入口/注册问题）；有 `received` 但没有 `presented` → 看 `drain` / `failed` 的 reason（读失败、宿主不可用、过大、无法识别）。
5. **用兜底入口验证导入链路本身**：`flexing://import?src=clipboard` 或把文件放进 `Documents/Import` 再打开 FLEXing。兜底能用、只有文档类型入口不行 → 问题在 LaunchServices 注册或来源 App 过滤，不是导入逻辑。
6. **检查 `LSSupportsOpeningDocumentsInPlace` 相关行为**：in-place 模式下 URL 指向原文件且带 security scope，复制失败会表现为「读取失败」；确认 `startAccessingSecurityScopedResource` 返回 YES 并已复制进收件箱；`Documents/Inbox` 路径则应能直接读。
7. **冷启动首帧慢**：新方案不依赖固定延时；若仍偶发不弹，看 trace 里 `noteUIReady` 是否触发（`viewDidAppear` 是否被模态/转场阻塞）。

### 12.3 已知取舍

- 预览页用模态呈现后，返回路径与旧 push 不同；若用户习惯「导入完回到导入导出页」，可在 `onFinish(YES)` 里切 Tab 后再 dismiss。
- 展示成功即消费收件箱文件：用户取消后需要从来源文件重新打开；这是为了彻底避免「每次回前台反复弹」。
- `public.data` 让 FLEXing 出现在很多文件的打开方式里，列表略杂；可按 §5.7 收窄。
- 分享扩展（P3）不解决任何核心问题，只是减少一次「更多」点击；不建议在 P1/P2 验证前投入。

---

## 13. 附录：关键代码骨架

### A. `Shared/FLEXingImportInbox.m` 关键实现要点

```objc
NSString *FLEXingImportInboxDirectory(void) {
    return FLEXING_ROOT_PATH_NS(@"/var/mobile/Library/Preferences/FLEXingImportInbox");
}

static BOOL FLEXingImportTokenAllowed(NSString *token) {
    if (token.length == 0 || [token containsString:@"/"] || [token isEqualToString:@"."] ||
        [token isEqualToString:@".."]) return NO;
    NSString *dir = [FLEXingImportInboxDirectory() stringByStandardizingPath];
    NSString *path = [[dir stringByAppendingPathComponent:token] stringByStandardizingPath];
    return [[path stringByDeletingLastPathComponent] isEqualToString:dir];
}

// StoreData: 清洗 nameHint → 生成 token → 写临时文件 → 原子 rename → 0644 → Darwin 通知
// StoreFileURL: startAccessingSecurityScopedResource → copyItemAtURL 到收件箱 → 停 scope
//               → 无扩展名时按魔数嗅探并重命名 → 0644 → 通知
// ConsumeItem: 校验 token → removeItemAtPath → 通知
```

扩展名嗅探直接沿用旧 `FLEXingShareInboxSniffedExtension`（`git show a90fbcc^:Shared/FLEXingShareInbox.m`），逻辑已经过真机验证。

### B. `FLEXingImportCoordinator` URL 解析骨架

```objc
- (BOOL)handleFlexingURL:(NSURL *)url {
    if (![url.scheme.lowercaseString isEqualToString:@"flexing"]) return NO;
    if (![url.host.lowercaseString isEqualToString:@"import"]) return NO;

    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSMutableDictionary<NSString *, NSString *> *params = [NSMutableDictionary dictionary];
    for (NSURLQueryItem *item in components.queryItems ?: @[]) {
        if (item.name.length && item.value.length) params[item.name.lowercaseString] = item.value;
    }
    NSString *src = params[@"src"].lowercaseString ?: @"inbox";
    FLEXingTraceLaunch(@"manager.import.url",
                       [NSString stringWithFormat:@"src=%@ token=%@ hasPath=%@",
                        src, params[@"token"] ?: @"", params[@"path"] ? @"1" : @"0"]);

    if ([src isEqualToString:@"clipboard"]) {
        NSString *text = UIPasteboard.generalPasteboard.string;
        if (text.length == 0) { FLEXingShowNotice(@"剪贴板为空", @"先复制规则 JSON 或网络规则文本再试。"); return YES; }
        [self enqueueData:[text dataUsingEncoding:NSUTF8StringEncoding] suggestedName:@"剪贴板" source:@"url-clipboard"];
        return YES;
    }
    if ([src isEqualToString:@"path"]) {
        NSString *path = params[@"path"];
        if (!FLEXingImportPathAllowed(path)) {
            FLEXingTraceLaunch(@"manager.import.failed", @"reason=path-not-allowed");
            FLEXingShowNotice(@"路径不允许", @"只支持导入收件箱或 FLEXing 文档目录下的文件。");
            return YES;
        }
        [self enqueueFileURL:[NSURL fileURLWithPath:path] source:@"url-path"];
        return YES;
    }
    if ([src isEqualToString:@"inbox"]) {
        NSString *token = params[@"token"];
        if (token.length > 0) {
            [self enqueueToken:token];
        } else {
            NSDictionary *newest = FLEXingImportInboxPendingItems().lastObject;
            if (newest[@"token"]) [self enqueueToken:newest[@"token"]];
        }
        return YES;
    }
    // src=url 留到 P2 再做；未识别的 src 提示
    FLEXingShowNotice(@"不支持的导入来源", [NSString stringWithFormat:@"未知 src=%@", src]);
    return YES;
}
```

注意：`src=inbox` 的 `enqueueToken:` 不要再次 `StoreData`（文件已在收件箱），直接把 token 放进 `pendingTokens` 并 `drain`；`enqueueFileURL:` 用于收件箱之外的文件，复制后才生成新 token。

### C. 旧实现可复用清单

| 旧文件 / 函数（`a90fbcc^`） | 复用方式 |
| --- | --- |
| `Shared/FLEXingShareInbox.m` 的文件名清洗、扩展名嗅探、目录创建、权限设置、删除路径校验 | 搬进 `FLEXingImportInbox.m`，去掉「分享」文案与 `StoreText`（剪贴板走 `StoreData`） |
| `FLEXingManager/FLEXingAppDelegate.m` 旧 `deliverImportedFileURL:attempt:` 的重试思路 | **不搬**；由 `Coordinator` 的 `noteUIReady` + 队列取代 |
| `FLEXingManager/FLEXingDataViewController.m` 旧 `importExternalFileAtURL:` 的「Inbox 读完即删」「文件不存在静默返回」 | 合并进 `FLEXingImportCoordinator.enqueueFileURL:` / `scanFallbackInboxes` |
| `FLEXingManager/FLEXingPackViewController.m:870+` `presentImportPreviewForData:` | 直接复用 |
| `Shared/FLEXingShareCenter.m:56-76` `FLEXingShareResolveHost` | Presenter / Coordinator 取宿主直接复用 |
| `FLEXingManager/FLEXingRuleExporter.h:23-27` `FLEXingGunzipIfNeeded` | 直接复用（gzip 自动解压） |
| `FLEXingManager/FLEXingImportPreviewViewController.m:196-211` 合并去重逻辑 | 保持不动，仅加 `onFinish` |

### D. 验收标准（DoD）

- [ ] 冷启动 / 热启动 / 前台有弹窗三种状态，从「文件」App 选择 FLEXing 打开方法规则 JSON，都能第一屏出现导入预览，且只出现一次。
- [ ] 网络规则文本 / JSON、`.fxpack`、`.json.gz`、Flex3 plist 均进入各自正确流程。
- [ ] 预览取消 / 导入完成 / 确认框取消后，不重复弹；从来源重新打开可再次导入。
- [ ] `flexing://import?src=clipboard` 与 `src=inbox&token=` 可用；`src=path=` 越界路径被拒绝并写 trace。
- [ ] 「文件」App 的 On My iPhone → FLEXing 可见，`Import` 文件夹投放可自动导入。
- [ ] trace 完整覆盖 received / enqueued / duplicate / drain / presented / failed；诊断页可见。
- [ ] `tools/test_smartpacks.py` 全部通过（含新增断言），`FLEXingManagerLaunchTasksCompleted`、0.25s 首帧后任务、内置包自动对齐等既有行为未回归。
- [ ] roothide / rootless / rootful 各至少一台真机验证通过。

---

## 14. 参考

- 旧实现（已移除，可查 git 历史）：`git show a90fbcc^:FLEXingManager/FLEXingAppDelegate.m`、`git show a90fbcc^:Shared/FLEXingShareInbox.m`、`git show a90fbcc^:FLEXingShare/Makefile`
- 移除提交：`a90fbcc`（3.7.25，移除分享扩展与用管理端打开入口）
- 现有导入链路：`FLEXingManager/FLEXingDataViewController.m`、`FLEXingManager/FLEXingImportPreviewViewController.m`、`FLEXingManager/FLEXingPackViewController.m`
- 宿主解析与分享出口：`Shared/FLEXingShareCenter.{h,m}`
- 路径解析与 trace：`Shared/FLEXingConfig.{h,m}`
- 智能扩展包格式与导入说明：`Docs/SMART_PACKS.md`

---

## 15. 可靠性评审与修正（2026-12-26 复核）

### 15.1 直接回答：能不能实现预计效果

预期效果拆成三段看：

| 段落 | 初稿能否保证 | 说明 |
| --- | --- | --- |
| A. 从别的 App 用 FLEXing 打开，文件真的送达 | **不能保证** | 这一段由 iOS LaunchServices / 来源 App 决定，初稿没有前置验证就直接铺了整套队列；而这恰好是旧版「始终不能正常导入」最可能卡住的地方 |
| B. 自动判定是网络规则还是方法规则 | **基本能，但需补兜底** | 复用 `FLEXingClassifyImportedPayload` 按内容判定可行；但内容不可识别时初稿只弹「无法识别」，应给「按方法 / 按网络强制导入」的人工兜底 |
| C. 自动完成导入（无人工确认写入） | **初稿没做** | 初稿默认进预览页 / 确认框，只等于「打开即进入导入流程」，不等于「自动完成导入」；要自动写入必须补策略与安全约束 |

一句话：**初稿解决了旧版「进来之后 UI 不稳」的问题，但没有解决「文件到底进不进得来」，也没有把「自动完成导入」接通。按 §15 修正后再实施，才能达到预期效果。**

### 15.2 旧版失败的源码证据（为什么「又是收件箱又是智能导入 URL」都不成）

- `2.3.48 (fc3a439)` 的 `importExternalFileAtURL:` 直接调 `[self importJSONData:data ...]`，**根本没做方法规则 / 网络规则自动分类**；网络规则文件进这个入口只会报「解析失败」。
- `3.7.20 (2be5836)` 才加 `Documents/Inbox` 兜底扫描，注释写明「部分系统版本 / 从文件 App 共享面板进入时不会回调 openURL」——说明当时连**文件是否送达**都没稳定拿到。
- `3.7.20` 又加了「文件已不存在时静默返回」，说明 `openURL` 回调与 Inbox 扫描互相抢同一个文件、出现删除竞态。
- `3.7.22 (6e2e946)` 分享扩展因构建成 `MH_DYLIB` 根本起不来；同时为了区分「文件打开」和「分享收件箱自动导入」又加了 3 秒互斥。
- 唯一稳定工作的始终是手动「导入导出 → 从文件导入」。

所以过去的失败不是「想得太复杂」，而是**两个入口都没有先验证投递，导入链路本身也只支持方法规则**。初稿的架构对第 2 个问题有帮助，但第 1 个问题必须用探针先解决。

### 15.3 修正一：先做「投递探针」（P0-probe），再决定建不建收件箱

在写任何收件箱 / 协调器 / 展示器之前，先做一次纯诊断改动（半天内可完成）：

1. `Info.plist` 只加最小集：`CFBundleDocumentTypes`（可先只写 `public.json`、`public.plain-text`、`public.data`），并设 **`LSSupportsOpeningDocumentsInPlace = NO`**；先**不要**加 `UIFileSharingEnabled`、不要设 `YES`，避免多个变量互相干扰。
2. `FLEXingAppDelegate.m` 三处只写 trace，不碰 UI：
   - `didFinishLaunchingWithOptions:`：`FLEXingTraceLaunch(@"manager.probe.launch", [NSString stringWithFormat:@"url=%@ keys=%@", launchURL ?: @"(nil)", launchOptions.allKeys ?: @[]])`；
   - `application:openURL:options:`：`FLEXingTraceLaunch(@"manager.probe.openurl", [NSString stringWithFormat:@"url=%@ isFile=%@ inPlace=%@", url ?: @"(nil)", url.isFileURL ? @"YES" : @"NO", options[UIApplicationOpenURLOptionsOpenInPlaceKey] ?: @"-"])`，并返回 `YES`；
   - `applicationDidBecomeActive:`：列 `Documents/Inbox` 的文件名、大小、mtime，写 `manager.probe.inbox`。
3. `[FLEXingRuleStore prepareSharedRuleStorage]` 之后用 `FLEXingPathExistsAndIsDirectory` 确认 `<App 容器>/Documents/Inbox` 可写；必要时手动创建。
4. 装包后按 §12.2 刷新 LaunchServices（`uicache -p` + `killall lsd SpringBoard`），从**文件 App、微信、QQ / 另一个常用 App** 各测一次「用其他应用打开 → FLEXing」，分别覆盖冷启动（先上划杀掉）和热启动，然后看 trace：

| 探针结果 | 判定 | 下一步 |
| --- | --- | --- |
| `manager.probe.openurl` 或 `manager.probe.launch` 有 `isFile=YES`，或 `manager.probe.inbox` 出现文件 | **投递链路通** | 按 §15.4 起做自动导入闭环 |
| 三个来源都完全没有任何 `manager.probe.*`（trace 只有 `manager.launch`） | **系统根本没把文件交给 FLEXing**（LaunchServices 注册 / 来源 App 过滤 / 实体路径问题） | **不要再调收件箱和协调器**，直接转 §15.6 的 Files 文件夹 + 极简分享扩展 |
| 部分来源通、部分不通 | 来源 App 的 UTI / 分享面板差异 | 通的路径先上线，不通的来源走分享扩展兜底 |

这一步是整个方案「靠不靠谱」的分水岭：**没有探针结论之前，任何收件箱设计都不能承诺有效。**

### 15.4 修正二：`LSSupportsOpeningDocumentsInPlace` 的取舍（初稿配置自相矛盾）

初稿 §5.7 同时建议 `LSSupportsOpeningDocumentsInPlace = YES` 与「`Documents/Inbox` 兜底扫描」，这两个是冲突的：

| 设置 | 「用 FLEXing 打开」给什么 | Inbox 兜底扫描 | Files App 里能否看到 FLEXing 文件夹 |
| --- | --- | --- | --- |
| `NO`（推荐先这样） | 系统把文件**复制**进 `Documents/Inbox`，给普通 `file://` URL | **真兜底**：即便 `openURL` 没回调，扫描 Inbox 仍能拿到文件 | 不会显示（需配合下面另一入口） |
| `YES` | 给原文件的 **security-scoped in-place URL**，不复制进 Inbox | 对 in-place 打开**失效**（只有来源走「拷贝」时才有用） | 与 `UIFileSharingEnabled = YES` 一起时会显示「On My iPhone → FLEXing」 |

结论：**这是两条不同的入口，不该一次配置同时验证。**

- 第一优先（跑通「用 FLEXing 打开」）：`CFBundleDocumentTypes` + `LSSupportsOpeningDocumentsInPlace = NO`。读取最简单、兜底最可靠，也是 §15.3 探针的配置。
- 第二优先（独立的兜底入口）：`UIFileSharingEnabled = YES` + `LSSupportsOpeningDocumentsInPlace = YES`，让「文件」App 出现 FLEXing 文件夹，用户「存储到文件 → FLEXing」后打开 App 自动扫描 `Documents/Import`。这个入口**不依赖文档类型匹配**，但代价是 in-place URL 需要 `startAccessingSecurityScopedResource` 并立刻复制。
- 如果两步都做，Inbox 扫描与 in-place 复制两条代码路径都要保留并分别测，别假设「设了 YES 还有 Inbox 兜底」。

### 15.5 修正三：把「自动完成导入」真正接通（并控制风险）

初稿默认进预览页 / 确认框。要达成「自动判定后继续自动完成导入」，需要给外部打开单独一套策略（手动「从文件导入」仍走预览，保持不变）：

| 分类 | 自动导入行为 | 必须加的安全约束 |
| --- | --- | --- |
| 方法规则 | 自动合并进 `FLEXingRuleStore`，弹结果提示「方法规则新增 X 条 / 覆盖 Y 条」，不进预览页 | **新规则默认 `enabled = NO`**：`Patches/FLEXingRuleModel.m:645` 中 `fromDictionary:` 缺省 `enabled = YES`，无确认自动写入等于立刻在目标 App 启用新 Hook，风险太高；同目标覆盖仍保留本地 `enabled` / `pinned`。在设置里提供「外部打开直接导入 / 先预览确认」开关，默认「直接导入但新规则禁用」 |
| 网络规则 / 订阅 | 直接走 `mergeLocalRules:` / `mergeSubscriptions:`，弹结果提示（新增 / 合并 / 跳过） | 按去重键合并、保留本地启停（现有合并语义已具备）；新增订阅按 URL 去重 |
| 智能扩展包 | **仍然弹三选一确认**，不静默安装 | 扩展包涉及启用推理、落盘越狱规则与网络规则，语义远超「导入一份规则」 |
| 无法识别 | 弹「无法识别的文件」+ 两个按钮：「按方法规则尝试导入」「按网络规则尝试导入」 | 不要直接消费掉就结束，给人工兜底 |
| gzip / Flex3 plist / 文本规则 | 先按魔数解压、再按内容分类，走上面对应分支 | 32MB / 128MB 上限与损坏提示照旧 |

实现位置：在 `FLEXingImportPresenter` 增加一个 `autoCommit` 参数（外部 URL 打开传 `YES`，`flexing://import?auto=0` 或设置开关关闭时传 `NO`），把 `FLEXingImportPreviewViewController` 的合并逻辑（`:196-211`）与 `importNetworkText:` 的合并逻辑（`:432-443`）抽成无 UI 的 `commit` 方法供自动模式调用，结果提示统一用 `FLEXingShowNotice`。这样「预览」和「自动」共用同一份合并代码，不会出现两套写入口径。

**验收标准（最终）**：从微信 / 文件 App 打开 `FLEXingRules-*.json`（或网络规则文本）→ FLEXing 打开（冷/热各一次）→ 不需要点任何「导入」按钮 → 屏幕提示新增条数 → 到测试台/网络规则管理能看到对应规则（方法规则新条目默认关闭，需手动开启）。

### 15.6 修正四：如果探针证明系统不投递，改走这两条不依赖文档类型的路

1. **Files 文件夹投放**（`UIFileSharingEnabled = YES` + `LSSupportsOpeningDocumentsInPlace = YES` + `Documents/Import` 扫描）：用户「分享 → 存储到文件 → On My iPhone → FLEXing → Import」，再打开 FLEXing 自动导入。不需要 `CFBundleDocumentTypes` 匹配，可靠性最高，代价是 2–3 步操作。
2. **极简分享扩展**（不是旧版那套）：`FLEXingShare.appex` 只做「把附件复制进 `FLEXingImportInbox` + 打开 `flexing://import?token=...`」，不解析、不弹 UI、不做收件箱管理页；代码量比旧版 `FLEXingShareViewController.m`（363 行）小一个数量级，构建仍按 §5.9 的 `MH_EXECUTE` 要点。这样「分享 → FLEXing」在任意 App 都是一步，且不依赖 LaunchServices 文档类型。

`flexing://import?src=clipboard` 只能覆盖文本（JSON / 网络规则文本），不能直接传 `.fxpack` 二进制或 `.json.gz`，不要把它当作「从别的 App 打开任意文件」的主通道。

### 15.7 修正后的实施顺序（替换 §10 的 P0–P2 顺序）

| 阶段 | 内容 | 通过条件 |
| --- | --- | --- |
| **P0-probe** | §15.3 投递探针 + `CFBundleDocumentTypes` + `LSSupportsOpeningDocumentsInPlace = NO` | 真机 trace 明确显示文件送达（或明确显示没送达） |
| **P1-auto** | 分类器抽取 + 自动合并策略（§15.5）+ 模态展示 + 未识别兜底 | 从文件 App / 微信打开规则文件，冷/热启动均无人工点击完成导入并提示条数 |
| **P2-robust** | 若探针通过：`FLEXingImportInbox` + `Coordinator` + 队列/去重/UI ready + 手动预览模式开关 | 多路投递只导一次、有弹窗/冷启动不丢、取消不反复弹 |
| **P3-fallback** | 若探针不通过（或作为独立兜底）：Files 文件夹 + 极简分享扩展 | 系统不投递的来源也能一步/两步完成导入 |

**不要在 P0-probe 通过之前投入 P2-robust 的完整收件箱与协调器。** 旧版正是在「投递未验证」的前提下堆了收件箱、智能 URL、分享扩展三层，才始终不能正常工作。
