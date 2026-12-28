//
//  FLEXingNavigationController.m
//  FlexPatch
//

#import "FLEXingNavigationController.h"
#import "FLEXingConfig.h"

@interface FLEXingNavigationController () <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UISwipeGestureRecognizer *navigationBarDismissSwipe;
@property (nonatomic) BOOL tracedNavigationBarHide;
@end

@implementation FLEXingNavigationController

- (void)traceNavigationBarHide:(BOOL)hidden animated:(BOOL)animated {
    if (!hidden || self.tracedNavigationBarHide || !self.viewIfLoaded.window) return;
    NSString *root = NSStringFromClass(self.viewControllers.firstObject.class);
    if (![root isEqualToString:@"FLEXingGlobalAdScoutController"] &&
        ![root isEqualToString:@"FLEXingNetworkMonitorController"]) return;
    self.tracedNavigationBarHide = YES;
    NSArray<NSString *> *stack = NSThread.callStackSymbols;
    NSUInteger count = MIN(stack.count, 12);
    FLEXingTraceLaunch(@"panel.nav.hide.request", [NSString stringWithFormat:
        @"root=%@ animated=%d stack=%@", root, animated,
        [[stack subarrayWithRange:NSMakeRange(0, count)] componentsJoinedByString:@" | "]]);
}

- (BOOL)shouldBlockToolbarNavigationBarHide:(BOOL)hidden {
    if (!hidden || self.topViewController != self.viewControllers.firstObject) return NO;
    NSString *root = NSStringFromClass(self.topViewController.class);
    return [root isEqualToString:@"FLEXingGlobalAdScoutController"] ||
           [root isEqualToString:@"FLEXingNetworkMonitorController"];
}

- (void)setNavigationBarHidden:(BOOL)hidden animated:(BOOL)animated {
    if ([self shouldBlockToolbarNavigationBarHide:hidden]) {
        [self traceNavigationBarHide:hidden animated:animated];
        return;
    }
    [super setNavigationBarHidden:hidden animated:animated];
}

- (void)setNavigationBarHidden:(BOOL)hidden {
    if ([self shouldBlockToolbarNavigationBarHide:hidden]) {
        [self traceNavigationBarHide:hidden animated:NO];
        return;
    }
    [super setNavigationBarHidden:hidden];
}

- (void)viewDidLoad {
    [super viewDidLoad];

    // 换掉系统边缘返回手势的 delegate：iOS 在左栏按钮不是系统返回按钮时
    // 会把这个手势关掉，FLEXing 的页面基本都是自定义左栏按钮。
    // 只按栈深放行，根页右滑不会触发（否则会出现页面假死）。
    self.interactivePopGestureRecognizer.delegate = self;
    self.interactivePopGestureRecognizer.enabled = YES;
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self installNavigationBarDismissSwipeIfNeeded];

    UIViewController *root = self.viewControllers.firstObject;
    NSString *rootClass = NSStringFromClass(root.class);
    if (![rootClass isEqualToString:@"FLEXingGlobalAdScoutController"] &&
        ![rootClass isEqualToString:@"FLEXingNetworkMonitorController"]) return;
    UITableView *table = ((UITableViewController *)root).tableView;
    for (UIGestureRecognizer *recognizer in self.view.gestureRecognizers) {
        if ([recognizer isMemberOfClass:UIPanGestureRecognizer.class] &&
            recognizer != self.interactivePopGestureRecognizer) {
            [recognizer requireGestureRecognizerToFail:table.panGestureRecognizer];
        }
    }
}

#pragma mark - 导航栏下滑关闭弹窗

- (void)installNavigationBarDismissSwipeIfNeeded {
    if (self.navigationBarDismissSwipe) return;
    if (!self.presentingViewController) return;

    UISwipeGestureRecognizer *swipe = [[UISwipeGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleNavigationBarDismissSwipe:)
    ];
    swipe.direction = UISwipeGestureRecognizerDirectionDown;
    swipe.delegate = self;
    [self.navigationBar addGestureRecognizer:swipe];
    self.navigationBarDismissSwipe = swipe;
}

- (void)handleNavigationBarDismissSwipe:(UISwipeGestureRecognizer *)swipe {
    if (swipe.state != UIGestureRecognizerStateRecognized) return;
    BOOL canDismiss = [self canDismissModal];
    NSString *rootClass = NSStringFromClass(self.viewControllers.firstObject.class);
    if ([rootClass isEqualToString:@"FLEXingGlobalAdScoutController"] ||
        [rootClass isEqualToString:@"FLEXingNetworkMonitorController"]) {
        FLEXingTraceLaunch(@"panel.swipe.recognized", [NSString stringWithFormat:@"root=%@ canDismiss=%d", rootClass, canDismiss]);
    }
    if (!canDismiss) return;
    [self.presentingViewController dismissViewControllerAnimated:YES completion:nil];
}

- (BOOL)canDismissModal {
    if (!self.presentingViewController) return NO;
    if (self.isBeingPresented || self.isBeingDismissed) return NO;
    // 上面还压着 alert / 选择页时先不抢，交给它自己处理。
    if (self.presentedViewController) return NO;
    return YES;
}

#pragma mark - UIGestureRecognizerDelegate

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer == self.interactivePopGestureRecognizer) {
        return self.viewControllers.count > 1 &&
               !self.isBeingPresented && !self.isBeingDismissed;
    }
    if (gestureRecognizer == self.navigationBarDismissSwipe) {
        return [self canDismissModal];
    }
    return YES;
}

@end
