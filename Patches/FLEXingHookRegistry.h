//
//  FLEXingHookRegistry.h
//  FlexPatch — 全局钩子仲裁（2026-12-09，审查建议 1）
//
//  痛点：多个模块各自 method_setImplementation 并各自保存 originalIMP。
//  同一 class+selector 被多方命中时，后装者把前一个钩子当成「原实现」；
//  卸载又各自按自己的顺序写回，容易出现 IMP 链残留 / 双重调用 / 还原到过期实现。
//
//  做法：以 (class, selector, isClassMethod) 为 key 登记 baseIMP 与 owner 栈。
//    · 安装返回「安装前的当前实现」，调用方仍按传统方式链式调用它，不改变各模块的钩子体；
//    · 卸载只摘自己的 owner：撤销任意节点都会重算存活 owner 的前驱并写回 IMP，
//      中间节点撤销后上层的 trampoline 也会跳过它（前提是调用方通过
//      FLEXingHookRegistrySetPreviousSink 告知前驱存放在哪），绝不覆盖别人的钩子；
//    · 诊断输出链数量与多 owner 冲突，方便判断「谁和谁踩了同一个 selector」。
//
//  说明：这是稳定性底座，不是万能 trampoline。模块自己的 enabled 开关仍是第一道闸门。
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

/// 确保返回的 Method 落地在 cls 自身方法表内（cls 可以是元类）。
/// 若 method 来自父类继承，则用当前实现与类型编码 class_addMethod 到 cls 后再取本类 Method；
/// 绝不修改父类 Method 本体。失败返回 NULL。可在不触发 +initialize 的前提下调用。
Method _Nullable FLEXingHookRegistryEnsureOwnMethod(Class _Nullable cls, SEL _Nullable sel,
                                                    Method _Nullable method);

/// 安装一条钩子并登记 owner（owner 建议用「类名 + selector」这种稳定字符串）。
/// 必须传入已经解析好的 Method：数据层扫描可能在后台队列，禁止再走
/// class_getInstanceMethod（会触发 +initialize，违反 MEMORY §8）。
/// 返回安装前的当前实现；调用方必须把它当作「原实现」调用。
/// 拿不到 Method 返回 NULL，调用方不要安装。
IMP _Nullable FLEXingHookRegistryInstall(Method _Nullable method, Class cls, SEL sel,
                                         BOOL isClassMethod, NSString *owner, IMP hookIMP);

/// 声明 owner 的 trampoline 从哪里读取「前一个实现」。
/// trampoline 每次调用都读这个位置时（例如 holder.imp / hook.originalIMP），
/// 撤销链中间的 owner 后，仲裁器就能把存活上层的该位置改写成「跳过已撤销节点」的 IMP；
/// 不登记时中间节点撤销只能标记 revoked，上层仍会调用到它。
/// 必须在同名 Install 成功之后调用；同一 owner 重复登记直接覆盖。
void FLEXingHookRegistrySetPreviousSink(Class cls, SEL sel, BOOL isClassMethod, NSString *owner,
                                        void (^sink)(IMP previous));

/// 卸载 owner 的钩子（Method 由登记表保存，卸载路径不再做运行时查找）。
/// 返回 YES 表示该 owner 已撤销（链顶改写 / 中间节点已从存活链中摘除）；
/// 返回 NO 表示没有登记。
BOOL FLEXingHookRegistryRestore(Class cls, SEL sel, BOOL isClassMethod, NSString *owner);

/// 该 (class, selector) 是否已有存活的钩子链（例如开屏 S0 / 转发引擎先装了钩）。
/// 规则引擎遇到已有链时改走 FLEXingHookRegistryInstall，避免直写 IMP 盖掉对方，
/// 卸载时也只摘自己的 owner。
BOOL FLEXingHookRegistryHasLiveChain(Class cls, SEL sel, BOOL isClassMethod);

/// 诊断：链数量、多 owner 冲突数量与明细、当前登记项。
NSDictionary<NSString *, id> *FLEXingHookRegistryDiagnostics(void);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END