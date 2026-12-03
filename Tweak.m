/*
 * WeChatMerged —— 微信插件「统一设置入口」+ 隐私防护
 * ============================================================
 * 环境：TrollFools / TrollStore 注入（不是越狱，没有 MobileSubstrate）
 *
 * 【为什么不用 Logos 的 %hook】
 *   Theos 在 iOS 设备端默认用 MobileSubstrate 生成器，产物会引用
 *   MSHookMessageEx 等符号。TrollFools 注入的微信进程里没有 Substrate，
 *   dyld 解析不到这些符号 → 微信一启动就闪退。
 *   本文件全程用 ObjC runtime（method_setImplementation / class_getInstanceMethod）
 *   自己实现 hook，不依赖任何 Substrate 符号 —— 与 DouTu.dylib 的做法一致
 *   （llvm-nm 验证 DouTu 的 substrate 依赖为 0，它能跑就是这个原因）。
 *
 * 【入口机制】
 *   微信设置页相关类名在不同版本里出现过三种：
 *     SettingViewController / NewSettingViewController / MoreViewController
 *   这里不写死类名，而是在运行时用 objc_getClass 逐个探测，
 *   找到就 hook 它的 viewDidLoad / viewWillAppear:，
 *   再用微信自带的 WCTableViewManager 插入「整合插件」分区 + 入口 cell。
 *
 * 功能：
 *   1) 统一设置入口（微信设置页底部新增「整合插件」）
 *   2) 功能开关面板（写入 plist）
 *   3) 隐私防护（拦后台上报 URL + 屏蔽 IDFA）
 */

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

// ============================================================
// 0. 日志
// ============================================================
static void WMLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *line = [NSString stringWithFormat:@"[WeChatMerged %d] %@\n", getpid(), msg];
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
        @{ @"key": @"doutu",     @"label": @"斗图表情增强",      @"desc": @"表情制作 / 收藏 / 百度搜图" },
        @{ @"key": @"ai",        @"label": @"AI 对话 / 智能回复", @"desc": @"去重后保留一套 AI 能力" },
        @{ @"key": @"redpacket", @"label": @"红包 / 防撤回",      @"desc": @"红包提醒、消息防撤回" },
        @{ @"key": @"moments",   @"label": @"朋友圈增强",        @"desc": @"朋友圈相关增强" },
        @{ @"key": @"privacy",   @"label": @"隐私防护",          @"desc": @"拦截后台上报 / IDFA（默认开）" },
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
// 2. 纯 runtime hook 工具（不依赖 Substrate）
// ============================================================

// 交换某个类的实例方法实现。返回原实现，失败返回 NULL。
static IMP WMSwap(Class cls, SEL sel, IMP newIMP) {
    if (!cls || !sel) return NULL;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NULL;
    return method_setImplementation(m, newIMP);
}

// 在类上新增一个方法（若已存在则替换实现）。
static void WMAddMethod(Class cls, SEL sel, IMP imp, const char *types) {
    if (!cls || !sel) return;
    class_addMethod(cls, sel, imp, types);
}

// ============================================================
// 3. 隐私防护：拦截后台上报 + 屏蔽 IDFA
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
    if (!req || !WMFeatureOn(@"privacy") || !WMShouldBlockURL(req.URL)) return req;
    NSMutableURLRequest *m = [req mutableCopy];
    m.URL = [NSURL URLWithString:@"about:blank"];
    WMLog(@"blocked -> %@", req.URL);
    return m;
}

// ---- NSURLSession 上报拦截 ----
static IMP g_origDataTaskWithRequest = NULL;
static IMP g_origDataTaskWithRequestCB = NULL;
static IMP g_origDataTaskWithURL = NULL;
static IMP g_origDataTaskWithURLCB = NULL;

static id WMDataTaskWithRequest(id self, SEL _cmd, NSURLRequest *r) {
    NSURLRequest *s = WMSanitize(r);
    if (!g_origDataTaskWithRequest) return nil;
    return ((id (*)(id, SEL, NSURLRequest *))g_origDataTaskWithRequest)(self, _cmd, s);
}
static id WMDataTaskWithRequestCB(id self, SEL _cmd, NSURLRequest *r, id cb) {
    NSURLRequest *s = WMSanitize(r);
    if (!g_origDataTaskWithRequestCB) return nil;
    return ((id (*)(id, SEL, NSURLRequest *, id))g_origDataTaskWithRequestCB)(self, _cmd, s, cb);
}
static id WMDataTaskWithURL(id self, SEL _cmd, NSURL *u) {
    if (WMFeatureOn(@"privacy") && WMShouldBlockURL(u)) u = [NSURL URLWithString:@"about:blank"];
    if (!g_origDataTaskWithURL) return nil;
    return ((id (*)(id, SEL, NSURL *))g_origDataTaskWithURL)(self, _cmd, u);
}
static id WMDataTaskWithURLCB(id self, SEL _cmd, NSURL *u, id cb) {
    if (WMFeatureOn(@"privacy") && WMShouldBlockURL(u)) u = [NSURL URLWithString:@"about:blank"];
    if (!g_origDataTaskWithURLCB) return nil;
    return ((id (*)(id, SEL, NSURL *, id))g_origDataTaskWithURLCB)(self, _cmd, u, cb);
}

// ---- IDFA 屏蔽 ----
static IMP g_origAdvId = NULL;
static id WMAdvertisingIdentifier(id self, SEL _cmd) {
    if (!WMFeatureOn(@"privacy")) {
        if (g_origAdvId) return ((id (*)(id, SEL))g_origAdvId)(self, _cmd);
        return nil;
    }
    return [[NSUUID alloc] initWithUUIDString:@"00000000-0000-0000-0000-000000000000"];
}

static void WMSetupPrivacy(void) {
    // NSURLSession：只 hook 微信实际会用到的上报入口
    Class session = NSClassFromString(@"NSURLSession");
    if (session) {
        g_origDataTaskWithRequest =
            WMSwap(session, NSSelectorFromString(@"dataTaskWithRequest:"), (IMP)WMDataTaskWithRequest);
        g_origDataTaskWithRequestCB =
            WMSwap(session, NSSelectorFromString(@"dataTaskWithRequest:completionHandler:"), (IMP)WMDataTaskWithRequestCB);
        g_origDataTaskWithURL =
            WMSwap(session, NSSelectorFromString(@"dataTaskWithURL:"), (IMP)WMDataTaskWithURL);
        g_origDataTaskWithURLCB =
            WMSwap(session, NSSelectorFromString(@"dataTaskWithURL:completionHandler:"), (IMP)WMDataTaskWithURLCB);
    }
    // ASIdentifierManager（在 AdSupport.framework 里）
    Class asid = NSClassFromString(@"ASIdentifierManager");
    if (asid) {
        g_origAdvId = WMSwap(asid, NSSelectorFromString(@"advertisingIdentifier"), (IMP)WMAdvertisingIdentifier);
    }
    WMLog(@"privacy hooks installed (session=%@ asid=%@)", session ? @"ok" : @"no", asid ? @"ok" : @"no");
}

// ============================================================
// 4. 设置面板控制器
// ============================================================
@interface WMSettingsController : UIViewController
@end
@implementation WMSettingsController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"整合插件";
    if (@available(iOS 13.0, *)) {
        self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    } else {
        self.view.backgroundColor = [UIColor groupTableViewBackgroundColor];
    }
}

- (void)viewWillAppear:(BOOL)a { [super viewWillAppear:a]; [self wmRebuild]; }

- (UIView *)wmRow:(NSDictionary *)f y:(CGFloat)y w:(CGFloat)w {
    UIView *row = [[UIView alloc] initWithFrame:CGRectMake(0, y, w, 62)];
    if (@available(iOS 13.0, *)) {
        row.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    } else {
        row.backgroundColor = [UIColor whiteColor];
    }

    UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(16, 7, w-110, 26)];
    t.text = f[@"label"]; t.font = [UIFont systemFontOfSize:16];
    [row addSubview:t];

    UILabel *d = [[UILabel alloc] initWithFrame:CGRectMake(16, 32, w-110, 20)];
    d.text = f[@"desc"]; d.font = [UIFont systemFontOfSize:12];
    if (@available(iOS 13.0, *)) {
        d.textColor = [UIColor secondaryLabelColor];
    } else {
        d.textColor = [UIColor grayColor];
    }
    [row addSubview:d];

    UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectMake(w-70, 15, 51, 31)];
    sw.tag = (NSInteger)[[f[@"key"] description] hash];
    sw.on = WMFeatureOn(f[@"key"]);
    [sw addTarget:self action:@selector(wmSwitch:) forControlEvents:UIControlEventValueChanged];
    [row addSubview:sw];
    return row;
}

- (void)wmSwitch:(UISwitch *)sender {
    NSString *key = nil;
    for (NSDictionary *f in WMFeatures())
        if ((NSInteger)[[f[@"key"] description] hash] == sender.tag) { key = f[@"key"]; break; }
    if (!key) return;
    NSMutableDictionary *c = WMReadConf();
    c[key] = @(sender.on);
    WMWriteConf(c);
    WMLog(@"set %@=%@", key, sender.on ? @"ON" : @"OFF");
}

- (void)wmRebuild {
    for (UIView *v in [self.view.subviews copy]) [v removeFromSuperview];
    CGFloat w = self.view.bounds.size.width;

    UILabel *h = [[UILabel alloc] initWithFrame:CGRectMake(16, 20, w-32, 44)];
    h.text = @"整合插件 · 功能设置\n（开关即时保存，部分功能需重启微信生效）";
    h.numberOfLines = 2;
    h.font = [UIFont boldSystemFontOfSize:14];
    [self.view addSubview:h];

    CGFloat y = 78;
    for (NSDictionary *f in WMFeatures()) {
        [self.view addSubview:[self wmRow:f y:y w:w]];
        y += 62;
    }

    UILabel *foot = [[UILabel alloc] initWithFrame:CGRectMake(16, y+16, w-32, 70)];
    foot.text = @"隐私防护：拦截 dumpapp.com 上报、第三方追踪与广告标识符(IDFA)。\nAI / 表情 / 下载等主动使用的功能不受影响。";
    foot.numberOfLines = 3;
    foot.font = [UIFont systemFontOfSize:12];
    if (@available(iOS 13.0, *)) {
        foot.textColor = [UIColor secondaryLabelColor];
    } else {
        foot.textColor = [UIColor grayColor];
    }
    [self.view addSubview:foot];
}
@end

// ============================================================
// 5. 入口插入
// ============================================================

// 入口 cell 被点击时调用的 IMP。
// 注意：作为 Objective-C 方法的 IMP，签名必须是 (id self, SEL _cmd, ...)
// 这里多带一个参数（cell 自身），与下面的类型编码 "v24@0:8@16" 对应。
static void WMPushSettings(id self, SEL _cmd, id sender) {
    @try {
        WMSettingsController *c = [[WMSettingsController alloc] init];
        UINavigationController *nav = [self navigationController];
        if (nav) {
            [nav pushViewController:c animated:YES];
        } else {
            [self presentViewController:[[UINavigationController alloc] initWithRootViewController:c]
                               animated:YES completion:nil];
        }
        WMLog(@"pushed settings");
    } @catch (NSException *e) {
        WMLog(@"push fail: %@", e.reason);
    }
}

// 用 NSInvocation 调用，避免 -Warc-performSelector-leaks 警告
static void WMInvoke0(id target, SEL sel) {
    if (!target || !sel) return;
    NSMethodSignature *sig = [target methodSignatureForSelector:sel];
    if (!sig) return;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setSelector:sel];
    [inv invokeWithTarget:target];
}

static void WMInvoke1(id target, SEL sel, id arg) {
    if (!target || !sel) return;
    NSMethodSignature *sig = [target methodSignatureForSelector:sel];
    if (!sig) return;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setSelector:sel];
    [inv setArgument:&arg atIndex:2];
    [inv invokeWithTarget:target];
}

// 用微信的 WCTableViewManager 插入分区 + cell
static void WMInsertCell(id vc) {
    if (!vc) return;

    // 每个 VC 只插一次
    static char kWMInserted;
    if (objc_getAssociatedObject(vc, &kWMInserted)) return;

    id mgr = nil;
    if ([vc respondsToSelector:NSSelectorFromString(@"tableViewManager")])
        mgr = [vc valueForKey:@"tableViewManager"];
    if (!mgr) {
        // 部分版本 ivar 名为 _tableViewManager
        Ivar iv = class_getInstanceVariable([vc class], "_tableViewManager");
        if (iv) mgr = object_getIvar(vc, iv);
    }
    WMLog(@"mgr=%@", mgr);
    if (!mgr) return;   // 本次没拿到 manager，下次再试

    // 给 VC 类加上点击处理方法
    SEL openSel = NSSelectorFromString(@"wmOpenMergedSettings");
    WMAddMethod([vc class], openSel, (IMP)WMPushSettings, "v24@0:8@16");

    // 构造 cell：依次尝试微信已知的几种构造器签名
    NSArray *builders = @[
        @"normalCellForSel:target:title:rightValue:WithDisclosureIndicator:",
        @"normalCellForSel:target:title:rightValue:",
        @"normalCellForSel:title:rightValue:",
        @"normalCellForSel:target:title:rightValue:imageName:accessoryType:"
    ];
    __unsafe_unretained id cell = nil;
    for (NSString *bn in builders) {
        SEL bs = NSSelectorFromString(bn);
        if (![mgr respondsToSelector:bs]) continue;
        NSMethodSignature *sig = [mgr methodSignatureForSelector:bs];
        if (!sig) continue;
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        [inv setSelector:bs];

        SEL as = openSel;
        id tgt = vc;
        id title = @"整合插件 · 功能设置";
        id right = nil;
        BOOL disc = YES;

        [inv setArgument:&as atIndex:2];
        NSUInteger idx = 3;
        // 如果构造器带 target 参数
        if (sig.numberOfArguments > 3 &&
            [bn rangeOfString:@"target:"].location != NSNotFound) {
            [inv setArgument:&tgt atIndex:3];
            idx = 4;
        }
        // title
        if (sig.numberOfArguments > idx) {
            [inv setArgument:&title atIndex:idx];
            idx++;
        }
        // rightValue
        if (sig.numberOfArguments > idx) {
            [inv setArgument:&right atIndex:idx];
            idx++;
        }
        // accessoryType / WithDisclosureIndicator
        if (sig.numberOfArguments > idx) {
            if ([bn rangeOfString:@"accessoryType:"].location != NSNotFound) {
                NSInteger at = 1; // UITableViewCellAccessoryDisclosureIndicator
                [inv setArgument:&at atIndex:idx];
            } else {
                [inv setArgument:&disc atIndex:idx];
            }
            idx++;
        }
        // 剩余参数（imageName 等）用 nil 填
        while (sig.numberOfArguments > idx) {
            id nilv = nil;
            [inv setArgument:&nilv atIndex:idx];
            idx++;
        }

        @try {
            [inv invokeWithTarget:mgr];
            [inv getReturnValue:&cell];
        } @catch (NSException *e) {
            cell = nil;
        }
        if (cell) { WMLog(@"built cell via %@", bn); break; }
    }
    if (!cell) { WMLog(@"cell build FAILED"); return; }

    // 构成分区
    __unsafe_unretained id section = nil;
    SEL newSec = NSSelectorFromString(@"sectionWithHeader:Footer:");
    if ([mgr respondsToSelector:newSec]) {
        NSMethodSignature *sig = [mgr methodSignatureForSelector:newSec];
        NSInvocation *si = [NSInvocation invocationWithMethodSignature:sig];
        [si setSelector:newSec];
        id h = nil, f = nil;
        [si setArgument:&h atIndex:2];
        [si setArgument:&f atIndex:3];
        @try {
            [si invokeWithTarget:mgr];
            [si getReturnValue:&section];
        } @catch (NSException *e) { section = nil; }
    }

    // 添加
    SEL addCell = NSSelectorFromString(@"addCell:");
    if (section && [section respondsToSelector:addCell])
        WMInvoke1(section, addCell, cell);
    else if ([mgr respondsToSelector:addCell])
        WMInvoke1(mgr, addCell, cell);

    SEL addSec = NSSelectorFromString(@"addSection:");
    if (section && [mgr respondsToSelector:addSec])
        WMInvoke1(mgr, addSec, section);

    // 标记已插入 + 刷新
    objc_setAssociatedObject(vc, &kWMInserted, @YES, OBJC_ASSOCIATION_RETAIN);
    SEL reload = NSSelectorFromString(@"reloadData");
    if ([mgr respondsToSelector:reload]) WMInvoke0(mgr, reload);
    else {
        id tv = nil;
        if ([vc respondsToSelector:NSSelectorFromString(@"tableView")]) tv = [vc valueForKey:@"tableView"];
        if (!tv && [mgr respondsToSelector:NSSelectorFromString(@"getTableView")]) {
            @try { tv = [mgr valueForKey:@"tableView"]; } @catch (NSException *e) {}
        }
        if ([tv respondsToSelector:reload]) WMInvoke0(tv, reload);
    }
    WMLog(@"entry inserted");
}

// ============================================================
// 6. 微信设置页 hook（纯 runtime）
// ============================================================

// 保存原始实现
static IMP g_origViewDidLoad = NULL;
static IMP g_origViewWillAppear = NULL;

// 被替换的 viewDidLoad
static void WMViewDidLoad(id self, SEL _cmd) {
    if (g_origViewDidLoad)
        ((void (*)(id, SEL))g_origViewDidLoad)(self, _cmd);
    // 延后一点，等微信把 tableViewManager 准备好
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ WMInsertCell(self); });
}

// 被替换的 viewWillAppear:
static void WMViewWillAppear(id self, SEL _cmd, BOOL a) {
    if (g_origViewWillAppear)
        ((void (*)(id, SEL, BOOL))g_origViewWillAppear)(self, _cmd, a);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ WMInsertCell(self); });
}

// 给某个类装上 hook
static void WMHookSettingsClass(NSString *clsName) {
    Class cls = NSClassFromString(clsName);
    if (!cls) { WMLog(@"class %@ not found", clsName); return; }

    SEL vdl = NSSelectorFromString(@"viewDidLoad");
    SEL vwa = NSSelectorFromString(@"viewWillAppear:");

    // 只有当该类自己（或其父类链上）实现了目标方法时才 hook
    Method m1 = class_getInstanceMethod(cls, vdl);
    if (m1) {
        g_origViewDidLoad = method_setImplementation(m1, (IMP)WMViewDidLoad);
        WMLog(@"hooked %@ viewDidLoad", clsName);
    }
    Method m2 = class_getInstanceMethod(cls, vwa);
    if (m2) {
        g_origViewWillAppear = method_setImplementation(m2, (IMP)WMViewWillAppear);
        WMLog(@"hooked %@ viewWillAppear:", clsName);
    }
}

// 兜底：等微信主类都注册完再 hook
static void WMInstall(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 三个候选类名都试，哪个存在 hook 哪个
        NSArray *cands = @[@"SettingViewController", @"NewSettingViewController", @"MoreViewController"];
        for (NSString *n in cands) WMHookSettingsClass(n);
        WMLog(@"hooks installed");
    });
}

// ============================================================
// 7. 启动
// ============================================================
__attribute__((constructor))
static void WMLoader(void) {
    @autoreleasepool {
        WMLog(@"=== WeChatMerged loaded (Theos, no substrate) ===");
        WMWriteConf(WMReadConf());
        WMSetupPrivacy();
        // 微信的类在主二进制里，ctor 阶段可能还没注册，延迟后再 hook
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ WMInstall(); });
        // 再兜底一次
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ WMInstall(); });
    }
}
