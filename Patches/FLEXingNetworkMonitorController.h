//
//  FLEXingNetworkMonitorController.h
//  FlexPatch — FLEX 底部工具栏「net」网络监控 / 状态页
//
//  实时展示当前 App 的网络侧探测结果（DNS 解析 + NSURLSession / NSURLConnection 请求，
//  只存进程内存、不写盘、不上传）与命中状态（已拦截 / 允许 / 未命中），
//  点一条记录可一键添加拦截 / 允许规则；右上角可进入完整网络规则管理页。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingNetworkMonitorController : UITableViewController
- (instancetype)initForCurrentBundle;
@end

NS_ASSUME_NONNULL_END
