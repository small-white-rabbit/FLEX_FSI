//
//  FLEXingNativeHook.m
//  FlexPatch
//
//  3.10.45：零越狱库依赖的 MSHookMessageEx 实现（只服务本 dylib 内 Logos 生成的
//  %hook 注册代码）。旧构建通过 `-lsubstrate` 强链接 libsubstrate.dylib（ellekit
//  在 roothide 下提供）；在系统应用进程里越狱库路径可能不可见 / 不可加载，dyld
//  只要遇到一条解析不了的 LC_LOAD_DYLIB 就会放弃整个 FLEXing.dylib —— %ctor 的
//  ctor.reached 都不会执行，注入诊断里表现为「零记录」。
//  现在 FLEXing.dylib 的依赖只剩系统库（与 AppFix 的 AppFixGuard.dylib 同思路），
//  %hook 的注册走 libobjc 原生 API：method_setImplementation / class_addMethod。
//

#import <objc/runtime.h>
#import <objc/message.h>
#import <stdlib.h>

/// cls 自身的方法表里是否直接定义了 sel（区分「本类实现」与「从父类继承」）。
/// 必须用 class_copyMethodList 而不是 class_getInstanceMethod：后者会把父类的
/// Method 一起返回，直接改它会污染父类（影响所有子类 / 兄弟类）。
static BOOL FLEXingClassDefinesSelector(Class cls, SEL sel) {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    BOOL found = NO;
    if (methods) {
        for (unsigned int i = 0; i < count; i++) {
            if (method_getName(methods[i]) == sel) {
                found = YES;
                break;
            }
        }
        free(methods);
    }
    return found;
}

/// 与 substrate 语义一致的替代实现：
///   · 继承方法：先 class_addMethod 到本类（old 回填父类原 IMP），不污染父类；
///   · 本类方法：method_setImplementation 并回填原 IMP；
///   · 方法不存在：old 置 NULL，不新增方法（与 Logos 对未定义方法的处理一致）。
/// 对类方法同样适用：Logos 传进来的是元类（object_getClass(cls)），
/// class_getInstanceMethod / class_addMethod 在元类上就是对类方法操作。
///
/// visibility(hidden)：该符号只在 FLEXing.dylib 内部绑定，不导出、不参与进程的
/// 全局符号解析，因此即使进程里另有一份 substrate / ellekit 的 MSHookMessageEx
/// 也不会互相干扰。
__attribute__((visibility("hidden")))
void MSHookMessageEx(Class cls, SEL sel, IMP hook, IMP *old) {
    if (old) *old = NULL;
    if (!cls || !sel || !hook) return;

    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return;

    IMP original = method_getImplementation(method);
    if (old) *old = original;

    if (FLEXingClassDefinesSelector(cls, sel)) {
        method_setImplementation(method, hook);
        return;
    }

    // 继承方法：复制父类类型编码到本类新增方法，父类方法表保持不动。
    const char *types = method_getTypeEncoding(method);
    if (types && class_addMethod(cls, sel, hook, types)) {
        return;
    }
    // 竞态下 add 失败（方法刚被别处加进来）时退化为直接改 IMP。
    method_setImplementation(method, hook);
}
