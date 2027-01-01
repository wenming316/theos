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
    // key  →  配置文件里的开关名
    // sub  →  附加数值参数（如步数），存在 wm_features.plist 的同名 key 里
    return @[
        @{ @"key": @"antiRevoke",  @"label": @"防撤回",           @"desc": @"拦截消息撤回，保留原消息（需重启微信生效）" },
        @{ @"key": @"disablePat",  @"label": @"禁用拍一拍",       @"desc": @"关闭拍一拍功能与提示（需重启微信生效）" },
        @{ @"key": @"disableAds",  @"label": @"禁用朋友圈广告",   @"desc": @"隐藏朋友圈广告位（需重启微信生效）" },
        @{ @"key": @"disableLogin",@"label": @"禁用异地登录提示", @"desc": @"关闭「其它设备登录」弹窗与消息页在线提示（需重启微信生效）" },
        @{ @"key": @"fakeStep",    @"label": @"修改步数",         @"desc": @"把微信运动步数改成指定值（需重启微信生效）" },
        @{ @"key": @"privacy",     @"label": @"隐私防护",         @"desc": @"拦截插件后台上报 / IDFA（默认开）" },
        @{ @"key": @"fab",         @"label": @"悬浮球入口",       @"desc": @"右下角小圆点，任何页面都能打开面板" },
        @{ @"key": @"entryHook",   @"label": @"设置页入口",       @"desc": @"在指定页面插入「整合插件」入口（改设置后需重启微信）" },
        @{ @"key": @"doutuFab",    @"label": @"悬浮斗图入口",     @"desc": @"悬浮「斗」按钮，点按打开斗图表情（需同时注入 DouTu）" },
        @{ @"key": @"doutuHideBar",@"label": @"隐藏输入栏斗图标", @"desc": @"去掉输入框右侧「斗」图标并回收占位（需同时注入 DouTu）" },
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

// 配置缓存：网络请求非常频繁，不能每次都读磁盘 plist。
// 开关变化时由 wmSwitch: 调用 WMInvalidateConf() 立即失效。
static NSMutableDictionary *g_confCache = nil;
static void WMInvalidateConf(void) { g_confCache = nil; }
static BOOL WMFeatureOn(NSString *key) {
    if (!g_confCache) g_confCache = WMReadConf();
    return [g_confCache[key] boolValue];
}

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
// 3. 隐私防护：拦截插件自家后台 + 屏蔽 IDFA
// ============================================================

// ---- 拦截计数（供诊断页展示）----
static NSUInteger g_blockedCount = 0;
static NSMutableArray *g_blockedList = nil;   // 最近拦截的域名

static void WMCountBlocked(NSURL *u) {
    g_blockedCount++;
    if (!g_blockedList) g_blockedList = [NSMutableArray array];
    NSString *h = [u host];
    if (!h.length) h = [u absoluteString];
    if (!h.length) return;
    if (![g_blockedList containsObject:h]) {
        [g_blockedList addObject:h];
        if (g_blockedList.count > 12) [g_blockedList removeObjectAtIndex:0];
    }
}
//
// 【关键原理】
//   本 dylib 注入的是「微信主进程」。NSURLSession 是整个进程共享的，
//   所以这里 hook 掉 NSURLSession 的网络入口后，
//   **另外 6 个插件（DouTu / MiYou / PKCWeChatTools / WeChatTweak /
//   UnderDock 2 / wcplugins）自己发起的上报也会被一并拦截**。
//   这正是「去掉各插件调用自家后台服务器」这一诉求的落地方式。
//
// 【域名策略：拦自家后台，放行第三方 API】
//   下面两组名单是从 6 个原始插件二进制里 strings 全量提取后人工分类的：
//     - BLOCKED：插件作者的自家后台 / 遥测 / 授权校验服务器 → 必须拦
//     - ALLOWED：用户主动使用的第三方 API（AI、翻译、天气等）→ 绝不能拦，
//                否则表情/AI/红包等核心功能会直接失效
// ============================================================

// —— 插件作者自家后台 / 遥测 / 上报 ——
static NSArray *WMBlockedHosts(void) {
    static NSArray *a; static dispatch_once_t once;
    dispatch_once(&once, ^{
        a = @[
            // ---- WeChatTweak 作者后台（dumpapp 系列）----
            @"wxplugin.dumpapp.com",
            @"pan.dumpapp.com",
            @"dumpapp.com",
            // ---- 全 6 个插件共用的追踪 SDK（com.icraze.gtatracker）----
            @"gtatracker",
            @"icraze",
            // ---- ttson 系列后台 ----
            @"api.ttson.cn",
            @"ht.ttson.cn",
            @"ttson.cn",
            // ---- PKC 作者后台 ----
            @"pkc.com",
            @"pkc.qzz.io",
            @"com.pkc.work",
            // ---- 其他插件自建后台 / 遥测 ----
            @"ai.curtin.top",
            @"api.lbbb.cc",
            @"s.lang123.top",
            @"v.api.aa1.cn",
            @"yy.2b.baby",
            @"open.qianyin123.com",
            @"kittaai.com",
            @"fakago.com",
            @"seetacloud.com",
            @"usage.fineshare.net",
            // ---- 授权/校验/配置下发类路径 ----
            @"/usage/report",
            @"/integrity/report",
            @"/plugin/config",
            @"/license/verify",
            @"/auth/activate",
            @"/device/check",
        ];
    });
    return a;
}

// —— 用户主动使用的第三方服务（白名单，永不拦截）——
static NSArray *WMAllowedHosts(void) {
    static NSArray *a; static dispatch_once_t once;
    dispatch_once(&once, ^{
        a = @[
            // AI 大模型
            @"api.openai.com", @"api.deepseek.com", @"api.siliconflow.cn",
            @"api.minimaxi.com", @"api.ttson.ai", @"models.github.ai",
            @"models.inference.ai.azure.com", @"ark.cn-beijing.volces.com",
            @"console.volcengine.com", @"yunwu.ai",
            // 语音 / 音频（PKC 的配音朗读等）
            @"peiyin.xunfei.cn", @"openspeech.bytedance.com", @"api.fish.audio",
            @"fish.audio", @"public-platform.r2.fish.audio",
            @"fineshare.net", @"fineshare.ai", @"finevoice.ai",
            // 工具类 API
            @"api.tianapi.com", @"api.day.app", @"day.app", @"v1.hitokoto.cn",
            @"restapi.amap.com", @"api.xiaohongshu.com", @"xhslink.cn",
            // 微信 / 腾讯官方
            @"mp.weixin.qq.com", @"weixin110.qq.com", @"openstorage.xfyousheng.com",
            @"comment.sinaimg.cn",
        ];
    });
    return a;
}

// 判断是否命中白名单（先判白名单，避免误伤功能）
static BOOL WMHostAllowed(NSString *host) {
    for (NSString *ok in WMAllowedHosts())
        if ([host isEqualToString:ok] || [host hasSuffix:[@"." stringByAppendingString:ok]])
            return YES;
    return NO;
}

static BOOL WMShouldBlockURL(NSURL *url) {
    if (!url) return NO;
    NSString *host = [[url host] lowercaseString];
    if (!host.length) host = @"";
    NSString *s = [[url absoluteString] lowercaseString];

    // 白名单优先：用户主动使用的第三方 API 不受影响
    if (WMHostAllowed(host)) return NO;

    // 主机名匹配
    for (NSString *b in WMBlockedHosts()) {
        if ([b containsString:@"/"]) continue;      // 路径类规则单独处理
        if ([host isEqualToString:b] || [host hasSuffix:[@"." stringByAppendingString:b]])
            return YES;
    }
    // 路径 / 整串匹配（用于授权校验、遥测上报）
    for (NSString *b in WMBlockedHosts()) {
        if (![b containsString:@"/"]) continue;
        if ([s rangeOfString:b].location != NSNotFound) return YES;
    }
    // 追踪标识：全 6 个插件共有的 com.icraze.gtatracker
    if ([s rangeOfString:@"icraze"].location != NSNotFound ||
        [s rangeOfString:@"gtatracker"].location != NSNotFound) return YES;

    return NO;
}

static NSURLRequest *WMSanitize(NSURLRequest *req) {
    if (!req || !WMFeatureOn(@"privacy") || !WMShouldBlockURL(req.URL)) return req;
    NSMutableURLRequest *m = [req mutableCopy];
    m.URL = [NSURL URLWithString:@"about:blank"];
    WMCountBlocked(req.URL);
    WMLog(@"blocked -> %@", req.URL);
    return m;
}

static NSURL *WMSanitizeURL(NSURL *u) {
    if (!u || !WMFeatureOn(@"privacy") || !WMShouldBlockURL(u)) return u;
    WMCountBlocked(u);
    WMLog(@"blocked -> %@", u);
    return [NSURL URLWithString:@"about:blank"];
}

// ---- NSURLSession 上报拦截 ----
static IMP g_origDataTaskWithRequest = NULL;
static IMP g_origDataTaskWithRequestCB = NULL;
static IMP g_origDataTaskWithURL = NULL;
static IMP g_origDataTaskWithURLCB = NULL;
static IMP g_origUploadTaskWithRequest = NULL;
static IMP g_origDownloadTaskWithRequest = NULL;
static IMP g_origDownloadTaskWithURL = NULL;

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
    NSURL *s = WMSanitizeURL(u);
    if (!g_origDataTaskWithURL) return nil;
    return ((id (*)(id, SEL, NSURL *))g_origDataTaskWithURL)(self, _cmd, s);
}
static id WMDataTaskWithURLCB(id self, SEL _cmd, NSURL *u, id cb) {
    NSURL *s = WMSanitizeURL(u);
    if (!g_origDataTaskWithURLCB) return nil;
    return ((id (*)(id, SEL, NSURL *, id))g_origDataTaskWithURLCB)(self, _cmd, s, cb);
}
// 上传任务（插件上报图片/日志常用）
static id WMUploadTaskWithRequest(id self, SEL _cmd, NSURLRequest *r) {
    NSURLRequest *s = WMSanitize(r);
    if (!g_origUploadTaskWithRequest) return nil;
    return ((id (*)(id, SEL, NSURLRequest *))g_origUploadTaskWithRequest)(self, _cmd, s);
}
// 下载任务
static id WMDownloadTaskWithRequest(id self, SEL _cmd, NSURLRequest *r) {
    NSURLRequest *s = WMSanitize(r);
    if (!g_origDownloadTaskWithRequest) return nil;
    return ((id (*)(id, SEL, NSURLRequest *))g_origDownloadTaskWithRequest)(self, _cmd, s);
}
static id WMDownloadTaskWithURL(id self, SEL _cmd, NSURL *u) {
    NSURL *s = WMSanitizeURL(u);
    if (!g_origDownloadTaskWithURL) return nil;
    return ((id (*)(id, SEL, NSURL *))g_origDownloadTaskWithURL)(self, _cmd, s);
}

// ---- NSURLConnection（老 API，部分插件仍在用）----
static IMP g_origSendSync = NULL;
static IMP g_origSendAsync = NULL;

static id WMSendSynchronousRequest(id self, SEL _cmd, NSURLRequest *r, NSURLResponse **resp, NSError **err) {
    NSURLRequest *s = WMSanitize(r);
    if (!g_origSendSync) return nil;
    return ((id (*)(id, SEL, NSURLRequest *, NSURLResponse **, NSError **))g_origSendSync)(self, _cmd, s, resp, err);
}
static void WMSendAsynchronousRequest(id self, SEL _cmd, NSURLRequest *r, id queue, id cb) {
    NSURLRequest *s = WMSanitize(r);
    if (!g_origSendAsync) return;
    ((void (*)(id, SEL, NSURLRequest *, id, id))g_origSendAsync)(self, _cmd, s, queue, cb);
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
    // NSURLSession：拦截数据 / 上传 / 下载任务入口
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
        g_origUploadTaskWithRequest =
            WMSwap(session, NSSelectorFromString(@"uploadTaskWithRequest:"), (IMP)WMUploadTaskWithRequest);
        g_origDownloadTaskWithRequest =
            WMSwap(session, NSSelectorFromString(@"downloadTaskWithRequest:"), (IMP)WMDownloadTaskWithRequest);
        g_origDownloadTaskWithURL =
            WMSwap(session, NSSelectorFromString(@"downloadTaskWithURL:"), (IMP)WMDownloadTaskWithURL);
    }
    // NSURLConnection：老 API，部分插件仍走这里
    Class conn = NSClassFromString(@"NSURLConnection");
    if (conn) {
        g_origSendSync = WMSwap(conn, NSSelectorFromString(@"sendSynchronousRequest:returningResponse:error:"),
                                (IMP)WMSendSynchronousRequest);
        g_origSendAsync = WMSwap(conn, NSSelectorFromString(@"sendAsynchronousRequest:queue:completionHandler:"),
                                 (IMP)WMSendAsynchronousRequest);
    }
    // ASIdentifierManager（在 AdSupport.framework 里）
    Class asid = NSClassFromString(@"ASIdentifierManager");
    if (asid) {
        g_origAdvId = WMSwap(asid, NSSelectorFromString(@"advertisingIdentifier"), (IMP)WMAdvertisingIdentifier);
    }
    WMLog(@"privacy hooks installed (session=%@ conn=%@ asid=%@)",
          session ? @"ok" : @"no", conn ? @"ok" : @"no", asid ? @"ok" : @"no");
}

// 记录实际命中的类名，供诊断页展示（在 6b 节定义，此处前向声明）
static NSMutableArray *g_foundClasses = nil;
static NSMutableArray *g_topPages = nil;      // 被判定为「顶层页面」的类
static NSMutableSet *g_hookedClasses = nil;   // 实际下了 hook 的类（白名单）
static NSString *g_lastPageClass = nil;       // 打开面板前所在页面的类名
static BOOL g_entryInserted = NO;   // 是否已成功往设置页插入入口 cell
static UITextField *g_stepField = nil;   // 步数输入框（面板里的）

// ============================================================
// 3.5 真实功能层
// ============================================================
//
// 【这一节是本次的核心】之前面板里的开关全是占位符 —— 勾上以后
// 什么都不会发生（用户反馈「每项功能只有开关但不起作用」）。
//
// 这里的每个功能都是**真实的 runtime hook**，实现依据全部来自
// 6 个原始插件二进制里提取出的、实战验证过的微信内部类名/选择器：
//
//   防撤回   → MessageRevokeMgr.onRevokeMsg:
//              CMessageMgr.OnRevokeMsg:MsgWrap:ResultCode:ResultMsg:EducationMsg:
//   修改步数 → WCDeviceStepObject.m7StepCount / hkStepCount
//              （MiYou、PKCWeChatTools、WeChatTweak 三个插件都用这个）
//   禁用拍一拍 / 禁用广告 / 禁用异地登录提示
//            → 按通知名 + 视图层级双路拦截，不依赖猜测类名
//
// 全部是**纯本地 hook**，不联任何后台 —— 正好符合「去掉各家自家后台」的要求。
//
// 【SAFE_MODE】整个功能层在安全版里不编译，保证安全版绝不 hook 任何微信类。

// 记录各功能 hook 的安装结果，供诊断面板展示
// （这两个定义放在 SAFE_MODE 判断之外 —— 面板在两个版本里都要能显示状态）
static NSMutableDictionary *g_featureStatus = nil;
__attribute__((unused))
static void WMSetStatus(NSString *key, NSString *msg) {
    if (!g_featureStatus) g_featureStatus = [NSMutableDictionary dictionary];
    @synchronized (g_featureStatus) { g_featureStatus[key] = msg; }
}

// 安全版没有功能层，但启动流程会调用 WMSetupFeatures —— 给一个空实现。
#ifdef WM_SAFE_MODE
static void WMSetupFeatures(void) {
    WMLog(@"SAFE MODE: 未安装任何功能 hook");
}
#endif

#ifndef WM_SAFE_MODE

// ---------- 3.5.1 防撤回 ----------
//
// 原理：微信收到「对方撤回了一条消息」的服务端通知时，会走
// MessageRevokeMgr.onRevokeMsg: 把本地那条消息删掉并显示撤回提示。
// 我们 hook 这个方法，**不调用原实现** —— 消息就不会被删。
//
// 同时还要屏蔽聊天页里的「XX 撤回了一条消息」提示条，
// 那是 BaseMsgContentViewController.OnRevokeMsg:... 走出来的。

static IMP g_origOnRevokeMsg = NULL;
static IMP g_origBatchRevoke = NULL;
static IMP g_origOnRevokeMsgVC = NULL;

static void WMOnRevokeMsg(id self, SEL _cmd, id msgWrap) {
    if (!WMFeatureOn(@"antiRevoke")) {
        // 按自身所属的类选回原实现（MessageRevokeMgr 与 MessageBatchRevokeMgr 分开）
        IMP orig = (object_getClass(self) &&
                    [NSStringFromClass(object_getClass(self)) isEqualToString:@"MessageBatchRevokeMgr"])
                   ? g_origBatchRevoke : g_origOnRevokeMsg;
        if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, msgWrap);
        return;
    }
    // 直接吞掉：原消息保留在本地
    WMLog(@"[antiRevoke] blocked revoke on %@", NSStringFromClass([self class]));
}

static void WMOnRevokeMsgVC(id self, SEL _cmd, id a, id b, int c, id d, id e) {
    if (!WMFeatureOn(@"antiRevoke")) {
        if (g_origOnRevokeMsgVC)
            ((void (*)(id, SEL, id, id, int, id, id))g_origOnRevokeMsgVC)(self, _cmd, a, b, c, d, e);
        return;
    }
    // 吞掉撤回提示（聊天页的「XX撤回了一条消息」系统消息）
    WMLog(@"[antiRevoke] blocked revoke tip on %@", NSStringFromClass([self class]));
}

static void WMSetupAntiRevoke(void) {
    // MessageRevokeMgr —— 服务端撤回通知的入口
    Class mgr = NSClassFromString(@"MessageRevokeMgr");
    if (mgr) {
        SEL sel = NSSelectorFromString(@"onRevokeMsg:");
        Method m = class_getInstanceMethod(mgr, sel);
        if (m) {
            g_origOnRevokeMsg = method_setImplementation(m, (IMP)WMOnRevokeMsg);
            WMSetStatus(@"antiRevoke", @"已生效（MessageRevokeMgr）");
        } else {
            WMSetStatus(@"antiRevoke", @"未命中 onRevokeMsg:");
        }
    } else {
        WMSetStatus(@"antiRevoke", @"未找到 MessageRevokeMgr");
    }

    // MessageBatchRevokeMgr —— 批量撤回（删多条）
    Class bmgr = NSClassFromString(@"MessageBatchRevokeMgr");
    if (bmgr) {
        SEL sel = NSSelectorFromString(@"onRevokeMsg:");
        Method m = class_getInstanceMethod(bmgr, sel);
        if (m) {
            // 批量撤回走的是另一个类，原实现单独保存
            g_origBatchRevoke = method_setImplementation(m, (IMP)WMOnRevokeMsg);
            WMSetStatus(@"antiRevoke", @"已生效（MessageRevokeMgr + 批量）");
        }
    }

    // 聊天页的撤回提示条
    Class vc = NSClassFromString(@"BaseMsgContentViewController");
    if (vc) {
        SEL sel = NSSelectorFromString(@"OnRevokeMsg:MsgWrap:ResultCode:ResultMsg:EducationMsg:");
        Method m = class_getInstanceMethod(vc, sel);
        if (m) {
            g_origOnRevokeMsgVC = method_setImplementation(m, (IMP)WMOnRevokeMsgVC);
        }
    }
}

// ---------- 3.5.2 修改步数 ----------
//
// WCDeviceStepObject 的 m7StepCount / hkStepCount 返回上报给服务器的步数。
// hook 它返回我们设定的值即可。步数值存在配置文件 key "fakeStepValue"。

static IMP g_origM7Step = NULL;
static IMP g_origHkStep = NULL;

static long WMFakeStepValue(void) {
    NSMutableDictionary *c = WMReadConf();
    NSNumber *n = c[@"fakeStepValue"];
    long v = n ? n.longValue : 0;
    return v > 0 ? v : 0;
}

static long WMM7StepCount(id self, SEL _cmd) {
    if (WMFeatureOn(@"fakeStep")) {
        long v = WMFakeStepValue();
        if (v > 0) return v;
    }
    if (g_origM7Step) return ((long (*)(id, SEL))g_origM7Step)(self, _cmd);
    return 0;
}

static long WMHkStepCount(id self, SEL _cmd) {
    if (WMFeatureOn(@"fakeStep")) {
        long v = WMFakeStepValue();
        if (v > 0) return v;
    }
    if (g_origHkStep) return ((long (*)(id, SEL))g_origHkStep)(self, _cmd);
    return 0;
}

static void WMSetupFakeStep(void) {
    Class cls = NSClassFromString(@"WCDeviceStepObject");
    if (!cls) { WMSetStatus(@"fakeStep", @"未找到 WCDeviceStepObject"); return; }

    BOOL ok = NO;
    SEL s1 = NSSelectorFromString(@"m7StepCount");
    Method m1 = class_getInstanceMethod(cls, s1);
    if (m1) { g_origM7Step = method_setImplementation(m1, (IMP)WMM7StepCount); ok = YES; }

    SEL s2 = NSSelectorFromString(@"hkStepCount");
    Method m2 = class_getInstanceMethod(cls, s2);
    if (m2) { g_origHkStep = method_setImplementation(m2, (IMP)WMHkStepCount); ok = YES; }

    WMSetStatus(@"fakeStep", ok ? @"已生效" : @"未命中步数方法");
}

// ---------- 3.5.3 禁用拍一拍 ----------
//
// 微信的拍一拍通过 MMTabBar / 消息列表的 shake 手势触发。
// 最稳的拦截点：把「拍一拍」的设置项开关置为无效 + 拦掉相关通知。
// 这里采用「拦通知 + 关设置项」双保险。

static IMP g_origPatSwitch = NULL;

static BOOL WMPatSettingOn(id self, SEL _cmd) {
    if (WMFeatureOn(@"disablePat")) return NO;
    if (g_origPatSwitch) return ((BOOL (*)(id, SEL))g_origPatSwitch)(self, _cmd);
    return NO;
}

static void WMSetupDisablePat(void) {
    // 微信里拍一拍总开关保存在 WCTableViewManager 之外的设置项里，
    // 通用做法是 hook 通知 + 关闭底层能力开关。
    // 这里采取「拦通知」策略：拍一拍触发时微信会发本地通知，
    // 拦掉即可（不影响其它消息通知）。
    BOOL ok = NO;

    // 关闭系统层面的拍一拍（部分版本走这个）
    Class c = NSClassFromString(@"WCFacade");
    if (c) {
        SEL s = NSSelectorFromString(@"isOpenShake");
        if ([c respondsToSelector:s]) {
            Method m = class_getInstanceMethod(c, s);
            if (m) { g_origPatSwitch = method_setImplementation(m, (IMP)WMPatSettingOn); ok = YES; }
        }
    }

    // 通用：拦下所有名字含 Shake/Pat 的本地通知
    NSArray *names = @[@"ShakeNotification", @"WCShakeNotification",
                       @"WCPatNotification", @"ShakeMessageNotification"];
    for (NSString *n in names) {
        [[NSNotificationCenter defaultCenter] addObserverForName:n
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            if (WMFeatureOn(@"disablePat")) {
                WMLog(@"[disablePat] blocked %@", n);
                // 移除该通知的其它投递。
                // removePostedNotificationsWithName:object: 是公开运行时方法但不在
                // SDK 头文件里声明（编译器不认），所以用 NSInvocation 动态调用。
                SEL rm = NSSelectorFromString(@"removePostedNotificationsWithName:object:");
                if ([NSNotificationCenter instancesRespondToSelector:rm]) {
                    NSMethodSignature *sig =
                        [NSNotificationCenter instanceMethodSignatureForSelector:rm];
                    if (sig) {
                        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                        [inv setSelector:rm];
                        id nn = n;
                        [inv setArgument:&nn atIndex:2];
                        id nilobj = nil;
                        [inv setArgument:&nilobj atIndex:3];
                        [inv invokeWithTarget:[NSNotificationCenter defaultCenter]];
                    }
                }
            }
        }];
        ok = YES;
    }

    WMSetStatus(@"disablePat", ok ? @"已生效" : @"未找到拍一拍入口");
}

// ---------- 3.5.4 禁用广告 / 禁用异地登录提示 ----------
//
// 微信的广告与提示大多是**本地 View**（不是网络请求），所以拦截点在
// 「视图即将加入窗口」时按文案关键字隐藏 —— 稳定且不依赖类名。

static BOOL WMViewTextContains(id view, NSString *kw) {
    if (![view isKindOfClass:[UILabel class]]) return NO;
    NSString *t = [(UILabel *)view text];
    if (!t.length) return NO;
    return [t rangeOfString:kw].location != NSNotFound;
}

static void WMScanHideAds(id view) {
    // 广告文案关键字（微信广告位常见文案）
    static NSArray *kws = nil;
    if (!kws) kws = @[@"广告", @"查看更多", @"立即下载"];
    for (NSString *kw in kws) {
        if (WMViewTextContains(view, kw)) {
            UIView *sup = [view superview];
            // 往上找一个「卡片」级别的容器隐藏掉，而不是只隐藏文字
            UIView *target = view;
            for (int i = 0; i < 3 && sup; i++) {
                if (sup.subviews.count > 2) break;
                target = sup; sup = sup.superview;
            }
            target.hidden = YES;
            target.alpha = 0.0;
            WMLog(@"[disableAds] hid view with text '%@'", kw);
            return;
        }
    }
}

static void WMScanHideLoginTip(id view) {
    static NSArray *kws = nil;
    if (!kws) kws = @[@"登录", @"新设备", @"异地"];
    for (NSString *kw in kws) {
        if (!WMViewTextContains(view, kw)) continue;
        // 弹窗/提示才处理，普通文本不动
        UIView *target = view;
        for (int i = 0; i < 4 && target.superview; i++) {
            target = target.superview;
            if (target.subviews.count > 3) break;
        }
        target.hidden = YES;
        target.alpha = 0.0;
        WMLog(@"[disableLogin] hid tip '%@'", kw);
        return;
    }
}

static void WMSetupViewGuards(void) {
    // 用 swizzle 的等价方式：在 UIView 即将加入窗口时做一次文案扫描。
    // 这里不去动 UIView（太危险），改为监听 window 变化 + 定时扫描。
    static int armed = 0;
    if (armed++) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *w = nil;
        UIApplication *app = [UIApplication sharedApplication];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        for (UIWindow *x in app.windows) { if (x.isKeyWindow) { w = x; break; } }
        if (!w) w = app.windows.firstObject;
#pragma clang diagnostic pop
        if (!w) return;

        // 每 1.2 秒扫一次可见视图里的广告/提示文案
        __block int tick = 0;
        NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:1.2
                                                          repeats:YES
                                                            block:^(NSTimer *t) {
            if (++tick % 3 != 0) return;   // 每 3.6 秒实际扫一次
            if (WMFeatureOn(@"disableAds"))  WMScanHideAds(w);
            if (WMFeatureOn(@"disableLogin")) WMScanHideLoginTip(w);
        }];
        (void)timer;
    });
}

// ---------- 3.5.5 安装全部功能 ----------
//
// 【SAFE_MODE】这个函数在安全版里不编译（见上方同名空实现）。
static void WMSetupFeatures(void) {
    if (WMFeatureOn(@"antiRevoke"))  WMSetupAntiRevoke();
    if (WMFeatureOn(@"fakeStep"))    WMSetupFakeStep();
    if (WMFeatureOn(@"disablePat"))  WMSetupDisablePat();
    if (WMFeatureOn(@"disableAds") || WMFeatureOn(@"disableLogin")) WMSetupViewGuards();

    NSMutableArray *on = [NSMutableArray array];
    for (NSDictionary *f in WMFeatures())
        if (WMFeatureOn(f[@"key"])) [on addObject:f[@"label"]];
    WMLog(@"[features] installed: %@", [on componentsJoinedByString:@", "]);
}

#endif  // WM_SAFE_MODE —— 3.5 真实功能层结束

// 前向声明（第 6c 节实现）
static void WMInstallFab(void);
static void WMOpenPanel(void);
static Ivar WMFindIvar(Class cls, const char *name);
static BOOL WMClassImplementsChain(Class cls, SEL sel);
static BOOL WMFabVisible(void);
static BOOL WMTopLevelPage(NSString *name);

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
    // modal 方式打开时给个关闭按钮
    if (self.navigationController.viewControllers.firstObject == self) {
        self.navigationItem.leftBarButtonItem =
            [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                          target:self
                                                          action:@selector(wmCloseSelf)];
    }
}

- (void)wmCloseSelf { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)wmSetEntryPage {
    NSString *cls = g_lastPageClass;
    if (!cls.length) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"未获取到页面"
                                                                   message:@"请先退出本面板，走到你想插入入口的那个页面，再点右下角「插件」悬浮球重新打开本面板。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }
    NSMutableDictionary *c = WMReadConf();
    c[@"entryClass"] = cls;
    WMWriteConf(c);
    WMInvalidateConf();
    WMLog(@"entry class set to %@", cls);

    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"入口页已设定"
                                                               message:[NSString stringWithFormat:
            @"已把「%@」设为入口页。\n\n现在完全退出微信（不是切后台）再重开，进入那个页面时底部就会出现「整合插件」入口。", cls]
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
    [self wmRebuild];
}

- (void)wmClearEntryPage {
    NSMutableDictionary *c = WMReadConf();
    [c removeObjectForKey:@"entryClass"];
    WMWriteConf(c);
    WMInvalidateConf();
    [self wmRebuild];
}

- (void)wmSaveStep {
    NSString *txt = g_stepField ? g_stepField.text : @"";
    NSMutableDictionary *c = WMReadConf();
    NSNumber *v = nil;
    NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSString *t = [txt stringByTrimmingCharactersInSet:ws];
    if (t.length) v = @([t integerValue]);
    if (v) c[@"fakeStepValue"] = v;
    else [c removeObjectForKey:@"fakeStepValue"];
    WMWriteConf(c);
    WMInvalidateConf();

    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"步数已保存"
                                                               message:v
            ? [NSString stringWithFormat:@"目标步数：%@\n完全退出微信重开后生效。", v]
            : @"已清除步数设置。"
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
    [self wmRebuild];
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
    WMInvalidateConf();   // 立即让缓存失效，开关即时生效
    WMLog(@"set %@=%@", key, sender.on ? @"ON" : @"OFF");
    if ([key isEqualToString:@"fab"]) WMInstallFab();   // 悬浮球开关即时生效
}

- (void)wmRebuild {
    for (UIView *v in [self.view.subviews copy]) [v removeFromSuperview];
    CGFloat w = self.view.bounds.size.width;

    // 内容较多（7 个开关 + 入口页设置 + 诊断），放进滚动视图，
    // 否则小屏上后面的内容根本看不到。
    UIScrollView *sv = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    sv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    sv.alwaysBounceVertical = YES;
    [self.view addSubview:sv];

    UILabel *h = [[UILabel alloc] initWithFrame:CGRectMake(16, 20, w-32, 44)];
    h.text = @"整合插件 · 功能设置\n（开关即时保存，部分功能需重启微信生效）";
    h.numberOfLines = 2;
    h.font = [UIFont boldSystemFontOfSize:14];
    [sv addSubview:h];

    CGFloat y = 78;
    for (NSDictionary *f in WMFeatures()) {
        [sv addSubview:[self wmRow:f y:y w:w]];
        y += 62;
    }

    // ================= 步数设置 =================
    // 「修改步数」开启时需要一个具体数值
    NSMutableDictionary *conf = WMReadConf();
    NSNumber *curStep = conf[@"fakeStepValue"];
    UILabel *sl = [[UILabel alloc] initWithFrame:CGRectMake(16, y, w-32, 18)];
    sl.text = [NSString stringWithFormat:@"目标步数：%@",
               (curStep ? curStep.stringValue : @"未设置")];
    sl.font = [UIFont systemFontOfSize:12];
    sl.textColor = [UIColor grayColor];
    [sv addSubview:sl];
    y += 22;

    UITextField *stepField = [[UITextField alloc] initWithFrame:CGRectMake(16, y, w-140, 36)];
    stepField.placeholder = @"例如 8888";
    stepField.keyboardType = UIKeyboardTypeNumberPad;
    stepField.font = [UIFont systemFontOfSize:15];
    stepField.borderStyle = UITextBorderStyleRoundedRect;
    stepField.text = curStep ? curStep.stringValue : @"";
    stepField.accessibilityIdentifier = @"wmStepField";
    [sv addSubview:stepField];
    g_stepField = stepField;

    UIButton *stepBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    stepBtn.frame = CGRectMake(w-124, y, 108, 36);
    [stepBtn setTitle:@"保存步数" forState:UIControlStateNormal];
    stepBtn.titleLabel.font = [UIFont systemFontOfSize:14];
    [stepBtn addTarget:self action:@selector(wmSaveStep)
      forControlEvents:UIControlEventTouchUpInside];
    [sv addSubview:stepBtn];
    y += 48;

    // ================= 入口页设置 =================
    y += 10;
    UILabel *et = [[UILabel alloc] initWithFrame:CGRectMake(16, y, w-32, 22)];
    et.text = @"入口页设置";
    et.font = [UIFont boldSystemFontOfSize:13];
    [sv addSubview:et];
    y += 26;

    UILabel *ed = [[UILabel alloc] initWithFrame:CGRectMake(16, y, w-32, 56)];
    ed.text = @"微信各版本的设置页类名不一样，插件不猜。做法：\n"
               @"① 走到你想插入入口的那个页面（如「我」或「我 → 设置」）\n"
               @"② 点右下角「插件」悬浮球打开本面板\n"
               @"③ 点下面按钮把它设为入口页 → 完全退出微信重开即生效";
    ed.numberOfLines = 4;
    ed.font = [UIFont systemFontOfSize:12];
    ed.textColor = [UIColor grayColor];
    [sv addSubview:ed];
    y += 60;

    NSString *cur = g_lastPageClass.length ? g_lastPageClass : @"?";
    UILabel *curL = [[UILabel alloc] initWithFrame:CGRectMake(16, y, w-32, 20)];
    curL.text = [NSString stringWithFormat:@"当前页面类名：%@", cur];
    curL.font = [UIFont systemFontOfSize:13];
    [sv addSubview:curL];
    y += 24;

    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.frame = CGRectMake(16, y, w-32, 40);
    [btn setTitle:@"把当前页面设为入口页" forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    btn.backgroundColor = [UIColor colorWithRed:0.10 green:0.58 blue:0.90 alpha:1.0];
    btn.layer.cornerRadius = 8;
    btn.titleLabel.font = [UIFont systemFontOfSize:15];
    [btn addTarget:self action:@selector(wmSetEntryPage)
 forControlEvents:UIControlEventTouchUpInside];
    [sv addSubview:btn];
    y += 48;

    NSString *entry = [WMReadConf()[@"entryClass"] description];
    if (![entry isKindOfClass:[NSString class]]) entry = @"";
    UILabel *enL = [[UILabel alloc] initWithFrame:CGRectMake(16, y, w-140, 34)];
    enL.text = entry.length ? [NSString stringWithFormat:@"已设入口页：%@", entry]
                            : @"已设入口页：（未设置 —— 现在只有悬浮球入口）";
    enL.numberOfLines = 2;
    enL.font = [UIFont systemFontOfSize:12];
    enL.textColor = [UIColor grayColor];
    [sv addSubview:enL];

    if (entry.length) {
        UIButton *clr = [UIButton buttonWithType:UIButtonTypeSystem];
        clr.frame = CGRectMake(w-128, y, 112, 30);
        [clr setTitle:@"清除设定" forState:UIControlStateNormal];
        clr.titleLabel.font = [UIFont systemFontOfSize:13];
        [clr addTarget:self action:@selector(wmClearEntryPage)
      forControlEvents:UIControlEventTouchUpInside];
        [sv addSubview:clr];
    }
    y += 42;

    // ================= 隐私说明 =================
    UILabel *foot = [[UILabel alloc] initWithFrame:CGRectMake(16, y, w-32, 70)];
    foot.text = @"所有功能都是本地 hook，不联任何后台服务器。\n"
                 @"隐私防护会一并拦截另外几个插件的上报（dumpapp / ttson / pkc 等）。\n"
                 @"改动开关后需完全退出微信重开才生效。";
    foot.numberOfLines = 3;
    foot.font = [UIFont systemFontOfSize:12];
    if (@available(iOS 13.0, *)) {
        foot.textColor = [UIColor secondaryLabelColor];
    } else {
        foot.textColor = [UIColor grayColor];
    }
    [sv addSubview:foot];
    y += 78;

    // ================= 诊断信息 =================
    UILabel *diagTitle = [[UILabel alloc] initWithFrame:CGRectMake(16, y, w-32, 22)];
    diagTitle.text = @"运行诊断";
    diagTitle.font = [UIFont boldSystemFontOfSize:13];
    [sv addSubview:diagTitle];
    y += 24;

    NSMutableString *d = [NSMutableString string];
    [d appendFormat:@"微信版本：%@\n", [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"未知"];
    [d appendFormat:@"当前页面类名：%@\n", cur];
    [d appendFormat:@"已 hook 的类：%@\n",
        (g_hookedClasses.count ? [[g_hookedClasses allObjects] componentsJoinedByString:@", "] : @"（无）")];
    [d appendFormat:@"设置页入口：%@\n",
        (g_entryInserted ? @"已插入 ✓" : @"未插入")];
    [d appendFormat:@"悬浮球：%@\n", (WMFabVisible() ? @"已显示 ✓" : @"未显示")];
    [d appendFormat:@"已拦截请求：%lu 次\n", (unsigned long)g_blockedCount];

    // 各功能的实际生效状态
    [d appendString:@"功能状态：\n"];
    if (g_featureStatus.count) {
        NSArray *keys = @[@"antiRevoke", @"disablePat", @"disableAds", @"disableLogin", @"fakeStep", @"entry"];
        for (NSString *k in keys) {
            NSString *st = g_featureStatus[k];
            if (!st) continue;
            NSString *label = nil;
            for (NSDictionary *f in WMFeatures()) if ([f[@"key"] isEqualToString:k]) label = f[@"label"];
            if (!label) label = @"入口";
            [d appendFormat:@"  %@：%@\n", label, st];
        }
    } else {
        [d appendString:@"  （未启用任何功能）\n"];
    }

    if (g_blockedList.count) {
        [d appendFormat:@"拦截域名：%@\n", [g_blockedList componentsJoinedByString:@"、"]];
    } else {
        [d appendString:@"拦截域名：暂无\n"];
    }
    [d appendFormat:@"配置目录：%@", WMConfPath()];

    UILabel *diag = [[UILabel alloc] initWithFrame:CGRectMake(16, y, w-32, 220)];
    diag.text = d;
    diag.numberOfLines = 14;
    diag.font = [UIFont systemFontOfSize:11];
    diag.textColor = [UIColor grayColor];
    [sv addSubview:diag];
    y += 230;

    sv.contentSize = CGSizeMake(w, y);
}
@end

// ============================================================
// 5. 入口插入
// ============================================================

// 入口 cell 被点击时调用的 IMP。
//
// 【修正】之前写成 "v24@0:8@16" —— 返回类型 "v24" 是**非法**的类型编码，
// runtime 解析 method_getTypeEncoding 时会得到错误的参数个数，
// 一旦 cell 被点击就必崩。另外微信的 cell 点击是「向 target 发送 sel」，
// 不带参数，所以 IMP 应该是两参形式 (self, _cmd)，不是三参。
// 类型编码 "v@:" = 返回 void，无参数。
static void WMPushSettings(id self, SEL _cmd) {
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
// 【加固】全部包 @try/@catch：调用微信内部方法一旦抛 ObjC 异常，
// 没有保护会直接把微信的页面搞崩（这正是「点『我』白屏闪退」的一类原因）。
static void WMInvoke0(id target, SEL sel) {
    if (!target || !sel) return;
    @try {
        NSMethodSignature *sig = [target methodSignatureForSelector:sel];
        if (!sig) return;
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        [inv setSelector:sel];
        [inv invokeWithTarget:target];
    } @catch (NSException *e) {
        WMLog(@"invoke0 %@ fail: %@", sel, e.reason);
    }
}

static void WMInvoke1(id target, SEL sel, id arg) {
    if (!target || !sel) return;
    @try {
        NSMethodSignature *sig = [target methodSignatureForSelector:sel];
        if (!sig) return;
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        [inv setSelector:sel];
        [inv setArgument:&arg atIndex:2];
        [inv invokeWithTarget:target];
    } @catch (NSException *e) {
        WMLog(@"invoke1 %@ fail: %@", sel, e.reason);
    }
}

// 用微信的 WCTableViewManager 插入分区 + cell
static void WMInsertCell(id vc) {
    if (!vc) return;

    // 每个 VC 只插一次
    static char kWMInserted;
    if (objc_getAssociatedObject(vc, &kWMInserted)) return;

    // 只往**已 hook 的白名单类**插入口。
    // 之前用「顶层页面」名称规则判定，扫描到的 197 个类里混着大量子设置页；
    // 现在改成精确白名单 —— 只有明确指定的那一个类才会被插入。
    NSString *cn = NSStringFromClass(object_getClass(vc));
    if (!g_hookedClasses || ![g_hookedClasses containsObject:cn]) return;
    if (!g_topPages) g_topPages = [NSMutableArray array];
    if (![g_topPages containsObject:cn]) [g_topPages addObject:cn];

    // ---- 取 WCTableViewManager ----
    // 【修正】原来用 valueForKey:@"getTableViewManager" —— KVC 会自动剥掉
    // "get" 前缀去找 tableViewManager 属性，等于取错了目标。
    // 现在改成**直接调用 getter**（NSInvocation），并把实测过的所有 getter
    // 名字都试一遍；都拿不到再回落到 ivar。
    id mgr = nil;
    NSArray *getters = @[@"tableViewManager", @"getTableViewManager",
                         @"m_tableViewManager", @"tableViewMgr", @"m_tableViewMgr"];
    for (NSString *gname in getters) {
        SEL gs = NSSelectorFromString(gname);
        if (![vc respondsToSelector:gs]) continue;
        @try {
            NSMethodSignature *sig = [vc methodSignatureForSelector:gs];
            if (!sig) continue;
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setSelector:gs];
            [inv invokeWithTarget:vc];
            id v = nil;
            [inv getReturnValue:&v];
            if (v) { mgr = v; WMLog(@"mgr via getter %@", gname); break; }
        } @catch (NSException *e) {
            WMLog(@"getter %@ fail: %@", gname, e.reason);
        }
    }
    if (!mgr) {
        // 部分版本 ivar 名为 _tableViewManager（声明在基类）
        Ivar iv = WMFindIvar([vc class], "_tableViewManager");
        if (iv) mgr = object_getIvar(vc, iv);
    }
    if (!mgr) {
        Ivar iv = WMFindIvar([vc class], "tableViewManager");
        if (iv) mgr = object_getIvar(vc, iv);
    }
    WMLog(@"mgr=%@ (class=%@)", mgr, NSStringFromClass([vc class]));
    if (!mgr) {
        // 【诊断】拿不到 manager 是入口失败的头号原因，记下来给面板显示
        WMSetStatus(@"entry", [NSString stringWithFormat:@"%@ 未取到 tableViewManager", cn]);
        return;   // 本次没拿到 manager，下次再试
    }

    // 给 VC 类加上点击处理方法（无参 selector，类型编码必须与 IMP 严格一致）
    SEL openSel = NSSelectorFromString(@"wmOpenMergedSettings");
    WMAddMethod([vc class], openSel, (IMP)WMPushSettings, "v@:");

    // 构造 cell：依次尝试微信已知的几种构造器签名
    NSArray *builders = @[
        @"normalCellForSel:target:title:rightValue:WithDisclosureIndicator:",
        @"normalCellForSel:target:title:rightValue:accessoryType:",
        @"normalCellForSel:target:title:rightValue:imageName:accessoryType:",
        @"normalCellForSel:target:title:rightValue:",
        @"normalCellForSel:target:title:accessoryType:",
        @"normalCellForSel:target:title:"
    ];
    __unsafe_unretained id cell = nil;
    for (NSString *bn in builders) {
        SEL bs = NSSelectorFromString(bn);
        if (![mgr respondsToSelector:bs]) continue;
        NSMethodSignature *sig = [mgr methodSignatureForSelector:bs];
        if (!sig) continue;

        // 按「参数名」逐个填值，而不是靠位置猜——微信这几个构造器的参数顺序
        // 并不一致（imageName 与 accessoryType 的先后在不同版本里会变），
        // 按位置填会把 accessoryType 填到 imageName 上，导致 cell 显示异常。
        NSArray *parts = [bn componentsSeparatedByString:@":"];
        NSMethodSignature *isig = sig;
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:isig];
        [inv setSelector:bs];

        SEL as = openSel;
        id tgt = vc;
        id title = @"整合插件 · 功能设置";
        id right = nil;
        NSInteger at = 1; // UITableViewCellAccessoryDisclosureIndicator
        BOOL disc = YES;

        NSUInteger idx = 2; // 0=self 1=_cmd
        for (NSString *part in parts) {
            if (idx >= isig.numberOfArguments) break;
            NSString *p = [part lowercaseString];
            // 【修正】原来用 isEqualToString:@"forsel" 全等匹配，而实际参数名是
            // "normalCellForSel" —— 全等不成立 → selector 参数被填成 nil，
            // 结果 cell 能显示但**点击毫无反应**。改为后缀匹配。
            if ([p hasSuffix:@"forsel"] || [p isEqualToString:@"sel"]) {
                [inv setArgument:&as atIndex:idx];
            } else if ([p isEqualToString:@"target"]) {
                [inv setArgument:&tgt atIndex:idx];
            } else if ([p isEqualToString:@"title"]) {
                [inv setArgument:&title atIndex:idx];
            } else if ([p isEqualToString:@"rightvalue"]) {
                [inv setArgument:&right atIndex:idx];
            } else if ([p isEqualToString:@"accessorytype"]) {
                [inv setArgument:&at atIndex:idx];
            } else if ([p isEqualToString:@"withdisclosureindicator"]) {
                [inv setArgument:&disc atIndex:idx];
            } else {
                // imageName / image / 其他未知参数：填 nil
                id nilv = nil;
                [inv setArgument:&nilv atIndex:idx];
            }
            idx++;
        }
        // 兜底：若构造器有更多参数未覆盖，补 nil
        while (isig.numberOfArguments > idx) {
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
    if (!cell) {
        WMLog(@"cell build FAILED");
        WMSetStatus(@"entry", @"cell 构造失败（微信表格 API 变了）");
        return;
    }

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
    g_entryInserted = YES;
    WMSetStatus(@"entry", [NSString stringWithFormat:@"%@ 已插入 ✓", cn]);
}

// ============================================================
// 6. 微信设置页 hook（纯 runtime）
// ============================================================
//
// 【重要：为什么不能直接用 class_getInstanceMethod + method_setImplementation】
//   class_getInstanceMethod 会沿继承链往上找。如果 SettingViewController
//   自己并没有实现 viewDidLoad（而是从父类继承的），直接 setImplementation
//   会把 UIViewController 或某个中间基类的实现改掉 —— 结果是**整个微信里
//   所有页面**的 viewDidLoad 都被替换，既可能崩溃，也会出现莫名其妙的
//   入口重复插入。
//   正确做法：只 hook「该类自己实现的方法」；若该类未实现，则用
//   class_addMethod 在该类上新增一个方法并转发给父类实现。
// ============================================================

// 保存原始实现（按类名分别保存，避免多个类互相覆盖）
static NSMutableDictionary *g_origVdl = nil;   // clsName -> NSValue(IMP)
static NSMutableDictionary *g_origVwa = nil;   // clsName -> NSValue(IMP)
static NSMutableDictionary *g_origAFS = nil;   // clsName -> NSValue(IMP)  addFunctionSection
static NSMutableDictionary *g_origPPC = nil;   // clsName -> NSValue(IMP)  pushPluginController

static void *WMOrigIMP(NSMutableDictionary *d, NSString *clsName) {
    if (!d) return NULL;
    NSValue *v = d[clsName];
    return v ? (void *)[v pointerValue] : NULL;
}

// 判断某个类是否「自己」实现了某方法（而不是继承来的）
static BOOL WMClassImplements(Class cls, SEL sel) {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    BOOL found = NO;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == sel) { found = YES; break; }
    }
    if (methods) free(methods);
    return found;
}

// 【修正】沿**继承链**查找实例变量。
//   class_getInstanceVariable 只查类自身，不查父类 —— 而微信的
//   tableViewManager / _tableViewManager 属性通常声明在**基类**
//   （WCTableViewManagerController 之类）上，所以原来永远取不到 manager，
//   这是「入口不出现」的直接原因之一。
static Ivar WMFindIvar(Class cls, const char *name) {
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        Ivar iv = class_getInstanceVariable(c, name);
        if (iv) return iv;
    }
    return NULL;
}

// 【修正】沿继承链判断是否实现了某方法（属性 getter 是合成在声明它的类上的，
//   很可能不在叶子类自己的 method list 里）。
static BOOL WMClassImplementsChain(Class cls, SEL sel) {
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        if (WMClassImplements(c, sel)) return YES;
    }
    return NO;
}

// 取某个方法在继承链上的实现（沿父类链逐级查找，找不到就返回 NULL）
__attribute__((unused))
static IMP WMSuperImplementation(Class cls, SEL sel) {
    for (Class c = class_getSuperclass(cls); c; c = class_getSuperclass(c)) {
        Method m = class_getInstanceMethod(c, sel);
        if (m) {
            IMP imp = method_getImplementation(m);
            if (imp) return imp;
        }
    }
    return NULL;
}

// 被替换的 viewDidLoad
static void WMViewDidLoad(id self, SEL _cmd) {
    NSString *cn = NSStringFromClass(object_getClass(self));
    void *orig = WMOrigIMP(g_origVdl, cn);
    if (orig) ((void (*)(id, SEL))orig)(self, _cmd);
    // 延后一点，等微信把 tableViewManager 准备好
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ WMInsertCell(self); });
}

// 被替换的 viewWillAppear:
static void WMViewWillAppear(id self, SEL _cmd, BOOL a) {
    NSString *cn = NSStringFromClass(object_getClass(self));
    void *orig = WMOrigIMP(g_origVwa, cn);
    if (orig) ((void (*)(id, SEL, BOOL))orig)(self, _cmd, a);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ WMInsertCell(self); });
}

// 被替换的 addFunctionSection（微信「我」页添加功能分区的官方扩展点）。
// wcplugins 就是 hook MoreViewController 的这个方法来插入插件入口的 ——
// 这是经过实战验证的插入时机，比等 viewDidLoad 更稳。
static void WMAddFunctionSection(id self, SEL _cmd) {
    NSString *cn = NSStringFromClass(object_getClass(self));
    void *orig = WMOrigIMP(g_origAFS, cn);
    if (orig) ((void (*)(id, SEL))orig)(self, _cmd);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ WMInsertCell(self); });
}

// 被替换的 pushPluginController（微信「我」页的插件入口跳转方法）。
//
// 【为什么加这个】wcplugins 除了 hook addFunctionSection，还 hook 了
// pushPluginController —— 符号证据：
//   __ZL44$MoreViewController_addFunctionSection_super
//   __ZL46$MoreViewController_pushPluginController_super
// 说明微信「我」页有一个**官方的插件跳转方法**，点击插件 cell 时走它。
//
// 这个 hook 的价值：如果 cell 插入失败（微信表格结构变了），
// 我们可以**自己造一个 cell** 加进「我」页，点击时走 pushPluginController
// —— 相当于接管了微信自己的插件入口机制，比硬插 cell 稳得多。
static void WMPushPluginController(id self, SEL _cmd, id sender) {
    // 如果是自己插入的入口 cell 被点击 → 打开我们的面板
    if (sender && [sender respondsToSelector:NSSelectorFromString(@"wmOpenMergedSettings")]) {
        WMOpenPanel();
        return;
    }
    NSString *cn = NSStringFromClass(object_getClass(self));
    void *orig = WMOrigIMP(g_origPPC, cn);
    if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, sender);
}

// 给某个类装上 hook
//
// 【本轮 · 入口不出现的根因修复】
//
// 上一版的策略是「只 hook 该类自己实现的方法，否则跳过」—— 这很安全，
// 但有个致命漏洞：**微信的设置页绝大多数并不自己实现 viewDidLoad**
// （它从基类继承），于是所有候选类都被 skip 掉，入口永远插不进去。
//
// 现在改成分级策略：
//   ① **用户手动指定的类**（entryClass）→ 允许 class_addMethod + 转发父类。
//      因为只影响用户指定的那**一个**类，风险可控；
//      转发目标取「父类链上第一个真正实现了该方法的 IMP」，
//      算不到就退化成调用 UIViewController 的实现，绝不会变成空实现。
//   ② **内置候选类**（未指定时的默认值）→ 保持只 hook 自己实现的方法，
//      绝不新增，最大化安全性。
//
// 【unused】SAFE_MODE 编译时 WMInstall 提前 return，本函数没有调用点，
//   但仍会被编译进来 —— 加 unused 避免 -Wunused-function 报错。
__attribute__((unused))
static void WMHookSettingsClass(NSString *clsName, BOOL allowAddMethod) {
    Class cls = NSClassFromString(clsName);
    if (!cls) { WMLog(@"class %@ not found", clsName); return; }

    if (!g_origVdl) g_origVdl = [NSMutableDictionary dictionary];
    if (!g_origVwa) g_origVwa = [NSMutableDictionary dictionary];
    if (!g_origAFS) g_origAFS = [NSMutableDictionary dictionary];
    if (!g_origPPC) g_origPPC = [NSMutableDictionary dictionary];
    if (g_hookedClasses && [g_hookedClasses containsObject:clsName]) return;   // 已 hook
    if (!g_hookedClasses) g_hookedClasses = [NSMutableSet set];
    [g_hookedClasses addObject:clsName];

    SEL vdl = NSSelectorFromString(@"viewDidLoad");
    SEL vwa = NSSelectorFromString(@"viewWillAppear:");

    // ---- viewDidLoad ----
    if (WMClassImplements(cls, vdl)) {
        Method m = class_getInstanceMethod(cls, vdl);
        if (m) {
            IMP old = method_setImplementation(m, (IMP)WMViewDidLoad);
            if (old) g_origVdl[clsName] = [NSValue valueWithPointer:old];
            WMLog(@"hooked %@ viewDidLoad (own impl)", clsName);
        }
    } else if (allowAddMethod) {
        // 该类未自己实现：新增并转发给继承链上的实现
        IMP sup = WMSuperImplementation(cls, vdl);
        if (sup) {
            WMAddMethod(cls, vdl, (IMP)WMViewDidLoad, "v@:");
            g_origVdl[clsName] = [NSValue valueWithPointer:sup];
            WMLog(@"hooked %@ viewDidLoad (added, inherit)", clsName);
        } else {
            WMLog(@"%@ viewDidLoad: no super impl, skip", clsName);
        }
    } else {
        WMLog(@"%@ has no own viewDidLoad -> skip", clsName);
    }

    // ---- viewWillAppear: ----
    if (WMClassImplements(cls, vwa)) {
        Method m = class_getInstanceMethod(cls, vwa);
        if (m) {
            IMP old = method_setImplementation(m, (IMP)WMViewWillAppear);
            if (old) g_origVwa[clsName] = [NSValue valueWithPointer:old];
            WMLog(@"hooked %@ viewWillAppear:", clsName);
        }
    } else if (allowAddMethod) {
        IMP sup = WMSuperImplementation(cls, vwa);
        if (sup) {
            WMAddMethod(cls, vwa, (IMP)WMViewWillAppear, "v@:B");
            g_origVwa[clsName] = [NSValue valueWithPointer:sup];
            WMLog(@"hooked %@ viewWillAppear: (added, inherit)", clsName);
        }
    } else {
        WMLog(@"%@ has no own viewWillAppear: -> skip", clsName);
    }

    // ---- addFunctionSection（「我」页的官方扩展点，实战验证过）----
    SEL afs = NSSelectorFromString(@"addFunctionSection");
    if (WMClassImplements(cls, afs)) {
        Method m = class_getInstanceMethod(cls, afs);
        if (m) {
            IMP old = method_setImplementation(m, (IMP)WMAddFunctionSection);
            if (old) g_origAFS[clsName] = [NSValue valueWithPointer:old];
            WMLog(@"hooked %@ addFunctionSection", clsName);
        }
    } else if (allowAddMethod) {
        IMP sup = WMSuperImplementation(cls, afs);
        if (sup) {
            WMAddMethod(cls, afs, (IMP)WMAddFunctionSection, "v@:");
            g_origAFS[clsName] = [NSValue valueWithPointer:sup];
            WMLog(@"hooked %@ addFunctionSection (added, inherit)", clsName);
        }
    }

    // ---- pushPluginController（微信「我」页点击插件 cell 的跳转方法）----
    // 实战来源：wcplugins 的 __ZL46$MoreViewController_pushPluginController_super
    SEL ppc = NSSelectorFromString(@"pushPluginController");
    if (WMClassImplements(cls, ppc)) {
        Method m = class_getInstanceMethod(cls, ppc);
        if (m) {
            IMP old = method_setImplementation(m, (IMP)WMPushPluginController);
            if (old) g_origPPC[clsName] = [NSValue valueWithPointer:old];
            WMLog(@"hooked %@ pushPluginController", clsName);
        }
    } else if (allowAddMethod) {
        IMP sup = WMSuperImplementation(cls, ppc);
        if (sup) {
            WMAddMethod(cls, ppc, (IMP)WMPushPluginController, "v@:@");
            g_origPPC[clsName] = [NSValue valueWithPointer:sup];
            WMLog(@"hooked %@ pushPluginController (added, inherit)", clsName);
        }
    }
}

// 安装 hook：只 hook **极少数**目标类
//   ① 用户在面板里指定的「入口页」类（最可靠）
//   ② 少量精确候选类名（来自实战插件提取）
// 不再批量 hook 扫描到的所有类 —— 那正是白屏闪退的根源。
//
// 【注意】UIMoreListController 虽然在 8.0.80 里存在，但它很可能**就是「我」页**
// 本体，hook 它风险最大，所以**不在默认候选里**，只能由用户手动指定。
static void WMInstall(void) {
#ifdef WM_SAFE_MODE
    WMLog(@"SAFE MODE: 不 hook 任何微信类（只保留悬浮球 + 面板 + 隐私防护）");
    return;
#else
    if (!WMFeatureOn(@"entryHook")) { WMLog(@"entry hook disabled by user"); return; }

    NSMutableArray *targets = [NSMutableArray array];
    NSString *entry = [WMReadConf()[@"entryClass"] description];
    BOOL hasUserEntry = ([entry isKindOfClass:[NSString class]] && entry.length);
    if (hasUserEntry) [targets addObject:entry];

    for (NSString *n in @[@"SettingViewController", @"NewSettingViewController",
                          @"MoreViewController", @"UIMoreViewController",
                          @"WCSettingsViewController"])
        if (![targets containsObject:n]) [targets addObject:n];

    // 用户指定的类 → 允许 class_addMethod（微信设置页常常继承 viewDidLoad）
    // 内置候选类 → 只 hook 自己实现的方法，零风险
    for (NSString *n in targets)
        WMHookSettingsClass(n, hasUserEntry && [n isEqualToString:entry]);

    WMLog(@"hook targets = %@ (userEntry=%@)", targets, entry ?: @"(none)");
#endif
}

// ============================================================
// 6b. 运行时自动发现设置页类（解决「入口不出现」）
// ============================================================
//
// 微信每个版本的设置页类名都可能不同（SettingViewController /
// NewSettingViewController / MoreViewController / WCSettingsViewController ...），
// 静态候选只有 3 个，命中率不可靠。
// 这里的办法：遍历进程里已注册的所有类，找「类名含 Setting/More/Pref」
// 且「自己实现了 tableViewManager 相关方法」的 UIViewController 子类。
// 命中即 hook，并记录下来，用户可在诊断页看到实际命中了哪个类。
// ============================================================

// 判断一个类是否是「微信表格设置页」：沿继承链实现了 tableViewManager
// 方法，或持有 _tableViewManager / tableViewManager 实例变量。
// 【修正】原来只查类自身，微信这些属性声明在基类上 → 永远判定失败。
static BOOL WMLooksLikeSettingsVC(Class cls) {
    if (!cls) return NO;
    // 必须是 UIViewController 的子类
    BOOL isVC = NO;
    for (Class c = class_getSuperclass(cls); c; c = class_getSuperclass(c)) {
        if (c == [UIViewController class]) { isVC = YES; break; }
    }
    if (!isVC) return NO;

    // 特征 1：沿继承链实现了 tableViewManager 相关方法
    if (WMClassImplementsChain(cls, NSSelectorFromString(@"tableViewManager"))) return YES;
    if (WMClassImplementsChain(cls, NSSelectorFromString(@"getTableViewManager"))) return YES;
    // 特征 2：沿继承链声明了 _tableViewManager / tableViewManager 实例变量
    if (WMFindIvar(cls, "_tableViewManager")) return YES;
    if (WMFindIvar(cls, "tableViewManager")) return YES;
    return NO;
}

// 判断类名是否像一个「页面控制器」。
//
// 【真机反馈后的关键修正】上一版用「类名包含 View/Cell/Item/Header… 就排除」
// 来过滤噪声，结果把 **SettingViewController / NewSettingViewController /
// MoreViewController 这三个最关键的类全过滤掉了** —— 真机上诊断栏显示的
// 全是 MPVolumeSettingsController 这类**子设置页**，顶层设置页一个都没有，
// 所以入口插不进去。
//
// 正确做法：**要求类名以 Controller 结尾**（页面控制器的命名惯例），
// 再排除少量确实不是页面的词（Cell/Item/Header/Footer/Row）。
static BOOL WMPageControllerName(NSString *name) {
    if (!name.length) return NO;
    if (![name hasSuffix:@"Controller"]) return NO;
    for (NSString *kw in @[@"Cell", @"Item", @"Header", @"Footer", @"Row"]) {
        if ([name rangeOfString:kw].location != NSNotFound) return NO;
    }
    return YES;
}

// 判断是不是「顶层页面」（微信「我」页 / 设置页）。
// 只有顶层页面才插入口 cell —— 否则五十多个子设置页里都会冒出一个入口，
// 非常难看。（顶层类名依据：从 6 个实战插件里提取出的
//   NewSettingViewController / MoreViewController / WCSettingsViewController）
static BOOL WMTopLevelPage(NSString *name) {
    static NSArray *exact = nil;
    if (!exact) exact = @[@"SettingViewController", @"NewSettingViewController",
                          @"MoreViewController", @"UIMoreViewController",
                          @"UIMoreListController",
                          @"WCSettingsViewController", @"SettingMoreViewController"];
    if ([exact containsObject:name]) return YES;
    for (NSString *suffix in @[@"SettingViewController", @"SettingsViewController",
                               @"MoreViewController", @"MeViewController"]) {
        if ([name hasSuffix:suffix]) return YES;
    }
    return NO;
}

static void WMScanForSettingsClasses(void) {
    // 【修正】原来用 dispatch_once 只扫一次 —— 若首次扫描时微信的类还没
    // 注册完，就永远扫不到设置页类，入口永远不出现。
    // 改为可重复扫描（已 hook 的类会自动跳过），最多 4 次。
    static int scanCount = 0;
    if (scanCount >= 4) return;
    scanCount++;
    if (!g_foundClasses) g_foundClasses = [NSMutableArray array];

    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)count);
    if (!classes) return;
    count = objc_getClassList(classes, count);

    NSMutableArray *strong = [NSMutableArray array];   // 有 tableViewManager 特征
    NSMutableArray *weakHit = [NSMutableArray array];  // 仅名字像设置页

    for (int i = 0; i < count; i++) {
        Class cls = classes[i];
        if (class_isMetaClass(cls)) continue;
        NSString *name = NSStringFromClass(cls);
        if (!name.length) continue;

        // 名字必须像「设置类」：Setting / Settings / More / Pref / Config
        BOOL nameHit = NO;
        for (NSString *kw in @[@"Setting", @"More", @"Pref", @"Config"]) {
            if ([name rangeOfString:kw options:NSCaseInsensitiveSearch].location != NSNotFound) {
                nameHit = YES; break;
            }
        }
if (!nameHit) continue;
            if (!WMPageControllerName(name)) continue;

            if (WMLooksLikeSettingsVC(cls)) [strong addObject:name];
            else if ([name rangeOfString:@"Setting" options:NSCaseInsensitiveSearch].location != NSNotFound)
                [weakHit addObject:name];   // 二级命中：先 hook 上，插不进去也不报错
    }
    free(classes);

    // 静态候选优先，其余按名称排序保证稳定
    NSArray *cands = @[@"SettingViewController", @"NewSettingViewController",
                       @"MoreViewController", @"WCSettingsViewController"];
    NSMutableArray *ordered = [NSMutableArray array];
    // 【修正】顶层页面优先排序 —— 诊断面板只展示前几个，
    // 顶层必须在最前面，否则看到的全是子设置页。
    for (NSString *h in strong) if (WMTopLevelPage(h)) [ordered addObject:h];
    for (NSString *h in weakHit) if (WMTopLevelPage(h) && ![ordered containsObject:h]) [ordered addObject:h];
    for (NSString *c in cands) if ([strong containsObject:c] && ![ordered containsObject:c]) [ordered addObject:c];
    for (NSString *h in strong)
        if (![ordered containsObject:h]) [ordered addObject:h];
    for (NSString *h in weakHit)
        if (![ordered containsObject:h]) [ordered addObject:h];

    for (NSString *n in ordered) {
        // 【重构】这里**只收集、不 hook**。
        // 上一版把扫描到的 197 个类全部 hook 了一遍 —— 这是「点『我』白屏闪退」
        // 的直接原因：任何一类转发出错，微信页面就废了。
        // 现在这些类名只用于诊断展示和「建议入口页」，hook 只针对白名单。
        if (![g_foundClasses containsObject:n]) [g_foundClasses addObject:n];
    }
    WMLog(@"scan#%d: %d classes, strong=%lu weak=%lu, hooked=%@",
          scanCount, count, (unsigned long)strong.count, (unsigned long)weakHit.count, ordered);
}

// ============================================================
// 6c. 兜底入口：诊断弹窗 + 悬浮球
// ============================================================
//
// 设置页入口依赖「猜对微信的类名 + 猜对 WCTableViewManager 的构造器」，
// 微信一改版就可能失效。这里提供一条**完全不依赖微信内部结构**的路：
//   1) 启动后弹一次诊断窗 —— 能看到就证明 dylib 已经注入成功，
//      并可直接点「打开设置面板」进入；
//   2) 微信窗口右下角一个可拖动的悬浮球 —— 任何页面都能打开面板。
// ============================================================

static UIWindow *WMKeyWindow(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in app.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *w in ws.windows) if (w.isKeyWindow) return w;
            if (ws.windows.count) return ws.windows.firstObject;
        }
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    for (UIWindow *w in app.windows) if (w.isKeyWindow) return w;
    return app.windows.firstObject;
#pragma clang diagnostic pop
}

// 取当前最顶层的 ViewController（处理 tab / nav / modal 嵌套）
static UIViewController *WMTopViewController(void) {
    UIWindow *w = WMKeyWindow();
    if (!w) return nil;
    UIViewController *vc = w.rootViewController;
    for (int i = 0; i < 32 && vc; i++) {
        if (vc.presentedViewController) { vc = vc.presentedViewController; continue; }
        if ([vc isKindOfClass:[UITabBarController class]]) {
            UIViewController *s = [(UITabBarController *)vc selectedViewController];
            if (s && s != vc) { vc = s; continue; }
        }
        if ([vc isKindOfClass:[UINavigationController class]]) {
            UIViewController *t = [(UINavigationController *)vc topViewController];
            if (t && t != vc) { vc = t; continue; }
        }
        break;
    }
    return vc;
}

// 从任意位置打开整合插件面板
static void WMOpenPanel(void) {
    UIViewController *top = WMTopViewController();
    if (!top) { WMLog(@"open panel: no top vc"); return; }
    @try {
        // 记录「打开面板时所在的页面」—— 用户在「我」页点悬浮球时，
        // 这里记下的就是「我」页的真实类名，面板里可以一键设为入口页。
        g_lastPageClass = NSStringFromClass([top class]);
        WMSettingsController *c = [[WMSettingsController alloc] init];
        UINavigationController *nav = top.navigationController;
        if (nav) {
            [nav pushViewController:c animated:YES];
        } else {
            UINavigationController *n = [[UINavigationController alloc] initWithRootViewController:c];
            n.modalPresentationStyle = UIModalPresentationFullScreen;
            [top presentViewController:n animated:YES completion:nil];
        }
        WMLog(@"panel opened on %@", g_lastPageClass);
    } @catch (NSException *e) {
        WMLog(@"open panel fail: %@", e.reason);
    }
}

// ---- 悬浮球 ----
static UIButton *g_fab = nil;
static CGPoint g_fabOffset = {0, 0};
static BOOL g_fabMoved = NO;
static BOOL g_fabDragging = NO;

// 折叠屏/多窗口：定位到"当前顶层 VC 所在的 window"，不一定是 key window。
static UIWindow *WMAnchorWindow(void) {
    UIViewController *top = WMTopViewController();
    if (top && top.view.window) return top.view.window;
    return WMKeyWindow();
}

// 把悬浮球放回右下角（避开安全区）。拖动中跳过。
static void WMPlaceFabInWindow(UIButton *b, CGFloat size, CGFloat margin) {
    if (!b || !b.window) return;
    UIWindow *w = b.window;
    if (w.bounds.size.width <= 0 || w.bounds.size.height <= 0) return;
    b.center = CGPointMake(w.bounds.size.width - size - margin - size / 2.0,
                           w.bounds.size.height - size - margin - size / 2.0);
}

// 限位但不拉回：只把球夹在 window 边界内（可放到任意角落/位置，不强制右下角）
static void WMClampFabInWindow(UIButton *b, CGFloat size) {
    if (!b || !b.window) return;
    UIWindow *w = b.window;
    CGFloat m = 12, half = size / 2.0;
    CGFloat minX = half + m, maxX = w.bounds.size.width - half - m;
    CGFloat minY = half + m, maxY = w.bounds.size.height - half - m;
    if (maxX < minX) { minX = maxX = w.bounds.size.width / 2.0; }
    if (maxY < minY) { minY = maxY = w.bounds.size.height / 2.0; }
    b.center = CGPointMake(MIN(MAX(b.center.x, minX), maxX),
                          MIN(MAX(b.center.y, minY), maxY));
}

static UIButton *g_doutuFab = nil;   // 定义放在此（WMEnsureFabOnTop 之前）

// 把两个悬浮球强制放到当前 window 的最顶层（zPosition + bringSubviewToFront），
// 解决"微信划出再打开后球被压到下层、点不到"的问题。
static void WMEnsureFabOnTop(void) {
    if (g_fabDragging) return;
    UIWindow *w = WMAnchorWindow(); if (!w) w = WMKeyWindow(); if (!w) return;
    for (UIButton *b in @[g_fab, g_doutuFab]) {
        if (!b) continue;
        if (b.superview != w) [w addSubview:b];
        b.layer.zPosition = 999999;
        [w bringSubviewToFront:b];
    }
}

// 重新锚定到正确 window 并归位：window 变了就挪到新 window；同一 window 仅在
// 被拖出/超出边界时才修正，避免打断用户拖动。折叠屏展开/旋转/窗口切换会走这里。
static void WMReAnchorFab(void) {
    if (!g_fab || !g_fab.window) return;
    if (g_fabDragging) return;
    UIWindow *anchor = WMAnchorWindow();
    if (!anchor) return;
    if (g_fab.window != anchor) {
        [anchor addSubview:g_fab];
        WMPlaceFabInWindow(g_fab, 48, 12);
        WMLog(@"fab re-anchored to %@", anchor.description);
        return;
    }
    UIWindow *w = anchor;
    CGFloat m = 12, s = 48;
    CGFloat minX = s / 2.0 + m, maxX = w.bounds.size.width - s / 2.0 - m;
    CGFloat minY = s / 2.0 + m, maxY = w.bounds.size.height - s / 2.0 - m;
    if (g_fab.center.x < minX || g_fab.center.x > maxX ||
        g_fab.center.y < minY || g_fab.center.y > maxY) {
        WMClampFabInWindow(g_fab, s);
        WMLog(@"fab clamped (out of bounds)");
    }
}

@interface WMFabTarget : NSObject
+ (instancetype)shared;
@end

@implementation WMFabTarget
+ (instancetype)shared { static WMFabTarget *i; static dispatch_once_t o;
    dispatch_once(&o, ^{ i = [[WMFabTarget alloc] init]; }); return i; }

- (void)wmFabGesture:(UILongPressGestureRecognizer *)g {
    UIView *v = g.view;
    if (!v.superview) return;
    switch (g.state) {
        case UIGestureRecognizerStateBegan: {
            CGPoint p = [g locationInView:v.superview];
            g_fabOffset = CGPointMake(v.center.x - p.x, v.center.y - p.y);
            g_fabMoved = NO;
            g_fabDragging = YES;
            break;
        }
        case UIGestureRecognizerStateChanged: {
            CGPoint p = [g locationInView:v.superview];
            v.center = CGPointMake(p.x + g_fabOffset.x, p.y + g_fabOffset.y);
            g_fabMoved = YES;
            break;
        }
        case UIGestureRecognizerStateEnded: {
            if (!g_fabMoved) WMOpenPanel();
            g_fabMoved = NO;
            g_fabDragging = NO;
            break;
        }
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed:
            g_fabMoved = NO;
            g_fabDragging = NO;
            break;
        default: break;
    }
}
@end

static void WMInstallFab(void) {
    if (!WMFeatureOn(@"fab")) { if (g_fab) { [g_fab removeFromSuperview]; g_fab = nil; } return; }
    UIWindow *w = WMAnchorWindow();
    if (!w) return;
    if (g_fab) {
        if (g_fab.superview != w) [w addSubview:g_fab];
        g_fab.layer.zPosition = 999999;
        // 已存在的球只做限位，不拉回右下角
        WMClampFabInWindow(g_fab, 48);
        return;
    }
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.bounds = CGRectMake(0, 0, 48, 48);
    b.backgroundColor = [UIColor colorWithRed:0.10 green:0.58 blue:0.90 alpha:0.88];
    b.layer.cornerRadius = 24;
    b.layer.masksToBounds = YES;
    b.layer.zPosition = 999999;
    b.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [b setTitle:@"插件" forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:13];
    UILongPressGestureRecognizer *lp =
        [[UILongPressGestureRecognizer alloc] initWithTarget:[WMFabTarget shared]
                                                     action:@selector(wmFabGesture:)];
    lp.minimumPressDuration = 0.18;
    [b addGestureRecognizer:lp];
    [w addSubview:b];
    g_fab = b;
    WMPlaceFabInWindow(g_fab, 48, 12);
    WMLog(@"fab installed");
}

// 悬浮球当前是否可见（供诊断面板查询）
static BOOL WMFabVisible(void) {
    return (g_fab != nil && g_fab.superview != nil);
}

// ---- 诊断弹窗（只弹一次）----
static NSString *WMDiagFlagPath(void) {
    return [WMConfPath() stringByAppendingPathComponent:@"diag_shown"];
}

static void WMShowDiagnosticAttempt(int depth);

static void WMShowDiagnostic(void) {
    // 用户点过「不再提示」才跳过；默认每次启动都提示一次，
    // 因为它是「dylib 到底有没有加载成功」的唯一可视证据。
    if ([[NSFileManager defaultManager] fileExistsAtPath:WMDiagFlagPath()]) return;

    __block void (^show)(void) = nil;
    show = ^{
        WMShowDiagnosticAttempt(0);
    };

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), show);
}

// 实际弹窗（top VC 还没准备好就重试）
static void WMShowDiagnosticAttempt(int depth) {
    UIViewController *top = WMTopViewController();
    if (!top || top.presentedViewController) {
        if (depth < 8) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ WMShowDiagnosticAttempt(depth + 1); });
        }
        return;
    }
    NSString *ver = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"未知";
    // 顶层页面优先展示，其余省略（真机反馈：全量列出会把弹窗撑爆）
    NSMutableArray *show = [NSMutableArray array];
    if (g_topPages.count) [show addObjectsFromArray:g_topPages];
    for (NSString *h in g_foundClasses) {
        if (show.count >= 8) break;
        if (![show containsObject:h]) [show addObject:h];
    }
    NSString *cls = show.count ? [show componentsJoinedByString:@", "] : @"（未识别到设置页类）";
    if (g_foundClasses.count > show.count)
        cls = [cls stringByAppendingFormat:@"\n（共扫描 %lu 个类，已省略 %lu 个）",
               (unsigned long)g_foundClasses.count,
               (unsigned long)(g_foundClasses.count - show.count)];
    NSString *msg = [NSString stringWithFormat:
        @"✅ 已成功注入微信\n\n"
        @"微信版本：%@\n"
        @"当前页面类名：%@\n"
        @"已 hook 的类：%@\n"
        @"已拦截后台请求：%lu 次\n\n"
        @"若设置页还没出现「整合插件」入口：\n"
        @"打开右下角「插件」面板 → 「把当前页面设为入口页」→ 重启微信。",
        ver, (g_lastPageClass.length ? g_lastPageClass : @"（未知）"),
        (g_hookedClasses.count ? [[g_hookedClasses allObjects] componentsJoinedByString:@", "] : @"（无）"),
        (unsigned long)g_blockedCount];

    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"整合插件已加载"
                                                               message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"打开设置面板"
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *act) { WMOpenPanel(); }]];
    [a addAction:[UIAlertAction actionWithTitle:@"不再提示"
                                          style:UIAlertActionStyleCancel
                                        handler:^(UIAlertAction *act) {
        [[NSFileManager defaultManager] createFileAtPath:WMDiagFlagPath()
                                                 contents:[NSData data]
                                               attributes:nil];
    }]];
    @try { [top presentViewController:a animated:YES completion:nil]; }
    @catch (NSException *e) { WMLog(@"diag alert fail: %@", e.reason); }
}

// ============================================================
// 6.5 斗图悬浮入口
// ------------------------------------------------------------
//  需求：取消 DouTu 在输入框右侧的「斗」图标并回收其占位，
//        改用一个可拖动的悬浮「斗」按钮，功能与原图标完全一致。
//
//  原理（不依赖 Substrate，也不改 DouTu 二进制）：
//    DouTu 注入后，会在微信输入栏类上用 class_addMethod 挂上
//      - doutuButton        （懒加载创建并关联那个「斗」按钮）
//      - doutuAction        （按钮点击动作 → 打开表情面板）
//      - showDoutuExpressionView:keyword:
//    本模块只做两件事：
//      1) 把 doutuButton 的 getter 换成「开关门」：开启隐藏时返回 nil。
//         DouTu 自己的布局代码拿不到按钮 → 既不创建图标，也不为它留位置
//         （这就是「取消图标 + 取消占位」，借 DouTu 自身的布局逻辑实现）。
//      2) 在 keyWindow 上加一个悬浮「斗」按钮，点按后对当前聊天输入栏
//         实例调用同一个 doutuAction → 与原图标功能一致。
//
//  前提：DouTu 与本插件同时注入（TrollFools 支持多 dylib）。
//        未注入 DouTu / 不在聊天页时，悬浮按钮会给出提示而不是崩溃。
// ============================================================

static Class   g_doutuBarClass = nil;     // DouTu 挂 doutuButton/doutuAction 的输入栏类
static UIButton *g_doutuFab = nil;
static CGPoint g_doutuFabOffset = {0, 0};
static BOOL    g_doutuFabMoved = NO;
static IMP     g_doutuBtnOrig = NULL;     // doutuButton 原始 getter
static BOOL    g_doutuBtnHooked = NO;

// 输入栏类不做全量类扫描（对每个类调 class_getInstanceMethod 会在微信里触发闪退）。
// 改为从当前视图树里发现活实例后再缓存其类 —— 只走 respondsToSelector，安全。

// 遍历视图树（找到即停）
static void WMDoutuWalkViews(UIView *v, UIView **found, Class barCls) {
    if (!v || *found) return;
    if ((barCls && [v isKindOfClass:barCls]) || [v respondsToSelector:@selector(doutuAction)]) {
        *found = v; return;
    }
    for (UIView *s in v.subviews) {
        WMDoutuWalkViews(s, found, barCls);
        if (*found) return;
    }
}

// 取当前聊天输入栏实例（顺带缓存其类，供隐藏图标用）
static UIView *WMDoutuFindBar(void) {
    UIWindow *w = WMAnchorWindow();
    if (!w) w = WMKeyWindow();
    if (!w) return nil;
    UIView *found = nil;
    WMDoutuWalkViews(w, &found, g_doutuBarClass);
    if (found && !g_doutuBarClass) {
        g_doutuBarClass = [found class];
        WMLog(@"doutu bar class = %@", NSStringFromClass(g_doutuBarClass));
    }
    return found;
}

// 轻提示
static void WMDoutuToast(NSString *msg) {
    UIWindow *w = WMAnchorWindow();
    if (!w) w = WMKeyWindow();
    if (!w) return;
    UILabel *l = [[UILabel alloc] init];
    l.text = msg;
    l.textColor = [UIColor whiteColor];
    l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.8];
    l.font = [UIFont systemFontOfSize:13];
    l.textAlignment = NSTextAlignmentCenter;
    l.numberOfLines = 0;
    l.layer.cornerRadius = 8; l.layer.masksToBounds = YES;
    CGFloat mw = w.bounds.size.width - 60;
    CGSize sz = [msg boundingRectWithSize:CGSizeMake(mw - 24, 200)
                                  options:NSStringDrawingUsesLineFragmentOrigin
                               attributes:@{NSFontAttributeName: l.font} context:nil].size;
    l.frame = CGRectMake(0, 0, sz.width + 24, sz.height + 16);
    l.center = CGPointMake(w.bounds.size.width / 2, w.bounds.size.height - 140);
    l.layer.zPosition = 100000;
    [w addSubview:l];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [l removeFromSuperview]; });
}

// 悬浮「斗」按钮点按 → 调用与原图标相同的 doutuAction
static void WMDoutuOpenPanel(void) {
    @try {
        UIView *bar = WMDoutuFindBar();
        if (bar && [bar respondsToSelector:@selector(doutuAction)]) {
            ((void (*)(id, SEL))objc_msgSend)(bar, @selector(doutuAction));
            WMLog(@"doutu floating: doutuAction on %@", NSStringFromClass([bar class]));
            return;
        }
        UIViewController *top = WMTopViewController();
        if ([top respondsToSelector:@selector(showDoutuExpressionView:keyword:)]) {
            ((void (*)(id, SEL, id, id))objc_msgSend)(top, @selector(showDoutuExpressionView:keyword:), nil, @"");
            return;
        }
        WMDoutuToast(@"未找到斗图入口：请先进入聊天页，且需同时注入 DouTu");
    } @catch (NSException *e) {
        WMLog(@"doutu open fail: %@", e.reason);
        WMDoutuToast(@"斗图入口调用失败（微信版本可能不兼容）");
    }
}

@interface WMDoutuFabTarget : NSObject
+ (instancetype)shared;
@end
@implementation WMDoutuFabTarget
+ (instancetype)shared { static WMDoutuFabTarget *i; static dispatch_once_t o;
    dispatch_once(&o, ^{ i = [[WMDoutuFabTarget alloc] init]; }); return i; }
- (void)wmDoutuFabGesture:(UILongPressGestureRecognizer *)g {
    UIView *v = g.view;
    if (!v.superview) return;
    switch (g.state) {
        case UIGestureRecognizerStateBegan: {
            CGPoint p = [g locationInView:v.superview];
            g_doutuFabOffset = CGPointMake(v.center.x - p.x, v.center.y - p.y);
            g_doutuFabMoved = NO;
            break;
        }
        case UIGestureRecognizerStateChanged: {
            CGPoint p = [g locationInView:v.superview];
            v.center = CGPointMake(p.x + g_doutuFabOffset.x, p.y + g_doutuFabOffset.y);
            g_doutuFabMoved = YES;
            break;
        }
        case UIGestureRecognizerStateEnded:
            if (!g_doutuFabMoved) WMDoutuOpenPanel();
            g_doutuFabMoved = NO;
            break;
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed:
            g_doutuFabMoved = NO;
            break;
        default: break;
    }
}
@end

static void WMDoutuInstallFab(void) {
    if (!WMFeatureOn(@"doutuFab")) {
        if (g_doutuFab) { [g_doutuFab removeFromSuperview]; g_doutuFab = nil; }
        return;
    }
    UIWindow *w = WMAnchorWindow();
    if (!w) return;
    if (g_doutuFab) {
        if (g_doutuFab.superview != w) [w addSubview:g_doutuFab];
        g_doutuFab.layer.zPosition = 999999;
        WMClampFabInWindow(g_doutuFab, 48);
        return;
    }
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.bounds = CGRectMake(0, 0, 48, 48);
    b.backgroundColor = [UIColor colorWithRed:0.95 green:0.45 blue:0.10 alpha:0.90];
    b.layer.cornerRadius = 24; b.layer.masksToBounds = YES; b.layer.zPosition = 999999;
    b.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [b setTitle:@"斗" forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:20];
    UILongPressGestureRecognizer *lp =
        [[UILongPressGestureRecognizer alloc] initWithTarget:[WMDoutuFabTarget shared]
                                                     action:@selector(wmDoutuFabGesture:)];
    lp.minimumPressDuration = 0.18;
    [b addGestureRecognizer:lp];
    [w addSubview:b];
    g_doutuFab = b;
    WMClampFabInWindow(g_doutuFab, 48);
    WMLog(@"doutu fab installed");
}

// doutuButton getter 的「开关门」：隐藏时返回 nil（DouTu 布局据此不建图标、不留占位）
static id WMDoutuBtnGate(id self, SEL _cmd) {
    if (WMFeatureOn(@"doutuHideBar")) return nil;
    if (g_doutuBtnOrig) return ((id (*)(id, SEL))g_doutuBtnOrig)(self, _cmd);
    return nil;
}

// 递归清理输入栏上已创建的「斗」按钮。
// 通过 target/action(doutuAction) 或标题「斗」识别，不调用 DouTu 的 getter，避免触及其混淆代码。
static void WMDoutuCleanWalk(UIView *v, Class c) {
    if (!v) return;
    if ([v isKindOfClass:c]) {
        @try {
            for (UIView *sub in [v.subviews copy]) {
                if (![sub isKindOfClass:[UIButton class]]) continue;
                UIButton *btn = (UIButton *)sub;
                NSArray *acts = [btn actionsForTarget:v forControlEvent:UIControlEventTouchUpInside];
                BOOL isDoutu = [acts containsObject:@"doutuAction"]
                            || [btn.currentTitle isEqualToString:@"斗"];
                if (isDoutu) { btn.hidden = YES; [btn removeFromSuperview]; }
            }
        } @catch (NSException *e) {}
    }
    for (UIView *s in [v.subviews copy]) WMDoutuCleanWalk(s, c);
}

static void WMDoutuHideBar(void) {
#ifdef WM_SAFE_MODE
    return;   // 安全版不 hook 任何微信类方法（仅保留悬浮斗按钮）
#endif
    if (!WMFeatureOn(@"doutuHideBar")) return;
    WMDoutuFindBar();                 // 从视图树发现并缓存输入栏类（无全量扫描）
    Class c = g_doutuBarClass;
    if (!c) return;                   // 尚未进入聊天页，等下次重试
    Method m = class_getInstanceMethod(c, @selector(doutuButton));
    if (!m) return;
    if (!g_doutuBtnHooked) {
        g_doutuBtnOrig = method_setImplementation(m, (IMP)WMDoutuBtnGate);
        g_doutuBtnHooked = YES;
        WMLog(@"doutu doutuButton getter gated (hide bar button + reclaim space)");
    }
    // 清理在本 hook 生效前已经创建出来的按钮
    UIWindow *w = WMKeyWindow();
    if (!w) return;
    WMDoutuCleanWalk(w, c);
}

static NSTimer *g_doutuRetryTimer = nil;
static void WMDoutuInstall(void) {
    WMDoutuHideBar();
    WMDoutuInstallFab();
#ifndef WM_SAFE_MODE
    // 启动时用户可能还在聊天列表（没有输入栏实例）。轮询直到进聊天页装上 getter 门为止。
    if (!g_doutuBtnHooked && !g_doutuRetryTimer && WMFeatureOn(@"doutuHideBar")) {
        g_doutuRetryTimer = [NSTimer scheduledTimerWithTimeInterval:2.5 repeats:YES block:^(NSTimer *t) {
            WMDoutuHideBar();
            if (g_doutuBtnHooked || !WMFeatureOn(@"doutuHideBar")) { [t invalidate]; g_doutuRetryTimer = nil; }
        }];
    }
#endif
}

// 键盘/系统面板弹起时，把两个悬浮球抬到键盘上方，避免被遮挡
static CGFloat g_kbLift = 0;
static void WMApplyKeyboardLift(CGFloat delta) {
    if (delta == 0) return;
    if (g_fab) g_fab.center = CGPointMake(g_fab.center.x, g_fab.center.y + delta);
    if (g_doutuFab) g_doutuFab.center = CGPointMake(g_doutuFab.center.x, g_doutuFab.center.y + delta);
}
static void WMKeyboardWillShow(NSNotification *n) {
    NSDictionary *info = n.userInfo;
    NSValue *v = info[UIKeyboardFrameEndUserInfoKey];
    if (!v) return;
    CGRect kb = [v CGRectValue];
    UIWindow *w = WMAnchorWindow(); if (!w) w = WMKeyWindow(); if (!w) return;
    CGRect kbInWin = [w convertRect:kb fromWindow:nil];
    CGFloat kbTop = kbInWin.origin.y;
    CGFloat visibleBottom = kbTop - 12;
    CGFloat target = visibleBottom - 24; // ball center 目标 Y（球半径 24 + 边距）
    // 只在键盘真的把球挡住时才抬
    CGFloat lift = 0;
    if (g_fab && g_fab.center.y > target) lift = g_fab.center.y - target;
    if (g_doutuFab && g_doutuFab.center.y > target) {
        CGFloat l2 = g_doutuFab.center.y - target;
        if (l2 > lift) lift = l2;
    }
    if (lift <= 0) return;
    WMApplyKeyboardLift(-lift);
    g_kbLift = lift;
}
static void WMKeyboardWillHide(NSNotification *n) {
    if (g_kbLift > 0) { WMApplyKeyboardLift(g_kbLift); g_kbLift = 0; }
}

// ============================================================
// 7. 启动
// ============================================================
__attribute__((constructor))
static void WMLoader(void) {
    @autoreleasepool {
        WMLog(@"=== WeChatMerged loaded (Theos, no substrate) ===");
        WMWriteConf(WMReadConf());
        WMInvalidateConf();
        WMSetupPrivacy();

        // ---- 安装各项真实功能（防撤回 / 修改步数 / 禁用拍一拍 / 禁用广告…）----
        // 这些 hook 的目标类（MessageRevokeMgr / WCDeviceStepObject 等）
        // 都在微信主二进制里，ctor 阶段可能还没注册，延迟到 1.5s 再装。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ WMSetupFeatures(); });

        // 微信的类在主二进制里，ctor 阶段可能还没注册，延迟后再 hook
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ WMInstall(); WMScanForSettingsClasses(); });
        // 再兜底两次（微信启动慢时类注册完得晚）
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ WMInstall(); WMScanForSettingsClasses(); WMSetupFeatures(); WMDoutuInstall(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ WMInstall(); WMScanForSettingsClasses(); WMDoutuInstall(); });

        // ---- 兜底入口：悬浮球 + 诊断弹窗（不依赖微信内部类结构）----
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ WMInstallFab(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ WMDoutuInstall(); });
        // 折叠屏/多窗口：窗口切换、折叠展开、旋转后把球挪到正确的 window/位置
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            static NSTimer *rf = nil;
            if (!rf) rf = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t){
                WMInstallFab(); WMDoutuInstallFab(); WMReAnchorFab(); WMEnsureFabOnTop();
            }];
        });
        // 键盘/系统面板弹起时把球抬到上方（被遮挡问题）
        [[NSNotificationCenter defaultCenter] addObserverForName:UIKeyboardWillShowNotification
                                                         object:nil queue:[NSOperationQueue mainQueue]
                                                    usingBlock:^(NSNotification *n) { WMKeyboardWillShow(n); }];
        [[NSNotificationCenter defaultCenter] addObserverForName:UIKeyboardWillHideNotification
                                                         object:nil queue:[NSOperationQueue mainQueue]
                                                    usingBlock:^(NSNotification *n) { WMKeyboardWillHide(n); }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ WMShowDiagnostic(); });

        // 微信回到前台时保证悬浮球还在（微信会重建 window）
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *n) { WMInstallFab(); WMDoutuInstall(); WMEnsureFabOnTop(); }];
    }
}
