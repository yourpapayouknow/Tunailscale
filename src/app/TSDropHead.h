// 独立收件窗口复用主应用的账户和传输接口。
#pragma once
#import "../ui/TSBridge-Header.h"
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <objc/runtime.h>
#include <stdatomic.h>
#include <unistd.h>

// 启动系统窗口，并向收件循环交付锁屏变化。
int tsdrprn(void (^_Nonnull handler)(UIWindow *_Nonnull, BOOL));
// 仅在解锁后允许显示与处理选择。
BOOL tsnlckd(void);
// 控制窗口可见性和触摸路由。
void tsdrpshw(BOOL visible, BOOL interactive);
