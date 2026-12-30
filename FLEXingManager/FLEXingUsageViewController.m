//
//  FLEXingUsageViewController.m
//  FLEXingManager
//
//  设置页的「使用说明」入口：完整功能说明文档，而不是弹窗式提示。
//  内容按当前代码逐项核对：写清每项功能的用途、入口和实现口径（怎么做、边界在哪）。
//

#import "FLEXingUsageViewController.h"
#import "FLEXingDesignSystem.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "../Shared/FLEXingShareCenter.h"

@interface FLEXingUsageViewController ()
@property (nonatomic, strong) UITextView *textView;
@end

@implementation FLEXingUsageViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"使用说明";
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAction
                             target:self
                             action:@selector(shareDocument)];

    self.textView = [[UITextView alloc] initWithFrame:self.view.bounds];
    self.textView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.textView.editable = NO;
    self.textView.selectable = YES;
    self.textView.alwaysBounceVertical = YES;
    self.textView.textContainerInset = UIEdgeInsetsMake(20, 18, 40, 18);
    self.textView.attributedText = [self documentText];
    [self.view addSubview:self.textView];
}

#pragma mark - 文档内容

- (NSAttributedString *)documentText {
    NSMutableAttributedString *document = [[NSMutableAttributedString alloc] init];

    UIFont *titleFont = FLEXingDSFontDocumentTitle();
    UIFont *headingFont = FLEXingDSFontHeading();
    UIFont *bodyFont = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    UIFont *codeFont = [UIFont monospacedSystemFontOfSize:14.0 weight:UIFontWeightRegular];

    void (^append)(NSString *, UIFont *, UIColor *, CGFloat) =
    ^(NSString *text, UIFont *font, UIColor *color, CGFloat spacing) {
        NSMutableParagraphStyle *style = [[NSMutableParagraphStyle alloc] init];
        style.paragraphSpacing = spacing;
        style.lineSpacing = 3.0;
        [document appendAttributedString:[[NSAttributedString alloc] initWithString:text
                                                                        attributes:@{
            NSFontAttributeName: font,
            NSForegroundColorAttributeName: color,
            NSParagraphStyleAttributeName: style,
        }]];
    };

    UIColor *primary = FLEXingDSColorTextPrimary();
    UIColor *secondary = FLEXingDSColorTextSecondary();

    append(@"FLEXing 使用说明\n", titleFont, primary, 6);
    append(@"本说明按当前构建的代码逐项整理：每项写清「用来做什么」「从哪进」「怎么实现、边界在哪」。版本号在「设置 → 关于 → 版本」查看。\n\n"
           @"先看整体结构\n"
           @"· 管理 App：固定四页「首页 / 测试台 / 导入导出 / 设置」，负责授权、配置、规则维护、导入导出与诊断。\n"
           @"· 目标 App 内的 FLEX 面板：负责运行时探查与造规则。FLEX → Globals 里并列五个入口「FlexPatch 规则」「FlexPatch — 导出AI分析包」「FlexPatch — 识别诊断」「FlexPatch — 规则检查」「FlexPatch — 网络规则」；底部工具栏的「ads」进入全局广告探索，「net」进入网络监控（实时 DNS / URL 探测与命中状态，支持搜索与多选批量拦截 / 允许 / 复制，点记录可一键加网络规则）；在视图层级里选中元素后可走快捷动作或「智能识别中心」。\n\n"
           @"再记住这几条工作口径\n"
           @"· 显式准入：从没在「应用加载」里勾选过、也没有规则的 App，启动时直接跳过，连 libFLEX 都不加载、不装任何钩子。首页右侧开关是总开关，同时写 FLEX UI 状态（Enabled）与去广告 / Hook 规则准入（PatchesEnabled），两者都开才显示「已启用」。\n"
           @"· 数据分两处：规则与偏好由管理 App 写共享文件；命中统计、启动追踪日志、本 App 的广告类族记忆、跳过坐标、识别 / 规则检查结果由注入进程写在目标 App 自己的容器，管理 App 通过枚举容器读取。广告类族记忆里的强标识类由管理 App 在启动 / 回前台时汇总出一份跨 App 只读的公共资料库（adlibrary.plist），注入进程只读它、仍不改写任何共享配置。\n"
           @"· 生效方式：改配置、勾选应用或改规则后，从后台彻底退出目标 App 再冷启动；仅切回前台不会重新加载。\n"
           @"· 没有安全模式：规则是否生效只由单 App 开关、总开关与逐条启停决定；旧版本留下的安全模式 / 暂停状态升级后自动清除。\n"
           @"· 所有「分享」统一走一个出口：自绘菜单里给出「系统分享面板（微信 / QQ / AirDrop / 拷贝）」「存储到『文件』App」「拷贝到剪贴板」三条通道；提示与二次确认也用自绘不透明卡片，避免被宿主 App 的透明导航栏或广告悬浮窗盖住。\n"
           @"· 兼容第一：插件绝不自动停用、改写或删除旧规则；旧动作、旧字段只做标注和只读兼容，schema 保持旧客户端能读的口径。\n\n"
           @"当前版本的主要能力：全局广告探索（14 维评分、45 秒深度扫描、一键清扫落盘）、启动广告处理（launchFlow 流程级跳过 + S0/S1/S2 + 备用跳过与位置记忆）、列表占位自愈（F6）、信息流数据层过滤与类族记忆、摇一摇 / 传感器互动广告可选屏蔽、越狱检测屏蔽（单 App 开关，点开即闪退的 App 也能进界面）、智能识别中心、智能扩展包（.fxpack）推理增强、AI 分析包与规则回导、多条件命中规则、WKWebView CSS 隐藏网页广告、独立网络规则与订阅，以及设置里的规则检查（含自动清理）。外部情报库默认空库、需自己导入；自定义域名拦截入口已下线。\n\n",
           bodyFont, secondary, 14);

    append(@"一、首页与应用加载\n", headingFont, primary, 4);
    append(@"用途：决定「插件对哪些 App 生效」，并集中看规则规模。\n"
           @"· 顶部状态卡显示运行状态、已授权 App、已启用方法规则、已启用网络规则（不显示规则总数）。已授权 App 指 FLEX UI 与规则准入都打开的 App 数量；方法规则含订阅导入的方法规则，网络规则含本地与启用订阅里启用的条目；下方另显示订阅数量与更新失败数。\n"
           @"· 「已添加应用」= 应用加载里勾选过的 ∪ 有规则的；勾选项即使一条规则都没有也显示（标「尚未添加规则」），有规则但取消勾选的也保留，避免找不到入口。每行副标题给出启用状态、规则数 / 启用数、Bundle ID；长按整行可拖动排序，顺序持久化、纯排序不触发目标 App 热重载，新 App 只追加到末尾。\n"
           @"· 右上角「+」进入「应用加载」页：可搜索已安装的第三方应用，点应用即勾选授权（已移除系统应用支持，列表不再包含系统应用）。取消勾选会同时关掉该 App 的规则准入；勾选后需从后台彻底退出目标 App 再打开。\n"
           @"· 呼出面板：三指长按屏幕约 0.5 秒，或在单 App 设置里选「自动打开」。设置页「应用列表 → 添加应用」可手动输入 Bundle ID，会同时打开 FLEX 面板、自动打开与规则准入；「全部关闭」只关闭所有应用的 FLEX 面板，补丁开关和规则保持原状。\n"
           @"· 首页图标在应用信息到位后异步加载并持久缓存，首页与测试台共用同一套图标加载器，不在 cellForRow 里同步访问系统图标服务。\n\n",
           bodyFont, secondary, 14);

    append(@"二、单 App 设置\n", headingFont, primary, 4);
    append(@"点应用进入单 App 设置，四区共 1 + 6 + 规则 + 1 行：\n"
           @"· 基本控制：FLEX 状态三段式「关闭 / 开启 / 自动打开」，对应 Enabled 与 AutoShow 两个持久化字段，修改即保存。\n"
           @"· Hook 与加载：\n"
           @"  Hook 引擎策略下拉三档「全部（L1+L2+L3）/ 方式一：Flex3 式（仅方法层 L1）/ 方式二：视图层（仅 L2/L3）」；FLEX UI 加载时机两档「App 界面就绪时（推荐）/ 首次手势触发时（更隐蔽）」。\n"
           @"  「启动广告处理」只属于本 App，没有全局总开关。开启后按优先级处理冷启动开屏：① 流程直达（LaunchFlowSkipper，消费扩展包 launchFlow 模式与本 App 方法线索，默认 12 秒窗口 / 8 次预算）；② S0/S1/S2 结束信号与规则收尾监视器；③ 备用点击与位置记忆（10 秒基准、最长 20 秒，识别跳过控件并合成点击，成功后自动学习坐标）。带精确 launchFlow bundleProfiles 画像的 App 默认开启流程直达；未设置时按外部情报库开屏条目决定默认值，手动覆盖优先。关闭开关会停用全部启动广告处理并清除本 App 已学习的位置；不写入常驻规则。\n"
           @"  「列表占位自愈」只属于本 App，默认开启，用于在尺寸层收掉「内容看不见、行还占着高度」的空白行；关闭后只隐藏广告、不再回收空白。\n"
           @"  「摇一摇 / 传感器跳转屏蔽」只属于本 App，默认关闭；开启后停止本 App 内 CoreMotion 启动调用并吞掉摇动手势，不写常驻规则，关闭 / 撤销授权 / 热重载即还原。会影响依赖传感器的正常功能，请按需开启。\n"
           @"  「越狱检测屏蔽」只属于本 App，默认关闭；开启后注入侧在目标 App 启动最早期安装屏蔽钩子（文件 / 路径 / 写入测试、越狱 URL Scheme 与 openURL、DYLD_* / JB_* / _MSSafeMode 环境变量、syscall 直调与 statfs / fork、sysctl P_TRACED、dyld 镜像名与 objc_copyImageNames、代理设置伪装、风险提示弹窗），不写常驻规则。它独立于规则授权：只开它、不授权去广告 / Hook 规则也能生效，专门解决带越狱检测的 App 点开即闪退、规则无从添加的问题；关闭 / 热重载即还原全部钩子。为保证 Swift / rootless App 稳定，不 hook ObjC 运行时 / dlsym / dladdr 等自举热路径，也不做启动期全量类扫描与按方法名自动替换（这类检测请用规则补充）。\n"
           @"  各开关与策略行点开都有用途与实现说明弹窗。\n"
           @"· 规则：显示本 App 的规则（置顶在前），行内开关直接启用 / 停用，点行进详情，左滑删除或置顶；「版本待复核」是只读标注（规则创建时的 App 版本与当前不同），不会自动停用、不改安装状态。点「选择」进入批量态，可启用 / 停用 / 删除 / 批量设置动作，也支持两指拖动多选。批量操作过的行有浅绿 / 浅红底色，单条拨开关后恢复常规底色。\n"
           @"· 备注：自由文本，离开页面时保存。\n"
           @"· 右上角「+」直接启动目标 App，并顺手把 FLEX 状态切到「自动打开」。\n\n",
           bodyFont, secondary, 14);

    append(@"三、测试台：规则维护与定位\n", headingFont, primary, 4);
    append(@"用途：按 App 整理规则、找出「到底哪条规则在起作用」。\n"
           @"· 顶部 App 图标滚轮只列出有规则的 App（本次运行内被删空的 App 保留到管理 App 下次冷启动），正中间为选中项；App 多到占满一屏时首尾相接循环滚动，少到占不满一屏时整组居中对称平铺；再点一次当前已选中图标直接启动该 App。默认停在最近添加规则的 App，此后按「规则内容指纹」感知哪个 App 的规则刚变过（本页 / 应用设置 / 导入 / 目标 App 内新建都算）并自动切过去，概况行提示几秒；搜索中和多选编辑中不抢焦点。滚轮下方可收起的 FLEX 快速开关与「首页 → 点 App → 基本控制」的 FLEX 状态共用配置，切换时只改 Enabled、保留自动打开与备注。\n"
           @"· 规则行固定三行：名称 / 值类型与目标（类名或 类名.selector，超长自动滚动）/ 动作 · 命中 · 条件 · 层级 · 安装状态。命中统计来自目标 App 本次运行，至少启动过一次并触发对应代码才增长，重启目标 App 后重新计数；安装状态为已安装 / 已装载·待触发 / 待安装 / 类未加载 / 方法不存在 / 签名不一致 / 未装上 / 未上报。\n"
           @"· 分组头右侧「…」菜单六项：倒序（非置顶规则按添加倒序排，勾选态自动记忆）、启用全部非置顶规则、关闭全部非置顶规则、半自动定位（有进度时显示「继续半自动定位（剩余 N 条）」）、导出该应用规则、删除该应用未置顶规则（确认弹窗写明删几条 / 保留几条置顶，只有置顶时提示无可删除规则）；后台检测到重复规则或装不上时额外出现「停用无效规则（N）」，二次确认后直接批量停用这两类规则（可随时再启用）。点分组头整行即可折叠 / 展开该 App，没有单独的展开菜单项。批量启停与半自动定位都不改置顶规则的启停状态。导出直接生成顶层规则数组的紧凑 JSON（省略默认字段、不缩进）并调起分享菜单。\n"
           @"· 半自动定位：用途是从一批说不清作用的规则里二分找出真正产生效果的那条。做法是：要求当前 App 至少 2 条非置顶规则，置顶规则保持原状；先启用全部非置顶规则，请你在目标 App 里确认「效果存在」再开始；每轮只启用候选的一半、停用其余，且必须等本轮状态落盘成功才弹下一轮（写盘失败给「重试保存 / 取消并恢复」）；你按「效果还在 / 效果消失」回答，候选相应收窄到启用组或停用组，直到只剩一条，就只保留这条启用、其余非置顶规则停用并保留。任何一轮可「转手动测试」（保留当前启停状态）或「取消并恢复」（还原开始前的启停）；之后在分组头菜单点「启用全部非置顶规则 / 关闭全部非置顶规则」视为结束定位，会自动清除该 App 的定位进度记录（含转手动记录）；候选规则被删除、置顶或移到其它 App 时自动停止并恢复可还原的状态。\n"
           @"· 左滑规则可删除、置顶 / 取消置顶（置顶后立即重排）；长按规则行弹出菜单可启用 / 禁用、创建副本、复制规则 JSON、删除，L2 规则另有「快速修改元素」子菜单（改为隐藏 / 透明 / 禁用交互）。分组头长按可拖动调整分组顺序，组内长按拖动可调整规则顺序并压平写回规则文件。多选沿用 iOS 原生交互：两指拖动或编辑态沿勾选框单指滑选，底部工具栏做批量启用 / 停用 / 删除 / 设置动作。\n"
           @"· 全站自研搜索框（测试台、应用选择、导出范围、类 / 方法选择器、全局类扫描、AI 关注目标）共用一套语法：空格分词按层级由外到内依次命中（可跳级、不可倒序），例如「feed table」；也可直接粘贴 A>B>C 祖先路径，大小写不敏感，单词时与原来的子串搜索一致。测试台搜索严格限定当前选中 App 的规则，切换滚轮会清空关键词；当前 App 0 命中而其它 App 有命中时，空态直接列出那些 App，点一行即切过去且保留关键词。FLEX 自带浏览器的搜索不接入。\n"
           @"· 类 / 方法选择器额外有搜索范围三档「类 / 组合 / 方法」（放在标题栏，默认组合）：类只按类名命中并进入该类完整方法列表；组合按「类名 → 方法名」分层命中并挂成树；方法只看方法名、平铺显示并带类名副标题。类详情页还可按「实例 (-) / 类 (+)」分段，FLEX 自带的类浏览器顶部另有「全部 / 方法」筛选；右上角「批量选择」可勾选多个方法一次生成多条规则。\n\n",
           bodyFont, secondary, 14);

    append(@"四、目标 App 内的入口与规则创建\n", headingFont, primary, 4);
    append(@"用途：在真实界面上定位元素 / 方法，把它变成可持久化、可启停的规则。\n"
           @"· FLEX → Globals 五个并列入口：「FlexPatch 规则」打开当前 App 的规则编辑器（当前应用配置 / 规则列表；点规则进详情，详情按基本信息 / 目标方法（高级）/ 动作 / 控制分区）；「FlexPatch — 导出AI分析包」导出分析树并回导 AI 规则；「FlexPatch — 识别诊断」导出几 KB 的判定证据，广告漏判先看这个；「FlexPatch — 规则检查」看每条规则命中后广告是不是真的消失了；「FlexPatch — 网络规则」进入当前 App 的网络探测与规则管理。\n"
           @"· FLEX 底部工具栏「ads」进入全局广告探索，「net」进入当前 App 的网络监控（实时探测记录、命中状态，搜索框可按域名 / URL / 命中状态过滤，右上角「选择」或两指按住记录拖动可多选批量拦截 / 允许 / 复制，单条记录可一键添加拦截 / 允许网络规则，右上角「规则」可进完整网络规则页，状态头显示拦截引擎诊断：是否授权、生效 / 拦截规则数、DNS 钩子与 NSURLSession 注入、WebView 规则是否就绪；「拦截…后缀」按基域名生成，如对 123456.xxx.com 生成后缀 xxx.com，覆盖该域全部子域名）。\n"
           @"· 在视图层级里选中元素后的动作菜单包含：隐藏这个元素（仅此处 / 所有同类）、设为透明、禁用交互、从父级移除（仅此一个）、隐藏元素（占位由 F6 自动回收，推荐）、自动清扫广告子视图、持久隐藏当前元素（抗复用）、智能识别中心、探测网页广告 → 存为规则 / 清除网页广告规则、完整编辑。旧的「隐藏 + L3 回收」只作为「旧版（不推荐）」高级入口保留。\n"
           @"· 规则动作共 19 个：L1 方法层（覆盖返回值、跳过原实现、修改参数、先调用原实现再覆盖返回值、过滤广告条目、自动清扫广告子视图、拦截广告插入点、触发结束 / 跳过、网页广告 CSS 隐藏）；L2 视图层（隐藏、透明并禁用交互、禁用交互、从父视图移除、持久隐藏、坍陷信息流 Cell 的 contentView 即 F5）；L3 布局层（约束 / frame / 行高归零）与域名拦截属于「弃用，仅兼容旧规则」，规则检查会标「旧动作」，插件不会自动停用或改写它们；域名拦截的 installer 恒传空名单 + NO。\n"
           @"· 返回类型与签名：L1 规则支持 BOOL / 整数 / 小数 / 字符串 / 对象 / nil / JSON 对象字面量（如 []、{} 或完整 JSON 字典）；`typeEncoding` 可写通配 `?` 跳过签名预检、按运行时真实签名分派；返回 block（@?）的方法永远拒绝安装。\n"
           @"· 命中条件：目的是让方法级规则只在指定条件下生效，避免误伤。一条规则可带最多 8 条条件，可设「全部满足 / 任一满足」，主体可以是 self 或第 N 个参数（含参数自身属性），比较方式含等于 / 不等于 / 包含 / 开头是 / 结尾是 / 大于 / 大于等于 / 小于 / 小于等于 / 为真 / 为假 / 为空 / 非空 / 类型是。看第 2 个以后参数、或第 1 个参数不是对象时，typed 包装拿不到参数，会自动改走转发引擎以兼容模式安装，无需任何开关。多条件不能无损降级时旧字段写哨兵（旧客户端读到的是一条永不匹配的条件，绝不退化成无条件生效）；被旧版管理 App 保存丢过条件的规则，当前编辑器会标「命中条件（已丢失）」并只读，真正的条件编辑分区尚未上线。\n\n",
           bodyFont, secondary, 14);

    append(@"五、智能识别中心\n", headingFont, primary, 4);
    append(@"用途：选中一个元素后，一次拿到「它是什么、父链与子树、能挂哪些方法、同类 SDK、有没有已有规则」。在 FLEX 里选中元素后点「智能识别中心」，从上到下六区：\n"
           @"· 概览：类名 / 位置 / 自身评分 / 兄弟关系；已有规则直接显示状态，可一键查看规则列表。\n"
           @"· 元素地图（父链 → 当前 → 子树）：点击 ⓘ 展开 / 折叠子节点，已加过规则的元素标「已添加」；扩展包识别到的关键元素会标注「🧠 扩展包关键元素识别」。\n"
           @"· 广告控制链（控件 → Target → Action）：仅有识别结果时显示；只读枚举 UIControl 的文案、Target 类与 Action selector，用来定位插入式广告的点击链。候选需二次确认才进入规则编辑器，绝不模拟点击、不自动落规则。\n"
           @"· 方法候选：只展示相关度最高的前 8 条，按元素 / 用途 / 控制力排序；「查看全部方法候选」复用同一份完整候选数组并显示「已添加 / 已停用」，规则热重载后自动同步。另有「查看动态方法候选」「查看类与 Framework 详情」入口。扩展包推理出的候选带置信度标记，只有 >= 90% 的非启动链高置信项才默认勾选，绝不自动安装。\n"
           @"· 全局类：主程序 / 内嵌 Framework / 广告 SDK 三组深度扫描，支持搜索、分批加载、扫描中随时停止；重复打开命中缓存，秒开。\n"
           @"· 广告 SDK：默认只显示当前 App 真实集成且尚未添加的预设，已添加的显示数量，停用过的可一键重新启用。\n"
           @"· 右上角「深度扫描」是有界行为观察：45 秒、0.5 秒采样（共 90 轮），在 App 内切换 2 个以上宿主页面，让跨页面 / 生灭 / 倒计时行为证据参与评分；点「停止观察」或退出页面立即结束，完成后自动重建报告。\n"
           @"· 联动与纠错：同一元素 / 方法 / 全局类 / SDK 添加过规则后再识别会标「已添加（启用中 / 已停用）」，重复添加不会产生重复规则，而是更新或重新启用。菜单里还有「运行验证（只读观察）」「撤销此规则（尝试恢复原状）」「明确标记为误判（仅记录反馈）」；只有在识别中心明确确认才写负样本，删除规则不会自动记为误判。\n\n",
           bodyFont, secondary, 14);

    append(@"六、全局广告探索（FLEX 工具栏 ads）\n", headingFont, primary, 4);
    append(@"用途：一次扫完当前 App 全部窗口的视图树与全局方法 / 数据控制点，把高置信广告项变成按 App 隔离的持久规则。\n"
           @"· 四个分区：视图控制点（高置信广告视图，默认全勾选）/ 全局方法·数据控制点（含启动、信息流关键点，权限更高）/ 潜在广告类（当前界面未出现的静态类名候选，默认不勾选、不参与顶部「全选清单」，滚到本区才出现「全选潜在类」，只勾本区尚未添加规则的候选，添加后新实例生效）/ 三类候选：视图 / 数据 / 配置（只读，各自置信度，不参与清扫，配置分组含广告配置改写逐路径审计与配置候选）。基础扫描分批进行，页头精简显示扫描状态、广告类数量与潜在广告类数量，可随时「停止」；清单支持两指拖动 / 编辑态沿勾选框滑选的原生多选，只有真正可清扫的行（未加入、非冲突、非低分 / 数据层 / 混合宿主、未命中启动抑制）才出现勾选框，已加入 / 仅停用 / 证据分区的行不出现勾选框。\n"
           @"· 评分用 14 维组权重：类名与 SDK 指纹、祖先链、内部元素配方、标准广告位尺寸、窗口层级、子树形态、兄弟复现、页面切换 / 倒计时时序、跨页面复现、文本、交互反射、采纳率历史，另有保护闸门；分档 30（疑似）/ 60（较高概率）/ 80（高置信）。业务正向词钳制 ≤40、保护名单精确类钳制 ≤15。只有 ≥80、无证据冲突、非临时 / 纯数据层的项进清单；宽内容宿主 / 混合容器会下钻到广告子视图锚点重新打分，Cell 内锚点只折叠 contentView，共用 Cell 类不生成类级规则。\n"
           @"· 右上角「深度扫描」：手动开启 45 秒有界观察窗（0.5 秒采样），采集宿主页面切换、广告生灭重载、倒计时递减和自动消失；点「停止观察」或关闭页面立即结束，不常驻、不改任何全局方法。完成后自动重扫并更新分档；未覆盖 2 个以上宿主页面时记「未采集」，不反向扣分。\n"
           @"· 底部「清扫选中」先确认，再即时隐藏并把规则按 bundleID 落盘（备注 [全局广告探索]、名称前缀 全局广告清扫 ·）；启动 / 插屏广告先试跳过、失败再隐藏，若存在真正的开屏根除点则并入方法级 L1 规则（该抑制只针对当前界面出现的视图项，潜在广告类勾选后仍会生成类级规则）。清扫保存后立即重算「已加入」状态、清掉已加入行的勾选并同步刷新页头与分区标题里的「已加入 N」，完成弹窗会列出已有规则被跳过 / 无法生成被跳过的条数。清扫采纳与删除规则会写进独立的采纳率历史，同一指纹样本 ≥2 次才参与后续评分。规则页 / 方法选择器 / 独立管理 App 增删启停后，探索页自动刷新「已加入 / 已停用」标记并保留当前勾选。撤销功能已移除，想回退请到测试台或单 App 设置删除对应规则。\n"
           @"· 外部情报库（点页头空白处打开「外部情报」菜单）：默认空库，插件不内置任何第三方 App 专属规则。「从文件导入 JSON / plist」支持原始 FLEXing.ExternalAdRules/v2 与归一化 FLEXing.ExternalAdLexicon/v1，只取通用 SDK 类名、带广告标签且绑定 bundle 的类名、数据层模板与广告配置键，跳过越狱检测 / 破解 / 会员开关，也不会把原始 selector 列表直接变成可执行规则；执行型外部规则默认关闭，只生成停用草稿，需在规则页逐条核对后启用。菜单里还有「根据导入情报生成停用草稿规则…」「查看数据出口观察…（只读，定位广告数据从哪个方法 / 模型进入页面）」「查看情报文件路径」，以及对导入过 adConfigKeys 的 App 开关「广告配置改写」（把服务端广告开关置 0，可随时关闭；显式关闭时下一次 JSON 解析才生效）。\n"
           @"· 配置候选与列表观察：dataFlow 只读观察 JSON 解析路径得出「配置候选」，点一下确认后按路径形状改写（带下标的 path 只用于展示 / 停用 / 审计，匹配用声明路径），取消后该路径不再改写；「刷新数据 / 配置候选」只重读数据出口、列表观察与配置改写审计，不重扫视图。证据分区里的列表运行时观察对当前可见列表的 dataSource / delegate 装只读钩子，记录 indexPath → Cell → 模型、行数变化与点击，到期经钩子仲裁自动摘除。\n"
           @"· 右上角还有「备用跳过」与「摇一摇:关/开」快捷按钮，分别与单 App 设置的「启动广告处理」「摇一摇 / 传感器跳转屏蔽」共用配置；备用跳过可「恢复默认（清除本 App 覆盖）」。\n\n",
           bodyFont, secondary, 14);

    append(@"七、启动广告处理（流程级跳过 + 备用跳过 + 位置记忆）\n", headingFont, primary, 4);
    append(@"用途：在没有规则、也没开 FLEX 面板时，给冷启动开屏广告提供一条可选处理链路；有规则时与规则协同。\n"
           @"· 只有单 App 开关，没有全局总开关：单 App 设置「Hook 与加载 → 启动广告处理」，ADS 页右上角「备用跳过」是同一配置的快捷入口。只开它、关掉 FLEX 面板与规则也能工作：不加载 FLEX UI、不装规则、不改任何已落盘规则，也不落盘成常驻规则。\n"
           @"· 处理层次（按优先级）：① 流程级直达（FLEXingLaunchFlowSkipper）：消费扩展包 intelligence.launchFlow 的四类定位角色——adGate（开屏准入判断，直接返回 NO 走宿主原生无广告分支）、stageEntry（阶段入口跳过）、completion（结束回调特征）、homeTransition（0 参回首页路由），以及 App 精确 bundleProfiles 方法地图；阶段入口跳过后异步按序执行安全 completion block → 未进首页则调 delegate 完成 / 失败回调 → 0.12 秒后仍未进首页再调 homeTransition，支持多套开屏顺序衔接；另配 presentViewController: / setRootViewController: 窄门禁。默认 12 秒窗口 / 8 次预算。\n"
           @"  ② S0/S1/S2 与规则收尾监视器：拦截已知 SDK 开屏加载 / 展示、推进倒计时与调用结束方法；规则隐藏开屏后的收尾监视器由规则命中或开屏视图被隐藏直接唤醒，不依赖本开关。\n"
           @"  ③ 备用点击与位置记忆：冷启动 10 秒窗口（最长 20 秒）内，UILabel / UIButton 文字 setter 与 UIView 入窗事件钩子即时触发（延迟到下一 runloop 等视图入窗），另有每 0.3 秒一次的有界扫描兜底；文本采集覆盖 UIKit 属性、自定义组件 KVC、CATextLayer.string、无障碍文案四条通道。触发手段包含合成触摸、第三方自定义手势投递、WKWebView 脚本、Vision OCR、IOKit HID，均有进程内次数上限；进程启动 3 秒内绝不对网页执行 JavaScript，这段窗口由 OCR / HID 覆盖。\n"
           @"· 注入总闸：所有代点通道只在提升层级 / 广告类名窗口，或主窗口中当前可见、位于最上层、铺满 ≥85% 整屏且带广告语义的容器子树内生效，并排除反馈 / 举报 / 分享等业务动作控件；任一滚动容器在拖动 / 减速 / 跟踪时一律不注入，避免误点信息流里的横幅关闭按钮。\n"
           @"· 命中后进入 pending 验证：下一轮复核锚点是否真的消失，确认成功才收尾并换族重试，打偏一次不会永久停掉后续识别。\n"
           @"· 与规则同时作用于启动广告时：规则隐藏 / 透明 / 移除命中开屏本体、顶层开屏 VC 或开屏窗口后，备用跳过立即让路——不再点击、OCR 或按记忆抢跑，也不把规则的效果记成自己跳成功或写坐标记忆；只补一次 S1/S2 结束信号（规则只藏视图时 App 往往还在等倒计时）。规则动作「触发结束」与 S1 结束层共用已结束对象登记，同一对象只调一次结束方法；开屏 SDK 加载拦截（S0）与规则钩到同一个方法时经统一钩子仲裁链安装与卸载。\n"
           @"· 位置记忆 = 自动学习 + 自动纠错：开关打开期间每次验证成功都把按钮坐标追加进历史（归一化坐标 + 屏幕尺寸 + 方向，最多 12 个点），打偏的坐标永不固化。下次冷启动按历史自动决定这一击怎么走：位置几乎不变就记忆与识别交替（连续 3 次记忆后强制 1 次纯识别核对）；位置隔几次变一次就按历史找 2~4 的周期并预测下一点；找不到规律就只用识别、不按记忆盲点。识别通道始终全程兜底，新坐标自动追加，位置漂移可自愈。\n"
           @"· 关闭这个 App 的开关会全部停用启动广告处理，并自动清除它已学习的位置，重新打开时从识别开始重新学习，不需要单独的手动清除入口。排查：启动 trace 里看 launchflow.* / adskip.* / launchterm.*（如 adskip.learned.* 的 decide / probe / unstable / tap / save / miss）。\n\n",
           bodyFont, secondary, 14);

    append(@"八、列表占位自愈与信息流广告\n", headingFont, primary, 4);
    append(@"· 列表占位自愈（F6）：用途是收掉「广告已经看不见、行却还占着高度」的空白行。它不认广告、不依赖规则，只看整行是否确实什么都看不到，在尺寸层走四条通道：collection self-sizing 的 preferredLayoutAttributesFittingAttributes:、UITableView 自适应行高的 systemLayoutSizeFitting:、布局直接给尺寸的 collectionView:layout:sizeForItemAtIndexPath:、delegate 直接给行高的 tableView:heightForRowAtIndexPath:。规则 / 兜底隐藏亲手藏掉行内容的瞬间会直接登记成「已确认空白」，下一帧高度归零；连续判空才收紧、内容一出现立刻还原，行记录带 45 秒存活期与 cell 类名校验。加载中（菊花 / 刷新控件 / skeleton 类）、整屏单页翻页器、可缩放图片行一律放行；单容器坍陷上限 12 行。默认开启，只有单 App 开关；无启用规则时不启动，关闭或卸载规则时已改过的视图 hidden / alpha / 交互状态与坍陷的行都会被还原。\n"
           @"· 信息流数据层过滤：比隐藏更彻底，直接把「喂给列表的数组」里的广告条目剔掉，列表根本不为它建行。接管几类返回数组的出口（IGListBindingSectionController 的 item 级、IGListAdapterDataSource 的 section 级、业务适配器的 generate*ListViewData:），判据只认硬证据：驼峰边界上的 AD 整词与广告 SDK 前缀，刻意不用 recommend / banner / sponsor 这类宽松词；Swift 模型 KVC 全失败时按模型类名兜底，判宽了会误删正常内容。规则动作「过滤广告条目」的广告字段可用 KVC 字段列表，留空为学习型默认；组合条件写 ALL:字段=值,字段。数据层结论按类名做两层缓存（纯类名硬证据永不失效，整链结论随记忆版本号作废重算），命中路径无锁。\n"
           @"· 信息流视图兜底隐藏：给「类名带广告语义且不是 Cell」的 UIView 族根装 didMoveToSuperview 类级钩子，一旦进入带 contentView 的 Cell 子树就隐藏自己，行高交 F6；广告 Cell 类一律跳过。共用 Cell 时优先用 F5 折叠 contentView，绝不写 Cell 自身的 hidden / alpha / userInteractionEnabled，避免复用带走状态。\n"
           @"· 启动广告的时间层控制点：倒计时 / setter / 请求或预加载命名进入方法控制点识别；void 的 tick / countDown 计时驱动不生成建议（会冻住开屏），但立刻结束类动作保留。开屏判定不绑死独立窗口：整屏、不在滚动列表、带跳过 / 倒计时，或类名命中开屏命名即归为启动广告分组；只有几何 / 形态证据、无任何语义 / SDK / 文本 / 跳过证据的候选只留观察档。\n\n",
           bodyFont, secondary, 14);

    append(@"九、广告类族记忆（公共资料库）\n", headingFont, primary, 4);
    append(@"用途：同广告位换样式子类（大图 / 竖图 / 视频 / 图集 / 各渠道变体）时按类族父链直接命中，不再依赖词表，也不必每次导分析包。\n"
           @"· 证据只有三类：类名硬证据（数据层确实剔掉过广告条目）、全局清扫里用户逐条确认执行过的广告类、旧版本手动标记。测试台批量加的规则不算证据——那类规则常常连作用都不确定，拿它扩宽自动判定会把误判固化。规则安装绝不写入记忆。\n"
           @"· 本 App 记忆写在目标 App 自己的容器（…admemory.plist）；跨 App 公共资料库是共享文件（com.github.devnoname120.flexing.adlibrary.plist），由管理 App 在启动 / 回前台时把各 App 记忆里的强标识类汇总写入，注入 App 只读。公共库只收强标识类：Swift 模块限定名（含「.」）、已知广告 SDK 类前缀、数据层类名硬证据；短通用类名只在本 App 生效，避免跨 App 重名误伤。\n"
           @"· 判定顺序：本 App 白名单（「这不是广告」）优先级最高，自身或父层命中即否决；其次是本 App 确认类与公共库确认类（都沿父链命中族根）。\n"
           @"· 不再有设置「记忆」分区和「广告类族记忆」管理页：作为自动积累的公共资料，后台学习、后台生效，没有显式开关或入口。写入与汇总在目标 App 下次冷启动时生效。\n\n",
           bodyFont, secondary, 14);

    append(@"十、摇一摇 / 传感器广告与越狱检测屏蔽\n", headingFont, primary, 4);
    append(@"用途：识别并可选屏蔽靠加速度计、陀螺仪、设备运动或系统摇动手势触发「摇一摇跳转」的互动广告；同时提供开关式越狱检测屏蔽，解决带检测的 App 一开就闪退、规则无从添加的问题。\n"
           @"· 识别：ADS 全局探索按「广告语境 + 运动 / 传感器语义」识别 App 自身镜像里的摇一摇广告类，并补扫停止传感器监测 / 摇动触发的入口，并入方法控制点清单；智能识别中心与 AI 分析包（顶层 motionAd）同步给出 signals / triggers / shieldEnabled / recommendations。系统类 CMMotionManager 不属于广告类，禁止对其生成规则。\n"
           @"· 摇一摇可选屏蔽：默认关闭，单 App 开关（设置 → 单 App → Hook 与加载 →「摇一摇 / 传感器跳转屏蔽」，或 ADS 页右上「摇一摇」按钮即时切换，配置键 AdMotionShieldEnabled）。开启后只在本 App 进程内把 CMMotionManager 的加速度计 / 陀螺仪 / 设备运动启动入口置空，并吞掉 UIResponder -motionEnded:withEvent: 的摇动手势；不写常驻规则、不拦广告展示，关闭 / 撤销授权 / 热重载即还原全部钩子。会影响本 App 内依赖传感器的正常功能，请按需开启。\n"
           @"· 越狱检测屏蔽（App 通用）：默认关闭，单 App 开关（设置 → 单 App → Hook 与加载 →「越狱检测屏蔽」，配置键 JailbreakShieldEnabled）。探针按检测面分类维护成声明式目录（Shared/FLEXingJailbreakProbes.m：隐藏路径 / 词、URL Scheme、镜像词、环境变量、弹窗关键词），不绑定具体 App；开启后注入侧在目标 App 启动最早期武装屏蔽：① 文件与路径：NSFileManager 存在性 / 可读写 / 可删除 / 目录枚举（路径与 URL）/ 子路径 / 属性 / 文件系统属性 / 符号链接 / 创建文件，NSURL 可达性与资源值，NSString / NSData 写入测试，C 层 stat / lstat / stat64 / lstat64 / access / faccessat / fstatat / fopen / opendir / open / openat / readlink / realpath / statfs / chdir / syscall 直调；目录枚举结果（readdir / readdir_r 与 NSFileManager 返回数组）同步过滤 cydia / sileo / dpkg / apt / substrate 等越狱条目，对内置目录的越狱根与包管理器、越狱工具与 ssh / apt / dpkg 痕迹、旧越狱产物、注入 / hook 框架、rootless 工具、逆向工具、沙盒写入测试路径返回不存在或失败；② 环境与运行态：getenv 与 NSProcessInfo.environment 去掉 DYLD_* / JB_* / JBROOT / _MSSafeMode / _SafeMode / ROOTHIDE / ROOTLESS / SHELL，sysctl / sysctlbyname 清 P_TRACED，statfs(\"/\") 伪装只读，fork / system / popen 返回失败；③ 镜像与代理：_dyld_get_image_name（占位系统库名，不改索引 / 计数 / header / slide）与 objc_copyImageNames 隐藏越狱 / 注入镜像，CFNetworkCopySystemProxySettings 与 connectionProxyDictionary 返回空代理设置；④ 风险弹窗：标题或正文命中风险关键词的 UIAlertController / UIAlertView 不弹出；⑤ 命中可观测：被拦截的探针只做原子计数，启动后汇总成 jbshield.hits 写入启动 trace，注入诊断详情显示「越狱屏蔽命中」；⑥ 自定义：设置页越狱屏蔽说明里「自定义隐藏路径…」可补新探针（共享键 JailbreakShieldExtraPaths，逗号分隔，4~160 字符，最多 100 条），无需改代码。该开关独立于规则授权：只开它、不授权规则、不加载 FLEX UI 也能生效；不写常驻规则，关闭 / 热重载即还原全部钩子。稳定性：不 hook objc_getClass* / NSClassFromString / objc_getClassList / class_getImageName / dlsym / dladdr / dlopen / posix_spawn 等运行时自举热路径，不做启动期全量类扫描与按方法名自动替换（App 自身越狱命名方法、代理 / VPN 检测方法、随机命名检测方法请用规则补充）。不处理服务端风控、设备指纹、强完整性 / 证书校验、inline SVC 直调、内核版本指纹与硬件级检测；检测面矩阵与探针维护见 Docs/JAILBREAK_SHIELD.md。\n\n",
           bodyFont, secondary, 14);

    append(@"十一、智能扩展包（.fxpack）\n", headingFont, primary, 4);
    append(@"用途：给 ADS 全局广告探索与智能识别中心提供「识别与推理情报」——selector 先验、方法模式、类画像与 App 线索，提升找到广告关键元素与关键方法的确定性，而不是塞几千条预置 Hook 规则。\n"
           @"· 入口：管理 App「导入导出」顶部「智能扩展包」（与订阅管理并列），支持路由 flexing://packs；普通规则导入里误选 .fxpack 或 FLEXing.Pack/v1 JSON 会自动转入扩展包安装预览，不污染本地规则。已安装列表只保留每个包的总开关，不进入详情子页、不设按 App 生效开关。\n"
           @"· 内置整合包 flexing-smart-pack-cn.fxpack（包版本 2.5.1）：随 deb 装进 FLEXingManager.app/SmartPacks/，其 intelligence + knowledge 已由 tools/build_smartpacks.py 同步生成 Shared/FLEXingBuiltInPackData.h 编译进二进制，作为 ADS / 智能识别中心的常驻基线，不依赖管理端安装或开关；包内规则落盘与 C 层路径隐藏仍只由已安装且总开关开启的包驱动。postinst 预写共享目录与初始索引，管理 App 启动时后台自动对齐版本并默认开启（保留用户手动关闭的状态）。\n"
           @"· 内容：580 个 selector 先验、27 个方法模式（含 8 条 xapp-* 跨 App 复用知识：5 条越狱检测形态抽象 + 3 条 226 个 App 逆向语料广告控制点模式，整词匹配、与策展模式去重）、1,483 条线索、727 个广告类 / 372 个开屏类画像、9 条 launchFlow 通用模式（bundleProfiles 为空）、2 条通用越狱模板定义、21 条通用 C 路径；0 条方法规则、0 条网络规则、0 个按 App 专属越狱画像。知识按「同类事件特征形态 → 通用解法」表达，任意 App 出现同类真实类/方法签名即复用或关联发散，不按 bundleId 锁死。\n"
           @"· 推理增强：ADS 与智能识别中心输出带置信度与依据的建议，只有 >= 90% 的非启动链高置信项才默认勾选，绝不自动安装；安全门禁拦截生命周期、布局 / 约束、VIP / 支付、静音与关闭/退出类动作 selector（adClose / closeAd / dismissAd / splashAdClosed: / handleSkipVideo 等，跳过它们会让广告关不掉），参数与返回类型经完整 typeEncoding 解析与签名预检，不对 tick / countdown void 方法做 Skip。\n"
           @"· 启停：带 intelligence 的推理包安装即推荐开启，开启只增强推荐、不自动 Hook 任何广告方法；不含推理模型的纯规则包安装后默认关闭。已安装扩展包只设总开关，知识对所有已授权注入的 App 通用；对某 App 生效还需该 App 已授权注入。外部包内预置规则归属 subscriptionID = pack:<id>，手动删过的规则升级不复活，卸载只删本包归属规则。\n"
           @"· 安全边界：不包含 VIP / 会员 / 付费破解，不内嵌 dylib，不执行脚本。格式规范、运行原理与离线构建命令见仓库 Docs/SMART_PACKS.md；重建与测试脚本为 tools/build_smartpacks.py 和 tools/test_smartpacks.py。\n\n",
           bodyFont, secondary, 14);

    append(@"十二、AI 分析包与规则回导\n", headingFont, primary, 4);
    append(@"用途：把当前界面的结构、类、数据与规则规范整理成一份可离线交给 AI 的树形 JSON，并回导 AI 生成的规则。\n"
           @"· 入口 FLEX → Globals →「FlexPatch — 导出AI分析包」。采集页字段固定为：关注目标（可「选取当前页面 UI」或「搜索添加类」）、一句话描述、在 JSON 中嵌入截图、文本脱敏（手机号 / 邮箱 / 证件号）、扫描类引用关系（额外耗时、可取消）；另有「记录生命周期基线」「列表运行时观察 30 秒」两个多阶段采集按钮，它们是动作、不是采集字段。编辑描述时键盘上方有「完成」，可点空白 / 拖动收起。\n"
           @"· 输出是单个树形 JSON（schemaVersion 3，兼容 2），不是压缩包：完整视图树、全部已加载类索引、关注类的完整方法与成员、ViewController 内部对象、规则规范与正反示例。广告链路类会自动补全（关注类的整个广告类族与所在广告模块的全部类，类索引标 inAdChain）；关系证据包含 evidenceSummary / evidenceFusion、listStructures、dataFlow、lifecycle、controlChains、ruleEffects、fullPageAdSlots、motionAd，详细类按分类别配额收录。分阶段采集，页面显示阶段进度、耗时，可随时取消，带超时与硬预算；不联网、不上传，绝不 object_getIvar 解引用任意 ivar（唯一例外是 Cell 类链上 strong / copy 属性的后备 ivar），集合递归有界、视图树分批让出主线程。\n"
           @"· 同页右上角「导入规则」回导 AI 生成的 rules.json，但必须基于本页刚导出的分析树：校验器会重查类 / 方法 / typeEncoding / 视图树节点和规则字段，且要求输出与本地规则导出完全同构（顶层数组、数值枚举、schema=1、固定字段名），不接受旧版 envelope、字符串枚举或 AI 自定义字段。导入预览可逐条勾选，高风险动作需二次确认；AI 规则一律默认禁用，请在目标 App 真机逐条验证后手动启用。普通规则导出不受影响，仍是原 JSON + 统一分享出口。\n"
           @"· fullPageAdSlots 会标出「广告独占翻页器一页」的结构并注明 F6 不适用：页槽位由 pageDataSource 决定，隐藏 / 归零 / F6 都收不掉，别再堆隐藏规则；插件不提供通用整页跳过能力。\n\n",
           bodyFont, secondary, 14);

    append(@"十三、网页广告与信息流随机广告\n", headingFont, primary, 4);
    append(@"网页广告：在 FLEX 里选中元素后的动作菜单点「探测网页广告 → 存为规则」，用刚才点选的屏幕坐标做一次只读 DOM 命中探测（返回精确 CSS 选择器、rect、outerHTML 片段，最长 3 秒兜底），确认后生成「网页广告隐藏（WKWebView DOM）」规则，靠 evaluateJavaScript: 注入 CSS 隐藏，新 WebView 另挂 document-start UserScript，规则修改近乎即时生效；「清除网页广告规则」可一键清掉。启动 3 秒窗口内只登记延迟任务、不执行 JavaScript（已验证的崩溃防护），3 秒内的 H5 开屏由 OCR / HID 通道覆盖；域名探测与自定义域名拦截入口已下线，探测不会自动写名单、也不会自动开启拦截。\n\n"
           @"信息流随机广告与普通内容共用一个 Cell 类和同一个数据源时，优先按下面的顺序处理：\n"
           @"1. 找广告标记 getter（如 isAd、isAdvertisement），覆盖返回值为 NO。\n"
           @"2. 找数据源 getter（如 items、dataList、models），使用「过滤广告条目」，按 isAd / adType 等 KVC 字段剔除广告，行数会同步减少，不会留空行。\n"
           @"3. 广告 SDK 容器（GAD、穿山甲、优量汇等）可用「自动清扫广告子视图」或智能识别中心的「广告 SDK」预设；共用 Cell 时优先用探索页生成的 F5 折叠规则。\n"
           @"4. 最后才考虑改行数或数据源方法，容易造成错位或滑动崩溃。\n"
           @"注意：Swift 非 NSObject 模型、私有字段名不匹配、App 直接读 ivar 时，过滤可能无效；隐藏后残留的空白行交给 F6 在尺寸层收掉。\n\n",
           bodyFont, secondary, 14);

    append(@"十四、网络规则与订阅\n", headingFont, primary, 4);
    append(@"网络规则与方法 Hook 规则完全分离：独立的数据模型、存储文件与执行引擎，入口在「导入导出 → 网络规则」分页，以及 FLEX 工具栏 net / Globals「FlexPatch — 网络规则」。\n"
           @"· 类型与动作：域名、域名后缀、关键词、IP/CIDR、URL 正则、Hosts；动作拦截 / 允许；支持优先级（数值越大越优先，默认 100）、去重键与 App 作用域（留空或 * = 全部 App）。匹配优先级：优先级高者优先 → 同优先级允许先于拦截 → 类型精确度（域名 > Hosts > URL 正则 > 后缀 > 关键词 > IP/CIDR）。\n"
           @"· 域名后缀：example.com 同时匹配自身与全部子域名；一键「拦截此域名后缀」按基域名（eTLD+1）生成，如对 123456.xxx.com 生成 xxx.com，覆盖该域全部子域名（支持 com.cn / co.uk / com.hk 等二级公共后缀）。\n"
           @"· 三层执行：DNS 层（getaddrinfo / gethostbyname，命中返回 EAI_NONAME）、URL Loading 层（NSURLProtocol + NSURLSessionConfiguration protocolClasses 钩子，命中返回合成 204 空响应）、WebView 层（WKContentRuleList 子资源拦截，主框架导航命中直接取消；url-filter 按 WebKit 语法校验，不支持的 URL 正则只跳过 WebView 层，仍由前两层生效）。\n"
           @"· 多格式解析：Loon / Surge / Shadowrocket 模块、Surge DOMAIN-SET / RULE-SET / Quantumult X list、Clash / Mihomo YAML、AdGuard / AdGuard Home、hosts（含 RouterOS AdList）、Dnsmasq / SmartDNS、mosDNS / geosite、sing-box JSON 都会按内容自动识别并映射为对应规则类型；.mrs 二进制规则集暂不支持，会提示改用 YAML / Classical 文本或远程 URL 订阅；订阅下载支持 gzip 自动解压。\n"
           @"· 订阅：添加 / 更新订阅时自动区分类型——网络规则进网络规则库；方法规则（FLEXing 规则 JSON / Flex3 patches.plist）进方法规则库并标记为「订阅」，在「测试台」对应 App 下可见；同一份订阅同时包含两者时分别导入。订阅详情显示网络 / 方法条数，可分别查看、左滑删除；删除记录记入订阅，后续更新不恢复，可在详情里「清除已删除记录」。支持到期自动刷新（启动 / 回前台 / 每分钟检查），失败保留旧规则并 15 分钟后重试。\n"
           @"· 联网权限：管理 App 以非常规方式安装，系统可能不会在「设置 → 蜂窝网络 / WLAN」里列出 FLEXing。设置页「网络权限」分组显示蜂窝数据权限状态并提供「刷新网络权限」（重新登记权限并触发授权询问）；订阅下载失败时按当前权限状态给出可操作步骤。\n\n",
           bodyFont, secondary, 14);

    append(@"十五、导入导出与分享\n", headingFont, primary, 4);
    append(@"路径：底部「导入导出」页，规则导入 / 导出 / 复制全部集中在这里，其它页面不再放重复入口；本页下拉可刷新规则。页面顶部是「订阅管理」与「智能扩展包」两个独立入口，下方用「方法规则 / 网络规则」分段控件分页展示：\n"
           @"· 方法规则分页（4 行）：从剪贴板导入规则、从文件导入规则、导出本地规则（文件）、复制规则 JSON 到剪贴板。\n"
           @"· 网络规则分页（6 行）：网络规则管理（新增 / 编辑 / 启停 / 删除）、网络规则匹配测试、从剪贴板导入网络规则 / 订阅、从文件导入网络规则 / 订阅、导出网络规则与订阅（文件）、复制网络规则 JSON 到剪贴板。\n"
           @"· 从剪贴板导入规则：支持规则 JSON（顶层数组、单个规则对象、或 {\"rules\": [...]}）、Flex3 patches.plist 文本。\n"
           @"· 从文件导入规则：选 .json / .json.gz / .plist 文件，复用同一条解析链路（.json.gz 按文件头自动解压），并自动识别是方法规则还是网络规则；误选 .fxpack 会转入智能扩展包安装预览。\n"
           @"· 导出本地规则（文件）：先弹出范围选择页，默认「全部本地规则」，直接点「导出」生成 FLEXingRules-日期.json；切到「仅指定 App」后可勾选一个或多个已有规则的 App（搜索框用空格分层语法），只选一个时文件名带 App 名称，多选时带数量。内容始终是顶层规则数组，与「从文件导入规则」完全兼容，可原样导回。导出为紧凑 JSON：省略与缺省值相同的字段、不缩进（读回值不变，体积约为完整字段 + 缩进的一半）；导出页「导出选项」还能开启 gzip 压缩，输出 .json.gz，体积通常只有原来的 1/10 左右，Flex 导入时按文件头自动解压，其它工具需先解压。\n"
           @"· 复制规则 JSON 到剪贴板：复制全部本地规则（同样是紧凑 JSON），适合直接粘贴保存。\n"
           @"· 导入预览：逐条勾选（全选 / 取消全选），显示来源、条数、覆盖条数与自动跳过的无效条数；按同 UUID 或同目标合并去重并保留本地的启停与置顶状态，确认后统一合并写入，不会「导入即覆盖」。\n"
           @"· 用 FLEXing 打开进入导入预览：在「文件」App、微信 / QQ 等来源里选「用其他应用打开 → FLEXing」，或打开 flexing://import 路由，文件会先复制进共享收件箱，再由管理端自动判定类型并直接弹出预览 / 确认页——方法规则进入可逐条勾选的导入预览页、网络规则 / 订阅弹确认框、智能扩展包弹三选一安装确认、无法识别时可选「按方法规则 / 按网络规则」强制导入；默认不会把外部文件直接写进规则库。设置页「用 FLEXing 打开自动落盘」打开后才改为自动合并（新方法规则默认停用）；本页手动「从文件导入」同样走预览。也可以把规则文件存到「文件 → On My iPhone → FLEXing → Import」，再打开 FLEXing 进入导入预览，不依赖系统「打开方式」列表。\n"
           @"· 分享：所有分享统一走自绘菜单，提供「系统分享面板（微信 / QQ / AirDrop / 拷贝）」「存储到『文件』App」「拷贝到剪贴板」三条通道；系统面板点「更多」若在本机不稳，用「存储到文件」更省事。\n\n",
           bodyFont, secondary, 14);

    append(@"十六、设置与诊断\n", headingFont, primary, 4);
    append(@"设置页共五区：\n"
           @"· 默认规则（3 行）：Hook 引擎策略（全部 / 仅方法层 / 仅视图层）、FLEX UI 加载时机（界面就绪 / 手势触发）、用 FLEXing 打开自动落盘（默认关，外部打开先进入导入预览逐条确认）。前两个是「新 App 未单独设置时的默认值」，可在单 App 设置里覆盖。启动广告处理 / 列表占位自愈 / 摇一摇屏蔽 / 越狱检测屏蔽都只有单 App 开关，没有全局总开关。\n"
           @"· 应用列表（2 行）：输入 Bundle ID 添加应用、一键关闭所有应用的 FLEX 面板（补丁开关不变）。\n"
           @"· 网络权限（2 行）：蜂窝数据权限状态、刷新网络权限（系统设置列表里找不到 FLEXing 时点这里）。\n"
           @"· 数据与诊断（4 行）：本地规则文件路径、偏好设置文件路径（点行即复制路径）、规则检查、注入诊断。注入诊断按每次冷启动自动列一条结果（时间到秒 · App · 注入成功·规则条数 / 已跳过·原因 / 注入中断，同一排单行），点开看 L1 成功与未装上、L2-L3 注册和本次启动步骤；已跳过默认折叠。启动 trace 恒开、无需开关，单文件超 400 行 / 256KB 触发裁剪并按整行边界保留最近 300 行。页尾「排查」给出概览、路径自检、trace 文件清单与最近 3 个文件的末尾 30 行日志。\n"
           @"· 关于（2 行）：版本（第二行给出编译者与编译日期）、本使用说明（右上角分享按钮可导出全文）。\n\n"
           @"规则检查（也可从 FLEX → Globals 进入，管理 App 这里是跨全部 App 视图）：显示每条规则的注入 / 装载状态与命中效果。视图层命中后 0.6 秒回看那个视图，给出有效 / 空白（藏住了但行还占高）/ 无效（命中后仍看得见），空白或无效会再等 2.4 秒复查；「全部 App」页以「规则库 ∪ 审计结果 ∪ 命中统计」并集展示并问题优先排序。方法层没有「某个视图不见了」的样本，改用三类证据：直接效果（过滤条数、拦截次数、清扫个数、结束方法调用）、返回值对照（0 参数 BOOL 纯谓词抽样比原实现与改写值）、屏幕旁证（命中后 0.6~2.4 秒窗口是否仍有可见广告语义视图），据此显示有效 / 疑似有效 / 疑似无效 / 仅命中。命中只证明钩子跑过，不等于有效；检查只观察、不改规则，详情页给出逐项证据数字与解释。\n"
           @"自动清理：右上角「清理」菜单提供①自动清理无效规则：列出启用中且被判为「持续无效 / 方法层疑似无效 / 视图层无效占多数」的规则，确认后可选择「仅停用（推荐）」或「删除规则」，并同步移除这些规则对应的检查与命中记录；弃用的旧动作只标注不纳入自动清理。②清理已删除规则的残留记录：把规则库里已不存在的 UUID 从检查 / 命中记录中剔除。③清空检查记录：清除当前范围（当前 App 或全部 App）的检查与命中记录，规则本身不受影响。\n\n"
           @"识别诊断（FLEX → Globals）：几 KB 的判定证据 JSON，回答「哪个类被当成广告、哪个数据出口剔了几条、哪些类像广告但没被覆盖、哪些旧动作已弃用」，广告漏判时先看它，不必导几十 MB 的分析包。管理 App 启动即装未捕获异常处理，异常名 / reason / 前 12 帧调用栈写进启动 trace 日志。\n\n",
           bodyFont, secondary, 14);

    append(@"十七、常见问题\n", headingFont, primary, 4);
    append(@"· 规则显示「本次未命中」：目标 App 尚未触发该代码，或规则加完后相关界面没有再次出现；想确认有没有用，去规则检查看命中后广告是否真的消失，方法层还要看效果证据。\n"
           @"· 修改规则 / 开关后无变化：确认目标 App 已从后台彻底退出再冷启动，且应用总开关处于打开状态；启动广告处理只在冷启动窗口工作；公共广告类资料库由管理 App 启动 / 回前台时汇总，目标 App 下次冷启动读到。\n"
           @"· 隐藏后仍留空行：优先用「过滤广告条目」或探索页生成的 F5 折叠规则，不要只隐藏视图；列表空白行由「列表占位自愈」在尺寸层收掉。整页广告位（翻页器独占一页）属结构性留白，F6 不处理，别再堆隐藏 / 归零规则。\n"
           @"· 一堆规则不知道哪条有用：测试台分组头「…」→「半自动定位」，按提示在目标 App 与测试台之间来回几轮；中途随时可转手动测试或取消并恢复。\n"
           @"· 测试台规则顺序不对或置顶没生效：分组头「…」菜单里的「倒序」带勾选态且自动记忆；置顶规则始终在最前，置顶操作后会立即重排；拖动排序会写回规则文件。\n"
           @"· 多条件规则在编辑器里改不了：当前编辑器对多条件只显示摘要，真正的条件编辑分区尚未上线；旧口径的两行条件仍可编辑。\n"
           @"· 想用别人整理好的广告规则：插件默认空库，到探索页「外部情报」从文件导入 JSON / plist；导入只用于候选发现与停用草稿，需逐条核对后启用。智能扩展包内置的推理基线只提供识别与推理情报，不直接写入广告拦截规则。\n"
           @"· 升级 App 后规则失效：类名或方法名可能已变化，单 App 设置会只读标「版本待复核」，用智能识别中心或全局广告探索重新定位。\n"
           @"· 某些 App 里 FLEX 完全不出现：检查 roothide 是否对该 App 关闭了 tweak 注入（此时启动 trace 日志里连 ctor.reached 都没有，改插件侧配置无法解决）；也确认 FLEX UI 加载时机与 FLEX 状态。\n"
           @"· 启动广告处理点歪或按钮换了位置：先确认本 App 的开关已打开；记忆会自动学习与纠错，连续几次不稳定就退回只用识别，也可以把本 App 的开关关掉再打开（关闭即清除学习记录）重新学。若规则已命中开屏本体 / 开屏窗口，备用跳过会主动让路，属于预期。\n"
           @"· 摇一摇还是会跳转：确认单 App 的「摇一摇 / 传感器跳转屏蔽」已开启（ADS 页右上按钮应显示「摇一摇:开」）；它只在本 App 生效，且不会拦截广告展示本身。\n"
           @"· 带越狱检测的 App 点开就闪退 / 进不了界面：在单 App 设置「Hook 与加载 → 越狱检测屏蔽」打开开关（默认关闭，独立于规则授权，不需要先加规则），再从后台彻底退出该 App 重新冷启动；仍闪退时先看注入诊断是否有本次启动记录、启动 trace 里有没有 jbshield.start，再考虑服务端风控、设备指纹或完整性校验等屏蔽范围之外的检测。\n"
           @"· 找不到「自定义域名拦截」：该入口已下线，网页广告请用 CSS 选择器隐藏，规则动作里的域名拦截只为兼容旧规则保留。\n"
           @"· 分享面板点「更多」闪退：已定位（本进程拿不到 GPU，系统画 App 图标时在 CoreImage 里调空指针），已自动接管成软件渲染，无需设置；也可以用「存储到『文件』App」绕开系统面板。\n"
           @"· 「用 FLEXing 打开」列表里没有 FLEXing / 打开后没反应：越狱下 LaunchServices 常沿用旧记录，先注销再重注册（uicache -u /Applications/FLEXingManager.app && uicache -p /Applications/FLEXingManager.app && killall lsd SpringBoard；roothide 路径不对时用 $JBROOT/Applications/FLEXingManager.app 或 uicache -a -f，uicache -i com.github.devnoname120.flexing.manager 可核验）；部分 App 会按 UTI 过滤「打开方式」，先把文件存到「文件」App 再分享；仍不通就用「文件 → 存储到文件 → On My iPhone → FLEXing → Import」后打开 FLEXing。启动 trace 里搜 manager.import.probe.* / manager.import.received / manager.import.drain 可定位是系统没投递还是读取/界面就绪问题。\n"
           @"· 需要完整日志或判定证据：目标 App 的 FLEX → Globals →「FlexPatch — 识别诊断」导出判定证据；规则检查看注入状态与效果证据，并可用右上角「清理」自动处理无效规则。\n\n",
           bodyFont, secondary, 14);

    append(@"示例：过滤信息流广告\n", headingFont, primary, 4);
    append(@"数据源：NSArray *items = [dataManager feedItems];\n"
           @"规则：FLEXingRuleActionFilterAdItems，广告字段：isAd,adType\n",
           codeFont, secondary, 6);

    return document;
}

#pragma mark - 分享

- (void)shareDocument {
    NSString *text = self.textView.text ?: @"";
    if (text.length == 0) {
        FLEXingShowNotice(@"没有可分享的内容", @"使用说明还在生成，请稍后重试。");
        return;
    }
    FLEXingPresentShareMenu(self, self.view, @[text], text, @"FLEXing 使用说明", nil);
}

@end
