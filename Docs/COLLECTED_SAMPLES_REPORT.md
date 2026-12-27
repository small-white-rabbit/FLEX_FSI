# 收集样本逆向整理报告

> 样本来源：`C:\Users\YH\Desktop\资料`（只读分析，未移动/删除原文件）｜ 整理日期：2026-12-27

## 1. 总览

- 顶层文件 **38** 个：deb 31、dylib 4、json 2、plist 1；
  子目录 `注入去广告整理150多` 含独立 dylib **151** 个。
- deb 解包 + 独立 dylib 合并后按 SHA256 去重：**247 个唯一 dylib**（两份切片 arm64/arm64e 或相同二进制已合并）。
- Filter/AdLayer 提取目标 Bundle ID：**226 个**；精确 Logos hookPairs **344 组**；
  精确类名 295 个、候选类名 1788 条、选择器 4020 个；AdLayer 视图规则 **5 条**。

### 逆向方法

1. **deb 解包**：纯 Python 解析 `ar` 归档与 `control.tar.*` / `data.tar.*`，支持 `gz` / `xz` / `bz2` / `lzma` / `zst`（zstd 无内容长度帧用流式解压）。
2. **Filter plist**：同时支持 XML plist、binary plist (`bplist00`) 与旧式 OpenStep ASCII plist（`{ Filter = { Bundles = ( ... ); }; }`），按 dylib 同名配对提取 `Bundles` / `Executables` / `Classes`。
3. **Mach-O 逆向**：解析胖/瘦 Mach-O 的 `LC_SEGMENT_64` / `LC_SYMTAB` / `LC_LOAD_DYLIB`，抽取 `__objc_classname`、`__objc_methname`、`__cstring`、`__cfstring` 与 nlist 符号；
   从 `_logos_method$_ungrouped$<类>$<方法>` / `_logos_orig$...` 还原精确 hook 类与选择器（并剥离 Itanium C++ 修饰尾缀），对 strip 过的 dylib 从 `__cstring` 还原候选广告类名。
4. **AdLayer JSON**：解析 `com.adlayer.rule-package` 的 `applications[].rules[]`，提取命中的广告视图类、所属控制器、窗口类与祖先链。

## 2. 分类清单

### 2.1 集成型通用去广告包（1 个，210 个唯一 dylib）

- `byg.iosios.net.advertisement_3.0_iphoneos-arm64.deb`（6,356,766 B）：`byg.iosios.net.advertisement` / `广告终结者-Rootless` / v3.0 / `iphoneos-arm64`
  内含 420 个 dylib 文件 + 210 个 Filter plist（rootless/roothide 双路径各一份，去重后 210 个唯一 dylib），其中 `killads.dylib` 为多 App 汇总 hook，其余按 App 一一对应。
  子目录 `注入去广告整理150多` 的 151 个 dylib 全部是本包或单 App deb 中同名 dylib 的重复副本（SHA256 已去重）。

### 2.2 单 App 专用 deb（30 个）

| 文件 | Package | 名称 | 架构 | dylib | 目标 Bundle |
| --- | --- | --- | --- | --- | --- |
| `12306-0.7-隐根版-去冷启动开屏广告.deb` | `com.yourname.12306noad` | 12306NoAd | `iphoneos-arm64e` | 2 | `cn.12306.rails12306` |
| `123云盘-隐根版.deb` | `com.colorblack.pan123noads` | 123PanNoAds | `iphoneos-arm64e` | 2 | `com.mfcloudcalculate.123networkdisk` |
| `360手机卫士-roothide.deb` | `com.colorblack.shouji360noad` | 360Shouji-NoAd | `iphoneos-arm64e` | 2 | `com.qihoo.360mobilesafe`, `com.qihoo360.mobilesafe`, `net.qihoo.360mobilesafe` |
| `byg.iosios.net.instagramnoads-rootless_1.3-5_iphoneos-arm64.deb` | `byg.iosios.net.instagramnoads-rootless` | Instagram 去广告-Rootless | `iphoneos-arm64` | 2 | `com.burbn.instagram` |
| `com.huami.bilinoads_1.0.1_iphoneos-arm64e.deb` | `com.huami.bilinoads` | 哔哩哔哩 BiliNoAd | `iphoneos-arm64e` | 4 | `tv.danmaku.bilianime` |
| `com.huami.kugounoad_0.1-1_iphoneos-arm64e.deb` | `com.huami.kugouNoAD` | 酷狗 NoAd | `iphoneos-arm64e` | 4 | `com.kugou.kugou1002` |
| `com.huami.wbnoadss_1.0.1_iphoneos-arm64e.deb` | `com.huami.wbnoadss` | 微博 WBNoAds | `iphoneos-arm64e` | 4 | `com.sina.weibo` |
| `com.kuan.noads_1.0_iphoneos-arm64e.deb` | `com.kuan.noads` | 酷安 NoAd | `iphoneos-arm64e` | 4 | `com.coolapk.app` |
| `com.level3tjg.redditfilters_1.1.7_iphoneos-arm64e.deb` | `com.level3tjg.redditfilters` | RedditFilter 去广告 | `iphoneos-arm64e` | 4 | `com.reddit.Reddit` |
| `com.looha.ad.terminator_1.0.0-1_iphoneos-arm.deb` | `com.looha.ad.terminator` | AdTermin | `iphoneos-arm` | 2 | — |
| `dongfangcaifu-Roothide.deb` | `com.colorblack.dongfangcaifu.nostartad` | DongFangCaiFu-NoStartAd | `iphoneos-arm64e` | 2 | `com.eastmoney.iphone` |
| `IT 之家-隐根-1.1.deb` | `com.colorblack.ithomenoads` | ITHome No Ads | `iphoneos-arm64e` | 2 | `com.ruanmei.ithome` |
| `JianXunNoLaunchAd-越狱版.deb` | `com.colorblack.jianxunnolaunchad` | JianXun No Launch Ad | `iphoneos-arm64` | 2 | `com.tipsoon.app` |
| `nsurlqadlog_1.3.3_iphoneos-arm64e.deb` | `nsurlqadlog` | NSURL去广告-roothide | `iphoneos-arm64e` | 2 | `com.feng.New.WPForumClient`, `com.taobao.fleamarket`, `com.taobao.taobao4iphone` |
| `QQ阅读-去开屏广告-隐根-roothide.deb` | `com.colorblack.qqreader.nosplash` | QQyuedu_NoAd | `iphoneos-arm64e` | 2 | `com.tencent.qqreaderiphone` |
| `万能钥匙 roothide.deb` | `com.colorblack.masterkeynoads` | wannengyaoshi-NoAd | `iphoneos-arm64e` | 2 | `com.wifi.masterkey.lite` |
| `下厨房-0.8-隐根版.deb` | `com.colorblack.xcfnoad` | XCFNoAd | `iphoneos-arm64e` | 2 | `com.xiachufang.recipe` |
| `凯迪仕-去多种弹窗及悬浮-1.0.1-Roothide-.deb` | `com.colorblack.kdsnoads` | 凯迪仕去广告 NoAds | `iphoneos-arm64e` | 2 | `com.kaidishi.lock` |
| `叮咚买菜-roothide.deb` | `com.colorblack.dingdongcleaner` | Dingdongmaicai-NoAd | `iphoneos-arm64e` | 2 | `com.mmbang.neighborhood` |
| `小熊油耗-roothide-隐根版.deb` | `com.colorblack.xiaoxiongyouhao.nosplashad` | 小熊油耗 NoAd | `iphoneos-arm64e` | 2 | `com.momomobile.butterfly` |
| `小白学习打印-1.15.0-roothide.deb` | `com.colorblack.xbnoads` | 小白学习打印 NoAds | `iphoneos-arm64e` | 2 | `com.xbxxhz.box` |
| `屏蔽开屏摇一摇1.0+beta1.deb` | `com.colorblack.shakeadblocker` | ShakeAdBlocker | `iphoneos-arm` | 2 | `com.apple.UIKit` |
| `懂车帝-9.0.4-隐根-0.2.deb` | `com.colorblack.dongchedinoad` | 懂车帝去开屏广告 | `iphoneos-arm64e` | 2 | `com.ss.ios.auto`, `com.ss.iphone.article.automobile` |
| `有道云笔记-0.10-隐根版.deb` | `com.colorblack.youdaoyunbiji` | youdaoyunbiji-NoAd | `iphoneos-arm64e` | 2 | `com.youdao.note.iphone` |
| `百度地图-隐根版-适配21.15版.deb` | `com.colorblack.baidumapadblock` | BaiduMapAdBlock | `iphoneos-arm64e` | 2 | `com.baidu.map` |
| `美团外卖-去开屏-roothide.deb` | `com.colorblack.meituanwaimai.nosplashad` | Meituan_waimai_NoAd | `iphoneos-arm64e` | 2 | `com.meituan.itakeaway` |
| `联通智家-8.2.0-0.4-隐根版.deb` | `com.colorblack.liantongzhijianoad` | Liantongzhijia-NoAd | `iphoneos-arm64e` | 2 | `com.chinaunicom.WoApp` |
| `腾讯手机管家-隐根版.deb` | `com.colorblack.tencentguanjia.nosplash` | TencentGuanjia-NoSplash | `iphoneos-arm64e` | 2 | `com.tencent.mqqsecure` |
| `虎牙直播-13.2.70-隐根版.deb` | `com.colorblack.kiwinoad` | KiwiNoAd | `iphoneos-arm64e` | 2 | `com.yy.kiwi` |
| `高德地图-1.0.1-去中间升级弹窗-NoAD-roothide.deb` | `com.colorblack.amap.nosplashad` | Gaode-NoAd | `iphoneos-arm64e` | 2 | `com.autonavi.amap` |

### 2.3 独立 dylib（顶层 4 个）

| 文件 | 大小 | 目标 Bundle / 性质 | 关键发现 |
| --- | --- | --- | --- |
| `TransocksNoAd.dylib` | 107,792 B | 无 Filter（全局/需按名推断） | 候选类: ATAdManager, Ad, Ads, AdsManager, Alert |
| `XrkNoAd.dylib` | 107,008 B | 无 Filter（全局/需按名推断） | 候选类: Alert, AppOpenAd, CommonRemind, Dialog, LaunchAd |
| `淘宝去广告.dylib` | 254,224 B | 无 Filter（全局/需按名推断） | 类: DownloaderManager, DownloaderManagerImg, INITNILPreference, INITNILPreferenceCell, INITNILPreferenceCellStyleValue；候选类: LinkCellIdentifier, ProductVersion |
| `腾讯视频-去开屏.dylib` | 105,699 B | 无 Filter（全局/需按名推断） | 候选类: QADSplashSDK |

### 2.4 全局 / 跨 App 防护样本

- `屏蔽开屏摇一摇1.0+beta1.deb` → `ShakeAdBlocker.dylib`（Filter `com.apple.UIKit`）：Hook `CMMotionManager` 的 `startAccelerometerUpdates` / `startDeviceMotionUpdates` / `startGyroUpdates` 系列，禁用摇一摇触发开屏广告。
- `com.looha.ad.terminator_1.0.0-1_iphoneos-arm.deb` → `AdTermin.dylib`（1.27 MB，无 Filter）：基于 `NSURLSession`/`CFHTTPMessage`/`CFStream` 拦截广告网络请求。
- `nsurlqadlog_1.3.3_iphoneos-arm64e.deb` → `qadlog.dylib`：面向 `com.feng.New.WPForumClient`、`com.taobao.taobao4iphone`、`com.taobao.fleamarket` 的 NSURL 广告日志/规则面板。
- `TransocksNoAd.dylib` / `XrkNoAd.dylib`：通用视图名模式消解（`AT*|GDT*|GAD*|*Splash*|*Interstitial*|*AdView*|*BannerAd*|*AppOpenAd*` 等），非单 App 专用。
- `微信广告.dylib`（集成包内）：匹配 `advert_group|getadvert|getAdPreloadData|ad_posid|_ads_|/ads_|advertisement_` 等微信广告数据键。
- `byg.iosios.net.instagramnoads-rootless_1.3-5_iphoneos-arm64.deb`：单独分发的 Instagram 净化包（`com.burbn.instagram`），其 dylib 与主集成包不同。

### 2.5 AdLayer（Flex4Beta）视图规则 JSON（2 个）

| 文件 | Bundle | 规则数 | 动作 / 关键广告类 |
| --- | --- | --- | --- |
| `中国移动-Flex4Beta-cn.10086.app-Rules.adlrules.json` | `cn.10086.app` | — | `hide` · `UIView`（隐藏 UIView，appVersion 12.0.2） |
| `中国移动-Flex4Beta-cn.10086.app-Rules.adlrules.json` | `cn.10086.app` | — | `activateControl` · `UIButton`（启动自动跳过 UIButton，appVersion 12.0.2） |
| `中国移动-Flex4Beta-cn.10086.app-Rules.adlrules.json` | `cn.10086.app` | — | `collapse` · `UIView`（隐藏 UIView，appVersion 12.0.2） |
| `汽车之家-Flex4Beta-com.autohome-Rules.adlrules.json` | `com.autohome` | — | `hide` · `AHADLaunchView`（隐藏 AHADLaunchView，appVersion 11.87.4） |
| `汽车之家-Flex4Beta-com.autohome-Rules.adlrules.json` | `com.autohome` | — | `hide` · `AHOpenADView`（隐藏 AHOpenADView，appVersion 11.87.4） |

另有 `patches.plist`（935,841 B）与现有逆向库 `Flex_4/资料/_reverse/patches.plist` MD5 完全一致（`07c8d9827df74a41d4d19f9f7ce26e18`），无需重复入库。

## 3. 重点逆向发现

- **12306**：`cn.12306.rails12306` → `AdvertisService` / `BonSplashAD` / `BeiZiUnifiedSplash` / `BeiZiCacheRouter` / `BeiZiRenderViewModel` / `MTBookTicketHomeTopADView`，精确 hook 14 组（如 `BeiZi_showSplashWithAdView:`、`getAnyCacheAdWithModel:`、`picSkipTime`、`videoSkipTime`）。
- **腾讯视频**：独立 `腾讯视频-去开屏.dylib` 直指 `QADSplashSDK` 的 `displaySplashWithSelectionItem:isHotLaunch:params:`、`showColdLaunchSplashIfNeeded:linkAdBridgeBlock:`、`showHotLaunchSplashIfNeeded:`。
- **360 手机卫士**：`MSAdSplash` / `SEHomePendantPresenter` / `SEHomePromotionPresenter` + `loadAndShowInWindow:` / `reloadPromotionData`。
- **汽车之家（AdLayer）**：`AHADLaunchView`、`AHOpenADView`（isolatedWindow `AHPromptWindow`，`AHLaunchViewController`）。
- **中国移动（AdLayer）**：`CMStartViewController` 上的全屏启动遮罩 `UIView` 与自动跳过 `UIButton`（`cn.10086.app`，v12.0.2）。
- **酷安**：`kuanhook.dylib` 命中 `ABUSplashAdLoader` / `BUSplashAdView` / `isAdValid` 等聚合广告 SDK 准入方法。
- **广告 SDK 指纹**：新批次为 `reverse.baidu`/`csj`/`gdt`/`ksad` 各补充 2~4 个精确类，便于运行时识别。

## 4. Bundle → 逆向情报映射总表（226 个）

| Bundle ID | dylib 数 | 精确类 | 候选类 | 选择器 | 精确 hookPairs | 来源 dylib |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| `CtClient` | 2 | 0 | 1 | 4 | 0 | CtClient, 中国电信去广告 |
| `Tiger.GoodClock.GoodAlarm` | 1 | 0 | 1 | 8 | 0 | OK闹钟Crack |
| `cn.10086.app` | 2 | 3 | 5 | 11 | 0 | ZGYDAdKiller, 中国移动去广告 |
| `cn.10086.mobileClouds` | 1 | 0 | 1 | 9 | 0 | 移动云盘hook |
| `cn.12306.rails12306` | 2 | 7 | 2 | 44 | 14 | 12306NoAd, 铁路12306NoAds |
| `cn.bevol.bevolApp` | 1 | 0 | 1 | 5 | 0 | 美丽修行 |
| `cn.damai.iphone` | 1 | 0 | 2 | 2 | 0 | dmhook |
| `cn.etouch.ecalendar.ipad` | 1 | 0 | 18 | 12 | 0 | 中华万年历去广告 |
| `cn.thepaper.paper` | 1 | 0 | 0 | 8 | 0 | 澎湃新闻 |
| `cn.xiaochuankeji.tieba` | 1 | 0 | 4 | 4 | 0 | 最右 |
| `cn.xiaochuankeji.zyspeed` | 1 | 11 | 0 | 14 | 11 | 最右极速版NoAds |
| `com.1010jiajiao.----` | 1 | 0 | 28 | 8 | 0 | 作业精灵Hook |
| `com.178.nga` | 1 | 0 | 0 | 5 | 0 | killads |
| `com.360buy.jdmobile` | 1 | 0 | 12 | 10 | 0 | 京东 |
| `com.Qting.QTTour` | 1 | 0 | 0 | 5 | 0 | killads |
| `com.SGAI.ShiftAssitantToAppStore` | 1 | 0 | 1 | 14 | 0 | 倒班 |
| `com.ainuo.weedingManager` | 1 | 0 | 2 | 1 | 0 | 大师兄 |
| `com.alimama.moon` | 1 | 0 | 3 | 4 | 0 | 淘宝联盟去广告 |
| `com.alipay.iphoneclient` | 1 | 0 | 3 | 3 | 0 | 支付宝 |
| `com.ants.videoToMp3` | 1 | 1 | 0 | 4 | 4 | MP3转换器Crack |
| `com.atebits.Tweetie2` | 1 | 23 | 2 | 692 | 0 | 推特去广告 |
| `com.atebits.Tweetie2.NoAds` | 1 | 23 | 2 | 692 | 0 | 推特去广告 |
| `com.autohome` | 1 | 5 | 0 | 5 | 0 | killads |
| `com.autonavi.amap` | 3 | 2 | 12 | 257 | 0 | AMapNoSplashAd, GDDTHookByX, 高德地图去广告 |
| `com.babytree.pregnancy` | 1 | 0 | 1 | 3 | 0 | 宝宝树 |
| `com.baidu.BaiduMobile` | 1 | 0 | 4 | 4 | 0 | 百度 |
| `com.baidu.Wenku` | 1 | 0 | 0 | 6 | 0 | 百度文库 |
| `com.baidu.map` | 2 | 2 | 4 | 16 | 6 | BaiduMapAdBlock, 百度地图 |
| `com.baidu.netdisk` | 4 | 3 | 79 | 130 | 3 | BaiDuWangPanAdKiller, DPNoAds, netdiskNoAds, 百度网盘 |
| `com.baidu.tieba` | 4 | 24 | 53 | 794 | 0 | BDTBnoad, puretieba, 百度贴吧, 百度贴吧去广告 |
| `com.baidu.tieba.1` | 1 | 24 | 2 | 689 | 0 | 百度贴吧去广告 |
| `com.baidu.tieba.x` | 1 | 24 | 2 | 689 | 0 | 百度贴吧去广告 |
| `com.baidu.tieba1` | 1 | 24 | 2 | 689 | 0 | 百度贴吧去广告 |
| `com.baidu.youavideo` | 1 | 0 | 25 | 36 | 0 | ykxchook |
| `com.ballpure.News` | 1 | 0 | 4 | 7 | 0 | 懂球帝 |
| `com.baobaoaichi.imaicai` | 1 | 0 | 1 | 1 | 0 | XiaoXiangadkill |
| `com.bd.iphone.super` | 1 | 7 | 2 | 411 | 0 | PPXNoAds |
| `com.bd.iphone.superPropipi` | 1 | 7 | 2 | 411 | 0 | PPXNoAds |
| `com.bilibili.inter` | 1 | 0 | 25 | 35 | 0 | BiliNoAds |
| `com.bjlc.luckycoffee` | 1 | 0 | 2 | 11 | 0 | 瑞幸咖啡 |
| `com.boc.BOCMBCI` | 1 | 0 | 1 | 1 | 0 | 中国银行去广告 |
| `com.burbn.instagram` | 1 | 8 | 2 | 468 | 0 | InstagramNoAds |
| `com.cainiao.cnwireless` | 1 | 0 | 0 | 11 | 0 | 菜鸟去广告 |
| `com.cbn.app` | 1 | 0 | 1 | 9 | 0 | 中国广电 |
| `com.ccb.ccbDemo` | 1 | 0 | 51 | 10 | 0 | 建行Hook |
| `com.ccb.longjiLife` | 1 | 0 | 51 | 10 | 0 | 建行Hook |
| `com.cebbank.ebank` | 1 | 0 | 31 | 12 | 0 | 光大银行屏蔽越狱 |
| `com.chelaile.lite` | 1 | 0 | 4 | 24 | 0 | 车来了 |
| `com.chinaunicom.WoApp` | 1 | 1 | 0 | 20 | 4 | liantongzhijiaNoAd |
| `com.chinaunicom.mobilebusiness` | 2 | 0 | 1 | 13 | 0 | ZGLTAdKiller, 中国联通去广告 |
| `com.chowjoe.wp2free` | 1 | 0 | 3 | 6 | 0 | 壁纸Hook |
| `com.citicbank.creditspace` | 1 | 0 | 0 | 3 | 0 | dkkjhook |
| `com.cn.EducationalWisdom` | 2 | 0 | 2 | 6 | 0 | killads, 大师兄 |
| `com.cntv.cctvcom` | 1 | 0 | 1 | 10 | 0 | ysxwhook |
| `com.codoon.gps` | 1 | 0 | 2 | 2 | 0 | 咕咚NoAds |
| `com.coolapk.app` | 2 | 0 | 5 | 7 | 0 | KuAnNoAds, kuanhook |
| `com.cuntubao.ios` | 1 | 3 | 0 | 6 | 8 | 存图宝Crack |
| `com.dianping.dpscope` | 1 | 0 | 1 | 4 | 0 | 大众点评 |
| `com.didapinche.taxi` | 1 | 0 | 1 | 5 | 0 | 嘀嗒出行hook |
| `com.douban.frodo` | 2 | 1 | 24 | 96 | 0 | PureDouBan, 豆瓣hook |
| `com.dragon.read` | 1 | 7 | 0 | 7 | 9 | 番茄小说 |
| `com.eastmoney.iphone` | 1 | 0 | 1 | 14 | 0 | DongFangCaiFuNoStartAd |
| `com.example.yr` | 1 | 15 | 0 | 666 | 0 | FuckAds |
| `com.fanfan.dongman` | 1 | 2 | 0 | 13 | 8 | 番茄动漫去广告 |
| `com.fcbox.hiveconsumer` | 1 | 0 | 1 | 1 | 0 | 丰巢 |
| `com.fenbi.ape.gwy` | 1 | 0 | 3 | 15 | 0 | 粉笔hook |
| `com.feng.New.WPForumClient` | 4 | 36 | 8 | 953 | 0 | qadlog, 威锋去广告, 威锋去广告加强, 果子威锋 |
| `com.fq.music` | 1 | 7 | 0 | 7 | 9 | 番茄小说 |
| `com.fsmh.fushi` | 1 | 0 | 0 | 5 | 0 | killads |
| `com.gamersky.gamersky` | 1 | 0 | 12 | 22 | 0 | GameSkyNoAds |
| `com.gemd.iting` | 2 | 0 | 24 | 26 | 0 | ximalaya, 喜马拉雅 |
| `com.gotokeep.keep` | 1 | 0 | 1 | 1 | 0 | keep |
| `com.gstarcad.xian.ocsclient` | 1 | 0 | 25 | 70 | 0 | cadhook |
| `com.hikvision.videogo` | 1 | 0 | 5 | 6 | 0 | 萤石云视频hook |
| `com.hunantv.imgotv` | 1 | 0 | 14 | 12 | 0 | mghook |
| `com.huolala.user` | 1 | 0 | 1 | 1 | 0 | 货拉拉 |
| `com.hupu.games.pro` | 1 | 0 | 1 | 14 | 0 | 虎扑hook |
| `com.iflytek.zhixue` | 1 | 0 | 2 | 2 | 0 | 智学网 |
| `com.jasonhan.GongMing` | 1 | 0 | 1 | 1 | 0 | 一言VIP |
| `com.jdcar.jch` | 1 | 0 | 2 | 2 | 0 | 京东养车去广告 |
| `com.jiangjia.gif` | 1 | 0 | 2 | 2 | 0 | 快手 |
| `com.jinglan.yaowang` | 1 | 73 | 0 | 4 | 74 | 遥望NoAds |
| `com.kaidishi.lock` | 1 | 0 | 5 | 25 | 0 | KDSNoAds |
| `com.kingdee.MyMoney` | 1 | 0 | 0 | 10 | 0 | 随手记去广告 |
| `com.kingdee.MyMoneyPro` | 1 | 0 | 0 | 10 | 0 | 随手记去广告 |
| `com.koudai.weidian.buyer` | 1 | 0 | 2 | 13 | 0 | 微店hook |
| `com.kuaishou.nebula` | 1 | 0 | 2 | 2 | 0 | 快手 |
| `com.kugou.kgyouth` | 1 | 0 | 2 | 4 | 0 | 酷狗概念版 |
| `com.kugou.kugou1002` | 2 | 2 | 20 | 33 | 2 | kghook, kugouNoAD |
| `com.leisu.sports` | 2 | 0 | 1 | 9 | 0 | killads, 雷速体育hook |
| `com.light.bookmark` | 1 | 0 | 0 | 5 | 0 | killads |
| `com.linkwifi.wifikey` | 1 | 0 | 0 | 5 | 0 | killads |
| `com.linkwifi.wifimaster` | 2 | 2 | 4 | 64 | 0 | WifiMasterKeyAdKiller, killads |
| `com.linkwifi.wifipro` | 1 | 0 | 0 | 5 | 0 | killads |
| `com.lvcc.charge` | 1 | 0 | 0 | 4 | 0 | 驴充充 |
| `com.malong.videoconverter` | 2 | 1 | 0 | 6 | 4 | iConverterCrack, iConverter格式转换 |
| `com.mampod.ergedd` | 1 | 0 | 7 | 22 | 0 | 儿歌点点Hook |
| `com.maruti.xoGame` | 1 | 0 | 2 | 1 | 0 | 大师兄 |
| `com.meitu.mtxx` | 1 | 0 | 1 | 1 | 0 | 美图秀秀 |
| `com.meitu.myxj` | 1 | 0 | 1 | 1 | 0 | 美颜相机 |
| `com.meituan.imeituan` | 1 | 21 | 19 | 64 | 28 | 美团Patch |
| `com.meituan.imovie` | 1 | 0 | 1 | 10 | 0 | 猫眼 |
| `com.meituan.itakeaway` | 3 | 3 | 15 | 54 | 3 | MeituanWaimaiNoSplashAd, mthook, 美团去广告 |
| `com.mfcloudcalculate.123networkdisk` | 1 | 27 | 13 | 163 | 67 | Pan123NoAds |
| `com.miHoYo.mhybbs` | 1 | 0 | 0 | 9 | 0 | 米游社hook |
| `com.mmbang.neighborhood` | 3 | 0 | 9 | 36 | 0 | DDMCNoAds, DingdongCleaner, 叮咚买菜 |
| `com.moji.MojiWeather` | 1 | 0 | 14 | 11 | 0 | 墨迹天气去广告 |
| `com.momomobile.butterfly` | 2 | 0 | 13 | 35 | 0 | XiaoXiongYouHaoNoSplashAd, killads |
| `com.mycardis.gtmc` | 1 | 0 | 4 | 11 | 0 | 丰云行Hook |
| `com.netease.cloudmusic` | 1 | 0 | 20 | 27 | 0 | wyyyyNoAds |
| `com.netease.mailmaster` | 2 | 1 | 0 | 6 | 1 | killads, wyyxdsnoads |
| `com.netease.news` | 2 | 0 | 4 | 4 | 0 | wyxwhook, 网易新闻 |
| `com.openet.gtgj` | 1 | 0 | 1 | 1 | 0 | 高铁管家 |
| `com.phoenix.read` | 1 | 7 | 0 | 7 | 9 | 番茄小说 |
| `com.phoenix.video` | 1 | 7 | 0 | 7 | 9 | 番茄小说 |
| `com.pikcloud.pikpak.ios` | 1 | 2 | 1 | 23 | 2 | Pikpak |
| `com.pingan.haochezhu` | 1 | 0 | 2 | 2 | 0 | 平安好车主 |
| `com.ppdai.loan` | 1 | 2 | 0 | 5 | 4 | 拍拍贷去广告 |
| `com.project.LZMH` | 1 | 0 | 0 | 5 | 0 | killads |
| `com.qeeniao.QeeNiao` | 1 | 0 | 1 | 1 | 0 | 口袋记账 |
| `com.qihoo.360mobilesafe` | 1 | 0 | 26 | 68 | 0 | Shouji360NoAd |
| `com.qihoo360.mobilesafe` | 1 | 0 | 26 | 68 | 0 | Shouji360NoAd |
| `com.qingfeng.player` | 1 | 0 | 4 | 5 | 0 | 清风DJ |
| `com.qinlinkeji.www.QinLinOpenDoor` | 2 | 0 | 109 | 27 | 0 | killads, 亲邻开门hook |
| `com.qiu.okw.opg.hunche` | 2 | 0 | 2 | 6 | 0 | killads, 大师兄 |
| `com.qiyi.iphone` | 1 | 0 | 3 | 27 | 0 | aqyhook |
| `com.qp333.carep` | 1 | 0 | 16 | 22 | 0 | 汽修宝 |
| `com.qunar.iphoneclient8` | 1 | 0 | 1 | 2 | 0 | 去哪儿去广告 |
| `com.realtech.xiaocan` | 1 | 0 | 20 | 1 | 0 | xchook |
| `com.reddit.Reddit` | 1 | 0 | 33 | 116 | 0 | RedditFilter |
| `com.rrds.rrdianshi` | 1 | 24 | 2 | 652 | 0 | 人人影视去广告 |
| `com.rrkj.rrkanju` | 1 | 24 | 2 | 652 | 0 | 人人影视去广告 |
| `com.ruanmei.ithome` | 2 | 23 | 6 | 686 | 0 | ITHomeNoAds, IT之家去广告 |
| `com.russia.yemaokanshu` | 1 | 4 | 0 | 5 | 4 | 夜猫看书去广告 |
| `com.seblong.app.IDream` | 1 | 0 | 10 | 8 | 0 | 蜗牛睡眠 |
| `com.sf-express.waybillcn` | 2 | 0 | 1 | 13 | 0 | killads, 顺丰速 |
| `com.sina.weibo` | 3 | 0 | 19 | 77 | 0 | WBAdKiller, WBNoAds, 微博 |
| `com.siwuai.duapp` | 1 | 0 | 0 | 1 | 0 | 得物 |
| `com.smzdm.client.ios` | 1 | 14 | 0 | 15 | 15 | 什么值得买 |
| `com.soda.music` | 1 | 0 | 21 | 33 | 0 | LunaNoAd |
| `com.sougu.MyBus` | 1 | 15 | 10 | 635 | 0 | 掌上公交去广告 |
| `com.ss.ios.auto` | 1 | 4 | 0 | 5 | 6 | dongchediNoAd |
| `com.ss.iphone.article.News` | 1 | 24 | 2 | 728 | 0 | 今日头条去广告 |
| `com.ss.iphone.article.NewsSocial` | 1 | 24 | 2 | 728 | 0 | 今日头条去广告 |
| `com.ss.iphone.article.Video` | 1 | 24 | 2 | 720 | 0 | 西瓜视频去广告 |
| `com.ss.iphone.article.Video.x` | 1 | 24 | 2 | 720 | 0 | 西瓜视频去广告 |
| `com.ss.iphone.article.Video1` | 1 | 24 | 2 | 720 | 0 | 西瓜视频去广告 |
| `com.ss.iphone.article.automobile` | 1 | 4 | 0 | 5 | 6 | dongchediNoAd |
| `com.ss.iphone.article.lite` | 1 | 24 | 2 | 728 | 0 | 今日头条去广告 |
| `com.ss.iphone.ugc.Aweme` | 1 | 0 | 21 | 33 | 0 | LunaNoAd |
| `com.ss.iphone.ugc.Live` | 1 | 0 | 21 | 33 | 0 | LunaNoAd |
| `com.ss.iphone.ugc.aweme.lite` | 2 | 0 | 24 | 36 | 0 | LunaNoAd, 抖音极速版 |
| `com.stoneread.readlite` | 1 | 8 | 1 | 21 | 10 | 石头阅读去广告 |
| `com.sucaibaoapp.iosa` | 1 | 2 | 0 | 4 | 6 | 素材宝Crack |
| `com.taobao.fleamarket` | 4 | 8 | 36 | 413 | 0 | Fleamarket, XianYuAdKiller, qadlog, 闲鱼 |
| `com.taobao.movie.MoviePhoneClient` | 1 | 0 | 1 | 2 | 0 | 淘票票 |
| `com.taobao.taobao4iphone` | 3 | 7 | 3 | 231 | 0 | qadlog, taobao, taobao2 |
| `com.taobao.travel` | 1 | 0 | 6 | 6 | 0 | 飞猪旅行NoAds |
| `com.tencent.QQKSong` | 1 | 0 | 6 | 6 | 0 | KSong |
| `com.tencent.QQMusic` | 1 | 0 | 1 | 1 | 0 | QQ音乐 |
| `com.tencent.ied.app.lolbible` | 1 | 0 | 2 | 8 | 0 | zslmhook |
| `com.tencent.live4iphone` | 2 | 0 | 19 | 81 | 0 | TXHook, 腾讯视频 |
| `com.tencent.mqq` | 1 | 14 | 5 | 627 | 0 | QQ空间去广告 |
| `com.tencent.mqqsecure` | 2 | 0 | 19 | 72 | 0 | TencentGuanjiaNoSplash, 腾讯手机管家 |
| `com.tencent.mttlite` | 1 | 0 | 1 | 3 | 0 | QQ浏览器去广告 |
| `com.tencent.qqmail` | 2 | 0 | 8 | 19 | 0 | QQ邮箱, QQ邮箱去广 |
| `com.tencent.qqreaderiphone` | 1 | 0 | 23 | 31 | 0 | QQReaderNoSplash |
| `com.tencent.sosomap` | 1 | 0 | 12 | 16 | 0 | 腾讯地图 |
| `com.tencent.sportskbs` | 1 | 0 | 1 | 7 | 0 | txtyhook |
| `com.tencent.tgclub` | 1 | 0 | 1 | 1 | 0 | 心悦俱乐部 |
| `com.tencent.tv.qie` | 1 | 0 | 1 | 7 | 0 | qiehook |
| `com.tencent.watermarkcamera` | 1 | 0 | 0 | 2 | 0 | 水印相机去广告 |
| `com.tencent.weiyun` | 1 | 0 | 1 | 3 | 0 | 腾讯微云 |
| `com.tencent.xin` | 2 | 0 | 10 | 9 | 0 | NoPublicAds, 微信 |
| `com.tipsoon.app` | 1 | 0 | 17 | 41 | 0 | JianXunNoLaunchAd |
| `com.travelsky.umetrip` | 1 | 0 | 3 | 12 | 0 | 航旅纵横hook |
| `com.travelspeaking.sakurazhu` | 1 | 0 | 2 | 1 | 0 | 大师兄 |
| `com.tvbc.maiduidui` | 1 | 0 | 17 | 15 | 0 | 埋堆堆 |
| `com.ucweb.iphone.lowversion` | 1 | 0 | 4 | 9 | 0 | UC浏览器 |
| `com.weibo.international` | 1 | 1 | 13 | 73 | 0 | WeiboLiteNoAds |
| `com.wenyu.bodian` | 1 | 0 | 1 | 8 | 0 | bdhook |
| `com.wifi.masterkey.lite` | 1 | 0 | 19 | 18 | 0 | MasterKeyNoAds |
| `com.wj.myscore` | 1 | 0 | 2 | 1 | 0 | 大师兄 |
| `com.wondertek.hecmccmobile` | 1 | 0 | 9 | 8 | 0 | 咪咕视频 |
| `com.wuba.zhuanzhuan` | 1 | 0 | 2 | 6 | 0 | 转转 |
| `com.wuran.hh` | 1 | 8 | 2 | 423 | 0 | WRECYNoAds |
| `com.www.ap.zb.qyzs.rrzb` | 1 | 0 | 1 | 1 | 0 | 人人体育 |
| `com.www.tyzb.app.aak.rrty` | 1 | 0 | 1 | 1 | 0 | 人人体育 |
| `com.xbxxhz.box` | 1 | 0 | 20 | 55 | 0 | XBNoAds |
| `com.xiachufang.recipe` | 2 | 10 | 2 | 33 | 13 | XCFNoAd, xcfhook |
| `com.xiangha.pro` | 1 | 0 | 6 | 6 | 0 | 香哈菜谱 |
| `com.xiaojukeji.didi` | 1 | 0 | 25 | 22 | 0 | 滴滴出行 |
| `com.xiaomi.mihome` | 1 | 1 | 5 | 40 | 0 | MiHomeNoAds |
| `com.xingin.discover` | 1 | 7 | 2 | 441 | 0 | XHSNoAds |
| `com.xiongmai.XMeye.Pro` | 1 | 0 | 0 | 5 | 0 | killads |
| `com.xs.fm` | 2 | 7 | 9 | 13 | 9 | 番茄小说, 番茄畅听 |
| `com.xueqiu` | 1 | 0 | 4 | 7 | 0 | 雪球 |
| `com.xunlei.mvideo` | 1 | 0 | 11 | 13 | 0 | 迅雷 |
| `com.yingxiong.bense.fqhyxs` | 1 | 15 | 1 | 641 | 0 | 笔趣阁去广告 |
| `com.youdao.note.iphone` | 1 | 3 | 1 | 13 | 6 | youdaoyunbiji |
| `com.youku.YouKu` | 2 | 0 | 3 | 71 | 0 | YKHOOK, ykhook |
| `com.youshang.kuaidi100` | 1 | 0 | 7 | 5 | 0 | 快递100 |
| `com.yueyou.cyreader` | 2 | 0 | 0 | 6 | 0 | killads, 七猫小说hook |
| `com.yum.kfc.brand` | 1 | 0 | 0 | 5 | 0 | killads |
| `com.yy.kiwi` | 3 | 7 | 9 | 25 | 12 | KiwiNoAd, huyahook, 虎牙直播 |
| `com.yytingting.iting` | 1 | 0 | 1 | 2 | 0 | 懒人 |
| `com.zhangyue.zyiReader.iReader` | 1 | 0 | 3 | 3 | 0 | 掌阅 |
| `com.zhaohongwei.AIReadBook` | 1 | 0 | 2 | 1 | 0 | 淘淘小说破解 |
| `com.zhibo8.tenyears` | 1 | 0 | 1 | 1 | 0 | 直播吧 |
| `com.zhihu.ios` | 3 | 0 | 32 | 133 | 0 | ZhiHuadKiller, ZhihuNoAds, 知乎hook |
| `ctrip.com` | 1 | 0 | 1 | 7 | 0 | 携程旅行去广告 |
| `im.talkme.talkmeim` | 1 | 0 | 2 | 4 | 0 | Talkatone去广告 |
| `m.qidian.QDReaderAppStore` | 1 | 0 | 2 | 2 | 0 | 起点读书 |
| `me.ele.ios.eleme` | 1 | 0 | 18 | 53 | 0 | elemeNoAds |
| `net.csdn.CsdnPlus` | 1 | 0 | 3 | 6 | 0 | csdn去广告 |
| `net.jandan.jandan` | 1 | 0 | 1 | 5 | 0 | jdhook |
| `net.qihoo.360mobilesafe` | 2 | 0 | 29 | 71 | 0 | 360手机卫士, Shouji360NoAd |
| `net.qihoo.360smartcamera` | 3 | 0 | 34 | 47 | 0 | 360摄像机, 360摄像机新, killads |
| `net.qihoo.cardvr` | 1 | 0 | 1 | 1 | 0 | 360行车助手 |
| `one.icc.iFreeTime` | 1 | 6 | 2 | 25 | 8 | 爱阅书香去广告 |
| `tv.danmaku.bilianime` | 2 | 0 | 11 | 13 | 0 | BiliNoAd, blhook |
| `tv.douyu.live` | 1 | 0 | 1 | 1 | 0 | douyutvhook |
| `tv.topyun.kr` | 1 | 0 | 9 | 8 | 0 | 韩剧TV |
| `unique.relationApp.com` | 1 | 0 | 2 | 1 | 0 | 大师兄 |
| `youdao.trans` | 1 | 0 | 1 | 1 | 0 | 有道翻译去广告 |
| `youdaoPro` | 1 | 16 | 1 | 629 | 3 | 网易有道词典去广告 |

## 5. 入库策略与升级结果

完整语料：`Packs/collected_intel.json`（`FLEXing.CollectedIntel/v1`，供 `tools/build_smartpacks.py` 确定性读取）；原始逐样本明细：`output/reverse_corpus.json`（不入库）。

**入库原则（安全边界）**：
1. 只提取识别情报（广告类/开屏类/SDK 指纹/类类型/有先验支撑的方法线索），**不把第三方 dylib 嵌进包、不物化拦截规则**，保持 0 广告规则、0 网络规则。
2. 类名须有明确广告语义，过滤系统框架前缀、泛化短词与下划线噪音；`bundleHints.m` 仅收「精确 hookPairs 且 selector 已有实测/Flex3 先验支撑」的动作，经 `normalize_intel_rule` 校验，绝不臆造动作或 VIP/破解规则。
3. `selectorPriors` 仅对已有先验做支持度佐证；`launchFlow.bundleProfiles` 仍为空，不伪造未验证精确路由。

**内置整合包 `flexing-smart-pack-cn` 2.3.1 → 2.4.0**：

- `knowledge.adClasses`：475 → **727**（+252 类，覆盖 138 个 App）
- `knowledge.launchClasses`：237 → **372**（+135 类，覆盖 113 个 App）
- `intelligence.bundleHints`：67 → **90** 个 App、1,464 → **1544** 条方法线索（新增 80 条精确 hookPairs 线索）、408 → **556** 条类类型图
- 体积：gzip 38,307 B → **43,370 B** / raw 242,189 B
- `tools/test_smartpacks.py`：**33,560 项断言通过、0 失败**，LOO 指标不变（83.0% / 87.5% / 100% / 100%）。

