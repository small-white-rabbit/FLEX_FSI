# FLEXing 智能扩展包（`.fxpack`）：识别与推理情报包

> 版本：扩展包格式 `FLEXing.Pack/v1` ｜ 内置整合包 `2.5.1`（插件 3.10.13）｜ 推理引擎 v2.3 ｜ 更新：2026-12-27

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
| **生效包** | 包总开关为开（兼容旧索引的 `bundleOverrides[bundleID]`）且该包对该 App 有内容；内置知识包已无按 App 约束 |
| **launchFlow（启动流程级跳过）** | `intelligence.launchFlow` 中描述「开屏准入判断 → 阶段入口 → 完成回调 → 回首页路由」四类关键方法定位模式与 App 精确画像的情报；运行期由 `FLEXingLaunchFlowSkipper` 消费，目标是跳过广告阶段本身而非点击跳过按钮 |
| **stage / gate / home / completion** | `launchFlow` 的四种定位角色：`stageEntry`（跳过原实现的阶段入口）、`adGate`（返回 NO 的准入判断）、`homeTransition`（0 参 void 回首页方法）、`completion`（用于在 delegate 上查找完成/关闭/失败回调 selector 的特征，不 hook 回调本身） |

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

> **内置识别情报常驻基线（2026-12-26）**：`tools/build_smartpacks.py` 在写出内置 `.fxpack` 的同时，
> 会把同一份 gzip 字节生成 `Shared/FLEXingBuiltInPackData.h`（base64）并编译进注入侧与管理端二进制。
> `FLEXingPackManager` 在 `_knowledgeForBundle:` 合并时始终把这份基线放在最底层参与合并，
> **不依赖管理端安装、包总开关或按 App 覆盖**；若同 ID 内置包已安装且生效，则用已安装版本替代基线，
> 避免旧基线条目把新版本删掉的线索复活。越狱规则落盘、越狱画像与 C 路径隐藏仍只由已安装且生效的扩展包驱动。
> 因此管理端不再提供独立的「内置精选扩展包」分区或一键安装入口：内置整合包随管理 App 启动自动安装并开启，
> 直接出现在「已安装的扩展包」列表；扩展包页只保留文件/剪贴板导入、详情、按 App 开关、越狱绑定与导出/卸载。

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

## 3. 运行时推理引擎（`Patches/FLEXingAdIntelligenceEngine.m`，v2.3）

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

**模式未命中时的两个补充源头分支（v2.3 新增，与 `inference_mirror.py` 严格对齐）**：在 v2.2 及以前，`bestPatScore <= 0` 会直接 `return nil`，`selectorPriors` 只能做锦上添花、不能独立产出建议；像 `CQAdBaseAd loadSession` 这类不含 `ad` token 的源头方法因此永远推荐不出来。现在模式与参数信号均未命中时，依次尝试：

1. **分支 B1：强画像先验直通（`priorDirect`）**
   - 门禁（全部同时满足）：`prior` 存在且 `support >= 2`、`score >= 60`、先验动作为 `ReturnValue / Skip / FilterAdItems`；**类上下文 `ctxLevel == 2`**（精确广告画像 / 类类型图 / 开屏画像 / SDK / 广告画像父类继承 / 结构强引用广告类）；**非 `UIView` 子类、非 `UIViewController` 子类**、类名不以 `UI/_UI/NS/WK/FLEX` 开头；**参数不含 block（`@?`）**。
   - 动作：`adapt_hint_plan` 后必须过 `ValidatePlan`（如 `loadSession` 先验 `[82,0,1,"nil",3]` 适配为 `ReturnValue(0) / Object(1) / "nil"`）。
   - 置信度：`min(88, 52 + (priorScore*34)/100 + min(4, max(0, support-2))*3)`（`loadSession` 直通为 **82**），**严格 < 90**，不会触发 ADS `>= 90` 默认勾选。
2. **分支 B2：信息流源头会话/数据加载推理（`feedSource`）**
   - **关键类因果门禁**（`FLEXingInferFeedSourceClassGate`）：非 UIView/VC/系统/FLEX 类，且 `ctxLevel == 2`（强画像或其非 VC/UIView 子类），或 `ctxLevel == 1` **且类名自身含 `ad` 核心 token**（如 `CQAdBaseAd`）。普通业务类（`UserManager`、`UserSessionManager`、`HomeFeedManager`）即使存在同名 `loadSession` 也不触发——**同名方法只有在广告关键类内才有广告因果**。
   - **方法语义门禁**（`FLEXingInferIsFeedSourceSelector`）：selector **不带 ad 核心 token**（带 ad 的已由 `methodPatterns` 覆盖），token 同时含加载动词（`load/fetch/request/refresh/pull/start/begin/prepare`）与源头宾语（`session/feed/feeds/data/material/creative/inventory/slot`）；排除图片/URL/网页/用户/音视频/视图及 `completion/callback/handler/block` 等噪声或回调 token，非 `session` 宾语还要求 token 数 ≤ 4。
   - **参数与动作安全**：参数含 block（`@?`）一律拒绝（防 Skip 后回调不触发导致宿主 loading 悬挂）；返回 `@` → `ReturnValue nil`，返回 `B/c` → `ReturnValue NO`，返回 `v` → `Skip`，均需过 `ValidatePlan`。
   - 置信度：`min(86, (72 / 70) + (ctxLevel==2 ? 10 : 0) + (先验support≥2且score≥60 ? 3 : 0))`，上限 **86**（< 90 不自动勾选）。
   - 依据文本明确标注 `信息流源头推理` 或 `实战先验直通`，并写明「仅在广告关键类内生效 / 普通业务类同名方法不生效」的因果约束。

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
- **泛化 Skip 出口门禁（防「自毁式 Skip」与 setter Skip）**：`matchedHint == nil` 且 `plan.action == Skip` 时，额外调用 `FLEXingLaunchAdTerminatorSelectorIsExitCriticalCallback(clsName, selector)` 或 `FLEXingLaunchAdTerminatorSelectorIsSetterName(selector)`，命中则直接放弃生成建议（在 `s.action = plan.action` 公共尾部统一拦截，覆盖 pattern / 参数信号 / B1 `priorDirect` / B2 `feedSource` 所有泛化分支）；Python 镜像 `inference_mirror.is_exit_critical_callback` / `is_setter_selector` 与 `make_sug` 同步实现并逐条对齐。判定口径极窄：① 计时类词（`countdown/timer/duration`）+ 结束词（`finish/complete/timeup` 或 `end/end:` 结尾）且不含 `skip`（如 `countdownFinish`）；② 同时含 `fire` 与 `timer`；③ `noti` 前缀且含 `fail/error/finish/loaded/complete`（如 `notiSplashFinishLoaded`）；④ 含 `didfail/failtodisplay/failloading/failtopresent` 且类名含 `splash/launchad/kaiping/openscreen`；⑤ 开屏类上的 `viewdisplay`（如 `splashAdViewDisplay`）；⑥ 任意类上的 `didfinishloading/didcompleteloading`（如 `adView:didFinishLoadingUsingCache:` / `adView:didFinishLoadingWithError:`——Manager 收到加载完成通知的驱动入口）；⑦ setter 命名（`set` 前缀 + 第 4 字符大写字母，如 `setIsShowPopviewAd:`）。**setter 还额外在模式匹配循环中跳过 `skipVoid` 策略**，避免被 91 分的 `show-ad-void` 抢走而输给 90 分 `setBoolArgSafe`，确保 setter 正常落到 `SetArgument`（action=2，传 `NO`）参数改写。**精确 `bundleHints`（`matched_hint` 非空）豁免**；setter 拦截只作用于 Skip 门禁（不误杀 `setInterstitialPreLoad:` 这类 `SetArgument` 参考正例）；普通信息流 delegate 数据分发回调（如 `nativeAdsManagerDidFinishLoadAdnAd:...`）与词序 `loadFail` 不受影响（LOO 实测 0 损伤）。
- **适配与校验**：`setBoolArgSafe` / `setNumericArgSafe` 只对对应标量参数生效，`filterAdItems` / `skipAdInsertion` 需通过准入预计算（`filterEligible` / `insertionEligible`，排除 `UI/NS/WK` 前缀类），不满足时降级为 `safeByReturn` 或放弃。
- **用途桶去重**：`usageBucket` 按 selector 语义与动作分到 `data / time / load / show / config / end / other`；每类每个桶只留置信度最高的一条（同分按 `effectRankForSelector:action:` 偏好阻止创建/数据层动作，再按 selector 字典序稳定排序）。v2.3 起精确 hint 使用独立桶键（`bucket|hint|selector`）、信息流源头候选使用独立桶位（`bucket|source`），避免 `CQAdBaseAd` 的 `loadSession` 被同用途桶的 `loadAdForCache` 挤掉。
- **每类输出上限**：ADS 侧每类最多输出 4 条（有精确线索或上溯广告基类）或 2 条（纯泛化），由 `FLEXingInferSuggestForClass` 的 `maxPerClass` 控制，防止候选爆炸。

### 3.8 置信度公式与口径（务必如实理解）

| 分支 | 公式 | 上限 | 门槛/用途 |
| --- | --- | --- | --- |
| A 精确线索 | `min(99, weight + (ctxLevel == 2 ? 3 : 0))` | 99 | 线索权重 30~100（默认 85、实测 95） |
| B 泛化推理 | `round(score*0.78 + ctxBonus(14/8) + paramSignal(10/4) + (prior-50)*0.16)` | 97 | `< 62` 丢弃；先验仅当 `support >= 2` 且方向一致才可能覆盖动作 |
| B1 先验直通（v2.3） | `min(88, 52 + (priorScore*34)/100 + min(4,max(0,support-2))*3)` | 88 | 要求 `ctxLevel == 2` 且无 block 参数；`< 90` 不触发 ADS 默认勾选 |
| B2 信息流源头（v2.3） | `min(86, 基础分(72/70) + (ctxLevel==2?10:0) + 先验3)` | 86 | 广告关键类因果门禁 + 无 block 参数；`< 90` 不触发 ADS 默认勾选 |
| 反馈叠加 | `clamp(confidence + delta, 1, 99)` | 99 | 有效 +4 / 旁证 +2 / 疑似无效 -18；分支 B 低于 62 丢弃 |
| 入口自动勾选 | ADS 组内最高 `>= 90.0` 才默认勾选；智能识别中心预选 `>= 88.0 && !hasRule` 前 6 条 | — | 均为“人工确认前的预选辅助”，不是自动安装 |

> `inferenceConfidence` / `authority` 是**排序分**：由启发式线性组合得出，未做概率校准（例如不能说“90% 准确”）。它只用于候选排序、阈值门控与界面展示，最终是否落规则始终由用户确认。

### 3.9 全局扫描的镜像过滤（v2.1 性能改动）

`inferGlobalControlPointsForBundle:limit:`（默认 `limit = 150`，ADS 侧调用传 180）的候选类收集：

1. 通过 `_dyld_image_count` / `_dyld_get_image_name` 遍历已加载镜像，**跳过系统库镜像**（路径以 `/usr/lib/`、`/System/Library/`、`/Developer/` 开头，或包含 `/System/Library/`），只对其余镜像（主二进制、App 自带框架、注入/第三方镜像）调用 `objc_copyClassNamesForImage()` 收集原始类名；
2. 若这一步一个类名都没取到（极端环境或镜像 API 失败），回退 `objc_copyClassList()` 全量枚举，保证功能不回退；
3. 对原始类名做候选预筛：精确 hint 类（`hintMethodsByClass`）、类类型图（`hintClassTypes`）、精确画像类（`adClasses`）、或类名小写含 `splash/launchad/startad/openad/admanager/adloader/adview/admodel/adcontroller/adconfig/bannerad/interstitial/nativead/adhelper/adcore/adservice/adengine/rewardvideo/guanggao` 之一；
4. 预筛命中后 `NSClassFromString` 确认已加载且非系统类，加入种子类；排序时**有精确 hint 的类排在前面**，其余按类名稳定排序；
5. **广告基类上溯深挖（v2.3）**：对每个预筛种子类沿 `class_getSuperclass` 上溯 ≤4 层非系统父类（遇 `UIViewController` 子类、`UIView`、`NSObject` 即停），凡父类自身命中广告画像/类类型图或类名含 `ad` 核心 token，就把它也作为**独立种子类**加入扫描（自身 `class_copyMethodList` 深度 1）。这样像 `CQAdBaseAd` 这种名字不含 `admanager` 等旧预筛子串、但声明了 `loadSession` 的基类也会被发现，且**生成规则的 `className` 落在声明基类上**（未覆写子类共享生效；覆写该方法的子类仍需单独处理），证据追加 `广告基类上溯：N 个广告子类（如 X）共享此声明基类`；
6. 每类推理输出上限：有精确 hint 的类或上溯基类最多 4 条，其余泛化类最多 2 条；全部候选按置信度降序、`authority` 降序、类名、selector 稳定排序后截断到 `limit`。

**智能识别中心（`enhanceMethodCandidates:`）的基类归属修正（v2.3）**：原实现枚举关联类 + 父类方法时，即使方法由父类 `owner` 声明，也统一用叶子类 `clsName` 评估并把 `mc.className` 设为叶子类名。现在保留原叶子类评估的同时，额外对 `owner != clsName` 且 `owner` 本身是广告关键基类（非 UIView/VC 子类、类名含 ad 核心 token 或命中画像）的声明类，用 **`ownerCls / ownerName` 上下文**评估；仅采纳其精确 hint、`priorDirect`、`feedSource` 三类因果明确的候选，产出 **`mc.className = ownerName`（规则真正作用于声明基类）**、`mc.superclassDepth = depth`、`groupTitle = "扩展包基类源头推理"` 的候选，并在 `reasonText` 注明声明基类、关联子类及「覆写了该方法的子类需另测」。关联类保留上限由每类 4 条调至 6 条（下游 `SmartReport` 仍按 `candidate.className` 建规则并做家族+用途去重）。

收益：不再对数万个系统类逐个 `NSClassFromString`，在大型 App 上显著缩短 ADS 首轮扫描时间；同时因过滤了系统镜像，候选集合更聚焦。

---

## 4. 包格式 `FLEXing.Pack/v1` 字段手册

单个 JSON 文档，标准 gzip 压缩后扩展名 `.fxpack`（魔数 `1f 8b`）；导入端兼容明文 `.json` 与 `.json.gz`，**解压后上限 64MB**。格式标识接受 `format`（或旧字段 `schema`）等于 `FLEXing.Pack/v1`。

### 4.1 顶层字段

| 字段 | 类型 | 必填 | 取值 / 校验 / 归一化 |
| --- | --- | --- | --- |
| `format` | string | 是 | 必须为 `FLEXing.Pack/v1`（也兼容读取旧 `schema` 字段） |
| `id` | string | 是 | 1~80 位字母/数字/点/下划线/短横线，且以字母数字开头；用作存储文件名与规则归属 `pack:<id>` |
| `version` | string | 建议 | 0~40 字符，空则回退 `1.0.0`；当前整合包 `2.5.1` |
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
- 合并规则：`bundleHints` 依次取当前 `bundleID` 原始大小写精确键、`bundleID.lowercaseString` 小写兼容键、`bundleID` 忽略大小写匹配键（兼容旧版被小写化或第三方大小写脏写的键）与 `*` 通配键（v2.3 起；v2.2 及以前只取精确键+`*`，配合构建期小写化会导致混合大小写 bundleID 精确线索全部失配）；同 `类+selector+isClassMethod` 多条线索取 `weight` 更高者，`c` 类类型取更大值；`selectorPriors` 跨生效包同 selector 取 `score` 更高者；`methodPatterns` 同 `id` 取 `score` 更高者。

#### `intelligence.launchFlow`：启动流程级跳过情报（v2.2 新增）

`launchFlow` 不提升顶层 `schemaVersion`（恒为 1）与 `intelligence.version`（恒为 1）。扩展包在其中充当「**寻找、定位关键方法**」的智能模块：既可以用通用模式描述「什么样的类/方法像准入判断、阶段入口、回首页方法、完成回调」，也可以用 `bundleProfiles` 给出某个 App 已确认的精确方法行。

```jsonc
{
  "version": 1,
  "windowSeconds": 12,          // 4~30 秒，非法回退 12（从进程启动起算的生效窗口）
  "maxStageSkips": 8,           // 1~20，非法回退 8（阶段入口/窄路由跳过的总预算）
  "patterns": [
    {
      "id": "lf-stage-show-splash",          // 1~60，包内唯一
      "label": "展示/启动开屏流程入口",         // 1~80
      "role": "stageEntry",                  // 仅允许 adGate / stageEntry / homeTransition / completion
      "score": 93,                           // 10~100，非法回退 70
      "tokensAny": ["splash", "kaiping", "launchad", "openscreen"],
      "tokensAll": [],                       // ≤10 项；非空时每个 token 都必须命中
      "tokensNot": ["close", "dismiss", "skip"], // ≤20 项，任一 token 精确命中即拒绝
      "substringsAny": ["show", "present", "display"], // ≤30 项，2~40 字符，对 selector 小写子串匹配
      "returnChars": ["v"],                  // 白名单字符：v B c i s l q @ C I S L Q（≤12 项去重）
      "maxParams": 5                         // 用户参数个数（不含 self/_cmd），0~6，非法回退 2
    }
  ],
  "bundleProfiles": {
    // 只允许合法具体 bundleID（长度 1~200，字符集 [A-Za-z0-9.\-_]，严禁 "*"），最多 300 个
    "com.example.app": {
      // 以下数组均为紧凑行 [className, selector, isClassMethod(0/1), weight(30~100)]，每类 ≤80 行
      // 行长度 ≥3 即可（省略 weight 时默认 85）；weight 越界回退 85；按 isCM|class|sel 去重
      // 下面类名/方法名仅用于演示紧凑行格式，内置包并不包含此条目、也不伪造未验证路由：
      "stages":      [["DemoSplashCoordinator", "startLaunchFlowWithCompletion:", 0, 95]],
      "gates":       [["DemoAdConfig", "canShowLaunchAd", 0, 90]],
      "homes":       [["DemoAppRouter", "enterMainInterface", 0, 92]],
      "completions": [["DemoSplashDelegate", "splashAdDidClose:", 0, 80]],
      "classes":     ["DemoSplashCoordinator"]   // ≤120 个，2~200 字符、无空白，类名仅字母数字 _ .
    }
  }
}
```

白名单与校验细节（由 `FLEXingPackNormalizeLaunchFlowBlock` 实现）：

- `id` 1~60、`label` 1~80；`tokensAny`（≤30，1~30 字符）/ `tokensAll`（≤10）/ `tokensNot`（≤20）/ `substringsAny`（≤30，2~40 字符）全部去重转小写；**`tokensAny`、`tokensAll`、`substringsAny` 至少一项非空**，否则整条模式丢弃（`tokensNot` 不能单独作为条件）。
- `returnChars` 只允许 `v/B/c/i/s/l/q/@/C/I/S/L/Q`（保留大小写）；归一化后的模式固定输出 `id/label/role/score/tokensAny/tokensAll/tokensNot/substringsAny/returnChars/maxParams` 十个字段，未知字段被剔除。
- `bundleProfiles` 的类名只允许字母数字 `_ .`（2~200 字符），selector 额外允许 `:`（2~160 字符），均不含空白。当且仅当某 bundle 的 `stages`/`gates`/`homes`/`completions`/`classes` 至少一项非空时才保留该 bundle 条目；全部 profile 为空时归一化结果**省略 `bundleProfiles` 键**（原始内置包构建输出里写的是 `"bundleProfiles": {}`）。`patterns` 与 `bundleProfiles` 都为空时整个 `launchFlow` 归一化为空字典 `{}`。

**合并规则与运行时模型**（`FLEXingPackLaunchFlowForBundle` 返回）：

- 只合并对当前 App **生效的包**（总开关或 `bundleOverrides` 开启）；`bundleProfiles` 只取当前 `bundleID` 的原始键、`bundleID.lowercaseString` 与忽略大小写匹配键（**不支持 `*`**，按行 `weight` 取最大合并，见 `FLEXingPackBundleLookupKeys`）。结果同时放入 `_knowledgeForBundle:` 顶层 `result[@"launchFlow"]`（不在 `intelligence` 字典内），无内容时返回 `@{}`。
- **包内角色白名单 vs 原生内部执行角色**：包 `patterns` 的 `role` 白名单恒为 4 种（`adGate / stageEntry / homeTransition / completion`），第三方包不能提交 `sourceLoad`。但原生 `FLEXingLaunchFlowSkipper` 在运行期额外支持内部执行角色 **`sourceLoad`**（`@` 对象返回、用户参数 ≤4）：仅由 LFS 从本 App 精确 `bundleHints` 中 `action=0` 且值为 `nil`、具备强开屏上下文与加载/请求动词的条目映射产生，命中后跳过原实现、返回 `nil` 并复用 `stageEntry` 的首页推进状态机。同理，原生 `adGate` 候选还来自精确 hint 的 `ReturnValue(Boolean NO)` 与强开屏类的 BOOL `Skip`。
- **自研开屏类画像自动扩容**：`PackManager` 在读取 `bundleHints.c`（`hintClassTypes`）时，对本 App 精确键（排除 `*` 通配与他包）下 `t == 1` 的类并入 `launchClassSet`，使其进入 `launchClasses` 输出与 `StrongLaunchClassName` / `TerminatorClassLooksLaunch` 判定，解决自研开屏类（如 `NMLaunchAdViewManager`）不在静态 `knowledge.launchClasses` 里的问题。
- `windowSeconds` / `maxStageSkips` 在所有提供合法值的生效包中取**最大值**（初值默认 12 / 8，因此单包调小不会低于默认初值）。
- `patterns` 跨包按 `id` 合并取 `score` 更高者，按 `score` 降序、再按 `id` 升序排列。
- `stages`（来自 profile `stages`）/ `gates`（`gates`）/ `homes`（`homes`）/ `completions`（`completions`）把紧凑行展开为 `@{className, selector, isClassMethod, weight, source: "bundleProfile"}`，按 `isCM|class|sel` 合并取 `weight` 更高者，按 `weight` 降序、类名、selector 排序；`classes` 取当前 App profile `classes` 去重保序。
- `hasBundleProfile` 仅当当前 App 的 profile 至少贡献了一条有效 **`stages` 或 `gates`** 方法行时为 YES（只有 `homes`/`completions`/`classes` 不算，运行期键名为内部 `hasActionableBundleProfile` 的语义映射）。`FLEXingPackHasLaunchFlowProfileForBundle` 返回的就是这个 `hasBundleProfile`。
- 内置整合包只提供 9 条经过策展的通用 `patterns`，`bundleProfiles` 为空对象——**不伪造未验证的 App 精确首页路由**。

**匹配语义**（与 `tools/test_smartpacks.py` 的 Python 镜像逐条对齐）：

- 对**原始大小写 selector** 做 camelCase 分词（与 `FLEXingInferTokens` / `im.infer_tokens` 相同算法，连续大写缩写后接小写时拆边界，token 存小写集合）；非空条件字段之间是 **AND** 关系。
- `tokensAny` / `tokensAll` 对 token 集合匹配，仅在这两处做 `ad` ↔ `ads` 正向互通；`tokensNot` 做**精确 token 排除**（写 `ad` 不排除 `ads`）。`substringsAny` 对 `selLower` 做子串匹配；`returnChars` 非空时限定方法返回类型编码首字符（去 `r/n/...` 限定符后）；`userArgc <= maxParams`。
- 除模式匹配外，运行期还有独立硬过滤（见 §7.1）：`stageEntry` 额外拒绝含 `close/dismiss/skip/timer/countdown/tick/click/tap/delegate/callback/analytics/track/layout/observer` 的 selector 与 `_/init/dealloc` 前缀。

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

归一化成功返回的包结构固定包含 `format/id/version/title/summary/category/author/builtAt?/methodRules/networkRules/knowledge/intelligence?/jailbreak?/filterStats`；`filterStats = { skippedMethod, skippedNetwork }` 记录被安全过滤剔除的规则数，便于导入界面提示。`intelligence.launchFlow` 在 `FLEXingPackNormalizeIntelligenceBlock` 内单独走白名单归一化后写入 `out[@"launchFlow"]`；仅含 `launchFlow`（不含先验/模式/线索）的 `intelligence` 也能因 `version + launchFlow` 非空而通过归一化非空检查。`_computeTargetBundlesForPack` 会把 `launchFlow.bundleProfiles` 的 bundle 键计入目标 App 列表。

---

## 5. 入口、安装与启停语义

### 5.1 入口

- 管理 App「FLEXing」→ **导入导出** → 顶部 **智能扩展包**（与「订阅管理」并列）；URL 路由 `flexing://packs`。
- 在普通「从文件导入规则 / 剪贴板导入」里误选 `.fxpack` 或 `format = FLEXing.Pack/v1` 的 JSON，会自动识别并弹出扩展包安装预览，不会当成普通规则写入本地规则表。
- **内置整合包随插件 deb 一起安装，免手动导入文件**，且默认自动生效（三层保障）：
  1. **打包**：`Makefile` `before-package` 显式把 `FLEXingManager/Resources/SmartPacks/*.fxpack` 复制进 `FLEXingManager.app/SmartPacks/` 并强制校验恰好 1 个包（缺失直接让构建报错）；
  2. **装包即预置（`postinst`）**：dpkg 安装时把 `.fxpack` payload 拷到共享 Preferences（含 rootless/roothide 各候选目录，`chmod 0666` + `chown mobile:mobile`）；若尚无任何包索引文件则写入初始索引（`enabled: true`，版本写 `0.0.0-seeded`），目标 App 下次启动即可读取推理情报与画像，**连管理 App 都不用先打开**。已有索引时不改用户索引，交给下一层对齐；
  3. **管理 App 启动自动对齐（`FLEXingManagerAutoSyncBuiltInPacks`）**：后台静默比对 `builtInPacks` 与已安装版本——未安装则自动 `installPackData` 并开启；版本不同（含 `0.0.0-seeded` 占位版本）则升级刷新内置知识包，`installPackData` 会保留用户已有的 `enabled`（用户手动关掉后不会被重新打开）。整合包安装后自动卸载 `ad-intel-engine-cn`、`jailbreak-bypass-generic`、`jailbreak-bypass-abc` 三个旧拆分包。
- 管理端列表不再单列「内置精选扩展包」分区，也没有一键安装入口：内置整合包由上述预置/自动同步直接出现在「已安装的扩展包」并默认开启；页面只保留从文件 / 剪贴板导入外部包（`flexing://packs` 路由仍可用）。

### 5.2 启停语义（按是否带 `intelligence` 区分）

- **推理包（`intelligence` 非空，内置整合包即此类）**：安装即推荐开启。单独导入时按钮显示「安装并开启识别增强」（也可选「仅安装」）。开启后推理增强立即生效，**不自动 Hook 任何广告方法**；内置 2.5.1 整合包 0 静态规则、0 按 App 约束，知识（`xapp-*` 模式）按真实类/方法签名在所有已授权 App 中跨 App 复用。
- **纯规则包（不含 `intelligence`）**：新安装默认关闭（`enabled = NO`），需手动开启总开关。升级已有包时保留原总开关。
- **已安装扩展包 UI**：列表只保留包总开关，无详情子页、无按 App 生效开关、无越狱绑定页；切换总开关会清空历史 `bundleOverrides`。底层 `FLEXingPackManager` 仍兼容读取旧索引中的 `bundleOverrides` 以免升级后残留状态影响老包；`installedPackSummaries` 不再返回 `targetBundles` / `hasJailbreak` / `bundleOverrides` / `jailbreakBindings`，`targetBundlesForPackID:`、`setPackEnabled:forBundleID:packID:`、`clearBundleOverrideForPackID:bundleID:`、`bindJailbreakPackToBundles:`、`unbindJailbreakPackFromBundles:` 等按 App 写接口已删除。扩展包页与导入预览文案同步去掉「按 App 方法线索 / 涉及目标 App / 覆盖 N 个 App / 专属路径画像」，改为「方法线索来自 N 个 App 案例，全局复用」「知识全局通用：不绑定任何 App」「画像/线索覆盖的 App 案例（仅作参考来源，不按 App 绑定）」。
- **卸载**：只删本包归属规则与账本记录的网络规则 UUID。用户在规则列表手动删除的包内规则键记入账本 `removedMethodKeys`，重装/升级不复活。
- **跨进程热刷新**：Darwin 通知 `com.github.devnoname120.flexing.packschanged` 触发各进程清空推理模型 / 画像 / 先验缓存；`FLEXingLaunchFlowSkipper` 同时自监听同一 Darwin 通知（先确保 PackManager 已初始化以优先清缓存）并做幂等调和；单 App 偏好开关变化经 RuleInstaller 热重载调和。窗口结束后改包只记录 `launchflow.late` 或不武装，不为已启动进程强拆热路径以外的钩子。

### 5.3 生效矩阵

| 对象 | 需要包对该 App 生效 | 需要该 App 已授权注入 | 备注 | 是否自动写规则 |
| --- | --- | --- | --- | --- |
| 推理增强（ADS / 智能识别中心） | **否**（内置基线常驻；外部扩展包仍需生效） | 是 | — | **否**，用户确认后生成 |
| 画像类元素先验 / 开屏识别 / SDK 指纹 | **否**（内置基线常驻；外部扩展包仍需生效） | 是（对应功能运行时） | 依原功能门禁 | 否 |
| **启动流程级跳过（`launchFlow`）** | **否**（内置基线常驻；外部扩展包仍需生效） | **否**（可在只开「启动广告处理」的未准入进程路径运行；已准入 App 同样生效） | — | **否**（只临时装开屏窗口钩子，不落常驻规则） |
| 跨 App 通用知识模式（`xapp-*`） | **否**（内置基线常驻；外部包需总开关开启） | 是 | 按真实类/方法签名命中复用，不按 bundleId 约束 | **否**（只增强推理建议） |
| 外部包内越狱方法规则 | 是 | 是 | 2.5.1 内置包已无静态规则 | 按包总开关同步写入规则 `enabled` |
| 通用越狱模板 | 仅定义，不自动实例化 | 是 | 2.5.1 内置包不绑定任何 App | — |
| C 层路径隐藏 | 是（已安装且总开关开启） | 是 | 运行期原子表切换生效 | — |

> 其它常规对象的实际生效判定：`FLEXingIsBundleAdmittedForPatches(bundleID)` + 包对 App 实际生效（`bundleOverrides` 或总开关）。安全模式已于 2026-12-25 取消（见 §14 补丁 4/5），规则是否生效只由单 App 开关、总开关与逐条启停决定。启动流程级跳过有自己的独立门禁 `FLEXingLaunchFlowSkipperShouldEnableForBundle(bundleID)`（见下表）。

**「启动广告处理」开关矩阵**（底层配置键仍为 `AdSkipFallbackEnabled`，单 App override 用 `FLEXingGetAdSkipFallbackOverride`；管理端单 App 页行标题由「启动广告备用跳过」改为「启动广告处理」）：

| 优先级（从高到低） | 条件 | `ShouldEnableForBundle` 结果 |
| --- | --- | --- |
| 1（最高） | 用户对 `AdSkipFallbackEnabled` 显式 override 为 `NO` | **NO**，全部流程跳过逻辑停用；显式关闭同时停用备用点击与坐标记忆 |
| 2 | 当前 App 无生效 `launchFlow`（`hasLaunchFlow == NO`） | **NO** |
| 3 | 有精确 `bundleProfiles` 且贡献 `stages` 或 `gates`（`hasBundleProfile == YES`） | **YES**（默认开启，不要求用户手动开 `AdSkipFallbackEnabled`，也不伪造 admission） |
| 4（最低） | 只有通用 `launchFlow.patterns` | 跟随 `FLEXingIsAdSkipFallbackEnabledForBundle`（外部开屏词典已收录的 App 默认开，或用户在单 App 页手动开启） |

开启后的整体处理层次：**流程级直达（launchFlow，仅在冷启动窗口内）→ 现有 S0/S1/S2 与开屏 watcher / LAT → 备用跳过按钮点击与位置记忆**。`Tweak.xm` `%ctor` 早期分支判断 `FLEXingIsAdSkipFallbackEnabledForBundle || FLEXingLaunchFlowSkipperShouldEnableForBundle`，因此只有精确 profile 默认开启的 App 也能进入只开开屏处理的早期路径；`RuleInstaller` 未准入分支随后的 `_teardownAllModules` **不会**拆 `FLEXingLaunchFlowSkipper`（刻意未放进该清单），`uninstallAll` 则显式调用 `FLEXingLaunchFlowSkipperTeardown()`。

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

### 7.1 启动广告流程级跳过运行时（`Patches/FLEXingLaunchFlowSkipper.m`）

模块入口为 4 个 C 函数（声明于 `FLEXingLaunchFlowSkipper.h`，只编进 Tweak 编译集一次，管理 App 不编译）：

```c
BOOL FLEXingLaunchFlowSkipperShouldEnableForBundle(NSString * _Nullable bundleID);
void FLEXingLaunchFlowSkipperInstallForBundle(NSString * _Nullable bundleID); // 幂等调和入口
void FLEXingLaunchFlowSkipperTeardown(void);
NSDictionary<NSString *, id> *FLEXingLaunchFlowSkipperDiagnostics(void);
```

**候选方法来源与优先级**（按 priority 降序装钩，总钩子硬上限 **48**，含 2 个 UIKit 窄路由钩子）：

1. **精确 profile 行**（`flow[@"stages"]` / `flow[@"gates"]`）：priority = `300 + weight`，最高优先；方法仍需通过签名与 selector 黑名单校验才装。
2. **原生 `bundleHints` 多角色精确映射**（`FLEXingLFSAddHintCandidatesToPool`，上限 200 类 / 600 行 / 每类 60 行）：直接读取 `FLEXingPackIntelForBundle` 已按类归组的 `hintMethodsByClass` 字典（`PackManager` 已把 8 元组 `[cls, sel, isCM, action, vt, value, weight, source]` 归一化为含 `selector/isClassMethod/action/valueType/value/weight` 的字典，并按原始/小写/忽略大小写精确键 + `*` 合并），**不再要求命中通用 `stageEntry` 模式**；所有角色均要求运行时方法存在、强开屏上下文（`StrongLaunchClassName` 或 selector 含 `splash/kaiping/launchad/openscreenad/startad/flashscreen`，裸 `launch` 不算强上下文）并过对应角色真实 ABI 与 selector 黑名单：
   - `action=0 (ReturnValue)` 且 `vt=Boolean`、`value` 为 `"NO"/"0"` → `adGate`，priority = `265 + weight/3`（source `bundleHint.gateBoolNO`）；
   - `action=0` 且 `vt=Object/Null`、`value` 为 `nil`，且为加载/请求源头动词（非 getter 前缀 `get/is/has/can/should`）→ `sourceLoad`，priority = `255 + weight/2`（source `bundleHint.sourceNil`）；
   - `action=1 (Skip)`：void 阶段入口（score>0 或含源头动词）→ `stageEntry`，priority = `200 + MIN(score,60) + weight/4`（source `bundleHint.stage`）；若为 BOOL 返回且 `clsStrong`（精确开屏画像/强开屏类名）→ `adGate`，priority = `205 + weight/4`（source `bundleHint.gateSkip`）。
   - **回调绝不装钩**：`FLEXingLFSIsCallbackLikeSelector`（token 含 `did/will` 或含 `success/succeed/failed/failure/error/callback/handler`）只可能进入 delegate 完成回调查找表 `gLFSHintCompletionNames`（仅限 `clsStrong` 且含 `fail/error/close/end/finish/cancel/timeup` 且满足 `stageEntry` ABI、用户参数 ≤2 的回调），`FindCompletionSelector` 对表内名字 +60 分优先选用；`LoadSuccess`/`DidLoad` 等展示成功回调绝不作为结束信号调用。
   - 已验证 hint 类同时加入本次扫描的 `classNames` 集合。
3. **泛化模式扫描**：候选类集合 = `flow[@"classes"]` + `FLEXingPackLaunchClassesForBundle`（含精确 `hintClassTypes==1` 并入的自研开屏类，≤400 个已加载类）+ `objc_getClassList` 中类名（小写）含 `splash/kaiping/launchad/launch/startad/openad/appdelegate/scenedelegate/startup` 的非系统类；排序后最多扫描 **450** 个类（`kLFSMaxClassesScanned`），实例与元类方法各扫描最多 **2** 层非系统父类，先做轻量子串预筛（`stagePre` / `gatePre`；强开屏类 `clsStrong` 下额外放行 `loadad/showad/displayad/requestad/loaddata/loadvideo/showvideo` 与 `isadvalid`）再做签名解析与 camelCase 分词。priority = `score + (含 block 参数 ? 6 : 0) + (含 splash/kaiping/launchad ? 4 : 0)`（stage）或 `score`（gate），且类或 selector 需有开屏上下文（强开屏类名，或 selector 含 `splash/kaiping/launchad/startad/launch`）。所有 `stageEntry` 模式 `tokensNot` 统一包含 `success/fail/did/will` 等回调汇报排除词。

装钩时机为冷启动早期首次调和；动态库晚注册的类通过 **0.4 / 1.2 / 2.5 / 4.0 秒** 四次主线程延迟重试补装（每次确认窗口仍开、generation 未变且门禁仍开启）。

**签名与 ABI 安全规则**：

- 枚举方法只用 `class_copyMethodList` + `class_getSuperclass`（`FLEXingLFSFindMethod`），禁用 `class_getInstanceMethod` / `class_getClassMethod` / `isSubclassOfClass:` / `object_getIvar`；遇到系统类名前缀（`NS/UI/_UI/_NS/CA/WK/OS/Swift`）停止向上遍历。
- 返回值拒绝 float/double（`f/d`）、struct/union（`{`）、array（`[`）、未知 `?` 与空；`adGate` **只接受 `B/c`** 且用户参数 ≤2；`sourceLoad` **只接受 `@`** 且用户参数 ≤4；`stageEntry` 接受 `v` 或非浮点整型（`cCsSiIlLqQB`）且用户参数 ≤6（另受模式 `maxParams` 约束）；窄路由钩子要求 `v` 返回。参数类型只接受对象/Class/SEL/指针/字符指针（`@ # : * ^`）或整型，block 类型以 `@?` 前缀识别。
- IMP 块签名为 `(id self_, uintptr_t a1 ... a6)`（`_cmd` 由 libobjc trampoline 省略，与 LAT 一致），用 `FLEXingLFSIMPBox` 保存 `method_getImplementation` 并在 `FLEXingHookRegistryInstall` 返回后更新为 `prev`；放行时按精确用户参数个数 0..6 switch 分发到 `void` 或 `long` 函数指针，不强行调用错误参数个数的 IMP。`sourceLoad` 走整数槽位返回分支：跳过时 `StageShouldSkip` 返回真并返回 `0`（arm64 上 x0=0 即 `nil`），同时推进 completion/delegate/home；未跳过则调原 IMP 并按 `long` 透传返回值。
- **接收者上下文复核（`selfGate`）与互斥安装**：`adGate` 与 `stageEntry`/`sourceLoad` 在跳过前都先过 `FLEXingLFSReceiverPassesContextGate`——若 `meta[@"selfGate"]` 为真（继承自其它类的非 `ownerClass` 方法），要求接收者 `self_` 的类满足 `FLEXingLFSStrongLaunchObjectClass` 或方法名含 `splash/kaiping/launchad/openscreenad`，防止装在共同基类上的钩子误伤非开屏子类。LFS 装非 `route` 钩前检查 `FLEXingLaunchAdTerminatorHasInstalledMethod(m)`，已装则让位；`FLEXingLaunchFlowSkipperHasHookForMethod(m)`（窗口激活期内查 `gLFSActiveFlag` 与已装 `rec.method`）供 LAT 反向查询。
- 所有钩子经 `FLEXingHookRegistryInstall(m, ownerClass, sel, isCM, owner, imp)` 安装、`Restore` 卸载。`ownerClass` 取 `class_copyMethodList` 实际找到该方法的类（类方法为其 metaclass），保证继承方法登记键与还原键一致、不重复叠加；owner 字符串为 `"lfs:" + key`，key 为 `M|<类名>|<sel>` 或 `C|<类名>|<sel>`。
- **与 LAT S0 协同（不再盲叠）**：LFS 先于 `LaunchAdTerminator` 安装且拥有完整「completion block → delegate 完成回调 → homeTransition」推进状态机。LAT 的 S0 kind 3/4（直接跳过入口但不调前序 IMP 的类型）若发现目标 `Method` 已被 LFS 挂钩则**让位不装**（记入 `gLATDeferredFlowKeys` 与诊断 `s0DeferredToFlow`，不进入 pending 重试，也不计入 `gLATS0Installed`），避免 S0 架空 LFS 首页推进或因缺 delegate fail selector 只拦截不推进导致卡启动页；未被 LFS 覆盖的入口仍由 LAT 正常按 S0 处理。

**状态推进时序**（跳过动作与推进全部收敛到主线程；热路径首闸为原子变量 `gLFSActiveFlag`）：

```text
adGate 命中（B/c 返回）→ 窗口内直接返回 NO，走宿主原生「无广告」分支，不消耗 stageSkips 预算（每方法 ≤200 次）
sourceLoad 命中 → 与 stageEntry 同样走窗口/预算检查并扣 1 次 stageSkips → 不调原实现、IMP 返回 nil
stageEntry / sourceLoad / 窄路由命中 → 锁内检查窗口与 stageSkips < maxStageSkips 并扣 1 次预算 → 不调原实现
    ├─ 同步收集：@? 参数 [block copy]（最多 2 个）、普通 @ 参数对象（最多 4 个）、weakSelf
    └─ dispatch_async 主队列进入 Step1（先查 generation、快照非空、elapsed ≤ window + 1.5s）：
         Step1.1 调用最多 2 个「安全 completion block」：签名校验只接受 void 返回、0 参或 1 参
                 （整型传 0，对象传 nil）；block 结构指针按 ABI flags 解析并在调用前已 copy 同步拷栈。
         Step1.2 再查一次 FLEXingLFSHomeAlreadyVisible（已修正：忽略 hidden 或 alpha<0.01 的窗口，
                 且当顶层 modal 非 root 自身、是开屏/启动广告类时判「仍在广告页」，避免「普通 root + 顶层开屏 modal」误判为已进首页）：
                 若可见 root 与顶层 modal 均非强开屏类（说明 block 已同步把宿主推进首页）→ 累加 alreadyHomeChecks，跳过 delegate；
                 否则在参数对象与 weakSelf 的 delegate/adDelegate/splashDelegate（getter 校验 @ 返回 + @try）
                 候选里找最匹配的 completion selector（void、0~2 个纯对象参数），最多调用 1 个：
                 0 参直调；1 参 fail/error 传 NSError 否则 nil；2 参传 nil 与按需 NSError。
                 同一 receiver+selector 0.35s 去重，总回调次数 < max(4, maxStageSkips*2)。
         Step1.3 延迟 0.12s 进入 HomeStep：再查 generation、override=NO 与首页可见；
                 仍未到首页时在 [weakSelf, 参数 delegate, AppDelegate, 首个非 FLEX window rootVC] 中找 homeTransition
                 （先精确 homes 类链匹配 + 0 参 void，再通用模式严格 0 参 void，排除 _/set/view/layout 前缀），
                 每 receiver+selector 10s 去重、全局 home 调用上限 4，每次推进最多调用 1 个后立即返回。
```

- **顺序多套广告衔接**：刻意**不使用全局 `advancing` 互斥锁**阻塞第二套广告；只要 `maxStageSkips` 预算未耗尽，后续阶段入口仍可继续跳过，靠预算、回调 0.35s 去重、home 10s 去重和全局 4 次上限收敛，不会无限循环推路由。
- **首页已可见判定**：遍历非 `FLEX` 前缀的 `UIWindow`，只要某个窗口 `rootViewController` 非空且沿 `presentedViewController` 链（≤8 层）的顶层 VC 与 root 均**不是**强开屏广告类（类链命中 `flowClasses`、`FLEXingPackIsLaunchClass` 或强 token `splash/kaiping/launchad/startupad/startad/openscreenad/openad/flashscreen/welcomead/spad`，排除 `FLEX/UI/_UI/NS/_NS` 前缀），即认为宿主已到首页。
- **窄门禁 UIKit 路由钩子**（占用总钩子数与 `stageSkips` 预算）：
  - `UIViewController -presentViewController:animated:completion:`：要求当前在主线程、`viewController` 为强开屏广告类对象才跳过 present；把 `completion`（第 3 个用户参数，`slots[2]`）copy 后与 target 一起交给推进器。
  - `UIWindow -setRootViewController:`：仅当当前 `curRoot` 非空、非 `target` 本身、非强开屏类、且类名小写**不含 `launch`**（避免卡在 LaunchScreen 占位页导致无法进首页）时拦截覆盖并推进；`curRoot` 为 nil 时不拦，让宿主正常建立初始界面。

**窗口结束与配置调和**：

- `InstallForBundle` 为调和入口：配置签名 `bundleID|windowSeconds|maxStageSkips|flow.description.hash` 不变且窗口开着时直接幂等返回；门禁关闭或参数变化时按需卸载或重建。距进程启动已超过 `windowSeconds` 才尝试武装时记 `launchflow.late` 并不武装。
- 窗口到达 `windowSeconds` 后，主线程定时器把 `gLFSActiveFlag` 原子置 0（`gLFSWindowOpen = NO`），已装钩子走 `prev` 快速放行，避免在窗口刚结束瞬间并发拆钩引发 IMP 竞争。
- 原「上次未稳定本次自动冷却一次」状态机（`launchflow.plist` / `gLFSCooldown` / `launchflow.downgrade`）已于 2026-12-25 取消，不再持久化任何冷却状态。

**诊断字段与 trace 事件**：`FLEXingAdDiagnostics` 报告新增 `launchFlowSkipper` 字典（JSON 安全处理），包含 `enabled, bundleID, windowSeconds, hookCount, hooks(最多60个label), hintHooks, hintCompletionNames, stageSkips, maxStageSkips, gateBlocks, routeIntercepts, blockCallbacks, delegateCallbacks, homeCalls, alreadyHomeChecks, callbackSuppressed, log(最近32条)`（`LaunchAdTerminator` 诊断另含 `s0DeferredToFlow` 统计让位给 LFS 的 S0 入口数，以及 `timerFinishCalls` 统计 S2T 调用次数）。trace 事件包括 `launchflow.stage.skip`、`launchflow.callback.delegate`、`launchflow.home.direct`、`launchflow.ready`、`launchflow.retry.summary`、`launchflow.window.end`、`launchflow.late`、`launchflow.stop`。排查时重点看：`gateBlocks` 是否增长、`stageSkips` 是否耗尽、`alreadyHomeChecks`（宿主已自行进首页）与 `homeCalls`/`delegateCallbacks` 是否衔接。

### 7.2 「广告不可见但后台卡开屏计时」根治（LAT S1/S2T 与 Scout 让路闭环）

**典型现场根因**（以美图秀秀分析包为样本还原，机制全部通用、无任何 `MTB`/`meitu` 硬编码类名）：

1. 宿主主窗口里首页 VC 已加载，但上面盖着一个独立普通 `UIWindow`（`accessibilityIdentifier = "splashWindow"`），rootVC 类名（如 `MTBPortraitViewController`）不含 `splash`，导致 `FLEXingScoutSplashAnchorView()` 找不到锚点返回 nil。
2. 规则只把窗口内的开屏广告 View（如 `MTBSplashAdView`）`hidden = YES`；外层 `splashWindow`、容器 VC 与计时状态机都还在跑，且计时用的是 **GCD `dispatch_source_t`**（`timerSource` 属性）而非 `NSTimer`——S2 只 hook `NSTimer` 工厂所以捕获数为 0。
3. 真正的开屏控制者 `MTBSplashAdManager` 是 `UIResponder` 但**不在 responder chain 上**；S1 旧 `OwnersForAnchor` 只沿 responder chain 找，且 `ScoreEndSelector` 的 `bad` 词表含 `click`，把原生跳过入口 `skipSplashButtonClicked:` 与 Manager 的 `closeBtnClick:` 全部判 0 分；`destroySplashWindow` / `resetWindow:animated:` 也不满足旧 endWord 与纯 `@` 参数限制。
4. Scout 让路三宗罪：调完 `FinishSplash`（甚至 `anchor == nil` 根本没调）后**无条件 `MarkLaunchSkipFired()`**、`ValidatePendingSkip` 硬编码 `return YES` 让 watcher 提前收尾 disarm；`gFLEXingTerminatorAttempts` 全进程从不重置（上限 4 次用完即永久不再触发 S1/S2）。
5. ADS 自产「自毁式 Skip」毒规则雪上加霜：全局探索曾把倒计时结束方法本身（如 `countdownFinish`）、失败回调（`adView:didFailLoadingWithError:`）、`notiFailToDisplayAdWithError:` 等生成无条件 `Skip` 规则落盘，等于把原生关窗出口自己也掐断了。

**四层原生修复（不含任何 App 专用类名）**：

- **A. LAT 自找会话锚点与真实遮挡判定**：
  - `FLEXingLATCollectLaunchSessionWindows`：遍历主线程窗口，筛选全屏（≥70% 屏幕尺寸）非系统浮层/FLEX 窗口，识别窗口 `accessibilityIdentifier`（含 `splash/kaiping/launchwindow`）、窗口类/rootVC/topVC 开屏特征，或树内存在开屏类子视图（**包含 hidden 子视图**，每窗预算 320 节点），解决「广告 View 已被规则藏掉后找不到会话」的问题。
  - `FLEXingLATFindSessionAnchorView()`：`FinishSplash` 收到 `anchor == nil` 或 `!anchor.window` 时自动补齐会话锚点。
  - `FLEXingLATDiscoverSessionManagers`：对开屏种子对象安全调用 `splashManager` / `splashAdManager` / `adManager` / `manager`（`manager` 仅限类名含 splash 的种子）0 参 `@` getter，并收集非 View 且像开屏的 delegate 对象（如 `MTBMediaAdView.delegate` getter 返回的 Manager）。`FLEXingLATOwnersForAnchor` 改为 `NSMutableOrderedSet` 优先级排序：开屏 View → View 的非 View delegate / 发现的 Manager → responder chain owners → AppDelegate。
  - `FLEXingLaunchAdTerminatorHasVisibleLaunchObstruction()`：主线程检查可见非系统浮层窗口，要求 rootVC 非空、满足窗口/rootVC 开屏特征或存在可见且 ≥70% 窗口大小的开屏子视图，**并确认该窗口确实盖在其它窗口之上**（`windowLevel > normal + 0.5` 或 `isKeyWindow` 或同层 `subviews` 顺序位于其它可见窗口之后），避免把已沉到主窗口下方的常驻 `splashWindow` 误判为遮挡。
- **B. S1 多候选多轮换招 + S2T 直调计时到点方法（13:56 实测后二次修正顺序与打分）**：
  - `ScoreEndSelector`：`bad` 词表去掉 `click/tap/touch`（仅在含 `skip/close/dismiss` 时放行），新增 `set` 前缀拒绝与 `inappmessage/feedback/notifydelegate/delay/playfinished` 噪声；AppDelegate 的 `on*` 方法（如 `onAdClose:`）直接判 0 分（直接调 AppDelegate 回调只改宿主标记、不销毁 Manager 的窗口，反而可能让 App 误判已关），AppDelegate `closeSkip` 基础分降为 18。`resetWindow`（`ownerLooksLaunch && !isAppDelegate`）**在 `bad` 词表（含 `animat`，会误伤 `resetWindow:animated:` 的 `animated`）之前提前判 31 分**，排在泛 `close/skip`（24~28）与 `destroy`（14）之前；实测 `MTBSplashAdManager` 方法表 S1 首轮候选为 `removeSplashDelayViewAndResetWindow:...`（31）/ `resetWindow:animated:`（31，2 秒冷却换招即命中）。
  - `FLEXingLATInvokeTypedVoid`：精确 cast `objc_msgSend` 支持 0~2 个用户参数，类型收 `@`（传 nil 或 adObject）、`B/c`（传 `NO`），`FLEXingLATArgIsBlock` 排除 `@?` block 参数，`resetWindow:animated:`（`v24@0:8B16B20`）经核实用户参数为 `B,B`（传 `NO,NO`）安全调用。
  - `FLEXingLATInvokeEndMethods`：每轮最多处理 3 个 owner；`gLATS1TriedMap` 实现按 `(owner, selector)` **2.0 秒冷却**且未试过的候选优先；`HasEndedObject` 仅在 owner 首次由 S1 接管时让路一次；S1 不再写 `NoteEndedObject`。`FinishSplash` 顺序改为 **S2 → S2T（无条件执行）→ S1**，`outLayer` 用实际非零层拼成 `S2`/`S2T`/`S1` 组合。
  - **S2T（`FLEXingLATInvokeTimerFinishMethods`）**：针对 GCD timer 不触发 `NSTimer` hook 的盲区，不强杀 timer（避免冻结状态机），在强开屏类非 AppDelegate 的 owner 上找 `void`、0 参或 1 个 `B/c` 参数（传 `NO`）的方法，子串白名单 `firesplash / countdownfinish / countdowntimeup / timerfinish / timertimeup / durationtimeup / timerdidend / ontimeup`，排除 `start/init/stop/invalidate/cancel/pause/reset/schedule`；用 `__timer__` key 做 **1.2s 冷却**、每轮最多调 1 个（如命中 `fireSplashDurationTimer` 直接走原生计时到点收尾链），trace `launchterm.s2t.fire`。旧版「S1 先于 S2T 且 `(ended == 0)` 才执行 S2T、S2T 冷却 4.0s」已证实会把 S2T 饿死（S1 每轮 `ended` 都是 1~3 导致 S2T 12/12 轮被跳过）。
- **C. Scout 让路闭环与预算治理（`FLEXingGlobalAdScoutController.m`）**：
  - `FLEXingScoutYieldToRuleHandledLaunchAd` 改为返回 `BOOL`：先查 `HasVisibleLaunchObstruction()`，**遮挡真的消失**才 `ResetPendingCycle` + `MarkLaunchSkipFired`（trace `adskip.rule.gone`）并返回 YES；仍遮挡且未超预算（`kFLEXingMaxRuleHandledAttempts = 12`）时按 **0.45s 节流**调 `FinishSplash`（即使 anchor 为 nil 也调，由 LAT 自找锚点），记 trace `adskip.rule.retry`，置 `gFLEXingRuleHandledYielding = YES`、`ResetPendingCycle()`（清 pending 但**不置 fired**）后返回 NO。
  - `ValidatePendingSkip` 两个分支改为 `BOOL cleared = ...; if (cleared) return YES; if (gFLEXingRuleHandledYielding) return NO;`；`TrySkipVisibleLaunchAd` 在 `ValidatePendingSkip` 后若 `gFLEXingRuleHandledYielding` 为真也返回 NO（专项收尾期间安静等待，不叠加点击/OCR 干扰状态机）。
  - `TryLearnedSkipTap` 与 `TrySkipHookedViewNow` 的让路条件改为 `RuleHasHandledLaunchAd() && (gFLEXingRuleHandledYielding || !HasVisibleLaunchObstruction())`：12 次预算（约覆盖 5.4s 专项收尾窗口）耗尽且仍遮挡时记 `adskip.rule.exhausted`、清 `Yielding` 返回 NO，**自动交回普通点击 / OCR / 关闭通道兜底**。
  - 每次冷启动武装（`gFLEXingLaunchSkipArmed = YES`）与事件钩子重武装（`gFLEXingLaunchSkipFired = NO`）均重置 `gFLEXingTerminatorAttempts = 0`、`gFLEXingRuleHandledAttempts = 0`、`gFLEXingRuleHandledYielding = NO`（武装处还重置 `LastAt`），修掉 `gFLEXingTerminatorAttempts` 全进程只累计不重置导致后续启动再也不触发 S1/S2 的问题。
- **D. 自毁式毒规则双端治理（增量拦截 + 存量自动中和，13:56 实测扩展口径）**：
  - **增量（不产生新毒规则）**：`FLEXingAdIntelligenceEngine.m` 在公共尾部对 `matchedHint == nil && action == Skip` 调 `SelectorIsExitCriticalCallback || SelectorIsSetterName` 拦截（精确 hint 豁免），并在模式匹配循环中对 setter 跳过 `skipVoid` 策略；`inference_mirror.py` 同步。注意**不做**「所有回调一律禁泛化 Skip」的一刀切——离线 LOO 回测证明那会误杀信息流 delegate 数据分发拦截正例与词序 `loadFail` 正例；当前窄谓词对 clean GT **0 交集**，LOO 指标保持 44/53（83.0%）、28/32（87.5%）、44/44（100%）、88/88（100%）。
  - **存量（用户无需手动删历史规则）**：`FLEXingUnitEngine.m` 的 `installRule:` 在 `layer != L1` 检查之后新增门禁——若 `rule.action == Skip && !rule.hasConditions && rule.source == Local && [rule.note hasPrefix:@"[全局广告探索]"]` 且命中上述自毁回调或 setter 谓词，则设置 `rule.installStatus = @"已安全停用：自动规则跳过了开屏/倒计时状态回调或 setter 方法，会导致广告不可见但后台卡计时（已拦截安装）"` 并返回 `FLEXingUnitInstallResultDisabled`。只精准中和 ADS 自动落盘的无条件自毁 Skip（在 13:56 分析包的 415 条存量规则模拟中精准拦截 **26 条**：22 个 setter Skip（如 `setIsShowPopviewAd:`、`setAdLoaded:`）+ 4 个自毁回调 Skip（含 `adView:didFinishLoadingUsingCache:`），完整保留 `setInterstitialPreLoad:` 等 action=2 参数改写与正常第三方 `loadAd`/`showSplash` 拦截）。
- **E. 规则级开屏收尾监视器（关键补充：不依赖 `AdSkipFallbackEnabled` 开关）**：
  - **为什么 Scout/LAT 让路在美图真机上根本没运行**：`FLEXingStartLaunchSkipWatcher` 以 `FLEXingIsAdSkipFallbackEnabledForBundle(bundleID)` 为武装前提，而美图不在外部开屏情报词典中（13:56 包 `externalIntel.splashEntries = []`、`bundleSplashEntries = 0`），「启动广告处理」默认关闭，导致 Scout watcher 与 LAT 让路整条链从未启动。此外 ADS 新生成的 `adView:didFinishLoadingUsingCache:`（Skip）与 `setIsShowPopviewAd:`（Skip）直接切断了 Manager 从「缓存加载完成」走向 `splashAdViewDisplay` 的必经链，使 `MTBSplashAdView` 高度为 0、`splashWindow` 与 logo 常驻卡计时。
  - **触发方式**：`FLEXingLaunchAdTerminatorNotifyLaunchRuleTouched(rule.className)` 在两处直接唤醒——① `UnitEngine installRule:` 中每条通过门禁的 L1 规则安装时（`RuleInstaller` 先调 `Teardown` 再 `installRules:`，唤醒顺序在 `Teardown` 之后）；② `MarkViewHiddenByRule:` 判定为开屏视图被规则隐藏时。类名过滤只放行开屏相关类（`ClassLooksLaunch` 或含 `splash/kaiping/launchad`），普通信息流 L1 规则不会启动监视器。
  - **节拍与行为**：主线程 0.4s 节拍的 `NSTimer`（`NSRunLoopCommonModes`）最长运行 **14 秒**硬上限自动停止（或见过遮挡消失后持续 1.2s 无遮挡、或从未见遮挡满 10s 自动停止）。只要 `FLEXingLATFindObstructionWindow()` 仍返回开屏遮挡窗口，就按 **0.55s 节流**调 `FLEXingLaunchAdTerminatorFinishSplash`（trace `launchterm.ruleexit.run`）。
  - **多轮推不掉的原生强收尾**：连续 **4 个 tick（约 1.6s）**遮挡仍在且距上次强收尾 ≥2.5s 时调 `FLEXingLATForceTeardownObstructionWindow(obsWin)`：通过锚点 owner 与单例 Manager（含全局候选 Manager 类的 0 参 `share*/default*` 单例 getter 发现，兼容历史拼写差异）对 Manager 核签名依次调用 `resetWindow:animated:`（传 `NO,NO`）、`fireSplashDurationTimer`，再经 `splashDelegate` getter 调宿主 delegate 的 `onAdClose:`（传 `nil`），再调 `destroySplashWindow`、AppDelegate `handleLaunchSplashDidFinish`，最后 **`obsWin.hidden = YES`** 强制隐藏外层遮挡窗口露出主窗口首页（不销毁对象、不改 alpha，下次冷启动可正常重建），trace `launchterm.ruleexit.force`、诊断计数 `ruleExitEscalations`（另有 `ruleExitRuns`）。遮挡消失后打 `launchterm.ruleexit.done` 并停止监视器。
  - **清理保证**：`FLEXingLaunchAdTerminatorTeardown` 末尾调用 `FLEXingLATStopRuleExitMonitor()` invalidate 定时器并复位状态，因此关闭规则、`RuleInstaller` 重装时的 `Teardown` 都会立即终止监视器。LAT 同时保留全仓静态检查（无 `Class.class`、无 `method_getDeclaringClass`、无漏写方括号、所有 `FLEXingLAT*` 函数与 `gLAT*` 全局变量先声明后使用）。

---

## 8. 构建产物、清洗与实测数据（v2.5.1）

### 8.1 唯一产物

构建产物**全盘只有 1 个 `.fxpack`**：

- `Packs/flexing-smart-pack-cn.fxpack`：供直接分发/手动导入；`Packs/` 下除它之外只有构建统计清单 `build-manifest.json`，**不再生成任何其它 `.fxpack`**（旧版 `measured-ad-rules-cn`、`flex3-ad-patches-cn` 已不再输出）。
- `FLEXingManager/Resources/SmartPacks/flexing-smart-pack-cn.fxpack`：与上面那份**字节完全一致**，由 Theos `RESOURCE_DIRS` 及 `Makefile` `before-package` 显式复制双重保障落到 `FLEXingManager.app/SmartPacks/` 供 `builtInPacks` 自动发现（不是打进 `FLEXing.dylib` 二进制内部，而是随同一个 deb 里的管理 App 分发，装完自动预置/自动安装到共享目录供注入侧读取）。

实测导出规则与 Flex3 `patches.plist` 只在构建脚本内存中清洗后用于提炼 `intelligence`（先验、模式、方法线索）与画像，不单独输出规则包文件。

### 8.2 内置整合包内容（v2.5.1，`builtAt = 2026-12-27T00:00:00Z`）

| 项目 | 数值 |
| --- | --- |
| 格式 / 版本 | `FLEXing.Pack/v1` / `2.5.1`（标题「FLEXing 智能增强包（跨 App 通用知识 + 启动流程跳过 + 越狱检测复用）」，category `mixed`） |
| 体积 | gzip **39,951 B** / raw JSON **218,408 B**（`bundleHints` 保留真实大小写键，含 16 个含大写字母的 App bundleID） |
| `intelligence.selectorPriors` | **580** 条（关闭/退出类动作不再入先验；新逆向语料仅对已有先验做支持度佐证，不改动作/分值） |
| `intelligence.launchFlow` | **9** 条通用 `patterns`（`adGate` 3、`stageEntry` 4、`homeTransition` 1、`completion` 1，score 降序/id 升序；window 12s、maxStageSkips 8）；`bundleProfiles: {}`（归一化后键省略，`launchFlowProfiles = 0`） |
| `intelligence.methodPatterns` | **27** 条 = 19 条策展模式 + **8 条 `xapp-*` 跨 App 通用知识**（5 条 `xapp-jb-*` 越狱检测形态抽象 + 3 条 `xapp-ad-*` 逆向语料广告控制点模式，`tokensAll` 整词匹配、与策展模式去重、分数 ≥80）；实际使用 8 种策略：`skipVoid`、`returnBoolNo`、`returnNilObject`、`returnEmptyDict`、`returnZero`、`emptyArrayOrFilter`、`setBoolArgSafe`、`skipAdInsertion` |
| `intelligence.bundleHints` | **90** 个 App、**1,483** 条方法线索（关闭/退出类线索已剔除）、**553** 条类类型图（`c`） |
| `knowledge.adClasses` | **727** 个类 / **138** 个 App |
| `knowledge.launchClasses` | **372** 个类 / **113** 个 App |
| `knowledge.adSDKs` | **7** 组：`reverse.abu`(6 前缀/12 类)、`reverse.baidu`(1/20)、`reverse.csj`(1/42)、`reverse.gdt`(1/81)、`reverse.ksad`(2/8)、`reverse.mediation`(0/37，仅精确类)、`reverse.mtg`(1/9) |
| `knowledge.adPrefixes` | 0（字段缺省，见 §14） |
| `methodRules` | **0** 条（不再物化 ABC 26 条农行静态规则；越狱检测已抽象为 `xapp-jb-*` 通用模式） |
| `networkRules` | **0** 条 |
| `jailbreak` | `methodTemplates` **2** 条通用越狱模板定义（`bundleIdentifier = "$target"`，**不设 `autoBundles`、不自动实例化**）；`paths` 21 条通用 C 路径；`profiles: {}`（无按 App 专属越狱画像）；`notes` 4 条说明 |
| 广告 SDK 的 `frameworkHints` | 全部为空（解析/合并链路已支持，当前构建未生成数据） |

> 关键约束：内置整合包 `methodRules` / `networkRules` / `jailbreak.profiles` 全部为空，且无任何按 App 约束；8 条 `xapp-*` 知识模式不携带 bundle 字段或农行包名，走现有 `methodPatterns` 全局匹配通道，在任意 App 上按真实类/方法签名命中复用；测试对此做硬断言，并含普通业务方法误伤门禁、全量逆向语料 0 误伤门禁与「关闭/退出类动作不得生成建议」门禁。

### 8.3 构建期清洗规则（v2.1 加强）

- **bundle 规范化**：`hint_bundle_of()` 统一 `strip().lower()`，`bs_valid_hint_bundle()` 只接受小写合法 bundle（修复 `Com.mengchong.richanng` 这类大小写混写导致的线索挂空）；测试断言内置包所有 `bundleHints` 键为全小写（`*` 除外）。
- **selector 噪声清洗**：线索与先验都会过 `normalize_intel_rule` / 硬黑名单：生命周期（`application*/viewdid*/viewwill*/awake/encode/dealloc/...`）、通知（`notification*/addObserver/removeObserver/postNotification`）、旋转/方向（`autorotate/interfaceorientation/orientation`）、状态栏（`statusbar/prefersstatusbar`）、WebView（`webview/setWebView`）、前后台切换（`enterbackground/enterforeground/becomeactive/resignactive`）、内存警告、键盘、终止/退出语义（`terminate` 等）、关闭/退出类动作（`is_close_or_exit_action`：`adClose`/`closeAd`/`dismissAd`/`splashAdClosed:`/`handleSkipVideo`/`removeAdView` 等整词识别，getter 与倒计时结束动作除外）、`.` 开头方法（如 `.cxx_destruct`）、`fontSize`/`decrypt` 前缀、视觉/存取样板属性（`backgroundColor`、`delegate`、`setFontSize:` 等），以及生命周期/VIP/支付/静音/埋点/账号类 selector。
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

当前实测（全部作为硬断言通过，测试输出：**通过 30,699 项断言，失败 0 项**）：

| 指标 | 结果 | 测试阈值 |
| --- | --- | --- |
| 未见 App 泛化：ADS 预筛类 clean GT 方法召回 | **44 / 53 = 83.0%** | ≥ 75% |
| 未见 App 泛化：用途桶去重后关键类覆盖 | **28 / 32 = 87.5%** | ≥ 80% |
| 推理候选与线索参考动作兼容率 | **44 / 44 = 100.0%** | ≥ 80% |
| 开启本 App `bundleHints` 后 clean GT 召回 | **88 / 88 = 100.0%** | ≥ 98% |
| 负样本误报（约 41 个非广告/VIP/支付/埋点/静音/关闭广告/生命周期 selector × 3 个宿主类） | **0 误报** | = 0 |
| 全量 1,464 条 `bundleHints` 在真实来源 typeEncoding 下被引擎采纳 | **1,464 / 1,464 = 100%** | 100% 且 > 1,000 |

v2.1 新增单测段落覆盖：

1. 硬黑名单：11 个噪声方法（`shouldAutorotate`、`supportedInterfaceOrientations`、`applicationWillTerminateNotification:`、`sendLossNotificationWithInfo:`、`addNotification`、`webViewDidFinishLoad:`、`prefersStatusBarHidden`、`setWebView:`、`setOrientation:`、`splashAdApplicationWillEnterBackground:`、`setPreferredOrientation:`）必须拦截；`loadAd:`、`showSplashAd`、`loadBannerAdWithSize:`、`insertAdItems:atIndex:` 不得误伤；
2. 内置包线索体检：不得残留 `notification/autorotate/interfaceorientation/statusbar/memorywarning/webview/terminate/orientation` 语义；`bundleHints` 键必须小写；`hint_bundle_of` 大小写规范化正确；
3. `tokensNot`：未命中排除词命中模式，命中排除词整条拒绝；
4. 结构证据：父类继承画像、ivar/签名引用已知广告类均使泛化候选置信度严格升高；
5. 全参数扫描：广告模型作为第 2 个参数（`updateWithContext:payload:`）被识别为注入点且依据包含该类名；
6. 反馈闭环：有效 +4 且写入依据；疑似无效 -18 后低分泛化候选被丢弃；仅旁证 +2 分档正确；
7. 源码接线断言：引擎包含 `pat[@"tokensNot"]`、结构证据、反馈、镜像过滤；PackManager 解析 `tokensNot`；镜像包含 v2.1 门禁 / 反馈 / `tokensNot` / `referencedClasses` 对齐。

v2.2 新增 `launchFlow` 测试段落覆盖：

1. Schema 白名单：版本、`windowSeconds` 4~30、`maxStageSkips` 1~20、四种 role 白名单、字段集合、`returnChars` 合法字符、`maxParams` 0~6、`score` 10~100、模式非空且 id 唯一、bundleProfiles 非 `*` 合法 bundle 与紧凑行权重范围；整合包 `version == "2.5.1"`、`launchFlow.patterns` 覆盖全部 4 种 role、`bundleProfiles` 为空对象、`build-manifest.json` 的 `launchFlowPatterns`/`launchFlowProfiles`/`intel_launch_flow_patterns` 与包一致。
2. 归一化与合并镜像（`normalize_launch_flow` / `merge_launch_flow`）：越界参数回退默认、非法 role/空条件/重复 id 丢弃、非法字符/权重回退与去重、禁止 `*` profile、全空块归一化为 `{}`、`homes/classes` 不触发 `hasBundleProfile`、多包 window 取合法最大值且 pattern/method 取高分高权重。
3. 四角色匹配正反例：camelCase 分词（`canShowSplashAd`、`shouldShowLaunchAd`、`showSplashAd`、`showKaiPingAd`、`startLaunchAd`、`loadAndShowAd`、`enterMain`、`splashAdDidClose:` 等）命中对应角色；`closeSplashAd`、`dismissSplashAd`、`tapSkipAd`、倒计时/点击/埋点、`interstitial/banner/reward` 准入、带参或非 `v` 返回的 home、带 `ad` token 的 home 一律不命中；验证 `ad/ads` 只在 `tokensAny/tokensAll` 互通、`tokensNot` 精确排除。
4. 开关优先级矩阵：override=NO 最高优先、精确 `stages/gates` profile 默认开启（不依赖 `AdSkipFallbackEnabled`）、仅通用模式跟随 `AdSkipFallbackEnabled`。
5. 源码接线与静态检查：PackManager/`.h` 新 C 接口与统计字段、`LaunchFlowSkipper` 全部经 HookRegistry 与 `class_copyMethodList`（不含 `class_getInstanceMethod(` 等危险 API，去注释后检查）、对 `selName` 原始大小写分词（防回归为 `selLower`）、`Tweak.xm` / `RuleInstaller` / `AdDiagnostics` / `AppSettingsViewController` 接线、`LaunchFlowSkipper.m` 只在 TWEAK 编译集 1 次且不进 `FLEXingManager_FILES`，并把 `LaunchFlowSkipper.h/.m`、`FLEXingAdDiagnostics.m`、`AppSettingsViewController.m` 纳入括号/嵌套消息/泛型/import 静态检查。

v2.3.1 新增启动原生优化镜像与源码接线断言：

- `lfs_classify_hint_row` Python 镜像逐角色验证 bool NO/YES/超参 gate、nil `sourceLoad` 与 getter 拒绝、`UserSessionManager loadSession` 无开屏上下文拒绝 vs 开屏上下文命中、block 参数 `stageEntry`、BOOL Skip 映射 `gateSkip` 的 `clsStrong` 要求、无动词无模式保守拒绝；6 种回调形态决策与非开屏类 fail 回调不入 `completion` 表。
- 新模式打分：`loadAd` / `showVideoAd` / `loadAdData` = 80、`isAdValid` = 85、`splashAdSuccessPresentScreen:` / `splashAdDidLoad:` = 0；真实内置包 UC `KSSplashAdView loadAdData` 线索抽样映射正确。
- `launchClasses` 只融合本 App 精确 `c==1`（合成 `synth_pack` 验证不受 `*` 通配、他包与 LOO `exclude_self_hints` 污染）；`merge_launch_flow` 与 `PackManager` 的 `bundleProfiles` 大小写回退一致。
- 源码接线断言覆盖 `FLEXingPackBundleLookupKeys` 与 `exactHintKey`、`FLEXingLFSAddHintCandidatesToPool` / `sourceLoad` / `FLEXingLFSIsCallbackLikeSelector` / `FLEXingLFSReceiverPassesContextGate` / `FLEXingLFSGateShouldSkip(meta, self_)` / `FLEXingLaunchAdTerminatorHasInstalledMethod(m)`，以及 `LaunchAdTerminator` 的 `declCls` 注册、`FLEXingLATFindMethod(..., &declCls)` 声明类输出、LFS 让位查询与 `s0DeferredToFlow`。
- 「不可见后台卡计时」根治回归断言：clean GT 全量断言 `not is_exit_critical_callback(cls, sel)`（0 交集）；`SelectorIsExitCriticalCallback` 正反例（`countdownFinish` / `fireSplashDurationTimer` / `notiFailToDisplayAdWithError:` / `adView:didFailLoadingWithError:` / `adView:didFinishLoadingUsingCache:` / `notiSplashFinishLoaded` / `splashAdViewDisplay` 命中，`nativeAdsManagerDidFinishLoadAdnAd:...` / `splashAdLoadFail:error:` / `skipSplashButtonClicked:` 等不误伤）；`is_setter_selector` 正反例与 `evaluate_method` 验证毒回调/setter 不产 `Skip`、setter `CSJSplashAd setAdShowEnabled:` 落到 `ACT_SET_ARG`（不被 91 分 `skipVoid` 抢走）；精确 hint（`sourceKind == "hint"`）豁免生效；LAT 含 S2T / `TypedVoid` / `TriedMap` / 会话窗口收集 / `CollectSingletonManagersForSeedClass` / `TrySingletonGettersOnClass` / `SplashManagerCandidateClasses`（`objc_copyClassList`）/ `ForceTeardownObstructionWindow` / `RuleExitTimerTick` / `NotifyLaunchRuleTouched`，且 `resetWindowEarly` 的 31 分判断位于 `@"animat"` 词表之前、不含旧 `if (fired == 0) ended =` 与 `(ended == 0) ? FLEXingLATInvokeTimerFinishMethods`；Scout 含新让路状态且不含旧的「让路后无条件 return YES」模式；`UnitEngine` 含 setter Skip 门禁与 `NotifyLaunchRuleTouched(rule.className)` 接线、`AdIntelligenceEngine` 含 setter Skip 门禁与 `skipVoid` 排除、镜像门禁与 `skipVoid` 排除同步。`UnitEngine.m` 纳入 `objc_files` 全量静态检查；`assert_no_undeclared_runtime_functions`（禁用 `method_getDeclaringClass` 等）、`assert_no_immutable_sort`（禁止对 `NSArray *` 调 `sortUsingComparator:`）与 `assert_no_bad_nested_message`（含漏写方括号检测）防止 CI clang 硬错误回归。

其它既有断言：Schema（`tokensNot` 数组、线索小写等）、gzip 确定性、两目录字节一致且唯一产物、整合包规则归属与 0 广告/0 网络、旧拆分包自动卸载接线、`PackViewController.m` 的 `isInferencePack = (intelDict.count > 0)`、源码接线（ADS / SmartReport / SmartCenter / RuleBridge / PackManager / Engine 关键调用存在）、引擎文件不含 `class_getInstanceMethod(` / `class_getClassMethod(` / `isSubclassOfClass:`、`Makefile` 编译集、ObjC 文件括号平衡与 import 路径有效（另加 `assert_no_bad_nested_message` / `assert_no_primitive_generics` 静态检查，拦截 `... : [a b] c]` 这类漏写外层方括号的嵌套消息与 `NSMutableDictionary<NSString *, NSUInteger>` 这类轻量泛型基本类型参数，防止 Windows 下漏掉 clang `expected ':'` / `type argument ... is neither an Objective-C object` 错误）、规则/越狱原有断言（VIP 零残留、Store / NetworkStore 归属隔离、条件 ABI 等）。

---

## 10. 排障手册

| 症状 | 可能原因 | 排查与处理 |
| --- | --- | --- |
| 装好包后 ADS / 智能识别中心完全没有推理建议 | 包未开启；App 未授权注入；包变更未广播 | 管理 App 查看包总开关与按 App 状态；确认 `FLEXingIsBundleAdAllowedForPatches` / 授权；确认 `com.github.devnoname120.flexing.packschanged` 收到；重新进入目标 App |
| 某 App 的线索一条都不生效 | `bundleHints` 的 bundle 键与实际不一致（历史上大小写混写）；类未加载；selector 不在当前类/类方法不匹配 | 重新跑 `tools/build_smartpacks.py`（v2.1 已统一小写）；核对包内 `bundleHints` 键；推理要求“当前类确实存在该 selector 且 isClassMethod 一致” |
| 泛化推荐很多但都低分/看不到 | 低于 62 门槛被丢弃；或反馈表把它下调；或用途桶去重被同桶更高分覆盖 | 调式查看 `packEvidence` 与置信度；检查是否被 `FLEXingRuleAudit` 判为疑似无效（-18）；同桶只保留最高分一条 |
| 某条本应推荐的广告方法没出现 | 被硬黑名单拦截（前缀/子串/token）；参数/返回签名被门禁拒绝；倒计时守卫；`needAdContext`/`excludeUIView` 不满足；模式 `tokensNot` 命中 | 对照 §3.5/§3.6 逐项核查 selector 是否含噪声子串或 token；检查 typeEncoding 是否合法可适配；看测试中 `hard_blocked` |
| 规则检查提示“有效”后推荐却没变 | 反馈表 30s 缓存未过期 | 等待 30 秒或触发包变更 / 重启目标 App 进程 |
| 产物体积/字节数变化 | 数据源更新或清洗规则变化 | 重新构建后看 `build-manifest.json` 的 `buildStats` 与 `gzipBytes`；测试会断言两目录字节一致与唯一产物 |
| 导入 `.fxpack` 报格式不支持 / 无可用内容 | 不是 `FLEXing.Pack/v1`；或全部条目被安全过滤 | 查看 `filterStats` 与错误码（3 超 64MB、6 非 JSON、7 格式不符、8 id 非法、9 无内容） |
| 编译报 `FLEXingInferStructuralContext` / `FLEXingRuleAudit` 未定义 | 编译集或头文件缺失 | 确认 `FLEXingAdIntelligenceEngine.m` 仅在 Tweak 编译集、`FLEXingRuleAudit.h` import 路径有效；Mac 上用 Theos 或 GitHub Actions 复现 |
| 改了 ObjC 黑名单后 Python 测试失败 | 镜像未同步 | 同步修改 `tools/inference_mirror.py` 的 `BAD_*_V21` / `FEEDBACK_*` 与 `_class_ad_context_level`，再跑 `test_smartpacks.py` |
| 冷启动仍播完开屏才进首页 | `launchFlowSkipper.enabled` 为 false（override=NO / 只有通用模式但未开「启动广告处理」）；或宿主阶段入口命名未命中模式与既有线索 | 看诊断 `launchFlowSkipper` 的 `enabled/gateBlocks/stageSkips`；若是第三方已验证路由，可在自定义包 `bundleProfiles` 写精确 `stages/gates/homes`；注意只有 `homes/classes` 不会默认开启 |
| 阶段入口跳过了但卡在开屏占位页或黑屏 | 宿主完成逻辑依赖的 block/delegate 签名超安全上限，或精确首页路由未命中且 delegate 回调名不典型 | 查 `blockCallbacks` / `delegateCallbacks` / `homeCalls` 是否增长；用 `bundleProfiles.homes` 提供已验证的 0 参 void 回首页方法（窄路由 root 钩子刻意不拦类名含 `launch` 的当前 root 以免放大占位卡死） |
| 广告画面已不可见，但卡在开屏 logo 后台计时结束才进首页 | ① 新版 ADS 泛化模式（`load-ad-void` / `show-ad-void`）又把「加载完成回调」（`adView:didFinishLoadingUsingCache:`）与 setter（`setIsShowPopviewAd:`）生成无条件 `Skip`，切断了 Manager 走向展示的驱动链；② 规则只隐藏广告 View，外层 `splashWindow` 与 GCD timer（`timerSource`）状态机仍在跑；③ 美图等 App 无外部开屏情报 → 「启动广告处理」默认关 → 旧 Scout watcher / LAT 让路根本没武装；④ 旧 S2T 被 `(ended==0)` 门控饿死、`resetWindow` 打分低于 close/skip | 新版已自动处理（§7.2 D/E）：无需手动删历史规则，`UnitEngine` 自动中和 ADS 自毁 Skip（规则列表显示「已安全停用：自动规则跳过了开屏/倒计时状态回调或 setter 方法…」），新推理不再产出这类 `Skip`（setter 改走 `SetArgument` 传 `NO`）；不依赖开关的 LAT 规则收尾监视器自动每 0.55s 调 `FinishSplash`（S2→S2T 无条件→S1），约 1.6s 推不掉则强制走 `resetWindow:animated:` / `fireSplashDurationTimer` / `splashDelegate onAdClose:` / `handleLaunchSplashDidFinish` 并隐藏外层 `splashWindow`。真机观察 trace：`launchterm.s2t.fire`、`launchterm.ruleexit.run` → `launchterm.ruleexit.done`（正常原生收尾退出）或 `launchterm.ruleexit.force`（1.6s 兜底强关外层窗口）；LAT 诊断看 `timerFinishCalls`、`ruleExitRuns`、`ruleExitEscalations` |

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
9. **launchFlow 最小权限**：只跳过冷启动窗口内的开屏流程，不写常驻规则、不碰 VIP/支付/插屏激励门禁语义；所有钩子经 HookRegistry 登记可精确摘除；completion block 只调 void 返回 0/1 安全参数、delegate 回调只调 0~2 个纯对象参数、homeTransition 严格 0 参 void 并配合去重与次数上限；是否生效只由开关决定，不再有自动冷却/安全模式。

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
| `launchFlow` 配置上限 | `patterns` ≤120（id ≤60、label ≤80）；`bundleProfiles` ≤300 个具体 bundle（严禁 `*`）；每 bundle `stages/gates/homes/completions` 各 ≤80 行、`classes` ≤120 个 |
| `launchFlow` 窗口与跳过上界 | `windowSeconds` 4~30（默认 12，多包取合法最大值）；`maxStageSkips` 1~20（默认 8，多包取合法最大值）；`maxParams` 0~6 |
| `launchFlow` 运行期硬上限 | 总钩子 ≤48（含 2 个 UIKit 路由钩子）；扫描类数 ≤450；方法用户参数 ≤6（adGate ≤2 且 `B/c` 返回；sourceLoad ≤4 且 `@` 返回）；hint 映射候选 ≤200 类 / ≤600 行 / 每类 ≤60 行；单个 gate 窗口内拦截 ≤200 次；单次推进 completion block ≤2、delegate 回调 ≤1（全局 `< max(4, maxStageSkips*2)`、同目标 0.35s 去重）、homeTransition ≤1（全局 ≤4、同目标 10s 去重）；稳定标记延迟 8s |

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
10. **内置包不预置精确首页路由**：`launchFlow.bundleProfiles` 在内置包中为空对象，通用模式只负责「定位」；若某 App 的 delegate 完成回调名不在 `completion` 模式内、或 `homeTransition` 不在内置子串表内，仅靠通用模式可能停在「阶段已跳过但未跳首页」。这类 App 需要通过 `bundleProfiles` 提供经过实测的精确 `stages/gates/homes`（学习包 / 第三方包机制已就绪）。
11. **`launchFlow` 对 ABI 与类名的保守裁剪**：带 float/struct 参数或返回、超过 6 个用户参数、以纯 Swift 混淆名存在且类名不含开屏线索的方法会被主动放弃；`stageEntry` 只支持 `v` 与整型返回的固定 6 槽位 block IMP，不接管变参（`...`）方法。
12. **首页可见判定是近似启发式**：以「非 FLEX 窗口 root 非空且顶层 modal 非强开屏类」判断已到首页；个别把主容器做成开屏同名类或带多个叠加 window 的宿主可能提前被判定为已到首页（此时少调 delegate/home，属于偏保守方向）。窗口结束后不立即拆钩而是放行原实现，已装钩子在本次进程内保留空转直至下次冷启动重建或显式 teardown。

**路线图（按收益排序）**：

- 生成 `adPrefixes` 与 `adSDKs[].frameworkHints` 数据，并把 `frameworkHints` 接入 SDK 集成识别（镜像名/加载路径提示）。
- 为置信度做离线概率校准（输出 `calibratedProbability` 与 `inferenceConfidence` 并存），端点阈值可配置。
- 扩展 `methodPatterns` 的语义词表（如激励视频/插屏/开屏倒计时结束动作）并补充负样本，持续提升 LOO 泛化。
- 将规则检查反馈的上报/刷新改为事件驱动（替代 30s 轮询 TTL），并支持跨 App 共享的通用模式反馈。
- 结构证据支持解析属性（`class_copyPropertyList`）与 Swift 类名 demangle 语义。

---

## 14. 变更记录

### v2.5.1：关闭/退出类动作保护 + 知识模式去重去误伤（2026-12-27，包 `2.5.1`，插件 3.10.10）

用户实测反馈「加入 `adClose` 方法后广告不会自动关闭」：`adClose` 属于关闭广告动作，被泛化 Skip 后 SDK/App 的关闭流程不执行，广告一直留在屏幕上。本轮举一反三做全链路保护并修正 2.5.0 知识模式的质量问题：

- **关闭/退出类动作硬保护（`adClose` 举一反三）**：
  - 新增统一谓词 `is_close_or_exit_action`（`tools/inference_mirror.py`）与 `FLEXingSelectorIsCloseOrExitAction`（`Patches/FLEXingLaunchAdTerminator.h/.m`，同一套 camelCase 分词）：整词识别 `close/closed/closing/dismiss/dismissed/dismissal/remove/removed/destroy/exit/quit/hide/hidden/cleanup/clear/skip`，覆盖 `adClose`、`closeAd`、`dismissAd`、`adDismiss`、`closeSplashAd`、`splashAdClosed:`、`onSplashAdClose`、`splashAdDidClose:closeType:`、`adViewDidDismissScreen:`、`handleSkipVideo`、`skipAd`、`skipSplashButtonClicked:`、`removeAdView`、`removeAdvertView`、`destroySplashView`、`forceQuit`、`didClickCloseButton` 等；排除查询/配置类首词（`isClosed`、`showCloseBtn`、`checkShowWithCloseKey:CloseType:`、`getCloseRightMargin`、`setOnAdClosed:`）与倒计时结束动作（`skipCountdown`、`endCountdown`、`skipAdCountdown`）。
  - **全链路拦截**：`FLEXingAdIntelligenceEngine` 在 `FLEXingInferEvaluateMethod` 入口直接拒绝（精确线索也不豁免，旧包残留线索同样拦得住）；`FLEXingAdControlHeuristics` 的 `FLEXingSuggestionSelectorUnsafe` 与 `_suggestionForClassName` 不再生成 ADS 建议；`FLEXingMethodAnalyzer` 两处候选循环不再把关闭类方法列为 Skip 候选；`FLEXingGlobalAdScoutController` 外部情报草稿跳过关闭类方法与 setter；`build_smartpacks.py` 的 `_is_close_or_dismiss` 改用同一谓词，内置包不再包含关闭类先验/线索；`FLEXingLaunchAdTerminatorSelectorIsExitCriticalCallback` 同步纳入关闭类动作，旧 `[全局广告探索]` 毒规则中和门禁一并覆盖。
  - **回归**：`NEG` 负样本新增 `adClose`/`onAdClose`/`splashAdClosed:`/`adViewDidDismissScreen:`/`handleSkipVideo`/`skipAd`/`removeAdvertView` 等 19 个关闭类方法（0 误报）；新增 `is_close_or_exit_action` 正反例、旧包毒线索不生效断言、内置包 0 关闭类残留断言，以及 ObjC/Python 全链路静态接线断言。
- **知识模式质量修正（2.5.0 评估硬伤）**：
  - `xapp-ad-*` 从 13 条收敛为 3 条（`adModel`、`adType`、`setupLaunchAd`）：删除 6 条 setter 死模式（setter 门禁本就会拦截 skipVoid）、删除 5 条与策展模式同策略重复的低分模式；匹配方式由裸子串改为 `tokensAll` 整词 + `tokensNot`（set/close/dismiss/remove/destroy/exit/quit/skip），消除 `downloadModel` / `__startDownloadVideoWithPreloadModel` / `threadType` / `showAddressBook` / `downloadAdaptorType` 误伤。
  - `xapp-jb-*` 分数下限提到 80（`score*0.78 ≥ 62`，无类上下文也能触发）；`xapp-jb-info-empty-dict` 改用新策略 `returnEmptyDict`（返回 `{}` 空字典而非 `nil`，与农行原规则语义一致），同步补齐引擎 / PackManager 策略白名单 / Python 镜像。
  - `_is_close_or_dismiss` 过滤后 cleanGT 更干净：LOO 召回 45/53 = 84.9%、类覆盖 29/32 = 90.6%、本 App 线索召回 84/84 = 100%、动作兼容 100%，负样本 0 误报。
- **移除子页遗留清理**：`FLEXingPackManager` 删除已无调用方的按 App 覆盖 / 越狱绑定写接口与摘要里的 App 名单字段（`targetBundles` / `hasJailbreak` / `bundleOverrides` / `jailbreakBindings`），仅保留旧索引只读兼容；`FLEXingPackViewController` 列表统计与导入预览文案去掉「按 App」「涉及目标 App」「覆盖 N 个 App」等表述，改为知识全局通用 + App 案例来源说明；测试新增对应静态断言。
- **产物**：`flexing-smart-pack-cn` 升 `2.5.1`：580 个先验、27 个方法模式（19 策展 + 8 `xapp-*`）、1,483 条线索（90 个 bundle / 553 个类类型）、727 广告类 / 372 开屏类、9 条 `launchFlow` 模式、0 方法规则 / 0 网络规则 / 0 按 App 约束；gzip 39,951 B / raw 218,408 B；`Shared/FLEXingBuiltInPackData.h` 与两份 `.fxpack` 已重建，**33,555 项断言通过、0 失败**。

### v2.5.0：知识化改造 —— 跨 App 通用解法取代按 App 预制规则（2026-12-27，包 `2.5.0`，插件 3.10.10）

用户明确「知识」的定义：从外部样本提炼的**同类事件通用解法**，应具备关联性、发散性与跨 App 复用能力，而不是给每个 App 做约束与一堆开关。本轮据此改造：

- **知识抽象（`tools/build_smartpacks.py` `build_cross_app_patterns()`）**：
  - 农行 ABC 逆向的 26 条越狱检测静态规则抽象为 5 条 `xapp-jb-*` 全局模式（`isJailbroken` → `returnBoolNo`、`dangerousEnvs` → `emptyArrayOrFilter`、`getJailbreakInfos` → `returnNilObject`、`getProxyStatus` → `returnZero`、`proxyDetectionAndShowAlert` → `skipVoid`），不再锁死 `com.bankabc.iphonerelease`；任意 App 出现同类真实类/方法签名即优先复用。
  - `Packs/collected_intel.json` 的 226 个 App 逆向语料中，按「多 App 重复 selector + 既有 selector 先验支撑 + 明确广告语义」提炼 13 条 `xapp-ad-*` 全局家族模式，供关联/发散推荐。
  - 全部 18 条 `xapp-*` 走现有 `intelligence.methodPatterns` 全局匹配通道（ObjC `FLEXingInferEvaluateMethod` 分支 B），无需新增运行时 DSL，不携带 bundle 字段、不物化任何规则。
- **内置包去预制化**：`flexing-smart-pack-cn` 升 `2.5.0`，`methodRules: []`、`networkRules: []`、`jailbreak.profiles: {}`、不设 `autoBundles`；保留 2 条通用越狱 `methodTemplates` 定义与 21 条通用 C 路径但不自动绑定/实例化。常驻识别基线 `Shared/FLEXingBuiltInPackData.h` 重新生成。
- **去掉已安装扩展包详情子页（`FLEXingManager/FLEXingPackViewController.m`）**：删除 `FLEXingPackDetailViewController` 与 `FLEXingPackAppPickerViewController`，列表点击不再 push 详情页，只保留每个包的总开关（`selectionStyle = None`）；同步更新 footer 与导入预览文案。底层 `FLEXingPackManager` 仍兼容旧索引的 `bundleOverrides`，但内置包不再产生按 App 覆盖。
- **回归（`tools/test_smartpacks.py`）**：改写旧 2.4.0/ABC 静态规则断言为 2.5.0 的 0 预置规则断言，新增 `xapp-*` 跨 App 复用正反例（在无关第三方 App 上验证越狱检测与广告控制点复用，普通业务/登录/生命周期方法 0 误伤）与 PackViewController 无详情子页静态接线断言；**33,499 项断言通过、0 失败**。

### v2.3.1 补丁 5：清理安全模式废弃代码（2026-12-25，包仍 `2.3.1`，插件 3.9.0）

补丁 4 取消安全模式后，同步清理所有已废弃的接口、状态机与死分支，避免「功能已停用但代码仍在」造成误判：

- **`FLEXingLaunchGuard.h/.m` 精简**：删除 `FLEXingLaunchGuardState` 枚举、`checkStateForBundle:`、`shouldSkipAllRulesForBundle:`、`markStableForBundle:` 之外的全部安全模式接口（`exitSafeModeForBundle:`、`ruleUUIDToDisableForBundle:`、`recordMostRecentRuleUUID:` 均无调用方，已删除）；新增 `beginLaunchForBundle:` 取代原 `checkStateForBundle:`——清除旧 `safeMode` / `unstableCount` / `safeModeEnteredAt` 并标记本次启动尚未到稳定点；保留 `markStableForBundle:` 与 `isStableForBundle:` 仅服务 `scope=launchOnly` 规则清理。
- **`FLEXingRuleInstaller.m`**：删除不可达的安全模式冷启动分支与热重载 `shouldSkipAllRulesForBundle:` 拦截；`rulesActive` 改为「授权 + 确有规则」两条件；更新残留安全模式注释。
- **`Tweak.xm`**：移除 `FLEXingLaunchGuard.h` 导入与 `shouldSkipAllRulesForBundle:` 判断（`FLEXingRulesShouldBeActiveForBundle` 改为授权 + 启用规则两条件）。
- **`FLEXingAdConfigRewriter.m` / `FLEXingAdVerification.m`**：移除 `shouldSkipAllRulesForBundle:` 分支与导入；验证项的宿主稳定性只显示稳定点状态。
- **`FLEXingLaunchFlowSkipper.m/.h`**：整体删除一次性冷却状态机（`launchflow.plist` 状态路径/读写、`kLFSStateFileName`、`kLFSStableDelay`、`gLFSStateChecked`、`gLFSCooldown`、`gLFSPendingMarked`、`gLFSDowngradeNote`、`FLEXingLFSApplyDowngradeCheckOnce`、`FLEXingLFSMarkPendingOnce`），诊断字典去掉 `cooldown` / `downgradeNote` 字段，移除 `FLEXingLaunchGuard` 引用。
- **其它清理**：`FLEXingAdDiagnostics` 阅读说明去掉 `cooldown` 描述；`FLEXingNetworkFilterRuntime` / `FLEXingPageAdSlotTakeover` / `FLEXingRuleInstaller` / `FLEXingLaunchAdTerminator` / `FLEXingPlaceholderHealer` / `FLEXingAdVerification.h` / `Shared/FLEXingConfig.h` 更新过时注释与文案；`FLEXingInjectionDiagnosticsViewController` 保留对旧 trace `safemode` 字样的只读兼容显示（新版本不再产生）。
- **扩展包**：`tools/build_smartpacks.py` 去掉包说明里的「安全模式」字样并重建 `Packs/flexing-smart-pack-cn.fxpack` / `FLEXingManager/Resources/SmartPacks/` 副本与 `build-manifest.json`（gz 38,307 B / raw 221,820 B）。
- **测试**：`tools/test_smartpacks.py` 断言改为检查安全模式符号在 `Patches` / `Tweak.xm` 中不再残留、LaunchGuard 仅剩 `beginLaunch/markStable/isStable`、LaunchFlowSkipper 冷却状态机整体删除，离线 **30,699 项断言通过、0 失败**。**未做 macOS ObjC 真编译与真机验证，未执行 git commit/push**。

### v2.3.1 补丁 4：取消安全模式 + 撤销 `class_getImageName` 误 free（2026-12-25，包仍 `2.3.1`，插件 3.9.0）

补丁 3 实测暴露两个问题：① **单开备用跳过闪退**——补丁 3 误给 `class_getImageName` 的返回值加了 `free((void *)img)`，该指针归运行时/镜像所有，释放即崩；② **单开规则被安全模式拦死**——补丁 3 之前/期间的崩溃让 `FLEXingLaunchGuard` 记满「连续 3 次未到稳定点」，进入安全模式后全部规则暂停、诊断显示「已暂停 · 安全模式」，看起来像插件失效。

- **撤销误 free（`Patches/FLEXingLaunchAdTerminator.m`）**：`FLEXingLATTrySingletonGettersOnClass` / `FLEXingLATSplashManagerCandidateClasses` 恢复为只读判断 `if (img && strstr(img, "/System/Library/")) return/continue;`，不再 `free`。
- **彻底取消安全模式（`Patches/FLEXingLaunchGuard.m/.h`）**：
  - `checkStateForBundle:` 恒返回 `Normal`，并把旧版本留在容器/共享目录里的 `safeMode` / `pending` / `unstableCount` / `safeModeEnteredAt` 复位（老设备升级后下一次启动自动解除，无需手动退出）。
  - `shouldSkipAllRulesForBundle:` 恒返回 `NO`；`isStableForBundle:` 恒返回 `YES`；`markStableForBundle:` 改为空实现；`exitSafeModeForBundle:` 保留为状态清理入口。
  - `FLEXingRuleInstaller` / `Tweak.xm` / `FLEXingLaunchFlowSkipper` / `FLEXingAdConfigRewriter` 等所有 `shouldSkipAllRulesForBundle:` 调用点自动不再拦截；`launch.summary` 的 `safemode` 分支成为不可达历史分支。规则是否生效只由单 App 开关、总开关与逐条启停决定。
- **同时取消 LaunchFlowSkipper 的「上次未稳定本次自动冷却一次」**：`FLEXingLFSApplyDowngradeCheckOnce` 不再置 `gLFSCooldown = YES`，只清理旧 `pending` / `stable` 状态，避免排查期崩溃让下一次启动的启动广告处理失效。
- 管理端文案同步去掉「安全模式下全部停用」「关闭安全模式」提示（`FLEXingAppSettingsViewController.m`、`FLEXingPackViewController.m`）。
- **测试**：`tools/test_smartpacks.py` 恢复系统类镜像断言并追加「无 `free((void *)img)`」「LaunchGuard 恒 Normal/不跳过/自动清理旧状态」「LaunchFlowSkipper 不再自动冷却」断言，离线 **30,693 项断言通过、0 失败**。**未做 macOS ObjC 真编译与真机验证，未执行 git commit/push**。

### v2.3.1 补丁 3：黑屏安全闸 + 规则模式收尾提速（2026-12-25，包仍 `2.3.1`，插件 3.9.0）

用户第 3 轮实测反馈：① 开启备用跳过 + 一些规则，触发某类开屏广告时**黑屏**（仅此类开屏，其它正常进首页；黑屏时导出 AI 分析包提示「无法采集当前屏幕」，即 `nodeCount == 0` 没有任何可用窗口）；② 关闭备用跳过、只启用规则时，进首页比开备用跳过慢约 2s（FLEX 面板出现约 4s vs 约 2s）；③ 只开备用跳过时部分广告闪现后被快速点掉属正常预期。

- **黑屏安全闸（`Patches/FLEXingLaunchAdTerminator.m`）**：
  - 新增 `FLEXingLATAnyHomeContentVisibleExcluding(UIWindow *)`：排除 FLEX 浮窗 / 系统浮层 / 顶层强开屏 VC，判断「除指定窗口之外」是否已有已加载且可见的首页窗口。
  - `FLEXingLATForceTeardownObstructionWindow`：`destroySplashWindow` 与 `obsWin.hidden = YES` 都改为仅在 `AnyHomeContentVisibleExcluding(obsWin)` 为真时执行（首页未就绪只记 `launchterm.ruleexit.keep home-not-ready`，**不隐藏、不销毁**）；隐藏后 0.6s 复核仍无首页则恢复显示并记 `launchterm.ruleexit.restore`。排除 `obsWin` 自身还能防止「主窗口里藏着被规则 hidden 的开屏子视图」时把主窗口自己当首页隐藏掉。
  - `FLEXingLATInvokeEndMethods`：`destroy*` 类方法在首页未露出时跳过，避免 S1 提前销毁开屏窗口内容导致黑屏。
- **规则模式收尾提速（规则隐藏开屏视图后外层壳仍等计时）**：
  - `FLEXingLATFindObstructionWindow`：除可见满屏开屏视图外，新增识别「被规则隐藏（`ViewHiddenByRule`）的满屏开屏视图 + 下面已有首页窗口」的外层开屏壳遮挡；旧版只看可见视图，规则把广告本体 hidden 后会判成「无遮挡」，规则收尾监视器空转，只能干等 App 原生计时（约 4s）。
  - 规则收尾监视器：定时器 0.4s → **0.2s** 节拍、`FinishSplash` 间隔 0.55s → **0.28s**、遮挡连续 **3 拍（约 0.6s，旧版 4 拍 1.6s）** 即升级 `ForceTeardown`；首页未就绪时 0.9s 后重试（旧版 2.5s）。`ruleexit.done` 收敛等待 1.2s → 0.8s。
- **误加 free（已在补丁 4 撤销）**：补丁 3 曾给 `class_getImageName` 返回值加 `free`，实测该指针归运行时所有、释放会闪退；补丁 4 已恢复为不释放。
- **测试**：`tools/test_smartpacks.py` 更新系统类镜像断言并追加 3 组源码接线断言（黑屏安全闸、规则隐藏遮挡识别、监视器提速），离线 **30,692 项断言通过、0 失败**。**未做 macOS ObjC 真编译与真机验证，未执行 git commit/push**。

### v2.3.1 补丁 2：备用跳过 S1 收紧 + 规则库自检 trace（2026-12-25，包仍 `2.3.1`，插件 3.9.0）

16:29 七猫实测 trace（`adSkipFallback=YES`、`rules=0`）显示崩溃前最后执行的代码是 LAT S1：`launchterm.s1.call UbiXMSplashAdManager -splash_taskDidClose:isSkip:`（参数编码 `v28@0:8@16B24`，首参本应是 SDK 自己的 task 对象），随后 `launchterm.s1.end`、`adskip.pending`、`adskip.scan.done`，下个 tick 前闪退；16:33 启动被 LaunchGuard 判为安全模式。同步排查「启用规则后注入诊断显示无规则」。

- **LAT S1 不再伪造 SDK 内部回调（`Patches/FLEXingLaunchAdTerminator.m`）**：
  - `FLEXingLATOwnersForAnchor`：单例扫描找到的 Manager 只按优先级排进 owners，**不再登记为 delegate**（旧代码把开屏视图填进 `delegateOf[m]`，导致 S1 把开屏视图当「task / URL」塞进 Manager 的带对象参数方法）。
  - `FLEXingLATInvokeEndMethods`：非 delegate / 非 AppDelegate 的普通对象（Manager / 视图 / VC）只允许调用**无对象参数**的结束方法（如 `resetWindow:animated:`）；且拒绝内部回调形态 selector（`on*` 前缀、含 `did` / `handle` / `notify` / `receive` / `callback` / `event` / `task`）。
  - `FLEXingLATScoreEndSelector` 坏词表补充 `task` / `event` / `cache` / `expired` / `preload` / `download` / `image` / `url` / `handle` / `notify` / `receive` / `callback`（实测 `splash_taskDidClose:isSkip:`、`KSAdSplashCacheManager -removeSDWebImageAtURL:`、`NAAdRuleSplashDataManager -removeExpiredSplashData` 全部不再作为候选）。
- **规则库启动自检 trace（定位「启用规则后显示无规则」）**：
  - `FLEXingRuleStore` 新增 `launchRuleDiagnosticsLineForBundle:` 与 `localRuleCountForBundle:`：统计本 App 规则总数 / 启用 / 停用，并用 `stat(2)` / `access(2)` 列出共享文件候选与进程容器镜像的存在性、大小、mtime、是否可写（`W`/`RO`）。
  - `FLEXingRuleInstaller installForCurrentBundle` 在规则快照后落 `rules.store` trace；零启用规则时摘要区分「规则库已有 N 条但全部停用」与「0 条规则」。
  - 管理端 `FLEXingPatchListViewController` / `FLEXingAppSettingsViewController` 的批量启停 `schedulePersistAfter:` 改为带 completion，写盘失败时弹「保存失败：规则启停状态未写入规则文件，重启后可能恢复原状态」（旧版静默失败，界面显示已启用、下次冷启动读回旧文件变 0 条）。
- **测试**：`tools/test_smartpacks.py` 追加源码接线断言（S1 对象参数/回调形态收紧、`rules.store` 自检、管理端落盘失败提示），离线 **30,689 项断言通过、0 失败**。**未做 macOS ObjC 真编译与真机验证，未执行 git commit/push**。

### v2.3.1 补丁：返回 block（`@?`）五层门禁 + 备用启动跳过闪退加固（2026-12-25，包仍 `2.3.1`，插件 3.9.0）

依据用户反馈的 15:18 七猫免费小说（`com.yueyou.cyreader`）分析包与插件注入日志，定位并修复两类闪退：**① ADS「全局广告探索」把 `ReturnValue`/`FilterAdItems` 规则装在「返回 block 的 getter（`@?16@0:8`）」上导致冷启动即崩**；**② 阶段四/五新增的 LAT S1/S2/S2T 调用链与 Scout UIKit 热路径钩子在「开启备用启动跳过」后可能触发 App 闪退**。改动文件：`Patches/FLEXingTypeEncoding.m`、`Patches/FLEXingRuleModel.m`、`Patches/FLEXingAdIntelligenceEngine.m`、`Patches/FLEXingUnitEngine.m`、`Patches/FLEXingLaunchAdTerminator.m`、`Patches/FLEXingGlobalAdScoutController.m`、`tools/inference_mirror.py`、`tools/test_smartpacks.py`，并重建 `.fxpack` 与 `build-manifest.json`。包版本与 `schemaVersion` 未变。

- **返回 block 方法五层统一拒绝（规则库 → 校验 → 推理 → 安装 → 镜像）**：
  - `FLEXingTypeEncoding`：`unsupportedReasonForTypeEncoding:`（typed 入口）与 `forwardUnsupportedReasonForTypeEncoding:...`（forward 入口）在跳过 `rnNoORV` 限定符后识别 `@?`，返回「不支持返回 block 的方法（拦截返回 nil/空集合会让调用方调用 block 时崩溃）」。原因：调用方 `block = obj.xxxBlock; block(...)` 时规则返回 `nil` 或把 `NSArray` 当 block 调用会直接 `EXC_BAD_ACCESS`，`@try` 拦不住。
  - `FLEXingRuleModel validationError`：L1 段在 `abiValidated` 之前拒绝 `@?` 返回类型（文案「…请选其他方法」），已落盘规则在加载/编辑时即被标为不支持。
  - `FLEXingAdIntelligenceEngine`：新增 `FLEXingInferReturnIsBlock(NSString *)`，在 `FLEXingInferPassesSignatureGate` 与 `FLEXingInferEvaluateMethod` 解析编码后各拦一次（精确 `bundleHints` 命中同样拒绝），ADS 不再产出此类建议。
  - `FLEXingUnitEngine installRule:`：安装期用 `method_copyReturnType` 兜底拒绝 `@?`（`installStatus` 记「不支持：返回 block 的方法…已拦截安装」，返回 `FLEXingUnitInstallResultUnsupportedSignature`）；`_makeIMPForRule:` 的 `id` 分支收紧为 `retType[0]=='@' && retType[1]!='?'`；`_makeFilterAdItemsIMPForRule:` 增加 `blockReturn` 判定，不再把 block getter 当数组过滤。
  - `tools/inference_mirror.py`：新增 `is_block_return(enc)`，在 `unsupported_encoding` / `passes_signature_gate` / `evaluate_method` 三处同步拒绝；重建后 `bundleHints` 中 12 条返回 block 的线索被清洗（线索 1,476 → 1,464、先验 621 → 613、类类型 412 → 408，gzip 38,490 → 38,316 B、raw 223,161 → 221,833 B）。
- **系统框架类自动规则中和**：`UnitEngine installRule:` 对 `source=Local` 且 `note` 带 `[全局广告探索]` 前缀的规则，若类镜像位于 `/System/Library/` 或类名前缀为 `UI`/`_UI`/`NS`/`WK`，直接中和为「已安全停用：自动规则命中了系统框架类（非广告业务类，已拦截安装）」。实测 15:18 包中 ADS 把 `CMHeadphoneMotionManager`（CoreMotion）误判为广告类并生成 6 条 Skip（`isDeviceMotionActive` / `isDeviceMotionAvailable` / `notifyDeviceConnectedEventToClientPrivate` / `notifyDeviceDisconnectedEventToClientPrivate` / `onDeviceMotionEventPrivate:` / `onDeviceMotionPrivate:`）。
- **`NotifyLaunchRuleTouched` 挪到「安装成功」处**：原先在 `installRule:` 开头（所有门禁之前）调用，被拒规则也会启动 14s 规则收尾监视器并触发 `ForceTeardown` 调用链；现改为仅在标准路径（`_installed[iKey]` 记录之后）与 forward 路径（`installedForward` 赋值之前）各调用一次。
- **LAT（`FLEXingLaunchAdTerminator`）闪退加固**：
  - 新增 `gLATInFinishSplash` / `gLATInForceTeardown` 重入保护，避免 SDK 回调内同步再次进入 `FinishSplash` / `ForceTeardownObstructionWindow` 导致递归调用。
  - `FLEXingLATInvokeTypedVoid` 对 2 个对象参数的 void 方法改为第 2 参传 `nil`（原先把同一个 `adObject` 同时当两个参数传入，如 delegate 回调的 error 位）；`FLEXingLATInvokeEndMethods` 对非 delegate / 非 AppDelegate 的 owner 不再调用 2 参数方法（仅 `resetWindow` 相关 selector 例外）；`FLEXingLATTrySingletonGettersOnClass` 与 `FLEXingLATSplashManagerCandidateClasses` 跳过 `/System/Library/` 镜像类，避免对系统框架类调 `+sharedManager` 等单例 getter。
  - 新增崩溃面包屑 trace：`launchterm.s1.call`（S1 结束方法调用）、`launchterm.s2t.call`（S2T 计时到点调用）、`launchterm.s2.call`（S2 timer 目标）、`launchterm.ruleexit.call`（`resetWindow/fire/destroy` 与 `-onAdClose:` 调用），下次闪退可直接看 trace 末行定位到具体 selector。
  - `FinishSplash` 的 outLayer 拼接分隔符由 `+` 改为 `,`，避免与 `S2+` 前缀拼接歧义。
- **Scout（`FLEXingGlobalAdScoutController`）热路径钩子异常隔离**：`UILabel setText:` / `setAttributedText:`、`UIButton setTitle:forState:` / `setAttributedTitle:forState:`、`UIView didMoveToWindow` 五个 UIKit 钩子在调用原 IMP 后先判 `gFLEXingLaunchSkipArmed`，再把钩子体包进 `@try/@catch`；`FLEXingScoutDeferHookedView` 与 `FLEXingScoutNotifyLaunchAdUIChanged` 的主队列 block 同样整体 `@try` 隔离，避免插件内部异常冒泡到 UIKit 造成无系统崩溃日志的闪退。
- **测试与产物**：`tools/test_smartpacks.py` 新增阶段六断言（`is_block_return` 正反例、`unsupported_encoding` / `validate_plan` / `evaluate_method` 对 `@?` 的四类动作拒绝且 `@` 上 `ReturnValue(nil)` 仍通过、源码接线断言覆盖上述全部改动点），重建后 **30,686 项断言全部通过、0 失败**；两份 `.fxpack` 字节一致（md5 `1c977763db4691134c28e47d283db0e7`）。**未在 Windows 做 macOS ObjC 真编译与真机验证，未执行 git commit/push**。

### v2.3.1（2026-12-25，包 `2.3.1`，插件 3.9.0，推理引擎 v2.3）

本阶段继续**直接修改原生项目代码**优化「冷启动 →（跳过开屏广告阶段）→ 进入首页」，而不只是往扩展包里加规则。改动文件：`Patches/FLEXingLaunchFlowSkipper.h/.m`、`Patches/FLEXingLaunchAdTerminator.h/.m`、`Shared/FLEXingPackManager.m`、`tools/build_smartpacks.py`、`tools/test_smartpacks.py`。扩展包 `schemaVersion`、`intelligence.version` 与 `launchFlow.version` 仍为 1；包 `patterns` 的 role 白名单仍为 4 种。

- **原生 `bundleHints` 因果多角色利用（LFS）**：修复旧实现只收 `action==1` 且要求二次命中通用 `stageEntry` 模式、ABI 只认 `'v'` 导致丢掉门控开关与源头加载方法的问题。新增 `FLEXingLFSAddHintCandidatesToPool` 按真实签名与强开屏上下文把精确 hint 映射为 `adGate`（`vt=Boolean` 值 NO，优先级 `265+weight/3`）、内部执行角色 `sourceLoad`（`vt=Object/Null` 值 nil、返回 `@`、含加载/请求动词、非 getter，优先级 `255+weight/2`，跳过并返回 nil 且推进首页）或 `stageEntry` / 受控 `adGate`（`action=1 Skip`，按 ABI 与 `clsStrong` 分流）。所有角色热路径接入 `FLEXingLFSReceiverPassesContextGate`（继承方法 `ownerClass != host` 时 `selfGate=YES` 复核接收者开屏身份）。
- **回调防误钩与完成回调查找**：新增 `FLEXingLFSIsCallbackLikeSelector` 并在 `IsBadStageSelector` / `IsBadSourceLoadSelector` 中排除 `did/will/success/fail/callback/handler` 等汇报 selector；包内全部 3 条旧 `stageEntry` 模式 `tokensNot` 统一换成 `stage_cb_noise`（20 项）。精确 hint 回调本身绝不装钩；只有强开屏类上含 `fail/error/close/end/finish/cancel/timeup` 的安全回调名进入 `gLFSHintCompletionNames` 供 `FindCompletionSelector` 加权查找（绝不调用 `LoadSuccess/DidLoad`）。
- **包模式补全（7 → 9 条）**：新增 `lf-stage-generic-ad-verb`（`stageEntry`，score 80，广告 token + `load/show/display/present/request/fetch/start/preload/open` 子串，`v` 返回，`maxParams` 5，覆盖强开屏类上的 `loadAd/showVideoAd/loadAdData`）与 `lf-gate-is-ad-valid`（`adGate`，score 85，`is+ad+valid` 全 token，`B/c` 返回，`maxParams` 1）。`ScanClassMethodsIntoPool` 在 `clsStrong` 类上同步放宽 `stagePre`/`gatePre` 预筛子串，不再让已确认开屏类的通用加载方法被粗筛淘汰。
- **LFS 与 `LaunchAdTerminator` 防冲突与 HookRegistry 键修复**：
  - LFS 导出 `FLEXingLaunchFlowSkipperHasHookForMethod(Method)`（窗口激活期内比对已装 `Method`），装非 route 钩前也调用 `FLEXingLaunchAdTerminatorHasInstalledMethod(Method)`。Terminator 的 S0 kind 3/4 遇到已被 LFS 挂钩的方法记 `gLATDeferredFlowKeys`、累加 `gLATS0DeferredToFlow`、写 `launchterm.s0.deferFlow` trace 并返回 YES（让位、不重试、不叠不调用前序 IMP 的 S0 钩子架空 LFS 首页推进）；反向 LFS 对已装 LAT 方法让位。Terminator `Diagnostics` 新增 `s0DeferredToFlow`。
  - `FLEXingLATInstallEntry` 改用 `FLEXingLATFindMethod(lookup, sel, &declCls)` 沿 `class_copyMethodList` 继承链输出实际声明类（回退 `host`，与 LFS `FLEXingLFSFindMethod` 的 `outOwner` 一致）计算 key（`%@%@ %@` 含 `declName`）并同时传给 `FLEXingHookRegistryInstall` 与 `FLEXingLATRegister`，修复以子类 `host` 查询却以父类 `Method` 改 IMP 时登记 key 与 `method_setImplementation` 对象不一致、多模块装卸互相覆盖的问题；不调用 objc/runtime 并不存在的 `method_getDeclaringClass`。
- **`PackManager` 画像与合并**：新增 `FLEXingPackBundleLookupKeys` 统一原始键、`lowercaseString` 与忽略大小写键查找（`bundleHints` 含 `*`；`bundleProfiles` 不含 `*` 并按行 weight 取最大），修复 `bundleProfiles` 混合大小写键匹配不到的问题；本 App 精确 `hintClassTypes == 1`（排除 `*` 与他包）并入 `launchClassSet` 与 `launchClasses`，使自研开屏类自动进入 LFS 强开屏画像与 LAT 类判定。
- **首页可见性防误判**：`FLEXingLFSHomeAlreadyVisible` 与窗口 root 收集跳过 `hidden` 或 `alpha < 0.01` 的窗口；当顶层 modal 与 root 不同且类名像开屏广告（`TerminatorClassLooksLaunch`）时返回 NO，避免「普通 root + 顶层开屏 modal」被误判为已进入首页。
- **内置包与测试**：内置整合包版本升至 **`2.3.1`**（触发 `AutoSyncBuiltInPacks` 覆盖设备上的 `2.3.0`；插件版本仍 `3.9.0`），`launchFlow.patterns` 变为 **9** 条（`adGate` 3 / `stageEntry` 4 / `homeTransition` 1 / `completion` 1），`bundleProfiles` 仍为 `{}`；先验 621、方法模式 19、线索 1,476、类类型 412、26 条 ABC 越狱规则与 0 广告 / 0 网络规则不变；体积变为 **gzip 38,490 B / raw 223,161 B**，`Packs/` 与 App Resources 下两份 `.fxpack` 字节一致。`test_smartpacks.py` 的 Python 运行期镜像同步扩展后当时 30,545 项断言通过（本轮追加回归后为 **30,769 项**），LOO 指标不变（方法召回 83.0%、类覆盖 87.5%、动作兼容 100%、本 App 线索召回 100%）。已做 ObjC 静态检查（括号平衡、嵌套消息、轻量泛型、反射 API 黑名单与接线断言），**未在 macOS Theos 做 ObjC 真编译、未做真机验证、未执行 git commit/push**。
- **追加：根治「广告不可见但后台卡开屏计时」（原生代码再优化，包仍为 `2.3.1` 未改动、插件仍 `3.9.0`）**：依据用户提供的实测分析包定位到「独立 `splashWindow` 盖住已加载首页、规则只藏开屏广告 View、计时器是 GCD `dispatch_source_t`、Manager 不在 responder chain、S1 打分误杀 `click`、Scout 未确认遮挡消失就 `MarkLaunchSkipFired` 停 watcher、`gFLEXingTerminatorAttempts` 终身不重置、ADS 历史规则 Skip 掉 `countdownFinish`/失败回调」的完整根因链。原生改动文件：`Patches/FLEXingLaunchAdTerminator.h/.m`、`Patches/FLEXingGlobalAdScoutController.m`、`Patches/FLEXingUnitEngine.m`、`Patches/FLEXingAdIntelligenceEngine.m`、`tools/inference_mirror.py`、`tools/test_smartpacks.py`：
  - LAT 新增含 hidden 子视图的开屏会话窗口扫描与 `FindSessionAnchorView` 自补锚点、`DiscoverSessionManagers` 与 View→delegate/Manager 优先的 owner 排序、`HasVisibleLaunchObstruction`（含窗口层级遮挡确认）；S1 `ScoreEndSelector` 放行带 `skip/close` 的 `click`、拒绝 `set` 前缀与 `debug/hasbeen` 噪声，`TypedVoid` 支持 0~2 个 `@/B/c` 参数精确调用，`TriedMap` 按 selector 2s 冷却跨轮换招；新增 **S2T** `InvokeTimerFinishMethods` 直调 `fireSplashDurationTimer` 等计时到点方法（不强杀 timer）。
  - Scout 让路改为以 `HasVisibleLaunchObstruction() == NO` 为完成标准，未消失按 0.45s 节流最多重试 12 轮（期间置 `gFLEXingRuleHandledYielding` 抑制重复点击/OCR 与误 disarm），耗尽自动交回普通兜底；`gFLEXingTerminatorAttempts` 每次武装重置。
  - 新增极窄自毁回调谓词 `FLEXingLaunchAdTerminatorSelectorIsExitCriticalCallback`（镜像 `is_exit_critical_callback`）：`AdIntelligenceEngine` 拦截泛化 Skip 新建议（精确 hint 豁免），`UnitEngine installRule:` 自动中和已落盘的 `[全局广告探索]` 无条件自毁 Skip（免用户手动清理）。离线 **30,769 项断言全部通过、0 失败**，LOO 指标不变；**未做 macOS ObjC 真编译与真机验证，未执行 git commit/push**（注：该版本用户自行提交为 `6900fb0` 并修复 CI 方括号笔误 `1e5b1b2` 后实测，仍卡计时）。
- **二次实测复盘与根治补强（基于 13:56 新分析包，包 `2.3.1` 未改动、插件仍 `3.9.0`）**：
  - **复盘定位**：删掉旧规则后全选新版 ADS 清单仍复现，根因是新版 ADS 的泛化模式 `load-ad-void`（`tokensNot: []` 的 `skipVoid`）把 `MTBSplashAdManager adView:didFinishLoadingUsingCache:`（置信度 86）判为 `Skip`、`show-ad-void`（score 91）把 setter `setIsShowPopviewAd:`（置信度 85）判为 `Skip`——前者让 Manager 永远收不到「缓存加载完成」去执行 `notiSplashFinishLoaded` / `splashAdViewDisplay`，视图树里 `splashWindow`（`accessibilityIdentifier = "splashWindow"`）仍置顶，`MTBSplashAdView` 高 0 不可见、logo 常驻干等计时。同时① 美图 `externalIntel.splashEntries = []` 导致 `AdSkipFallbackEnabled` 默认关、Scout watcher 与 LAT 让路根本没启动；② S2T 被 `(ended == 0)` 门控饿死（12 轮模拟 0 次调用）；③ `resetWindow:animated:` 先被 `bad` 词表的 `animat` 误杀，即便放行也抢不过 close/skip 分；④ Manager 的 `+shareSplashAdManger` 等单例 getter 未被旧固定名列表覆盖。
  - **本轮改动文件（6 个）**：`Patches/FLEXingLaunchAdTerminator.h/.m`、`Patches/FLEXingUnitEngine.m`、`Patches/FLEXingAdIntelligenceEngine.m`、`tools/inference_mirror.py`、`tools/test_smartpacks.py`（Scout `.m` 与 `.fxpack` 未改）。核心措施：
    1. 双端推理 + 存量安装门禁扩展自毁谓词（`noti` 扩 `finish/loaded/complete`、开屏类 `viewdisplay`、`didfinishloading/didcompleteloading`）并拦截 setter 的无条件 `Skip`（`SelectorIsSetterName`）；模式匹配循环禁止 `skipVoid` 抢 setter，使其落到 `setBoolArgSafe`（`SetArgument NO`）。setter 的 `SetArgument` 参考正例（如 `setInterstitialPreLoad:`）完全不受影响。
    2. `FinishSplash` 改为 **S2 → S2T（无条件、冷却 1.2s）→ S1**；`ScoreEndSelector` 提前放行 `resetWindow`（31 分，置于 `animat` 等 `bad` 词表之前）、剔除 AppDelegate `on*` 回调接收器与 `notifydelegate/delay/playfinished/feedback/inappmessage` 噪声。
    3. Manager 发现补齐全局候选开屏 Manager 类扫描（`objc_copyClassList` 元数据过滤后枚举 `share*/default*` 0 参 `@` 元类方法，兼容 `shareSplashAdManger` 类拼写差异，并用返回实例类名校验过滤非开屏单例）。
    4. 新增**独立于 `AdSkipFallbackEnabled` 的规则级开屏收尾监视器** `FLEXingLaunchAdTerminatorNotifyLaunchRuleTouched`（`UnitEngine` L1 安装通过与 `MarkViewHiddenByRule` 开屏标记时唤醒，14s 有界，0.55s 调 `FinishSplash`，约 1.6s 推不掉执行 `ForceTeardownObstructionWindow` 走原生 `resetWindow`/`fire`/`onAdClose:`/`handleLaunchSplashDidFinish` 并 `obsWin.hidden = YES` 兜底露出首页），`Teardown` 一并停止。LAT 诊断新增 `ruleExitRuns` / `ruleExitEscalations`。
  - 离线 `python tools/test_smartpacks.py` **30,813 项断言全部通过、0 失败**，LOO 指标不变（44/53 = 83.0%、28/32 = 87.5%、44/44 = 100%、本 App 线索 88/88 = 100%）；另做函数/全局变量先声明后使用静态审计（0 问题）。**未在 Windows 做 macOS ObjC 真编译与真机验证，未执行 git commit/push**。

### v2.3（2026-12-25，包 `2.3.0`，插件 3.9.0，推理引擎 v2.3）

本阶段**直接修改原生项目代码**（不只是往扩展包塞情报）：`FLEXingAdIntelligenceEngine.m`、`FLEXingPackManager.m`、`build_smartpacks.py`、`inference_mirror.py` 与 `test_smartpacks.py`。扩展包格式与 `intelligence.version` 仍为 1（未新增 schema 字段）。

- **问题复盘（用户实测 `CQAdBaseAd` 的 `loadSession` 添加规则后信息流广告消失，但引擎从未推荐）**：
  1. 构建期 `hint_bundle_of` 把 `bundleIdentifier` 全部 `.lower()`，产出 `bundleHints` 的 67 个键全是小写；而 `knowledge.adClasses` 与运行期 `NSBundle.bundleIdentifier` 保留原始大小写（如 `com.feng.New.WPForumClient`），`PackManager` 又只用原始 `bundleID` 精确查 `rawHints[bundleID]`，导致这类 App 的**精确方法线索在运行期全部丢失**（且 LOO 的 `exclude_bundle` 按原始大小写比较也会漏排混合大小写键）。
  2. 推理引擎分支 B 把 `selectorPriors` 绑死在 `methodPatterns` 命中之后（`bestPatScore == 0` 先 return）；`loadSession` token 只有 `{load, session}`，19 条模式全不命中，先验 `[82,0,1,"nil",3]` 根本没机会参与。
  3. ADS 只按固定子串预筛并只扫类自身方法，不向上挖「声明了源头方法的广告基类」；同 `load` 用途桶去重还会让 `loadSession` 被 `loadAdForCache` 挤掉；智能识别中心用叶子类名评估父类方法导致规则类名错挂到子类。
- **修复与增强**：
  - `build_smartpacks.py`：`hint_bundle_of` 只 `strip()` 保留真实大小写，`bs_valid_hint_bundle` 允许大小写字母（仍排除 `com.apple.`/`com.flex.` 前缀，大小写不敏感判断）；`exclude_bundle` 改为忽略大小写比较（LOO 不漏排）；内置整合包版本升至 **`2.3.0`**（触发 `AutoSyncBuiltInPacks` 覆盖设备上的 `2.2.0`）。
  - `PackManager`：`_knowledgeForBundle:` 对 `bundleHints` 依次匹配原始 `bundleID`、`bundleID.lowercaseString`、忽略大小写匹配键与 `*`，旧小写包无需重装也能被新引擎读到；`knowledge` 三个 map 同步补小写回退。
  - 推理引擎 + Python 镜像：新增 B1 强画像先验直通（`ctxLevel == 2` 且无 block 参数，上限 88）与 B2 信息流源头推理（广告关键类因果门禁 + `session/feed/data/...` 源头语义 + 排除 VC/UIView + 排除 `@?` block 参数，`@`→nil、`B/c`→NO、`v`→Skip，上限 86）；精确 hint 与源头候选独立用途桶位。
  - ADS 广告基类上溯扫描（≤4 层非系统父类，规则落在声明基类自身）+ 智能识别中心声明基类候选（`mc.className = ownerName`、`groupTitle = "扩展包基类源头推理"`、标注覆写子类风险）。
- **内置包与测试**：先验 621、模式 19、线索 1,476、类类型 412、launchFlow 7 条、26 条 ABC 规则与 0 广告规则 / 0 网络规则均不变；gzip 体积变为 **38,337 B** / raw **222,277 B**；LOO 指标（83.0% 方法召回、87.5% 类覆盖、100% 动作兼容、本 App 线索召回 100%）保持达标；测试断言更新为 **30,491** 项全部通过（含 `CQAdBaseAd loadSession` 端到端正例、旧小写包回退、跨 App 泛化、普通业务类/VC/UIView/block 回调反例、大小写不敏感 LOO 排除与源码接线断言）。

### v2.2（2026-12-25，包 `2.2.0`，插件 3.9.0，推理引擎仍 v2.1）

- **新增 `intelligence.launchFlow`**：`schemaVersion` 与 `intelligence.version` 保持 1；支持 `version / windowSeconds / maxStageSkips / patterns / bundleProfiles` 白名单归一化、`_computeTargetBundlesForPack` 目标集合合并、`_knowledgeForBundle:` 多包合并（`result[@"launchFlow"]` 顶层输出）以及 `FLEXingPackLaunchFlowForBundle` / `FLEXingPackHasLaunchFlowProfileForBundle` C 接口与 `_statsForPack` 的 `launchFlowPatterns` / `launchFlowProfiles` 统计。
- **新增运行时 `FLEXingLaunchFlowSkipper.h/.m`**：`adGate`（返回 NO 不耗跳过预算）+ `stageEntry`（跳原实现并异步推进 completion block → delegate 完成回调 → 严格 0 参 homeTransition）+ 窄门禁 `presentViewController:` / `setRootViewController:` 拦截；支持顺序多套广告预算内连续跳过，全部钩子走 `FLEXingHookRegistry`，带 ABI/类型安全、去重、次数上限、窗口原子开关与「上次未稳定仅本次冷却一次、下次自动恢复」保护。只在 TWEAK 编译集编译一次。
- **接线**：`Tweak.xm` `%ctor` 早期开屏开关判断、`RuleInstaller` 安装 / 热重载调和 / adskipOnly / 安全模式 teardown / `uninstallAll`（刻意不进未准入 `_teardownAllModules` 清单）、`AdDiagnostics` 新增 `launchFlowSkipper` 报告段；管理端单 App 开关更名为「启动广告处理」并同步精确 profile 默认开启的 UI 显示与说明；包列表/详情页展示 launchFlow 模式数与精确画像 App 数。
- **内置包 `2.2.0`**：新增 7 条策展通用 `launchFlow` 模式（覆盖 4 种 role，含 `showKaiPingAd` 拆词模式），`bundleProfiles` 保持 `{}` 不伪造精确路由；体积变为 gzip 39,508 B / raw 222,222 B，先验/模式/线索/画像与 26 条 ABC 规则、0 广告规则、0 网络规则保持不变。
- **测试与审查加固**：`test_smartpacks.py` 新增 launchFlow Schema、Python 归一化/合并/匹配/开关镜像、正反例与源码接线/静态检查断言，总断言 **30,472** 项全部通过。代码复核阶段修正了两处运行时隐患：分词器误传已小写的 `selLower`（会导致 camelCase token 合并而匹配不到 `splash` 等词）改为传 `selName`；钩子 label 格式化 `%@` 误传 `const char *` 改为 `%s`。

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

### v2.4.0（2026-12-27，新收集去广告样本全量逆向升级）

- 输入：`Packs/collected_intel.json`（由 `Desktop/资料` 下 31 个单 App deb、1 个集成 deb `byg.iosios.net.advertisement_3.0`、5 个独立 dylib、151 个子目录 dylib、2 个 AdLayer `adlrules.json` 与 `patches.plist` 全量逆向提取，去重后 **247 个 dylib / 226 个 bundle / 377 组精确 hookPairs / 5 条 AdLayer 规则**）。解析覆盖 ar + control.tar/data.tar（gz/xz/bz2/lzma/zst）、XML/binary/OpenStep Filter plist、Mach-O 胖/瘦切片的 `__objc_classname`、`__objc_methname`、`__cstring`、`__cfstring` 与 nlist Logos 符号。
- 构建脚本新增 `load_collected_intel()` / `_collected_class_semantics()` / `apply_collected_intel()`：仅收有明确广告语义的精确类（过滤系统前缀、泛化短词与下划线噪音），按 `ad_type_for_class_name` 补 `bundleHints.c`；`bundleHints.m` **只收「精确 hookPairs 且 selector 已有实测/Flex3 先验支撑」**并经 `normalize_intel_rule` 校验的动作（80 条，权重 72，来源「逆向去广告包」），绝不臆造动作或 VIP/破解规则；`selectorPriors` 仅做支持度佐证。
- 安全不变量保持不变：`launchFlow.bundleProfiles` 仍 `{}`（不伪造未验证精确路由）、`methodRules` 仍仅 26 条 ABC 越狱规则、`networkRules` 为 0、通用越狱模板不设 `autoBundles`。
- 结果：adClasses 475→727、launchClasses 237→372、hintBundles 67→90、hintMethods 1,464→1,544、类类型 408→556；`python tools/test_smartpacks.py` **33,560 项断言全通过**（LOO 指标不变）。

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

### 15.6 改 `launchFlow` 模式或运行时跳过器

1. 通用模式改 `tools/build_smartpacks.py` 的 `curated_launch_flow()`；改完同步 `Shared/FLEXingPackManager.m` 的 `FLEXingPackNormalizeLaunchFlowBlock`（白名单字段、`returnChars`、`maxParams`、role 集合）与合并逻辑。
2. 运行期改 `Patches/FLEXingLaunchFlowSkipper.m` 时必须同步本文件 §4.3（匹配语义）与 §7.1（状态推进、去重/上限、窄门禁）；新增/修改模式子串时同步检查扫描预筛 `stagePre` / `gatePre`，避免模式能匹配但预筛漏掉。
3. 同步 `tools/test_smartpacks.py` 的 `normalize_launch_flow` / `merge_launch_flow` / `lf_pattern_match_one` 镜像与正反例（特别注意分词必须传原始大小写 selector）。开关优先级改动同步 §5.3、`FLEXingAppSettingsViewController` 文案与 `Tweak.xm` 早期判断。

### 15.7 发布前检查

- [ ] `python3 tools/build_smartpacks.py` 退出码 0，产物字节数与 §8.2 一致或已更新文档。
- [ ] `python3 tools/test_smartpacks.py` 全绿（当前 33,560 项断言）。
- [ ] 改动返回类型门禁时同步五处：`FLEXingTypeEncoding.m` 两个 `unsupportedReasonForTypeEncoding` 入口、`FLEXingRuleModel.m validationError`、`FLEXingAdIntelligenceEngine.m` 的 `FLEXingInferReturnIsBlock`（签名门禁 + 评估入口）、`FLEXingUnitEngine.m` 的 `method_copyReturnType` 兜底 / `_makeIMPForRule:` / `_makeFilterAdItemsIMPForRule:`、`tools/inference_mirror.py` 的 `is_block_return`；**返回 block（`@?`）的方法永远不可拦截**（返回 nil/空数组会让调用方调 block 崩溃）。
- [ ] 改 LAT S1/S2/S2T 或 Scout 钩子后，确认调用前有 `@try` 或重入保护、面包屑 trace（`launchterm.s1.call` / `s2t.call` / `s2.call` / `ruleexit.call`）仍在，且 `TrySingletonGettersOnClass` / `LATSplashManagerCandidateClasses` 仍跳过 `/System/Library/` 镜像类。
- [ ] `git status` 确认只提交源码、文档、重生成的 `.fxpack` 与 `build-manifest.json`，不含临时文件。
- [ ] 若改动越狱 C 层、规则 ABI 或 `launchFlow` 钩子 IMP/block 调用代码，在 macOS Theos / GitHub Actions 上完成真机编译与冒烟（重点覆盖冷启动跳过、顺序多套广告与显式关闭开关路径）。
