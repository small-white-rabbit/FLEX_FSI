# 玄屏NOAD 0.4.1 (RootHide) 逆向深挖笔记

> 样本：`玄屏NOAD_0.4.1_RootHide.deb`（`com.demo.adshield`，作者 mushini）
> 平台：iOS ≥ 14，`iphoneos-arm64e`（fat：arm64e + arm64，本次分析第 2 切片）
> 依赖：`mobilesubstrate`、`preferenceloader`、`roothide`、Cephei（`HBPreferences`）
> 分析方式：纯 Python 手写 Mach-O 解析（chained fixups / relative method list / `__objc_arrayobj` / CFString 解码）+ capstone 反汇编
> 工具与中间产物：`%TEMP%\xuanping\`（`macho.py`、`dump_objc.py`、`disasm.py`、`decode_table2.py`、`dis_tweak_all.txt`、`dis_agent_all.txt`）

---

## 1. 包内容

| 文件 | 大小 | 说明 |
|---|---|---|
| `Library/MobileSubstrate/DynamicLibraries/ADShieldTweak.dylib` | 274,768 B | 注入所有 App（Filter `X` = 除 SpringBoard 外全部）。全部拦截逻辑在此，182 个函数 |
| `Library/MobileSubstrate/DynamicLibraries/ADShieldAgent.dylib` | 168,720 B | 只注入 SpringBoard。仅做计数落盘，9 个函数，无 Hook |
| `ADShieldDomains.txt` | 210,717 行 | 域名黑名单（约 2 MB） |
| `ADShieldWhitelist.txt` | 1 行（空） | 白名单，机制存在但未启用 |
| `Library/PreferenceBundles/ADShieldPrefs.bundle/ADShieldPrefs` | — | 设置面板（8 个类，UIKit 纯代码布局） |
| `Library/Frameworks/Cephei.framework/Cephei` | — | 只用到 `HBPreferences` |

Tweak 与 Agent 共享同一份源码（两边都有完全相同的 `ADShieldTargetKey` / `ADShieldBundleIdentifierIsSystem` / `ADShieldCurrentDayString` 三个静态函数），区别只在入口。

---

## 2. 架构总览

```
             ┌──────────────────────── ADShieldTweak.dylib（每个 App 内）────────────────────────┐
 配置/统计 ←──│ ADShieldRuntime (单例)                                                          │
 HBPreferences│   Enabled / DomainBlacklist / DebugLogging / TodayBlocked / TotalBlocked / StatsDate │
 (com.demo.   │   enabled-<bundleID> 按 App 开关；跳过 com.apple.*                                 │
  adshield)   │   recordBlockedCount: 200ms 去抖 → Darwin 通知 "com.demo.adshield.blocked.<N>"   │
             └──────┬───────────────────────┬──────────────────────────┬─────────────────────────┘
                    │                       │                          │
        ┌───────────▼─────────┐  ┌──────────▼───────────┐  ┌───────────▼──────────────────┐
        │ 网络层（域名）        │  │ 系统层（DNS 兜底）    │  │ SDK 层（广告 SDK 方法级）      │
        │ 18 × NSURLSession    │  │ fishhook getaddrinfo │  │ 53 个类 / 68 条规格            │
        │ MSHookMessageEx      │  │ 自写 rebind_symbols   │  │ method_setImplementation       │
        │ → 返回 nil / 回调错误 │  │ → EAI_NONAME, *res=0 │  │ 10 个手写 trampoline + 规格表  │
        └───────────┬─────────┘  └──────────┬───────────┘  └───────────┬──────────────────┘
                    └──────────────┬────────┴──────────────────────────┘
                                   ▼
                     ADShieldDomainFilter (单例, NSRecursiveLock)
                       ├─ ADMappedDomainFile 黑名单（mmap + 行偏移索引 + 二分）
                       ├─ ADMappedDomainFile 白名单（优先放行）
                       └─ shouldBlockHost: 规范化 → 校验 → 后缀上溯匹配

             ┌──────────────────────── ADShieldAgent.dylib（SpringBoard 内）──────────────────────┐
             │ 预注册 64 个 Darwin 观察者 "com.demo.adshield.blocked.1" … ".64"                    │
             │ 回调解析后缀整数 → dispatch_async(main) → NSUserDefaults(suite:com.demo.adshield)   │
             │ 累加 TodayBlocked / TotalBlocked，跨日重置，post stats-did-change                   │
             └────────────────────────────────────────────────────────────────────────────────────┘

             ┌──────────────────────── ADShieldPrefs（设置 App 内）───────────────────────────────┐
             │ Root(开关/入口) · AppList(应用级开关, 搜索防抖) · HeaderView(状态卡/指标卡/脉冲动画)   │
             │ AnimatedNumberLabel(数字滚动) · Theme(霓虹暗色) · InstalledApps(LSApplicationWorkspace)│
             └────────────────────────────────────────────────────────────────────────────────────┘
```

---

## 3. 运行时与配置：ADShieldRuntime

`+sharedRuntime` 单例，ivar：`_preferences(HBPreferences)`、`_currentBundleIdentifier`、`_masterEnabled`、`_targetEnabled`、`_domainBlacklistEnabled`、`_debugLoggingEnabled`、`_started`、`_pendingBlockedNotifications`、`_notificationFlushScheduled`。

`-start`（0x41b4）流程：

1. `started` 守卫，置位。
2. `[[HBPreferences alloc] initWithIdentifier:@"com.demo.adshield"]`，`registerDefaults:` 一次性给出 6 个键的默认值（保证任何时刻读都有值，不会得到 nil/0 歧义）。
3. `registerPreferenceChangeBlock:`，block 里用 `objc_initWeak`/`objc_copyWeak` 捕获 weak self（避免 HBPreferences 持有 self 形成环）→ `refreshCachedPreferences`。
4. `refreshCachedPreferences`：读 `Enabled`、`DomainBlacklist`、`DebugLogging`，再按 `enabled-<bundleID>` 读当前 App 开关；`activeForCurrentApp = masterEnabled && targetEnabled && !com.apple.*`。
5. `CFNotificationCenterAddObserver` 挂 Darwin 通知：`com.demo.adshield.preferences-did-change`（以及 stats/config 两类）。
6. 打日志 `injected into %@; active=%@`。

### 计数合并（0x47a8 / 0x4908）

```
recordBlockedCount:(NSUInteger)n
  @synchronized(self):
      _pending += n
      if (!_notificationFlushScheduled) { _notificationFlushScheduled = YES; dispatch_after(0.2s, main, ^{
          @synchronized(self): count = _pending; _pending = 0; _notificationFlushScheduled = NO;
          if (count == 0) return;
          name = [NSString stringWithFormat:@"%@%lu", @"com.demo.adshield.blocked.", count];
          CFNotificationCenterPostNotification(darwinCenter, name, NULL, NULL, 3 /*deliverImmediately|postToAllSessions*/);
      }); }
```

要点：**把「计数」编码进 Darwin 通知名**，绕开 Darwin 通知不能带 userInfo 的限制；0.2 s 窗口合并，避免每个请求都跨进程唤醒 SpringBoard。

### 缺陷

- 发送端任意 `count`，接收端只预注册了 1…64 共 64 个名字。**单窗口内 >64 次拦截，该批计数直接丢失**（通知名无人监听）。正确做法：写共享 plist/文件原子累加 + 通知只做唤醒；或至少对 count 做 clamp/分段。
- 64 次 `CFNotificationCenterAddObserver` 注册同源通知，属于"能用但不优雅"的方案。

---

## 4. 域名过滤

### 4.1 ADMappedDomainFile（0x4d34 / 0x5130）

- `load`：`open` → `fstat` → `mmap(PROT_READ, MAP_PRIVATE)` → `madvise(MADV_WILLNEED)`；手写扫描器：按行切分，跳过空白、`\r`、空行与 `#` 注释行；为每行在 `calloc` 的 `{uint32 offset, uint32 len}` 数组里记一条。
- `containsDomain:length:`：标准二分（`memcmp` 比较前缀 + 长度处理），**全程零 `NSString` 分配**。
- 文件按字典序排序（发布时排序），运行时假设有序。

### 4.2 ADShieldDomainFilter

- `pathForCompanionFile:environment:`（0x53a0）：
  1. `getenv(env)` 有值 → 直接用（`ADSHIELD_DOMAIN_FILE` / `ADSHIELD_WHITELIST_FILE`，测试/调试开关）；
  2. 否则 `dladdr(自身函数地址)` 取 dylib 路径 → `stringByDeletingLastPathComponent` → 追加兄弟文件名；
  3. `isReadableFileAtPath:` 校验，通过才返回。
  这样 roothide / rootless / rootful 三种布局都不用硬编码 `.jbroot`。
- `ensureLoaded`：懒加载，`NSRecursiveLock`/`@synchronized` 双检；白名单与黑名单各自 mmap。
- `matchesDomainList:hostBytes:length:`：对 host 反复 `strchr('.')` 逐级去掉最左 label 做后缀匹配（`a.b.example.com` → `b.example.com` → `example.com` → `com`），命中即返回。所以一条 `example.com` 覆盖所有子域。
- `shouldBlockHost:`（0x57f0）顺序：
  1. `lowercaseString`；
  2. 长度 0 或 > 253 拒绝；
  3. trim 首尾空白；
  4. 折叠连续点、拒绝以点开头/结尾；
  5. `inet_pton(AF_INET/AF_INET6)` 能解析 → 是 IP 字面量，不按域名匹配（避免 `1.2.3.4` 被 `4` 之类规则误伤）；
  6. 字符集白名单：`[a-z0-9._-]`，其它字符拒绝；含 `:`（端口）拒绝；
  7. 白名单先查，命中放行；再查黑名单，命中拦截。
- `shouldBlockURL:`：取 `URL.host` 后走 `shouldBlockHost:`。

### 4.3 统一闸门（0x73b0 / 0x74a0）

```
static BOOL gate(id hostOrURL, NSString *label) {
    rt = [ADShieldRuntime sharedRuntime];
    if (!rt.activeForCurrentApp) return NO;
    if (!rt.domainBlacklistEnabled) return NO;
    if (!blocked(hostOrURL)) return NO;
    [rt recordBlockedCount:1];
    [rt log:@"domain block via %@: %@", label, hostOrURL];
    return YES;
}
```

### 4.4 评价

优点：零分配匹配、后缀上溯、IP 排除、字符集校验、白名单优先、环境变量注入——该有的都有。
不足：只做域名层；索引数组 8 B/行（21 万行 ≈ 1.7 MB）比原文还大，且启动即全量扫描建索引；`containsDomain` 假定文件已排序（发布流程保证，但运行时无校验）。

---

## 5. 网络层 Hook（NSURLSession）

`ADShieldInstallNetworkHooks`（0x5bd4，`dispatch_once`）→ 0x5de0：对 `objc_getClass("NSURLSession")` 依次 `MSHookMessageEx` **18 个**方法，每个方法一个独立 replacement（0x6134 … 0x6f74），`&original` 存在 `__DATA` 的 18 个槽位（0x19188 起每 8 字节一个）：

| # | 方法 | 无 completionHandler | 有 completionHandler |
|---|---|---|---|
| 1-4 | `dataTaskWithURL:` / `:completionHandler:` / `dataTaskWithRequest:` / `:completionHandler:` | 拦截返回 `nil` | 拦截 `dispatch_async(main)` 调 `handler(nil, error)`，返回 `nil` |
| 5-8 | `downloadTaskWithURL:` ×2、`downloadTaskWithRequest:` ×2 | 同上 | 同上 |
| 9-14 | `uploadTaskWithRequest:fromData:` ×2、`fromFile:` ×2、`uploadTaskWithStreamedRequest:` | 同上 | — |
| 15-16 | `streamTaskWithHostName:port:`、`streamTaskWithNetService:` | 同上 | — |
| 17-18 | `webSocketTaskWithURL:` ×2、`webSocketTaskWithRequest:` | 同上 | — |

（表中"×2"为带/不带 completionHandler 两个变体，合计 18。）

错误对象（0x768c）：`NSError` domain `NSURLErrorDomain`，code `-999`，userInfo：
- `NSLocalizedDescriptionKey` = `"Blocked by 玄屏NOAD"`
- `NSURLErrorFailingURLStringErrorKey` = `"Blocked by 玄屏NOAD: <host>"`（**这里填的不是真实 URL，是个小瑕疵**）

### 5.1 fishhook getaddrinfo（0x5c00 / 0x5cdc / 0xc5cc）

- 自写 `rebind_symbols`（不是直接引 fishhook 库）：解析主程序 Mach-O 收集 `__la_symbol_ptr`/`__nl_symbol_ptr`，遍历 `_dyld_image_count` / `_dyld_get_image_header` / `_dyld_get_image_vmaddr_slide` 逐个镜像改写指针，并 `_dyld_register_func_for_add_image` 处理后续加载镜像。
- 重绑定结构体：`{ "getaddrinfo", replacement=0x5cdc, replaced=&0x19180 }`。
- replacement：
  - `node == NULL || node[0] == 0` → 直接 tail-call 原函数（不影响空 host/localhost 场景）；
  - 否则 `@autoreleasepool { NSString stringWithUTF8String:node → gate(node, @"getaddrinfo") }`；
  - 命中：`*res = NULL`（若 `res != NULL`），返回 `EAI_NONAME`(8)；
  - 未命中：`braaz` tail-call 原函数，保留其返回值。
- 细节值得学：失败前把 `*res` 清零，避免调用方拿到未初始化指针；tail-call 保留原返回；`@autoreleasepool` 防止在非 ObjC 线程泄漏。
- 可改进：在 resolver 路径上构造 `NSString` 仍有分配与 ObjC 锁开销，纯 C 实现更稳（尤其 `getaddrinfo` 可能被递归调用）。

---

## 6. SDK 层 Hook 框架（核心）

### 6.1 数据结构（ObjC 类）

```
ADShieldHookSpec
  className / selectorName / classMethod(BOOL) / signature(Q)
  delegateGetterName(NSString, 默认 @"delegate")
  failureCallbacks(NSArray<ADShieldFailureCallback*>)
  completionArgumentIndex(NSInteger, 0 表示无 completionHandler)
  + specWithClass:classMethod:selector:signature:delegateGetter:failureCallbacks:
  + completionSpecWithClass:selector:signature:completionArgumentIndex:

ADShieldFailureCallback
  selectorName / kind(Q 0..9)
  + callbackWithSelector:kind:

ADShieldMethodRecord
  originalImplementation(IMP) / signature(Q)
```

全局状态（`__DATA` 0x19228/0x19230/0x19238）：
- `recordsByMethod`：`NSValue valueWithPointer:Method` → `ADShieldMethodRecord`
- `specsByKey`：`"C:Class:sel"` / `"I:Class:sel"` → `ADShieldHookSpec`（`sub_81f8` 生成 key，C=类方法，I=实例方法）
- `NSRecursiveLock`

### 6.2 规格表（`ADShieldInstallHookSpecs`，0x7d2c）

对每条 spec：
1. `objc_getClass(className)`；找不到跳过（类不存在即该 SDK 未集成）。
2. `NSSelectorFromString(selectorName)` → `class_getClassMethod` / `class_getInstanceMethod`；找不到跳过。
3. 加锁，`specsByKey[key] = spec`。
4. 查 `recordsByMethod[NSValue(Method)]`，已 Hook 过则跳过（幂等，重扫安全）。
5. 选 trampoline：`signature <= 4` 时，类方法用 `__const@14440`，实例方法用 `__const@14468`（各 5 个函数指针）；否则不 Hook。
6. `method_setImplementation(m, trampoline)` → 保存 `ADShieldMethodRecord(original, signature)` 到 `recordsByMethod`。

### 6.3 签名分类与 10 个手写 trampoline

| signature | 方法类型 | 参数包装 | 函数地址（类方法 / 实例方法） |
|---|---|---|---|
| 0 | `v@:` | `@[]` | 0x82b4 / 0x8a3c |
| 1 | `v@:@` | `@[arg ?: NSNull.null]` | 0x8380 / 0x8b08 |
| 2 | `v@:q` | `@[@(arg)]` | 0x84f8 / 0x8c80 |
| 3 | `v@:@@` | `@[a ?: NSNull, b ?: NSNull]` | 0x8648 / 0x8dd0 |
| 4 | `v@:@@@` | 3 个对象参数 | 0x881c / 0x8fa4 |

每个 trampoline 的逻辑完全一致：

```
id trampoline(id self, SEL _cmd, ...args) {
    record = lookupRecord(self, isClassMethod, _cmd);   // sub_91c4
    spec   = lookupSpec(self, isClassMethod, _cmd);     // sub_92ac
    if (!record || !spec) return original(self, _cmd, ...args);   // blraaz
    if (!runtime.activeForCurrentApp) return original(...);
    block(self, _cmd, spec, @[wrapped args]);           // sub_9404
    return nil;                                          // v@: 系列返回 void，无影响
}
```

关键设计点：
- **签名离散化**：广告 SDK 的加载方法 99% 落在 5 种签名里，手写 10 个 trampoline 比运行时生成（libffi / 动态 trampoline）简单、可审计、无 JIT 问题。
- **`object_getClass(self)` 取方法**（0x920c）：实例调用时用 `class_getInstanceMethod(object_getClass(self), sel)`，兼容 KVO/isa-swizzle 的子类实例；记录以 `Method` 指针为键，子类继承来的方法也能命中同一条记录。
- **规格查找沿 `class_getSuperclass` 上溯**（0x9344）：如果 SDK 子类覆写了方法但没单独登记，仍能找到父类登记的 spec，只是回调按父类语义执行。
- **幂等**：重扫时 `recordsByMethod` 已存在则跳过，不会二次替换。
- **失败降级**：record/spec 缺失、App 未启用 → 原样调用原实现。

### 6.4 阻断处理（`sub_9404`，0x9404）

```
block(self, _cmd, spec, args):
    [runtime recordBlockedCount:1];
    [runtime log:@"blocked %@ -%@", NSStringFromClass(object_getClass(self)), NSStringFromSelector(_cmd)];
    error = ADShieldAdBlockedError();   // domain "com.demo.adshield.sdk", code 1001
                                        // { NSLocalizedDescriptionKey: "Ad request blocked by 玄屏NOAD",
                                        //   NSLocalizedFailureReasonErrorKey: "The current app is protected by 玄屏NOAD." }
    dispatch_async(main, ^{ invokeBlock(self, _cmd, spec, args, error); });   // block invoke = sub_95d8
```

**为什么必须 `dispatch_async(main)`**：这些加载方法的调用方通常期待回调是异步的（甚至期待在 main 上）；在 trampoline 里同步回调会破坏调用方的状态机（例如还在设置 `self.delegate` 或持有锁）。这是拦截 SDK 时最容易踩的坑，作者处理正确。

### 6.5 失败回调分发（`sub_95d8`）

```
if (spec.completionArgumentIndex >= 1 && idx <= args.count) {
    arg = args[idx - 1];
    if (arg != NSNull) { call block(arg, NO, error); return; }   // 原生 completionHandler(NO, error)
}
delegate = nil;
if (spec.delegateGetterName.length > 0 && [self respondsToSelector:sel(delegateGetterName)])
    @try { delegate = [self performSelector:sel(delegateGetterName)]; }
    @catch (e) { log(@"delegate getter threw %@", e.reason); }
for (cb in spec.failureCallbacks) {
    target = delegate ?: self;
    if (![target respondsToSelector:sel(cb.selectorName)]) continue;
    sig = [target methodSignatureForSelector:sel];
    inv = [NSInvocation invocationWithMethodSignature:sig];
    inv.target = target; inv.selector = sel;
    @try { fillArguments(inv, sig, cb.kind, self, error); [inv invoke]; }
    @catch (e) { log(@"delegate callback %@ threw %@", cb.selectorName, e.reason); }
    return;   // 命中第一个可响应的回调就结束
}
log(@"no failure callback for %@ -%@; request remains blocked", ...);   // 仍返回 nil，不放行
```

`fillArguments` 对每个参数槽调用 `sub_a144`（0xa144）：`getArgumentTypeAtIndex:` 首字符是 `@` 或 `^` 才 `setArgument:`，**非对象类型参数一律不碰**，避免用对象指针覆盖整数/结构体槽导致崩溃。

#### 失败回调 kind 表（0..9）

| kind | 参数模板（index 2,3,4,5） | 典型 selector |
|---|---|---|
| 0 | `(self, error)` | `nativeAd:didFailWithError:`、`interstitialAd:didFailWithError:`、`rewardedVideoAd:didFailWithError:`、`fullscreenVideoAd:didFailWithError:`、`bannerAdView:didLoadFailWithError:`、`splashAd:didFailWithError:`、`splashAdLoadFail:error:`、`splashAdFailToPresent:withError:`、`unifiedInterstitialFailToLoadAd:error:`、`gdt_rewardVideoAd:didFailWithError:`、`unifiedBannerViewFailedToLoad:error:`、`nativeExpressAdFailToLoad:error:`、`drawAdsManager:didFailWithError:`、`feedAdsManager:didFailWithError:`、`ksad_splashAd:didFailWithError:`、`ksad_interstitialAdRenderFail:error:`、`bannerView:didFailToReceiveAdWithError:`、`adLoader:didFailToReceiveAdWithError:`、`interstitial:didFailToReceiveAdWithError:`、`nativeExpressAdView:didFailToReceiveAdWithError:`、`rewardBasedVideoAd:didFailToLoadWithError:`、`adView:didFailWithError:`、`nativeAdsManager:didFailWithError:`、`nativeExpressFullscreenVideoAd:didFailWithError:`、`nativeExpressRewardedVideoAd:didFailWithError:`、`nativeExpressBannerAdView:didLoadFailWithError:`、`nativeExpressInterstitialAd:didFailWithError:`、`fullscreenVideoAdLoadFailed:withError:` 等 |
| 1 | `(error)` | — |
| 2 | `(self)` | `interstitialFailToLoadAd:`、`rewardedAdLoadFail:`、`splashAdLoadFail:`、`fullScreenVideoAdLoadFail:` |
| 3 | `(self, nil)` | `didAdFailed:withError:`、`rewardedVideoAdLoadFailed:withError:`、`fullScreenVideoAdLoadFailed:withError:` |
| 4 | `(nil, self)` | `nativeAdsFailLoad:nativeAd:` |
| 5 | `(nil)` | `nativeAdsFailLoad:`、`failedDisplayAd:` |
| 6 | `("AD_SHIELD", error)` | `didFailToLoadAdForAdUnitIdentifier:withError:`、`didFailToLoadNativeAdForAdUnitIdentifier:withError:` |
| 7 | `(nil, error)` | `gdt_unifiedNativeAdLoaded:error:` |
| 8 | `("AD_SHIELD_BLOCKED", message, self)` | `interstitialAdLoadFailCode:message:interstitialAd:`、`rewardedAdLoadFailCode:message:rewardedAd:`、`fullScreenVideoAdLoadFailCode:message:fullScreenAd:`、`splashAdLoadFailCode:message:splashAd:` |
| 9 | `("AD_SHIELD_BLOCKED", message, self, nil)` | `nativeAdsFailLoadCode:message:nativeAd:adObject:` |

`message = error.localizedDescription ?: @"Ad blocked"`。

> 观察：kind 2/3/4/5 把 `self` 或 `nil` 填进了 SDK 语义上期待 `NSError*` 的槽位（因为全是 `id` 类型不会崩），但部分 SDK 内部会对 error 做 nil 检查或 `domain/code` 读取，属于**潜在的兼容性风险点**，不如统一传真实 error。

### 6.6 完整规格表（53 个类 / 68 条）

格式：`类名 | selector | signature | 失败回调[kind]`

**穿山甲 BU（13 类 / 14 条）**

| 类 | selector | sig | 失败回调 |
|---|---|---|---|
| BUNativeAd | loadAdData | 0 | nativeAd:didFailWithError:[0] |
| BUNativeAdsManager | loadAdDataWithCount: | 2 | nativeAdsManager:didFailWithError:[0] |
| BUNativeExpressAdManager | loadAd: | 2 | nativeExpressAdFailToLoad:error:[0] |
| BUNativeExpressAdManager | loadAdDataWithCount: | 2 | nativeExpressAdFailToLoad:error:[0] |
| BUFullscreenVideoAd | loadAdData | 0 | fullscreenVideoAd:didFailWithError:[0] |
| BUInterstitialAd | loadAdData | 0 | interstitialAd:didFailWithError:[0] |
| BURewardedVideoAd | loadAdData | 0 | rewardedVideoAd:didFailWithError:[0] |
| BUBannerAdView | loadAdData | 0 | bannerAdView:didLoadFailWithError:[0] |
| BUSplashAdView | loadAdData | 0 | splashAd:didFailWithError:[0] |
| BUNativeExpressFullscreenVideoAd | loadAdData | 0 | nativeExpressFullscreenVideoAd:didFailWithError:[0] |
| BUNativeExpressRewardedVideoAd | loadAdData | 0 | nativeExpressRewardedVideoAd:didFailWithError:[0] |
| BUNativeExpressBannerView | loadAdData | 0 | nativeExpressBannerAdView:didLoadFailWithError:[0] |
| BUNativeExpressInterstitialAd | loadAdData | 0 | nativeExpressInterstitialAd:didFailWithError:[0] |
| BUSplashAd | loadAdData | 0 | splashAdLoadFail:error:[0] |

**广点通 GDT（6 类 / 9 条）**

| 类 | selector | sig | 失败回调 |
|---|---|---|---|
| GDTUnifiedNativeAd | loadAd | 0 | gdt_unifiedNativeAdLoaded:error:[7] |
| GDTUnifiedNativeAd | loadAdWithAdCount: | 2 | gdt_unifiedNativeAdLoaded:error:[7] |
| GDTUnifiedInterstitialAd | loadAd、loadFullScreenAd | 0 | unifiedInterstitialFailToLoadAd:error:[0] |
| GDTRewardVideoAd | loadAd | 0 | gdt_rewardVideoAd:didFailWithError:[0] |
| GDTUnifiedBannerView | loadAdAndShow | 0 | unifiedBannerViewFailedToLoad:error:[0] |
| GDTNativeExpressAd | loadAd: | 2 | nativeExpressAdFailToLoad:error:[0] |
| GDTSplashAd | loadAd、loadFullScreenAd | 0 | splashAdFailToPresent:withError:[0] |

**快手 KS（8 类 / 9 条）**

| 类 | selector | sig | 失败回调 |
|---|---|---|---|
| KSNativeAd | loadAdData | 0 | nativeAd:didFailWithError:[0] |
| KSNativeAd | loadAdDataWithDictionary: | 1 | nativeAd:didFailWithError:[0] |
| KSNativeAdsManager | loadAdDataWithCount: | 2 | nativeAdsManager:didFailWithError:[0] |
| KSDrawAdsManager | loadAdDataWithCount: | 2 | drawAdsManager:didFailWithError:[0] |
| KSFeedAdsManager | loadAdDataWithCount: | 2 | feedAdsManager:didFailWithError:[0] |
| KSRewardedVideoAd | loadAdData | 0 | rewardedVideoAd:didFailWithError:[0] |
| KSFullscreenVideoAd | loadAdData | 0 | fullscreenVideoAd:didFailWithError:[0] |
| KSInterstitialAd | loadAdData | 0 | ksad_interstitialAdRenderFail:error:[0] |
| KSSplashAdView | loadAdData | 0 | ksad_splashAd:didFailWithError:[0] |

**百度 BaiduMob（8 类 / 18 条）**

| 类 | selector | sig | 失败回调 |
|---|---|---|---|
| BaiduMobAdView | start | 0 | failedDisplayAd:[5] |
| BaiduMobAdInterstitial | load | 0 | interstitialFailToLoadAd:[2] |
| BaiduMobAdInterstitial | loadAndDisplayUsingKeyWindow: | 1 | interstitialFailToLoadAd:[2] |
| BaiduMobAdExpressInterstitial | load | 0 | interstitialAdLoadFailCode:message:interstitialAd:[8] |
| BaiduMobAdExpressInterstitial | loadBiddingAd: | 1 | interstitialAdLoadFailCode:message:interstitialAd:[8] |
| BaiduMobAdNative | requestNativeAds | 0 | nativeAdsFailLoadCode:message:nativeAd:adObject:[9]、nativeAdsFailLoad:nativeAd:[4]、nativeAdsFailLoad:[5] |
| BaiduMobAdNative | load | 0 | 同上 |
| BaiduMobAdNative | requestNativeAdsWithParameters: | 1 | 同上 |
| BaiduMobAdNative | loadBiddingAd: | 1 | 同上 |
| BaiduMobAdRewardVideo | load | 0 | rewardedAdLoadFailCode:message:rewardedAd:[8]、rewardedAdLoadFail:[2]、rewardedVideoAdLoadFailed:withError:[3] |
| BaiduMobAdRewardVideo | loadBiddingAd: | 1 | 同上 |
| BaiduMobAdExpressFullScreenVideo | load | 0 | fullScreenVideoAdLoadFailCode:message:fullScreenAd:[8]、fullScreenVideoAdLoadFail:[2]、fullScreenVideoAdLoadFailed:withError:[3] |
| BaiduMobAdExpressFullScreenVideo | loadBiddingAd: | 1 | 同上 |
| BaiduMobAdPreroll | request | 0 | didAdFailed:withError:[3] |
| BaiduMobAdSplash | load | 0 | splashAdLoadFailCode:message:splashAd:[8]、splashAdLoadFail:[2] |
| BaiduMobAdSplash | loadBiddingAd: | 1 | 同上 |
| BaiduMobAdSplash | loadAndDisplayUsingKeyWindow: | 1 | 同上 |
| BaiduMobAdSplash | loadAndDisplayUsingContainerView: | 1 | 同上 |

**Google GAD（9 类 / 9 条）**

| 类 | selector | sig | 失败回调 |
|---|---|---|---|
| GADBannerView | loadRequest: | 1 | bannerView:didFailToReceiveAdWithError:[0] |
| GADAdLoader | loadRequest: | 1 | adLoader:didFailToReceiveAdWithError:[0] |
| GADInterstitial | loadRequest: | 1 | interstitial:didFailToReceiveAdWithError:[0] |
| GADRewardBasedVideoAd | loadRequest:withAdUnitID: | 3 | rewardBasedVideoAd:didFailToLoadWithError:[0] |
| GADNativeExpressAdView | loadRequest: | 1 | nativeExpressAdView:didFailToReceiveAdWithError:[0] |
| GADInterstitialAd | loadWithAdUnitID:request:completionHandler: | 4 | （completionArgumentIndex=3，无 delegate 回调） |
| GADRewardedAd | 同上 | 4 | 同上 |
| GADRewardedInterstitialAd | 同上 | 4 | 同上 |
| GADAppOpenAd | 同上 | 4 | 同上 |

**AppLovin MAX（5 类 / 5 条）**

| 类 | selector | sig | 失败回调 |
|---|---|---|---|
| MAInterstitialAd | loadAd | 0 | didFailToLoadAdForAdUnitIdentifier:withError:[6] |
| MARewardedAd | loadAd | 0 | 同上 |
| MAAdView | loadAd | 0 | 同上 |
| MAAppOpenAd | loadAd | 0 | 同上 |
| MANativeAdLoader | loadAdWithPlacementIdentifier:adFormat: | 3 | didFailToLoadNativeAdForAdUnitIdentifier:withError:[6] |

**Meta Audience Network（4 类 / 4 条）**

| 类 | selector | sig | 失败回调（按类名前缀选择） |
|---|---|---|---|
| FBAdView | loadAd | 0 | adView:didFailWithError:[0] |
| FBInterstitialAd | loadAd | 0 | interstitialAd:didFailWithError:[0] |
| FBRewardedVideoAd | loadAd | 0 | rewardedVideoAd:didFailWithError:[0] |
| FBNativeAd | loadAd | 0 | nativeAd:didFailWithError:[0] |

FB 这组是循环 `__objc_arrayobj@16438` 并对类名做 `isEqualToString:@"FBAdView"` / `hasPrefix:@"FBInterstitial"` / `hasPrefix:@"FBRewarded"` 决定回调，属于省代码的写法。

### 6.7 延迟重扫（`ADShieldScheduleSDKHooks` 0xb9b4 / 0xb9e0）

```
_dyld_register_func_for_add_image(addImageCallback);   // 0xbab8
for (ms in [0, 300, 1000, 3000, 8000])                 // 表 @0xe5f0/@0xe600 + 0x1f40
    dispatch_after(dispatch_time(0, ms * 1000000), main, ^{ rescan(); });
```

- `addImageCallback`：任何新镜像加载 → `@synchronized` 检查 `rescanScheduled` 标志（0x19260），未置位则置位并 `dispatch_after(250 ms, main, ^{ rescan(); })` —— 去抖，防止一次 `dlopen` 多个镜像触发多次全表扫描。
- `rescan` → `ADShieldInstallSDKHooks` → `ADShieldInstallHookSpecs`（幂等，已 Hook 的跳过）。
- 配置变化（`preferences-did-change`）时清标志重新扫描（`sub_bf0c`），因为用户可能刚开启总开关。

这正是"宿主 App 在启动后才 `dlopen` 广告 SDK"场景的标准解法：**dyld 回调负责及时性，定时表负责兜底，去抖负责成本**。

---

## 7. Agent（SpringBoard 侧）

- 入口 0x4000：循环 `w23 = 1…64`，`[NSString stringWithFormat:@"%@%lu", @"com.demo.adshield.blocked.", w23]`，`CFNotificationCenterAddObserver(darwin, NULL, handler, name, NULL, 4)` 注册 64 个观察者。
- handler 0x40d8：`hasPrefix:@"com.demo.adshield.blocked."` → `substringFromIndex:` → `integerValue` → `>= 1` 时 `dispatch_async(main, ^{ updateStats(count); })`。
- `updateStats`（0x4254）：
  - `NSUserDefaults initWithSuiteName:@"com.demo.adshield"`；
  - `StatsDate` ≠ 今天（`ADShieldCurrentDayString`，`en_US_POSIX` + `yyyy-MM-dd` + 本地时区）→ `TodayBlocked = 0`、写回 `StatsDate`；
  - `TotalBlocked += count`、`TodayBlocked += count`、`synchronize`；
  - post `com.demo.adshield.stats-did-change`（Prefs 头部据此刷新）。
- 无 Hook、无网络、无 UI。职责单一，进程隔离（Tweak 不直接写 plist，避免多进程并发写 plist 的竞争）。

---

## 8. 设置面板（ADShieldPrefs）

| 类 | 职责 |
|---|---|
| `ADShieldRootListController` | PSListController；`switchSpecifierWithName:subtitle:iconName:key:get:set:` 工厂方法生成开关行；`sizeTableHeader` / `refreshHeaderAnimated:` 控制头部高度与刷新 |
| `ADShieldHeaderView` | 程序化布局的"状态卡"：hero 区（图标+状态点+标题+状态文案+副标题+页脚）、指标卡（今日/累计两个 `ADShieldAnimatedNumberLabel`）、分隔线；`updatePulseAnimation` 状态点脉冲；`reduceMotionStatusDidChange:` 尊重减弱动态效果；`traitCollectionDidChange:` + `updateColors` 适配深浅色；`intrinsicContentSize` 自撑高度 |
| `ADShieldAnimatedNumberLabel` | 数字滚动动画（`CADisplayLink`/`NSTimer` + `animationStart/Target/BeganAt` 插值） |
| `ADShieldAppListController` | 应用级开关列表；`LSApplicationWorkspace` 枚举（`ADShieldInstalledApps +userApplications` / `+iconForBundleIdentifier:`）；`searchBar:textDidChange:` + `searchDebounceTimer` 防抖；`enableAllTargets` / `disableAllTargets` 批量开关；`updateSummary` 更新头部摘要 |
| `ADShieldTargetHeaderView` | 列表页头部：搜索框 + 全开/全关按钮 + 摘要标签 |
| `ADShieldInstalledApp(s)` | 轻量模型（bundleID/name）+ 图标获取 |
| `ADShieldTheme` | 暗色霓虹色板（background/surface/surfaceRaised/neonCyan/violet/neonGreen/mutedText） |

面板与 Tweak 通过同一 `HBPreferences` 域通信，无需额外 IPC。

---

## 9. 值得学习的工程手法（通用）

1. **资源路径自发现**：`getenv` → `dladdr` 自身路径 → 同级目录 → 可读性校验。多包装形态（roothide/rootless/rootful）下零硬编码，同时白送"换文件即换规则"的调试入口。
2. **mmap 只读 + 行偏移索引 + 二分**：大名单类数据全程零 `NSString`，查询路径无堆分配。
3. **host 规范化 + 字符集/IP/端口校验 + 后缀上溯**：域名匹配的正确姿势。
4. **规格表驱动 Hook**：`className/selector/signature/callback` 全部数据化，加一家 SDK 只是加若干行；`method_setImplementation` + 记录原实现 + 幂等重扫。
5. **签名离散化 + 固定 trampoline**：5 种签名 × 2（实例/类）= 10 个手写函数覆盖全部目标方法，避免运行时生成 trampoline。
6. **`NSInvocation` 按 kind 填参 + 对象类型检查 + `@try/@catch`**：模拟 SDK 失败回调的通用手法；非对象参数槽绝不写入。
7. **阻断结果异步派发到主队列**：不破坏调用方状态机；找不到失败回调也保持阻断（fail-closed）。
8. **dyld add_image + 去抖 + 定时表**：动态加载框架 Hook 的完整套路。
9. **计数编码进 Darwin 通知名 + 200ms 合并**：无 userInfo 通道下的轻量跨进程计数。
10. **弱引用捕获**：`registerPreferenceChangeBlock:` 用 weak self；`CFNotificationCenter` 用 `NULL` observer。
11. **错误对象语义完整**：`NSURLErrorDomain/-999/NSLocalizedDescriptionKey/NSURLErrorFailingURLStringErrorKey`，让上层业务代码无感。
12. **fail-closed 日志**：`no failure callback for %@ -%@; request remains blocked`——可观测、可定位。

## 10. 缺陷 / 可改进

| # | 问题 | 影响 | 建议 |
|---|---|---|---|
| 1 | Agent 只注册 1…64 共 64 个通知名，单窗口计数 >64 直接丢 | 统计偏低 | 共享文件原子累加 + 通知仅唤醒；或 count clamp 到 64 并循环发送 |
| 2 | 失败回调 kind 2/3/4/5 把 `self`/`nil` 填入 error 语义槽 | 个别 SDK 可能读 `error.domain` 崩或误判 | 统一传真实 `NSError` |
| 3 | `NSURLErrorFailingURLStringErrorKey` 填的是 `"Blocked by 玄屏NOAD: host"` 而非真实 URL | 依赖该键做重试/埋点的业务拿到脏数据 | 填 `url.absoluteString` |
| 4 | `getaddrinfo` 拦截在 resolver 路径构造 `NSString` | 高频/递归场景性能与重入风险 | 纯 C 版 host 校验 |
| 5 | 索引数组 8 B/行 > 原文（21 万行 ≈ 1.7 MB），启动全量扫描 | 内存与冷启动开销 | 只存行首偏移（长度由下一行推导）或惰性索引 |
| 6 | 每次 Hook 命中都要加 `NSRecursiveLock` 查两张表 | 高频加载调用有锁开销 | 首次命中后把 spec/record 缓存到 trampoline 的 thread-local 或方法关联对象 |
| 7 | 规格表只做精确类名匹配，无前缀/版本容错 | SDK 改名即失效 | 类名支持前缀匹配 + 多版本表 |
| 8 | 仅域名层拦截，DoH/IP 直连/自定义 socket 可绕过 | 防护不完整 | 已是设计边界，需认知清楚 |
| 9 | 白名单文件为空，机制未启用 | — | 预留能力 |
| 10 | `containsDomain` 假设文件已排序但运行时无校验 | 未排序文件会静默漏判 | 加载时抽样校验或提供 `--check` 工具 |

---

## 11. 对 FLEX_FSI 的可落地借鉴（按优先级）

### P0：直接能用上的模式

1. **统一资源定位器（`FLEXingResourceLocator`）**
   `getenv` → `dladdr` 自身路径 → 同级目录 → `isReadableFileAtPath:`。用于：smart pack 外部规则文件、`launchtrace.log` 路径、诊断页导出目录、图标缓存目录。目前这些位置散落在多处、且有三包（rootless/roothide/rootful）路径差异；收敛成一个函数，并保留环境变量覆盖，测试与 CI 都能直接注入。

2. **`_dyld_register_func_for_add_image` + 去抖 + 延迟表做重扫**
   FLEX 的类列表/智能识别/图标预热目前依赖"打开页面时扫一次"，对启动后 `dlopen` 的插件类/框架会漏。可直接照搬：dyld 回调 250 ms 去抖 + `[0, 300, 1000, 3000, 8000] ms` 定时兜底，重扫必须幂等（已有 `revision`/缓存可复用）。

3. **大文件只读映射 + 行索引 + 二分**
   内置包/规则/黑名单类文本（ADS 跳过名单、网络规则、方法签名库）以及 `launchtrace.log` 的解析（诊断页现在很可能整文件读入）。按行偏移索引 + 二分查找，查询路径零 `NSString`，避免主线程大对象分配。

### P1：可复用的实现手法

4. **规格表驱动的"命中即动作"**
   smart pack 规则已数据化，但"命中后做什么"（隐藏、标记、统计、替换返回值）仍散在代码里。抽成 `FLEXingRuleAction`（kind + 参数）由统一 dispatcher 执行，与 ADShield 的 `ADShieldHookSpec/ADShieldFailureCallback` 同构，新增能力只加数据。

5. **`NSInvocation` 填参的防御式写法**
   FLEX 的"调用任意方法"可借鉴 `getArgumentTypeAtIndex:` 首字符 `@`/`^` 判断 + 非对象参数不写对象指针，以及对回调 block 的 `NSNull` 占位还原（`@[arg ?: NSNull]` → 取回时判 `NSNull`）。

6. **模拟失败/注入结果时异步回调主队列**
   任何"拦截并伪造结果"的功能（若后续给 FLEXing 加"断网/模拟失败"调试开关），回调必须 `dispatch_async(main)`，否则破坏宿主状态机；找不到回调时 fail-closed 并打日志。

7. **fishhook 细节**
   若 FLEXing 需要 hook C 函数（如 `getaddrinfo`、`open` 做路径重定向）：失败前把出参置零、空输入直接 tail-call 原函数、用 `braaz` 保留返回、外层 `@autoreleasepool`。

8. **跨进程小数据传递**
   Tweak ↔ 宿主/诊断页/SpringBoard 若需传计数或标志：用共享文件/`NSUserDefaults(suite:)` + Darwin 通知唤醒（**不要**照搬"通知名编码数据 + 固定 64 槽"的写法，其计数上限是硬伤）。

### P2：UI 与细节

9. **列表页体验**：防抖搜索（`NSTimer` 150–250 ms）、全开/全关批量开关、`updateSummary` 头部摘要、`intrinsicContentSize` 自撑头部高度——可直接用于"智能识别中心/网络规则"列表。
10. **头部状态卡**：脉冲状态点、数字滚动动画、`reduceMotionStatusDidChange:` 适配减弱动态效果、`traitCollectionDidChange:` 适配深浅色——测试台首页可用。
11. **日志格式**：`[FLEXing][bundle] msg` + 统一开关 + 环形缓冲；与现有 `launchtrace.log` 的 `时间 | pid | bundle | proc | event | detail` 格式并存时注意不要破坏解析器过滤规则。
12. **配置默认值**：若 FLEX 设置项走 plist/HBPreferences，`registerDefaults:` 一次性给全默认值，避免 nil/0 歧义；回调 block 用 weak self。

### 额外：把这次逆向的流水线变成常备工具

`macho.py`（chained fixups / 相对方法列表 / `__objc_arrayobj` / CFString 解码）+ `dump_objc.py` + `disasm.py`（`LC_FUNCTION_STARTS` 枚举 + stub 符号/selector 还原）是纯 Python、无第三方依赖的。两个直接用途：

- **CI 静态审计**：`tools/test_smartpacks.py` 已有静态断言，可再加"二进制产物审计"（依赖白名单、无硬编码临时路径、无意外 `free` 运行时字符串——现有 `assert_no_free_of_runtime_owned_strings` 的同类检查可扩展到二进制符号）。
- **规则自动生成**：对第三方广告 SDK 的 dylib 跑一遍即可得到「类名 + 加载方法 + 失败回调 selector」的规格表，直接产出 ADS/智能识别规则，替代人工整理。

---

## 12. 已落地到 FLEX_FSI 的实现（2026-12-27）

### 12.1 规格表数据化（P0 / 第 6.6 节完整表）

| 文件 | 作用 |
|---|---|
| `Packs/ad_load_specs.json` | 规范数据源：`FLEXing.AdLoadSpecs/v1`，7 个 SDK 分组 / 68 条 / 53 个类，每条含 `signature(0..4)`、`classMethod`、`delegateGetter`、`completionArgumentIndex`、`failureCallbacks[{selector, kind}]` |
| `tools/gen_ad_load_specs.py` | 生成器 + 校验器：`python tools/gen_ad_load_specs.py` 重新生成 `.inc`，`--check` 校验一致性（格式、sdkKey、重复 `(class, selector)`、signature/kind/completion 越界、签名与参数个数匹配） |
| `Patches/FLEXingAdLoadSpecsData.inc` | 生成物（勿手改）：84 项回调表 + 7 项 SDK 分组 + 68 项规格表 + `kFLEXingAdLoadSpecCount=68` / `kFLEXingAdLoadSdkCount=7` |
| `Patches/FLEXingAdLoadSpecs.{h,m}` | 只读模型 `FLEXingAdLoadSpec` / `FLEXingAdLoadFailureCallback` + 查询接口（`allSpecs` / `specsForSDKKey:` / `presentSpecsForSDKKey:` / `isKnownLoadSelector:`） |

**安全边界（代码与断言双重保证）**：不安装 Hook、不 swizzle、不替换 IMP、不向宿主类发消息、不触发 `+initialize`；
存在性核验只用 `objc_getClass` + `class_getClassMethod` / `class_getInstanceMethod`，且每次现查不缓存，能感知启动后才 `dlopen` 的 SDK。
`tools/test_smartpacks.py` 断言 `.m` 中不得出现 `method_setImplementation` / `class_replaceMethod` / `method_exchangeImplementations` / `MSHookMessageEx` / `class_addMethod` / `objc_msgSend`。

### 12.2 接入点

1. **`Patches/FLEXingAdSDKPresets.m`**
   - 新增内置分组 `facebook`（Meta Audience Network，仅 `FBAdView` / `FBInterstitialAd` / `FBNativeAd` / `FBRewardedVideoAd` 精确前缀 + `FBAudienceNetwork` 镜像），补齐规格表里原本无处落位的 4 条。
   - `detectPresencesForBundle:` 为每个内置分组填充 `loadSpecCount` / `presentLoadSpecCount` / `presentLoadSpecLines`（最多 12 行），**不改变**原有 confidence 判定。
2. **`Patches/FLEXingSmartReport.h/.m`**
   - `FLEXingSDKPresence` 新增上述 3 个只读字段与 `-loadSpecSummaryText`（`加载入口 3/8 在场` / `无加载指纹数据`）。
3. **`Patches/FLEXingSmartCenterController.m`**
   - SDK 行副标题：`运行时命中 N 个类 · 加载入口 X/Y 在场 · 不内置第三方 selector 规则`。
   - 点击 SDK 行的 action sheet：message 追加加载入口摘要，并新增「查看加载方法指纹…」→ 只读弹窗逐条列出 `[命中/类不在场/方法不在场] 类名 - selector (签名) → 失败回调(kind 模板)`（最多 24 行）。
4. **`Patches/FLEXingGlobalAdScoutController.m`**
   - 扫描初始化时把 `[FLEXingAdLoadSpecs presentSpecs]` 的类名并入 `sdkIntegratedClasses`（补足类名前缀漏配，如 `MAAppOpenAd` / `MANativeAdLoader`），继续只做评分旁证，不单独触发 Hook。
   - 页头/报告汇总新增一行：`广告 SDK 加载入口指纹命中 X/68（只读核验，不 Hook）`（命中为 0 时不显示）。
5. **`Patches/FLEXingAdIntelligenceEngine.m`**
   - `inferGlobalControlPointsForBundle:limit:` 预选阶段把规格表 53 个类直接纳入种子类，避免 `GDTUnifiedBannerView` / `MAAppOpenAd` 这类不含通用广告词的类名被预筛漏掉。
6. **`Makefile`**：`Patches/FLEXingAdLoadSpecs.m` 编进 Tweak 编译集（管理 App 不依赖运行时类表）。
7. **`tools/test_smartpacks.py`**：新增断言——JSON 规模（68 条 / 53 类 / 7 SDK / 84 回调）、`.inc` 与 JSON 逐行一致且回调偏移连续、只读边界、Makefile 归属、各接入点存在性。

### 12.3 第 11 节其余建议的现状

- **P0-1 资源定位**：`Shared/FLEXingConfig.h` 已有 `FLEXingResolveRootPath` / `FLEXingBundleJBRootPath` / `FLEXingPreferencesPath` / `FLEXingLaunchTracePath`，三包路径已收敛；`getenv` 覆盖与 `dladdr` 兜底尚未加入，后续可在这组函数内部补，不建议另起一套定位器。
- **P0-2 dyld 重扫**：`Patches/FLEXingRuleInstaller.m` 与 `Patches/FLEXingMotionAdShield.m` 已使用 `_dyld_register_func_for_add_image`；`FLEXingAdSDKPresets` 的运行时快照已按 `_dyld_image_count()` 变化 + 30s 超时自动刷新（拉模式），暂不需要再加推模式去抖回调。
- **P0-3 mmap + 行索引 + 二分**：未做，候选对象是 `launchtrace.log` 解析与外部情报大文件。
- **P1-4 规格表驱动动作**：未做，现有规则引擎已数据化，但动作仍按 `FLEXingRuleAction` 枚举分发。
