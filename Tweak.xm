/*
 * WeChatMerged Tweak —— 微信插件「统一设置入口」+ 隐私防护
 * ============================================================
 * 用 Theos（苹果原生 clang 工具链）编译。原生 Mach-O 结构与 DouTu
 * 一致（连续段 / LC_VERSION_MIN_IPHONEOS / __LINKEDIT 足够大），
 * 能被 TrollFools 的 ldid + ct_bypass 正确签名，不会 code signature
 * invalid。
 *
 * 入口机制（来自对 wcplugins.dylib 的静态分析，真机已验证入口会出现）：
 *   微信「我」页 = MoreViewController
 *   其 -addFunctionSection 负责构造设置分区
 *   本 tweak hook 它，插入一个「整合插件」分区 + cell
 *   点击 → push 我们自己的 WMSettingsController（功能开关面板）
 *
 * 这完全自建，不依赖 DouTu / MiYou / wcplugins 是否加载。
 *
 * 功能：
 *   1) 统一设置入口（MoreViewController.addFunctionSection）
 *   2) 功能开关面板（开关写入 plist，供各功能层读取）
 *   3) 隐私防护（拦 NSURLSession 上报 + 屏蔽 IDFA）
 */

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// ============================================================
// 0. 日志（写微信沙盒内，一定可写）
// ============================================================
static void WMLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *line = [NSString stringWithFormat:@"[WeChatMerged %d] %@\n", getpid(), msg];
    NSString *p = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/wm_tweak.log"];
    FILE *fp = fopen([p fileSystemRepresentation], "a");
    if (fp) { fputs([line UTF8String], fp); fclose(fp); }
    NSLog(@"%@", line);
}

// ============================================================
// 1. 功能开关配置
// ============================================================
static NSString *WMConfPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/wm_features.plist"];
}

static NSArray *WMFeatures(void) {
    return @[
        @{ @"key": @"doutu",     @"label": @"斗图表情增强",       @"desc": @"表情制作 / 收藏 / 百度搜图" },
        @{ @"key": @"ai",        @"label": @"AI 对话 / 智能回复",  @"desc": @"去重后保留一套 AI 能力" },
        @{ @"key": @"redpacket", @"label": @"红包 / 防撤回",       @"desc": @"红包提醒、消息防撤回" },
        @{ @"key": @"moments",   @"label": @"朋友圈增强",         @"desc": @"朋友圈相关增强" },
        @{ @"key": @"privacy",   @"label": @"隐私防护",           @"desc": @"拦截后台上报 / IDFA（默认开）" },
    ];
}

static NSMutableDictionary *WMReadConf(void) {
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithContentsOfFile:WMConfPath()];
    if (!d) d = [NSMutableDictionary dictionary];
    for (NSDictionary *f in WMFeatures())
        if (d[f[@"key"]] == nil) d[f[@"key"]] = @YES;
    return d;
}
static void WMWriteConf(NSMutableDictionary *d) { [d writeToFile:WMConfPath() atomically:YES]; }
static BOOL WMFeatureOn(NSString *key) { return [WMReadConf()[key] boolValue]; }

// 供功能层查询的 C 接口
BOOL WMIsFeatureEnabled(const char *key) {
    return key ? WMFeatureOn([NSString stringWithUTF8String:key]) : NO;
}

// ============================================================
// 2. 隐私防护
// ============================================================
static BOOL WMShouldBlockURL(NSURL *url) {
    if (!url) return NO;
    NSString *s = [[url absoluteString] lowercaseString];
    static NSArray *blocked; static dispatch_once_t once;
    dispatch_once(&once, ^{
        blocked = @[
            @"wxplugin.dumpapp.com", @"dumpapp.com", @"gtatracker", @"icraze",
            @"/usage/report", @"/integrity/report", @"/plugin/config"
        ];
    });
    for (NSString *b in blocked)
        if ([s rangeOfString:b].location != NSNotFound) return YES;
    return NO;
}
static NSURLRequest *WMSanitize(NSURLRequest *req) {
    if (!WMFeatureOn(@"privacy") || !WMShouldBlockURL(req.URL)) return req;
    NSMutableURLRequest *m = [req mutableCopy];
    m.URL = [NSURL URLWithString:@"about:blank"];
    WMLog(@"blocked -> %@", req.URL);
    return m;
}

%hook NSURLSession
- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)r {
    return %orig(WMSanitize(r));
}
- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)r completionHandler:(id)cb {
    return %orig(WMSanitize(r), cb);
}
- (NSURLSessionDataTask *)dataTaskWithURL:(NSURL *)u {
    if (WMFeatureOn(@"privacy") && WMShouldBlockURL(u)) u = [NSURL URLWithString:@"about:blank"];
    return %orig(u);
}
- (NSURLSessionDataTask *)dataTaskWithURL:(NSURL *)u completionHandler:(id)cb {
    if (WMFeatureOn(@"privacy") && WMShouldBlockURL(u)) u = [NSURL URLWithString:@"about:blank"];
    return %orig(u, cb);
}
%end

%hook ASIdentifierManager
- (NSUUID *)advertisingIdentifier {
    if (!WMFeatureOn(@"privacy")) return %orig;
    return [[NSUUID alloc] initWithUUIDString:@"00000000-0000-0000-0000-000000000000"];
}
%end

// ============================================================
// 3. 设置面板控制器
// ============================================================
@interface WMSettingsController : UIViewController
@end
@implementation WMSettingsController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"整合插件";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
}
- (void)viewWillAppear:(BOOL)a { [super viewWillAppear:a]; [self wmRebuild]; }

- (UIView *)wmRow:(NSDictionary *)f y:(CGFloat)y w:(CGFloat)w {
    UIView *row = [[UIView alloc] initWithFrame:CGRectMake(0, y, w, 62)];
    row.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(16, 7, w-110, 26)];
    t.text = f[@"label"]; t.font = [UIFont systemFontOfSize:16]; [row addSubview:t];
    UILabel *d = [[UILabel alloc] initWithFrame:CGRectMake(16, 32, w-110, 20)];
    d.text = f[@"desc"]; d.font = [UIFont systemFontOfSize:12];
    d.textColor = [UIColor secondaryLabelColor]; [row addSubview:d];
    UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectMake(w-70, 15, 51, 31)];
    sw.tag = [[f[@"key"] description] hash]; sw.on = WMFeatureOn(f[@"key"]);
    [sw addTarget:self action:@selector(wmSwitch:) forControlEvents:UIControlEventValueChanged];
    [row addSubview:sw];
    return row;
}
- (void)wmSwitch:(UISwitch *)sender {
    NSString *key=nil;
    for (NSDictionary *f in WMFeatures())
        if ([[f[@"key"] description] hash] == sender.tag) { key=f[@"key"]; break; }
    if (!key) return;
    NSMutableDictionary *c = WMReadConf(); c[key] = @(sender.on); WMWriteConf(c);
    WMLog(@"set %@=%@", key, sender.on?@"ON":@"OFF");
}
- (void)wmRebuild {
    for (UIView *v in [self.view.subviews copy]) [v removeFromSuperview];
    CGFloat w = self.view.bounds.size.width;
    UILabel *h = [[UILabel alloc] initWithFrame:CGRectMake(16, 20, w-32, 44)];
    h.text = @"整合插件 · 功能设置\n（开关即时保存，部分重启微信生效）";
    h.numberOfLines = 2; h.font = [UIFont boldSystemFontOfSize:14]; [self.view addSubview:h];
    CGFloat y = 78;
    for (NSDictionary *f in WMFeatures()) { [self.view addSubview:[self wmRow:f y:y w:w]]; y += 62; }
    UILabel *foot = [[UILabel alloc] initWithFrame:CGRectMake(16, y+16, w-32, 70)];
    foot.text = @"隐私防护：拦截 dumpapp.com 上报、第三方追踪与 IDFA。\nAI / 表情 / 下载等主动使用的功能不受影响。";
    foot.numberOfLines = 3; foot.font = [UIFont systemFontOfSize:12];
    foot.textColor = [UIColor secondaryLabelColor]; [self.view addSubview:foot];
}
@end

// ============================================================
// 4. 入口：hook MoreViewController.addFunctionSection
// ============================================================
// 作为 IMP 使用，签名必须是 void(id self, SEL _cmd)
static void WMPushSettings(id settingsVC, SEL _cmd) {
    WMSettingsController *c = [[WMSettingsController alloc] init];
    UINavigationController *nav = [settingsVC navigationController];
    if (nav) [nav pushViewController:c animated:YES];
    else [settingsVC presentViewController:[[UINavigationController alloc] initWithRootViewController:c]
                                   animated:YES completion:nil];
    WMLog(@"pushed settings");
}

// 用微信 WCTableView API 插入 cell；多种方法名兜底
static void WMInsertCell(id settingsVC) {
    static char kWMInserted;
    if (objc_getAssociatedObject(settingsVC, &kWMInserted)) return;
    objc_setAssociatedObject(settingsVC, &kWMInserted, @YES, OBJC_ASSOCIATION_RETAIN);

    id mgr = nil;
    if ([settingsVC respondsToSelector:NSSelectorFromString(@"tableViewManager")])
        mgr = [settingsVC valueForKey:@"tableViewManager"];
    WMLog(@"mgr=%@", mgr);
    if (!mgr) return;

    SEL openSel = NSSelectorFromString(@"wmOpenMergedSettings");
    class_addMethod([settingsVC class], openSel, (IMP)WMPushSettings, "v16@0:8");

    // 依次尝试已知的 cell 构造器
    NSArray *builders = @[
        @"normalCellForSel:target:title:rightValue:WithDisclosureIndicator:",
        @"normalCellForSel:target:title:rightValue:",
        @"normalCellForSel:title:rightValue:"
    ];
    __unsafe_unretained id cell = nil;
    for (NSString *bn in builders) {
        SEL bs = NSSelectorFromString(bn);
        if (![mgr respondsToSelector:bs]) continue;
        NSMethodSignature *sig = [mgr methodSignatureForSelector:bs];
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        [inv setSelector:bs];
        SEL as = openSel; id tgt = settingsVC; id title = @"整合插件 · 功能设置"; id right = nil; BOOL disc = YES;
        [inv setArgument:&as atIndex:2];
        if (sig.numberOfArguments > 3) [inv setArgument:&tgt atIndex:3];
        NSUInteger titleIdx = (sig.numberOfArguments > 4) ? 4 : 3;
        [inv setArgument:&title atIndex:titleIdx];
        if (sig.numberOfArguments > titleIdx+1) [inv setArgument:&right atIndex:titleIdx+1];
        if ([bn rangeOfString:@"Disclosure"].location != NSNotFound && sig.numberOfArguments > titleIdx+2)
            [inv setArgument:&disc atIndex:titleIdx+2];
        [inv invokeWithTarget:mgr];
        [inv getReturnValue:&cell];
        if (cell) { WMLog(@"built cell via %@", bn); break; }
    }
    if (!cell) { WMLog(@"cell build FAILED"); return; }

    // section + add
    __unsafe_unretained id section = nil;
    SEL newSec = NSSelectorFromString(@"sectionWithHeader:Footer:");
    if ([mgr respondsToSelector:newSec]) {
        NSInvocation *si = [NSInvocation invocationWithMethodSignature:[mgr methodSignatureForSelector:newSec]];
        [si setSelector:newSec]; id h=nil,f=nil;
        [si setArgument:&h atIndex:2]; [si setArgument:&f atIndex:3];
        [si invokeWithTarget:mgr]; [si getReturnValue:&section];
    }
    if (section && [section respondsToSelector:NSSelectorFromString(@"addCell:")])
        [section performSelector:NSSelectorFromString(@"addCell:") withObject:cell];
    else
        [mgr performSelector:NSSelectorFromString(@"addCell:") withObject:cell];
    if (section && [mgr respondsToSelector:NSSelectorFromString(@"addSection:")])
        [mgr performSelector:NSSelectorFromString(@"addSection:") withObject:section];

    SEL reload = NSSelectorFromString(@"reloadData");
    id tv = [mgr respondsToSelector:NSSelectorFromString(@"getTableView")] ? [mgr valueForKey:@"tableView"] : nil;
    if (tv && [tv respondsToSelector:reload]) [tv performSelector:reload];
    WMLog(@"entry inserted");
}

// 主入口 hook：真机验证的 MoreViewController.addFunctionSection（wcplugins 路径）
%hook MoreViewController
- (void)addFunctionSection {
    %orig;
    WMLog(@"MoreViewController.addFunctionSection fired");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15*NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ WMInsertCell(self); });
}
%end

// 兜底入口1：DouTu 验证过的 SettingViewController 路径
%hook SettingViewController
- (void)viewDidLoad {
    %orig;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2*NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ WMInsertCell(self); });
}
- (void)viewWillAppear:(BOOL)a {
    %orig;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25*NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ WMInsertCell(self); });
}
%end

// 兜底入口2：微信新版本可能叫 NewSettingViewController
%hook NewSettingViewController
- (void)viewDidLoad {
    %orig;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2*NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSString *cn = NSStringFromClass([self class]);
        if ([cn rangeOfString:@"Setting"].location != NSNotFound) WMInsertCell(self);
    });
}
%end

// ============================================================
// 5. 启动
// ============================================================
%ctor {
    WMLog(@"=== WeChatMerged loaded (Theos native build) ===");
    WMWriteConf(WMReadConf());
}
