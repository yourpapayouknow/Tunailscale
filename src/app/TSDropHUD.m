// 收件浮窗。改自 lwbatcntdwn 042693b 的 LBHud.m 与 LBHead.h。
// SPDX-License-Identifier: AGPL-3.0
#import "TSDropHead.h"

@interface UIApplication (TSPrivate)
- (void)_accessibilityInit;
- (void)__completeAndRunAsPlugin;
@end

@interface UIWindow (TSPrivate)
- (unsigned int)_contextId;
- (id)_boundContext;
@end

@interface NSObject (TSContext)
- (void)setSecure:(BOOL)secure;
@end

@interface TSDropApp : UIApplication
@end

@interface TSDropDel : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@interface TSDropWin : UIWindow
@end

@interface AXEventRepresentation : NSObject
- (CGPoint)location;
- (BOOL)isTouchDown;
- (BOOL)isLift;
- (BOOL)isInRangeLift;
- (BOOL)isCancel;
+ (instancetype)representationWithHIDEvent:(void *)event hidStreamIdentifier:(NSString *)identifier;
@end

static __weak TSDropWin *tsWindow;
static __weak UIButton *tsButton;
static atomic_bool tsActive;
static int tsLockToken = -1;
static Class tsAX;

@implementation TSDropApp
@end

@implementation TSDropWin

// 将窗口标记为安全系统窗口。
+ (BOOL)_isSystemWindow { return YES; }

// 禁止窗口服务器接管托管策略。
- (BOOL)_isWindowServerHostingManaged { return NO; }

// 注册时即接收命中，空闲时通过隐藏窗口撤下触摸区域。
- (BOOL)_ignoresHitTest { return NO; }

// 将窗口内容标记为安全内容。
- (BOOL)_isSecure { return YES; }

// 创建安全的渲染上下文。
- (BOOL)_shouldCreateContextAsSecure { return YES; }

@end

// 读取当前锁屏状态，查询失败时保持隐藏。
BOOL tsnlckd(void) {
    uint64_t state = 1;
    return tsLockToken >= 0 && notify_get_state(tsLockToken, &state) == NOTIFY_STATUS_OK && !state;
}

// 同步遮罩、触控和按键状态。
void tsdrpshw(BOOL visible, BOOL interactive) {
    visible = visible && tsnlckd();
    atomic_store(&tsActive, visible && interactive);
    tsButton.highlighted = NO;
    tsButton = nil;
    tsWindow.userInteractionEnabled = !visible || interactive;
    tsWindow.alpha = visible ? 1 : 0;
    tsWindow.hidden = !visible;
}

// 动态加载无障碍底层事件解析类。
static void tsldx(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/PrivateFrameworks/AccessibilityUtilities.framework/AccessibilityUtilities", RTLD_NOW);
        tsAX = objc_getClass("AXEventRepresentation");
    });
}

// 仅在收件卡片可操作时匹配同一按钮上的按下与抬起。
static void tstch(void *target, void *refcon, void *service, void *event) {
    (void)target; (void)refcon; (void)service;
    if (!atomic_load(&tsActive)) return;
    @autoreleasepool {
        AXEventRepresentation *rep = [tsAX representationWithHIDEvent:event hidStreamIdentifier:@"UIApplicationEvents"];
        if (![rep respondsToSelector:@selector(location)]) return;
        BOOL down = [rep isTouchDown];
        BOOL up = [rep isLift] || ([rep respondsToSelector:@selector(isInRangeLift)] && [rep isInRangeLift]);
        BOOL cancel = [rep isCancel];
        if (!down && !up && !cancel) return;
        CGPoint location = rep.location;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!atomic_load(&tsActive) || !tsnlckd()) return;
            TSDropWin *window = tsWindow;
            CGPoint point = [window convertPoint:location fromCoordinateSpace:window.screen.fixedCoordinateSpace];
            UIView *hit = [window hitTest:point withEvent:nil];
            while (hit && ![hit isKindOfClass:UIButton.class]) hit = hit.superview;
            UIButton *previous = tsButton;
            previous.highlighted = NO;
            tsButton = nil;
            if (cancel || !hit) return;
            if (down) {
                tsButton = (UIButton *)hit;
                tsButton.highlighted = YES;
            } else if (up && previous == hit && previous.enabled) {
                [previous sendActionsForControlEvents:UIControlEventTouchUpInside];
            }
        });
    }
}

@implementation TSDropDel {
    id _hostingController;
    void (^_handler)(UIWindow *, BOOL);
}

// 保存收件事件入口。
- (instancetype)initWithHandler:(void (^)(UIWindow *, BOOL))handler {
    if ((self = [super init])) _handler = [handler copy];
    return self;
}

// 创建并注册系统级全屏窗口。
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    (void)application;
    (void)options;
    UIViewController *controller = [UIViewController new];
    controller.view.backgroundColor = UIColor.clearColor;
    TSDropWin *window = [[TSDropWin alloc] initWithFrame:UIScreen.mainScreen.bounds];
    window.rootViewController = controller;
    window.windowLevel = 10000010.0;
    window.alpha = 0.0;
    window.hidden = NO;
    [window makeKeyAndVisible];
    [[window _boundContext] setSecure:YES];

    Class hostClass = objc_getClass("SBSAccessibilityWindowHostingController");
    if (!hostClass) exit(EXIT_FAILURE);
    _hostingController = [[hostClass alloc] init];
    SEL registerSelector = NSSelectorFromString(@"registerWindowWithContextID:atLevel:");
    if (![_hostingController respondsToSelector:registerSelector]) exit(EXIT_FAILURE);
    unsigned int contextId = [window _contextId];
    double level = window.windowLevel;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:"v@:Id"];
    NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
    [invocation setTarget:_hostingController];
    [invocation setSelector:registerSelector];
    [invocation setArgument:&contextId atIndex:2];
    [invocation setArgument:&level atIndex:3];
    [invocation invoke];

    self.window = window;
    tsWindow = window;
    if (notify_register_dispatch("com.apple.springboard.lockstate", &tsLockToken, dispatch_get_main_queue(), ^(__unused int token) {
        if (!tsnlckd()) tsdrpshw(NO, NO);
        self->_handler(window, tsnlckd());
    }) != NOTIFY_STATUS_OK) exit(EXIT_FAILURE);
    tsdrpshw(NO, NO);
    _handler(window, tsnlckd());
    return YES;
}
@end

// 打开运行 HUD 所需的私有框架。
static BOOL tsldfw(void) {
    const char *frameworks[] = {
        "/System/Library/Frameworks/IOKit.framework/IOKit",
        "/System/Library/PrivateFrameworks/GraphicsServices.framework/GraphicsServices",
        "/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices",
        "/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
    };
    for (size_t index = 0; index < sizeof(frameworks) / sizeof(frameworks[0]); index++) {
        if (!dlopen(frameworks[index], RTLD_NOW | RTLD_GLOBAL)) return NO;
    }
    return YES;
}

// 获取无参数私有函数。
static void (*tsfn(const char *name))(void) {
    return (void (*)(void))dlsym(RTLD_DEFAULT, name);
}

static dispatch_source_t tsExeSource;

// 在 App 可执行文件被删除时退出 HUD。
static void tsmnx(void) {
    char path[PATH_MAX];
    uint32_t size = sizeof(path);
    if (_NSGetExecutablePath(path, &size) != 0) return;
    int handle = open(path, O_EVTONLY);
    if (handle < 0) return;

    tsExeSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, handle, DISPATCH_VNODE_DELETE, dispatch_get_main_queue());
    dispatch_source_set_event_handler(tsExeSource, ^{
        close(handle);
        exit(EXIT_SUCCESS);
    });
    dispatch_resume(tsExeSource);
}

// 沿用独立插件进程和系统窗口注册顺序，跳过电量与音量键监听。
int tsdrprn(void (^handler)(UIWindow *, BOOL)) {
    tsmnx();
    int token = 0;
    notify_register_dispatch("SBSpringBoardDidLaunchNotification", &token, dispatch_get_main_queue(), ^(__unused int unused) {
        exit(EXIT_SUCCESS);
    });

    if (!tsldfw()) return EXIT_FAILURE;
    void (*gsInit)(void) = tsfn("GSInitialize");
    void (*bksStart)(void) = tsfn("BKSDisplayServicesStart");
    void (*uiInit)(void) = tsfn("UIApplicationInitialize");
    void (*uiSingle)(Class) = (void (*)(Class))dlsym(RTLD_DEFAULT, "UIApplicationInstantiateSingleton");
    if (!gsInit || !bksStart || !uiInit || !uiSingle) return EXIT_FAILURE;

    [UIScreen initialize];
    CFRunLoopGetCurrent();
    gsInit();
    bksStart();
    uiInit();
    uiSingle([TSDropApp class]);

    UIApplication *app = UIApplication.sharedApplication;
    __attribute__((objc_precise_lifetime)) TSDropDel *delegate = [[TSDropDel alloc] initWithHandler:handler];
    app.delegate = delegate;
    [app _accessibilityInit];

    // 预加载无障碍事件解析类（必须在回调注册前就绪）。
    tsldx();
    if (![tsAX respondsToSelector:@selector(representationWithHIDEvent:hidStreamIdentifier:)]) return EXIT_FAILURE;
    void (*pBKSHID)(void (*)(void *, void *, void *, void *)) =
        (void (*)(void (*)(void *, void *, void *, void *)))dlsym(RTLD_DEFAULT, "BKSHIDEventRegisterEventCallback");
    if (!pBKSHID) return EXIT_FAILURE;
    pBKSHID(tstch);

    // iOS 15+ 需要额外初始化 GSEvent RunLoop 模式才能正常路由 BKS 事件。
    void (*gsEvtInit)(int) = (void (*)(int))dlsym(RTLD_DEFAULT, "GSEventInitialize");
    void (*gsEvtPush)(CFStringRef) = (void (*)(CFStringRef))dlsym(RTLD_DEFAULT, "GSEventPushRunLoopMode");
    if (gsEvtInit && gsEvtPush) {
        gsEvtInit(0);
        gsEvtPush(kCFRunLoopDefaultMode);
    }

    [app __completeAndRunAsPlugin];
    CFRunLoopRun();
    return EXIT_SUCCESS;
}
