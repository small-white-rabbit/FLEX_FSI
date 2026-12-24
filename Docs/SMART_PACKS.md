# FLEXing 智能扩展包（`.fxpack`）：识别与推理情报包

> 版本：扩展包格式 `FLEXing.Pack/v1` ｜ 内置整合包 `2.1.0` ｜ 推理引擎 v2.1 ｜ 更新：2026-12-25

智能扩展包（Smart Pack）的核心定位是：**让 ADS 更快、更准地找到全局广告的关键元素与关键方法控制点，让智能识别中心在选中任意元素后更快找到控制它显示的关键方法**。

它**不是**一个往设备里塞几千条写死 Hook 规则的“预置规则分发包”。参考资料（Flex3 补丁、逆向画像、实测导出规则）只在构建期离线提炼三类情报：

1. **识别推理情报（`intelligence`）**（核心）：selector 先验、方法模式与策略、按 App 归类的方法线索与类广告类型图，驱动运行时推理引擎 `FLEXingAdIntelligenceEngine` 做多证据交叉验证，输出带置信度与依据的建议；
2. **识别画像（`knowledge`）**：App 专属广告类、开屏专用类、广告 SDK 精确类与前缀指纹——供元素先验、ADS 静态候选、开屏识别与 SDK 集成识别使用；
3. **可选的预置规则与越狱原语（`methodRules` / `networkRules` / `jailbreak`）**：内置整合包里只放**作用域严格受限的越狱兼容规则与模板**（农行 ABC 专项规则只写 `com.bankabc.iphonerelease`，通用越狱模板必须手动绑定 App 才实例化），**不放任何广告拦截规则、不放网络规则**。凡最终落盘的规则都是标准 `FLEXingRule`（仅 L1/L2，`schemaVersion = 1`），仍由项目现有 **L1/L2 引擎**执行。

> **明确边界**：扩展包**不内嵌第三方 dylib**、**不执行任意 JS**、**不生成或分发会员 / VIP / 付费权益 / 内购解锁 / 授权日期破解规则**。推理引擎硬排除 `vip / premium / pay / purchase / iap / paid / paywall / mute` 等 selector 与关闭广告按钮（`close/dismiss`）语义，避免误伤付费权益或把“关闭广告”当成“屏蔽广告”。`schemaVersion` 恒为 `1`。

---

## 0. 术语与口径约定

| 术语 | 含义 |
| --- | --- |
| **ADS** | 全局广告探索（`FLEXingGlobalAdScoutController`），扫描当前 App 内可能的广告关键元素（类）与关键方法控制点 |
| **智能识别中心** | 选中任意视图元素后推荐“控制它显示/隐藏的关键方法”的报告界面（`FLEXingSmartReport` / `FLEXingSmartCenterController` / `FLEXingRuleBridge`） |
| **线索（hint）** | `bundleHints.<bundle>.m` 中一条 `[类, selector, 是否类方法, 动作, 值类型, 值, 权重, 来源]` 记录，表示“本 App 中这个方法被实战/资料证实可用于控制广告” |
| **线索权重（weight）** | 30~100 的整数，决定分支 A 的置信度基线（默认 85，实测规则 95） |
| **模式（pattern）** | `methodPatterns` 中一条不依赖具体 App 的 selector/参数/返回值特征规则，用于泛化推理“没见过的方法” |
| **类上下文等级（ctxLevel）** | 0 普通业务类；1 类名或结构带广告语义；2 命中精确画像 / 提示类类型 / SDK / 父类继承强画像 / 结构引用已知广告类 |
| **置信度（`inferenceConfidence`）** | 0~99 的**启发式排序分**，用于列表排序与默认勾选门槛，**不是经过校准的概率**（见 §4.10） |
| **用途桶（bucket）** | data / time / load / show / config / end / other；同一类内每个用途桶只保留置信度最高的一条建议，防止候选爆炸 |
| **生效包** | 包总开关为开（或该 App 的 `bundleOverrides[bundleID]` 为 YES）且该包对该 App 有内容 |

---

## 1. 端到端数据流

```
【构建期 · 离线，Python 标准库】
  逆向画像(_reverse/*) ─┐
  Flex3 补丁(patches) ──┼─► tools/build_smartpacks.py
  实测导出规则(measured)┘        │  归一化、硬黑名单清洗、大小写规范化、ABI/签名可落成校验
                                 ▼
                  Packs/flexing-smart-pack-cn.fxpack（gzip JSON，唯一产物）
                  FLEXingManager/Resources/SmartPacks/flexing-smart-pack-cn.fxpack（字节一致，打包进 App）
                                 │
【设备运行期 · 注入进程 / 管理 App】│
  FLEXingPackManager 解析归一化 ──► 包索引（开关/覆盖/账本/绑定）+ 归一化负载
        │  只读缓存（包变更通知即失效）
        ├─► 画像接口：adClasses / launchClasses / adSDKs / jailbreak profiles
        └─► intelligence 模型：priorBySelector / patterns / hintMethodsByClass / hintClassTypes
                                 │
                                 ▼
                  FLEXingAdIntelligenceEngine（注入进程，按 bundle 懒加载 + 锁保护）
                    ├─ ADS 全局探索 ──► 关键方法控制点 / 关键元素候选
                    └─ 智能识别中心 ──► 选中元素的关联方法候选 + 元素地图标注
                                 │  用户确认采纳（绝不自动安装广告规则）
                                 ▼
                       标准 FLEXingRule → RuleStore → L1/L2 引擎
```

---

## 2. 两个识别入口如何被增强

### 2.1 ADS 全局广告探索（`FLEXingGlobalAdScoutController`）

- **关键方法控制点**：扫描阶段调用 `[FLEXingAdIntelligenceEngine inferGlobalControlPointsForBundle:limit:]`，把多证据推理出的高确定性方法建议（每个候选带 `inferenceConfidence` 与 `inferenceReasons`）合入方法点候选；与已有候选同 key 时替换并升级置信度，理由中显示 `🧠 推理最高 xx%`，方法 cell 显示 `〔xx%〕`。
- **全局候选发现**：枚举 `_dyld_image_count()` 镜像时**跳过系统库镜像**（路径以 `/usr/lib/`、`/System/Library/`、`/Developer/` 开头，或包含 `/System/Library/` 的镜像），只从其余镜像（主二进制、App 自带框架、注入/第三方的镜像）取类名（`objc_copyClassNamesForImage`）；随后对类名做候选预筛（精确 hint 类、类类型图、精确画像类、类名含广告语义子串），再 `NSClassFromString` 校验是否已加载，并跳过系统类。如果一个类名都没取到，回退 `objc_copyClassList()` 全量枚举，保证不因环境差异漏扫。
- **关键元素（类）**：合并生效包的 `adClasses` / `launchClasses` 与 `bundleHints.c` 类类型图，**只保留当前进程 `NSClassFromString` 已加载的类**；画像/类型图命中类进入 `Suspect`（潜在）档供人工确认，并由 `assessKeyElementForClassName:bundleID:` 补充推理依据（含父类继承画像与类结构引用证据）。
- **默认勾选门槛**：默认不盲勾。只有当某组内任一建议 `inferenceConfidence >= 90.0`（高置信且非启动链误伤档）时才默认勾选；其余一律由用户在 ADS 界面确认后生成规则。ADS 结果**绝不自动安装**。

### 2.2 智能识别中心（`FLEXingSmartReport` / `FLEXingSmartCenterController` / `FLEXingRuleBridge`）

选中任意一个视图元素后，`enhanceMethodCandidates:forView:bundleID:` 从它的关联对象图出发推理关键方法：

- 沿响应链与父链向上找宿主 ViewController；
- 向上找宿主 Cell / 容器视图；
- 向下遍历有限深度子视图、相邻视图与 dataSource / delegate 线索；
- 关联对象（model / dataModel / adModel 等 ivar 与属性，KVC 全程 `@try/@catch`）与视图树类集合。

其它行为：

- **不受“类名必须含英文 Ad”的门禁限制**：宿主类名是混淆名、拼音或业务名（如 `HomeListCell`、`BDASplashView`）时，只要参数类型出现广告模型类（如 `@"BDAAdModel"`）、selector 命中先验/模式，或父类/结构引用命中画像，同样会被推理出来。
- **元素地图标注**：父链/子树地图节点调用 `assessKeyElementForClassName:`，被识别为关键元素时标记 `isKeyPoint = YES` 并写入 `🧠 扩展包关键元素识别` 理由。
- **一键采纳**：`FLEXingRuleBridge` 进入批量选择时自动预选 `inferenceConfidence >= 88.0 && !hasRule` 的前 6 条候选（最多 6 条，用户可增删），动作文案区分 `置nil`（Object/Null）、`置空集`（JSON）与 `置0`。点击添加后才走 `draftRuleFromSuggestion` / L1 安装落盘。

---

## 3. 运行时推理引擎（`Patches/FLEXingAdIntelligenceEngine.m`，v2.1）

### 3.1 模型加载与隔离

- 按 `bundleID` 从 `FLEXingPackIntelligenceForBundle(bundleID)` 取合并后的 intelligence 字典；包变更通知（`com.github.devnoname120.flexing.packschanged`）触发模型整体失效，重建时重新读取。
- 模型内预编译：`priorBySelector`（安全过滤后的先验，惰性建 `safePriorBySelector`）、按 `score` 降序的 `patterns`、`hintMethodsByClass`（类 → 线索数组）、`hintClassTypes`（类名 → 广告类型 1..6）、`summaryDict`。
- 类上方法枚举**只用 `class_copyMethodList`**，**绝不调用** `class_getInstanceMethod` / `class_getClassMethod` / `isSubclassOfClass:`（避免触发宿主 `+initialize` / `resolveInstanceMethod:`）；继承判断只用纯 C 的 `class_getSuperclass` 指针循环，且父类链最多追溯有限层（实例方法枚举最多到第 3 层非系统父类）。
- 自身类与系统类一律跳过：类名以 `FLEX` / `FHS` / `FlexPatch` 开头（`FLEXingInferClassNameLooksFLEX`）；系统类由镜像路径（`/System/Library/`、`/usr/lib/`、`/Developer/Library/` 或 FLEX 自身镜像）或类名前缀（`UI` / `_UI` / `NS` / `WK` / `CA` / `_CA`）判定（`FLEXingInferIsSystemClass`），避免自伤或把系统组件当广告。

### 3.2 分支 A：本 App 精确线索（`bundleHints`）

1. 当前类（含父类继承来的实例方法）确实存在该 selector，且 `isClassMethod` 一致才采纳；
2. 线索的 `action / valueType / value` 经 `FLEXingInferAdaptHintPlan` 按**运行时真实 typeEncoding** 重新适配；
3. 若适配后的动作无法通过 `FLEXingInferValidatePlan`（签名/ABI 校验），先降级一次 `safeByReturn`，再不行则放弃该条；
4. 置信度：`confidence = MIN(99, weight + (ctxLevel == 2 ? 3 : 0))`；
5. 依据文本：`<source> · 已核验当前类存在该 selector`。

### 3.3 分支 B：泛化多证据推理（未见过的 App / 类也生效）

未命中精确线索时进入：

1. **模式匹配**（`FLEXingInferMatchPattern`）：selector 用小写 + 手写 camelCase/数字/非 ASCII 边界切分为 token（`BDASplashAd` → `bda,splash,ad`），与 `methodPatterns` 逐条匹配：
   - 字段间 **AND**：`tokensAny`（任一命中）、`tokensAll`（全部命中）、`tokensNot`（**任一命中即整条模式拒绝**）、`substringsAny`（小写子串任一命中）、`paramTypeTokens`（参数类型编码/参数类名含任一子串）、`returnChars`（返回类型字符集合）、`maxParams`、`paramIndex`；
   - `needAdContext` / `excludeUIView` 可要求类上下文等级 ≥ 1 或排除 `UIView` 子类；
   - `ad` / `ads` 单复数互通（仅用于正向匹配，`tokensNot` 做精确 token 排除以保持与镜像一致）。
2. **参数广告信号**：对参数类型编码解析出对象类名；若参数类本身是已知广告类（`hintClassTypes` / 画像 `adClasses` / SDK 类）= 信号 2；类名或编码含 `admodel/adinfo/addata/aditem/adentity/adconfig/splashad/nativead/adrequest/advert/adparam` 等数据特征 = 信号 1。
3. **全参数扫描（v2.1）**：当模式未带出参数信号且参数数量为 1~2 个时，遍历**全部参数**取最强信号（广告模型常作为第二个参数传入，如 `updateWithContext:payload:`）；仅对 `set/update/bind/render/config/fill/load/apply/show` 前缀或单参数方法、返回 `v/B/c` 的方法生效，并按信号强弱给出 92（已知广告类）或 80（数据特征）的模式分，策略为 `skipVoid`（void）或 `returnBoolNo`。
4. **selector 先验修正**：查 `safePriorBySelector[selector]`，若先验 `support >= 2` 且动作方向不冲突（同动作，或泛化策略是 `safeByReturn` / 先验跳过与返回对象方向一致），先验动作可覆盖泛化动作；修正项 `(priorScore - 50) * 0.16`（约 -6.4 ~ +8）。
5. **防倒计时冻结守卫**（只作用于分支 B）：selector 含 `countdown/remain/lefttime/skiptime/tick/timerfire` 且返回 void 时，除非含 `skip/end/finish/complete/stop/timeup` 结束语义，否则直接丢弃——防止把广告倒计时冻住。分支 A 的已验证线索（如 `setCountDown:`）不受此守卫误杀。
6. 置信度：`round(bestPatScore * 0.78 + ctxBonus(14 / 8) + paramSignal(10 / 4) + (priorScore - 50) * 0.16)`，夹到 `[0, 97]`；低于 **62** 丢弃（反馈下调后同样先丢弃）。

### 3.4 类上下文等级与结构证据（v2.1 强化）

`FLEXingInferClassAdContextLevel` 按以下优先级判定（返回等级 + 可读理由）：

| 优先级 | 证据 | 等级 | 理由文本 |
| --- | --- | --- | --- |
| 1 | `hintClassTypes[cls]` 有类类型图条目 | 2 | 扩展包标记该类为广告类 |
| 2 | `adClasses` 精确画像 | 2 | 命中扩展包广告类精确画像 |
| 3 | `launchClasses` 开屏画像 | 2 | 命中扩展包开屏广告类画像 |
| 4 | `adSDKs` 类/前缀指纹 | 2 | 命中扩展包广告 SDK 指纹 |
| 5 | **父类链强画像**（≤6 层，扫描所有祖先、非系统类） | 2 | 继承自广告画像类 `<super>` |
| 6 | **结构强引用**：自身/父类（≤3 层）的 ivar 类型编码或方法签名参数中出现已知广告类 / 画像类 / SDK 类 | 2 | 类结构引用已知广告类 `<ref>` |
| 7 | 类名 token 含广告核心词（`ad/ads/splash/.../guanggao/kaiping`）或含 `splash/launchad/startad/openad/bannerview/adloader/admanager` | 1 | （类名语义） |
| 8 | **结构弱引用**：ivar/签名引用 `admodel/adinfo/addata/aditem/splashad/nativead/adloader/admanager/adrequest/adview` 语义类 | 1 | 类结构引用广告模型类 `<ref>` |
| 9 | **父类链弱名**：祖先类名含广告核心 token | 1 | 继承自广告语义父类 `<super>` |
| 10 | 其它 | 0 | — |

- 结构扫描只读 ObjC 运行时元数据（`class_copyIvarList` / `class_copyMethodList` + `ivar_getTypeEncoding` / `method_getTypeEncoding`），不触发宿主初始化；结果按类名缓存在 `model.structuralCache`（随模型失效）。
- 关键代码片段在 `FLEXingInferStructuralContext`，与 `tools/inference_mirror.py` 的 `cls_meta={"superClasses": [...], "referencedClasses": [...]}` 对齐。

### 3.5 运行期规则检查反馈闭环（v2.1）

- 数据来源：`FLEXingRuleAudit` 的 `+snapshotForBundle:`（本进程只读快照），按 `className|selector` 聚合动作效果判定：`FLEXingMethodEffectVerdictEffective` / `ProbableEffective` / `SuspectIneffective`。
- 聚合优先级与增量（与 `tools/inference_mirror.py feedback_from_verdicts` 一致）：
  - 直接有效 `effective > 0` → **+4**，理由“规则检查：有效”；
  - 疑似无效 `suspect > 0` → **-18**，理由“规则检查：疑似无效”；
  - 仅旁证 `probable > 0` → **+2**，理由“规则检查：有效旁证”。
- 置信度夹到 `[1, 99]`，并把标签追加到证据文本；**泛化分支（无精确线索）下调后 `< 62` 直接丢弃**，避免已被实测证伪的猜测继续占推荐位。
- 反馈表缓存 TTL **30 秒**（`model.auditFeedback` / `auditFeedbackAt`），随模型失效清空；异常全部 `@try/@catch` 吞掉，不因审计数据异常影响主流程。

### 3.6 签名门禁与硬黑名单

**签名门禁（两分支共用）**：

- 自研 `FLEXingInferParseEncoding` 完整解析返回类型与各参数编码，拒绝 struct / union / bitfield / 变参等不安全签名；
- `FLEXingInferPassesSignatureGate` + `FLEXingUnitEngine unsupportedReasonForTypeEncoding:` 预检；非法 plan 先降级 `safeByReturn`，仍不通过则放弃；
- 底层口径注意：`FLEXingTypeEncoding.m` 的 `FLEXingAIReturnTypeLength` 对非结构体返回会返回 `strlen(enc)`，因此 `unsupportedReasonForTypeEncoding:` 后续参数检查循环实际不执行、只检查 `enc[0]` 返回类型。引擎与 Python 镜像都忠实遵循这一现状，**额外**由引擎自己的编码解析与门禁兜底参数安全；不要为“修测试”去改公共 `FLEXingTypeEncoding` 行为（会影响旧调用方）。

**硬黑名单 `FLEXingInferHardBlocked`（v2.1：前缀 + 子串 + token 三重，与镜像 `hard_blocked` 逐条对齐）**：

| 类别 | 拦截方式 | 代表项 |
| --- | --- | --- |
| 生命周期 / 布局 / 框架基础 | 前缀 | `init/dealloc/setframe/setbounds/setcenter/sethidden/setalpha/settransform/addsubview/layout/drawrect/awake/encode/viewdid/viewwill/willmoveto/didmoveto/setdelegate/setdatasource/...` |
| 约束 / KVO / 转发 / 通知中心 | 前缀 | `constraintsvisualformat/addconstraint/removeconstraint/observevalue/willchangevalue/didchangevalue/methodsignature/forwardinvocation/resolveinstance/setvalueforkey/addobserver/removeobserver/notificationcenter/defaultcenter/postnotification` |
| 生命周期 / 通知 / 旋转 / 状态栏 / WebView / 前后台（v2.1 新增前缀） | 前缀 | `application/addnotification/removenotification/shouldautorotate/supportedinterface/sendwin/sendloss/enterbackground/enterforeground/becomeactive/resignactive/webview/setwebview/statusbar/memorywarning/prefersstatusbar/viewwilltransition/viewwilllayout/viewdidlayout` |
| 噪声语义兜底（v2.1） | 子串 | `webview/notification/autorotate/interfaceorientation/statusbar/memorywarning/terminate/enterbackground/enterforeground/becomeactive/resignactive/keyboard` |
| 噪声 token（v2.1） | 分词后精确 token | `notification(s)/observer(s)/terminate/background/foreground/becomeactive/resignactive/autorotate/orientation(s)/statusbar/memorywarning/webview/keyboard/application` |
| 精确方法名 | 全名精确 | `hash/self/class/superclass/description/debugdescription/iskindofclass/.../respondstoselector/lock/unlock/retaincount/...` |
| VIP / 付费 / 内购 / 订单（红线） | token | `vip/svip/premium/member/membership/subscribe/subscription/purchase/iap/pay/payment/receipt/trial/order/recharge/billing/storekit/productid/sku/paid/paywall`，以及子串 `vip/subscription/inapppurchase/paywall` |
| 账号 / 风控 / 静音 | token | `password/passwd/credential/captcha/login/logout/signin/token/auth/account/risk/securitycheck/mute/muted` |
| 埋点 / 统计 | token | `track/tracking/log/logger/report/analytics/metric(s)/telemetry/monitor/monitoring/impression/exposure` |

> 行为约定：硬黑名单同时作用于显式线索与泛化推理；即使资料里出现这些 selector 也不会被推荐。新增噪声前缀/子串/token 时**必须同步** `tools/inference_mirror.py` 的 `BAD_PREFIXES_V21` / `BAD_CONTAINS_V21` / `BAD_TOKENS_V21`（测试会做源码对齐断言）。

### 3.7 策略、动作白名单与用途桶

- **11 种内部策略**（`methodPatterns[].strategy` 白名单，PackManager 校验）：`filterAdItems`、`skipAdInsertion`、`emptyArrayOrFilter`、`returnBoolNo`、`returnZero`、`returnNilObject`、`setBoolArgSafe`、`setNumericArgSafe`、`skipVoid`、`skipOrBoolNo`、`safeByReturn`。
- 最终映射到 L1 动作白名单 `{0 ReturnValue, 1 Skip, 2 SetArgument, 13 FilterAdItems, 17 SkipAdInsertion}`；任何来源（先验/线索）的动作不在白名单内直接丢弃。
- **适配与校验**：`setBoolArgSafe` / `setNumericArgSafe` 只对对应标量参数生效，`filterAdItems` / `skipAdInsertion` 需通过准入预计算（`filterEligible` / `insertionEligible`，排除 `UI/NS/WK` 前缀类），不满足时降级为 `safeByReturn` 或放弃。
- **用途桶去重**：`usageBucket` 按 selector 语义与动作分到 `data / time / load / show / config / end / other`；每类每个桶只留置信度最高的一条（同分按 `effectRankForSelector:action:` 偏好阻止创建/数据层动作，再按 selector 字典序稳定排序）。
- **每类输出上限**：ADS 侧每类最多输出 4 条（有精确线索）或 2 条（纯泛化），由 `FLEXingInferSuggestForClass` 的 `maxPerClass` 控制，防止候选爆炸。

### 3.8 置信度公式与口径（务必如实理解）

| 分支 | 公式 | 上限 | 门槛/用途 |
| --- | --- | --- | --- |
| A 精确线索 | `min(99, weight + (ctxLevel == 2 ? 3 : 0))` | 99 | 线索权重 30~100（默认 85、实测 95） |
| B 泛化推理 | `round(score*0.78 + ctxBonus(14/8) + paramSignal(10/4) + (prior-50)*0.16)` | 97 | `< 62` 丢弃；先验仅当 `support >= 2` 且方向一致才可能覆盖动作 |
| 反馈叠加 | `clamp(confidence + delta, 1, 99)` | 99 | 有效 +4 / 旁证 +2 / 疑似无效 -18；分支 B 低于 62 丢弃 |
| 入口自动勾选 | ADS 组内最高 `>= 90.0` 才默认勾选；智能识别中心预选 `>= 88.0 && !hasRule` 前 6 条 | — | 均为“人工确认前的预选辅助”，不是自动安装 |

> `inferenceConfidence` / `authority` 是**排序分**：由启发式线性组合得出，未做概率校准（例如不能说“90% 准确”）。它只用于候选排序、阈值门控与界面展示，最终是否落规则始终由用户确认。

### 3.9 全局扫描的镜像过滤（v2.1 性能改动）

`inferGlobalControlPointsForBundle:limit:`（默认 `limit = 150`，ADS 侧调用传 180）的候选类收集：

1. 通过 `_dyld_image_count` / `_dyld_get_image_name` 遍历已加载镜像，**跳过系统库镜像**（路径以 `/usr/lib/`、`/System/Library/`、`/Developer/` 开头，或包含 `/System/Library/`），只对其余镜像（主二进制、App 自带框架、注入/第三方镜像）调用 `objc_copyClassNamesForImage()` 收集原始类名；
2. 若这一步一个类名都没取到（极端环境或镜像 API 失败），回退 `objc_copyClassList()` 全量枚举，保证功能不回退；
3. 对原始类名做候选预筛：精确 hint 类（`hintMethodsByClass`）、类类型图（`hintClassTypes`）、精确画像类（`adClasses`）、或类名小写含 `splash/launchad/startad/openad/admanager/adloader/adview/admodel/adcontroller/adconfig/bannerad/interstitial/nativead/adhelper/adcore/adservice/adengine/rewardvideo/guanggao` 之一；
4. 预筛命中后 `NSClassFromString` 确认已加载且非系统类，加入种子类；排序时**有精确 hint 的类排在前面**，其余按类名稳定排序；
5. 每类推理输出上限：有精确 hint 的类最多 4 条，其余泛化类最多 2 条；全部候选按置信度降序、`authority` 降序、类名、selector 稳定排序后截断到 `limit`。

收益：不再对数万个系统类逐个 `NSClassFromString`，在大型 App 上显著缩短 ADS 首轮扫描时间；同时因过滤了系统镜像，候选集合更聚焦。

---

## 4. 包格式 `FLEXing.Pack/v1` 字段手册

单个 JSON 文档，标准 gzip 压缩后扩展名 `.fxpack`（魔数 `1f 8b`）；导入端兼容明文 `.json` 与 `.json.gz`，**解压后上限 64MB**。格式标识接受 `format`（或旧字段 `schema`）等于 `FLEXing.Pack/v1`。

### 4.1 顶层字段

| 字段 | 类型 | 必填 | 取值 / 校验 / 归一化 |
| --- | --- | --- | --- |
| `format` | string | 是 | 必须为 `FLEXing.Pack/v1`（也兼容读取旧 `schema` 字段） |
| `id` | string | 是 | 1~80 位字母/数字/点/下划线/短横线，且以字母数字开头；用作存储文件名与规则归属 `pack:<id>` |
| `version` | string | 建议 | 0~40 字符，空则回退 `1.0.0`；当前整合包 `2.1.0` |
| `title` | string | 建议 | 0~80 字符，空则回退为 `id` |
| `summary` | string | 否 | 最长 500 字符，超出截断 |
| `category` | string | 建议 | `ad` / `jailbreak` / `mixed` / `knowledge`，非法回退 `mixed` |
| `author` | string | 否 | 最长 80 字符，默认 `FLEXing` |
| `builtAt` | string | 否 | 构建时间（ISO 8601 UTC），原样保留 |
| `methodRules` | array | 否 | ≤12,000 条标准 `FLEXingRule` 字典；逐条过 `validationError`，剔除已下线/越狱 L3 规则；包内规则一律 `enabled = NO`、`source = FLEXingRuleSourceLocal`、`schemaVersion = 1` |
| `networkRules` | array | 否 | ≤12,000 条标准 `FLEXingNetworkRule` 字典；`source = "local"`、`enabled = NO`；内置整合包恒为空 |
| `knowledge` | object | 否 | 见 4.2 |
| `intelligence` | object | 否 | 见 4.3；**非空即视为推理包**（安装默认开启推理增强） |
| `jailbreak` | object | 否 | 见 4.4 |

> 若 `methodRules`、`networkRules`、`knowledge`、`jailbreak`、`intelligence` 全为空，导入报错 `FLEXingPackError(9)` 并给出被过滤统计。

### 4.2 `knowledge` 画像

| 字段 | 结构 | 上限与校验 |
| --- | --- | --- |
| `adClasses` | `{ bundleID: [className, ...] }` | 最多 2,000 个 bundle；每 bundle 最多 1,500 个类名，类名长度 2~300、去重；键允许 `*` 通配或合法 bundle id |
| `launchClasses` | `{ bundleID: [className, ...] }` | 同上 |
| `adPrefixes` | `{ bundleID: [prefix, ...] }` | 同上，前缀长度 4~300。**字段已支持解析与 `FLEXingPackIsKnownAdClass` 前缀匹配，但当前构建无数据（字段缺省）**，见 §14 |
| `adSDKs` | `[ { sdkKey, name, prefixes, classes, frameworkHints } ]` | 最多 150 组；`name` 必填 ≤80；`prefixes` ≤200（长 2~60）、`classes` ≤1,500（长 2~200）、`frameworkHints` ≤50（长 3~100）；三者全空则跳过；`sdkKey` 缺省由 `name` slug 化（≤60） |

> 组合并规则：`adClasses` / `launchClasses` / `adPrefixes` 按当前 bundle 精确命中优先，其次 `*` 通配；`adSDKs` 按 `name.lowercaseString` 分组（同组内 `sdkKey` 取首个，缺省为 `name` 的 slug），合并 `prefixes` / `classes` / `frameworkHints` 并去重。当前整合包：`adClasses` 475 个类 / 108 个 App，`launchClasses` 237 个类 / 82 个 App，`adSDKs` 7 组（`reverse.abu`、`reverse.baidu`、`reverse.csj`、`reverse.gdt`、`reverse.ksad`、`reverse.mediation`、`reverse.mtg`）。

### 4.3 `intelligence` 推理情报

```jsonc
{
  "version": 1,
  "selectorPriors": {
    // selector -> [score(10..100), action(白名单), valueType(0..10), value, support(1..9999)]
    "loadAd:": [86, 0, 0, "", 12]
  },
  "methodPatterns": [
    {
      "id": "bind-ad-model-void",          // 1~60
      "label": "参数为广告数据模型（void 注入点）",  // 1~80
      "score": 94,                         // 10..100，非法回退 60
      "strategy": "skipVoid",              // 11 种白名单（见 §3.7）
      "tokensAny": ["ad", "ads"],          // ≤30 项，1~30 字符，转小写
      "tokensAll": [],                     // ≤10 项
      "tokensNot": ["header", "banner"],   // v2.1：≤20 项，任一命中即整条模式拒绝
      "substringsAny": [],                 // ≤30 项，2~40 字符，转小写
      "paramTypeTokens": ["admodel", "adinfo", "nativead"], // ≤30 项，2~40，转小写
      "returnChars": ["v"],                // ≤12 个单字符，保留大小写，如 "v","B","c","@"
      "maxParams": 2,                      // 0..3，非法回退 2
      "paramIndex": 1,                     // 1..2，非法回退 1
      "needAdContext": false,              // 为 true 时要求类上下文等级 >= 1
      "excludeUIView": false               // 为 true 时排除 UIView 子类
    }
  ],
  "bundleHints": {
    "com.example.app": {
      "m": [
        // [className, selector, isClassMethod(0/1), action, valueType, valueOrNull, weight(30..100), source(≤40)]
        ["ExampleSplashAd", "loadAd:", 0, 1, 0, null, 95, "实测规则线索"]
      ],
      "c": { "ExampleSplashAd": 1 }        // 类名 -> FLEXingAdType：1 Launch / 2 Feed / 3 Banner / 4 Interstitial / 5 Floating / 6 Embedded
    }
  }
}
```

校验要点：

- `selectorPriors`：最多 5,000 个 selector；selector 长度 2~160 且不能以 `_` 开头；`score` 10~100；`action` 必须在 `{0,1,2,13,17}`；`valueType` 0~10；`ReturnValue` / `SetArgument` 的 `value` 必须能归一化出非空值，否则丢弃；`support` 夹到 1~9999。
- `methodRules` / 线索的**值归一化**（`FLEXingPackNormalizeActionValue`）：
  - `Skip` / `FilterAdItems` / `SkipAdInsertion`：值丢弃（不需要）；
  - `SetArgument`：Bool → `"YES"`/`"NO"`；Integer/Float → 非空字符串或 `"0"`；其它类型不改写（丢弃）；
  - `ReturnValue`：Void → 丢弃；Bool → `"YES"`/`"NO"`；Object/Null/Class → 统一 `"nil"`；JSON → 非空字符串或 `"[]"`；其它 → 非空字符串（≤200）或 `"0"`。
- `methodPatterns`：最多 100 条；`id` 1~60、`label` 1~80；`strategy` 必须在 11 种白名单内；`tokensAny/tokensAll/substringsAny/paramTypeTokens` **全部至少有一项非空**，否则整条模式丢弃；归一化后字段固定为 `id/label/strategy/tokensAny/tokensAll/tokensNot/substringsAny/paramTypeTokens/paramIndex/returnChars/maxParams/needAdContext/excludeUIView/score`。
- `bundleHints`：最多 600 个 bundle；bundle 键允许 `*` 或合法 bundle id；每 bundle 的 `m` 最多 4,000 条，`[cls, sel]` 长度分别 2~200 / 2~160，`action` 白名单，`valueType` 0~10，`weight` 30~100（非法回退 85），`source` 超 40 截断；`c` 最多 2,000 个类，值 1~6。
- 合并规则：`bundleHints` 只取当前 `bundleID` 精确键与 `*` 通配键；同 `类+selector+isClassMethod` 多条线索取 `weight` 更高者，`c` 类类型取更大值；`selectorPriors` 跨生效包同 selector 取 `score` 更高者；`methodPatterns` 同 `id` 取 `score` 更高者。

### 4.4 `jailbreak` 越狱原语

| 字段 | 类型 | 上限与校验 |
| --- | --- | --- |
| `paths` | string[] | ≤400 条，长度 5~300；过宽路径在运行期被二次过滤（`/var`、`/usr`、`/etc`、`/Library`、`/Applications`、`/private`、`/tmp`、`/var/jb` 整项丢弃） |
| `schemes` | string[] | ≤100；自动补 `://`，scheme 名 ≤64 |
| `dylibs` | string[] | ≤200，长度 3~200 |
| `notes` | string[] | ≤50，长度 1~500（详情页展示用） |
| `autoBundles` | string[] | ≤200，必须为合法 bundle id；**内置整合包不设置**（通用越狱必须手动绑定才实例化） |
| `profiles` | `{ bundleID: { paths, schemes, cPathFilter } }` | 键为合法 bundle id；当前仅 `com.bankabc.iphonerelease`（ABC 专属 C 路径画像） |
| `methodTemplates` | array | 同 `methodRules` 校验，`bundleIdentifier` 强制改为 `$target`，`enabled = NO`；绑定 App 时实例化 |

### 4.5 导入输出与过滤统计

归一化成功返回的包结构固定包含 `format/id/version/title/summary/category/author/builtAt?/methodRules/networkRules/knowledge/intelligence?/jailbreak?/filterStats`；`filterStats = { skippedMethod, skippedNetwork }` 记录被安全过滤剔除的规则数，便于导入界面提示。

---

## 5. 入口、安装与启停语义

### 5.1 入口

- 管理 App「FLEXing」→ **导入导出** → 顶部 **智能扩展包**（与「订阅管理」并列）；URL 路由 `flexing://packs`。
- 在普通「从文件导入规则 / 剪贴板导入」里误选 `.fxpack` 或 `format = FLEXing.Pack/v1` 的 JSON，会自动识别并弹出扩展包安装预览，不会当成普通规则写入本地规则表。
- **内置整合包随插件 deb 一起安装，免手动导入文件**，且默认自动生效（三层保障）：
  1. **打包**：`Makefile` `before-package` 显式把 `FLEXingManager/Resources/SmartPacks/*.fxpack` 复制进 `FLEXingManager.app/SmartPacks/` 并强制校验恰好 1 个包（缺失直接让构建报错）；
  2. **装包即预置（`postinst`）**：dpkg 安装时把 `.fxpack` payload 拷到共享 Preferences（含 rootless/roothide 各候选目录，`chmod 0666` + `chown mobile:mobile`）；若尚无任何包索引文件则写入初始索引（`enabled: true`，版本写 `0.0.0-seeded`），目标 App 下次启动即可读取推理情报与画像，**连管理 App 都不用先打开**。已有索引时不改用户索引，交给下一层对齐；
  3. **管理 App 启动自动对齐（`FLEXingManagerAutoSyncBuiltInPacks`）**：后台静默比对 `builtInPacks` 与已安装版本——未安装则自动 `installPackData` 并开启；版本不同（含 `0.0.0-seeded` 占位版本）则升级补齐 26 条农行规则落库，`installPackData` 会保留用户已有的 `enabled` / `bundleOverrides`（用户手动关掉后不会被重新打开）。整合包安装后自动卸载 `ad-intel-engine-cn`、`jailbreak-bypass-generic`、`jailbreak-bypass-abc` 三个旧拆分包。
- 列表页「一键安装内置智能增强包」保留为手动兜底/重装入口（也可从外部 `.fxpack` 文件或 `flexing://packs` 导入其它包）。

### 5.2 启停语义（按是否带 `intelligence` 区分）

- **推理包（`intelligence` 非空，内置整合包即此类）**：安装即推荐开启。单独导入时按钮显示「安装并开启识别增强」（也可选「仅安装」）。开启后推理增强立即生效，**不自动 Hook 任何广告方法**；包内附带的预置规则只按各自声明的 `bundleIdentifier`（内置包内仅农行越狱规则）生效，通用越狱模板只在你手动绑定的 App 上实例化，均可在详情页按 App 单独关闭。
- **纯规则包（不含 `intelligence`）**：新安装默认关闭（`enabled = NO`），需手动开启总开关或按 App 开启。升级已有包时保留原总开关、`bundleOverrides` 和越狱绑定。
- **包总开关与按 App 覆盖**：`bundleOverrides[bundleID]` 优先于包总开关；切换包总开关会清空 `bundleOverrides`。点按某 App 行可「恢复跟随包总开关」。
- **卸载**：只删本包归属规则与账本记录的网络规则 UUID。用户在规则列表手动删除的包内规则键记入账本 `removedMethodKeys`，重装/升级不复活。
- **跨进程热刷新**：Darwin 通知 `com.github.devnoname120.flexing.packschanged` 触发各进程清空推理模型 / 画像 / 先验缓存；部分已缓存的方法 Hook 在下次打开目标 App 时最完整。

### 5.3 生效矩阵

| 对象 | 需要包对该 App 生效 | 需要该 App 已授权注入 | 需要非安全模式 | 是否自动写规则 |
| --- | --- | --- | --- | --- |
| 推理增强（ADS / 智能识别中心） | 是 | 是 | 是 | **否**，用户确认后生成 |
| 画像类元素先验 / 开屏识别 / SDK 指纹 | 是 | 是（对应功能运行时） | 依原功能门禁 | 否 |
| 包内越狱方法规则（ABC 26 条） | 是 | 是 | 是 | 包导入时按包开关/按 App 覆盖同步写入规则 `enabled`（不生成广告规则） |
| 通用越狱模板 | 是 + 该 App 已绑定 | 是 | 是 | 绑定后实例化 |
| C 层路径隐藏 | 是（profile 命中或模板已绑定） | 是 | 是 | 运行期原子表切换生效 |

> 实际是否生效的判定：`FLEXingIsBundleAdmittedForPatches(bundleID)` + 非安全模式 + 包对 App 实际生效（`bundleOverrides` 或总开关）。

---

## 6. 存储归属与隔离

| 存储对象 | 位置 | 归属标记 |
| --- | --- | --- |
| 扩展包索引（元数据、开关、覆盖、绑定、账本） | `/var/mobile/Library/Preferences/com.github.devnoname120.flexing.packs.json`（多候选根路径原子写入，`chmod 0666`） | `packs[packID]` |
| 扩展包归一化负载（gzip） | `/var/mobile/Library/Preferences/com.github.devnoname120.flexing.pack.<packID>.fxpack` | 按 `packID` 文件名隔离 |
| 包方法规则 | `FLEXingRuleStore` 共享规则文件 | `source = Subscription`，`subscriptionID = "pack:<packID>"` |
| 包网络规则 | `FLEXingNetworkRuleStore` 本地规则表 | `source = "local"`，`subscriptionID = nil`；UUID 记在账本 |

- 注入进程只读索引与负载，从不写包文件。
- 最终通过 ADS 或智能识别中心采纳生成的规则与用户普通规则一样进入 `RuleStore` / L1/L2 引擎，不依赖扩展包继续开启才能执行（除非用户主动删除该规则）。
- 升级/重装不会复活用户删除过的包规则（`removedMethodKeys` 账本按 `className|selector` 记录）。

---

## 7. 其它运行时画像用途

- **元素先验（`FLEXingElementPriors`）**：生效包 `adClasses` 精确类（以及 `adPrefixes`，若未来有数据）O(1) 命中，通过系统类/FLEX 自身类排除后 `isSuspiciousClassName:` 直接返回 YES。
- **开屏识别（`FLEXingLaunchAdTerminator`）**：`launchClasses` 纳入 `ClassLooksLaunch` 判定，仍受开屏功能自身开关与授权门禁约束。
- **SDK 集成识别（`FLEXingAdSDKPresets`）**：镜像数变化或超过 30 秒自动重扫（解决广告 SDK 延迟 `dlopen` 漏检）；合并包内 `adSDKs` 分组（`pack.<sdkKey>`），按精确类（`exactClasses`）+ 类名前缀（`classPrefixes`）+ Framework 镜像名（`frameworkHints`）三路并查识别并给出置信度，同时显示分组名。内置包当前 7 组 `frameworkHints` 为空，实际依赖精确类/前缀（见 §13）。
- **越狱兼容（双层互补）**：
  - L1 参数条件模板（`fileExistsAtPath:` Contains 子串 + `canOpenURL:` 前缀，显式 `typeEncoding = "B24@0:8@16"` 保证走 typed Hook；条件上限 8 条，`cmp=4` / `cmp=5`）；
  - C 层 `MSHookFunction` Hook `stat/lstat/access/fopen/opendir/getenv`（原子表切换不释放旧表防并发 UAF；只匹配 `/` 开头路径并豁免 `flexing/libflex` 等自身路径；拒绝 `/var/jb` 等过宽 token；仅在越狱过滤表激活时清空 `DYLD_INSERT_LIBRARIES`）；
  - 通用包不自动 Hook `sysctl` / 镜像枚举 / `fork`，详情页已如实注明。

---

## 8. 构建产物、清洗与实测数据（v2.1.0）

### 8.1 唯一产物

构建产物**全盘只有 1 个 `.fxpack`**：

- `Packs/flexing-smart-pack-cn.fxpack`：供直接分发/手动导入；`Packs/` 下除它之外只有构建统计清单 `build-manifest.json`，**不再生成任何其它 `.fxpack`**（旧版 `measured-ad-rules-cn`、`flex3-ad-patches-cn` 已不再输出）。
- `FLEXingManager/Resources/SmartPacks/flexing-smart-pack-cn.fxpack`：与上面那份**字节完全一致**，由 Theos `RESOURCE_DIRS` 及 `Makefile` `before-package` 显式复制双重保障落到 `FLEXingManager.app/SmartPacks/` 供 `builtInPacks` 自动发现（不是打进 `FLEXing.dylib` 二进制内部，而是随同一个 deb 里的管理 App 分发，装完自动预置/自动安装到共享目录供注入侧读取）。

实测导出规则与 Flex3 `patches.plist` 只在构建脚本内存中清洗后用于提炼 `intelligence`（先验、模式、方法线索）与画像，不单独输出规则包文件。

### 8.2 内置整合包内容（v2.1.0，`builtAt = 2026-12-25T00:00:00Z`）

| 项目 | 数值 |
| --- | --- |
| 格式 / 版本 | `FLEXing.Pack/v1` / `2.1.0` |
| 体积 | gzip **38,406 B** / raw JSON **218,462 B** |
| `intelligence.selectorPriors` | **621** 条 |
| `intelligence.methodPatterns` | **19** 条（实际使用 7 种策略：`skipVoid`、`returnBoolNo`、`returnNilObject`、`returnZero`、`emptyArrayOrFilter`、`setBoolArgSafe`、`skipAdInsertion`） |
| `intelligence.bundleHints` | **67** 个 App、**1,476** 条方法线索、**412** 条类类型图（`c`） |
| `knowledge.adClasses` | **475** 个类 / **108** 个 App |
| `knowledge.launchClasses` | **237** 个类 / **82** 个 App |
| `knowledge.adSDKs` | **7** 组：`reverse.abu`(6 前缀/12 类)、`reverse.baidu`(1/18)、`reverse.csj`(1/40)、`reverse.gdt`(1/77)、`reverse.ksad`(2/7)、`reverse.mediation`(0/37，仅精确类)、`reverse.mtg`(1/9) |
| `knowledge.adPrefixes` | 0（字段缺省，见 §14） |
| `methodRules` | **26** 条，全部 `bundleIdentifier == "com.bankabc.iphonerelease"`（ABC 越狱 L1 规则），**0 条广告规则** |
| `networkRules` | **0** 条 |
| `jailbreak` | `methodTemplates` **2** 条通用越狱模板（`bundleIdentifier = "$target"`，**不设 `autoBundles`**）；`paths` 21 条通用 C 路径；`profiles` 仅 `com.bankabc.iphonerelease`；`notes` 5 条说明 |
| 广告 SDK 的 `frameworkHints` | 全部为空（解析/合并链路已支持，当前构建未生成数据） |

> 关键约束：内置整合包 `methodRules` 全部为 ABC 专属越狱规则、`networkRules` 为空、通用越狱只以模板存在且无 `autoBundles`；测试对这三条做硬断言。

### 8.3 构建期清洗规则（v2.1 加强）

- **bundle 规范化**：`hint_bundle_of()` 统一 `strip().lower()`，`bs_valid_hint_bundle()` 只接受小写合法 bundle（修复 `Com.mengchong.richanng` 这类大小写混写导致的线索挂空）；测试断言内置包所有 `bundleHints` 键为全小写（`*` 除外）。
- **selector 噪声清洗**：线索与先验都会过 `normalize_intel_rule` / 硬黑名单：生命周期（`application*/viewdid*/viewwill*/awake/encode/dealloc/...`）、通知（`notification*/addObserver/removeObserver/postNotification`）、旋转/方向（`autorotate/interfaceorientation/orientation`）、状态栏（`statusbar/prefersstatusbar`）、WebView（`webview/setWebView`）、前后台切换（`enterbackground/enterforeground/becomeactive/resignactive`）、内存警告、键盘、终止/退出语义（`terminate` 等）、关闭广告（`close/dismiss` 前缀）、`.` 开头方法（如 `.cxx_destruct`）、`fontSize`/`decrypt` 前缀、视觉/存取样板属性（`backgroundColor`、`delegate`、`setFontSize:` 等），以及生命周期/VIP/支付/静音/埋点/账号类 selector。
- **动作可落成校验**：每条线索用 `inference_mirror.adapt_hint_plan` + `validate_plan` 走一遍当前规则模型的 ABI/签名校验，确保“能落成合法 L1 动作”才保留。
- **模式字段**：`curated_method_patterns` 支持 `tokensNot`，构建时小写化输出；服务端 schema 与 PackManager 归一化字段一一对应。
- **硬黑名单同步**：`tools/inference_mirror.py` 的 `BAD_PREFIXES_V21`（新增 19 个前缀）/ `BAD_CONTAINS_V21`（12 个子串）/ `BAD_TOKENS_V21`（17 个 token）与 ObjC `FLEXingInferHardBlocked` 逐条对齐；测试覆盖 **11 个噪声方法必须拦截 + 4 个正常广告方法不得误伤**。

### 8.4 确定性

gzip 写入使用 `mtime=0`；同一输入重复构建字节一致；子进程完整重建后逐字节一致；`Packs/` 与 `FLEXingManager/Resources/SmartPacks/` 同名文件字节一致；两目录内 `.fxpack` 均只有这 1 个文件。

---

## 9. 离线推理镜像、留一交叉验证（LOO）与测试

推理质量必须可量化、不能靠“看起来聪明”。仓库提供纯 Python 标准库实现的 **ObjC 推理逻辑镜像** `tools/inference_mirror.py`：分词、硬黑名单、typeEncoding 解析、11 种策略计划、线索动作适配、签名门禁、`evaluate_method` 双分支、父类/结构引用证据（`cls_meta`）、`tokensNot`、全参数信号、规则检查反馈（`feedback_from_verdicts` / `_apply_feedback`）与 ObjC 端逐条对齐。

```bash
# 1. 重新生成 Packs/*.fxpack 与 FLEXingManager/Resources/SmartPacks/*.fxpack
python3 tools/build_smartpacks.py
# 可选参数：--reverse-dir 指定 Flex_4/资料/_reverse，--abc-dir 指定 _re_abc

# 2. 运行离线回归（Schema、确定性、LOO 泛化指标、负样本误报、全量线索可用性、v2.1 单测、源码接线与静态反射约束）
python3 tools/test_smartpacks.py
```

**LOO（Leave-One-App-Out，留一 App 交叉验证）口径**：评估某个 App 时，临时排除它的 `bundleHints`、它的 `knowledge.adClasses/launchClasses` 类画像，并用**其它 App** 重新计算 `selectorPriors`，只保留公开通用 SDK 前缀，模拟真正“没见过的 App”。Ground truth 剔除 delegate/回调/布局/纯视图高度等用户导出噪音（clean GT）。

当前实测（全部作为硬断言通过，测试输出：**通过 30,301 项断言，失败 0 项**）：

| 指标 | 结果 | 测试阈值 |
| --- | --- | --- |
| 未见 App 泛化：ADS 预筛类 clean GT 方法召回 | **44 / 53 = 83.0%** | ≥ 75% |
| 未见 App 泛化：用途桶去重后关键类覆盖 | **28 / 32 = 87.5%** | ≥ 80% |
| 推理候选与线索参考动作兼容率 | **44 / 44 = 100.0%** | ≥ 80% |
| 开启本 App `bundleHints` 后 clean GT 召回 | **88 / 88 = 100.0%** | ≥ 98% |
| 负样本误报（约 41 个非广告/VIP/支付/埋点/静音/关闭广告/生命周期 selector × 3 个宿主类） | **0 误报** | = 0 |
| 全量 1,476 条 `bundleHints` 在真实来源 typeEncoding 下被引擎采纳 | **1,476 / 1,476 = 100%** | 100% 且 > 1,000 |

v2.1 新增单测段落覆盖：

1. 硬黑名单：11 个噪声方法（`shouldAutorotate`、`supportedInterfaceOrientations`、`applicationWillTerminateNotification:`、`sendLossNotificationWithInfo:`、`addNotification`、`webViewDidFinishLoad:`、`prefersStatusBarHidden`、`setWebView:`、`setOrientation:`、`splashAdApplicationWillEnterBackground:`、`setPreferredOrientation:`）必须拦截；`loadAd:`、`showSplashAd`、`loadBannerAdWithSize:`、`insertAdItems:atIndex:` 不得误伤；
2. 内置包线索体检：不得残留 `notification/autorotate/interfaceorientation/statusbar/memorywarning/webview/terminate/orientation` 语义；`bundleHints` 键必须小写；`hint_bundle_of` 大小写规范化正确；
3. `tokensNot`：未命中排除词命中模式，命中排除词整条拒绝；
4. 结构证据：父类继承画像、ivar/签名引用已知广告类均使泛化候选置信度严格升高；
5. 全参数扫描：广告模型作为第 2 个参数（`updateWithContext:payload:`）被识别为注入点且依据包含该类名；
6. 反馈闭环：有效 +4 且写入依据；疑似无效 -18 后低分泛化候选被丢弃；仅旁证 +2 分档正确；
7. 源码接线断言：引擎包含 `pat[@"tokensNot"]`、结构证据、反馈、镜像过滤；PackManager 解析 `tokensNot`；镜像包含 v2.1 门禁 / 反馈 / `tokensNot` / `referencedClasses` 对齐。

其它既有断言：Schema（`tokensNot` 数组、线索小写等）、gzip 确定性、两目录字节一致且唯一产物、整合包规则归属与 0 广告/0 网络、旧拆分包自动卸载接线、`PackViewController.m` 的 `isInferencePack = (intelDict.count > 0)`、源码接线（ADS / SmartReport / SmartCenter / RuleBridge / PackManager / Engine 关键调用存在）、引擎文件不含 `class_getInstanceMethod(` / `class_getClassMethod(` / `isSubclassOfClass:`、`Makefile` 编译集、ObjC 文件括号平衡与 import 路径有效（另加 `assert_no_bad_nested_message` / `assert_no_primitive_generics` 静态检查，拦截 `... : [a b] c]` 这类漏写外层方括号的嵌套消息与 `NSMutableDictionary<NSString *, NSUInteger>` 这类轻量泛型基本类型参数，防止 Windows 下漏掉 clang `expected ':'` / `type argument ... is neither an Objective-C object` 错误）、规则/越狱原有断言（VIP 零残留、Store / NetworkStore 归属隔离、条件 ABI 等）。

---

## 10. 排障手册

| 症状 | 可能原因 | 排查与处理 |
| --- | --- | --- |
| 装好包后 ADS / 智能识别中心完全没有推理建议 | 包未开启；App 未授权注入；安全模式；包变更未广播 | 管理 App 查看包总开关与按 App 状态；确认 `FLEXingIsBundleAdAllowedForPatches` / 授权；确认 `com.github.devnoname120.flexing.packschanged` 收到；重新进入目标 App |
| 某 App 的线索一条都不生效 | `bundleHints` 的 bundle 键与实际不一致（历史上大小写混写）；类未加载；selector 不在当前类/类方法不匹配 | 重新跑 `tools/build_smartpacks.py`（v2.1 已统一小写）；核对包内 `bundleHints` 键；推理要求“当前类确实存在该 selector 且 isClassMethod 一致” |
| 泛化推荐很多但都低分/看不到 | 低于 62 门槛被丢弃；或反馈表把它下调；或用途桶去重被同桶更高分覆盖 | 调式查看 `packEvidence` 与置信度；检查是否被 `FLEXingRuleAudit` 判为疑似无效（-18）；同桶只保留最高分一条 |
| 某条本应推荐的广告方法没出现 | 被硬黑名单拦截（前缀/子串/token）；参数/返回签名被门禁拒绝；倒计时守卫；`needAdContext`/`excludeUIView` 不满足；模式 `tokensNot` 命中 | 对照 §3.5/§3.6 逐项核查 selector 是否含噪声子串或 token；检查 typeEncoding 是否合法可适配；看测试中 `hard_blocked` |
| 规则检查提示“有效”后推荐却没变 | 反馈表 30s 缓存未过期 | 等待 30 秒或触发包变更 / 重启目标 App 进程 |
| 产物体积/字节数变化 | 数据源更新或清洗规则变化 | 重新构建后看 `build-manifest.json` 的 `buildStats` 与 `gzipBytes`；测试会断言两目录字节一致与唯一产物 |
| 导入 `.fxpack` 报格式不支持 / 无可用内容 | 不是 `FLEXing.Pack/v1`；或全部条目被安全过滤 | 查看 `filterStats` 与错误码（3 超 64MB、6 非 JSON、7 格式不符、8 id 非法、9 无内容） |
| 编译报 `FLEXingInferStructuralContext` / `FLEXingRuleAudit` 未定义 | 编译集或头文件缺失 | 确认 `FLEXingAdIntelligenceEngine.m` 仅在 Tweak 编译集、`FLEXingRuleAudit.h` import 路径有效；Mac 上用 Theos 或 GitHub Actions 复现 |
| 改了 ObjC 黑名单后 Python 测试失败 | 镜像未同步 | 同步修改 `tools/inference_mirror.py` 的 `BAD_*_V21` / `FEEDBACK_*` 与 `_class_ad_context_level`，再跑 `test_smartpacks.py` |

---

## 11. 性能、缓存与并发

- **模型缓存**：按 bundle 懒加载 `FLEXingInferenceModel`，全局表由 `gInferModelsLock` 保护；包变更通知触发整体替换。
- **类结构缓存**：`structuralCache` 以类名为键缓存 `{level, ref}`，只在模型存活期内复用，避免每次推理重复扫描 ivar/方法签名。
- **反馈缓存**：`auditFeedback` 每次加载后复用 **30 秒**，避免每次 `evaluate_method` 都做一次快照聚合。
- **元素评估缓存**：`elementAssessCache` 缓存已加载类的关键元素评估结果；`cacheLock` 保护字典读写。
- **全局扫描**：dyld 镜像过滤跳过系统库，仅对 App 相关镜像做 `objc_copyClassNamesForImage`；先按 hint 类/类型图/画像类/广告语义类名预筛，再 `NSClassFromString`，避免对数万系统类逐个桥接。
- **枚举安全**：全程 `class_copyMethodList` / `class_copyIvarList` + C 运行时元数据读取，不触发 `+initialize` / `resolveInstanceMethod:`，不会因探测类而执行宿主代码。
- **越狱 C 路径表**：原子表切换，旧表不立即释放防并发 UAF；仅在越狱过滤表激活时操作 `DYLD_INSERT_LIBRARIES`。
- **失败隔离**：反馈、画像查询、KVC 关联对象访问全部 `@try/@catch` 包裹，扩展包数据损坏或缺失时降级为空结果，不影响主流程。

---

## 12. 安全模型、上限与红线

### 12.1 安全模型

1. **只读消费**：注入进程只读包索引与负载，不写包文件、不改写用户配置。
2. **不自动安装广告规则**：推理结果只是建议；ADS 默认勾选需组内最高置信度 `>= 90.0` 且用户确认，智能识别中心只做预选（`>= 88.0 && !hasRule`，前 6 条），点击后仍走 `draftRuleFromSuggestion` / L1 安装。
3. **不碰付费权益**：VIP / 支付 / 内购 / 订阅 / 订单 / 静音 / 账号 / 风控 / 埋点类 selector 一律硬拦截；推理引擎与镜像均如此。
4. **不误伤系统与自身**：跳过 `FLEX*` 自身类、系统类与系统镜像；规则落盘前过 `validationError` 与 ABI/typed Hook 校验。
5. **动作白名单**：只允许 L1 的 `{0,1,2,13,17}` 五种动作；L2/L3 与已下线动作在解析、线索、模式、先验四处均被拒绝。
6. **网络规则隔离**：包内 `networkRules` 归属 `local` 且 UUID 记账本，卸载只删本包 UUID；内置整合包恒为 0 条。
7. **越狱规则隔离**：通用模板 `bundleIdentifier` 强制 `$target`，不设 `autoBundles`，仅手动绑定才实例化；ABC 规则只写 `com.bankabc.iphonerelease`；C 路径过滤过宽 token（`/var/jb` 等）。
8. **无代码执行**：包只是 JSON；不支持脚本、不内嵌 dylib、不加载远程内容。

### 12.2 上限清单

| 对象 | 上限 |
| --- | --- |
| 解压后 JSON | 64 MB（超限报错码 3） |
| `methodRules` / `networkRules` | 各 12,000 条 |
| `selectorPriors` | 5,000 个 selector（单 selector 长 2~160） |
| `methodPatterns` | 100 条 |
| `bundleHints` | 600 个 bundle；每 bundle `m` 4,000 条、`c` 2,000 类 |
| `knowledge` 各映射 | 2,000 个 bundle；每 bundle 1,500 项（`adPrefixes` 前缀长 4~300） |
| `adSDKs` | 150 组（prefixes 200 / classes 1,500 / frameworkHints 50） |
| `jailbreak.paths` / `schemes` / `dylibs` / `notes` | 400 / 100 / 200 / 50 |
| 运行期 C 路径清理后 | ≤300 条（长度 5~300，过宽 token 丢弃） |
| 置信度 | 分支 A ≤99，分支 B ≤97，反馈叠加夹到 [1,99] |
| 泛化候选门槛 | 62 |
| ADS 默认勾选门槛 | 90.0 |
| 智能识别中心预选 | ≥88.0 且无规则，最多前 6 条 |
| 每类输出条数 | 有精确线索 ≤4，纯泛化 ≤2 |

---

## 13. 已知限制与路线图

**已知限制（如实说明，避免误解）**：

1. **`adPrefixes` 当前无数据**：PackManager 支持解析与 `FLEXingPackIsKnownAdClass` 前缀匹配，但内置包 `knowledge.adPrefixes` 为空且字段缺省；实际画像只靠 `adClasses` / `launchClasses` / `adSDKs`。
2. **`adSDKs[].frameworkHints` 全为空**：字段已解析、合并、透传，并被 `FLEXingAdSDKPresets` 的 Framework 镜像名匹配消费；但构建脚本当前未为该字段生成数据（7 组全空），因此**扩展包 SDK 识别目前只走精确类 + 类名前缀**，内置预置的 SDK 清单仍自带各自 `frameworkHints`。
3. **`inferenceConfidence` 非校准概率**：是启发式排序分，不应直接当作准确率对外宣称；如需概率语义，需要后续用独立验证集做校准（Platt / isotonic）并另存校准字段。
4. **结构证据深度有限**：ivar/方法签名扫描最多 3 层父类；父类强画像继承最多 6 层；不解析 Swift 泛型/协议关联类型的更深层引用。
5. **反馈 TTL 30 秒**：规则检查结论更新有最多 30 秒延迟；跨进程反馈依赖各进程自己读取 `snapshotForBundle:`。
6. **模式数量 19 条**：覆盖面取决于人工策划的 `curated_method_patterns`，新广告 SDK 语义需要补充模式或线索。
7. **构建数据源依赖离线资料**：`_reverse`、`Flex_4` 实测导出与 Flex3 patches 更新后需重新运行构建脚本与测试；内置包不包含除 ABC 越狱外的任何规则。
8. **`ad` / `ads` 互通仅用于正向匹配**：`tokensNot` 做精确 token 排除，不自动互通（与镜像保持一致的刻意选择）。
9. **编译验证环境**：本仓库在 Windows 离线环境完成 ObjC 静态核查（头文件声明、枚举值、属性、selector 拼接签名、括号与 import、Makefile 编译集），未在本机执行 Theos/clang 真机编译；最终 DEB 编译通过既有 GitHub Actions（roothide / rootless）或 macOS Theos 完成。

**路线图（按收益排序）**：

- 生成 `adPrefixes` 与 `adSDKs[].frameworkHints` 数据，并把 `frameworkHints` 接入 SDK 集成识别（镜像名/加载路径提示）。
- 为置信度做离线概率校准（输出 `calibratedProbability` 与 `inferenceConfidence` 并存），端点阈值可配置。
- 扩展 `methodPatterns` 的语义词表（如激励视频/插屏/开屏倒计时结束动作）并补充负样本，持续提升 LOO 泛化。
- 将规则检查反馈的上报/刷新改为事件驱动（替代 30s 轮询 TTL），并支持跨 App 共享的通用模式反馈。
- 结构证据支持解析属性（`class_copyPropertyList`）与 Swift 类名 demangle 语义。

---

## 14. 变更记录

### v2.1（2026-12-25，包 `2.1.0`，引擎 v2.1）

**引擎与镜像**：

- 硬黑名单从“纯前缀”扩展为“**前缀 + 子串 + token**”三重（生命周期 / 通知 / 旋转 / 状态栏 / WebView / 前后台 / 键盘 / 终止语义），同步 `inference_mirror.py` 的 `BAD_PREFIXES_V21` / `BAD_CONTAINS_V21` / `BAD_TOKENS_V21`。
- 类上下文新增**父类链继承画像**（≤6 层）与**结构证据**（ivar 类型编码 + 方法签名参数引用已知广告类 / 广告模型类，≤3 层），并加 `structuralCache` 缓存；`FLEXingInferClassAdContextLevel` 扩为 10 级判定。
- 参数广告信号改为**全参数扫描（≤2 个）取最强**，并补充 `set/update/bind/render/config/fill/load/apply/show` 前缀或单参数方法与返回 `v/B/c` 的适用约束。
- `methodPatterns` 新增 **`tokensNot`** 排除字段（schema、PackManager、引擎、镜像、构建脚本全链路）。
- 新增**规则检查反馈闭环**：读取 `FLEXingRuleAudit +snapshotForBundle:`，按 `className|selector` 聚合有效 +4 / 旁证 +2 / 疑似无效 -18，TTL 30s，泛化候选下调后 `< 62` 丢弃。
- 全局扫描改用 `_dyld_image_count` / `_dyld_get_image_name` + `objc_copyClassNamesForImage` 并**跳过系统库镜像**，无结果回退 `objc_copyClassList`。
- `assessKeyElementForClassName:` 补充父类继承画像与结构证据加分。

**构建与数据**：

- bundle id 统一小写规范化（`hint_bundle_of`），`bs_valid_hint_bundle` 只接受小写；清洗噪声线索与噪声先验（通知/旋转/状态栏/WebView/前后台等）。
- 构建只输出唯一 `flexing-smart-pack-cn.fxpack`，版本 `2.1.0`，`builtAt 2026-12-25T00:00:00Z`；gzip 38,406 B / raw 218,462 B；621 先验 / 19 模式 / 1,476 线索 / 412 类类型 / 475 广告类 / 237 开屏类 / 7 SDK 组 / 26 条 ABC 越狱规则 / 0 广告规则 / 0 网络规则。
- `test_smartpacks.py` 新增 v2.1 单测段（硬黑名单 11+4、线索体检、`tokensNot`、结构证据、第二参数广告类、反馈、源码接线与镜像对齐）；总断言数 **30,301**，全部通过。

**文档**：

- 本文件重写为 16 章：新增术语表、数据流、字段手册、生效矩阵、排障手册、性能与并发、安全模型与上限、已知限制与路线图、变更记录、维护清单。

### v2.0（基线，2026-12-24）

- 拆分内置包整合为唯一 `flexing-smart-pack-cn`（旧 `ad-intel-engine-cn` / `jailbreak-bypass-generic` / `jailbreak-bypass-abc` 自动卸载）。
- 双分支推理引擎、11 种策略白名单、用途桶去重、签名门禁、倒计时守卫、SDK 分组画像、越狱双层兼容。
- 离线推理镜像与 LOO 评估、确定性构建与全量离线测试。

---

## 15. 维护清单（改代码前先看这里）

### 15.1 新增/修改硬黑名单

1. 改 `Patches/FLEXingAdIntelligenceEngine.m` 的 `FLEXingInferHardBlocked`（前缀 / 子串 / token / 精确名 / VIP / 账号 / 埋点）。
2. 同步 `tools/inference_mirror.py` 的 `BAD_PREFIXES_V21` / `BAD_CONTAINS_V21` / `BAD_TOKENS_V21`（以及 `VIP_PAY_TOKENS` 等）。
3. 跑 `python3 tools/test_smartpacks.py`：会校验内置包线索无噪声残留与镜像源码对齐。

### 15.2 新增 `methodPatterns` 字段或策略

1. `tools/build_smartpacks.py` 的 `curated_method_patterns` 产出 + `add()` 参数。
2. `Shared/FLEXingPackManager.m` 的 `FLEXingPackNormalizeIntelligenceBlock` 校验与归一化（含长度/数量/大小写）。
3. `Patches/FLEXingAdIntelligenceEngine.m` 的 `FLEXingInferMatchPattern` 与 `FLEXingInferPlanForStrategy`。
4. `tools/inference_mirror.py` 的 `match_pattern` / `plan_for_strategy` / `PLAN` 逻辑。
5. `tools/test_smartpacks.py` 的 Schema 与单测（含 `tokensNot` 类断言）。

### 15.3 改置信度 / 门槛 / 权重

- 公式集中在 `FLEXingInferEvaluateMethod`（分支 A/B 与反馈）与镜像 `evaluate_method`；入口门槛在 ADS 控制器（90.0）与 `FLEXingRuleBridge`（88.0，前 6）。
- 改完必须同时更新本文件 §3.8、§9 的指标口径与 LOO 阈值预期。

### 15.4 改构建产物与统计

1. 运行 `python3 tools/build_smartpacks.py` 重新生成两个目录下的 `.fxpack` 与 `build-manifest.json`。
2. 确认 `Packs/` 与 `FLEXingManager/Resources/SmartPacks/` 只有 1 个 `.fxpack` 且字节一致。
3. 同步本文件 §8.2 的数字（先验 / 模式 / App / 线索 / 类类型 / 画像 / SDK 组 / 规则数 / gzip 与 raw 字节数）。
4. 跑完整测试并记录新的断言总数与 LOO 指标。

### 15.5 改存储 / 启停 / 卸载

- 归属与账本逻辑在 `FLEXingPackManager.m`、`FLEXingRuleStore.m`、`FLEXingNetworkRuleStore.m`、`PackViewController.m`；改完保持「注入进程只读」「卸载只删本包归属规则与账本 UUID」「用户手动删除不复活」三条不变量，并保留对应测试断言。

### 15.6 发布前检查

- [ ] `python3 tools/build_smartpacks.py` 退出码 0，产物字节数与 §8.2 一致或已更新文档。
- [ ] `python3 tools/test_smartpacks.py` 全绿（当前 30,301 项断言）。
- [ ] `git status` 确认只提交源码、文档、重生成的 `.fxpack` 与 `build-manifest.json`，不含临时文件。
- [ ] 若改动越狱 C 层或规则 ABI，在 macOS Theos / GitHub Actions 上完成真机编译与冒烟。
