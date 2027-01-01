//
//  Tweak.x — RunningDotIndicator 2.0.66.150
//
//  ── 仍生效的机制锚点（改动前先读这三条）──
//  1) 指示器解耦到 overlay 层（v1.6.64 起）：按 bundleID 索引，挂在图标滚动容器上，
//     不再用 self 子视图关联 → 图标滚出屏幕/被回收不丢点、不漂页。
//  2) 紧急开关：/var/mobile/Documents/rd_disabled 存在则整机不生效（toggle 见 MKShouldLoad）。
//  3) 系统下限 iOS 16.0（control: firmware (>= 16.0)）。
//  ── 其余历史均已作废，查演进请看 git log / 各 PR 描述，不要在此堆积 ──
//  v1.4.8~v1.6.68 共 60 余版（Lynx2 双形状、debugLog 文件开关、sDebugLog/sProbeLog 诊断门控、
//  MKClearAllIndicators 清屏、kMKIndicatorContainerKey 关联键等）相关符号在当前源码中
//  已全部不存在，仅保留墓碑说明。真正的现役机制请读各函数上方注释与 File 顶部铁律段。
//

#import <UIKit/UIKit.h>
#import "MKConfig.h"
#import "MKIndicatorDotView.h"
#include <spawn.h>
#include <string.h>          // v2.0.22: strcmp 用于无分配类名比较（MKIsFolderIcon 每帧热路径）
#include <objc/runtime.h>
#include <objc/message.h>     // v2.0.66.136: objc_msgSend(isWidgetIcon)
#import <QuartzCore/QuartzCore.h>   // v2.0.66.100: CATransaction（禁隐式动画，见 MKWithoutImplicitActions）

// ─────────────────────────────────────────────────────────────────────────────
// v2.0.66.100: 禁用隐式动画执行一段代码
// ─────────────────────────────────────────────────────────────────────────────
// 🔴 背景（一次横跨 30+ 个版本的回归，根因在此）:
//   .68 的提交「…统一藏名出口 + 删除 CATransaction 禁动画块 + 清空 RDLog」把全文件的
//   CATransaction 包裹【一处不剩全删了】（实测统计：.67 有 14 处，.68 起恒为 0）。
//   .70 把藏名回退成 .47 的瞬时钉死（去掉了 .68 引入的 0.22s 渐隐），但【没有恢复
//   CATransaction】→ 之后每个版本对 label 的 hidden / alpha / layer.opacity 改动、
//   以及对指示器的 frame 改动，全部走 CALayer 隐式动画（默认 0.25s）：
//     · 藏名 → 名字要 0.25s 才淡掉，这段时间它与指示器同屏 = 用户看到的「名字重叠」；
//     · 指示器换 frame → 从旧位置「飘」0.25s 才到新位置 = 用户看到的「变更慢」。
//   用户实机原话：「68 跟 69 版本替换模式切角标模式会有名字重叠，就是变更太慢了」。
//   这也解释了为何 .95~.99 一直在「别页更新不到」上打转却始终没解决「慢」——
//   慢是另一条完全独立的病因，与遍历根集、与 becomeActive 时机都无关。
//
// commit 用 @finally 保证异常也配对，否则会污染后续事务栈。
static void MKWithoutImplicitActions(dispatch_block_t block) {
    if (!block) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    @try { block(); }
    @finally { [CATransaction commit]; }
}

// ─── RDLog 已改为编译期 no-op 宏（.71 起彻底去掉诊断/探针输出；参数不求值，故 (void*)owner 等 ARC 桥接错误一并消失；全部 sDebugLog/sProbeLog 调试门控与探针函数体已在 .73 最终优化中删除，仅 RDLogRunning 守卫保留）──
#define RDLog(fmt, ...) ((void)0)

// libproc 函数声明（iOS 运行时存在，但 iPhoneOS SDK 不含此头文件）
extern int proc_listallpids(void *buffer, int buffersize);
extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);
#define PROC_PIDPATHINFO_MAXSIZE 4096

// ─── 私有类前向声明 ──────────────────────────────────────────
@interface SBIconView : UIView
- (id)icon;
@end

@interface SBIcon : NSObject
- (NSString *)applicationBundleID;
@end

@interface SBApplication : NSObject
@property (nonatomic, readonly) NSString *bundleIdentifier;
@end

@interface SBApplicationController : NSObject
+ (instancetype)sharedInstance;
@end

// ─── iOS 16 私有类声明（运行时头文件确认）──────────────
// FBProcessState — 进程状态对象（有 isRunning/taskState/foreground 属性）
@interface FBProcessState : NSObject
@property (getter=isRunning, nonatomic) BOOL running;
@property (nonatomic) int taskState;         // 2=Running, 3=Suspended, 1=NotRunning
@property (getter=isForeground, nonatomic) BOOL foreground;
@end

// FBApplicationProcess — 应用进程对象（有 bundleIdentifier）
@interface FBApplicationProcess : NSObject
@property (nonatomic, readonly) NSString *bundleIdentifier;
@property (getter=isRunning, nonatomic, readonly) BOOL running;
@property (nonatomic, readonly) int pid;
@end

// SBApplicationProcessState — iOS 16.3+ 包装类（有 isRunning/taskState/foreground）
@interface SBApplicationProcessState : NSObject
@property (readonly, nonatomic, getter=isRunning) BOOL running;
@property (readonly, nonatomic) int taskState;
@property (readonly, nonatomic, getter=isForeground) BOOL foreground;
@end

// ─── 常量 ──────────────────────────────────────────────────
static NSInteger const kDotTag  = 9999;

// ─── 关联对象：SBIconView ↔ 指示器视图（跨层级追踪）──
// v1.6.64: kMKIndicatorKey（旧版 self 子视图关联）已弃用，指示器改由 sBidToIndicator 按 bid 索引。
static char kMKLabelKey;     // 缓存的名字标签视图
static char kMKBidKey;       // 缓存的 bundleID
static char kMKIconKey;      // 缓存的 icon 指针（检测视图回收复用）
static char kMKOverlayRetryKey; // v2.0.66.138: MKUpdate 等 overlay 就绪的重试计数(封顶, 防无限自排期)
static char kMKLabelIconKey;  // v2.0.3: label→SBIconView 直接指针关联键（层级无关，关文件夹动画重父 label 时不失效）
static char kMKIndicatorBidKey; // v1.6.63: 指示器归属的 bid（防回收复用导致"乱跑"）
static char kMKIvExtraHiddenKey; // v2.0.66.140: 该 iconView 子树里除缓存 label 外还有被我们藏掉的视图(β点/新建 label), 退出时据此复原
// v2.0.66.138: label→SBIconView 反向指针改为【弱引用】盒子。
//   原实现双向 RETAIN(iv 持 label via kMKLabelKey, label 持 iv via kMKLabelIconKey)= 循环引用,
//   仅在「换图标」分支才断开 → SpringBoard 丢弃的图标视图(文件夹内部 / App 资源库 / Spotlight /
//   删掉的页面)连同 label、SBIcon 模型全部泄漏, hook 还在这些僵尸视图上继续跑。
@interface MKWeakRef : NSObject
@property (nonatomic, weak) id obj;
@end
@implementation MKWeakRef
@end
static inline UIView *MKLabelOwnerIV(UIView *label) {
    if (!label) return nil;
    id v = objc_getAssociatedObject(label, &kMKLabelIconKey);
    return [v isKindOfClass:[MKWeakRef class]] ? (UIView *)((MKWeakRef *)v).obj : nil;
}
static inline void MKSetLabelOwnerIV(UIView *label, UIView *iv) {
    if (!label) return;
    MKWeakRef *r = nil;
    if (iv) { r = [MKWeakRef new]; r.obj = iv; }
    objc_setAssociatedObject(label, &kMKLabelIconKey, r, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
// v1.6.60: bid → SBIconView 弱引用注册表（替代不可靠的窗口遍历刷新）
// iOS 16 SpringBoard 在文件夹/滚动/转场等活跃态下，主屏图标视图常不在
// [UIApplication sharedApplication].windows 的常规遍历可达路径，导致 MKRefreshIconForBundleID
// 刷新落空、活跃态下指示器永远建不出来（静止态靠 layoutSubviews 才偶尔建成）。
// 注册表由 MKUpdate(每次有 bid 的图标视图都会跑) 实时维护，不依赖窗口层级，
// 刷新时直接命中图标视图 → MKUpdate，彻底绕开窗口遍历的坑。值用弱引用避免持有视图导致泄漏。
static NSMapTable *sBidToIconView;

// v1.6.64: 指示器从被回收的 SBIconView 子视图解耦到稳定 overlay 层。
// 解决 v1.6.63 两个结构性缺陷：(1) 图标滚出屏幕→指示器随被回收 view 消失；(2) 回收瞬间指示器作为子视图漂到别的 App 下（乱飞）。
// 指示器按 bid 索引，挂在图标滚动容器(SBIconScrollView/Dock scroll)的 overlay 上；
// 图标离屏时随容器自然移出视野（不销毁），滚回自动对齐。坐标用 convertRect:toView:overlay（transform/滚动偏移安全）。
static NSMapTable *sBidToIndicator;
static NSMapTable *sHiddenLabelToBid = nil;   // v2.0.7+GAP-FIX: label(weak key) -> bid(strong) map; records a label that must stay hidden
     // bid(NSString) -> 指示器(UIView) 强引用，跨回收存活
static NSMapTable *sContainerToOverlay; // 滚动容器(UIScrollView) -> overlay(UIView) 弱->强
// v2.0.66.103: 几何缓存 —— 图标视图离屏/被回收时, 仍能用「上次可见时」缓存的 overlay 坐标几何原地重画指示器,
//   覆盖「切模式后所有页即时更新」(不再因反查失败删离屏指示器、需手动切屏)。图标位置不随滚动/卸载变化 → 缓存永久有效。
static NSMutableDictionary<NSString*, NSValue*>  *sBidToBadgeR   = nil; // bid -> CGRect(角标 rectInOv, 预扩 MKBadgeFrameExtra 之前)
static NSMutableDictionary<NSString*, NSNumber*> *sBidToBadgeRC  = nil; // bid -> rc(角标圆角)
static NSMutableDictionary<NSString*, NSValue*>  *sBidToReplaceR = nil; // bid -> CGRect(替换 label/iv rectInOv)
// v1.6.61: 文件夹是否处于打开态（由 SBFolderView -didMoveToWindow 维护）。
// 仅当为 YES 时才允许把图标判定为"在文件夹内"，消除主屏图标被误判。
// 声明提前到此处，确保 MKIsIconInFolder()(v1.6.67) 等辅助函数在其定义前即可引用，满足 -Werror 先声明后使用。
static BOOL  sFolderOpen     = NO;
static BOOL  sFolderShown    = NO;  // v2.0.66.142: 文件夹视图在屏(仅由 SBFolderView 入/出窗 + viewWillDisappear 维护, 不受 watchdog 影响)
static BOOL  sFolderClosing   = NO;  // v2.0.3: 关文件夹动画窗口标志（~0.8s），用于定向诊断日志节流
static BOOL  sLocked        = NO;  // v1.6.69: 设备是否处于锁屏态（解锁动画期间保持 YES，避免指示器透出）
static NSTimeInterval sLockAt = 0;   // v1.6.70: 最近一次锁屏时刻；用于 MKUpdate 时间闸门自动复位（不依赖解锁通知）
static BOOL  sUnlockFading = NO;  // v2.0.50: MKUnlockRestore 显式淡入进行中，抑制逐帧不变量重复叠淡入（防重抖）
static BOOL sDockPrunePending = NO;  // v2.0.66.163: 0.25s 节流窗口在途(窗口内最多排一次)
static BOOL sDockPruneDirty   = NO;  // v2.0.66.163: 窗口内又来事件 -> 跑完立刻补排一次
static dispatch_source_t sFolderCloseGuard = NULL;  // v2.0.1: 关文件夹缩回动画期间(~0.5s)持续堵窗定时器，防新建 label 漏藏
// v2.0.66.78 (A4): sDebugLog 已删除 —— 唯一引用者 RDLogRunning 同批删除, 该变量运行期恒假, 无其他读者。
static char kMKFIconBidsKey;  // v1.6.76: 文件夹图标缓存的「内部后台运行中 App」bid 数组
static char kMKFIconGenKey;    // v1.6.76: 该缓存的代际（sFolderContentGen 变化时失效）
static NSUInteger sFolderContentGen = 0; // v1.6.76: 文件夹内容代际；App 运行态变化时 +1 使缓存失效
static NSMutableDictionary<NSNumber*, NSArray<NSString*>*> *sFolderVisualOrder = nil; // v1.6.81: 文件夹内图标视觉顺序

// v1.6.85: 「本 bid 有指示器 → 名字必须隐藏」的源头级强制。
// 以往所有藏名都在分支内/事后（layoutSubviews / MKUpdate 各路径），系统布局或转场
// 动画会在我们的藏名之后把 label 复显一帧 → 名字与圆点偶发重叠；且 v1.6.84 的
// 主动式堵窗对关闭文件夹时系统「名字 pop」动画产生 alpha 冲突 → 桌面上运行中 App 名称闪一下。
// 改在标签自身的 setHidden:/setAlpha: 上 hook：凡是当前有指示器的 bid，无论系统怎么
// 复显都强制隐藏 → 空档彻底归零，重叠与关闭闪现一并根除。
static NSMutableSet<NSString*> *sHiddenBids = nil;          // 当前「有指示器、名字必须隐藏」的 bid（含文件夹合成 key __folder__%p）
static void *kMKLabelBidKey = &kMKLabelBidKey;              // v1.6.93: label→bid 直接关联键（藏名时写入，显示名时清 nil）
// 前向声明（定义见文件后部）
static NSString *MKLabelToBid(UIView *label);
static NSString *MKRunningBidForLabel(UIView *label); // v2.0.66.108: 容器无关实时藏名反查
static void MKInstallLabelHook(void);
// v2.0.66.103: 几何缓存(定义紧随 MKRepositionIndicator 之后)
static void MKCacheGeoForBid(NSString *bid, SBIconView *iv, UIView *overlay, MKConfig *cfg, BOOL persist);
static CGRect MKIndicatorFrameFromCache(NSString *bid, UIView *overlay, MKConfig *cfg);
static CGFloat MKIconCornerRadiusFromCache(NSString *bid);
static void MKScheduleGeoCacheSave(void);   // v2.0.66.107: 几何缓存去抖落盘(定义在 MKIconCornerRadiusFromCache 之后)
static void MKLoadGeoCache(void);           // v2.0.66.107: 启动时读回几何缓存
static void MKRehideNamesForModeSwitch(void); // v2.0.66.107: 切回替换模式补登藏名权威
// v2.0.66.121: 混搭模式分发函数(定义于 MKContainerForIconView 之后) —— 下方多处 hook / MKShouldHideLabel 提前引用, 故前置声明, 避免隐式声明(-Werror 报错)
typedef NS_ENUM(NSInteger, MKSection) {
    MKSectionHome   = 0,
    MKSectionDock   = 1,
    MKSectionFolder = 2,
};
static MKSection MKSectionForIconView(UIView *iv);
static MKLocationMode MKLocationModeForIconView(UIView *iv);
static BOOL MKAnySectionReplaces(void);
static MKLocationMode MKLocationModeForBid(NSString *bid);
static BOOL MKHideNamesForView(UIView *v);
static Class MKSBIconViewClass(void);   // v2.0.66.121: 提前声明, 供 MKHideNamesForView(L347) 在 L1080 定义前调用
// v2.0.66.131 (P0): 弱引用表取值统一入口 —— 定义于 MKIconRootWindows 之前(~L4202)。
//   本文件前部(MKRemoveAllIndicators)也要用, 故必须在此前置声明, 否则 -Werror 报
//   implicit-function-declaration。
static SBIconView *MKSafeWeakIconViewForBid(NSString *bid);
static NSDictionary *MKLiveIconViewsByBid(void);

// v1.6.75: 锁屏后兜底「解锁复原」定时器句柄（不依赖 iOS 解锁通知/布局事件）
static dispatch_source_t sUnlockTimer = NULL;

// v1.6.64: 以下 helpers 管理「按 bid 索引、挂在稳定 overlay 层」的指示器。
static UIView *MKGetCachedLabel(SBIconView *iv); // 前向声明（定义于文件后部）
static void MKAssocLabelBid(UIView *label, NSString *bid); // 前向声明（定义于 v1.6.86 区域；MKGetCachedBid 回收分支需用到）
static UIView *MKIconViewForLabel(UIView *label);          // v2.0.7: label→所属 SBIconView 几何反解（关联键/层级失效时终极兜底）
static void MKLabelDidMoveToWindowHook(id self, SEL _cmd);  // v2.0.7: 创建点拦截（label 进入 window 即刻藏名）
static void MKArmFolderCloseGuard(void);  // v2.0.8: 关闭保护(缩回动画进行中即武装 guard)；SBFolderView/-didMoveToWindow 与 SBFolderController/-viewWillDisappear 共调用
// v2.0.66.155: 文件夹打开期间隐藏「非文件夹容器」(主屏 SBIconScrollView / Dock SBDock*) overlay
static BOOL MKContainerIsFolderInner(UIView *cont);
static void MKHideNonFolderOverlaysForFolder(void);
static void MKRestoreNonFolderOverlays(void);
static void MKPruneStaleDockOverlayIndicators(void); // v2.0.66.161: Dock overlay 实例去重
// v2.0.66.162: App 开合后最近使用槽位轮换产生的短暂重复, 不必等全量刷新(300/800ms 定向刷新
//   不触发 prune, 滚动停止/解锁兜底要 ~0.6~1.3s)。状态变更后 0.25s 尾随去抖执行一次 prune。
static BOOL sInitDone;  // v2.0.66.162: 前向声明(定义于 ~L1478, 本函数在其之前使用)
// v2.0.66.163: 尾随去抖 -> 节流+补排。去抖下每次状态变更都重置定时器, 连续快速切 App(间隔<0.25s)
//   时 prune 一次都跑不到(残留整个连点过程累积); 节流保证窗口内最多排一次且到点必跑,
//   窗口内又来事件则打 dirty, 跑完立即补排, 最坏 0.25s 一次的固定节奏。
static void MKScheduleDockPrune(void) {
    if (sDockPrunePending) { sDockPruneDirty = YES; return; }
    sDockPrunePending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        sDockPrunePending = NO;
        if (!sInitDone) { sDockPruneDirty = NO; return; }
        MKPruneStaleDockOverlayIndicators();
        if (sDockPruneDirty) { sDockPruneDirty = NO; MKScheduleDockPrune(); }
    });
}

// v2.0.66.132 (P1-lite): 藏名写入【唯一入口】—— 判据逻辑一字不动, 只把散落全工程的
//   hidden/alpha/layer.opacity/opaque/assoc/removeAllAnimations 写入组合收敛到本函数。
//   opts 位掩码精确复刻每处原有的写入子集: 原处没写 opaque 就不传 MKHideOptOpaque,
//   原处没掐动画就不传 MKHideOptAnim, 原处没种关联键就不传 MKHideOptAssoc ——
//   保证「行为零变化」, 本版纯粹是写入点的结构性收敛, 供静态断言锁死唯一入口。
typedef NS_OPTIONS(NSUInteger, MKHideOpts) {
    MKHideOptAlpha  = 1 << 0,   // alpha=0 + layer.opacity=0（原写作几乎总是成对出现）
    MKHideOptOpaque = 1 << 1,   // opaque=NO
    MKHideOptAnim   = 1 << 2,   // [layer removeAllAnimations]
    MKHideOptAssoc  = 1 << 3,   // MKAssocLabelBid(lbl, bid)（bid 可为 nil, 内部按清键处理）
};
// v2.0.66.136: 藏名所有权标记 —— 只有「我们把一个原本可见的 label 藏起来」才记为 ours。
//   与 kMKLabelBidKey(判据用, 回收时会被清/会被写到系统本就藏着的 label 上)分离:
//   复显只认本标记, 系统自己藏着的 label(缩略图 mini 图标 / 负一屏 widget / 回收残留)永远不碰。
//   修: ① 关文件夹时缩略图名字闪一下 ② 负一屏 widget 冒出随机 App 名 —— 两者都是替换模式
//   无条件 hidden=NO 把系统藏着的 label 翻了出来。
static void *kMKLabelOwnedKey = &kMKLabelOwnedKey;
static inline BOOL MKLabelVisibleNow(UIView *l) {
    return l && !l.hidden && l.alpha > 0.01f && l.layer.opacity > 0.01f;
}
// v2.0.66.138: 所有权拆成两个独立位 —— 我们翻掉的是 hidden 还是 alpha, 复显时只还自己翻的那一位。
//   .136 只在「完全可见」时才记所有权, 但 hidden=YES 照写 → 系统把 alpha 置 0 准备淡入的那一刻被我们
//   顺手翻了 hidden、却没记账 → App 退出后没人还 → 名字永久消失。现在:
//   · MKOwnHidden: 我们把 hidden 从 NO 改成 YES(含 hook 里把系统的 setHidden:NO 压成 YES)
//   · MKOwnAlpha : 我们把 alpha 从 >0 改成 0 (含 hook 里把系统的 setAlpha:>0 压成 0)
//   系统【自己】要藏(setHidden:YES / setAlpha:0, 非我们写入)时清掉对应位 → 交还系统, 不再误还。
enum { MKOwnHidden = 1, MKOwnAlpha = 2 };
// v2.0.66.138: 我们自己的【复显】写入正在进行 —— 两个 label setter hook 见到它直接透传 orig,
//   复显写 hidden=NO 时不会被 hook 按「App 仍在运行」压回去(压回后所有权又被清 = 永久藏名)。
static BOOL sMKOurWrite = NO;
// v2.0.66.138: 我们自己的【藏名】写入正在进行 —— hook 照常走原判定(保留其掐动画/种关联键的副作用,
//   行为与 .137 一致), 只是不把这次 hidden=YES / alpha=0 误判成「系统主动要藏」而清掉所有权。
static BOOL sMKOurHide = NO;
static inline NSUInteger MKLabelOwnBits(UIView *l) {
    if (!l) return 0;
    id v = objc_getAssociatedObject(l, &kMKLabelOwnedKey);
    return [v isKindOfClass:[NSNumber class]] ? [v unsignedIntegerValue] : 0;
}
static inline void MKSetLabelOwnBits(UIView *l, NSUInteger bits) {
    if (!l) return;
    objc_setAssociatedObject(l, &kMKLabelOwnedKey, bits ? @(bits) : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static inline BOOL MKLabelOwned(UIView *l) { return MKLabelOwnBits(l) != 0; }
static NSString *MKForeignContainerCtx(UIView *label);   // v2.0.66.140: 前向声明(定义见后部)
static inline void MKAddLabelOwned(UIView *l, NSUInteger bits) {
    if (!l || !bits) return;
    NSUInteger cur = MKLabelOwnBits(l);
    if ((cur | bits) == cur) return;   // 已记过 → 零开销返回(热路径)
    // v2.0.66.140: 🔴 负一屏 / widget 容器内的名字原生就不显示, 我们藏它只是「纠正」,
    //   永远不该由我们还原 → 不记所有权。.138 把记账放宽(不再要求完全可见)后, widget 栈里
    //   系统藏着的 label 会被记上 hidden/alpha 位; 之后若复显时容器判定一时失效(视图离窗/重父,
    //   卡顿时更容易撞上), 就会把它翻出来 = 负一屏部分小组件冒随机名。
    //   dock 不在此列: 图标可在 dock 与主屏间拖动(同一视图), 仍需能还原。
    NSString *ctx = MKForeignContainerCtx(l);
    if (ctx && ![ctx isEqualToString:@"DOCK"]) return;
    MKSetLabelOwnBits(l, cur | bits);
}
static inline void MKClearLabelOwned(UIView *l, NSUInteger bits) {
    if (!l) return;
    NSUInteger cur = MKLabelOwnBits(l);
    if (cur & bits) MKSetLabelOwnBits(l, cur & ~bits);
}
static inline void MKSetLabelOwned(UIView *l, BOOL owned) {
    if (owned) MKAddLabelOwned(l, MKOwnHidden | MKOwnAlpha); else MKSetLabelOwnBits(l, 0);
}
static void MKHideLabelView(UIView *lbl, NSString *bid, MKHideOpts opts) {
    if (!lbl) return;
    // v2.0.66.138: 按位记账 —— 只记我们这一次真正翻掉的那一位
    NSUInteger bits = 0;
    if (!lbl.hidden) bits |= MKOwnHidden;
    if ((opts & MKHideOptAlpha) && (lbl.alpha > 0.01f || lbl.layer.opacity > 0.01f)) bits |= MKOwnAlpha;
    MKAddLabelOwned(lbl, bits);
    BOOL prevH = sMKOurHide; sMKOurHide = YES;
    lbl.hidden = YES;
    if (opts & MKHideOptAlpha)  { lbl.alpha = 0.0f; lbl.layer.opacity = 0.0f; }
    if (opts & MKHideOptOpaque) { lbl.opaque = NO; }
    sMKOurHide = prevH;
    if (opts & MKHideOptAnim)   { [lbl.layer removeAllAnimations]; }
    if (opts & MKHideOptAssoc)  { MKAssocLabelBid(lbl, bid); }
}
// v2.0.66.138: 唯一复显写入口 —— 只还所有权位对应的属性, 写入期间 hook 透传(不被压回)。
//   animated=YES 用于 App 退出时 0.15s 淡回(动画 block 同步执行, sMKOurWrite 覆盖其中写入)。
static void MKWriteOwnedRestore(UIView *label, BOOL animated) {
    NSUInteger bits = MKLabelOwnBits(label);
    if (!bits) return;
    BOOL prevW = sMKOurWrite; sMKOurWrite = YES;
    void (^w)(void) = ^{
        if (bits & MKOwnHidden) label.hidden = NO;
        if (bits & MKOwnAlpha)  { label.alpha = 1.0f; label.layer.opacity = 1.0f; }
        label.opaque = NO;
    };
    if (animated) [UIView animateWithDuration:0.15 animations:w];
    else w();
    sMKOurWrite = prevW;
    MKSetLabelOwnBits(label, 0);
}
// v2.0.66.158: Dock 容器类名判定 —— 原生 Dock 为 SBDockView/SBDockIconListView;
//   装 Lucent / FloatingDockXVI 等开启 iPad 悬浮 Dock 的插件后, Dock 图标容器变成
//   SBFloatingDockIconListView(: SBDockIconListView, 类名前缀是 SBFloatingDock 不是 SBDock),
//   只认 "SBDock" 前缀会取不到容器 → MKOverlayForContainer(nil) → Dock 永远没有指示器。
static BOOL MKClassNameIsDock(const char *cls) {
    if (!cls) return NO;
    return strncmp(cls, "SBDock", 5) == 0 || strncmp(cls, "SBFloatingDock", 14) == 0;
}
static UIView *MKContainerForIconView(UIView *iv) {
    if (!iv) return nil;
    UIView *anc = iv.superview;
    UIView *fallback = nil;
    while (anc) {
        if ([anc isKindOfClass:[UIScrollView class]]) return anc;
        // v1.6.65: Dock 等不滚动图标的容器回退候选。Dock 图标不在 UIScrollView 下，
        // 而是挂在 SBDockView/SBDockIconListView 等 UIView 子树上；若只认 UIScrollView
        // 会找不到容器，导致 overlay=nil、Dock App 无指示器。
        if (!fallback) {
            // v2.0.66.34-perf: class_getName()+strncmp/strcmp 零分配，替代 NSStringFromClass+hasPrefix/isEqualToString。
            // MKContainerForIconView 在 MKUpdate（每个图标每次布局）热路径被调用，原写法每层祖先分配 NSString。
            const char *cls = class_getName([anc class]);
            if (strncmp(cls, "SBIconListView", 13) == 0 ||
                MKClassNameIsDock(cls) ||
                strcmp(cls, "SBRootFolderView") == 0 ||
                strcmp(cls, "SBIconController") == 0) {
                fallback = anc;
            }
        }
        anc = anc.superview;
    }
    return fallback;
}
// v1.6.67: 抽出文件夹内检测，供 layoutSubviews 与 MKUpdate 共享，避免 layoutSubviews
// 把文件夹内 App 的 label 隐藏掉（这是"文件夹内看不到 App 名称"的根因）。
// 前向声明：sFolderOpen 已在文件顶部全局区声明（static BOOL sFolderOpen = NO），此处直接使用。
static BOOL MKIsIconInFolder(UIView *iv) {
    UIView *container = MKContainerForIconView(iv);
    NSString *cls = container ? NSStringFromClass([container class]) : @"";
    // 主屏(SBIconScrollView) / Dock(SBDock*) 之外的容器即文件夹内容器(SBFloatyFolderScrollView 等)。
    // 不依赖 isKindOfClass:UIScrollView —— Dock 的 SBDockIconListView 未必是 scrollView 子类，
    // 误判会让 Dock 后台 App 被当成文件夹内而不显指示器（1.6.65 已修好的 Dock 回退）。
    BOOL isHomeOrDock = [cls isEqualToString:@"SBIconScrollView"] || [cls hasPrefix:@"SBDock"] || [cls hasPrefix:@"SBFloatingDock"];
    if (isHomeOrDock) return NO;
    // v2.0.11: 长按 App 弹出的 FloatyFolder(SBFloatyFolderScrollView) 是一种「文件夹打开态」，
    // 但它不走 SBFolderController、不会把 sFolderOpen 置 YES、还常被 FOLDER-WATCHDOG 复位成 NO。
    // 原先的 `if (!sFolderOpen) return NO;` 前置会让 FloatyFolder 内的 icon 被误判成主屏图标
    // → setHidden/MKLabelDidMoveToWindowHook 的藏名拦截漏掉它们 → 缩回末尾名字复显闪一下(第④点残留真凶)。
    // 故 FloatyFolder 容器无论 sFolderOpen 与否都直接识别为「在文件夹内」，其余容器维持原语义(需 sFolderOpen)。
    if ([cls isEqualToString:@"SBFloatyFolderScrollView"]) {
        
        return YES;
    }
    return (sFolderOpen && container);
}

// v2.0.66.121: 混搭模式 —— 主屏 / Dock / 文件夹 三个分区各自持一个独立模式键(locationModeHome/Dock/Folder, 见 MKConfig)。
//   以下提供「按 iconView 取分区模式」的统一口径, 供各读点(几何/藏名/绘制)取代旧的全局 [MKConfig sharedConfig].locationMode。
//   (MKSection 枚举与下方分发函数原型已前置声明于文件顶部, 避免前方 hook / MKShouldHideLabel 提前引用时隐式声明报错)
// 与 MKIsIconInFolder 同口径: SBIconScrollView→主屏, SBDock*→Dock, 其余(含 SBFloatyFolderScrollView/SBRootFolderView)→文件夹。
static MKSection MKSectionForIconView(UIView *iv) {
    if (!iv) return MKSectionHome;
    UIView *c = MKContainerForIconView(iv);
    NSString *cls = c ? NSStringFromClass([c class]) : @"";
    if ([cls hasPrefix:@"SBDock"] || [cls hasPrefix:@"SBFloatingDock"]) return MKSectionDock;
    if ([cls isEqualToString:@"SBIconScrollView"]) return MKSectionHome;
    return MKSectionFolder;
}
// v2.0.66.160: 🔴 同一 App 可同时在主屏与悬浮 Dock「最近使用」出现 —— 两个独立 SBIconView 实例、同一 bid。
//   指示器索引必须按【实例所在分区】分键: Dock 分区实例用 "<bid>#dock", 主屏/文件夹实例仍用 bid。
//   否则两实例共享 sBidToIndicator 里唯一一个指示器对象: 后更新者把它从对方 overlay 抢走 →
//   实测(混搭: 主屏替换 + Dock 角标) Dock 正常显示角标, 主屏天气一片空白(没有替换圆点)。
//   文件夹合成 key(__folder__%p) 本身唯一, 不分键(保持既有 FICON 全链路不变)。
static NSString *MKIndicatorKeyForIconView(NSString *bid, UIView *iv) {
    if (!bid.length) return bid;
    if ([bid hasPrefix:@"__folder__"]) return bid;
    if (iv && MKSectionForIconView(iv) == MKSectionDock)
        return [bid stringByAppendingString:@"#dock"];
    return bid;
}
static NSString *MKPlainBidFromIndicatorKey(NSString *key) {
    if (![key isKindOfClass:[NSString class]]) return key;
    if (key.length > 5 && [key hasSuffix:@"#dock"])
        return [key substringToIndex:key.length - 5];
    return key;
}
static UIView *MKFindIndicatorForIcon(NSString *bid, UIView *iv) {
    if (!bid || !sBidToIndicator) return nil;
    return [sBidToIndicator objectForKey:MKIndicatorKeyForIconView(bid, iv)];
}
static BOOL MKHasAnyIndicatorForBid(NSString *bid) {
    if (!bid || !sBidToIndicator) return NO;
    if ([sBidToIndicator objectForKey:bid]) return YES;
    return [sBidToIndicator objectForKey:[bid stringByAppendingString:@"#dock"]] != nil;
}
// v2.0.66.149: 混搭模式统一口径 —— 所有「这个图标/label/bid 用哪种模式」的判定都收敛到
//   MKModeForSection → MKLocationModeForIconView / MKLocationModeForBid / MKModeForLabel 三个入口, 兜底规则一致:
//   ① 非混搭: 一律主模式(旧版 ForBid 未缓存时错返「替换」, 角标/侧边模式下离屏分支会按替换几何画);
//   ② 混搭: 能拿到 icon view → 按其分区; 拿不到 → 按 bid 缓存分区 + 【当前】子键; 再拿不到 → 主屏子键。
static MKLocationMode MKModeForSection(MKSection sec) {
    MKConfig *cfg = [MKConfig sharedConfig];
    if (cfg.locationMode != MKLocationMixed) return cfg.locationMode;
    switch (sec) {
        case MKSectionDock:   return cfg.locationModeDock;
        case MKSectionFolder: return cfg.locationModeFolder;
        default:             return cfg.locationModeHome;
    }
}
static MKLocationMode MKLocationModeForIconView(UIView *iv) {
    // v2.0.66.122: 混搭模式作为「位置模式」第 4 项。非混搭时主模式即全局面模式, 三分区共用(= 旧版单模式)。
    return MKModeForSection(MKSectionForIconView(iv));
}
// 全局门控: 任一分区为替换模式 → 藏名 machinery 需存活(供 if(!MKHideNames()) return; 类门控使用)。
static BOOL MKAnySectionReplaces(void) {
    MKConfig *cfg = [MKConfig sharedConfig];
    // v2.0.66.122: 非混搭 → 主模式决定一切(单模式语义); 混搭 → 任一分区为替换即 machinery 存活。
    if (cfg.locationMode != MKLocationMixed) return cfg.locationMode == MKLocationReplace;
    return cfg.locationModeHome==MKLocationReplace
        || cfg.locationModeDock==MKLocationReplace
        || cfg.locationModeFolder==MKLocationReplace;
}
// 离屏几何缓存: 按 bid 记模式(MKCacheGeoForBid 写入), 供 MKIndicatorFrameFromCache 离屏分支取模式。
static NSMutableDictionary *sBidToMode = nil;
// v2.0.66.127: 缓存每个 bid 所属分区(home/dock/folder)。图标可见时(MKCacheGeoForBid)落库,
//   分区属图标放置位置、稳定不变; 切模式迁移时按「缓存分区 + 新配置子键」直接套出新分区模式,
//   彻底摆脱对 live icon view 可达性的依赖(设置 App 内切模式时其他页 SBIconView 常被回收,
//   旧实现靠 sBidToIconView 弱引用反查会落空 → sBidToMode 滞留旧模式 → 指示器重绘成旧样式)。
static NSMutableDictionary *sBidToSection = nil;
static MKLocationMode MKLocationModeForBid(NSString *bid) {
    MKConfig *cfg = [MKConfig sharedConfig];
    if (cfg.locationMode != MKLocationMixed) return cfg.locationMode;   // .149: 非混搭恒为主模式
    // .149: 优先「缓存分区 + 当前子键」(分区稳定, 子键是现值); sBidToMode 可能滞后于刚改的配置, 仅作次选。
    if (bid && sBidToSection) { NSNumber *sc = sBidToSection[bid]; if (sc) return MKModeForSection((MKSection)[sc integerValue]); }
    if (bid && sBidToMode) { NSNumber *m = sBidToMode[bid]; if (m) return (MKLocationMode)[m integerValue]; }
    return cfg.locationModeHome;
}
// .149: label 入口 —— 弱回指 owner → 几何反解 → bid(按上面的 bid 口径)。返回 NO 于 *outKnown 表示三条都落空。
static MKLocationMode MKModeForLabel(UIView *label, NSString *bid, BOOL *outKnown) {
    if (outKnown) *outKnown = YES;
    UIView *iv = MKLabelOwnerIV(label);
    if (!iv) iv = MKIconViewForLabel(label);
    if (iv) return MKLocationModeForIconView(iv);
    MKConfig *cfg = [MKConfig sharedConfig];
    if (cfg.locationMode != MKLocationMixed) return cfg.locationMode;
    if (bid.length) return MKLocationModeForBid(bid);
    if (outKnown) *outKnown = NO;
    return cfg.locationModeHome;
}
// 逐 label / iconView 的藏名判据: 其所在分区的模式是否为「替换名称」。供 hook 按单个 label 判定,
// 取代旧全局 MKHideNames()(混搭下全局=「任一分区替换」, 不能用于单 label 判定)。
static BOOL MKHideNamesForView(UIView *v) {
    if (!v) return NO;
    // v2.0.66.121: 入参可能是 label, 也可能是 SBIconView(各 hook 的 self)。
    //   label → 几何反解其所属 icon view; icon view 本身 → 直接取, 绝不能再丢进 MKIconViewForLabel
    //   (那会按「下方兄弟图标」几何搜索, 对 icon view 入参会误命中相邻图标或返 nil → 整条退化为全局判定)。
    SBIconView *iv = nil;
    if ([v isKindOfClass:MKSBIconViewClass()]) {
        iv = (SBIconView *)v;
    } else {
        iv = (SBIconView *)MKIconViewForLabel(v);
    }
    if (iv) return MKLocationModeForIconView((UIView *)iv) == MKLocationReplace;
    // .149: 走统一 label 口径; 全部落空(混搭且无 bid)才退回「任一分区替换」(保守藏)。
    BOOL known = YES;
    MKLocationMode m = MKModeForLabel(v, (sHiddenLabelToBid ? [sHiddenLabelToBid objectForKey:(id)v] : nil), &known);
    return known ? (m == MKLocationReplace) : MKAnySectionReplaces();
}

// v1.6.76: 检测 self 是否为「文件夹图标」（桌面/Dock 上那个，未打开）。
// 用于区分「文件夹图标」与「文件夹内部 App 图标」——后者走正常主功能。
static BOOL MKIsFolderIcon(SBIconView *iv) {
    if (!iv) return NO;
    id icon = [iv icon];
    if (!icon) return NO;
    // v2.0.22: 改用 class_getName()（C 字符串，零分配）替代 NSStringFromClass，
    // 避免 layoutSubviews 每帧为【每个图标】都分配一个 NSString（原实现每个图标每帧一次）。
    // 实际比较用 strcmp，行为与原来 isEqualToString: 完全等价（类名 camelCase）。
    const char *cls = class_getName([icon class]);
    return cls && (strcmp(cls, "SBFolderIcon") == 0 || strcmp(cls, "SBIconFolderIcon") == 0);
}
static UIView *MKOverlayForContainer(UIView *container) {
    if (!container) return nil;
    if (!sContainerToOverlay) sContainerToOverlay = [NSMapTable weakToStrongObjectsMapTable];
    UIView *ov = [sContainerToOverlay objectForKey:container];
    if (!ov) {
        ov = [[UIView alloc] initWithFrame:container.bounds];
        ov.userInteractionEnabled = NO;
        ov.clipsToBounds = NO;
        ov.backgroundColor = [UIColor clearColor];
        ov.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [container addSubview:ov];
        [container bringSubviewToFront:ov];
        [sContainerToOverlay setObject:ov forKey:container];
    }
    return ov;
}

#pragma mark - 角标模式辅助（v2.0.66.80, .81 修 strncmp 死码, .82 改 squircle+扩 frame）
// v2.0.66.82: frame 扩展常量 MKBadgeFrameExtra 定义在 MKIndicatorDotView.h（extern），
// Tweak.x(MKIndicatorFrameInOverlay) 和 MKIndicatorDotView.m(drawRect) 共享
// 取图标图片视图(SBIconImageView / SBIconImageCrossfadeView)，用于角标贴附图标圆角
// v2.0.66.81: 原 strncmp(n,"SBIconImage",12) 比较长度写成12，"SBIconImage" 仅11字符+null=12，
//   第12字节 '\0' 与任何 SBIconImage* 类名第12字节(字母)不等 → 恒不匹配 → 永远回退到 SBIconView
//   (含名字标签区) → 左下/右下弧线圆心下移名字高度，"距离远"。修：长度改11 + 递归查找兜底嵌套。
// v2.0.66.98: 收集【全部】图标图片视图候选（不再命中第一个就返回）。
//   原 MKBadgeBaseView 一旦判废(bw < ivw*0.5)就没有第二次机会, 只能兜底到 iv 顶部正方形 ——
//   用户实机「时钟 App 距离调成 0 了弧线还离那么远」即疑似走了兜底路径(而实时预览贴得很好,
//   说明几何公式本身无误, 是桌面取到的 base/rc 不对)。改为收集全部候选后按宽度降序挑第一个
//   不判废的: 对正常图标(第一个候选就不判废)行为【完全不变】, 只给「首个候选恰好是残缺/
//   迷你视图」的图标一次正确的补救。
static void MKIconImageViewCandidates(UIView *iv, NSMutableArray *out) {
    if (!iv) return;
    for (UIView *sub in iv.subviews) {
        const char *n = class_getName([sub class]);
        // v2.0.66.84: 文件夹图标的图片视图类名是 SBFolderIconImageView（不以 SBIconImage 开头），
        //   而它内部嵌着一格格迷你 App 图标、每个迷你图标各自带 SBIconImageView。
        //   原实现深度优先递归 → 先命中【迷你图标】的 SBIconImageView 就返回 → 角标按迷你图标
        //   (约 1/3 尺寸、位于文件夹内部) 的 bounds 定位 → 文件夹 4 个角全部“距离远”。
        //   修：先比 SBFolderIconImage 前缀，保证在钻进缩略图之前就命中文件夹本体图片视图。
        if (strncmp(n, "SBFolderIconImage", 17) == 0) { [out addObject:sub]; continue; }
        // v2.0.66.102: 前缀 "SBIconImage" 漏掉时钟/天气等动态图标的图片视图
        //   (类名形如 SBClockIconImageView / SBWeatherIconImageView, 含 "IconImage" 但不在前缀) →
        //   MKBadgeBaseView 返回 nil → 角标走全 60x60 正方形兜底 → 弧线离图标圆角远。
        //   改 strstr 子串匹配, 同时命中 SBIconImageView / SBIconImageCrossfadeView /
        //   SBClockIconImageView / SBWeatherIconImageView 等; SBIconView / SBIconLabelView 不含
        //   "IconImage" 子串, 不会误中。
        if (strstr(n, "IconImage") != NULL) { [out addObject:sub]; continue; }
        MKIconImageViewCandidates(sub, out);   // 递归兜底：crossfade 等容器嵌套
    }
}
// v2.0.66.84: 角标定位基准视图。若命中的图片视图宽度明显小于图标视图（说明仍误命中了
// 文件夹缩略图内的迷你图标，或该系统版本类名不符预期），判废并【换下一个候选】；
// v2.0.66.98: 全部判废才返回 nil 让调用方走正方形兜底。
static UIView *MKBadgeBaseView(UIView *iv) {
    if (!iv) return nil;
    NSMutableArray *cands = [NSMutableArray array];
    MKIconImageViewCandidates(iv, cands);
    if (cands.count == 0) return nil;
    CGFloat ivw = iv.bounds.size.width;
    if (cands.count > 1) {
        [cands sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
            CGFloat aw = a.bounds.size.width, bwid = b.bounds.size.width;
            if (aw > bwid) return NSOrderedAscending;    // 宽度降序：最大的最先试
            if (aw < bwid) return NSOrderedDescending;
            return NSOrderedSame;
        }];
    }
    for (UIView *c in cands) {
        CGFloat bw = c.bounds.size.width;
        if (ivw > 1.0f && bw < ivw * 0.5f) continue;   // 误命中迷你图标 → 判废, 换下一个候选
        return c;
    }
    return nil;   // 全部判废 → 调用方兜底(iv 顶部正方形)
}
// 取图标图片真实圆角（continuousCornerRadius，iOS13+ 图标圆角真正来源；普通 cornerRadius 常为 0）
// v2.0.66.105: 角标圆角比例 —— 改为 12.0f/60.0f(≈0.2)。桌面 rc 绝对曲率须与设置页预览的
//   kIconRadius(12.0f, 画在 52pt 图标上)【绝对值一致】, 而非按 12/52 比例放大(那样 60pt 图标得
//   rc≈13.85, 比预览 rc=12 大 → 弧线更平、显"不够弯")。标准 60pt 图标 × 0.2 = 12 = 预览 rc,
//   绝对曲率对齐 → 桌面弧线与预览一样弯。两个独立二进制不共享 static, 各留等价常量
//   (沿用 MKLerpP/MKBezierSplit ↔ MKPvLerp/MKPvSplit 的既有做法)。
//   🔴 桌面【不再读 layer】求圆角 —— 理由见 MKIconCornerRadius 函数内说明。
static const CGFloat MKBadgeCornerRatio = 12.0f / 60.0f;
static CGFloat MKIconCornerRadius(UIView *iv) {
    UIView *imv = MKBadgeBaseView(iv);   // v2.0.66.84: 用带判废的基准视图, 避免取到迷你图标的小尺寸
    UIView *target = imv ?: iv;
    // v2.0.66.84: m 按图标图片正方形边长算（不用含名字区的 SBIconView 高度）
    CGFloat m = imv ? MIN(target.bounds.size.width, target.bounds.size.height)
                    : target.bounds.size.width;
    if (m <= 0) return 0;
    // v2.0.66.99: 【不再读 layer】—— 原实现优先读 layer.continuousCornerRadius(其次 cornerRadius),
    //   读不到才兜底固定比例。而【设置页实时预览从不读 layer】(`updateBadgePreview` 内直接
    //   `CGFloat rc = kIconRadius;`, 一个固定常量) → 两边输入不同 → 预览严丝合缝、桌面个别图标
    //   弧线飘在图标外面(用户实机: 时钟 App「距离调整成 0 了还离那么远」, 且同一张截图里日历
    //   的弧线也看得出不够贴)。
    //   .98 试过给读到的值加 0.30 上限钳位, 【无效】—— 说明偏的不是"rc 读大了", 而是"读 layer"
    //   这个输入源本身与预览不同构。iOS 全部 App 图标统一走 squircle mask, 圆角占边长比例恒定,
    //   读 layer 带来的只是不可控偏差。故回退为与预览完全相同的固定比例。
    //   这是 .87/.88「只改桌面没改预览 → 预览比桌面好看」的镜像版本, 教训一致: 两边必须同构。
    return m * MKBadgeCornerRatio;
}
// 非替换模式(角标 / 侧边竖条)不抢名字位置 → 所有藏名逻辑统一失效
// v2.0.66.114: 【只有替换模式才藏名】(白名单反转), 新增的非替换模式自动继承「不写任何 label 属性」。
static BOOL MKHideNames(void) {
    // v2.0.66.121: 混搭模式 —— 全局门控语义改为「任一分区为替换模式则名字隐藏 machinery 需存活」。
    //   逐 label 的藏名判据不再走此函数, 改走 MKHideNamesForView / MKLocationModeForBid(按分区模式)。
    return MKAnySectionReplaces();
}

// v2.0.66.86: 与 MKHideNames() 【正交】的第二类职责门控 —— 「纠正 iOS 原生非法名字」。
//
// 两者语义必须分清, .85 把它们混为一谈是本轮 bug 的根:
//   MKHideNames()     = 「我们主动把运行 App 的名字藏掉, 让位给指示器」。角标模式不抢名字位 → 关。
//   MKFixStrayNames() = 「iOS 自己把某个图标名 label 渲染到了【原生本来不显示名字】的位置
//                        (dock / 负一屏 / widget / 文件夹缩略图网格), 把它纠正掉」。两模式都必须开。
//
// 用户实机反馈(角标模式下 dock 串名 + 文件夹缩略图闪名依旧)的真因就在这里:
// 这两症的机制是 iOS 自身的 SBIconView/label 回收复用 —— 把旧槽位的名字带到新槽位,
// 与我们藏不藏名【毫无关系】; 替换模式下靠 MKDockStrayHide / didMoveToSuperview 清过期键
// 这套「纠正机制」压住, 而 .85 把它们随 MKHideNames() 一并关掉 = 禁用过头, 于是无人纠正。
//
// 判定安全性(default-deny 无误伤空间): dock / 负一屏 / widget / 缩略图网格 原生一律不显示
// 图标名 → 这些容器内出现【任何可见 name label】= 100% 非法; 失败模式退化为「这些位置没名字」,
// 而它们本来就没名字 → 用户零感知。主屏网格由 MKLabelInHomeGrid 守卫排除, 绝不误杀。
//
// 恒真而非配置项: 纠正非法名字在任何模式下都无副作用, 没有关掉它的理由; 保留具名函数是为了
// 让每个调用点自解释「这是纠正 iOS, 不是我们抢名字」, 防止将来又被误挂到 MKHideNames() 上。
//
// ⚠️ v2.0.66.88 重要修订 —— 上面「文件夹缩略图网格也算 stray, 两模式都要擦」这条【已推翻】:
//   实机证实角标模式下文件夹名依旧闪, 真因不是「没人擦」, 而恰恰是「我们擦了」——
//   iOS 开合文件夹走 compositor crossfade, 快照里那个名字还在; 我们只能改 live label,
//   改不了已生成的快照 → live(无名) 与 snapshot(有名) 交叉淡入淡出 = 用户看到的闪。
//   .77 在替换模式下判此路"hook 架构内无解"是对的(替换模式必须藏名, 不一致命里带的),
//   但角标模式的契约本是「名字一律不动」→ 缩略图名也是名字, 不该碰。
//   故 .88 起【角标模式下缩略图那一路全部交还系统】(共 5 个擦名点删除: MKSetHiddenHook /
//   MKSetAlphaHook / setIconLabelAlpha / MKLabelDidMoveToWindowHook / layoutSubviews 每帧兜底)。
//   dock / 负一屏 / widget 三类 foreign 容器【保留】—— 它们没有 crossfade 快照通道, 未观察到闪。
static inline BOOL MKFixStrayNames(void) {
    return YES;
}

// v1.6.66: 递归查找某类的首个后代视图（关闭文件夹时定位主屏滚动容器 SBIconScrollView）
static UIView *MKFindDescendantView(UIView *root, NSString *clsName) {
    if (!root || !clsName) return nil;
    for (UIView *sub in root.subviews) {
        if ([NSStringFromClass([sub class]) isEqualToString:clsName]) return sub;
        UIView *found = MKFindDescendantView(sub, clsName);
        if (found) return found;
    }
    return nil;
}

static UIView *MKFindIndicator(NSString *bid) {
    if (!bid || !sBidToIndicator) return nil;
    return [sBidToIndicator objectForKey:bid];
}
// v1.6.86: MKIsAppRunning/MKIsForeground 定义在文件后部(~1114/1130)。v1.6.86 在 MKRemoveIndicatorForBid
// 提前调用了 MKIsAppRunning(下方 292 行) → 必须在使用点之前前置声明，否则隐式(非 static)声明与
// 原 343 行 static 前向声明冲突 → -Werror 编译失败。
static BOOL MKIsAppRunning(NSString *bundleID);   // App 是否运行中
static BOOL MKIsForeground(NSString *bid);        // App 是否前台

static void MKRemoveIndicatorForBid(NSString *bid) {
    if (!bid) return;
    // v2.0.66.160: 同时清 Dock 分区实例的独立指示器键("<bid>#dock") —— 主屏与悬浮 Dock 最近使用
    //   可同时存在同一 App 的两个图标实例, 各自持有一个指示器对象(App 退出/进前台时两者都要撤)。
    UIView *ind = MKFindIndicator(bid);
    if (ind) {
        [ind removeFromSuperview];
    }
    NSString *mkDockKey = [bid stringByAppendingString:@"#dock"];
    UIView *mkDockInd = (sBidToIndicator ? [sBidToIndicator objectForKey:mkDockKey] : nil);
    if (mkDockInd && mkDockInd != ind) [mkDockInd removeFromSuperview];
    if (sBidToIndicator) {
        [sBidToIndicator removeObjectForKey:bid];
        [sBidToIndicator removeObjectForKey:mkDockKey];
    }
    // v1.6.86: 仅在 App 确实不再运行时才恢复名字。文件夹关闭时内层 App 的指示器视图被拆掉
    // （didMoveToWindow(nil)），但 App 仍在后台运行 → 名字必须继续隐藏，否则缩回动画里闪一下。
    if (sHiddenBids && !MKIsAppRunning(bid)) [sHiddenBids removeObject:bid];
    // v2.0.7+GAP-FIX: 清掉该 bid 对应的 label 指针表项，使 App 退出后名字可正常复显
    // （不漏清会令退出后的 label 仍被源级 hook 凭指针表强制藏住）。
    if (sHiddenLabelToBid) {
        NSArray *keys = [[sHiddenLabelToBid keyEnumerator] allObjects];
        for (id k in keys) {
            NSString *v = [sHiddenLabelToBid objectForKey:k];
            if (v && [v isEqualToString:bid]) [sHiddenLabelToBid removeObjectForKey:k];
        }
    }

}
static void MKRemoveAllIndicators(void) {
    if (!sBidToIndicator) return;
    NSArray *all = [[sBidToIndicator objectEnumerator].allObjects copy];
    for (UIView *ind in all) { if (ind) [ind removeFromSuperview]; }
    [sBidToIndicator removeAllObjects];
    if (sHiddenBids) [sHiddenBids removeAllObjects]; // v1.6.85: 全清
    if (sHiddenLabelToBid) [sHiddenLabelToBid removeAllObjects]; // v2.0.7+GAP-FIX: 同步清空指针表
}
// v1.6.71: 改为隐藏/恢复所有 overlay（而非逐个 indicator）。
// 锁屏时 overlay.hidden=YES 即隐藏其下全部指示器；解锁时 overlay.hidden=NO 立即全局恢复，
// 不再依赖逐图标 MKUpdate 重新布局 → 根治"解锁后指示器长时间空白、需滑动才出现"。
static void MKSetAllIndicatorsHidden(BOOL hidden) {
    if (!sContainerToOverlay) return;
    NSArray *all = [sContainerToOverlay.objectEnumerator.allObjects copy];
    for (UIView *ov in all) { if (ov) ov.hidden = hidden; }
}
// v2.0.66.32: 解锁复原统一入口。收到任意解锁信号即刻解除隐藏(alpha=1, 无独立淡入),
// 圆点随 iOS 原生锁屏盖片揭开与主屏一同被揭示, 与桌面解锁动画天然同步。用 sUnlockToken 防重入/过期：
// 期间若重锁（sLocked=YES）或又来更新的解锁，旧调用自动失效。
static NSInteger sUnlockToken = 0;
// 前向声明（翻停后刷新所有页面图标，定义在文件后部 2279 行）；必须在 MKUnlockRestore
// (323 行) 之前声明，因为 MKUnlockRestore 内调用了它，否则新版 clang -Werror 报
// implicit-function-declaration（v2.0.1 回归：前向声明原在 531 行、晚于调用点）。
static void MKRefreshAllIcons(void);
// v2.0.66.32: 解锁即时揭示(原生携带) —— 不再做独立淡入。收到解锁信号即刻 un-hide(alpha=1),
// 圆点随 iOS 原生锁屏盖片揭开与主屏一同被揭示, 与桌面解锁动画天然同步, 消除"第二波晚冒"。
// 当初 v2.0.1 的 0.45s 延迟淡入是为避开过渡期 CA 上下文(块动画不渲染→瞬现); 现改为
// 零延迟即时 un-hide, 把视觉过渡完全交给原生解锁动画, 既统一又无独立动画可失败。
// sUnlockFading 仍置位 0.4s, 抑制紧随其后的逐帧不变量重复叠淡入(防重抖/双淡入)。
static void MKUnlockRevealOverlays(void) {
    if (!sContainerToOverlay) return;
    sUnlockFading = YES;
    @try {
        // v2.0.66.155: 文件夹打开时叠加解锁 → 非文件夹容器(主屏/Dock)的 overlay 仍保持隐藏,
        //   只放行文件夹内层容器, 避免解锁把已藏的主屏指示器重新揭出来。
        BOOL mkKeepNonFolderHidden = (sFolderShown && !sFolderClosing);
        NSArray *mkOvConts = [[sContainerToOverlay keyEnumerator] allObjects];
        for (UIView *mkOvCont in mkOvConts) {
            UIView *ov = [sContainerToOverlay objectForKey:mkOvCont];
            if (!ov) continue;
            if (mkKeepNonFolderHidden && !MKContainerIsFolderInner(mkOvCont)) continue;
            ov.alpha  = 1.0f;
            ov.hidden = NO;   // 即时取消隐藏, 交原生锁屏揭开揭示(无独立动画)
            // v2.0.66.36 方案C: 解锁揭示时按 bid 验证精准救回单个指示器 ——
            // 根治「解锁后个别运行 App 指示器短暂消失一会」。根因: 这些 indicator 被锁屏
            // 间接隐藏(ov.hidden=YES), 解锁 reveal overlay 之后, 若其归属 bid 对应 App 仍运行,
            // 立即 hidden=NO 救回, 不再等 MKRefreshAllIcons 在 bid 就绪帧才补显。
            // 无幽灵点: 已退出 App 的 bid 在 MKIsAppRunning 返回 NO, 保持隐藏, 由紧随其后的
            // MKRefreshAllIcons 经 !running 分支(MKRemoveIndicatorForBid)清理。
            for (UIView *ind in ov.subviews) {
                if (ind.tag != kDotTag) continue;
                NSString *indBid = (NSString *)objc_getAssociatedObject(ind, &kMKIndicatorBidKey);
                if (indBid.length && MKIsAppRunning(indBid)) {
                    ind.hidden = NO;
                    
                }
            }
            
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ sUnlockFading = NO; });
    } @catch (NSException *e) { RDLog(@"UNLOCK-REVEAL EXCEPTION: %@", e.reason); }
}
static void MKUnlockRestore(void) {
    if (!sContainerToOverlay) return;
    NSInteger myToken = ++sUnlockToken;
    if (sUnlockTimer) { dispatch_source_cancel(sUnlockTimer); sUnlockTimer = NULL; }
    // v2.0.66.32: 取消 0.45s 延迟, 解锁信号即刻复原 —— 让圆点随原生解锁动画揭示(统一),
    // 不再做"动画结束后再延迟淡入"的第二波。token 守卫仍保留(防重入/重锁覆盖)。
    if (myToken != sUnlockToken) return;   // 已被更新的解锁覆盖
    if (sLocked) return;                   // 期间又锁屏了
    @try {
        MKUnlockRevealOverlays();   // v2.0.66.32: 即时 un-hide(原生携带), 非延迟淡入
        // 仍触发全量刷新：让每个图标经逐帧不变量重推 hidden/alpha(此刻只解隐、不叠动画,
        // 因 sUnlockFading=YES 抑制逐帧淡入; 同时是离屏未布局图标的安全网)。
        MKRefreshAllIcons();
        // v2.0.66.46: 用户实测「解锁后约 1 秒 dock 串名又冒出来」——串名在解锁 t=0 已随主屏重建归位,
        // 但约 1s 后某过渡又把该 label 拖回 dock 纵带; 该时刻 label 往往已静止(无 layoutSubviews 可依赖),
        // 故保留一次 t=1.3s 的全量刷新兜底(其 BFS 已内联 MKDockStrayHide 判定, 顺带完成 dock 串名复核)。
        // v2.0.66.45 的 0.5s/1.3s 两次独立全树扫描(MKDockBandSweep)已整体删除: 判定并入每帧路径与本刷新, 不再重复遍历。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ MKRefreshAllIcons(); });
        
    } @catch (NSException *e) { RDLog(@"UNLOCK EXCEPTION: %@", e.reason); }
}
// v1.6.67: 计算某 bid 的指示器在 overlay 坐标系中的 frame（transform/滚动偏移安全）。
// 使用传入的图标视图 iv，而不是去 sBidToIconView 注册表里取——注册表里存的是"最后一次
// 调用 MKUpdate 的图标实例"，在多页桌面中如果当前 layout 的是另一页的图标，会拿错位置
// 导致指示器飘到别的页面（"左右滑动后重叠/错位"的根因之一）。
// 无 live 视图（图标离屏/被回收）→ 返回 CGRectZero，调用方保留其最后位置不重算。
// ─────────────────────────────────────────────────────────────────────────────
// v2.0.66.100 【临时几何诊断】—— 定位「时钟 App 角标弧线离图标远 / 弧线有误差」
// ─────────────────────────────────────────────────────────────────────────────
// .99 已把 rc 改成与设置页预览【完全同构】的固定比例 12/52，仍然不贴 → 排除 rc，
//   剩下的嫌疑只有 MKBadgeBaseView 取到的 bounds 与图标实际显示区域不一致
//   （例如图标图片内容自带透明内边距，或首个候选视图不是真正的图片视图）。
//   这个只能靠真数据判定，故临时加日志。
// 限流：每个 bid 只打一次（重启 SpringBoard 后重来），总数封顶 60 条 —— 不刷屏，
//   也不会像 .93 之前那样在拖滑块时持续输出（拖滑块只重算已打过的 bid）。
// 定位完成后【务必整体删除】本函数与其唯一调用点。
static NSString *MKGetCachedBid(SBIconView *iv);   // 文件后部已有同名前向声明，重复合法
// v2.0.66.104: 诊断函数 MKLogBadgeGeometryOnce 已删除 —— 曾用于定位时钟/天气动态图标角标弧线,
//   现由 .102 的 `strstr(n,"IconImage")` 候选收集修复, 诊断不再需要。

static CGRect MKIndicatorFrameInOverlay(SBIconView *iv, UIView *overlay, MKConfig *cfg) {
    if (!iv || !overlay || !cfg) return CGRectZero;
    MKLocationMode mode = MKLocationModeForIconView((UIView *)iv); // v2.0.66.121: 混搭模式按 icon 所在分区取模式
    if (mode == MKLocationBadge) {
        // 角标模式：指示器贴在图标图片圆角内沿，按图标图片真实 bounds 计算（不依赖 label 位置）
        // v2.0.66.84: 用 MKBadgeBaseView（带"误命中迷你图标判废"）。判废/取不到时兜底为
        //   SBIconView 顶部的正方形图标区（宽=iv 宽，高=宽），而不是含名字区的整个 iv.bounds
        //   —— 后者会让下方两角下移一个名字高度。
        UIView *base = MKBadgeBaseView((UIView *)iv);
        CGRect r;
        if (base) {
            r = [overlay convertRect:base.bounds fromView:base];
        } else {
            CGFloat side = MIN(iv.bounds.size.width, iv.bounds.size.height);
            r = [overlay convertRect:CGRectMake(0, 0, side, side) fromView:(UIView *)iv];
        }
        // v2.0.66.82: 四周各扩 MKBadgeFrameExtra(15pt)，容纳 max inset(12) + max half-thickness(3)
        // 供 inset>0 时弧线整体外移到角落外 + stroke 圆头不裁。
        // drawRect 内对应按 (MKBadgeFrameExtra, MKBadgeFrameExtra) 平移到 icon 坐标系。
        return CGRectMake(r.origin.x - MKBadgeFrameExtra, r.origin.y - MKBadgeFrameExtra,
                          r.size.width + 2 * MKBadgeFrameExtra, r.size.height + 2 * MKBadgeFrameExtra);
    }
    CGFloat indW = (cfg.shape == MKShapeDot) ? cfg.dotSize : cfg.barWidth;
    CGFloat indH = (cfg.shape == MKShapeDot) ? cfg.dotSize : cfg.barHeight;
    // v2.0.66.133: 侧边竖条 —— 与角标同源(MKBadgeBaseView 几何), 取【侧沿】。
    //   长 = 图标高 × sideLengthRatio; 粗 = sideThickness; 距侧沿 = sideGap;
    //   左右由全局 sidePosition(NO=右 / YES=左)。直填矩形, 同样不加 MKBadgeFrameExtra 扩边。
    if (mode == MKLocationSide) {
        UIView *sbase = MKBadgeBaseView((UIView *)iv);
        CGRect sr;
        if (sbase) {
            sr = [overlay convertRect:sbase.bounds fromView:sbase];
        } else {
            CGFloat side = MIN(iv.bounds.size.width, iv.bounds.size.height);
            sr = [overlay convertRect:CGRectMake(0, 0, side, side) fromView:(UIView *)iv];
        }
        if (CGRectIsEmpty(sr)) return CGRectZero;
        CGFloat sl = sr.size.height * cfg.sideLengthRatio;   // 竖条长按图标【高】缩放
        CGFloat st = cfg.sideThickness;                       // 粗(竖条宽)
        CGFloat sx = cfg.sidePosition ? (CGRectGetMinX(sr) - cfg.sideGap - st)  // 左
                                      : (CGRectGetMaxX(sr) + cfg.sideGap);       // 右
        return CGRectMake(sx, CGRectGetMidY(sr) - sl/2.0f, st, sl);
    }
    UIView *label = MKGetCachedLabel(iv);
    CGRect r;
    if (label && label.superview) {
        r = [label.superview convertRect:label.frame toView:overlay];
    } else {
        r = [overlay convertRect:iv.bounds fromView:iv];
        r = CGRectMake(CGRectGetMidX(r) - 20.0f, CGRectGetMaxY(r) + 2.0f, 40.0f, 14.0f);
    }
    return CGRectMake(CGRectGetMidX(r) - indW/2.0f, CGRectGetMidY(r) - indH/2.0f, indW, indH);
}
static void MKRepositionIndicator(NSString *bid, SBIconView *iv, MKConfig *cfg) {
    if (!bid || !iv || !cfg) return;
    UIView *ind = MKFindIndicatorForIcon(bid, (UIView *)iv);
    if (!ind) return;
    UIView *container = MKContainerForIconView((UIView *)iv);
    UIView *overlay = MKOverlayForContainer(container);
    if (!overlay) return;
    MKCacheGeoForBid(bid, iv, overlay, cfg, YES);   // v2.0.66.103: 每次重定位都刷新几何缓存(图标可见时)
    CGRect f = MKIndicatorFrameInOverlay(iv, overlay, cfg);
    if (!CGRectIsEmpty(f)) {
        ind.frame = f; ind.hidden = NO;
        // v2.0.66.128: frame 与 mkLocationMode 必须【成对】写入 —— 本函数用 live 模式算新几何,
        //   若不同步模式, 指示器就是「新几何 + 旧绘制代码」: 替换分支 CGContextFillEllipseInRect
        //   会把整个 frame 填满 → 90x90 的角标几何被画成巨型实心圆(用户实机截图)。
        //   成对写入后本函数恒「帧与模式同源」, 迁移/缓存是否覆盖本指示器都不再影响观感。
        //   仅在模式真变了才 applyConfig(改 alpha + setNeedsDisplay), 避免每帧重绘 churn。
        MKIndicatorDotView *ndot = (MKIndicatorDotView *)ind;
        MKLocationMode nmode = MKLocationModeForIconView((UIView *)iv);
        if (ndot.mkLocationMode != nmode) { ndot.mkLocationMode = nmode; [ndot applyConfig]; }
    }
}

// v2.0.66.103: 几何缓存写入 —— 在图标可见(必经 MKUpdate / MKRepositionIndicator)时, 把「overlay 坐标系下的图标几何」落库。
//   图标位置在页内固定, 不随滚动/卸载变化 → 缓存值对离屏页永久有效, 切模式时可原地重画。
static void MKCacheGeoForBid(NSString *bid, SBIconView *iv, UIView *overlay, MKConfig *cfg, BOOL persist) {
    if (!bid || !iv || !overlay || !cfg) return;
    // v2.0.66.160: 按实例键落库(Dock 实例 "<bid>#dock" / 主屏/文件夹 bid) —— 同 bid 两实例几何、
    //   分区、模式缓存必须各存一份, 否则迁移/离屏重画会用另一实例的几何与模式(混搭下直接错模式)。
    NSString *mkGeoKey = MKIndicatorKeyForIconView(bid, (UIView *)iv);
    if (!sBidToMode) sBidToMode = [NSMutableDictionary dictionary];
    sBidToMode[mkGeoKey] = @(MKLocationModeForIconView((UIView *)iv)); // v2.0.66.121: 离屏几何缓存同时记分区模式
    if (!sBidToSection) sBidToSection = [NSMutableDictionary dictionary];
    sBidToSection[mkGeoKey] = @(MKSectionForIconView((UIView *)iv));   // v2.0.66.127: 记分区(稳定), 供切模式时按新子键重算模式
    // 角标: base 视图在 overlay 坐标系下的矩形(预扩 MKBadgeFrameExtra 之前) + rc
    UIView *base = MKBadgeBaseView((UIView *)iv);
    CGRect r;
    if (base) r = [overlay convertRect:base.bounds fromView:base];
    else { CGFloat side = MIN(iv.bounds.size.width, iv.bounds.size.height); r = [overlay convertRect:CGRectMake(0,0,side,side) fromView:(UIView *)iv]; }
    if (!CGRectIsEmpty(r)) {
        if (!sBidToBadgeR) sBidToBadgeR = [NSMutableDictionary dictionary];
        sBidToBadgeR[mkGeoKey] = [NSValue valueWithCGRect:r];
        CGFloat rc = MKIconCornerRadius((UIView *)iv);
        if (!sBidToBadgeRC) sBidToBadgeRC = [NSMutableDictionary dictionary];
        sBidToBadgeRC[mkGeoKey] = @(rc);
    }
    // 替换: label 矩形(无 label 时用 iv.bounds 派生, 与 MKIndicatorFrameInOverlay 同逻辑)
    UIView *label = MKGetCachedLabel(iv);
    CGRect rr;
    if (label && label.superview) rr = [label.superview convertRect:label.frame toView:overlay];
    else { rr = [overlay convertRect:iv.bounds fromView:iv]; rr = CGRectMake(CGRectGetMidX(rr)-20.0f, CGRectGetMaxY(rr)+2.0f, 40.0f, 14.0f); }
    if (!CGRectIsEmpty(rr)) {
        if (!sBidToReplaceR) sBidToReplaceR = [NSMutableDictionary dictionary];
        sBidToReplaceR[mkGeoKey] = [NSValue valueWithCGRect:rr];
    }
    // v2.0.66.130: persist=NO 时只写内存缓存、不调度落盘 —— 供文件夹指示器(__folder__%p 指针键)使用:
    //   指针键跨 respring 会变, 落盘后指针复用会撞库(旧模式/旧几何套到新文件夹上)。文件夹图标位置
    //   在会话内稳定, 内存缓存已足够支撑切模式时的原地迁移; 跨 respring 由首次 MKUpdate 重新落库。
    if (persist) MKScheduleGeoCacheSave();   // v2.0.66.107: 去抖落盘(跨 respring 保留几何缓存)
}
// v2.0.66.103: 离屏图标(反查失败)用缓存几何原地重画, 不删。overlay 即指示器当前 superview(坐标一致)。
static CGRect MKIndicatorFrameFromCache(NSString *bid, UIView *overlay, MKConfig *cfg) {
    if (!bid || !overlay || !cfg) return CGRectZero;
    MKLocationMode mode = MKLocationModeForBid(bid); // v2.0.66.121: 离屏分支按缓存的分区模式
    if (mode == MKLocationBadge) {
        NSValue *v = sBidToBadgeR ? sBidToBadgeR[bid] : nil;
        if (!v) return CGRectZero;
        CGRect r = v.CGRectValue;
        return CGRectMake(r.origin.x - MKBadgeFrameExtra, r.origin.y - MKBadgeFrameExtra,
                          r.size.width + 2*MKBadgeFrameExtra, r.size.height + 2*MKBadgeFrameExtra);
    }
    // v2.0.66.134: 🔴 侧边竖条(离屏页) —— .133 漏了本分支, Side 模式 fall-through 到下方
    //   Replace 分支, 用 name label 矩形(sBidToReplaceR)算 frame ⇒ 竖条画到名字区而非图标侧沿
    //   (用户实机「混搭切竖条位置错误」), 且离屏页只能等翻到那页 live 纠正 ⇒ 切换不及时。
    //   修法: 与 live 的 MKIndicatorFrameInOverlay(L749)逐字同构, 复用同一份 sBidToBadgeR 缓存。
    if (mode == MKLocationSide) {
        NSValue *sv = sBidToBadgeR ? sBidToBadgeR[bid] : nil;
        if (!sv) return CGRectZero;
        CGRect sr = sv.CGRectValue;
        CGFloat sl = sr.size.height * cfg.sideLengthRatio;
        CGFloat st = cfg.sideThickness;
        CGFloat sx = cfg.sidePosition ? (CGRectGetMinX(sr) - cfg.sideGap - st)
                                      : (CGRectGetMaxX(sr) + cfg.sideGap);
        return CGRectMake(sx, CGRectGetMidY(sr) - sl/2.0f, st, sl);
    }
    NSValue *v = sBidToReplaceR ? sBidToReplaceR[bid] : nil;
    if (!v) return CGRectZero;
    CGRect r = v.CGRectValue;
    CGFloat indW = (cfg.shape == MKShapeDot) ? cfg.dotSize : cfg.barWidth;
    CGFloat indH = (cfg.shape == MKShapeDot) ? cfg.dotSize : cfg.barHeight;
    return CGRectMake(CGRectGetMidX(r) - indW/2.0f, CGRectGetMidY(r) - indH/2.0f, indW, indH);
}
static CGFloat MKIconCornerRadiusFromCache(NSString *bid) {
    NSNumber *n = sBidToBadgeRC ? sBidToBadgeRC[bid] : nil;
    return n ? [n floatValue] : 0.0f;
}

// ────────────────────────────────────────────────────────────────────
// v2.0.66.107: 几何缓存落盘(跨 respring 保留)
// ────────────────────────────────────────────────────────────────────
// 原缓存只存内存, respring 即丢 → 重启后【第一次】切模式是冷缓存最差情况:
// 没翻过的页既无缓存又无 live iv → MKMigrateIndicatorsInPlace 只能 continue 跳过,
// 保持旧样式直到用户翻到那页(「部分 App/文件夹更新慢」最可能的真身)。落盘后重启即热。
//
// 安全性(两条保证, 故零错配风险):
//  ① MKUpdate(L3713 附近) / MKRepositionIndicator 每次图标可见都用 live iv 覆写缓存,
//     所以即使用户挪动/增删过图标, 过期条目也会在该图标下次可见时被自动纠正;
//     缓存只在【没有 live iv】时才被 MKMigrateIndicatorsInPlace 采用。
//  ② 落盘同时记屏幕尺寸, 读回时尺寸不符(转屏/换机 → 图标网格已变)整份丢弃 ——
//     宁可退回冷启动, 也绝不让旧坐标把指示器放到错位置。
static NSString * const kRDIGeoCachePath = @"/var/mobile/Documents/rdi_geocache.plist";
static BOOL sGeoSaveScheduled = NO;

// 🔴 NSValue(CGRect) 不是 plist 类型 —— 直接 writeToFile: 会【静默失败】返回 NO。
//    故统一用 NSStringFromCGRect / CGRectFromString 转成 NSString 存取。
static NSDictionary *MKRectDictToStrings(NSDictionary *src) {
    NSMutableDictionary *out = [NSMutableDictionary dictionaryWithCapacity:src.count];
    for (id k in src) {
        id v = [src objectForKey:k];
        if ([k isKindOfClass:[NSString class]] && [v isKindOfClass:[NSValue class]]) {
            [out setObject:NSStringFromCGRect([(NSValue *)v CGRectValue]) forKey:(NSString *)k];
        }
    }
    return out;
}
static NSMutableDictionary *MKRectDictFromStrings(NSDictionary *src) {
    NSMutableDictionary *out = [NSMutableDictionary dictionaryWithCapacity:src.count];
    for (id k in src) {
        id v = [src objectForKey:k];
        if ([k isKindOfClass:[NSString class]] && [v isKindOfClass:[NSString class]]) {
            CGRect r = CGRectFromString((NSString *)v);
            if (!CGRectIsNull(r)) [out setObject:[NSValue valueWithCGRect:r] forKey:(NSString *)k];
        }
    }
    return out;
}
static void MKSaveGeoCache(void) {
    if (!sBidToBadgeR && !sBidToReplaceR) return;
    NSMutableDictionary *root = [NSMutableDictionary dictionary];
    if (sBidToBadgeR.count)   [root setObject:MKRectDictToStrings(sBidToBadgeR)   forKey:@"badgeR"];
    if (sBidToBadgeRC.count)  [root setObject:[sBidToBadgeRC copy]                forKey:@"badgeRC"];   // .144: 拷贝, 后台写盘防并发修改
    if (sBidToReplaceR.count) [root setObject:MKRectDictToStrings(sBidToReplaceR) forKey:@"replaceR"];
    CGSize sz = [UIScreen mainScreen].bounds.size;
    [root setObject:@(sz.width)  forKey:@"screenW"];
    [root setObject:@(sz.height) forKey:@"screenH"];
    // v2.0.66.144 (perf): 内容没变就不写; 写盘挪到后台串行队列(主线程只做快照, 不再阻塞 SpringBoard)。
    static NSDictionary *sLastGeoSaved = nil;
    if (sLastGeoSaved && [sLastGeoSaved isEqualToDictionary:root]) return;
    NSDictionary *snap = [root copy];
    sLastGeoSaved = snap;
    static dispatch_queue_t sGeoIOQ = NULL;
    if (!sGeoIOQ) sGeoIOQ = dispatch_queue_create("com.mk.rdi.geoio", DISPATCH_QUEUE_SERIAL);
    dispatch_async(sGeoIOQ, ^{ @try { [snap writeToFile:kRDIGeoCachePath atomically:YES]; } @catch (NSException *e) {} });
}
// 去抖: 连续滚动/布局期间只在安静 3s 后落一次盘, 避免频繁写文件拖慢 SpringBoard
static void MKScheduleGeoCacheSave(void) {
    if (sGeoSaveScheduled) return;
    sGeoSaveScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        sGeoSaveScheduled = NO;
        MKSaveGeoCache();
    });
}
static void MKLoadGeoCache(void) {
    NSDictionary *root = [NSDictionary dictionaryWithContentsOfFile:kRDIGeoCachePath];
    if (![root isKindOfClass:[NSDictionary class]]) return;
    CGSize sz = [UIScreen mainScreen].bounds.size;
    CGFloat w = [[root objectForKey:@"screenW"] floatValue];
    CGFloat h = [[root objectForKey:@"screenH"] floatValue];
    // 屏幕尺寸不符 → 图标网格已变, 整份作废(见上方安全性 ②)
    if (w <= 0 || h <= 0 || fabs(w - sz.width) > 0.5f || fabs(h - sz.height) > 0.5f) return;
    NSDictionary *br = [root objectForKey:@"badgeR"];
    NSDictionary *bc = [root objectForKey:@"badgeRC"];
    NSDictionary *rr = [root objectForKey:@"replaceR"];
    if ([br isKindOfClass:[NSDictionary class]] && br.count) sBidToBadgeR   = MKRectDictFromStrings(br);
    if ([bc isKindOfClass:[NSDictionary class]] && bc.count) sBidToBadgeRC  = [bc mutableCopy];
    if ([rr isKindOfClass:[NSDictionary class]] && rr.count) sBidToReplaceR = MKRectDictFromStrings(rr);
}

// v1.6.75: 前向声明（MKFolderChosenBid 依赖，定义在文件后部）
static NSString *MKGetCachedBid(SBIconView *iv);
// v1.6.76: 文件夹【图标】功能前向声明
static BOOL       MKIsFolderIcon(SBIconView *iv);                              // 检测文件夹图标
static NSArray<NSString*> *MKContainedRunningBids(SBIconView *fiv);          // 取文件夹内后台运行 App
static NSString *MKFolderChosenBid(NSArray<NSString*> *bids); // 选代表 App（固定=位置靠前活跃）
static void      MKRefreshFolderIcons(void);                              // 刷新所有文件夹图标
static NSInteger  MKUpdateFolderIconsUnder(UIView *view, Class ivCls);        // 递归找文件夹图标

// v1.6.75: 读取 App 角标数（消息数量近似）。
// v1.6.76: 文件夹【图标】（桌面/Dock 上、未打开）显示 1 个圆点。
// 里面 ≥1 个后台运行 App 时，圆点颜色按「代表 App」主色（auto 模式）；固定色模式用全局固定色。
// 形状/尺寸走全局 cfg（与里面 App 的圆点自动同步）。
// 入参 bids = 文件夹内后台运行 App 的 bid 数组（已由 MKContainedRunningBids 按视觉顺序排好）。
// 代表 App 固定为「位置靠前活跃」：bids 已按屏幕视觉顺序排序，取第一个即用户看到的最前运行 App。
// v2.0.24: 移除 folderIndicatorMode 二选一设置，行为固定为位置靠前（原 mode 0）。「来信息最新」分支删除。
static NSString *MKFolderChosenBid(NSArray<NSString*> *bids) {
    if (!bids || bids.count == 0) return nil;
    return bids.firstObject; // 位置靠前活跃 = 视觉序第一个
}

// v1.6.81: 按文件夹内图标的视觉顺序对 running bids 排序，确保 folderIndicatorMode=0 的
// 「排序靠前」真正对应用户在屏幕上看到的顺序，而不是内部模型/添加顺序。
static void MKSortRunningBidsByVisualOrder(id folder, NSMutableArray<NSString*> *out) {
    if (!folder || !out || out.count < 2) return;
    NSNumber *key = @((NSUInteger)folder);
    NSArray<NSString*> *visual = sFolderVisualOrder[key];
    if (!visual || visual.count == 0) return;
    NSMutableDictionary<NSString*, NSNumber*> *rank = [NSMutableDictionary dictionary];
    for (NSInteger i = 0; i < (NSInteger)visual.count; i++) rank[visual[i]] = @(i);
    [out sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSInteger ra = [rank objectForKey:a] ? [rank[a] integerValue] : NSIntegerMax;
        NSInteger rb = [rank objectForKey:b] ? [rank[b] integerValue] : NSIntegerMax;
        if (ra < rb) return NSOrderedAscending;
        if (ra > rb) return NSOrderedDescending;
        return NSOrderedSame;
    }];
}

// v1.6.76: 递归收集文件夹（含嵌套）内「后台运行中」App 的 bid（写入 out）。
// 全程 @try + performSelector + NSClassFromString 防御私有 API（避免 -Werror/崩溃）。
static void MKCollectRunningFromFolder(id folder, NSMutableArray<NSString*> *out) {
    if (!folder || !out) return;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    Class appCls = NSClassFromString(@"SBApplicationIcon");
    if (!appCls) appCls = NSClassFromString(@"SBLeafIcon");
    Class fCls = NSClassFromString(@"SBFolderIcon");
    if (!fCls) fCls = NSClassFromString(@"SBIconFolderIcon");
    NSArray *icons = nil;
    if ([folder respondsToSelector:NSSelectorFromString(@"allIcons")])
        icons = [folder performSelector:NSSelectorFromString(@"allIcons")];
    if (!icons && [folder respondsToSelector:NSSelectorFromString(@"displayedIcons")])
        icons = [folder performSelector:NSSelectorFromString(@"displayedIcons")];
    if (!icons && [folder respondsToSelector:NSSelectorFromString(@"iconModel")]) {
        id model = [folder performSelector:NSSelectorFromString(@"iconModel")];
        if ([model respondsToSelector:NSSelectorFromString(@"allIcons")])
            icons = [model performSelector:NSSelectorFromString(@"allIcons")];
        else if ([model respondsToSelector:NSSelectorFromString(@"displayedIcons")])
            icons = [model performSelector:NSSelectorFromString(@"displayedIcons")];
    }
    if (!icons && [folder respondsToSelector:NSSelectorFromString(@"lists")]) {
        NSArray *lists = [folder performSelector:NSSelectorFromString(@"lists")];
        NSMutableArray *acc = [NSMutableArray array];
        for (id lst in lists) {
            if ([lst respondsToSelector:NSSelectorFromString(@"icons")])
                [acc addObjectsFromArray:[lst performSelector:NSSelectorFromString(@"icons")]];
        }
        if (acc.count) icons = acc;
    }
    
    if (!icons) return;
    for (id sub in icons) {
        if (appCls && [sub isKindOfClass:appCls]) {
            NSString *b = nil;
            if ([sub respondsToSelector:NSSelectorFromString(@"applicationBundleID")])
                b = [sub performSelector:NSSelectorFromString(@"applicationBundleID")];
            else if ([sub respondsToSelector:NSSelectorFromString(@"applicationBundleIdentifier")])
                b = [sub performSelector:NSSelectorFromString(@"applicationBundleIdentifier")];
            BOOL run = [b isKindOfClass:[NSString class]] && b.length && MKIsAppRunning(b);
            BOOL fg = run && MKIsForeground(b);
            
            if (run && !fg) [out addObject:b];
        } else if (fCls && [sub isKindOfClass:fCls]) {
            id sf = nil; // 嵌套文件夹：递归
            if ([sub respondsToSelector:NSSelectorFromString(@"folder")])
                sf = [sub performSelector:NSSelectorFromString(@"folder")];
            MKCollectRunningFromFolder(sf, out);
        }
    }
#pragma clang diagnostic pop
}

// v1.6.76: 取文件夹图标里「后台运行中」的 App 的 bid 数组（递归含嵌套文件夹）。
// 用关联对象 + 代际(sFolderContentGen) 做缓存：App 运行态变化时代际 +1，缓存自动失效。
static NSArray<NSString*> *MKContainedRunningBids(SBIconView *fiv) {
    if (!fiv) return @[];
    NSArray *cached = objc_getAssociatedObject(fiv, &kMKFIconBidsKey);
    NSNumber *cachedGen = objc_getAssociatedObject(fiv, &kMKFIconGenKey);
    if (cached && cachedGen && [cachedGen unsignedIntegerValue] == sFolderContentGen) {
        return cached;
    }
    NSMutableArray *out = [NSMutableArray array];
    id folder = nil;
    @try {
        id icon = [fiv icon];
        if (!icon) return @[];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        if ([icon respondsToSelector:NSSelectorFromString(@"folder")])
            folder = [icon performSelector:NSSelectorFromString(@"folder")];
#pragma clang diagnostic pop
        if (!folder) return @[];
        MKCollectRunningFromFolder(folder, out);
    } @catch (NSException *e) {
        return out; // 部分结果兜底
    }
    // v1.6.81: 按视觉顺序重排，让 folder 图标指示器颜色真正跟随用户排序
    MKSortRunningBidsByVisualOrder(folder, out);
    objc_setAssociatedObject(fiv, &kMKFIconBidsKey, out, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(fiv, &kMKFIconGenKey, @(sFolderContentGen), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return out;
}

// v1.6.64: 原 MKIndicatorFrameInSelf（窗口坐标系）已由 MKIndicatorFrameInOverlay（overlay 坐标系，
// 额外吃掉 transform/滚动偏移）取代；此处不再需要，删除旧定义以免 -Werror 报 unused。

// 前向声明（MKFindLabelView 定义在后面，但 MKGetCachedLabel 需要调用它）
static UIView *MKFindLabelView(SBIconView *iconView);
// 前向声明（取色 miss 重试时需要调用）
static void MKRefreshIconForBundleID(NSString *bid);
// 前向声明（滚动守卫刷新需要）
static void MKRefreshSubviews(UIView *containerView);
// v2.0.66.32: 解锁复原统一入口 —— 解锁信号即刻 un-hide(原生携带), 圆点随原生锁屏揭开
// 与主屏一同揭示, 与桌面解锁动画统一。替代原先三处立即硬显示的"第二波"延迟淡入。
// 用 sUnlockToken 防重入/过期（期间重锁或又来更新的解锁即失效）。
static void MKUnlockRestore(void);
// v1.6.69: 锁屏/解锁通知回调 —— 锁屏隐藏所有指示器，解锁动画结束后再复位，避免解锁动画透出指示器圆点。
// v1.6.75: 锁屏后排一个 ~1.0s 兜底定时器，解锁后可靠复原所有指示器。
// 本设备 UIApplicationDidBecomeActive / lockstate 解锁通知未必派发，仅靠 MKUpdate 时间闸门
// 又依赖"解锁后有布局事件"；定时器不依赖任何通知/布局，锁屏满 1.0s 即复原。
// 1.0s > 解锁动画(~0.5s)，故不会在动画途中闪现；仍锁屏时复原发生在锁屏遮罩之下，
// 解锁后干净呈现，无透出。每次锁屏都重建并取消上一轮，避免重锁时旧定时器误触发。
static void MKScheduleUnlock(void) {
    if (sUnlockTimer) { dispatch_source_cancel(sUnlockTimer); sUnlockTimer = NULL; }
    sUnlockTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (!sUnlockTimer) return;
    dispatch_source_set_timer(sUnlockTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
        DISPATCH_TIME_FOREVER, 0);
    dispatch_source_set_event_handler(sUnlockTimer, ^{
        @try {
            if (sUnlockTimer) { dispatch_source_cancel(sUnlockTimer); sUnlockTimer = NULL; }
            if (!sLocked) return;
            NSTimeInterval now = [NSDate date].timeIntervalSince1970;
            if (now - sLockAt < 0.7) return;  // 又有更新的锁屏，等下一轮
            sLocked = NO;
            // v2.0.66.32: 本机解锁 100% 走此 1.0s 兜底路径(lockstate "0" 通知不派发)。
            // 此处仅作"确保 un-hide"的安全网: 若 DidBecomeActive 等解锁信号未达, 此处兜底揭示。
            // 不再做独立淡入(圆点统一由原生解锁动画携带揭示); sUnlockFading 抑制其后逐帧淡入(防重抖)。
            MKUnlockRevealOverlays();   // v2.0.66.32: 即时 un-hide(原生携带) 替代延迟淡入
            MKRefreshAllIcons();
            
        } @catch (NSException *e) {
            RDLog(@"UNLOCK(timer) EXCEPTION: %@", e.reason);
        }
    });
    dispatch_resume(sUnlockTimer);
}

static void MKLockStateCallback(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    @try {
        NSString *n   = (__bridge NSString *)name;
        NSString *obj = (__bridge NSString *)object;
        BOOL lockNow = NO;
        if ([n isEqualToString:@"com.apple.springboard.lockcomplete"]) {
            lockNow = YES;
        } else if ([n isEqualToString:@"com.apple.springboard.lockstate"]) {
            // v1.6.75: lockstate 对象 "0" 即解锁 —— 若本设备派发，立即精确复原（无延迟/无闪现）
            if ([obj isEqualToString:@"0"]) {
                if (sUnlockTimer) { dispatch_source_cancel(sUnlockTimer); sUnlockTimer = NULL; }
                sLocked = NO;
                MKUnlockRestore();  // v2.0.1: 延迟淡入，不在解锁动画进行中硬显示
                
                return;
            }
            lockNow = [obj isEqualToString:@"1"];
        }
        // v1.6.70: 只在"锁屏"时隐藏所有指示器并记录锁屏时刻。
        // 解锁后的"复位显示"不再依赖 lockstate 解锁通知（某些 roothide/16.x 环境
        // 该通知不送达或对象语义不符，导致解锁后指示器长时间空白、需滑动才出现）。
        // 改为由 MKUpdate 的"时间闸门"自动复位：sLocked=YES 后超过 0.7s
        // （解锁动画 ~0.5s 已结束）的下一次布局即正常显示，无需特定解锁通知。
        if (lockNow) {
            sLocked = YES;
            sLockAt = [NSDate date].timeIntervalSince1970;
            MKSetAllIndicatorsHidden(YES);
            MKScheduleUnlock();  // v1.6.75: 排兜底复原定时器
            
        }
        // 解锁不再在此处理：交由 MKUpdate 时间闸门 + 兜底定时器自动复位（见 sLocked 守卫）。
    } @catch (NSException *e) {
        RDLog(@"LOCK observer exception: %@", e.reason);
    }
}
// 前向声明（setContentOffset: 钩子调用，定义在 sInitDone 之后）
static void MKMarkScrolling(UIView *scrollView);
// 前向声明（v1.6.31: SBIconView 类静态化，定义在文件后部，但前部遍历循环已调用）
static Class MKSBIconViewClass(void);
// 前向声明（beta 点类判定，定义于文件后部 ~L776；MKGetCachedBid 回收清理处需调用）
static BOOL MKBetaClass(UIView *v);

// 缓存 bundleID（避免每次 layoutSubviews 都调 applicationBundleID）
// v1.5.4: 检测 icon 变化（SBIconView 回收复用）+ 过滤文件夹图标
static NSString *MKGetCachedBid(SBIconView *iv) {
    id icon = [iv icon];
    if (!icon) return nil;

// 检测图标是否变了（SBIconView 回收复用：同一个 view 可能从 App A 变成文件夹）
    id cachedIcon = objc_getAssociatedObject(iv, &kMKIconKey);
    if (cachedIcon && cachedIcon != icon) {
        // icon 变了 → 清除所有缓存 + 移除旧指示器
        // v1.6.60: 同步清掉注册表里这个视图的旧 bid 条目（避免回收复用后旧 bid 仍指向它）
        NSString *oldBid = objc_getAssociatedObject(iv, &kMKBidKey);
        // v2.0.66.160: 只清仍指向本视图的条目 —— 注册表现在可能已指向同 bid 的另一分区实例(Dock/主屏)。
        if (oldBid && sBidToIconView && [sBidToIconView objectForKey:oldBid] == iv) [sBidToIconView removeObjectForKey:oldBid];
        // v1.6.99: 回收复用时清掉旧 label 自身残留的 kMKLabelBidKey 关联。
        // 否则 label 视图对象跨 icon 复用会保留上一个运行中 App 的 bid，导致后续
        // 该 view 显示非运行中 App 时，setHidden: 被 hook 误判成「旧 App 仍需藏名」
        // → 新 App 名称被错杀、滑屏时随机消失（用户报告的「名称随机不见一会」）。
        UIView *oldLabel = objc_getAssociatedObject(iv, &kMKLabelKey);
        if (oldLabel) {
            MKAssocLabelBid(oldLabel, nil);
            // v2.0.3: 回收复用时顺手清掉 label→iv 直接指针关联，避免跨 icon 复用残留旧 iv
            MKSetLabelOwnerIV(oldLabel, nil);
        }
        objc_setAssociatedObject(iv, &kMKBidKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(iv, &kMKLabelKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        // v1.6.64: 不再在此移除指示器——指示器按 bid 索引、挂在稳定的 overlay 层，
        // 图标被回收复用时不随 SBIconView 消失/乱飞；仅在 App 退出/前台/文件夹时才由 MKUpdate 移除。
        // v2.0.66.2: 回收复用清掉残留 iOS 原生 beta 小黄点(SBIconBetaLabelAccessoryView，
        // 名称 label 的兄弟节点直挂 SBIconView)。旧 App 是 beta 时该点被留下(本意保黄点)，
        // icon 换成非 beta App 后 iOS 不自动清 → 残留在普通 App 名称旁("到处出现/捉迷藏"，用户 rd_log135 实锤)。
        // 仅在【换图标(本分支)】时清：iOS 会在布局时按新 App 是否真 beta 自行决定要不要重建该点，
        // 故无条件清旧点不会误删真 beta App 的黄点(它会被 iOS 重建)；只清掉残留的"上一任"点。
        for (UIView *sv in [iv.subviews copy]) {
            if (MKBetaClass(sv)) [sv removeFromSuperview];
        }
    }
    objc_setAssociatedObject(iv, &kMKIconKey, icon, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    // v1.6.0: 过滤文件夹图标 — 精确匹配，不误杀文件夹内App
    // 旧版 containsString:@"Folder" 可能误杀类名含 Folder 的App图标
    // 只过滤 SBFolderIcon（文件夹本身的复合图标），不过滤文件夹内的App图标
    // v1.6.31: 常量类静态化 —— 避免每个图标每次 layoutSubviews 都跑
    // NSStringFromClass + 2×NSClassFromString + 2×字符串比较（纯边角料、行为不变）
    // v2.0.31: 同类「类名含 Label」判定（布局 BFS L3039 / 快照探针 L3166）已统一改用
    // class_getName()+strstr 零分配，对齐 MKIsFolderIcon(L263) 的写法
    static Class sFolderIconClass = Nil;
    static Class sIconFolderIconClass = Nil;
    static dispatch_once_t sFolderClsOnce;
    dispatch_once(&sFolderClsOnce, ^{
        sFolderIconClass     = NSClassFromString(@"SBFolderIcon");
        sIconFolderIconClass = NSClassFromString(@"SBIconFolderIcon");
    });
    if ((sFolderIconClass     && [icon isKindOfClass:sFolderIconClass]) ||
        (sIconFolderIconClass && [icon isKindOfClass:sIconFolderIconClass])) {
        return nil;
    }

    // v2.0.66.136: 负一屏/主屏小组件(SBWidgetIcon 等)不是 App 图标 → 不参与藏名/指示器。
    //   旧版它们能经 applicationBundleID 拿到宿主 App 的 bid → 走完整 MKUpdate → 替换模式
    //   无条件 hidden=NO 把 widget(或回收残留)上藏着的名字翻出来 = 负一屏随机冒 App 名。
    {
        static SEL sIsWidgetSel = NULL;
        if (!sIsWidgetSel) sIsWidgetSel = NSSelectorFromString(@"isWidgetIcon");
        if ([icon respondsToSelector:sIsWidgetSel] &&
            ((BOOL(*)(id,SEL))objc_msgSend)(icon, sIsWidgetSel)) return nil;
        if (strstr(class_getName([icon class]), "Widget") != NULL) return nil;
    }
    NSString *bid = objc_getAssociatedObject(iv, &kMKBidKey);
    if (bid) return bid;
    if ([icon respondsToSelector:@selector(applicationBundleID)]) {
        bid = [icon applicationBundleID];
        if (bid) objc_setAssociatedObject(iv, &kMKBidKey, bid, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return bid;
}

// 缓存名字标签视图（避免每次 layoutSubviews 都跑 MKFindLabelView 4 重策略）
//
// v2.0.66.47 【结构性改造：把被丢弃的案发对象带出来】
// ─────────────────────────────────────────────────────────────────────
// 本函数在 owner ≠ 当前 iv 时返回 nil。而「owner ≠ 当前 iv」正是【串名的定义本身】。
// 于是形成一个逆向门控：
//     不串名 → 拿得到 label → 上层 dock 防线正常跑；
//     真串名 → label 被丢弃 → 上层三层防线(.31 祖先链 / .38 物理坐标 / .46 二合一)
//               全部挂在这一个取数点上，一个 nil 让它们【同时静默失效】。
// 逐版本核查证实：本函数内 `label = nil` 恒为 2 处，从 .31 出生第一天起未变过
// (.31/.37/.38/.40/.43/.45/.46 全部 =2)，八个版本一直在扩大「什么算 dock」，
// 从没人碰过「拿不到 label 就返回」这一条 —— 这就是 dock 串名 8 战 0 胜的机械原因。
//
// 改造方式：新增 out 参数把「本该被丢弃的那个 label」交给调用方，供 dock 侧做
// default-deny 处置（见 MKDockStrayHide）。签名保持不变的 MKGetCachedLabel 作为
// 薄包装保留，33 个既有调用点【一行不动】，行为完全等价，零回归面。
static UIView *MKGetCachedLabelEx(SBIconView *iv, UIView **outForeign) {
    if (outForeign) *outForeign = nil;
    UIView *label = objc_getAssociatedObject(iv, &kMKLabelKey);
    if (label && label.superview) {
        // v2.0.35: 所有权校验 —— 仅当 label 仍有效归属本 iv 才直接复用；
        // 若它已被「别的（活着的）iconView」占用，说明本 iv 被回收复用、旧 label
        // 残留串台（Dock 槽位 Safari 图标显示成抖音极速版即此），失效重找。
        // 注意：owner==nil（首次/回收后刚被 MKGetCachedBid 清掉 kMKLabelIconKey）属正常，不拒。
        UIView *owner = MKLabelOwnerIV(label);
        if (owner && owner != (id)iv) {
            objc_setAssociatedObject(iv, &kMKLabelKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (outForeign) *outForeign = label;   // v2.0.66.47: 带出案发对象（原地丢弃 → 上层永远看不见）
            label = nil;
        } else {
            return label;  // 仍然有效
        }
    }
    // 缓存失效 → 重新查找
    label = MKFindLabelView(iv);
    if (label) {
        // v2.0.35: 若找到的 label 已绑定到别的 iconView，说明它是邻位/回收残留，
        // 不缓存给本 iv（否则仍会串台），直接返回 nil 让调用方走 FALLBACK。
        // owner==nil 或 owner==iv 才是本 iv 的合法 label。
        UIView *owner = MKLabelOwnerIV(label);
        if (owner && owner != (id)iv) {
            if (outForeign) *outForeign = label;   // v2.0.66.47: 带出案发对象（此路更权威——策略1 走的是 SBIconView 系统 accessor，返回的就是本 iv 当下真正挂着的那张 label）
            label = nil;
        } else {
            objc_setAssociatedObject(iv, &kMKLabelKey, label, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            // v2.0.3: 同时给 label 挂「指向所属 SBIconView 的直接指针」（层级无关）。
            // 关文件夹缩回动画期间 iOS 会把内部 App 的 label 临时重父到动画层，
            // 使 MKLabelToBid 的 superview 层级查找全部失效 → 漏藏 → 名称闪现。
            // 直接指针随 label 对象自身走，重父/重建时仍可被 MKLabelToBid 取出，绕过层级解出 bid。
            MKSetLabelOwnerIV(label, iv);
            if (outForeign) *outForeign = nil;     // 已找到本 iv 的合法 label，前面那次陈旧缓存不再视为案发对象
        }
    }
    return label;
}

// 签名不变的薄包装：既有 33 个调用点全部继续走这里，行为与 .46 完全等价。
static UIView *MKGetCachedLabel(SBIconView *iv) {
    return MKGetCachedLabelEx(iv, NULL);
}

// v2.0.30: beta（TestFlight）小黄点保护 —— 运行中 App 藏名时不再连带藏掉小黄点。
// 真因（rd_log(72) 铁证）：小黄点是「名称 label」子树的深层后代；核心藏名把整张 label
// 设 hidden=YES，于是小黄点被连带藏掉。
// 做法（稳定）：
//   运行中 —— 仅当小黄点「仍在 label 内」时把它脱离挂到 SBIconView（脱离后跳过 → 不每帧抖动）；
//               脱离前先清掉 iconView 上我们此前脱离的孤儿点，保证同一时刻最多 1 个。
//   退出/恢复 —— 只移除我们脱离到 iconView 的小黄点，由系统自身在原 label 重建自己的点（原生恢复，稳定）。
// 完全不碰藏名不变量 / 源级 setHidden:/setAlpha: hook。
// v2.0.35: 排除「最近更新」蓝点(SBIconRecentlyUpdatedLabelAccessoryView) —— 其类名含
// "Accessory"，原宽匹配会误判成 TestFlight 小黄点（rd_log(77) 铁证：3 条
// BETA-RESTORE-VIS bid=(null) cls=SBIconRecentlyUpdatedLabelAccessoryView）。
// 真·小黄点无论子版本叫什么（只要含 Accessory/Beta）仍被命中，不回归 v2.0.30。
// v2.0.49: 零分配版 —— 用 class_getName()+strstr 替代 NSStringFromClass+rangeOfString，
// 避免「每帧 layout BFS 对子视图保 beta 点」场景下反复分配 NSString（原写法有性能退化）。
static BOOL MKBetaClass(UIView *v) {
    if (!v) return NO;
    const char *n = class_getName([v class]);
    if (strstr(n, "RecentlyUpdated")) return NO; // 排除最近更新蓝点（同含 "Accessory"）
    return strstr(n, "Accessory") || strstr(n, "Beta");
}
// v2.0.66.3: 隐藏路径专用匹配——只认真·beta 点(类名含 "Beta"), 排除最近更新蓝点。
// 比 MKBetaClass 的宽匹配("Accessory"||"Beta")更保守: 随名字藏 β点时绝不误藏
// 非 beta 的 accessory 视图(如下载中进度)。
static BOOL MKBetaHideClass(UIView *v) {
    if (!v) return NO;
    const char *n = class_getName([v class]);
    if (strstr(n, "RecentlyUpdated")) return NO;
    return strstr(n, "Beta");
}
// v2.0.66.140: 「保留小黄点」功能整体移除(开关 + 脱离/复显/对齐/全藏 machinery 共 ~200 行)。
//   该功能当初只为补替换模式「藏 label 把同区 β点一起带走」的副作用; 现在 β点就跟名字走:
//   App 运行(名字被指示器替换)时随名字一起藏, 退出时随名字一起还(MKRestoreExtraHidden)。
//   不再脱离视图、不再改坐标、不再碰未运行 App 的 β点 → 孤儿点/偏上/重影这一整类问题不复存在。
// v2.0.66.140: 退出/前台复原 —— 把 layoutSubviews 兜底藏掉的「缓存 label 之外」的视图(β点 / iOS 新建的
//   label)按所有权还回去。只在打过 kMKIvExtraHiddenKey 的图标上跑一次子树 BFS, 平时零开销。
static void MKRestoreLabelIfOurs(UIView *label);
static void MKRestoreExtraHidden(UIView *iconView) {
    if (!iconView || !objc_getAssociatedObject(iconView, &kMKIvExtraHiddenKey)) return;
    if (!iconView.window) return;   // 离窗判不出容器 → 保留标记, 回到窗口后再还
    objc_setAssociatedObject(iconView, &kMKIvExtraHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSMutableArray *st = [NSMutableArray arrayWithArray:iconView.subviews];
    while (st.count) {
        UIView *v = [st lastObject]; [st removeLastObject];
        if (MKLabelOwned(v)) MKRestoreLabelIfOurs(v);
        [st addObjectsFromArray:v.subviews];
    }
}

// ─── 状态去重：同一个 bundleID 的 (running, foreground) 没变就不刷新 ──
static NSMutableDictionary<NSString*, NSDictionary*> *sLastState = nil;
static BOOL MKStateDidChange(NSString *bid, BOOL running, BOOL foreground) {
    if (!sLastState) sLastState = [NSMutableDictionary dictionary];
    NSDictionary *prev = sLastState[bid];
    BOOL prevRun = prev ? [prev[@"r"] boolValue] : NO;
    BOOL prevFg = prev ? [prev[@"f"] boolValue] : NO;
    if (prevRun == running && prevFg == foreground) return NO;
    sLastState[bid] = @{@"r": @(running), @"f": @(foreground)};
    return YES;
}

// ─── 系统进程黑名单（无桌面图标的纯后台服务 + 少数越狱环境例外）──────
// 用户手动打开的系统App（设置、短信、天气、相机等）应该显示绿点
static NSArray *sBlacklist = nil;
static void MKInitBlacklist() {
    sBlacklist = @[
        // ── 无桌面图标的纯后台服务 ──
        @"com.apple.springboard",           // SpringBoard 自身
        @"com.apple.PosterBoard",           // 墙纸/锁屏管理（无桌面图标）
        @"com.apple.AccessibilityUIServer",  // 无障碍服务（无桌面图标）
        @"com.apple.Spotlight",             // Spotlight搜索（无桌面图标）
        @"com.apple.NanoUniverse.AegirProxyApp", // 后台代理
        @"com.apple.SleepLockScreen",       // 锁屏后台
        @"com.apple.GameCenterRemoteAlert", // GameCenter弹窗后台
        @"com.apple.CoreAuthUI",            // 认证UI后台
        // ── 越狱工具（v2.0.66.111: 仅保留下列 3 项）──
        // 已移出黑名单的 5 项 —— 均为「打开即用、用完即退」的前台工具类 App,
        // 不常驻后台 ⇒ MKIsAppRunning && !MKIsForeground(L4902) 不会长期成立 ⇒ 显示指示点无任何异常形态:
        //   wiki.qaq.trapp / wiki.qaq.TrollFools / com.opa334.Dopamine-roothide
        //   / org.coolstar.SileoStore / com.muirey03.cr4shedgui
        @"com.roothide.manager",             // roothide 环境管理器（行为随版本变，保留）
        @"com.tigisoftware.Filza",           // 文件管理器（可能保持后台活跃，保留）
        @"netdisk_iPhone.files_extension",   // 网盘扩展（非独立 App，无桌面图标）
    ];
}

// ★ v2.0.66.111: 移除两条子串通配 —— 只删列表条目是不生效的。
//   · containsString:@"qaq."     会兜住全部 wiki.qaq.* (trapp / TrollFools / 巨魔重签名 Filza)
//   · containsString:@"roothide" 会兜住 com.opa334.Dopamine-roothide
//   两条只要留一条, 上面删掉的条目就原样被拦回来。故一并去除, 只保留精确列表 + hasPrefix 判定。
//   副作用须知: 未列进表内的巨魔系 App（如 wiki.qaq.fila）也会随之恢复显示指示点。
static BOOL MKIsBlacklisted(NSString *bid) {
    if (!sBlacklist) MKInitBlacklist();
    for (NSString *b in sBlacklist) {
        if ([bid isEqualToString:b] || [bid hasPrefix:b]) return YES;
    }
    // 系统扩展 (.appex)
    if ([bid containsString:@"Extension"] || [bid containsString:@".appex"]) return YES;
    return NO;
}

// ─── 全局状态 ─────────────────────────────────────────────
static BOOL  sInitDone     = NO;

// v1.6.52: 滚动/翻页守卫 —— 滚动中不重定位/创建指示器，避免翻页 churn 与粘错
static BOOL  sScrolling     = NO;
static NSTimeInterval sLastScrollTS = 0;
static BOOL  sScrollSettleScheduled = NO;
// v2.0.66.144: 修「sScrolling 卡在 YES」—— 旧实现 320ms 后若距最后一次滚动 <0.30s 就什么也不做且不再排程,
//   之后没有新的滚动事件 → sScrolling 永久 YES(指示器不再重定位/创建), 也少了翻停那次刷新。改为未安静则续排。
static void MKScrollSettleCheck(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 320 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        if (!sInitDone) { sScrollSettleScheduled = NO; return; }
        if ([NSDate date].timeIntervalSince1970 - sLastScrollTS >= 0.30) {
            sScrollSettleScheduled = NO;
            sScrolling = NO;
            MKRefreshAllIcons();  // v1.6.56: 翻停后刷新所有页面图标
        } else {
            MKScrollSettleCheck();   // 仍在滚 → 续排, 绝不丢
        }
    });
}
static void MKMarkScrolling(UIView *scrollView) {
    (void)scrollView;
    if (!sInitDone) return;
    sScrolling = YES;
    sLastScrollTS = [NSDate date].timeIntervalSince1970;
    if (!sScrollSettleScheduled) {
        sScrollSettleScheduled = YES;
        MKScrollSettleCheck();
    }
}
static NSMutableSet<NSString*> *sRunningSet = nil;
static NSMutableDictionary<NSString*, NSString*> *sPathToBundleID = nil;
static NSMutableDictionary<NSString*, NSString*> *sBidToExePath = nil;
static NSMutableArray *sLifecycleObservers = nil;
static NSTimeInterval sDisableTS = 0;
static BOOL  sDisableChecked = NO;
static BOOL  sDisabled = NO;
static NSMutableSet<NSString*> *sForegroundBIDs = nil; // 当前前台 App 不显示其桌面指示器
static NSMutableSet<NSString*> *sPendingBIDs    = nil; // v1.5.6+: 等待300ms后才显示指示器的App（标签已隐藏，指示器待创建）
static NSMutableSet<NSString*> *sAnimateIndicatorBIDs = nil; // v1.5.7: 指示器需要渐显动画的 App（状态切换时创建）
static NSMutableSet<NSString*> *sFadingLabelBIDs    = nil; // v1.5.8: 标签正在渐隐中的 App（250ms 动画期间不干扰）
static NSMutableDictionary<NSString*, UIColor*> *sIconColorCache = nil; // v1.5.7: bundleID → 图标主色调缓存
static NSMutableSet<NSString*> *sIconColorMissLogged = nil; // v1.6.12: 取色失败诊断（每 bid 只记一次）
static dispatch_queue_t sColorDiskQueue = nil; // v2.0.66.6: 颜色缓存写盘串行队列（后台异步，避免主线程 jank）
static BOOL sColorCacheFlushPending = NO;      // v2.0.66.94: 落盘去抖 —— 已排期未执行的 flush 标记（见 MKSaveColorCacheToDisk）

// v2.0.66.73: 最终优化 —— 删除全部 sDebugLog/sProbeLog 调试门控与 MKDebugDumpBetaLabel/MKLogRevealAttempt 调试函数(RDLog 为编译期 no-op 宏, 参数不求值, 删之零行为影响); 仅 RDLogRunning 守卫保留以维持 .47 行为。
// 调试/探针门控已全部清除(RDLog 为编译期 no-op 宏, 参数不求值; 全部 sDebugLog/sProbeLog 门控已删除)。
// 仅 RDLogRunning 保留 if(!sDebugLog) return; 守卫以维持 .47 行为; sProbeLog 声明已删除。
// v2.0.66.74: 续优化 —— 删除探针遗留 write-only 计数器(sFlashWindow/sFlashStart/sFlashLogCount/sRevealLogCount/sThumbLogCount/sFolderCloseDiag/sFolderCloseVisDiag) 与 sRunLogCounts/sCallCount(仅 RDLogRunning 死体/sCallCount 仅死日志读) 及 kMKIndicatorContainerKey(仅关联 nil 从未读); 全部运行期零副作用, 行为严格等价 .47。
// 文件夹打开/滚动刷新合并：避免同一事件多次触发全量刷新
static BOOL  sFolderRefreshScheduled = NO;   // 文件夹刷新是否已排程（300ms 内只排一次）
static NSTimeInterval sLastFolderOpenTS = 0; // 上次文件夹打开时间戳（0.4s 内去重）
static BOOL  sScrollRefreshScheduled = NO;   // 滚动刷新是否已排程（120ms 内只排一次）

// ─── sPendingBIDs 辅助 ─── v1.5.6+ ───
// 前台→后台时，立即隐藏标签但延迟300ms创建指示器
// pending 期间：layoutSubviews/MKUpdate 只隐藏标签，不创建指示器
static void MKAddPending(NSString *bid) {
    if (!sPendingBIDs) sPendingBIDs = [NSMutableSet set];
    [sPendingBIDs addObject:bid];
}
static BOOL MKIsPending(NSString *bid) {
    return sPendingBIDs && [sPendingBIDs containsObject:bid];
}
static void MKRemovePending(NSString *bid) {
    if (sPendingBIDs) [sPendingBIDs removeObject:bid];
}

// ─── sAnimateIndicatorBIDs 辅助 ─── v1.5.7 ───
// 标记哪些 App 的指示器需要渐显动画（只在状态切换时触发，初始刷新不渐显）
static void MKAddAnimateIndicator(NSString *bid) {
    if (!sAnimateIndicatorBIDs) sAnimateIndicatorBIDs = [NSMutableSet set];
    [sAnimateIndicatorBIDs addObject:bid];
}
static BOOL MKShouldAnimateIndicator(NSString *bid) {
    return sAnimateIndicatorBIDs && [sAnimateIndicatorBIDs containsObject:bid];
}
static void MKRemoveAnimateIndicator(NSString *bid) {
    if (sAnimateIndicatorBIDs) [sAnimateIndicatorBIDs removeObject:bid];
}

// ─── sFadingLabelBIDs 辅助 ─── v1.5.8 ───
// 标签正在渐隐中的 App（250ms 动画期间，layoutSubviews 不干扰）
static void MKAddFadingLabel(NSString *bid) {
    if (!sFadingLabelBIDs) sFadingLabelBIDs = [NSMutableSet set];
    [sFadingLabelBIDs addObject:bid];
}
static BOOL MKIsFadingLabel(NSString *bid) {
    return sFadingLabelBIDs && [sFadingLabelBIDs containsObject:bid];
}
static void MKRemoveFadingLabel(NSString *bid) {
    if (sFadingLabelBIDs) [sFadingLabelBIDs removeObject:bid];
}

// ─── 图标主色调采样 ─── v1.5.7 / v1.6.11 ───
// 从 App 图标取“主色调(dominant color)”，用于 AutoIcon 颜色模式
// 方法：尝试 SBIcon/SBIconView accessor 获取图标 UIImage → 缩到 32x32 采样
//       → 按 HSB 色相分 36 桶(每桶 10°)统计有彩色像素的“面积占比”
//       → 取占比最高的桶 → 该桶内的(平均 HSB)即图标主色
// 排除 透明/纯白/纯黑/灰色（背景/描边/文字底不是“图标颜色”）
// 不强行增强饱和度/亮度、绝不改动色相 → 蓝就是蓝、绿就是绿
static UIColor *MKDominantColorFromImage(UIImage *image) {
    if (!image) return nil;
    CGImageRef cgImg = image.CGImage;
    if (!cgImg) return nil;

    const int S = 32; // 采样分辨率
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    unsigned char *pixels = (unsigned char *)calloc((size_t)S * S, 4);
    CGContextRef ctx = CGBitmapContextCreate(pixels, S, S, 8, S * 4, colorSpace,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    if (!ctx) {
        free(pixels);
        CGColorSpaceRelease(colorSpace);
        return nil;
    }

    CGContextDrawImage(ctx, CGRectMake(0, 0, S, S), cgImg);

    // 36 个色相桶（每桶 10°），统计有彩色像素的“面积占比”
    double binCount[36] = {0};
    double binH[36] = {0}, binS[36] = {0}, binB[36] = {0};
    // 兜底：若整图近灰阶（无彩色像素），退回不透明像素普通均值
    CGFloat pSumR = 0, pSumG = 0, pSumB = 0, pCount = 0;

    for (int i = 0; i < S * S; i++) {
        unsigned char *p = pixels + i * 4;
        CGFloat a = p[3] / 255.0f;
        if (a < 0.5f) continue; // 跳过透明（圆角/遮罩外）

        // 去 premultiply 还原真实 RGB
        CGFloat r = (p[0] / 255.0f) / a;
        CGFloat g = (p[1] / 255.0f) / a;
        CGFloat b = (p[2] / 255.0f) / a;
        pSumR += r; pSumG += g; pSumB += b; pCount += 1.0f;

        CGFloat hue, sat, br, al;
        UIColor *c = [UIColor colorWithRed:r green:g blue:b alpha:1.0f];
        [c getHue:&hue saturation:&sat brightness:&br alpha:&al];

        // 这些不是“图标颜色”：背景白、阴影黑、灰阶描边/文字底 → 不计入主色
        if (br > 0.96f && sat < 0.12f) continue; // 近白
        if (br < 0.07f) continue;                 // 近黑
        if (sat < 0.10f) continue;                // 近灰

        // 色相分桶（桶内仅 10°，无需处理色相环绕）
        int bin = (int)(hue * 36.0f) % 36;
        if (bin < 0) bin += 36;
        binCount[bin] += 1.0;
        binH[bin] += hue;
        binS[bin] += sat;
        binB[bin] += br;
    }

    free(pixels);
    CGContextRelease(ctx);
    CGColorSpaceRelease(colorSpace);

    // 找占比最高的桶 = 图标主色
    int best = -1; double bestN = 0;
    for (int b = 0; b < 36; b++) {
        if (binCount[b] > bestN) { bestN = binCount[b]; best = b; }
    }

    if (best >= 0 && bestN > 0) {
        CGFloat h = (CGFloat)(binH[best] / bestN);
        CGFloat s = (CGFloat)(binS[best] / bestN);
        CGFloat br = (CGFloat)(binB[best] / bestN);
        // 最小可见性保护：只钳亮度，不改色相、不过度增饱和（保持“主色”本意）
        if (br < 0.30f) br = 0.30f;
        if (br > 0.85f) br = 0.85f;
        return [UIColor colorWithHue:h saturation:s brightness:br alpha:1.0f];
    }

    // 没有彩色像素（纯灰阶图标）→ 退回普通均值，至少有个颜色
    if (pCount > 0) {
        return [UIColor colorWithRed:(pSumR / pCount) green:(pSumG / pCount) blue:(pSumB / pCount) alpha:1.0f];
    }
    return nil;
}

// v2.0.66.5: 从 SBIcon 模型对象取图标 UIImage（不依赖 SBIconView 在屏幕上，供文件夹内 App 关窗态取色兜底）
static UIImage *MKIconImageFromIcon(id icon) {
    if (!icon) return nil;
    @try {
        CGFloat scale = [UIScreen mainScreen].scale;
        NSArray *iconImageSelectors = @[ @"applicationIconImageForScreenScale:", @"iconImageForScreenScale:" ];
        for (NSString *selName in iconImageSelectors) {
            SEL sel = NSSelectorFromString(selName);
            if ([icon respondsToSelector:sel]) {
                NSMethodSignature *sig = [icon methodSignatureForSelector:sel];
                if (sig && sig.numberOfArguments == 3) {
                    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                    [inv setTarget:icon];
                    [inv setSelector:sel];
                    [inv setArgument:&scale atIndex:2];
                    [inv invoke];
                    __unsafe_unretained id result = nil;
                    [inv getReturnValue:&result];
                    if ([result isKindOfClass:[UIImage class]]) return result;
                } else if (sig && sig.numberOfArguments == 2) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                    id result = [icon performSelector:sel];
#pragma clang diagnostic pop
                    if ([result isKindOfClass:[UIImage class]]) return result;
                }
            }
        }
        NSArray *noArgSelectors = @[ @"applicationIconImage", @"iconImage", @"getImage" ];
        for (NSString *selName in noArgSelectors) {
            SEL sel = NSSelectorFromString(selName);
            if ([icon respondsToSelector:sel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                id result = [icon performSelector:sel];
#pragma clang diagnostic pop
                if ([result isKindOfClass:[UIImage class]]) return result;
            }
        }
    } @catch (NSException *e) {}
    return nil;
}

// v2.0.66.5: 按 bid 从 SBIconModel 取 SBIcon 模型对象（无论其 SBIconView 是否在屏幕上）
static id MKIconForBundleID(NSString *bid) {
    if (!bid.length) return nil;
    @try {
        Class ctrlCls = NSClassFromString(@"SBIconController");
        if (!ctrlCls) return nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        id ctrl = [ctrlCls performSelector:NSSelectorFromString(@"sharedInstance")];
#pragma clang diagnostic pop
        if (!ctrl) return nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        id model = [ctrl performSelector:NSSelectorFromString(@"iconModel")];
#pragma clang diagnostic pop
        if (!model) return nil;
        SEL sel = NSSelectorFromString(@"applicationIconForBundleIdentifier:");
        if (![model respondsToSelector:sel]) return nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        id icon = [model performSelector:sel withObject:bid];
#pragma clang diagnostic pop
        return icon;
    } @catch (NSException *e) {}
    return nil;
}

// 尝试从 SBIconView/SBIcon 获取图标 UIImage
static UIImage *MKGetIconImage(SBIconView *iv) {
    @try {
        id icon = [iv icon];

        // 策略 1: 从 SBIcon 取图标（抽出为 MKIconImageFromIcon，供文件夹内 App 关窗态取色兜底复用）
        if (icon) {
            UIImage *img = MKIconImageFromIcon(icon);
            if (img) return img;
        }

        // 策略 2: SBIconView 自身的 iconImage accessor
        NSArray *viewImageSelectors = @[ @"iconImage", @"_iconImage", @"image" ];
        for (NSString *selName in viewImageSelectors) {
            SEL sel = NSSelectorFromString(selName);
            if ([iv respondsToSelector:sel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                id result = [iv performSelector:sel];
#pragma clang diagnostic pop
                if ([result isKindOfClass:[UIImage class]]) return result;
            }
        }

        // 策略 3（兜底，v1.6.12 修复）: 快照 SBIconView
        // ⚠️ 旧版用 1x1 上下文 + drawViewHierarchyInRect:iv.bounds → 只截到图标左上角 1x1 透明像素
        //    → 主色算法因 alpha<0.5 跳过 → 返回 nil → 永远走绿兜底（即“全是绿色”真因）
        // 修复：按 SBIconView 真实尺寸建图上下文，截到完整图标
        CGSize sz = iv.bounds.size;
        if (sz.width < 8.0f || sz.height < 8.0f) sz = CGSizeMake(60.0f, 74.0f);
        UIGraphicsBeginImageContextWithOptions(sz, NO, [UIScreen mainScreen].scale);
        [iv drawViewHierarchyInRect:CGRectMake(0, 0, sz.width, sz.height) afterScreenUpdates:NO];
        UIImage *snapshot = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        if (snapshot) return snapshot;

    } @catch (NSException *e) {
        RDLog(@"MKGetIconImage exception: %@", e.reason);
    }
    return nil;
}

// v2.0.66.6: 图标主色调缓存落盘 —— 跨注销(respring)持久，根治「注销后重来 / 要打开一次」的体验坑。
// 内存字典 sIconColorCache 仍是唯一真源；磁盘只做镜像。仅持久化「成功取到的真实色」，miss 默认色绝不落盘。
static NSString *MKColorCachePath() {
	return @"/var/mobile/Library/Preferences/com.mk.runningdotindicator.colors.plist";
}

// 启动时从磁盘加载已持久化的主色（mobile 可写目录，rootless 安全）。失败/缺失静默忽略，绝不崩 SpringBoard。
static void MKLoadColorCacheFromDisk() {
	@try {
		if (!sIconColorCache) sIconColorCache = [NSMutableDictionary dictionary];
		NSString *path = MKColorCachePath();
		if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return;
		NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
		if (![dict isKindOfClass:[NSDictionary class]]) return;
		for (NSString *bid in dict) {
			id v = dict[bid];
			if (![v isKindOfClass:[NSArray class]] || [v count] != 4) continue;
			CGFloat r = [v[0] doubleValue], g = [v[1] doubleValue], b = [v[2] doubleValue], a = [v[3] doubleValue];
			UIColor *c = [UIColor colorWithRed:r green:g blue:b alpha:a];
			if (c) sIconColorCache[bid] = c;
		}
		
	} @catch (NSException *e) {}
}

// 把当前内存缓存镜像写盘（后台串行队列异步 + atomic，避免主线程 jank 与半写损坏）。写失败静默忽略。
//
// v2.0.66.94 落盘去抖:
//   原实现每取到一个新颜色就立刻【在主线程】重建整份字典(遍历 sIconColorCache, 每个 bid 一次
//   getRed: + 一个 4 元素 NSArray + 4 个 NSNumber), 再异步写盘。开机/解锁那一波每个后台 App
//   都取一次色 → N 个 bid 触发 N 次全量重建 = O(N²) 次装箱分配 + N 次整文件写盘, 全落在
//   桌面刚出现、最忙的那几秒。而这份缓存的作用只是【下次开机少扫一遍图标】, 丢一两秒的
//   增量毫无影响 → 典型的可去抖场景。
//   现改为: 标记 pending, 1.5s 后合并成一次快照 + 一次写盘。窗口内再多少次新颜色都只排期一次。
//   注意快照必须仍在主线程做(sIconColorCache 只在主线程读写, 没有锁), 只是把次数从 N 降到 1。
static void MKSaveColorCacheToDisk() {
	@try {
		if (sColorCacheFlushPending) return;   // 已有排期 → 本次新颜色由那一次一并写出
		sColorCacheFlushPending = YES;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
		               dispatch_get_main_queue(), ^{
			sColorCacheFlushPending = NO;
			@try {
				if (!sColorDiskQueue) sColorDiskQueue = dispatch_queue_create("com.mk.rd.colorcache", DISPATCH_QUEUE_SERIAL);
				NSMutableDictionary *out = [NSMutableDictionary dictionaryWithCapacity:sIconColorCache.count];
				for (NSString *bid in sIconColorCache) {
					UIColor *c = sIconColorCache[bid];
					CGFloat r, g, b, a;
					if ([c getRed:&r green:&g blue:&b alpha:&a]) {
						out[bid] = @[@(r), @(g), @(b), @(a)];
					}
				}
				NSString *path = MKColorCachePath();
				dispatch_async(sColorDiskQueue, ^{
					@try { [out writeToFile:path atomically:YES]; } @catch (NSException *e) {}
				});
			} @catch (NSException *e) {}
		});
	} @catch (NSException *e) {}
}

// 获取指定 bundleID 的图标主色调（带缓存）
static UIColor *MKCachedIconColorForBundleID(NSString *bid) {
    if (!sIconColorCache) { sIconColorCache = [NSMutableDictionary dictionary]; MKLoadColorCacheFromDisk(); }
    UIColor *cached = sIconColorCache[bid];
    if (cached) return cached;

    // 需要找到对应的 SBIconView 才能获取图标
    // 从当前视图层级搜索
    UIColor *result = nil;
    NSArray *windows = [UIApplication sharedApplication].windows;
    for (UIWindow *window in windows) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:window];
        while (stack.count > 0) {
            UIView *current = [stack lastObject];
            [stack removeLastObject];
            if ([current isKindOfClass:MKSBIconViewClass()]) {
                SBIconView *iv = (SBIconView *)current;
                NSString *ivBid = MKGetCachedBid(iv);
                if (ivBid && [ivBid isEqualToString:bid]) {
                    UIImage *img = MKGetIconImage(iv);
                    result = MKDominantColorFromImage(img);
                    if (result) break;  // 找到就停
                }
            }
            for (UIView *child in current.subviews) {
                [stack addObject:child];
            }
        }
        if (result) break;
    }

    // v2.0.66.5: 兜底 —— 文件夹关闭态内 App 的 SBIconView 不在窗口层级，窗口扫描取不到。
    // 改从 SBIconModel 按 bid 取 SBIcon 直接取色（不依赖屏幕上可见）。
    if (!result) {
        id icon = MKIconForBundleID(bid);
        if (icon) {
            UIImage *img = MKIconImageFromIcon(icon);
            if (img) result = MKDominantColorFromImage(img);
        }
    }

    if (result) {
        sIconColorCache[bid] = result;
        MKSaveColorCacheToDisk();
        
        return result;
    }
    // v1.6.11: 取不到图标 → 返回固定色用于即时显示，但【不缓存】
    // 这样下次 layout/刷新会重试取色；一旦图标可取到就自动修正（见 MKUpdate 重绘逻辑）
    // 否则首次取色失败会被永久缓存成绿兜底 → 表现为"全是绿色"
    // v1.6.12: 加诊断 —— 取色失败只记录一次，便于下次日志定位根因
    if (!sIconColorMissLogged) sIconColorMissLogged = [NSMutableSet set];
    if (![sIconColorMissLogged containsObject:bid]) {
        [sIconColorMissLogged addObject:bid];
        
        // v2.0.66.6: 图标未就绪导致取色失败 → 延迟 1s 重试一次（越过 SBIconController 初始化窗口）。
        // 此前用「下一 runloop」会与控制器初始化抢跑、几乎必败，于是文件夹 App 总要先打开一次才取到色。
        // sIconColorMissLogged 已保证每个 bid 只触发一次，不会无限重试。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (MKIsAppRunning(bid) && !MKIsForeground(bid)) {
                MKRefreshIconForBundleID(bid);
            }
        });
    }
    return [[MKConfig sharedConfig] color];
}

// ─── 文件日志（RDLog 已统一改为 no-op 宏，见文件顶部；此函数定义已移除，运行期不再写任何诊断到 rd_log.txt）──

// ─── 限流日志 RDLogRunning 已删除 (v2.0.66.78 / A4) ───
// 函数体自 .73 起仅剩 `if (!sDebugLog) return;`(sDebugLog 运行期恒假) → 空体死函数;
// RDLog 本身是编译期 no-op 宏, 无任何副作用。连同 sDebugLog 变量与唯一调用点一并删除。

// ─── 紧急开关 ────────────────────────────────────────────────
static BOOL MKIsDisabled() {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (!sDisableChecked || (now - sDisableTS) > 5.0) {
        sDisableChecked = YES;
        sDisableTS = now;
        sDisabled = [[NSFileManager defaultManager]
                     fileExistsAtPath:@"/var/mobile/Documents/rd_disabled"];
        if (sDisabled) RDLog(@"!!! DISABLED via rd_disabled file !!!");
    }
    return sDisabled;
}
// v2.0.66.138: 插件当前是否「不该碰任何名字」(紧急开关 / 设置里关掉总开关)。
//   label hook 此前不看这两个开关 → 关掉插件后 MKRunningBidForLabel 路径仍按「App 在运行」
//   把名字压着, 复显又被压回 → 运行中 App 既无指示器也无名字。
static inline BOOL MKTweakInactive(void) {
    return MKIsDisabled() || ![MKConfig sharedConfig].enabled;
}

// ─── 安全包裹 ────────────────────────────────────────────────
static void MKSafe(void (^block)(void)) {
    @try { if (block) block(); }
    @catch (NSException *e) {
        RDLog(@"EXCEPTION: %@", e.reason);
    }
}

// ====================================================================
// 运行状态检测
// ====================================================================

static void MKAddToRunningSet(NSString *bid) {
    if (!bid.length) return;
    if (MKIsBlacklisted(bid)) {
        return;
    }
    if (!sRunningSet) sRunningSet = [NSMutableSet set];
    // v2.0.66.79 (A6): 原 BOOL wasNew = ![sRunningSet containsObject:bid]; 已删除 ——
    // .58 的「进运行态同步推送钉藏」(MKHideLabelForRunningBid) 在 .71 回退时一并删掉,
    // 该变量随之成为 write-only 死值(仅靠 Makefile -Wno-unused-but-set-variable 才编得过)。
    [sRunningSet addObject:bid];
}

static void MKRemoveFromRunningSet(NSString *bid) {
    if (!bid.length) return;
    // v2.0.66.79 (A6): 原 BOOL wasIn = ... 同为 .58 推送日志遗留的 write-only 死值, 已删除。
    [sRunningSet removeObject:bid];
}

static BOOL MKIsAppRunning(NSString *bundleID) {
    return sRunningSet && [sRunningSet containsObject:bundleID];
}

// ─── 前台应用集合：当前被用户打开正在使用的 App ─────────────────
// 这些 App 的桌面图标指示器应隐藏，因为用户已经在看它的 App 界面了
static void MKSetForeground(NSString *bid, BOOL foreground) {
    if (!bid.length) return;
    if (!sForegroundBIDs) sForegroundBIDs = [NSMutableSet set];
    if (foreground) {
        [sForegroundBIDs addObject:bid];
    } else {
        [sForegroundBIDs removeObject:bid];
    }
}

static BOOL MKIsForeground(NSString *bid) {
    return sForegroundBIDs && [sForegroundBIDs containsObject:bid];
}

// ─── NSFileManager 扫描构建 bundleID↔executablePath 映射 ────
static void MKBuildPathCache() {
    
    if (!sBidToExePath) sBidToExePath = [NSMutableDictionary dictionary];
    if (!sPathToBundleID) sPathToBundleID = [NSMutableDictionary dictionary];

    NSFileManager *fm = [NSFileManager defaultManager];
    int added = 0;

    NSArray *scanDirs = @[
        @"/var/containers/Bundle/Application",
        @"/private/var/containers/Bundle/Application"
    ];

    for (NSString *baseDir in scanDirs) {
        NSArray *uuids = [fm contentsOfDirectoryAtPath:baseDir error:nil];
        if (!uuids) continue;

        for (NSString *uuid in uuids) {
            if ([uuid hasPrefix:@"."]) continue;  // roothide 前缀跳过

            NSString *uuidDir = [baseDir stringByAppendingPathComponent:uuid];
            NSArray *contents = [fm contentsOfDirectoryAtPath:uuidDir error:nil];
            if (!contents) continue;

            for (NSString *item in contents) {
                if (![item.pathExtension.lowercaseString isEqualToString:@"app"]) continue;

                NSString *appDir = [uuidDir stringByAppendingPathComponent:item];
                NSString *plistPath = [appDir stringByAppendingPathComponent:@"Info.plist"];
                NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plistPath];
                if (!info) continue;

                NSString *bid = info[@"CFBundleIdentifier"];
                NSString *exeName = info[@"CFBundleExecutable"];
                if (!bid.length || !exeName.length) continue;

                NSString *exePath = [appDir stringByAppendingPathComponent:exeName];
                sBidToExePath[bid] = exePath;
                sPathToBundleID[exePath] = bid;
                added++;
            }
        }
    }

    // ─── 系统内置应用 ──────
    NSArray *sysApps = [fm contentsOfDirectoryAtPath:@"/Applications" error:nil];
    if (sysApps) {
        for (NSString *item in sysApps) {
            if (![item.pathExtension.lowercaseString isEqualToString:@"app"]) continue;

            NSString *appDir = [@"/Applications" stringByAppendingPathComponent:item];
            NSString *plistPath = [appDir stringByAppendingPathComponent:@"Info.plist"];
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plistPath];
            if (!info) continue;

            NSString *bid = info[@"CFBundleIdentifier"];
            NSString *exeName = info[@"CFBundleExecutable"];
            if (!bid.length || !exeName.length) continue;

            NSString *exePath = [appDir stringByAppendingPathComponent:exeName];
            sBidToExePath[bid] = exePath;
            sPathToBundleID[exePath] = bid;
            added++;
        }
    }

    
}

// ─── SBApplicationController.runningApplications 初始同步 ────
static void MKSyncFromSBAppCtrl() {
    @try {
        id appCtrl = [SBApplicationController sharedInstance];
        if (!appCtrl) {
            
            return;
        }

        SEL runningSel = NSSelectorFromString(@"runningApplications");
        if (![appCtrl respondsToSelector:runningSel]) {
            
            return;
        }

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        NSArray *runningApps = [appCtrl performSelector:runningSel];
#pragma clang diagnostic pop

        if (!runningApps) {
            
            return;
        }

        static Class sSBApplicationClass = Nil;
        static dispatch_once_t sSBAppOnce;
        dispatch_once(&sSBAppOnce, ^{
            sSBApplicationClass = NSClassFromString(@"SBApplication");
        });

        int count = 0;
        for (id app in runningApps) {
            if (![app isKindOfClass:sSBApplicationClass]) continue;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            NSString *bid = [app performSelector:NSSelectorFromString(@"bundleIdentifier")];
#pragma clang diagnostic pop
            // v1.6.31: 只补"当前前台"的 App（避免把纯后台 App 加进集合）
            if (bid.length && !MKIsBlacklisted(bid) && MKIsForeground(bid)) {
                MKAddToRunningSet(bid);
                count++;
            }
        }
        

    } @catch (NSException *e) {
        RDLog(@"SBAppCtrl EXCEPTION: %@", e.reason);
    }
}

// ─── 进程路径→bundleID 反查 ──────────
static NSString *MKBidFromPath(NSString *fullPath) {
    NSString *bid = sPathToBundleID[fullPath];
    if (bid) return bid;

    NSString *appBundlePath = [fullPath stringByDeletingLastPathComponent];
    if ([appBundlePath hasSuffix:@".appex"]) {
        appBundlePath = [[appBundlePath stringByDeletingLastPathComponent]
                         stringByDeletingLastPathComponent];
    }
    if ([appBundlePath hasSuffix:@".app"]) {
        NSString *infoPath = [appBundlePath stringByAppendingPathComponent:@"Info.plist"];
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
        NSString *bidFromInfo = info[@"CFBundleIdentifier"];
        if (bidFromInfo) {
            sPathToBundleID[fullPath] = bidFromInfo;
            return bidFromInfo;
        }
    }

    NSString *appName = [appBundlePath lastPathComponent];
    if ([appName hasSuffix:@".app"] && sBidToExePath) {
        for (NSString *cachedBid in sBidToExePath) {
            NSString *cachedPath = sBidToExePath[cachedBid];
            if ([cachedPath containsString:appName]) {
                sPathToBundleID[fullPath] = cachedBid;
                return cachedBid;
            }
        }
    }

    return nil;
}

// ─── 进程枚举（辅助，仅补充用户 App）─────────
static void MKComputeRunningSetFromProc() {
    @try {
        int pidBuf[512];
        int retBytes = proc_listallpids(pidBuf, sizeof(pidBuf));
        if (retBytes <= 0) return;
        int numPids = retBytes / sizeof(int);

        for (int i = 0; i < numPids; i++) {
            char pathBuf[PROC_PIDPATHINFO_MAXSIZE];
            if (proc_pidpath(pidBuf[i], pathBuf, sizeof(pathBuf)) <= 0) continue;

            NSString *fullPath = [NSString stringWithUTF8String:pathBuf];

            // 只关注用户 App 路径
            BOOL isUserApp = NO;
            if ([fullPath containsString:@"/Bundle/Application/"] &&
                ![fullPath containsString:@".jbroot-"] &&
                ![fullPath containsString:@".appex"]) {
                isUserApp = YES;
            }
            if (!isUserApp) continue;

            NSString *bid = MKBidFromPath(fullPath);
            // v1.6.31: 仅前台 App 才补进集合（纯后台进程忽略）
            if (bid && !MKIsBlacklisted(bid) && MKIsForeground(bid)) {
                MKAddToRunningSet(bid);
            }
        }
    } @catch (NSException *e) {
        RDLog(@"PROC exception: %@", e.reason);
    }
}

// ─── 从通知提取 bundleID ──────────
static NSString *MKBidFromNote(NSNotification *note) {
    @try {
        id obj = note.object;
        if (obj) {
            SEL selectors[] = {
                NSSelectorFromString(@"bundleIdentifier"),
                NSSelectorFromString(@"applicationBundleID"),
                NSSelectorFromString(@"displayIdentifier"),
                NSSelectorFromString(@"applicationIdentifier"),
                NSSelectorFromString(@"bundleID")
            };
            for (int i = 0; i < 5; i++) {
                if ([obj respondsToSelector:selectors[i]]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                    id b = [obj performSelector:selectors[i]];
#pragma clang diagnostic pop
                    if ([b isKindOfClass:[NSString class]] && [(NSString *)b length] && [(NSString *)b containsString:@"."]) return b;
                }
            }
        }

        NSDictionary *info = note.userInfo;
        if (info) {
            for (NSString *key in @[@"bundleIdentifier", @"applicationBundleID",
                                    @"bundleID", @"displayIdentifier",
                                    @"applicationIdentifier"]) {
                id v = info[key];
                if ([v isKindOfClass:[NSString class]] && [(NSString *)v containsString:@"."] && ![(NSString *)v containsString:@"/"]) return v;
            }
        }
    } @catch (NSException *e) {}
    return nil;
}

// ─── 安全获取 FBProcessState / SBApplicationProcessState 属性 ──
static BOOL MKGetBoolFromState(id stateObj, NSString *propName) {
    @try {
        if (!stateObj) return NO;
        // 尝试 valueForKey（KVC）
        id val = [stateObj valueForKey:propName];
        if ([val isKindOfClass:[NSNumber class]]) return [val boolValue];
        // 尝试 performSelector
        SEL sel = NSSelectorFromString(propName);
        if ([stateObj respondsToSelector:sel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            id result = [stateObj performSelector:sel];
#pragma clang diagnostic pop
            if ([result isKindOfClass:[NSNumber class]]) return [result boolValue];
        }
    } @catch (NSException *e) {
        RDLog(@"KVC %@ failed: %@", propName, e.reason);
    }
    return NO;
}

static int MKGetIntFromState(id stateObj, NSString *propName) {
    @try {
        if (!stateObj) return 0;
        id val = [stateObj valueForKey:propName];
        if ([val isKindOfClass:[NSNumber class]]) return [val intValue];
        SEL sel = NSSelectorFromString(propName);
        if ([stateObj respondsToSelector:sel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            id result = [stateObj performSelector:sel];
#pragma clang diagnostic pop
            if ([result isKindOfClass:[NSNumber class]]) return [result intValue];
        }
    } @catch (NSException *e) {
        RDLog(@"KVC %@ failed: %@", propName, e.reason);
    }
    return 0;
}

// ====================================================================
// 渲染辅助 — Lynx2 风格：替换 App 名字标签区域
// ====================================================================

// 找到 SBIconView 对应的名字标签视图 — v1.5.0 四重策略
// v1.4.9 问题：iOS 16 SBIconListLabel 不在 SBIconView 内部，是其兄弟节点
// 日志证实：NO LABEL — SBIconView subviews: [SBFTouchPassThroughView]
static UIView *MKFindLabelView(SBIconView *iconView) {
    @try {
        // Strategy 1: SBIconView accessor 方法（iOS 16 运行时头文件）
        NSArray *accessorNames = @[
            @"labelView", @"listLabelView", @"_listLabelView",
            @"_titleLabelView", @"titleLabel", @"_labelView",
            @"iconLabelView", @"_iconLabelView",
            @"nameLabelView", @"_nameLabelView"
        ];
        for (NSString *name in accessorNames) {
            SEL sel = NSSelectorFromString(name);
            if ([iconView respondsToSelector:sel]) {
                #pragma clang diagnostic push
                #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                id result = [iconView performSelector:sel];
                #pragma clang diagnostic pop
                if (result && [result isKindOfClass:[UIView class]]) {
                    return result;
                }
            }
        }

        // Strategy 2: 祖先视图兄弟节点（v1.6.52 修复 iOS16 wrapper 包裹问题）
        // iOS 16 中 SBIconView 常被包进一个只有它自己的 wrapper(UIView)，
        // 真正的 SBIconListLabel 在 wrapper 的父容器（SBIconListView / SBDockIconListView）中。
        // 因此从 iconView.superview 开始向上遍历最多 8 层祖先，在每一层找兄弟标签。
        UIView *levelView = iconView.superview;
        NSInteger mkLevels = 0;
        while (levelView && mkLevels < 8) {
            if (levelView.subviews.count > 0 && levelView.subviews.count <= 256) {
                // v1.6.54: 几何命中优先 —— 标签必须与"本图标"水平居中且位于图标正下方，
                // 避免密集排列（文件夹/多页）时误命中邻居标签，导致"名称亮着 + 圆点画在别处"的重叠。
                CGRect iconFrameInLevel = [iconView convertRect:iconView.bounds toView:levelView];
                CGFloat iconCX = iconFrameInLevel.origin.x + iconFrameInLevel.size.width / 2.0f;
                CGFloat iconBY = iconFrameInLevel.origin.y + iconFrameInLevel.size.height;
                UIView *bestMatch = nil;
                NSInteger bestScore = 0;
                for (UIView *sv in levelView.subviews) {
                    if (sv == iconView) continue;
                    NSString *cls = NSStringFromClass([sv class]);
                    NSInteger score = 0;
                    if ([cls isEqualToString:@"SBIconListLabel"])        score = 100;
                    else if ([cls containsString:@"IconListLabel"])      score = 90;
                    else if ([cls containsString:@"ListLabel"])          score = 80;
                    else if ([cls containsString:@"IconLabel"])          score = 70;
                    else if ([sv isKindOfClass:[UILabel class]])          score = 60;
                    else if ([cls containsString:@"LabelView"])           score = 50;
                    else if ([cls containsString:@"Label"])              score = 40;
                    if (score < 50) continue;
                    // 几何校验：水平居中接近 + 位于图标下方
                    CGFloat labelCX = sv.frame.origin.x + sv.frame.size.width / 2.0f;
                    CGFloat labelTY = sv.frame.origin.y;
                    BOOL aligned = fabs(labelCX - iconCX) < (iconFrameInLevel.size.width * 0.6f);
                    BOOL below   = labelTY > (iconBY - 6.0f);
                    if (!aligned || !below) continue;
                    if (score > bestScore) {
                        bestScore = score;
                        bestMatch = sv;
                    }
                }
                if (bestMatch) {
                    return bestMatch;
                }
            }
            levelView = levelView.superview;
            mkLevels++;
        }

        // Strategy 3: 直接子视图搜索
        for (UIView *sv in iconView.subviews) {
            NSString *cls = NSStringFromClass([sv class]);
            if ([sv isKindOfClass:[UILabel class]] ||
                [cls containsString:@"IconLabel"] ||
                [cls containsString:@"Label"]) {
                return sv;
            }
        }

        // Strategy 4: 递归子视图搜索
        NSMutableArray *stack = [NSMutableArray arrayWithArray:iconView.subviews];
        while (stack.count > 0) {
            UIView *v = [stack lastObject];
            [stack removeLastObject];
            NSString *cls = NSStringFromClass([v class]);
            if ([v isKindOfClass:[UILabel class]] ||
                [cls containsString:@"IconLabel"] ||
                [cls containsString:@"LabelView"] ||
                [cls containsString:@"ListLabel"] ||
                [cls containsString:@"TitleLabel"] ||
                [cls containsString:@"TextLabel"]) {
                return v;
            }
            [stack addObjectsFromArray:v.subviews];
        }

        // 诊断：标签未找到 -> dump（跳过 Dock / 多任务切换器里的图标，避免浪费预算）
        BOOL skipDump = NO;
        UIView *dd = iconView.superview;
        while (dd) {
            NSString *dc = NSStringFromClass([dd class]);
            if ([dc containsString:@"Dock"] || [dc containsString:@"Switcher"] ||
                [dc containsString:@"Snapshot"] || [dc containsString:@"Recycled"]) {
                skipDump = YES; break;
            }
            dd = dd.superview;
        }
        

    } @catch (NSException *e) {
        RDLog(@"MKFindLabelView exception: %@", e.reason);
    }
    return nil;
}

// v2.0.7: label→所属 SBIconView 几何反解（MKFindLabelView 的反函数）。
// 当 label 被 iOS 新建/重父（关合动画瞬态），kMKLabelBidKey/kMKLabelIconKey 关联随旧对象丢失、
// 且 superview 链查找失效时，按「label 几何位于哪个 SBIconView 正下方且水平居中」反解其归属图标。
// 图标 bid 由 MKGetCachedBid 独立缓存（不依赖 label），故反解出的 icon view 必能稳定取到 bid，
// 使源级 setHidden:/setAlpha: hook 在动画瞬态仍能把名字压下去。
static UIView *MKIconViewForLabel(UIView *label) {
    if (!label) return nil;
    @try {
        Class ivCls = MKSBIconViewClass();
        if (!ivCls) return nil;
        // label.superview 及其向上 8 层祖先容器里，找几何匹配本 label 的 SBIconView 兄弟
        UIView *lv = label.superview;
        NSInteger levels = 0;
        while (lv && levels < 8) {
            if (lv.subviews.count > 0 && lv.subviews.count <= 256) {
                CGRect lf = [label convertRect:label.bounds toView:lv];
                CGFloat labelCX = lf.origin.x + lf.size.width / 2.0f;
                CGFloat labelTY = lf.origin.y;
                UIView *best = nil;
                CGFloat bestDist = CGFLOAT_MAX;
                for (UIView *sv in lv.subviews) {
                    if (![sv isKindOfClass:ivCls]) continue;
                    CGRect ivf = [sv convertRect:sv.bounds toView:lv];
                    CGFloat ivCX = ivf.origin.x + ivf.size.width / 2.0f;
                    CGFloat ivBY = ivf.origin.y + ivf.size.height;
                    BOOL aligned = fabs(labelCX - ivCX) < (ivf.size.width * 0.6f);
                    BOOL below   = labelTY > (ivBY - 6.0f);
                    if (aligned && below) {
                        CGFloat d = fabs(labelCX - ivCX) + fabs(labelTY - ivBY);
                        if (d < bestDist) { bestDist = d; best = sv; }
                    }
                }
                if (best) return best;
            }
            lv = lv.superview;
            levels++;
        }
    } @catch (NSException *e) {}
    return nil;
}

// ====================================================================
// 主更新函数
// ====================================================================

// ====================================================================
// v1.6.86: 标签隐藏不变量「本 bid 有指示器 → 名字必须隐藏」的源头级强制。
// 拦截图标名字标签（iOS16.4.1 实测真实类为 SBIconLegibilityLabelView，详见 MKInstallLabelHook）
// 的 setHidden:/setAlpha:：凡本 bid 当前有指示器，无论系统（布局/转场/关闭文件夹的
// pop 动画）怎么复显名字，都强制隐藏 → 空档彻底归零。重叠 race 与
// 「关闭文件夹名称闪一下」「文件夹缩小内层 App 名称闪现」一并根除，且不和 alpha 动画打架。
// 指示器自身(MKIndicatorDotView)不受影响。
// ====================================================================
static void MKAssocLabelBid(UIView *label, NSString *bid) {
    if (!label) return;
    // v1.6.93: 藏名时把 bid 写到 label 自身；MKLabelToBid 优先采信，
    // 使藏名与视图层级无关（文件夹开/合动画重组层级时不再失效 -> 名称不再闪现/重叠）。
    objc_setAssociatedObject(label, &kMKLabelBidKey, bid, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // v2.0.7+GAP-FIX: 维护「label 指针 -> bid」弱键表（label 仍应藏名时）。
    // 当系统对【同一 label 对象】再次 setHidden:NO / setAlpha:>0 而瞬态 MKLabelToBid
    // 返回 nil（关联键/层级/几何全失效的那一帧）时，源级 hook 可凭此表强制藏名，
    // 根除「名字与圆点偶尔重叠」race（第1点）。弱键 -> label 释放自动移除，不泄漏。
    if (!sHiddenLabelToBid) sHiddenLabelToBid = [NSMapTable weakToStrongObjectsMapTable];
    if (bid.length) {
        if (sHiddenBids && [sHiddenBids containsObject:bid])
            [sHiddenLabelToBid setObject:bid forKey:(id)label];
    } else {
        [sHiddenLabelToBid removeObjectForKey:(id)label];
    }
}

static NSString *MKLabelToBid(UIView *label) {
    if (!label) return nil;
    // v1.6.93: 直接关联优先 —— 仅当该 bid 仍在 sHiddenBids（确有指示器需藏名）时采信，
    // 避免 label 回收复用残留旧 bid 导致误藏。层级遍历仅作兜底。
    NSString *direct = objc_getAssociatedObject(label, &kMKLabelBidKey);
    if (direct.length && sHiddenBids && [sHiddenBids containsObject:direct]) return direct;
    Class ivCls = MKSBIconViewClass();
    // v2.0.3: 层级无关兜底 —— label 直接持有所属 SBIconView 指针，重父/新建到动画层也不丢。
    // 关文件夹缩回动画末尾系统把内部 App label 临时重父/重建，策略1/2 的 superview 链断开 →
    // 漏藏 → 名称闪现；此处直接从 label 自身取 iv 再取 bid，完全不依赖视图层级。
    // 仅当 (1) iv 当前仍声明持有本 label（防回收复用残留）且 (2) 该 bid 确在 sHiddenBids 时采信。
    UIView *ivForLabel = MKLabelOwnerIV(label);
    if (ivForLabel && ivCls && (UIView *)objc_getAssociatedObject(ivForLabel, &kMKLabelKey) == label) {
        if (MKIsFolderIcon((SBIconView *)ivForLabel)) {
            id fIcon = [(SBIconView *)ivForLabel icon];
            if (fIcon) return [NSString stringWithFormat:@"__folder__%p", fIcon];
        }
        NSString *b = MKGetCachedBid((SBIconView *)ivForLabel);
        if (b.length && sHiddenBids && [sHiddenBids containsObject:b]) return b;
    }
    // 策略1：同 wrapper 下的兄弟 SBIconView（iOS16 中 label 与 SBIconView 同挂一个 wrapper 下）
    UIView *p = label.superview;
    if (p && ivCls) {
        for (UIView *s in p.subviews) {
            if ([s isKindOfClass:ivCls]) {
                SBIconView *iv = (SBIconView *)s;
                if (MKIsFolderIcon(iv)) {
                    id fIcon = [iv icon];
                    if (fIcon) return [NSString stringWithFormat:@"__folder__%p", fIcon];
                }
                NSString *b = MKGetCachedBid(iv);
                if (b.length) return b;
            }
        }
    }
    // 策略2：沿祖先链向上找 SBIconView（极少数层级差异时兜底）
    UIView *a = label;
    while (a) {
        if (ivCls && [a isKindOfClass:ivCls]) {
            SBIconView *iv = (SBIconView *)a;
            if (MKIsFolderIcon(iv)) {
                id fIcon = [iv icon];
                if (fIcon) return [NSString stringWithFormat:@"__folder__%p", fIcon];
            }
            NSString *b = MKGetCachedBid(iv);
            if (b.length) return b;
        }
        a = a.superview;
    }
    // v2.0.7: 几何兜底 —— 关联键丢失 + 层级查找失败时，反解 label 所属 SBIconView 取 bid。
    // 图标 bid 由 MKGetCachedBid 独立缓存（不依赖 label），即便 label 对象被重建也能稳定命中，
    // 使源级 setHidden:/setAlpha: hook 在动画瞬态仍能把名字压下去（根治关合末尾名称闪现/重叠残留）。
    UIView *owner = MKIconViewForLabel(label);
    if (owner) {
        if (MKIsFolderIcon((SBIconView *)owner)) {
            id fIcon = [(SBIconView *)owner icon];
            if (fIcon) return [NSString stringWithFormat:@"__folder__%p", fIcon];
        }
        NSString *b = MKGetCachedBid((SBIconView *)owner);
        if (b.length) return b;
    }
    return nil;
}

// v2.0.66.108: 容器无关实时藏名反查 —— 复用 MKLabelToBid 的反查链(SBIconView 直接持有指针 /
// 兄弟 / 祖先 / 几何 MKIconViewForLabel), 但【不要求 bid ∈ sHiddenBids】, 改判 MKIsAppRunning(bid)。
// 针对 dock/关文件夹缩略图/负一屏 label 从没进过 MKUpdate → 不在 sHiddenBids → 源级钩子全不认的死穴。
static NSString *MKRunningBidForLabel(UIView *label) {
    if (!label || !MKHideNamesForView(label)) return nil;
    Class ivCls = MKSBIconViewClass();
    if (!ivCls) return nil;
    NSString *(^bidOf)(UIView *) = ^NSString *(UIView *v){
        if (!v || ![v isKindOfClass:ivCls]) return nil;
        SBIconView *siv = (SBIconView *)v;
        if (MKIsFolderIcon(siv)) { id f = [siv icon]; return f ? [NSString stringWithFormat:@"__folder__%p", f] : nil; }
        return MKGetCachedBid(siv);
    };
    NSString *b = nil;
    UIView *ivForLabel = MKLabelOwnerIV(label);
    if (ivForLabel && (UIView *)objc_getAssociatedObject(ivForLabel, &kMKLabelKey) == label) {
        b = bidOf(ivForLabel);
    }
    if (!b.length) {
        UIView *p = label.superview;
        if (p) for (UIView *s in p.subviews) { if ((b = bidOf(s)).length) break; }
    }
    if (!b.length) { UIView *a = label; while (a) { if ((b = bidOf(a)).length) break; a = a.superview; } }
    if (!b.length) { UIView *owner = MKIconViewForLabel(label); if (owner) b = bidOf(owner); }
    if (b.length && ![b hasPrefix:@"__folder__"] && MKIsAppRunning(b)) return b;
    return nil;
}

// ─── v2.0.66.12 的几何串名探针(MKStrayNameProbe) 已随 .71 诊断清除一并删除 ───
// 仍成立的约束: 回收复用窗口会清掉 kMKLabelIconKey/kMKLabelBidKey → 任何「靠 owner 指针
// 关联」的判定在复用后必失准。label 归属一律走 MKIconViewForLabel 几何反解 /
// MKForeignContainerCtx 容器判定，不要重新引入关联键依赖。

// v2.0.66.12: 判定 label 父链是否落在「已知非标准图标槽」容器；命中返回 ctx 串(否则 nil)。
// 覆盖 Dock 与负一屏 Today/Widget 宿主；主屏标准图标槽(SBIconListView 等)不在其列，本就显示名称不可误报。
static BOOL MKLabelInHomeGrid(UIView *label); // v2.0.66.25: 前向声明(定义见下方) —— 守卫: 主屏网格内 label 绝不判 foreign
// v2.0.66.25: 增补 SBFFocusIsolationView -> TODAY(本机实测负一屏 widget 挂在 SBFFocusIsolationView 内, 无独立 SBTodayView);
// 并加 MKLabelInHomeGrid 守卫 —— 主屏图标网格(含文件夹)内 label 直接返回 nil, 杜绝误杀正常图标名。
// v2.0.66.37: 零分配化(class_getName+strstr/strncmp, 对齐 MKLabelInHomeGrid/MKLabelInDock);
// Dock 判定统一为 strstr(cn,"Dock")(与 MKLabelInHomeGrid 一致), 杜绝两函数口径不一导致漏藏。
static NSString *MKForeignContainerCtx(UIView *label) {
    if (MKLabelInHomeGrid(label)) return nil; // 在主屏网格内 -> 不是 foreign, 不误杀正常名称
    UIView *p = label.superview;
    while (p) {
        const char *cn = class_getName([p class]);
        if (strstr(cn, "Dock"))                   return @"DOCK";
        if (strncmp(cn, "SBToday", 7) == 0)       return @"TODAY";
        if (strncmp(cn, "SBDashboard", 11) == 0)  return @"DASHBOARD";
        if (strncmp(cn, "SBWidget", 8) == 0)      return @"WIDGET";
        if (strstr(cn, "SBFFocusIsolationView"))  return @"TODAY"; // v2.0.66.25: 负一屏宿主(本机 SBIconContentView 内, 无 SBTodayView)
        p = p.superview;
    }
    return nil;
}

// ─────────────────────────────────────────────────────────────────────
// v2.0.66.89 【角标模式擦名许可 —— 唯一谓词】
// ─────────────────────────────────────────────────────────────────────
// .88 只删了「角标专属分支里带 MKViewInFolderThumb 字样」的 5 处, 用户实机结果是
// 「文件夹名闪的次数少很多, 但还是会」。复盘发现漏了一整类:
//   两模式共用、只挂恒真 MKFixStrayNames()、按 dock/owner 判据擦名, 代码里【没有
//   MKViewInFolderThumb 字样】, 却照样能命中文件夹缩略图 label 或动画中被重父的 label。
// 按 .88 的 grep 口径永远搜不到它们 → 修一半。
//
// 【排查铁律】判断「谁还在擦名」不能按判据函数名搜, 必须枚举【所有对 label 写
//   hidden=YES / alpha=0 / layer.opacity=0 的点】, 逐点问两句:
//     ① 角标模式下这条路可达吗?  ② 可达时它擦的是不是一个【本该可见】的名字?
//   判据函数的名字 ≠ 它实际能命中的视图集合(MKForeignContainerCtx 对 dock 内的文件夹
//   缩略图返回 "DOCK", 名字里根本看不出这层)。
//
// 本谓词把散落判据收敛成一处, 语义 = 「角标模式下, 这个 label 所在位置是否允许我们擦掉」:
//   · 允许: 该位置【原生就不显示名字】(dock / 负一屏 / widget) → 出现可见 label = 100% 非法;
//   · 禁止: 该位置存在 compositor 快照 / crossfade 通道 → 我们改 live 改不了快照,
//           「擦掉」本身就是闪源(.88 快照通道铁律)。文件夹缩略图属此类。
//
// ⚠️ 注意此处 MKViewInFolderThumb 是【擦名豁免条件】, 不是擦名触发器 ——
//    与 layoutSubviews 里那条「别把 MKViewInFolderThumb 加回来」的警示注释【不冲突】:
//    那条警告的是「把它当触发器加回去会让擦名复活」, 这里是拿它当 return NO 的守卫。
//    改动此函数前请先读懂这两者方向相反, 勿再来回翻烧饼。
static BOOL MKViewInFolderThumb(UIView *v);   // v2.0.66.89: 前向声明上移(定义见 ~L2670, 本谓词与 MKDockStrayHide 都在其之前)
// v2.0.66.94 【热路径短路 —— 纯布尔恒等变换, 语义零变化】
// 本谓词被 layoutSubviews 那条每帧 stray 块对【每个图标每帧】调用一次(角标模式下前置的
// hidden/alpha 预筛恒不早退, 因为角标模式所有 label 都可见)。原求值顺序:
//     MKViewInFolderThumb(v)            → 走【整条】祖先链到 root 才能返回 NO
//     → MKForeignContainerCtx(v)        → 内部 MKLabelInHomeGrid 再走一趟
// 主屏图标(绝大多数)两趟都白走。
// 而 MKForeignContainerCtx 的第一行就是 `if (MKLabelInHomeGrid(label)) return nil;`,
// 即 InHomeGrid ⟹ ctx == nil ⟹ 本谓词恒为 NO(与 thumb 取值无关) —— 于是把 InHomeGrid
// 提到最前面做早退, 结果【逐位相同】(`!thumb && ctx` 里 ctx 为 nil 时 thumb 是无关项),
// 但主屏图标从「整链 + 部分链」降为「一趟部分链」(命中 SBIconListView 即返回)。
// dock / 负一屏 / dock 内文件夹缩略图仍走原顺序, thumb 豁免守卫(.88/.89 快照通道铁律)完整保留。
//
// ⚠️ 刻意【不做】「superview 指针 → 判定结果」缓存: 失效点太多(翻页/文件夹开合/回收复用/
//    旋转/重父动画), 漏一个就等于按过期结论擦名或漏擦, 属于本工程反复踩过的那类坑;
//    而恒等变换已拿掉主要开销, 不值得为剩下的部分引入失效风险。
static BOOL MKBadgeMayEraseName(UIView *v) {
    if (!v) return NO;
    if (MKLabelInHomeGrid(v)) return NO;          // 快路径: 主屏网格 → ctx 必为 nil → 恒 NO
    if (MKViewInFolderThumb(v)) return NO;        // 快照通道 → 交还系统(.88/.89)
    return MKForeignContainerCtx(v) != nil;       // 内含 MKLabelInHomeGrid 守卫, 主屏网格名绝不误杀
}




// v2.0.66.13: MKBidOfIconView 废弃 —— 改用工程统一 MKGetCachedBid(走缓存+icon 取值+文件夹过滤, 比自写 [iv icon] 可靠, 修 parentBid 全 nil); 见 MKStrayNameProbe。



// 前向声明(定义见 MKInstallLabelHook 附近)
static BOOL MKClassIsSubclass(Class sub, Class c);




// v2.0.66.14: 判断 name label 是否处于「主屏图标网格」—— 祖先链含 SBIconListView 且该 list 在 SBHomeScreenView/SBFolder 之下。
// 用于揭示「负一屏/widget/App 资源库」等非法位置(这些位置无 SBIconListView 或 list 不在主屏层级), 让探针能抓到此前漏掉的负一屏串名(rd_log(145) 实测 0 命中)。
// v2.0.66.37: 零分配化(class_getName+strstr, 对齐 MKLabelInDock); Dock 判定与 MKForeignContainerCtx 统一为 strstr(cn,"Dock")。
static BOOL MKLabelInHomeGrid(UIView *label) {
    UIView *p = label.superview;
    while (p) {
        const char *cn = class_getName([p class]);
        if (strstr(cn, "SBIconListView")) {
            UIView *q = p.superview;
            while (q) {
                const char *qc = class_getName([q class]);
                if (strstr(qc, "SBHomeScreenView") || strstr(qc, "SBFolder")) return YES;
                if (strstr(qc, "Dock")) return NO;
                q = q.superview;
            }
            return NO; // 找到 list 但不在主屏/文件夹 → 非主屏(如 App 资源库)
        }
        if (strstr(cn, "Dock")) return NO;
        p = p.superview;
    }
    return NO; // 根本不在任何 SBIconListView 内(如负一屏 widget 区) → 非主屏
}

// v2.0.66.14: label 祖先链是否含 Dock 容器
static BOOL MKLabelInDock(UIView *label) {
    UIView *p = label.superview;
    while (p) {
        // v2.0.66.34-perf: class_getName()+strstr 零分配，替代 NSStringFromClass+containsString。
        // 本函数被 setIconLabelAlpha: hook 在每个非藏名 label 每帧调用，原写法每层祖先都分配一个 NSString。
        if (strstr(class_getName([p class]), "Dock")) return YES;
        p = p.superview;
    }
    return NO;
}

// v2.0.66.38: 物理位置判定补刀 —— 治「主屏 name label 漂到 dock 位置显示(祖先链/owner 仍指向主屏)」
// 这类 dock 串名靠祖先含 Dock 类名(MKLabelInDock/MKForeignContainerCtx)与关联 owner 跨图标(didMoveToSuperview)全不命中,
// 现有判定维度(类名祖先链)覆盖不到, 故改按「label 实际 window 坐标是否落在 dock 容器区域」判定。
// dock 容器(SBDockIconListView/SBDockView) frame 缓存于 sDockFrame, 仅在为空/刷新时现找(低频), 热路径只做 convertRect+比较。
static CGRect sDockFrame = {{0,0},{0,0}}; // 编译期常量初始化(不能用 CGRectZero: 它是 extern const, 非编译期常量)
static void MKUpdateDockFrame(void) {
    @try {
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            UIView *dock = MKFindDescendantView(w, @"SBFloatingDockIconListView");
            if (!dock) dock = MKFindDescendantView(w, @"SBDockIconListView");
            if (!dock) dock = MKFindDescendantView(w, @"SBDockView");
            if (dock) { sDockFrame = [dock convertRect:dock.bounds toView:nil]; return; }
        }
    } @catch (NSException *e) {}
}
static BOOL MKLabelPhysicallyInDock(UIView *label) {
    if (CGRectIsEmpty(sDockFrame)) MKUpdateDockFrame();
    if (CGRectIsEmpty(sDockFrame)) return NO;
    if (!label.window) return NO;
    CGRect r = [label convertRect:label.bounds toView:label.window];
    CGFloat midY = CGRectGetMidY(r);
    return midY >= CGRectGetMinY(sDockFrame) && midY <= CGRectGetMaxY(sDockFrame);
}

// v2.0.66.46: dock 串名【统一即时判定】—— 取代 v2.0.66.45 的独立全树扫描(MKDockBandSweep, 已删)。
// 根因复盘：v2.0.66.31 在 SBIconView.layoutSubviews 加的「每帧强制藏名」才是历史上「一出现就藏」的真身,
// 但它只认【祖先链含 Dock 类名】(MKLabelInDock) —— 那对应形态 A: 主屏 iconView 被回收去渲染 dock 槽, iconView 确实在 dock 子树里。
// 当前复发的是形态 B: label 仅【物理位置】被搬到 dock 纵带, 视图层级仍挂主屏(祖先链无 Dock 类名) → 祖先链判定永不命中,
// 于是唯一能被「父容器移动」触发的每帧路径整段跳过(父容器移动不会调 label 自己的任何 setter, 故 .38/.42 的 setter 钩子也抓不到)。
// v2.0.66.38 引入物理判定时只补了 label 自身三个 setter, 独独漏了这条每帧路径 —— 这就是 .38~.45 一路补丁仍复发的结构性缺口。
// 本函数把「祖先链」与「物理位置」两个维度合一, 供 layoutSubviews(每帧即时拦截) 与 MKRefreshAllIcons 的 BFS(事件兜底, 零额外遍历) 共用。
// 返回值 = 是否真 dock 图标(调用方应 return, 不走主屏逻辑); *outStray=YES 表示主屏图标 label 异常漂到 dock 且已被钉藏。
// 开销: 正常帧 = 一次 strstr(零分配) + 一次关联对象读; label 不可见即早退(运行中 App 全走这条); 仅「可见 label」才做一次 convertRect。
// ─── MKDockForeignProbe (v2.0.66.47「装眼睛」dock 串名专用埋点) 已随 .71 诊断清除删除 ───
// 保留结论: dock 串名随机复现(注销后数小时才一次), 验证周期以小时~天计 → 该分支若再装埋点,
// 必须「无门控必达 + 按上下文独立配额」(文件夹场景孤儿 label 会瞬间吃光共享配额)。

static BOOL MKDockStrayHide(SBIconView *iv, BOOL *outStray) {
    if (outStray) *outStray = NO;
    if (!iv) return NO;
    BOOL dockCtx = MKLabelInDock((UIView *)iv);   // 零分配: class_getName + strstr
    UIView *foreign = nil;
    UIView *lbl = MKGetCachedLabelEx(iv, &foreign);
    if (!lbl) {
        // v2.0.66.47 【闭合 8 版失败的机械缺口】原实现此处为 `if (!lbl) return dockCtx;` —— 零埋点静默退出。
        // 而 lbl==nil 的主因恰恰是 owner 校验失败 = 串名本身, 于是三层 dock 防线在真正案发的那一刻集体失效。
        //
        // default-deny 处置, 但严格【容器约束】(dockCtx 成立才动手), 绝不用物理纵带:
        //   · dock 原生不显示任何名称 → dock 容器内出现【任何可见 name label】= 100% 非法, 判定无误伤空间;
        //   · 失败模式退化为「dock 名字不显示」, 而 dock 本来就没名字 → 用户零感知;
        //   · 反之若按纵带(MKLabelPhysicallyInDock 只比 midY 不比 X)放开, 会波及主屏底行/文件夹/
        //     Spotlight, 误伤代价是「名字凭空消失」, 比串名更刺眼 —— 故此处坚决不用。
        BOOL acted = NO;
        if (dockCtx && foreign && !foreign.hidden && foreign.alpha > 0.01f) {
            // v2.0.65 配方(必须成对): 【清两枚过期键 + 藏】。
            // 只藏不清键 → 下一帧 owner 仍不符 → 再次进入本分支 → 每帧重入、永不收敛, 反而不如 v2.0.65;
            // 清键后 owner 回落为 nil, 下帧由 MKGetCachedLabelEx 正常绑定给真实属主并自动解钉(对称 restore)。
            MKSetLabelOwnerIV(foreign, nil);
            objc_setAssociatedObject(foreign, &kMKLabelBidKey,  nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            // v2.0.66.89 (S3b): 角标模式下若这个 label 属于【dock 里的文件夹缩略图】→ 只清键不藏。
            //   dockCtx 对 dock 文件夹的 mini SBIconView 恒真(祖先链含 SBDockIconListView),
            //   而缩略图有 compositor crossfade 快照通道 → 擦 live 就是闪源(.88 铁律)。
            //   清键仍必须做(否则 owner 校验永远失败, dock 串名无人纠正)。
            //   替换模式 MKHideNames() 恒真 → 短路走原路径, 行为一字不变。
            if (MKHideNamesForView(foreign) || !MKViewInFolderThumb(foreign)) {
                MKHideLabelView(foreign, nil, MKHideOptAlpha | MKHideOptOpaque | MKHideOptAnim);
                acted = YES;
                if (outStray) *outStray = YES;
            }
        }
        (void)acted;   // v2.0.66.89: 埋点(.71)移除后仅剩赋值; 显式消耗以免 -Werror 未使用告警
        return dockCtx;
    }
    BOOL hit = dockCtx;
    if (!hit) {
        // ★ v2.0.66.89 【S2】角标模式【不用物理纵带判定】★
        //   MKLabelPhysicallyInDock 只比较 midY ∈ [dock.minY, dock.maxY], 【横向全屏通吃】。
        //   本函数上方 L2266 的注释自己就写着「若按纵带放开, 会波及主屏底行/文件夹/Spotlight,
        //   误伤代价是名字凭空消失, 比串名更刺眼 —— 故此处坚决不用」, 而这里还是用了。
        //   替换模式下这笔账划得来: 名字本就要藏, 误伤退化成「本来也要藏」。
        //   角标模式下方向完全相反: 名字本该显示, 误伤 = 名字凭空消失 / 动画期间闪。
        //   典型命中: 文件夹在底行、或关闭动画收缩轨迹掠过 dock 纵带。
    //   顺带一笔性能账: 角标模式所有 label 可见 → 下面 `hidden||alpha<=0.01` 早退失效
    //   → 每图标每帧都做一次 convertRect + 纵带比较(layoutSubviews 每帧调本函数)。
    //   另: sDockFrame 会在旋转时被清空(见 ctor 里的 UIDeviceOrientationDidChange 观察者, .39 加),
    //   但那是【设备朝向】通知而非界面几何通知 —— 平放/翻面也发, 而 iPad 分屏这类真几何变更不发,
    //   故横屏纵带仍有短暂错位窗口(下次 MKUpdateDockFrame 惰性重算才纠正)。角标模式一并免疫。
    //   (v2.0.66.93 修正: 此处原注释写「sDockFrame 只在为空时刷新、转屏后不失效」, 与 .39 起的
    //    旋转清缓存实现直接矛盾, 会把后来人引向错误结论 —— 已按代码现状改写。)
        //   ⚠️ 这【不是死码】: MKDockStrayHide 是两模式共用函数, 不在 `if (!MKHideNames())` 分支内。
        if (!MKHideNamesForView((UIView*)iv)) return NO;                     // 角标模式: 只认真 dock 子树(dockCtx), 纵带一概不管
        if (lbl.hidden || lbl.alpha <= 0.01f) return NO;   // 已不可见 → 无需判定(最常见早退路径)
        if (!MKLabelPhysicallyInDock(lbl)) return NO;      // 物理不在 dock 纵带 → 正常主屏标签, 放行
        hit = YES;
        if (outStray) *outStray = YES;
    }
    // v2.0.66.89 (S3b): 同上 —— 角标模式豁免 dock 内文件夹缩略图(快照通道)。
    if (hit && (!lbl.hidden || lbl.alpha > 0.0f) && (MKHideNamesForView(lbl) || !MKViewInFolderThumb(lbl))) {
        MKHideLabelView(lbl, nil, MKHideOptAlpha | MKHideOptOpaque | MKHideOptAnim);
    }
    return dockCtx;
}


// v2.0.66.21: 暴力 dump —— 不再猜负一屏容器类名(SBDock/SBToday/SBWidget/SBDashboard/TodayView), 改结构判定:












// v1.6.86: 源头级强制隐藏核心 —— 每类独立保存原始 IMP（用类名做 key，避免多类共享同一指针）。
// 关键修复：iOS 16.4.1 图标名字标签的真实类是 SBIconLegibilityLabelView
// （日志 FICON-LABEL cls=SBIconLegibilityLabelView 证实）；原 v1.6.85 只尝试
// SBIconListLabel / SBIconLabelView，二者在本机均不存在 → lbl=nil → 直接 return →
// 钩子从未安装 → 名字与圆点重叠 race、关文件夹名称闪现、文件夹缩小内层 app 名称闪现 三症全在。
// 故改为：枚举全部已知标签类名 + 各自子类树，全部 setHidden:/setAlpha: 替换。
static NSMutableDictionary *sOrigSetHiddenByClass = nil;
static NSMutableDictionary *sOrigSetAlphaByClass  = nil;
static NSMutableDictionary *sOrigDidMoveToWindowByClass = nil; // v2.0.7: didMoveToWindow: 原始 IMP（创建点拦截用）
static NSMutableDictionary *sOrigDidMoveToSuperviewByClass = nil; // v2.0.65: didMoveToSuperview: 原始 IMP（回收复用清过期属主关联用）
// v2.0.66.34-perf: 上述 NSString 字典的零分配镜像——以 Class 指针为键(指针相等、不 retain/release)，
// 供 MKResolveOrigIMP 在【每个 label hook 调用】时 O(1) 取回 orig IMP, 省掉原 while 链里每层 NSStringFromClass 的分配。
// hook 安装期(MKHookOneLabelClass)随 NSString 字典一起填充; NSString 字典保留作兜底。
static CFMutableDictionaryRef sOrigSetHiddenByClassCF = NULL;
static CFMutableDictionaryRef sOrigSetAlphaByClassCF = NULL;
static CFMutableDictionaryRef sOrigDidMoveToWindowByClassCF = NULL;
static CFMutableDictionaryRef sOrigDidMoveToSuperviewByClassCF = NULL;
static CFMutableDictionaryRef sOrigSetIconLabelAlphaByClassCF = NULL; // v2.0.66.34-perf: 第 5 个 hook(setIconLabelAlpha:) 的零分配镜像
// v2.0.66.78 (A1): 原第 6/7 个 hook(setFrame:/setCenter:) 的 IMP 镜像容器已删除 ——
// β2 起这两个 hook 的唯一有效逻辑被 if(NO) 关掉(形态 B 改由 MKDockStrayHide 每帧 owner 校验兜底),
// hook 体退化为纯透传; setFrame:/setCenter: 是布局最热路径, 整棵 label 子类树每次布局白过两次 trampoline。
// 本版按 β3 原定计划整体摘除(hook 函数 + 安装码 + 容器), 运行期行为严格等价 .75。

// v2.0.12: 原 MKLabelHostInFolder() 已删除——v2.0.9 用它实现「关合窗口内对文件夹内 label 让步原生」，
// 而 v2.0.12 已撤销该让步(关合窗口内文件夹内 label 一律强藏,见 MKSetHiddenHook/MKSetAlphaHook/
// MKLabelDidMoveToWindowHook/主路径 mustHide 四处撤销)。该函数已无调用点,留之则 -Werror unused-function 编不过,故删。
// v2.0.41: 关文件夹窗口内,iOS 试图复显运行 App label 时记一笔(无论 bid 能否解析),
// 定位「末拍闪一下」到底走哪条 setter / 是否落在我们 hook 的拦截判据里。gate 在 sFlashWindow。
static void MKFadeInFolderIndicatorIfClosing(UIView *ind); // v2.0.43: 关窗期文件夹缩略图运行点淡入(消除瞬现)
// v2.0.66.1: 文件夹缩略图上下文判定 + 缩略图迷你图标 bid 解析（精准修关窗缩略图运行 App 名称/指示器闪现）
static BOOL MKViewInFolderThumb(UIView *v);
static NSString *MKFolderThumbBid(UIView *v);
// v2.0.66.10: 泛化外来源容器串名探针（定义见 MKLabelToBid 之后）
static NSString *MKForeignContainerCtx(UIView *label);

// v2.0.52: 抽自四个 label hook 的「沿继承链解析原始 IMP」重复（防类簇递归/坏 orig）。
// 返回解析到的原始 IMP（void* 桥接，调用方按自身签名转型）；byClass 为 nil 时返回 NULL。
// 注：沿用原 NSStringFromClass(c) 查表（保持行为一致；若要压 per-call 分配可改 class_getName+strstr，属独立 perf 议题）。
static void *MKResolveOrigIMP(NSMutableDictionary *byClass, CFMutableDictionaryRef byClassCF, id self) {
    if (!byClass) return NULL;
    Class c = object_getClass(self);
    // v2.0.66.34-perf: 零分配快路径——CFDictionary 以 Class 指针为键, CFDictionaryGetValue 不分配任何对象,
    // 直接命中(绝大多数情况: self 的具体类就是被 hook 的类, 一次查中)。仅在快路径缺失时回退 NSString 字典(兼容老逻辑)。
    if (byClassCF) {
        void *imp = (void *)CFDictionaryGetValue(byClassCF, (const void *)c);
        if (imp) return imp;
        Class s = class_getSuperclass(c);
        while (s) {
            imp = (void *)CFDictionaryGetValue(byClassCF, (const void *)s);
            if (imp) return imp;
            s = class_getSuperclass(s);
        }
        return NULL;
    }
    while (c) {
        NSValue *v = [byClass objectForKey:NSStringFromClass(c)];
        if (v) return [v pointerValue];
        c = class_getSuperclass(c);
    }
    return NULL;
}

// v2.0.52: 抽自 MKSetHiddenHook / MKSetAlphaHook 的核心藏名判据（两 hook 此段逐字相同）。
// 判据：label 的 bid∈sHiddenBids（hasBid）或 指针弱键表 sHiddenLabelToBid 命中（inMap）任一成立即藏名。
// v1.6.99: 一旦命中即写回直接关联键(使「该 label 属于需藏名 bid」标记自持) + 掐掉关合动画挂的
//   opacity CAAnimation（presentation layer 无视 opacity=0 把名字画出来的真凶），根除关文件夹缩回/
//   主屏偶发重叠的瞬态复显闪现(第④/①点)。v2.0.7+GAP-FIX: 凭指针弱键兜底偶发重叠(第1点)。
// outMapOnly: 仅经指针弱键命中(直接 bid 未中) —— 对应原 OVERLAP-GAP 诊断条件 !hasBid && inMap。
// 返回 useBid（非 nil = 该藏名）；具体「压制复显」由调用方据自身语义执行(setHidden 改 hidden / setAlpha 改 a 后调 orig)。
static NSString *MKShouldHideLabel(UIView *label, NSString *bid, BOOL *outMapOnly) {
    // v2.0.66.80: 角标模式不抢名字位置 → 源头切断所有藏名判定（名字永不藏）
    // v2.0.66.114: 改为【只有替换模式才藏名】—— 其余模式同样不写 label, 一并豁免。
    // v2.0.66.121: 混搭模式 —— 逐 icon 判据: 仅该 label 所属分区(主屏/Dock/文件夹)的模式为替换才从源头切断。
    // v2.0.66.149: 统一口径(原: 反解失败时 MKSectionForIconView(nil) 静默当主屏, 与 MKHideNamesForView 的兜底不一致)。
    {
        BOOL known = YES;
        NSString *probeBid = bid.length ? bid : (sHiddenLabelToBid ? [sHiddenLabelToBid objectForKey:(id)label] : nil);
        MKLocationMode lm = MKModeForLabel(label, probeBid, &known);
        if (known ? (lm != MKLocationReplace) : !MKAnySectionReplaces()) return nil;
    }
    NSString *mapBid = (sHiddenLabelToBid ? [sHiddenLabelToBid objectForKey:(id)label] : nil);
    // β5: 清过期弱键关联 —— label 对象被跨 icon 复用(同指针不释放)而其当前实时 bid 已变为另一个
    // 有效 bid 时, 旧 mapBid 属回收残留; 此时不采信旧 mapBid 并清掉, 避免误藏/误判。
    // 仅当当前 bid 有效且与 mapBid 不同才清(瞬态 bid=nil 不误清, 与 MKGetCachedBid 回收清扫行为一致)。
    if (mapBid.length && bid.length && ![mapBid isEqualToString:bid]) {
        [sHiddenLabelToBid removeObjectForKey:(id)label];
        mapBid = nil;
    }
    BOOL hasBid = (bid && sHiddenBids && [sHiddenBids containsObject:bid]);
    BOOL inMap  = (mapBid.length && sHiddenBids && [sHiddenBids containsObject:mapBid]);
    if (hasBid || inMap) {
        NSString *useBid = hasBid ? bid : mapBid;
        MKAssocLabelBid(label, useBid);
        [label.layer removeAllAnimations];
        if (outMapOnly) *outMapOnly = (!hasBid && inMap);
        return useBid;
    }
    // v2.0.66.108: 容器无关实时藏名 —— sHiddenBids 推送收不到 dock/缩略图/负一屏 label,
    // 改走「label→SBIconView→SBIcon 反查 bid + 实时 MKIsAppRunning」纯函数判定, 绕开死穴。
    if (MKHideNamesForView(label)) {
        NSString *rbid = MKRunningBidForLabel(label);
        if (rbid.length) {
            MKAssocLabelBid(label, rbid);
            [label.layer removeAllAnimations];
            if (outMapOnly) *outMapOnly = NO;
            return rbid;
        }
    }
    if (outMapOnly) *outMapOnly = NO;
    return nil;
}

static void MKSetHiddenHook(id self, SEL _cmd, BOOL hidden) {
    // v2.0.66.138: 我们自己的写入 / 插件未启用 → 原样透传, 不判定、不记账
    if (sMKOurWrite || MKTweakInactive()) {
        void(*o0)(id,SEL,BOOL) = (void(*)(id,SEL,BOOL))MKResolveOrigIMP(sOrigSetHiddenByClass, sOrigSetHiddenByClassCF, self);
        if (o0 && o0 != (void(*)(id,SEL,BOOL))MKSetHiddenHook) {
            @try { o0(self, _cmd, hidden); } @catch (NSException *e) {}
        }
        return;
    }
    // v2.0.66.86: 角标模式不再整段透传 —— .85 的整段早退把「纠正 iOS 原生非法名字」
    // (dock 串名 / 缩略图闪名) 一起关掉了, 那是用户实机两症在角标模式下依旧复现的真因。
    // 现按职责拆两路: 替换模式走原全套(含我们主动藏名); 角标模式只走纠正路径。
    if (!MKHideNamesForView((UIView*)self)) {
        // 角标模式纠正路径: 仅当有人试图【显示】(hidden==NO) 时才判定, 已隐藏则零成本跳过。
        if (!hidden && MKFixStrayNames()) {
            @try {
                UIView *lbl = (UIView *)self;
                // v2.0.66.88: 【原①「文件夹缩略图网格擦名」分支已整段删除】
                // 用户实机证实角标模式下文件夹名仍在闪, 真因就是这一路: 我们擦掉 live label,
                // 但 iOS 开合文件夹的 compositor crossfade 快照里那个名字还在
                // → live/snapshot 不一致 = 闪。角标模式契约是「名字一律不动」, 文件夹名
                // 也属于名字, 擦它既违约又是闪源。交还系统: iOS 16 缩略图原生不显示名字
                // → 既不显也不闪; 若某状态原生要显示, 那也是原生行为, 不该我们插手。
                // ⚠️ 注意本块整体在 `if (!MKHideNames())` 内 = 角标模式专属分支,
                //    所以【不能】写成 `MKHideNames() && MKViewInFolderThumb(...)` —— 那是恒假死码。
                //
                // dock / 负一屏 / widget 容器内的图标名 —— 同为原生不显示的位置, 保留擦除
                // (未观察到闪, 且原生确实无名, 常显更难看)。
                // MKForeignContainerCtx 内含 MKLabelInHomeGrid 守卫, 主屏网格名绝不误杀。
                // v2.0.66.89 (S3): 改走 MKBadgeMayEraseName —— 它在 MKForeignContainerCtx 之上
                // 再加一道「快照通道豁免」, 覆盖【dock 里放了文件夹】的情形(其缩略图 mini label
                // 祖先含 SBDockIconListView → MKForeignContainerCtx 返 "DOCK" → 原判据照样擦 → 闪)。
                if (MKBadgeMayEraseName(lbl)) {
                    hidden = YES;
                    [lbl.layer removeAllAnimations];
                }
            } @catch (NSException *e) {}
        }
        void(*o)(id,SEL,BOOL) = (void(*)(id,SEL,BOOL))MKResolveOrigIMP(sOrigSetHiddenByClass, sOrigSetHiddenByClassCF, self);
        if (o && o != (void(*)(id,SEL,BOOL))MKSetHiddenHook) {
            @try { o(self, _cmd, hidden); }
            @catch (NSException *e) { RDLog(@"MKSetHiddenHook orig EXCEPTION: %@", e.reason); }
        }
        return;
    }
    BOOL mkInHidden = hidden;   // v2.0.66.136: 记下调用方原意, 用于判定「是否由我们翻转」
    @try {
        NSString *bid = MKLabelToBid((UIView *)self);
        // v2.0.3: 关文件夹窗口内有界定向诊断（仅 debug 开 + sFolderClosing 时）
        
        NSString *useBid = nil; BOOL mapOnly = NO;
        if ((useBid = MKShouldHideLabel((UIView *)self, bid, &mapOnly))) {   // v2.0.9 的「关闭动画窗口内让步原生」已在 v2.0.12 撤销：关合窗口内文件夹内 label 也强制藏名(不让步原生)，根治 sub-16ms settle 单帧闪现(第④点残留真凶)。证据 rd_log(63): FOLDER-CLOSE-VISIBLE=0 表明无 strobe 互搏，去掉安全。
            hidden = YES; // 有指示器 -> 名字必须隐藏，压制系统任何复显
            // v1.6.99: MKShouldHideLabel 已写回直接关联键 + 掐动画(标记自持，根除关文件夹缩回/主屏重叠闪现，详见 helper 注释)
            
            // v2.0.64: 删除原 REVEAL-ATTEMPT 分支 —— hidden 已在上行置 YES，!hidden 恒为 NO，该分支实际不可达(纯 debug 死代码)
        } else if (MKHideNamesForView((UIView*)self) && MKViewInFolderThumb((UIView *)self)) {
            // v2.0.66.1: 缩略图内运行 App 名称 label 经 setHidden: 复显时兜底钉藏(仅运行 App + 仅缩略图上下文)
            NSString *fb = MKFolderThumbBid((UIView *)self);
            if (fb.length && ((sHiddenBids && [sHiddenBids containsObject:fb]) || MKIsAppRunning(fb))) { // v2.0.66.109: 缩略图 mini 图标从未进 MKUpdate → 不在 sHiddenBids → 仅凭权威集必漏判 → 改判实时 MKIsAppRunning(文件夹合成 key 恒 NO, 不会误藏文件夹名)
                hidden = YES;
                MKAssocLabelBid((UIView *)self, fb);
                [((UIView *)self).layer removeAllAnimations];
            }
        } else if (MKHideNamesForView((UIView*)self) && MKForeignContainerCtx((UIView *)self)) {
            // v2.0.66.37: fctx 强制藏名补刀——foreign 容器(dock/负一屏/widget)名经 setHidden:NO 复显
            // (同窗口同 superview, didMoveToWindow/didMoveToSuperview 不触发)时在此压住; 零分配判定, 主屏/文件夹不受影响。
            // β2: 移除原 MKLabelPhysicallyInDock 物理纵带补刀(形态 B 改由 MKDockStrayHide 每帧兜底), 收敛 swizzle 面。
            hidden = YES;
            [((UIView *)self).layer removeAllAnimations];
        }
        // v2.0.66.136: 系统想显示、被我们压成隐藏 → 记所有权(日后只还这种)
        // v2.0.66.138: 按位记; 系统自己要藏(非我们的藏名写入) → 交还 hidden 位
        if (!mkInHidden && hidden) MKAddLabelOwned((UIView *)self, MKOwnHidden);
        else if (mkInHidden && !sMKOurHide) MKClearLabelOwned((UIView *)self, MKOwnHidden);
    } @catch (NSException *e) {}
    void(*orig)(id,SEL,BOOL) = (void(*)(id,SEL,BOOL))MKResolveOrigIMP(sOrigSetHiddenByClass, sOrigSetHiddenByClassCF, self);
    // v1.6.88: 终防自递归/坏 orig —— 若继承链查表误把 hook 自身当 orig 捕回（未来回归），
    // 调用它会无限递归直至栈爆崩；这里硬拒 hook 自身，物理上杜绝该类崩溃。
    if (orig && orig != (void(*)(id,SEL,BOOL))MKSetHiddenHook) {
        @try { orig(self, _cmd, hidden); }
        @catch (NSException *e) { RDLog(@"MKSetHiddenHook orig EXCEPTION: %@", e.reason); }
    }
}
static void MKSetAlphaHook(id self, SEL _cmd, CGFloat a) {
    // v2.0.66.138: 同 MKSetHiddenHook
    if (sMKOurWrite || MKTweakInactive()) {
        void(*o0)(id,SEL,CGFloat) = (void(*)(id,SEL,CGFloat))MKResolveOrigIMP(sOrigSetAlphaByClass, sOrigSetAlphaByClassCF, self);
        if (o0 && o0 != (void(*)(id,SEL,CGFloat))MKSetAlphaHook) {
            @try { o0(self, _cmd, a); } @catch (NSException *e) {}
        }
        return;
    }
    // v2.0.66.86: 同 MKSetHiddenHook —— 角标模式保留「纠正 iOS 原生非法名字」这一路,
    // 只有我们主动藏名那一路才随 MKHideNames() 关。见 MKFixStrayNames 注释。
    if (!MKHideNamesForView((UIView*)self)) {
        if (a > 0.0f && MKFixStrayNames()) {   // 仅当有人试图显示才判定, alpha<=0 零成本跳过
            @try {
                UIView *lbl = (UIView *)self;
                // v2.0.66.88: 原 MKViewInFolderThumb 分支已删除 —— 角标模式不擦文件夹缩略图名
                // (擦 live 但快照里有 → 闪, 见 MKSetHiddenHook 同款说明)。本块在
                // `if (!MKHideNames())` 内, 故【不可】改写成 `MKHideNames() && ...`(恒假死码)。
                // v2.0.66.89 (S3): 收敛到 MKBadgeMayEraseName —— 在 foreign 判据之上再加
                // 「快照通道豁免」, 覆盖【dock 里放了文件夹】时缩略图 label 仍被判 "DOCK" 而被擦的漏洞。
                if (MKBadgeMayEraseName(lbl)) {  // dock / 负一屏 / widget 原生无名, 保留擦除
                    a = 0.0f;
                    [lbl.layer removeAllAnimations];
                }
            } @catch (NSException *e) {}
        }
        void(*o)(id,SEL,CGFloat) = (void(*)(id,SEL,CGFloat))MKResolveOrigIMP(sOrigSetAlphaByClass, sOrigSetAlphaByClassCF, self);
        if (o && o != (void(*)(id,SEL,CGFloat))MKSetAlphaHook) {
            @try { o(self, _cmd, a); }
            @catch (NSException *e) { RDLog(@"MKSetAlphaHook orig EXCEPTION: %@", e.reason); }
        }
        return;
    }
    CGFloat mkInAlpha = a;   // v2.0.66.136
    @try {
        NSString *bid = MKLabelToBid((UIView *)self);
        // v2.0.3: 关文件夹窗口内有界定向诊断（setAlpha: 复显路径）
        
        NSString *useBid = nil; BOOL mapOnly = NO;
        if ((useBid = MKShouldHideLabel((UIView *)self, bid, &mapOnly))) {   // v2.0.12: 撤销 v2.0.9 关合窗口内让步原生(label 在文件夹内也强制藏名), 根治 sub-16ms settle 单帧闪现。详见 MKSetHiddenHook 同款注释。
            // v2.0.66.79 (A6): 原 CGFloat inA = a; 已删除 —— .41 的 REVEAL-ATTEMPT 诊断判据遗留,
            // 探针在 .71 移除后成为 write-only 死值。
            a = 0.0f; // 同上，压制 alpha 复显
            // v1.6.99: MKShouldHideLabel 已写回直接关联键 + 掐动画(标记自持，根除关文件夹缩回/主屏重叠闪现，详见 helper 注释)
            
            // v2.0.66-diag: 关窗内 iOS 经 setAlpha:>0 复显【任意图标(含非运行 app)】label 也记(REVEAL-ATTEMPT); useBid=nil 即非运行,可区分
            
        } else if (MKHideNamesForView((UIView*)self) && MKViewInFolderThumb((UIView *)self)) {
            // v2.0.66.1: 缩略图内运行 App 名称 label 经 setAlpha: 复显时兜底钉藏(仅运行 App + 仅缩略图上下文)
            NSString *fb = MKFolderThumbBid((UIView *)self);
            if (fb.length && ((sHiddenBids && [sHiddenBids containsObject:fb]) || MKIsAppRunning(fb))) { // v2.0.66.109: 缩略图 mini 图标从未进 MKUpdate → 不在 sHiddenBids → 仅凭权威集必漏判 → 改判实时 MKIsAppRunning(文件夹合成 key 恒 NO, 不会误藏文件夹名)
                a = 0.0f;
                MKAssocLabelBid((UIView *)self, fb);
                [((UIView *)self).layer removeAllAnimations];
            }
        } else if (MKHideNamesForView((UIView*)self) && MKForeignContainerCtx((UIView *)self)) {
            // v2.0.66.37: fctx 强制藏名补刀——foreign 容器(dock/负一屏/widget)名经 setAlpha:>0 复显
            // (同窗口同 superview, didMoveToWindow/didMoveToSuperview 不触发)时在此压住; 零分配判定, 主屏/文件夹不受影响。
            // β2: 移除原 MKLabelPhysicallyInDock 物理纵带补刀(形态 B 改由 MKDockStrayHide 每帧兜底), 收敛 swizzle 面。
            a = 0.0f;
            [((UIView *)self).layer removeAllAnimations];
        }
        // v2.0.66.138: 按位记(不再要求 !hidden —— hidden 往往正是我们先翻的, .136 因此漏记);
        //   系统自己置 0 → 交还 alpha 位
        if (mkInAlpha > 0.01f && a <= 0.0f) MKAddLabelOwned((UIView *)self, MKOwnAlpha);
        else if (mkInAlpha <= 0.01f && !sMKOurHide) MKClearLabelOwned((UIView *)self, MKOwnAlpha);
    } @catch (NSException *e) {}
    void(*orig)(id,SEL,CGFloat) = (void(*)(id,SEL,CGFloat))MKResolveOrigIMP(sOrigSetAlphaByClass, sOrigSetAlphaByClassCF, self);
    // v1.6.88: 终防自递归/坏 orig（见 MKSetHiddenHook 注释）
    if (orig && orig != (void(*)(id,SEL,CGFloat))MKSetAlphaHook) {
        @try { orig(self, _cmd, a); }
        @catch (NSException *e) { RDLog(@"MKSetAlphaHook orig EXCEPTION: %@", e.reason); }
    }
}

// v2.0.66.78 (A1): MKSetFrameHook / MKSetCenterHook 已整体删除(β3 收 swizzle 面)。
// 二者自 β2 起 if(NO) 死分支化, 仅剩透传 orig; 形态 B(主屏 label 漂到 dock 位置)由
// MKDockStrayHide 每帧 owner 校验兜底, 与本 hook 无依赖关系。删之运行期零行为变化。

// v2.0.7: 创建点拦截 —— label 一旦进入 window（新建/重父/动画层迁入）即刻检查归属，
// 若其所属图标 bid∈sHiddenBids 则立刻 hidden + 种回关联键。这堵死「新建对象无关联键、
// 且此刻 setHidden: 尚未被调用（或层级查找失败）」那一帧的复显，正是 FICON 周期性
// 重抓 (FICON-LABEL label=YES 重复 40 次) 与关合末尾闪现的根。先于系统任何显示路径生效。
static void MKLabelDidMoveToWindowHook(id self, SEL _cmd) {
    // 先调原始实现，把 label 真正挂上 window
    // v2.0.7+CI-FIX: didMoveToWindow 无参，原始 IMP 签名为 (void(*)(id,SEL))。
    // iOS14+ SDK 中 IMP typedef 为 void(*)(void)（声明 0 个参数），
    // 若用 IMP 类型声明 orig 再 orig(self,_cmd) 调用会触发 -Werror
    // 「too many arguments to function call, expected 0, have 2」。故显式声明函数指针类型。
    void (*orig)(id, SEL) = (void(*)(id,SEL))MKResolveOrigIMP(sOrigDidMoveToWindowByClass, sOrigDidMoveToWindowByClassCF, self);
    if (orig) {
        @try { orig(self, _cmd); }
        @catch (NSException *e) { RDLog(@"MKLabelDidMoveToWindowHook orig EXCEPTION: %@", e.reason); }
    }
    @try {
        if (MKTweakInactive()) return;   // v2.0.66.138: 插件未启用 → 不干预
        // v2.0.66.86: .85 在此整段早退 → 角标模式下 foreign 容器(dock/负一屏/widget)的
        // 「进 window 创建点纠正」也一起没了。现拆两路: 角标模式只走纠正, 不走主动藏名。
        if (!MKHideNamesForView((UIView*)self)) {
            if (!MKFixStrayNames()) return;
            UIView *lbl0 = (UIView *)self;
            if (!lbl0.window || lbl0.alpha <= 0.0f || lbl0.hidden) return;  // 不可见 → 无需纠正
            // v2.0.66.88: 原为 `MKViewInFolderThumb(lbl0) || MKForeignContainerCtx(lbl0)`。
            // 角标模式下【不再】擦文件夹缩略图名(擦 live 但快照里有 → 闪, 见 MKSetHiddenHook
            // 同款说明); 这里是第 4 个同类擦点, 不一并短路的话前三处的修复会被它抵消。
            // v2.0.66.89 (S3): 同样收敛到 MKBadgeMayEraseName(见 MKSetAlphaHook 同款说明)。
            if (MKBadgeMayEraseName(lbl0)) {
                MKHideLabelView(lbl0, nil, MKHideOptAlpha | MKHideOptAnim);
            }
            return;
        }
        UIView *lbl = (UIView *)self;
        // 只在「已进 window 且当前可见」时检查；移除(window=nil)不处理
        if (lbl.window && (lbl.alpha > 0.0f)) {   // v2.0.40: 放宽——覆盖半残态(hidden=YES 但 alpha>0), 旧 !lbl.hidden 把 rd_log(168) CLOSE-TAIL lbl(h=1 a=1.00) 漏过   // v2.0.12: 撤销 v2.0.9 关合窗口内文件夹内 label 让步原生(label 一进 window 即刻强藏, 根除 sub-16ms settle 单帧闪现); 详见 MKSetHiddenHook 同款注释。
            // v2.0.41: 关窗内 label 进 window 即带名可见(属运行 App)时记一笔(REVEAL-ATTEMPT)
            
            NSString *bid = MKLabelToBid(lbl); // v2.0.7: 含几何兜底，瞬态也能解出
            if (bid && sHiddenBids && [sHiddenBids containsObject:bid] && MKHideNames()) {
                MKHideLabelView(lbl, bid, MKHideOptAlpha | MKHideOptOpaque | MKHideOptAnim | MKHideOptAssoc); // v2.0.17: 新建 label 进 window 即刻掐动画(.132 收敛入 helper)
            }
            // v2.0.66.25: foreign 容器(dock/负一屏/widget)内出现的图标名 label —— 这些位置本不显示名称。
            // 在「进 window 创建点」即强制藏名, 先于系统任何显示路径, 灭亚秒级闪现; 此前仅 MKStrayNameProbe 的 if(ctx)
            // 于 setHidden/setAlpha/1s 轮询时藏, 漏掉「直接 addSubview 进已可见父视图」(不调 setHidden/setAlpha)的显形路径。
            NSString *fctx = MKForeignContainerCtx(lbl);
            if (fctx && MKHideNames()) {
                MKHideLabelView(lbl, nil, MKHideOptAlpha | MKHideOptAnim);
            }
        }
    } @catch (NSException *e) {}
}

// v2.0.65: 回收复用兜底 —— label 被 iOS 跨槽位复用到「不同图标」时（Dock 串台根因），
// 其残留的 kMKLabelIconKey（旧属主指针）未及时清掉 → MKLabelToBid 解析到过期属主 →
// 外来文字被放行显示在 Dock 上。本 hook 在 superview 变更的「源头」校验属主：
// 若真实当前属主(realIV, 经 MKIconViewForLabel 几何反解) 与存储旧属主不符 → 清掉两枚过期键 +
// 立即隐藏该 label（其文字属旧属主，不该出现在新槽位）。清键后 MKLabelToBid 自然回落到真实
// iv → 运行 App 槽位走既有藏名逻辑稳藏；瞬态动画(superview 链暂不可达 realIV) 与同图标内部
// 重排(realIV==旧属主) 均不触发，零碰决策逻辑/orig IMP 解析。
static void MKLabelDidMoveToSuperviewHook(id self, SEL _cmd) {
    // 先调原始实现，把 label 真正换到新 superview（此后 self.superview 即新父）
    void (*orig)(id, SEL) = (void(*)(id,SEL))MKResolveOrigIMP(sOrigDidMoveToSuperviewByClass, sOrigDidMoveToSuperviewByClassCF, self);
    if (orig) {
        @try { orig(self, _cmd); }
        @catch (NSException *e) { RDLog(@"MKLabelDidMoveToSuperviewHook orig EXCEPTION: %@", e.reason); }
    }
    @try {
        // v2.0.66.86: 本 hook 的两件事都属「纠正 iOS 原生行为」, 与我们是否抢名字位无关:
        //   ① 跨图标复用清过期键(dock 串名的源头级防线) ② foreign 容器内藏非法名。
        // .85 在此整段早退 = 角标模式下 dock 串名源头防线全失。现改为两模式共用同一段,
        // 门控从 MKHideNames() 换成 MKFixStrayNames()。
        if (!MKFixStrayNames()) return;
        UIView *lbl = (UIView *)self;
        UIView *storedOwner = MKLabelOwnerIV(lbl);
        if (!storedOwner) return; // 全新 label（kMKLabelIconKey 尚未/已被清）→ 非复用串台，不处理
        // v2.0.66.4: 改「祖先链属主判定」替代几何反解(MKIconViewForLabel) —— 灭 Dock 串名。
        // 旧判据 realIV=MKIconViewForLabel(lbl) 在 Dock 横向紧凑排布下歧义(相邻槽位中心距≤图标宽)，
        // 常误判隔壁槽位=旧属主 → realIV==storedOwner → 守卫漏触发 → 旧属主键残留 → Dock 串名。
        // 现直接查 storedOwner 是否仍在 label 当前 superview 祖先链中：不在 ⇒ 必为跨图标复用
        // (被 iOS 复用到别的槽位) → 清过期键 + 隐藏；在 ⇒ 同图标内部重排/未动 → 不触发。
        // 瞬态 detach(storedOwner 不在链中且新属主也取不到, curIV==nil) → 不触发，等 reattach 后
        // 由层级/几何兜底，与原 if(realIV && ...) 安全语义一致。
        Class ivCls = MKSBIconViewClass();
        UIView *curIV = nil;
        UIView *a = lbl.superview;
        while (a) { if (ivCls && [a isKindOfClass:ivCls]) { curIV = a; break; } a = a.superview; }
        if (curIV && curIV != storedOwner && MKFixStrayNames()) {
            // 真·跨图标复用：旧属主(如文件夹/其它 app)文字串到新槽位 → 清过期键 + 隐藏
            // v2.0.66.86: 门控由 MKHideNames() 改 MKFixStrayNames() —— 这是纠正 iOS 的回收复用,
            // 与我们抢不抢名字位无关; 角标模式也必须清键, 否则 MKGetCachedLabelEx 的 owner 校验
            // 会一直失败 → dock 串名无人纠正(用户实机 .85 dock 问题依旧的直接原因之一)。
            //
            // ★ v2.0.66.89 【S1 —— 本轮头号修复】把「清过期键」与「藏名」两件事拆开 ★
            //   原实现两件事写在同一个 if 里, 而它【既不判容器、也不判模式】:
            //   任何 label 换到「与 storedOwner 不同的 SBIconView」下就直接藏掉。
            //   本函数注释自陈的触发场景恰恰是文件夹开合 ——
            //     · MKGetCachedLabelEx(L875) 无条件写 kMKLabelIconKey → 角标模式 storedOwner 同样有值;
            //     · iOS 关文件夹缩回时把内层 App 的 label 临时重父到动画层(见 MKLabelToBid/2.0.3 注释);
            //     · 文件夹缩略图的 mini SBIconView 高频回收复用;
            //   → curIV != storedOwner 在动画窗口内几乎必然成立 → 我们在 crossfade 期间擦掉一个
            //     【本该可见】的名字 → live(无名) vs snapshot(有名) = 用户看到的闪。
            //   这是 .88 修完后残留闪名的主因, 且【与文件夹放在哪一行无关】。
            //
            //   两件事的语义完全不同, 必须分开门控:
            //     · 清过期键 = 真·纠正 iOS 回收复用(dock 串名源头防线, MKGetCachedLabelEx 的
            //       owner 校验依赖它) → 【无条件保留, 两模式都做】;
            //     · 藏名     = 干预 → 替换模式照旧(MKHideNames() 恒真短路, 行为一字不变);
            //                  角标模式仅在 MKBadgeMayEraseName 许可的位置(dock/负一屏/widget)才藏。
            MKSetLabelOwnerIV(lbl, nil);
            MKAssocLabelBid(lbl, nil);
            if (MKHideNamesForView(lbl) || MKBadgeMayEraseName(lbl)) {
                MKHideLabelView(lbl, nil, MKHideOptAlpha);
            }
        }
        // v2.0.66.25: foreign 容器(dock/负一屏/widget)内图标名 label 在 superview 变更点也强制藏名,
        // 覆盖「仅换父、window 不变」的显形路径(与 didMoveToWindow 双保险, 灭亚秒级闪现);
        // 守卫在 MKForeignContainerCtx 内(MKLabelInHomeGrid)确保主屏网格名不被误杀。
        // v2.0.66.89 (S3): 判据由裸 MKForeignContainerCtx 换成 MKBadgeMayEraseName ——
        //   dock 里【放了文件夹】时, 其缩略图 mini label 的祖先链是
        //   SBIconView(mini) → SBFolderIconImageView → SBIconView(folder) → SBDockIconListView,
        //   而 strstr("SBDockIconListView","SBIconListView") 不匹配("SB" 后面是 "Dock")
        //   → MKLabelInHomeGrid 返 NO → MKForeignContainerCtx 返 "DOCK" → 缩略图照样被擦 → 闪。
        //   替换模式经 MKHideNames() 短路走原判据, 行为一字不变。
        if (MKHideNamesForView(lbl) ? (MKForeignContainerCtx(lbl) != nil) : MKBadgeMayEraseName(lbl)) {
            MKHideLabelView(lbl, nil, MKHideOptAlpha | MKHideOptAnim);
        }
    } @catch (NSException *e) {}
}

// v2.0.66.1: 仅命中「文件夹图标缩略图(SBFolderIconImageView 网格)」子树内的视图(迷你图标 SBIconView 或其名称 label)。
// 关键：用 EXACT class 匹配(非 strstr "FolderIcon")，刻意排除文件夹自身名 label——
// 该 label 挂在 SBFolderIcon 容器下、并不在 SBFolderIconImageView 内，故不会被误命中(避免 2.0.81 的过藏回归)。
// 打开文件夹(SBFolderView/SBFloatyFolderScrollView)内的迷你图标不在 SBFolderIconImageView 内 → 不受影响(不动 ②)。
static BOOL MKViewInFolderThumb(UIView *v) {
    if (!v) return NO;
    @try {
        static Class sThumbCls = Nil, sThumbCls2 = Nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            sThumbCls  = NSClassFromString(@"SBFolderIconImageView");
            sThumbCls2 = NSClassFromString(@"SBIconFolderImageView");
        });
        UIView *a = v.superview;
        while (a) {
            if ((sThumbCls && [a isKindOfClass:sThumbCls]) ||
                (sThumbCls2 && [a isKindOfClass:sThumbCls2])) return YES;
            a = a.superview;
        }
    } @catch (NSException *e) {}
    return NO;
}

// v2.0.66.87 (B2): 角标模式下 label 的【条件恢复】—— 替代原先三处无条件写回。
//
// 原实现（.80~.86）在角标模式下把 label 显式写成 hidden=NO / alpha=1 / opacity=1 /
// opaque=YES + MKAssocLabelBid(nil)，每帧每图标都写。问题:
//   · 系统本来就维持 label 可见 → 绝大多数帧是与系统抢控制权的无意义写;
//   · 会抹掉系统自己设的中间态(编辑抖动、文件夹开合过渡期的 alpha 插值);
//   · opaque=YES 尤其危险 —— 系统从不这么设(原生 name label 是透明背景), 影响合成路径。
// 现改为: 只在 label 确实处于【被我们藏住】的状态时才恢复一次, 稳态零写入。
//
// 判据与 MKMigrateLocationMode 一致 —— 只认「我们藏的」:
//   带 kMKLabelBidKey 关联键(MKAssocLabelBid 写入) 或 命中 sHiddenLabelToBid 指针表。
// 系统自己藏的(stray 名字被 MKFixStrayNames 擦掉 / 编辑态)一律不碰, 否则会把刚擦掉的
// stray 名字重新翻出来(.85 血案同源)。stray 容器内亦只清键不复显。
// v2.0.66.136: 无条件版复显(禁用插件 / 关总开关用) —— 仍只还【我们藏的】, 不分容器。
static void MKUnhideOwnedLabel(UIView *label) {
    if (!label) return;
    MKWriteOwnedRestore(label, NO);   // v2.0.66.138: 按位还 + hook 透传(不被压回)
    MKAssocLabelBid(label, nil);
}
static void MKRestoreLabelIfOurs(UIView *label) {
    if (!label) return;
    // v2.0.66.136: 所有权改认 kMKLabelOwnedKey(见 MKHideLabelView)。旧判据(kMKLabelBidKey /
    //   sHiddenLabelToBid)会命中「系统本就藏着、我们只是写了关联键」的 label → 复显 = 制造闪名。
    if (!MKLabelOwned(label)) {                          // 系统藏的 → 不碰
        if (objc_getAssociatedObject(label, &kMKLabelBidKey)) MKAssocLabelBid(label, nil);
        return;
    }
    if (MKLabelVisibleNow(label) && label.alpha > 0.99f) { MKSetLabelOwned(label, NO); MKAssocLabelBid(label, nil); return; }
    // v2.0.66.140: 不在窗口里 = 判不出所在容器(foreign/缩略图判据都靠 superview 链) → 先不还,
    //   所有权保留; 图标回到窗口后下一次 MKUpdate 的「未运行」分支会再调本函数, 那时再判。
    if (!label.window) return;
    // v2.0.66.88: 跳过复显的条件收窄。
    //   · foreign 容器(dock/负一屏/widget): 两模式都仍在擦(原生无名) → 复显会与自己互搏, 只清键。
    //   · 文件夹缩略图: 角标模式已【交还系统】(不再擦) → 我们过去藏的必须复原, 否则是残留干预;
    //     替换模式下该位置由既有藏名 machinery 持有 → 仍不复显(本函数虽只在角标模式被调,
    //     判据写全以防将来复用)。
    // v2.0.66.89: 角标模式收敛到 MKBadgeMayEraseName(把 dock 内文件夹缩略图移出「不复显」
    //   名单 —— 既然不再擦它, 过去藏的就必须还回去)。替换模式判据一字不变。
    if (MKHideNamesForView(label)
          ? (MKForeignContainerCtx(label) != nil || MKViewInFolderThumb(label))
          : MKBadgeMayEraseName(label)) {
        MKAssocLabelBid(label, nil);                     // 只清键不复显(所有权保留: 离开该容器后仍可还原)
        return;
    }
    MKWriteOwnedRestore(label, NO);   // v2.0.66.138: 按位还 + hook 透传(不被压回)
    MKAssocLabelBid(label, nil);
}

// v2.0.66.1: 缩略图内迷你图标(或其名称 label)解析所属 App bid。
// 优先 MKGetCachedBid(走图标缓存)，失败(关窗瞬态 icon 链接未就绪)则直接读 icon.applicationBundleID 兜底，
// 确保运行 App 的 bid 总能解析到 → 才能被 sHiddenBids 命中而钉藏(灭关窗后 ~2s 周期复显)。
static NSString *MKFolderThumbBid(UIView *v) {
    if (!v) return nil;
    @try {
        Class ivCls = MKSBIconViewClass();
        SBIconView *iv = nil;
        if (ivCls && [v isKindOfClass:ivCls]) iv = (SBIconView *)v;
        else { // v 是 label：向上找最近的迷你图标 SBIconView
            UIView *a = v;
            while (a) { if (ivCls && [a isKindOfClass:ivCls]) { iv = (SBIconView *)a; break; } a = a.superview; }
        }
        if (!iv) return nil;
        NSString *b = MKGetCachedBid(iv);
        if (b.length) return b;
        id icon = [iv icon];
        if (icon && [icon respondsToSelector:@selector(applicationBundleID)]) {
            b = [icon applicationBundleID];
            if (b.length) return b;
        }
    } @catch (NSException *e) {}
    return nil;
}

// v2.0.40: 堵「关文件夹 settle 末拍名称闪现」的 alpha 回弹入口。
// iOS 在缩回动画收尾把 label 的 alpha 经 SBIconView.setIconLabelAlpha: 专用 setter 补回 1.00，
// 该 setter 绕过 MKSetAlphaHook(setAlpha:) -> 名字卡 hidden=YES+alpha=1.00 半残态(rd_log(168) CLOSE-TAIL lbl(h=1 a=1.00) 铁证)，
// 图标回主屏 hidden 被翻 NO 瞬间即以满不透明闪一下(第④点末拍闪名)。
// v2.0.6 曾含此 hook 但被 2.0.26 回归(FOLDER-CLOSE-REGRESS)一并撤掉; 本次仅恢复「钉 alpha」这一精准低耗片段，
// 不恢复其 1.5s guard/全树 BFS/0.4s 扫描(那是当年撤回的 perf 重灾区)。
// 与 MKSetAlphaHook 同判据(仅 sHiddenBids 成员) + 同款按继承链解析 orig(防类簇递归/坏 orig)。
static NSMutableDictionary *sOrigSetIconLabelAlphaByClass = nil;
static BOOL MKClassIsSubclass(Class sub, Class c); // 前向声明（定义于文件后部 ~2106；新增 MKHookSBIconViewAlpha 在 2030 行即用，须先声明以免 -Werror 隐式函数声明）
static void MKSetIconLabelAlphaHook(id self, SEL _cmd, CGFloat a) {
    CGFloat mkInIconA = a;   // v2.0.66.138
    @try {
        if (MKTweakInactive()) { /* v2.0.66.138: 插件未启用 → 不干预, 直接走 orig */ } else
        // v2.0.66.85: 角标模式下两分支(hasBid / dock 上下文)注定不成立 → 跳过整段判定,
        // 省 MKGetCachedBid + MKViewInFolderThumb 祖先链 + MKLabelInDock。
        // v2.0.66.86: 改为 if/else —— 角标模式不是"什么都不做", 而是走下方 else 的
        // 「按容器 default-deny 纠正非法名字」路径(缩略图/dock 原生无名字)。
        if (MKHideNamesForView((UIView*)self)) {
        NSString *bid = MKGetCachedBid((SBIconView *)self);
        // v2.0.66.109: 本 setter 的 self 是 SBIconView(不是 label) → 不经 MKShouldHideLabel,
        // 缩略图 mini 图标从未进 MKUpdate → 不在 sHiddenBids → 关文件夹末拍闪名必然漏网;
        // 改判实时 MKIsAppRunning(与 MKShouldHideLabel 同思路)。文件夹合成 key 恒 NO → 不误藏文件夹名。
        BOOL hasBid = (bid.length && ((sHiddenBids && [sHiddenBids containsObject:bid]) || MKIsAppRunning(bid)));
        // v2.0.66.1: 关窗缩略图稳态钉藏——迷你图标在 SBFolderIconImageView 内、且属运行中 App(bid∈sHiddenBids)，
        // 即使关窗守卫(sFolderClosing)过期后的周期复显也钉死名称(MKGetCachedBid 瞬态失效时兜底解析)。
        // 仅缩略图上下文 + 仅运行 App，绝不按 FolderIcon 血统 blanket 藏(避免过藏文件夹名)。
        if (!hasBid && MKViewInFolderThumb((UIView *)self)) {
            NSString *fb = MKFolderThumbBid((UIView *)self);
            if (fb.length && ((sHiddenBids && [sHiddenBids containsObject:fb]) || MKIsAppRunning(fb))) { // v2.0.66.109: 缩略图 mini 图标从未进 MKUpdate → 不在 sHiddenBids → 仅凭权威集必漏判 → 改判实时 MKIsAppRunning(文件夹合成 key 恒 NO, 不会误藏文件夹名)
                bid = fb;
                hasBid = YES;
            }
        }
        // v2.0.66-diag: 关窗内 iOS 经 setIconLabelAlpha:>0 复显【文件夹内任意图标(含非运行 app)】label 都记(REVEAL-ATTEMPT)，
        // 区分「a 层运行 app(cached-bid 翻转,可修)」vs「非运行/b 层(本 hook 看不到→日志零命中,近似无解)」。via 串含 hasBid。
        
        if (hasBid) {   // 仅藏名 bid 成员：钉死 alpha=0 压制 iOS 经此 setter 补回的回弹（外层已门控 MKHideNames）
            a = 0.0f;
            UIView *lbl = MKGetCachedLabel((SBIconView *)self);
            if (lbl) {
                [lbl.layer removeAllAnimations];
                MKHideLabelView(lbl, bid, MKHideOptAssoc);
                // v2.0.66.138: 系统想经本 setter 把名字淡回(a>0)被我们压成 0 → 记 alpha 位,
                //   否则复显只还 hidden, label 仍停在 alpha 0 = 看不见
                if (mkInIconA > 0.01f) MKAddLabelOwned(lbl, MKOwnAlpha);
            }
        } else {
            // v2.0.66.31: dock 上下文钉 alpha=0 —— 覆盖「随机名(非运行中 app)经 setIconLabelAlpha: 补回可见」的复用回弹(创建点钩子漏掉的瞬态)。
            // 仅当本 SBIconView 在 dock 容器内生效; 主屏/文件夹走原 hasBid 逻辑, 不受影响。
            if (MKLabelInDock((UIView *)self)) {
                a = 0.0f;
                UIView *dlbl = MKGetCachedLabel((SBIconView *)self);
                if (dlbl) {
                    [dlbl.layer removeAllAnimations];
                    MKHideLabelView(dlbl, bid.length ? bid : nil, MKHideOptAssoc);
                }
            }
        }
        }   // v2.0.66.85: MKHideNames() 门控块结束
        else if (MKFixStrayNames()) {
            // v2.0.66.86: 角标模式的纠正路径 —— 本 setter 是 iOS 在关文件夹 settle / dock
            // 复用回弹时把 label 区 alpha 补回 1.0 的专用入口, 也是「缩略图闪名 / dock 串名」
            // 的显形通道之一。角标模式不藏名, 但这两个位置原生【本就没有名字】, 故仍需归零。
            // default-deny 按容器判定, 与运行状态无关(角标模式 sHiddenBids 恒空, 旧判据用不了)。
            if (a > 0.0f) {
                // v2.0.66.88: 原 `MKViewInFolderThumb(self) || MKLabelInDock(self)` 中的
                // 缩略图判据已删除 —— 角标模式不擦文件夹缩略图名(擦 live 而快照里有 → 闪,
                // 用户实机证实)。本 else 分支即角标模式专属, 故不可写 `MKHideNames() && ...`。
                // v2.0.66.89 (S3): MKLabelInDock → MKBadgeMayEraseName。三重收益:
                //   ① 补上「快照通道豁免」—— dock 里放文件夹时, 缩略图内 mini SBIconView 的
                //      祖先链既含 Dock 又含 SBFolderIconImageView, 旧判据恒命中 → 擦名 → 闪;
                //   ② 消掉「MKLabelInDock 无主屏守卫 vs MKForeignContainerCtx 有守卫」两套口径并存;
                //   ③ 顺带覆盖负一屏/widget 宿主内的图标(原生同样无名)。
                // 注: 这里传的是 SBIconView 而非 label —— 谓词只爬 superview 链, 两者等效。
                if (MKBadgeMayEraseName((UIView *)self)) {
                    a = 0.0f;
                    UIView *sl = MKGetCachedLabel((SBIconView *)self);
                    if (sl) {
                        [sl.layer removeAllAnimations];
                        MKHideLabelView(sl, nil, MKHideOptAlpha);
                    }
                }
            }
        }
    } @catch (NSException *e) {}
    void(*orig)(id,SEL,CGFloat) = (void(*)(id,SEL,CGFloat))MKResolveOrigIMP(sOrigSetIconLabelAlphaByClass, sOrigSetIconLabelAlphaByClassCF, self);
    if (orig && orig != (void(*)(id,SEL,CGFloat))MKSetIconLabelAlphaHook) {
        @try { orig(self, _cmd, a); }
        @catch (NSException *e) { RDLog(@"MKSetIconLabelAlphaHook orig EXCEPTION: %@", e.reason); }
    }
    // v2.0.66.140: 原尾部「β点原位复显」段随「保留小黄点」功能一并移除(β点跟名字走)。
}
// v2.0.40: 挂 setIconLabelAlpha: 到 SBIconView 及全部子类(类簇安全：仅当本类确实重写该 selector 才替换 IMP，
// 不污染 superclass 共享 IMP，避免 ___forwarding___ 硬陷阱)。
static void MKHookSBIconViewAlpha(void) {
    Class base = MKSBIconViewClass();
    if (!base) return;
    if (!sOrigSetIconLabelAlphaByClass) sOrigSetIconLabelAlphaByClass = [NSMutableDictionary dictionary];
    NSMutableSet<NSString*> *toHook = [NSMutableSet set];
    [toHook addObject:NSStringFromClass(base)];
    int n = objc_getClassList(NULL, 0);
    if (n > 0) {
        Class *buf = (Class *)malloc(sizeof(Class) * n);
        if (buf) {
            objc_getClassList(buf, n);
            for (int i = 0; i < n; i++) {
                Class sub = buf[i];
                if (class_isMetaClass(sub)) continue;
                if (MKClassIsSubclass(sub, base)) [toHook addObject:NSStringFromClass(sub)];
            }
            free(buf);
        }
    }
    for (NSString *cn in toHook) {
        Class cls = NSClassFromString(cn);
        if (!cls) continue;
        NSString *k = NSStringFromClass(cls);
        if ([sOrigSetIconLabelAlphaByClass objectForKey:k]) continue;
        Class sup = class_getSuperclass(cls);
        Method m = class_getInstanceMethod(cls, @selector(setIconLabelAlpha:));
        Method supM = sup ? class_getInstanceMethod(sup, @selector(setIconLabelAlpha:)) : NULL;
        if (m && m != supM && method_getImplementation(m) != (IMP)MKSetIconLabelAlphaHook) {
            IMP orig = method_getImplementation(m);
            [sOrigSetIconLabelAlphaByClass setObject:[NSValue valueWithPointer:(void *)orig] forKey:k];
            if (sOrigSetIconLabelAlphaByClassCF) CFDictionarySetValue(sOrigSetIconLabelAlphaByClassCF, (const void *)cls, (const void *)orig);
            method_setImplementation(m, (IMP)MKSetIconLabelAlphaHook);
        }
    }
}

static void MKHookOneLabelClass(Class cls) {
    if (!cls) return;
    NSString *k = NSStringFromClass(cls);
    if (!sOrigSetHiddenByClass) {
        sOrigSetHiddenByClass = [NSMutableDictionary dictionary];
        sOrigSetAlphaByClass  = [NSMutableDictionary dictionary];
    }
    // v2.0.66.34-perf: 懒建零分配 CFDict 镜像(指针键, 不 retain)
    if (!sOrigSetHiddenByClassCF) {
        sOrigSetHiddenByClassCF = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
        sOrigSetAlphaByClassCF  = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
        sOrigDidMoveToWindowByClassCF = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
        sOrigDidMoveToSuperviewByClassCF = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
        sOrigSetIconLabelAlphaByClassCF = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
    }
    // v2.0.66.78 (A1): 幂等判据去掉 setFrame:/setCenter: 两项(hook 已删)
    if ([sOrigSetHiddenByClass objectForKey:k] && [sOrigSetAlphaByClass objectForKey:k]) return; // 全部已钩，幂等
    // v1.6.87: 仅当本类「真正重写」setHidden:/setAlpha: 才替换 IMP。
    // 此前对任意（含继承来的）Method 都 method_setImplementation，会把基类 orig 捕成
    // MKSetHiddenHook 自身 → 调用时死循环/向错误 self 发未识别 selector → 解锁安全模式。
    Class sup = class_getSuperclass(cls);
    Method m1 = class_getInstanceMethod(cls, @selector(setHidden:));
    Method m2 = class_getInstanceMethod(cls, @selector(setAlpha:));
    Method supM1 = sup ? class_getInstanceMethod(sup, @selector(setHidden:)) : NULL;
    Method supM2 = sup ? class_getInstanceMethod(sup, @selector(setAlpha:)) : NULL;
    if (m1 && m1 != supM1 && method_getImplementation(m1) != (IMP)MKSetHiddenHook) {
        IMP orig = method_getImplementation(m1);
        [sOrigSetHiddenByClass setObject:[NSValue valueWithPointer:(void *)orig] forKey:k];
        CFDictionarySetValue(sOrigSetHiddenByClassCF, (const void *)cls, (const void *)orig);
        method_setImplementation(m1, (IMP)MKSetHiddenHook);
    }
    if (m2 && m2 != supM2 && method_getImplementation(m2) != (IMP)MKSetAlphaHook) {
        IMP orig = method_getImplementation(m2);
        [sOrigSetAlphaByClass setObject:[NSValue valueWithPointer:(void *)orig] forKey:k];
        CFDictionarySetValue(sOrigSetAlphaByClassCF, (const void *)cls, (const void *)orig);
        method_setImplementation(m2, (IMP)MKSetAlphaHook);
    }
    // v2.0.66.78 (A1): 原 v2.0.66.42 的 setFrame:/setCenter: 强制 override 安装码已整体删除。
    // 两个 hook 自 β2 起纯透传(有效逻辑在 if(NO) 内), 而 class_replaceMethod/class_addMethod 会在
    // 每个 label 子类上真装一层 trampoline —— 布局热路径每帧白付两次调用开销。形态 B 的实际防线是
    // MKDockStrayHide 的每帧 owner 校验, 不依赖此处, 故删之零行为变化。
    // v2.0.7: 创建点拦截 —— 安全替换 didMoveToWindow:（用 class_replaceMethod / class_addMethod，
    // 即便本类未重写也只在本类加 override，绝不污染 superclass IMP → 不触发 ___forwarding___ 陷阱）。
    // label 一旦被 addSubview 进 window（新建/重父/动画层迁入）即刻被 MKLabelDidMoveToWindowHook 接管，
    // 若其所属图标 bid∈sHiddenBids 立刻藏名 + 种回关联键，先于系统任何显示路径生效。
    if (!sOrigDidMoveToWindowByClass) sOrigDidMoveToWindowByClass = [NSMutableDictionary dictionary];
    if ([sOrigDidMoveToWindowByClass objectForKey:k] == nil) {
        Method mw = class_getInstanceMethod(cls, @selector(didMoveToWindow));
        Method supMw = sup ? class_getInstanceMethod(sup, @selector(didMoveToWindow)) : NULL;
        if (mw && supMw) {
            IMP origW = NULL;
            if (class_getInstanceMethod(cls, @selector(didMoveToWindow)) != supMw) {
                // 本类已重写 → class_replaceMethod 取旧 IMP
                origW = class_replaceMethod(cls, @selector(didMoveToWindow), (IMP)MKLabelDidMoveToWindowHook, method_getTypeEncoding(mw));
            } else {
                // 本类未重写 → class_addMethod 加 override，原始 IMP = superclass 的
                class_addMethod(cls, @selector(didMoveToWindow), (IMP)MKLabelDidMoveToWindowHook, method_getTypeEncoding(supMw));
                origW = method_getImplementation(supMw);
            }
            if (origW) { [sOrigDidMoveToWindowByClass setObject:[NSValue valueWithPointer:(void *)origW] forKey:k];
                CFDictionarySetValue(sOrigDidMoveToWindowByClassCF, (const void *)cls, (const void *)origW); }
        }
    }
    // v2.0.65: 回收复用兜底 —— 安全替换 didMoveToSuperview:（同 didMoveToWindow: 的 class_replace/add 策略，
    // 即便本类未重写也只在本类加 override，绝不污染 superclass IMP）。label 跨槽位复用换父时由
    // MKLabelDidMoveToSuperviewHook 接管，清过期属主键 + 隐藏外来文字（灭 Dock 串台）。
    if (!sOrigDidMoveToSuperviewByClass) sOrigDidMoveToSuperviewByClass = [NSMutableDictionary dictionary];
    if ([sOrigDidMoveToSuperviewByClass objectForKey:k] == nil) {
        Method ms = class_getInstanceMethod(cls, @selector(didMoveToSuperview));
        Method supMs = sup ? class_getInstanceMethod(sup, @selector(didMoveToSuperview)) : NULL;
        if (ms && supMs) {
            IMP origS = NULL;
            if (class_getInstanceMethod(cls, @selector(didMoveToSuperview)) != supMs) {
                // 本类已重写 → class_replaceMethod 取旧 IMP
                origS = class_replaceMethod(cls, @selector(didMoveToSuperview), (IMP)MKLabelDidMoveToSuperviewHook, method_getTypeEncoding(ms));
            } else {
                // 本类未重写 → class_addMethod 加 override，原始 IMP = superclass 的
                class_addMethod(cls, @selector(didMoveToSuperview), (IMP)MKLabelDidMoveToSuperviewHook, method_getTypeEncoding(supMs));
                origS = method_getImplementation(supMs);
            }
            if (origS) { [sOrigDidMoveToSuperviewByClass setObject:[NSValue valueWithPointer:(void *)origS] forKey:k];
                CFDictionarySetValue(sOrigDidMoveToSuperviewByClassCF, (const void *)cls, (const void *)origS); }
        }
    }
}

// v1.6.91: 安全判断 sub 是否为 c 的子类，且【完全不发 selector】。
// 启动 15s(MKDelayedInit) 时 objc_getClassList 返回的全局类表可能含半初始化/悬垂 Class，
// 对其发 isSubclassOfClass: 会走 ___forwarding___ 硬陷阱(SIGTRAP) → 安全模式。
// class_isSubclassOfClass() 在构建 SDK 的 stub 中未导出（链接报 undefined symbol），
// 故改用 class_getSuperclass() 沿继承链逐层 C 指针比较：直接读 superclass 字段，
// 不经过 objc_msgSend / forwarding，对任何 Class 指针都安全，且 100% 存在于 SDK stub。
static BOOL MKClassIsSubclass(Class sub, Class c) {
    if (!sub || !c) return NO;
    Class cur = sub;
    while (cur) {
        if (cur == c) return YES;
        cur = class_getSuperclass(cur);
    }
    return NO;
}
static void MKInstallLabelHook(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @try {
            if (!sHiddenBids) sHiddenBids = [NSMutableSet set];
            // 候选标签类：覆盖 iOS 16.x 各子类名变体
            NSArray *candidates = @[
                @"SBIconLegibilityLabelView", // iOS 16.4.1 实测真实类（FICON-LABEL 日志证实）
                @"SBIconListLabel",
                @"SBIconLabelView"
            ];
            // 收集「候选类自身 + 其全部子类」去重后统一钩
            NSMutableSet<NSString*> *toHook = [NSMutableSet set];
            for (NSString *name in candidates) {
                Class c = NSClassFromString(name);
                if (!c) continue;
                [toHook addObject:NSStringFromClass(c)];
                int n = objc_getClassList(NULL, 0);
                if (n > 0) {
                    Class *buf = (Class *)malloc(sizeof(Class) * n);
                    if (buf) {
                        objc_getClassList(buf, n);
                        for (int i = 0; i < n; i++) {
                            Class sub = buf[i];
                            if (class_isMetaClass(sub)) continue;
                            // v1.6.91: 用 MKClassIsSubclass 走 superclass 指针比较，杜绝 ___forwarding___ 硬陷阱
                            if (MKClassIsSubclass(sub, c)) [toHook addObject:NSStringFromClass(sub)];
                        }
                        free(buf);
                    }
                }
            }
            for (NSString *cn in toHook) MKHookOneLabelClass(NSClassFromString(cn));
            MKHookSBIconViewAlpha();   // v2.0.40: 钉关文件夹 settle 的 label alpha 回弹入口
            
        } @catch (NSException *e) {
            RDLog(@"MKInstallLabelHook EXCEPTION: %@", e.reason);
        }
    });
}
// v1.6.85: 记录各 App「最近活动/消息」时间戳，供文件夹图标指示器挑代表 App 用。
// v1.6.85: 原「来信息最新」代表策略依赖 MKTouchMsg 记录各 App 最近活动时间戳(sLastMsgTime)，
// v2.0.24 该策略已移除，MKTouchMsg 及 sLastMsgTime 整条删除，此段注释保留作历史溯源。

static void MKUpdate(SBIconView *self) {
    MKSafe(^{
        if (!sInitDone) return;

        // v1.6.70: 锁屏/解锁处理改为"时间闸门"——锁屏时 sLocked=YES 并记录 sLockAt；
        // 解锁动画(~0.5s)结束(>0.7s)后，下一次布局自动复位 sLocked=NO 并正常显示指示器。
        // 不再依赖 lockstate 解锁通知（某些环境不送达/对象语义不符），根治"解锁后空白长/需滑动才出现"。
        if (sLocked) {
            NSTimeInterval now = [NSDate date].timeIntervalSince1970;
            if (now - sLockAt > 0.7) {
                sLocked = NO;  // v2.0.66.32: 解锁信号(解锁动画已结束)→即时复原, 不再延迟淡入
                if (sUnlockTimer) { dispatch_source_cancel(sUnlockTimer); sUnlockTimer = NULL; }
                MKUnlockRestore();  // v2.0.66.32: 即时 un-hide(原生携带)
                return;  // 翻闸后直接返回，避免下面正常流程立即硬显示当前图标
            } else {
                UIView *ind = MKFindIndicatorForIcon(MKGetCachedBid(self), (UIView *)self);
                if (ind) ind.hidden = YES;
                return;
            }
        }

        if (MKIsDisabled()) {
            MKRemoveAllIndicators();
            UIView *label = MKGetCachedLabel(self);
            // v2.0.66.90 (B2): opaque=YES → NO。系统从不给透明背景的图标名 label 设 opaque,
            // 设 YES 会让 CA 跳过下层合成 → 渲染未定义内容一帧(闪)。此分支仅在插件被禁用时
            // 走到, 不是闪名主路径, 但同属客观错误, 一并纠正。复显本身保留(禁用必须还名字)。
            if (label) MKUnhideOwnedLabel(label);   // v2.0.66.136: 只还我们藏的
            return;
        }

        MKConfig *cfg = [MKConfig sharedConfig];
        if (!cfg || !cfg.enabled) {
            MKRemoveAllIndicators();
            UIView *label = MKGetCachedLabel(self);
            // v2.0.66.90 (B2): 同上, opaque=YES → NO。
            if (label) MKUnhideOwnedLabel(label);   // v2.0.66.136: 只还我们藏的
            return;
        }

        // v1.6.73: 文件夹打开期间，主屏/Dock 图标实例不抢指示器所有权。
        // 同一 bid 在主屏与文件夹内各有一个 SBIconView 实例；文件夹打开时主屏实例
        // 仍在窗口内（被文件夹盖住），其 MKUpdate 会把指示器重父回主屏 overlay
        // → 被文件夹盖住不可见，与文件夹图标实例争抢 → "重开空位置 / 有些 App 没反应"。
        // 文件夹图标实例才是该 bid 在文件夹期间的权威所有者，故主屏/Dock 实例在
        // sFolderOpen 时完全跳过指示器管理；FOLDER CLOSE 刷新会复位主屏。

        // v1.6.76: 文件夹【图标】（桌面/Dock 上、未打开）显示 1 个圆点。
        // 里面 ≥1 个后台运行 App 时显示；颜色按 folderIndicatorMode 取「代表 App」主色（auto 模式），
        // 固定色模式圆点用全局固定色；形状/尺寸走全局 cfg（与里面 App 的圆点同步）。
        // 必须在 sFolderOpen 门控之前处理：文件夹图标本身不在文件夹内、其 own bid 不是 App，
        // 若放到门控之后，打开别的文件夹时会被早退跳过、圆点不刷新。
        if (MKIsFolderIcon((SBIconView *)self)) {
            // v1.6.78: folder icons don't have an application bundleID, so MKGetCachedBid returns nil.
            // Use a synthetic key based on the SBFolderIcon object pointer so the overlay indicator
            // can be indexed and reused.
            id fIcon = [self icon];
            NSString *fBid = fIcon ? [NSString stringWithFormat:@"__folder__%p", fIcon] : nil;
            
            if (!fBid.length) return;
            // v1.6.92: 文件夹打开动画中，桌面文件夹图标 view 可能被临时 reparent 到
            // SBFloatyFolderScrollView 等容器下；此时若走 FICON 创建/重定位，会把圆点
            // 画到打开的文件夹内部（见截图）。只让桌面/Dock 容器下的文件夹图标显指示器，
            // 其它容器一律跳过，等关闭后 MKRefreshFolderIcons 再刷新。
            UIView *fContainer = MKContainerForIconView((UIView *)self);
            // v2.0.66.34-perf: 零分配版——class_getName() 直接拿 C 字符串，省掉每次 MKUpdate 的 NSString 分配。
            const char *fContainerCls = fContainer ? class_getName([fContainer class]) : "";
            BOOL fIsHomeOrDock = (strcmp(fContainerCls, "SBIconScrollView") == 0) || MKClassNameIsDock(fContainerCls);
            if (!fIsHomeOrDock) {
                
                return;
            }
            // v1.6.83: 文件夹图标重算风暴根因——MKRefreshSubviews 每次布局/滚动都对 folder 图标走完整 FICON 重算
            // （取色 + 排序 + 建/更新指示器 + setNeedsDisplay），约 5 万次空转/会话。复用既有的代际缓存键
            // kMKFIconGenKey/sFolderContentGen：内容未变（无 App 启停/设置变更/文件夹开合）时直接跳过昂贵重算，
            // 仅廉价重定位已有指示器。重算独家交给事件驱动的 MKRefreshFolderIcons（App 启停经 MKOnStateChange 必触发、gen+1）。
            NSNumber *fGen = objc_getAssociatedObject(self, &kMKFIconGenKey);
            if (fGen && [fGen unsignedIntegerValue] == sFolderContentGen) {
                UIView *skipInd = MKFindIndicator(fBid);
                if (skipInd) {
                    MKConfig *fCfg = [MKConfig sharedConfig];
                    UIView *container = MKContainerForIconView((UIView *)self);
                    UIView *overlay = MKOverlayForContainer(container);
                    if (overlay && fCfg) {
                        CGRect f = MKIndicatorFrameInOverlay((SBIconView *)self, overlay, fCfg);
                        if (!CGRectIsEmpty(f)) {
                            skipInd.frame = f; skipInd.hidden = NO;
                            // v2.0.66.129: 帧与模式成对写入(同 .128, 但这条是【文件夹】指示器路径)。
                            //   FICON 分支在 MKUpdate 内提前 return, 到不了 .128 修的两处 →
                            //   切模式后文件夹指示器只换几何不换绘制模式 → 90x90 角标几何被替换分支整框填满 = 巨型实心圆。
                            MKIndicatorDotView *fdot = (MKIndicatorDotView *)skipInd;
                            MKLocationMode fmode = MKLocationModeForIconView((UIView *)self);
                            if (fdot.mkLocationMode != fmode) { fdot.mkLocationMode = fmode; [fdot applyConfig]; }
                        }
                    }
                    // 顺带加固 label 隐藏不变量（呼应 v1.6.82，防与圆点重叠）
                    UIView *lbl = MKGetCachedLabel((SBIconView *)self);
                    if (lbl) {
                        // ★ v2.0.66.90 【B2 —— 本轮头号修复：角标模式不写回 label 可见性】★
                        //  用户实机 .89: 角标模式下【完全合拢文件夹后名字闪一下, 不是每次】。
                        //  .88/.89 一直在查「谁还在藏名」, 方向错了 —— 藏名路径此时已全部门控完毕
                        //  (主屏 label 在 HomeGrid 内, MKForeignContainerCtx 白名单必返 nil)。
                        //  真凶在【反方向】: 角标模式下我们从不藏名, 却仍在多处无条件写
                        //  hidden=NO / alpha=1 / layer.opacity=1 / opaque=YES 去「恢复」它。
                        //
                        //  两层危害:
                        //   ① opaque=YES 对 SpringBoard 的图标名 UILabel 是【客观错误】——
                        //      它背景透明, 系统从不这么设。opaque=YES 等于告诉 CoreAnimation
                        //      「本层完全不透明, 不必合成下层」→ 该区域按不透明处理, 而实际绘制
                        //      内容大量透明像素 → 渲染出未定义内容(黑/白块或上帧残留)一帧,
                        //      随后 UILabel 内部按 backgroundColor 自行纠回 → 肉眼即「闪一下」。
                        //   ② 在 iOS 跑 crossfade 的窗口内直接改 model 值(alpha/opacity),
                        //      与 presentation layer 冲突 → 同样一帧跳变。
                        //  关文件夹时 SBFolderView.didMoveToWindow(nil) 会【同步 + 异步各一次】
                        //  MKRefreshSubviews(主屏) → 遍历全部图标走到这里 → 落在 crossfade 窗口
                        //  内就闪、落在窗口外就不闪 → 精确对应「合拢后闪一下、不是每次」。
                        //
                        //  修法: 角标模式下这些写回是【纯粹的抢控制权无意义写】(我们从未藏过它,
                        //  没有任何东西需要恢复) → 整段删除, 只保留 MKAssocLabelBid 清键
                        //  (纯关联对象, 不触发任何渲染)。替换模式行为保持 —— 仅把 opaque=YES
                        //  一并纠正为 NO(修客观错误, 方向是「少干预」, 不会导致名字不显示)。
                        if (MKHideNamesForView((UIView*)self)) { MKHideLabelView(lbl, fBid, MKHideOptAlpha | MKHideOptOpaque | MKHideOptAssoc); }
                        else MKAssocLabelBid(lbl, nil);
                    }
                }
                
                return;
            }
            NSArray<NSString*> *contained = MKContainedRunningBids((SBIconView *)self);
            
            if (contained.count == 0) {
                
                UIView *lbl = MKGetCachedLabel(self);
                // v2.0.66.90 (B2): 角标模式不写回可见性(我们从未藏它, 无可恢复);
                // 替换模式保留写回, opaque 由 YES 纠正为 NO。详见上方 B2 完整说明。
                if (lbl) {
                    MKRestoreLabelIfOurs(lbl);   // v2.0.66.136: 两模式统一, 只还我们藏的
                }
                UIView *fi = MKFindIndicator(fBid);
                if (fi) MKRemoveIndicatorForBid(fBid);
                return;
            }
            MKConfig *fCfg = [MKConfig sharedConfig];
            // v2.0.66.86: 角标模式下文件夹指示器【强制生效】, 不受「文件夹图标显示指示器」开关控制。
            // 理由: 该开关当初存在的意义是「替换名称模式下文件夹图标的名字会被指示器顶掉,
            // 用户可能不愿为文件夹付这个代价」—— 是一个「名字 vs 指示器」的取舍开关。
            // 角标模式根本不碰名字, 这个取舍不存在, 开关退化为纯粹的功能缺失, 故忽略。
            // 设置页会在角标模式下把该开关置灰, 与此处行为一致(见 MKRootListController)。
            if (!fCfg || (MKHideNamesForView((UIView*)self) && !fCfg.folderIndicators)) {
                
                UIView *lbl = MKGetCachedLabel(self);
                // v2.0.66.90 (B2): 角标模式不写回可见性(我们从未藏它, 无可恢复);
                // 替换模式保留写回, opaque 由 YES 纠正为 NO。详见上方 B2 完整说明。
                if (lbl) {
                    MKRestoreLabelIfOurs(lbl);   // v2.0.66.136: 两模式统一, 只还我们藏的
                }
                UIView *fi = MKFindIndicator(fBid);
                if (fi) MKRemoveIndicatorForBid(fBid);
                return;
            }
            // 有运行 App → 显示 1 个圆点（代表 App 固定为位置靠前的运行 App）
            BOOL fixedColor = (fCfg.colorMode == MKColorModeFixed);
            NSString *rep = MKFolderChosenBid(contained);
            UIView *label = MKGetCachedLabel(self);
            
            if (label) {
                // v2.0.66.90 (B2): 角标模式不写回可见性 —— 这是【文件夹有运行 App】的主路径,
                // 也就是关合文件夹后必然走到的那一支, 闪名的直接来源。详见上方 B2 完整说明。
                if (MKHideNamesForView((UIView*)self)) { MKHideLabelView(label, fBid, MKHideOptAlpha | MKHideOptOpaque | MKHideOptAssoc); }
                else MKAssocLabelBid(label, nil);
            }
            UIView *container = MKContainerForIconView((UIView *)self);
            UIView *overlay = MKOverlayForContainer(container);
            if (!overlay) {
                dispatch_async(dispatch_get_main_queue(), ^{ MKUpdate(self); });
                return;
            }
            // v2.0.66.130: 文件夹指示器也落几何/分区缓存(仅内存 persist=NO)。此前 FICON 分支从不调
            //   MKCacheGeoForBid → 文件夹 bid(__folder__%p) 无 sBidToSection/sBidToReplaceR/sBidToBadgeR
            //   → MKMigrateIndicatorsInPlace 对文件夹 bid 必缓存未命中而 continue 跳过, 且 .127 的 migBids
            //   并集根本不含文件夹 bid → 切模式后离屏文件夹指示器停留旧模式, 只能等 live refresh 够到才纠正
            //   (常规 App 有缓存可原地迁移, 文件夹不能 —— 鲁棒性不对称)。放在 create/reuse 分叉前,
            //   创建与复用两条路都覆盖; 该路径仅在首次布局/内容变更时进入(gen-skip 已是热路径捷径), 非每帧。
            MKCacheGeoForBid(fBid, (SBIconView *)self, overlay, fCfg, NO);
            CGRect indicatorFrame = MKIndicatorFrameInOverlay((SBIconView *)self, overlay, fCfg);
            UIView *indicator = MKFindIndicator(fBid);
            if (!indicator) {
                indicator = [[MKIndicatorDotView alloc] initWithFrame:indicatorFrame];
                ((MKIndicatorDotView *)indicator).mkLocationMode = MKLocationModeForIconView((UIView*)self);
                indicator.tag = kDotTag;
                objc_setAssociatedObject(indicator, &kMKIndicatorBidKey, fBid, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                [(MKIndicatorDotView *)indicator setIconCornerRadius:MKIconCornerRadius((UIView *)self)];
                [(MKIndicatorDotView *)indicator setBadgeCorner:fCfg.badgeCorner];
                [(MKIndicatorDotView *)indicator applyConfig];
                if (!fixedColor && rep.length) {
                    UIColor *c = MKCachedIconColorForBundleID(rep);
                    if (c) [(MKIndicatorDotView *)indicator setIndicatorColor:c];
                }
                [overlay addSubview:indicator];
                if (!sBidToIndicator) sBidToIndicator = [NSMapTable strongToStrongObjectsMapTable];
                [sBidToIndicator setObject:indicator forKey:fBid];
                if (sHiddenBids && MKHideNamesForView((UIView*)self)) [sHiddenBids addObject:fBid]; // v1.6.85: 文件夹合成 key 也要藏名
                
                MKFadeInFolderIndicatorIfClosing(indicator); // v2.0.43: 关窗期淡入, 消除缩略图点瞬现
            } else {
                if (indicator.superview != overlay) {
                    [indicator removeFromSuperview];
                    [overlay addSubview:indicator];
                }
                if (!fixedColor && rep.length) {
                    UIColor *c = MKCachedIconColorForBundleID(rep);
                    MKIndicatorDotView *dot = (MKIndicatorDotView *)indicator;
                    UIColor *cur = dot.indicatorColor;
                    if (!cur || !CGColorEqualToColor(cur.CGColor, c.CGColor)) {
                        [dot setIndicatorColor:c];
                        [indicator setNeedsDisplay];
                    }
                }
                if (!CGRectIsEmpty(indicatorFrame)) {
                    indicator.frame = indicatorFrame;
                    indicator.hidden = NO;
                    // v2.0.66.129: 帧与模式成对写入(同 .128, 这条是文件夹指示器的主重定位路径)。
                    MKIndicatorDotView *ndot = (MKIndicatorDotView *)indicator;
                    MKLocationMode nmode = MKLocationModeForIconView((UIView *)self);
                    if (ndot.mkLocationMode != nmode) { ndot.mkLocationMode = nmode; [ndot applyConfig]; }
                    MKFadeInFolderIndicatorIfClosing(indicator); // v2.0.43: 关窗期淡入, 消除缩略图点瞬现
                }
            }
            return;
        }

        if (sFolderOpen && !MKIsIconInFolder((UIView *)self)) {
            
            return;
        }

        // v1.5.3: 使用缓存的 bundleID（避免每次都调 applicationBundleID）
        NSString *bundleID = MKGetCachedBid(self);
        // v1.6.60: 维护 bid→图标视图 注册表（弱引用），供 MKRefreshIconForBundleID 直接命中
        // 不依赖窗口遍历，文件夹/滚动/转场等活跃态下也能可靠刷新。
        if (bundleID && [self isKindOfClass:MKSBIconViewClass()]) {
            if (!sBidToIconView) sBidToIconView = [NSMapTable strongToWeakObjectsMapTable];
            // v2.0.66.160: 同一 bid 可同时在主屏与悬浮 Dock 最近使用出现 —— 注册表每 bid 只留
            //   规范实例(在窗的非 Dock 实例优先); Dock 实例不覆盖在线的主屏实例。
            SBIconView *mkPrevReg = MKSafeWeakIconViewForBid(bundleID);
            BOOL mkKeepPrev = (mkPrevReg && mkPrevReg != self
                               && MKSectionForIconView((UIView *)self) == MKSectionDock);
            if (!mkKeepPrev) [sBidToIconView setObject:self forKey:bundleID];
        }
        // v1.6.59: 滚动中不再一律跳过创建（v1.6.57/58 因此导致后台 App 永久零指示器）。
        // 改为：滚动中仅为「运行中+后台+尚无指示器」的 App 即时补建；其余（前台/文件夹/非运行）仍跳过以防 churn。
        // 可靠兜底：MKOnStateChange 在 App 转后台时还会于 300ms/800ms 调 MKRefreshIconForBundleID→MKUpdate，
        // 即使当时仍在滚动也会落点创建，不再依赖翻停重试。
        BOOL running = MKIsAppRunning(bundleID);
        BOOL isForeground = MKIsForeground(bundleID);
        UIView *existingIndicator = MKFindIndicatorForIcon(bundleID, (UIView *)self);
        // v2.0.46: 逐帧 overlay(父) 可见性不变量 + 解锁 gate-flip 一次性淡入
        // 根治「解锁后指示器消失」（recycle 竞态）；并在 0.7s 闸门翻 NO 的瞬间触发一次
        // alpha 0→1 淡入，使解锁指示器柔和出现。关键：淡入与 reveal 同源（同一帧翻转触发），
        // 无第二定时器竞态，故不闪。必须跑在 sLastState 去重 return(L2939) 之前。
        // 仅读已存在 overlay（不懒建）；仅在 hidden 不符才写；reveal 时一次性 animate（绝不下每帧 animate，否则抖）。
        if (bundleID.length) {
            UIView *mkCont = MKContainerForIconView((UIView *)self);
            UIView *mkOv = mkCont ? [sContainerToOverlay objectForKey:mkCont] : nil;
            if (mkOv) {
                NSTimeInterval mkNow = [NSDate date].timeIntervalSince1970;
                // v2.0.48: 关文件夹缩回「活闪」修复 —— 缩回动画【进行中】(sFolderClosing=YES,
                // 由 SBFolderController -viewWillDisappear: 在关闭起始武装)且本图标位于文件夹内层
                // (容器非主屏 SBIconScrollView / 非 Dock SBDock*)时，强制隐藏指示器，
                // 避免它一路跟着迷你 app 图标缩回文件夹缩略图而闪现。
                // scoped：仅当 sFolderClosing 且容器是文件夹类型才藏；主屏/Dock 图标(容器=SBIconScrollView/SBDock*)
                // mkInFolderLive=NO 不受影响，文件夹图标本身(桌面/Dock 上的 SBFolderIcon)也不受影响。
                // 复用上方已算出的 mkCont，零额外调用。sFolderClosing 仅在关文件夹~1.2s 窗内为 YES，平常零影响。
                BOOL mkInFolderLive = NO;
                if (sFolderClosing && mkCont) {
                    NSString *mkContCls = NSStringFromClass([mkCont class]);
                    BOOL mkIsHomeOrDock = [mkContCls isEqualToString:@"SBIconScrollView"]
                                          || [mkContCls hasPrefix:@"SBDock"]
                                          || [mkContCls hasPrefix:@"SBFloatingDock"];
                    mkInFolderLive = !mkIsHomeOrDock;
                }
                // v2.0.66.32: 移除 (mkNow - sLockAt <= 0.7) 锁后宽限 —— 解锁信号一到(sLocked=NO)
                // 逐帧即显示圆点, 不再强制藏 0.7s 制造"第二波"。锁屏态仍由 sLocked 守卫隐藏。
                // v2.0.66.141: 文件夹内层 overlay 只在「文件夹确实处于打开态且不在关闭中」才允许显示。
                //   v2.0.66.142: 判据由 sFolderOpen 改 sFolderShown —— sFolderOpen 会被 watchdog(找 SBFolderView)
//   在文件夹仍打开时误清 → .141 实机: 打开后一会儿里面指示器被藏。
//   快速反复开关时: 开文件夹的 0.4s 去重 / 0.5s 延迟刷新 / 关闭中视图重进窗口都可能让
                //   sFolderClosing 被提前清掉或根本没武装 → 本不变量在缩回途中把 overlay 淡入 = 缩略图里指示器闪。
                //   容器类名含 "Folder" 即文件夹内层(主屏/Dock/资源库不含), 未打开时一律压住。
                BOOL mkFolderInner = NO;
                if (mkCont && !sFolderShown) mkFolderInner = (strstr(class_getName([mkCont class]), "Folder") != NULL);
                BOOL mkShouldHide = sLocked || (sFolderClosing && mkInFolderLive) || mkFolderInner;
                // v2.0.66.156: 文件夹打开期(在屏且非关闭中)持续压住「非文件夹容器」(主屏 SBIconScrollView /
                //   Dock SBDock* / 资源库)的 overlay。.155 只在开文件夹事件点一次性隐藏, 之后任何一次
                //   MKUpdate 走到这里(事件刷新 / 滚动翻停 / 刷新合并)mkShouldHide 都恒为 NO →
                //   overlay 被重新 hidden=NO 并淡入 = 用户实测「1、2 秒后主屏/Dock 指示器又出来」。
                //   判据与 .155 MKHideNonFolderOverlaysForFolder 同源(MKContainerIsFolderInner):
                //   容器类名含 Folder(且非 RootFolder) = 文件夹内层 → 不受影响; 其余在打开期一律应藏。
                BOOL mkSuppressNonFolder = (sFolderShown && !sFolderClosing && mkCont && !MKContainerIsFolderInner(mkCont));
                if (mkSuppressNonFolder) mkShouldHide = YES;
                if (mkOv.hidden != mkShouldHide) {
                    // v2.0.66.79 (A6): 原 BOOL mkWasHidden = mkOv.hidden; 已删除 ——
                    // 它只喂下方 PERFRAME-FIX 诊断行, 探针在 .71 移除后成为 write-only 死值。
                    if (!mkShouldHide) {
                        // v2.0.66.32: 解锁即时揭示改由 MKUnlockRestore 显式 un-hide 负责(原生携带, 无独立淡入),
                        // 不依赖此处逐帧不变量在 overlay 上做动画。此处只确保 overlay 解除隐藏,
                        // 不重置 alpha、不叠动画(sUnlockFading 为真时由 MKUnlockRestore 已即时 un-hide, 避免重抖/双淡入)。
                        if (mkOv.hidden) mkOv.hidden = NO;
                        if (!sUnlockFading) {
                            // 非解锁场景（设置变更/文件夹关闭等）兜底淡入：先归 0 再淡到 1
                            mkOv.alpha = 0.0f;
                            [UIView animateWithDuration:0.25 delay:0
                                options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction
                                animations:^{ mkOv.alpha = 1.0f; } completion:nil];
                        }
                    } else {
                        // hide（锁屏/关文件夹）：瞬隐 + 复位 alpha，供下次淡入从 0 起
                        mkOv.hidden = YES;
                        mkOv.alpha  = 0.0f;
                    }
                    // 诊断——仅当逐帧不变量「真的纠正了」某个 overlay 才打点（gated by sDebugLog）。
                    // reveal 行带 " fade(reveal)" 标记，grep PERFRAME-FIX 可证触发/救回数。
                    
                }
            }
        }
        // v1.6.60 诊断：仅针对「后台运行中 App」的 MKUpdate 打点（不刷屏）。
        // 能看到：MKUpdate 是否真的被调到、当时 sScrolling/hasIndicator 状态、最终是否建出。
        // 若 REFRESH 命中却无本行 → MKUpdate 没被调（触发链断）；
        // 若有本行却无 Indicator CREATE → MKUpdate 内部早退；据此一击定位。
        
        // v1.6.81: folder icons don't participate in scroll gate; opening animation is mis-detected as scrolling
        BOOL isInFolder = MKIsIconInFolder((UIView *)self);
        // v1.6.70: 移除"文件夹打开期间一律显示名称并 return"的压制。
        // 现在文件夹内运行中 App 也要显示指示器（与主屏一致）：名称隐藏、指示器
        // 建在文件夹自己的 overlay 上（MKOverlayForContainer 按当前容器懒建）。
        // 非运行中 App 自然落到下方 !running 分支恢复名称。
        if (sScrolling && !isInFolder) {
            
            // v1.6.59: 滚动中不再一律跳过。仅为「运行中+后台+尚无指示器」的 App 即时补建，
            // 根治 v1.6.57/58 零指示器回归（滚动门控把创建永久挡在门外、翻停重试又不可靠覆盖）。
            // 其余场景（前台/文件夹/非运行）滚动中仍跳过，避免 v1.6.56 的 fg 闪烁 churn：
            //   · 指示器是图标子视图、随图标一起移动，滚动中创建不会"乱跑/跳错"；
            //   · 前台 App 由下方 !running||isForeground 分支统一移除，不会在滚动中误建；
            //   · 已有指示器的 App 落点走 return，不会被反复重建（这正是 v1.6.56 churn 的根因）。
            if (running && !isForeground && !existingIndicator) {
                // 缺指示器后台 App → 落点直接创建，不 return
            } else {
                return;  // 非「缺指示器后台 App」→ 滚动中跳过即时操作（防 churn）
            }
        }
        // v1.6.57: 跳过"已打开文件夹内部"的 App 图标 —— 文件夹内 App 不应显示桌面指示器
        // （否则重新打开文件夹时名称与指示器重叠、且文件夹内 App 都有指示器，视觉错乱）。
        // 检测 self 的视图层级是否处在某个 SBFolderView 子树内；文件夹【容器】图标本身不在其内部，不受影响。
        {
            // v1.6.66: 重写文件夹内检测 —— 旧逻辑沿祖先链爬 SBFolderView/SBFolderController，
            // 但 iOS16 文件夹内图标实际挂在 SBFloatyFolderScrollView（UIScrollView 子类）下，
            // 其祖先链未必含那两个类名；且打开动画早期图标临时挂在 UIView 下、层级未组装，
            // 都会漏判 → 文件夹内 App 被错误创建桌面指示器、名字被隐藏
            // （日志铁证：IND-OVERLAY bid=taobao container=SBFloatyFolderScrollView）。
            // 同一 bid 在主屏与文件夹里是两个独立图标实例、却共享 sBidToIndicator 里唯一一个指示器对象，
            // 旧逻辑 MKRemoveIndicatorForBid 还会误删主屏那个，导致主屏后台 App 丢失指示。
            // 修正：sFolderOpen 时按"当前容器类型"判定——主屏(SBIconScrollView)/Dock(SBDock*)
            // 之外即视为文件夹内容器(SBFloatyFolderScrollView 等)，不再依赖祖先链爬类名。
            if (MKIsIconInFolder((UIView *)self)) {
                // v1.6.70: 不再"只显示名称并 return"——文件夹内运行中 App 现在也要显示指示器
                // （与主屏一致：名称隐藏、指示器显示在文件夹 overlay）。非运行中 App 自然落到下方
                // !running 分支恢复名称。同一 bid 的主屏/文件夹指示器由 MKOverlayForContainer
                // 自动重父到当前容器，关闭文件夹时 FOLDER CLOSE 刷新会把它重父回主屏 overlay，无重复/无丢失。
                
            }
        }
        if (!bundleID || bundleID.length == 0) {
            
            return;
        }

        BOOL isPending = MKIsPending(bundleID);       // v1.5.6+: 等待300ms的App
        BOOL isFading = MKIsFadingLabel(bundleID);    // v1.5.8: 标签正在渐隐中

        // v1.6.55: 入口门控快照 —— 只给"正在运行的后台 App"打，定位主屏指示器为何不创建。
        // 若某 App 走到这里却既没建指示器、也没打 NO LABEL/RUNNING 日志，看这行即可知卡在哪道门控。
        

        // v1.6.76: 文件夹「内部」运行的 App 现在走下方常规主功能路径各自显示圆点
        // （用户要求「保留里面各自显」）。文件夹【图标】本身挂圆点的逻辑在上方 MKIsFolderIcon 分支。


        // v1.5.3: 使用缓存的标签视图（避免每次都跑 MKFindLabelView 4 重策略）
        UIView *label = MKGetCachedLabel(self);
        UIView *indicator = existingIndicator;

        // 当前被用户打开在前台的 App，桌面上不再显示指示器（避免启动动画残留）
        if (!running || isForeground) {
            
            // ── App 不在运行 / 在前台 → 移除指示器，恢复名字 ──
            // v2.0.66.160: 任一实例存在即撤 bid 全部实例(含 Dock "#dock" 键), 防另一分区残留。
            if (indicator || MKHasAnyIndicatorForBid(bundleID)) MKRemoveIndicatorForBid(bundleID);
            MKRestoreExtraHidden((UIView *)self); // v2.0.66.140: 随名字一起藏的 β点/子 label 一起还(原 MKRestoreBetaOrphan)
            // ★ v2.0.66.90 (B2): 这是【每个非运行/前台图标每次 MKUpdate 必经】的复显路径 ——
            //   关文件夹触发 MKRefreshSubviews(主屏) 时全屏图标都会走到这里, 是闪名的主路径之一。
            //   角标模式我们从不藏名 → 无条件写回是抢控制权的无意义写, 且 opaque=YES 对透明背景的
            //   name label 是客观错误(CA 跳过下层合成 → 渲染未定义内容一帧)。改为与 L3486/L3504
            //   同构的条件恢复: 稳态零写入, 只在确实被我们藏住时(切模式残留)恢复一次。
            //   替换模式路径不变(仍需无条件复显), 仅把 opaque=YES 纠正为 NO。
            // v2.0.66.136: 替换模式也改为条件恢复 —— 无条件 hidden=NO 会把系统藏着的
            //   label(文件夹缩略图 mini 图标 / 负一屏 widget / 回收残留旧名)翻出来 = 两个闪名 bug 的主路径。
            if (label) MKRestoreLabelIfOurs(label);
            MKRemovePending(bundleID);  // v1.5.6+: 清除 pending 状态
            MKRemoveFadingLabel(bundleID); // v1.5.8: 清除渐隐状态
            return;
        }

        // v1.5.8: 标签正在渐隐中 → 不干扰动画，不创建指示器
        // 让 250ms 渐隐动画自然播放，300ms后才创建指示器
        if (isFading) {
            
            return;  // 不做任何操作，让渐隐动画继续
        }

        // v1.5.6+: pending 期间只隐藏标签，不创建指示器（等300ms回调）
        // 标签渐隐已完成（alpha=0），但仍需保持隐藏状态防止系统恢复
        if (isPending) {
            
            if (label && MKHideNamesForView((UIView*)self)) {
                MKHideLabelView(label, bundleID, MKHideOptAlpha | MKHideOptOpaque | MKHideOptAssoc);
            } else if (label) {
                // v2.0.66.87 (B2): 角标模式 —— 名字本就该可见, 交还系统。
                // 只在确实被我们藏住时恢复一次(稳态零写入), 不再无条件写回。
                MKRestoreLabelIfOurs(label);
            }
            return;  // 不创建指示器，等300ms后 MKRefreshIconForBundleID 回调
        }

        // v2.0.66.78 (A4): 原 RDLogRunning(bundleID) 调用已删除(空体死函数)。

        // ── App 正在运行 → 隐藏名字，显示指示器 ──
            if (label) {
                if (MKHideNamesForView((UIView*)self)) {
                    MKHideLabelView(label, bundleID, MKHideOptAlpha | MKHideOptOpaque | MKHideOptAssoc);
                } else {
                    // v2.0.66.87 (B2): 角标模式 —— 交还系统, 仅条件恢复(见 MKRestoreLabelIfOurs)
                    MKRestoreLabelIfOurs(label);
                }
            } else {
            // v1.5.5 诊断：App 在运行但找不到标签
            
        }

        // v1.6.64: 指示器尺寸改由 MKIndicatorFrameInOverlay 内部按 cfg 计算，此处不再需要。

        // ── v1.6.64: 指示器挂在稳定的 overlay 层（图标滚动容器），不再是被回收 SBIconView 的子视图 ──
        // 这样图标滚出屏幕/被回收时，指示器不会随 view 消失或漂到别的 App（根治乱飞+消失）。
        // 容器滚动时 overlay 与图标同处同一滚动坐标系，指示器自动跟随，无需逐帧重定位。
        UIView *container = MKContainerForIconView((UIView *)self);
        UIView *overlay = MKOverlayForContainer(container);
        if (!overlay) {
            // v1.6.74: 文件夹打开动画尚未把 SBFloatyFolderScrollView 组装入树，
            // 此刻容器 overlay 还拿不到 → 不要静默跳过（否则该运行 App 本次开文件夹
            // 漏建指示器，表现为「重复开文件夹时有些 App 没反应 / 那一瞬是空的」）。
            // 下一帧重试，overlay 就绪后自然建出。
            // v2.0.66.138: 🔴 原实现无上限 + block 强持 self —— 图标已被移出窗口(关文件夹后的内部图标 /
            //   编辑模式拖动中的图标)时 overlay 永远拿不到 → 每个 runloop 自排期一次 = 主线程空转 + 视图泄漏。
            //   现: 不在窗口里就不等; 最多重试 12 帧(远超文件夹打开动画组装容器所需); block 弱引用。
            if (!((UIView *)self).window) {
                objc_setAssociatedObject(self, &kMKOverlayRetryKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                return;
            }
            NSUInteger mkTries = [objc_getAssociatedObject(self, &kMKOverlayRetryKey) unsignedIntegerValue];
            if (mkTries >= 12) {
                objc_setAssociatedObject(self, &kMKOverlayRetryKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                return;
            }
            objc_setAssociatedObject(self, &kMKOverlayRetryKey, @(mkTries + 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            __weak SBIconView *mkWeakSelf = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                SBIconView *mkStrong = mkWeakSelf;
                if (mkStrong) MKUpdate(mkStrong);
            });
            return;
        }
        if (objc_getAssociatedObject(self, &kMKOverlayRetryKey))
            objc_setAssociatedObject(self, &kMKOverlayRetryKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CGRect indicatorFrame = MKIndicatorFrameInOverlay(self, overlay, cfg);
        MKCacheGeoForBid(bundleID, self, overlay, cfg, YES);   // v2.0.66.103: 图标可见时刷新几何缓存(离屏页切模式即时重画用)

        // v1.6.64: 统一用「按 bid 索引的 overlay 指示器」作为唯一真相来源（替代旧的 self 子视图关联）。
        // v2.0.66.160: 改按【实例键】查询 —— 悬浮 Dock 最近使用实例用 "<bid>#dock", 与主屏实例各持一份。
        NSString *mkIndKey = MKIndicatorKeyForIconView(bundleID, (UIView *)self);
        indicator = [sBidToIndicator objectForKey:mkIndKey];

        if (!indicator) {
            indicator = [[MKIndicatorDotView alloc] initWithFrame:indicatorFrame];
            ((MKIndicatorDotView *)indicator).mkLocationMode = MKLocationModeForIconView((UIView*)self);
            indicator.tag = kDotTag;
            objc_setAssociatedObject(indicator, &kMKIndicatorBidKey, bundleID, OBJC_ASSOCIATION_RETAIN_NONATOMIC); // v1.6.63: 记录归属，供防乱跑校验
            [(MKIndicatorDotView *)indicator setIconCornerRadius:MKIconCornerRadius((UIView *)self)];
            [(MKIndicatorDotView *)indicator setBadgeCorner:cfg.badgeCorner];
            [(MKIndicatorDotView *)indicator applyConfig];

            // v1.6.11: AutoIcon 模式 — 从图标取主色调作为指示器颜色
            if (cfg.colorMode == MKColorModeAutoIcon) {
                UIColor *iconColor = MKCachedIconColorForBundleID(bundleID);
                [(MKIndicatorDotView *)indicator setIndicatorColor:iconColor];
                [indicator setNeedsDisplay];  // 用新颜色重绘
            }

            // v1.5.7: 渐显动画 — 状态切换时指示器 alpha 0→cfg.opacity 200ms
            BOOL shouldAnimate = MKShouldAnimateIndicator(bundleID);
            MKRemoveAnimateIndicator(bundleID);  // 消费标记（一次性）
            if (sScrolling) shouldAnimate = NO;  // v1.6.56: 滚动中首次创建不渐显，避免 churn 视觉

            // v1.5.9: 添加指示器创建日志（方便追踪横条显示问题）
            // v1.6.55: 创建行自带版本戳，日志被截断也能一眼确认构建版本
            
            // v2.0.66.2: 顺带修主屏 beta 小黄点回收残留(见 MKGetCachedBid 回收清理)

            if (shouldAnimate) {
                indicator.alpha = 0.0f;
                [overlay addSubview:indicator];
                if (!sBidToIndicator) sBidToIndicator = [NSMapTable strongToStrongObjectsMapTable];
                [sBidToIndicator setObject:indicator forKey:mkIndKey];
                if (sHiddenBids && MKHideNamesForView((UIView*)self)) [sHiddenBids addObject:bundleID]; // v1.6.85: 标记此 bid 名字必须隐藏
                CGFloat finalAlpha = cfg.opacity;
                
                [UIView animateWithDuration:0.2 animations:^{
                    indicator.alpha = finalAlpha;
                }];
            } else {
                [overlay addSubview:indicator];
                if (!sBidToIndicator) sBidToIndicator = [NSMapTable strongToStrongObjectsMapTable];
                [sBidToIndicator setObject:indicator forKey:mkIndKey];
                if (sHiddenBids && MKHideNamesForView((UIView*)self)) [sHiddenBids addObject:bundleID]; // v1.6.85: 标记此 bid 名字必须隐藏
            }
            [overlay bringSubviewToFront:indicator];  // v1.6.71: 确保指示器在文件夹 overlay 顶层（z-order）
            
        } else {
            // v1.6.64: 已存在 → 校验是否还在正确的 overlay 上（容器变了需重父）。
            // v1.6.71: 同一 bid 在主屏/文件夹是两处不同图标实例、各自 overlay；
            // 文件夹打开/关闭切换时，若指示器仍挂在旧 overlay（如已移除的文件夹 overlay）上
            // 会不可见。这里检测到 superview 不匹配就重父到当前 overlay。
            if (indicator.superview != overlay) {
                UIView *oldParent = indicator.superview;
                [indicator removeFromSuperview];
                [overlay addSubview:indicator];
                [overlay bringSubviewToFront:indicator];
                
            }
            // 图标离屏时保留最后位置不重算
            if (!CGRectIsEmpty(indicatorFrame)) {
                indicator.frame = indicatorFrame;
                indicator.hidden = NO;
                // v2.0.66.128: 同 MKRepositionIndicator —— indicatorFrame 是按 live 模式算出的,
                //   必须与 mkLocationMode 成对写入, 否则「新几何 + 旧绘制代码」= 巨型实心圆
                //   (角标 90x90 几何被替换分支整框填满)。仅模式真变了才 applyConfig, 免每帧重绘。
                MKIndicatorDotView *ndot = (MKIndicatorDotView *)indicator;
                MKLocationMode nmode = MKLocationModeForIconView((UIView *)self);
                if (ndot.mkLocationMode != nmode) { ndot.mkLocationMode = nmode; [ndot applyConfig]; }
            }
        }

        // v1.6.11: AutoIcon 主色调 —— 创建时上色；后续 layout 取色成功(或从绿兜底修正)时自动重绘
        // 配合 MKCachedIconColorForBundleID 不缓存失败：首次取不到→绿兜底，下次取到真实色→这里自动更新
        if (cfg.colorMode == MKColorModeAutoIcon && indicator) {
            UIColor *iconColor = MKCachedIconColorForBundleID(bundleID);
            MKIndicatorDotView *dot = (MKIndicatorDotView *)indicator;
            UIColor *cur = dot.indicatorColor;
            if (!cur || !CGColorEqualToColor(cur.CGColor, iconColor.CGColor)) {
                [dot setIndicatorColor:iconColor];
                [indicator setNeedsDisplay];
            }
        }
    });
}

// ====================================================================
// 清理所有指示器（处理动画容器残留）
// ====================================================================

// ====================================================================
// v1.6.0: 刷新容器视图内所有 SBIconView（用于文件夹打开等场景）
// ====================================================================

// v1.6.31: SBIconView 类静态化（刷新遍历每节点原本都 NSClassFromString，提为一次性查找）
static Class MKSBIconViewClass(void) {
    static Class c = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        c = NSClassFromString(@"SBIconView");
    });
    return c;
}

static void MKRefreshSubviews(UIView *containerView) {
    MKSafe(^{
        if (!sInitDone || !containerView) return;
        NSMutableArray *stack = [NSMutableArray arrayWithArray:containerView.subviews];
        int refreshed = 0;
        // v1.6.81: collect visual order of in-folder icons for folder indicator rep strategy
        NSMutableDictionary<NSNumber*, NSMutableArray<NSDictionary*>*> *tmpVisual = [NSMutableDictionary dictionary];
        while (stack.count > 0) {
            UIView *v = [stack lastObject];
            [stack removeLastObject];
            if ([v isKindOfClass:MKSBIconViewClass()]) {
                SBIconView *iv = (SBIconView *)v;
                NSString *bid = MKGetCachedBid(iv);
                id icon = [iv icon];
                id fldr = nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                if (icon && [icon respondsToSelector:NSSelectorFromString(@"folder")])
                    fldr = [icon performSelector:NSSelectorFromString(@"folder")];
#pragma clang diagnostic pop
                if (bid.length && fldr) {
                    NSNumber *key = @((NSUInteger)fldr);
                    NSMutableArray *arr = tmpVisual[key];
                    if (!arr) { arr = [NSMutableArray array]; tmpVisual[key] = arr; }
                    [arr addObject:@{@"bid": bid, @"y": @(v.frame.origin.y), @"x": @(v.frame.origin.x)}];
                }
                MKUpdate((SBIconView *)v);
                refreshed++;
            }
            [stack addObjectsFromArray:v.subviews];
        }
        if (tmpVisual.count > 0) {
            if (!sFolderVisualOrder) sFolderVisualOrder = [NSMutableDictionary dictionary];
            for (NSNumber *key in tmpVisual) {
                NSArray *arr = [tmpVisual[key] sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                    CGFloat ya = [a[@"y"] floatValue];
                    CGFloat yb = [b[@"y"] floatValue];
                    if (ya < yb) return NSOrderedAscending;
                    if (ya > yb) return NSOrderedDescending;
                    CGFloat xa = [a[@"x"] floatValue];
                    CGFloat xb = [b[@"x"] floatValue];
                    if (xa < xb) return NSOrderedAscending;
                    if (xa > xb) return NSOrderedDescending;
                    return NSOrderedSame;
                }];
                NSMutableArray *bids = [NSMutableArray arrayWithCapacity:arr.count];
                for (NSDictionary *d in arr) [bids addObject:d[@"bid"]];
                sFolderVisualOrder[key] = bids;
            }
        }
        
    });
}

// v1.6.81: clear pending/fading markers for in-folder running apps before refreshing.
// This eliminates the visible "blank then appears" delay when opening a folder.
static void MKClearPendingInView(UIView *root) {
    if (!root) return;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count > 0) {
        UIView *v = [stack lastObject];
        [stack removeLastObject];
        if ([v isKindOfClass:MKSBIconViewClass()]) {
            SBIconView *iv = (SBIconView *)v;
            NSString *bid = MKGetCachedBid(iv);
            if (bid && bid.length && MKIsAppRunning(bid) && !MKIsForeground(bid)) {
                MKRemovePending(bid);
                MKRemoveFadingLabel(bid);
            }
        }
        [stack addObjectsFromArray:v.subviews];
    }
}

// ====================================================================
// 刷新所有图标
// ====================================================================

// ────────────────────────────────────────────────────────────────────
// v2.0.66.96 (B) 图标遍历根窗口【并集】—— 修「切模式后别页指示器不是每次都回来」
// ────────────────────────────────────────────────────────────────────
// 病根不在 .95 的补做时机, 而在【遍历根】: 本工程所有"找全部 SBIconView"的遍历都以
// [UIApplication sharedApplication].windows 为根, 而这个数组在 iOS 16 SpringBoard 上
// 返回不全 —— 工程自己在 MKRefreshIconForBundleID 头部(L3818)早有记载。
// 于是 .95 把重建推迟到 becomeActive 也只是提高了成功率: 那一刻若 windows 仍不含图标窗口,
// 整趟照样落空 → 用户实测「不是每次成功」。
//
// 修法: 根集取并集 —— 官方 windows ∪ 我们自己两张表里视图的 .window。
//   · sContainerToOverlay 的 key 是图标滚动容器(我们亲手 addSubview 过 overlay), 其 .window 必是图标窗口;
//   · sBidToIconView 的 value 是图标视图本身, 其 .window 同理。
// 注意与 .95 已否决的方案的区别: 那个方案是【拿注册表里的实例直接 MKUpdate】(会对已脱离
//   视图触发 L3570 无上限 dispatch_async 自排期重试, 且注册表非全量实例源); 这里只
//   【拿它取 window】, 遍历仍是从 window 起的全树 BFS → 实例仍是全量、仍走已验证路径。
// 只增不减(官方 windows 全部保留 + 去重), 向后完全兼容; 表为空时退化为原行为。
// 视图已脱离窗口时 .window 返回 nil, 自然被过滤 —— 不会引入野指针根。
// ────────────────────────────────────────────────────────────────────
// v2.0.66.131 (P0) 弱引用表取值统一加固 —— 堵 .130 的 objc_retain UAF
// ────────────────────────────────────────────────────────────────────
// 崩溃事实(SpringBoard .ips, 2026-11-21 16:09, 主线程):
//   objc_retain + 16 ← RunningDotIndicator.dylib + 0x8E7C ← main queue
//   far = 0x102c88588 落在 MobileSafety 与 Choicy 之间的未映射空洞 = 典型 UAF。
//   反汇编: 0x8E64 函数入口第一条指令即 objc_retain 调用方传入的对象;
//   传入 block 捕获 1 个指针, invoke(0xA518) 含 "SBIconScrollView"/"SBDock"
//   分区判据字符串 ⇒ 切模式批量路径从 sBidToIconView(strongToWeak) 取出的
//   SBIconView 在 retain 之前已被系统回收。
//
// 前置声明: MKLiveIconViewsByBid 定义早于 MKIconRootWindows, -Werror 要求先声明。
static NSArray *MKIconRootWindows(void);

// 加固: 所有 sBidToIconView 读取点必须经本入口。三重校验(任一失败返回 nil,
//   调用方走各自的缓存/树遍历兜底):
//    ① 类型必须是 SBIconView;
//    ② 仍在视图树内(window + superview 非空) —— 已脱离 = 正在回收;
//    ③ MKGetCachedBid 若非空必须与请求 bid 一致 —— 防回收复用串位。
//   校验通过后返回 strong 局部, ARC 在使用期间全程持有, 不会中途死亡。
static SBIconView *MKSafeWeakIconViewForBid(NSString *bid) {
    if (!bid.length || !sBidToIconView) return nil;
    SBIconView *iv = [sBidToIconView objectForKey:bid];
    if (!iv || ![iv isKindOfClass:MKSBIconViewClass()]) return nil;
    if (!iv.window || !iv.superview) return nil;
    NSString *liveBid = MKGetCachedBid(iv);
    if (liveBid.length && ![liveBid isEqualToString:bid]) return nil;
    return iv;
}

// 从【当前活着的视图树】按 bid 收集 SBIconView —— 完全不读 sBidToIconView 弱表。
// 用途: 切模式批量重藏名(MKRehideNamesForModeSwitch)。那里 iv 只用于
//   "拿 live label 主动藏" + "逐 icon 判分区", 二者都要求 iv 此刻真在视图树上;
//   从树 BFS 拿到的实例天然满足, 且由 NSDictionary 强持有, 不会在 block 执行途中死亡。
// 离屏页(不在树上)不进本 map —— 它们此刻没有可见 label, 翻到那页时
//   didMoveToWindow / MKUpdate 会按 sHiddenBids 权威补藏, 无需弱表兜底。
static NSDictionary *MKLiveIconViewsByBid(void) {
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    for (UIWindow *w in MKIconRootWindows()) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
        while (stack.count > 0) {
            UIView *cur = [stack lastObject];
            [stack removeLastObject];
            if ([cur isKindOfClass:MKSBIconViewClass()]) {
                NSString *b = MKGetCachedBid((SBIconView *)cur);
                if (b.length) {
                    NSString *mkLiveKey = MKIndicatorKeyForIconView(b, cur);
                    if (!map[mkLiveKey]) map[mkLiveKey] = cur;
                }
            }
            [stack addObjectsFromArray:cur.subviews];
        }
    }
    return map;
}

static NSArray *MKIconRootWindows(void) {
    NSMutableArray *roots = [NSMutableArray array];
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w && ![roots containsObject:w]) [roots addObject:w];
    }
    if (sContainerToOverlay) {
        for (UIView *c in [[sContainerToOverlay keyEnumerator] allObjects]) {
            UIWindow *w = c.window;
            if (w && ![roots containsObject:w]) [roots addObject:w];
        }
    }
    if (sBidToIconView) {
        // v2.0.66.131 (P0): 遍历 strong key(bid) + 统一存活校验, 不直接枚举 weak value。
        for (NSString *b in [[sBidToIconView keyEnumerator] allObjects]) {
            UIWindow *w = MKSafeWeakIconViewForBid(b).window;
            if (w && ![roots containsObject:w]) [roots addObject:w];
        }
    }
    return roots;
}

// v2.0.66.156: 屏上是否仍有「打开的文件夹视图」。
//   .155 两处 watchdog 用 MKFindDescendantView(w, @"SBFolderView") —— 该函数是【精确类名相等】
//   ([NSStringFromClass isEqualToString:])。iOS 16 实际打开的文件夹视图是 SBFolderView 的子类(类名带 Floaty 等)
//   → 精确比对恒失败 → 打开文件夹后约 1~2s(滚动翻停/事件刷新触发 MKRefreshAllIconsNow) watchdog 误判
//   「无文件夹」→ 清 sFolderOpen 并经 MKRestoreNonFolderOverlays() 把 .155 刚藏掉的主屏/Dock overlay
//   全部复原 = 用户实测「只隐藏了 1、2 秒就又出来」。
//   判据: isKindOfClass(接受子类) + 真在窗口且可见(hidden=NO, alpha>0.01), 并排除 SBRootFolderView(主屏根)。
static BOOL MKAnyFolderViewOnScreen(void) {
    Class fvCls = NSClassFromString(@"SBFolderView");
    if (!fvCls) return NO;
    NSArray *wins = MKIconRootWindows();
    for (UIWindow *w in wins) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
        while (stack.count > 0) {
            UIView *v = [stack lastObject];
            [stack removeLastObject];
            if ([v isKindOfClass:fvCls] && v.window && !v.hidden && v.alpha > 0.01f) {
                const char *cn = class_getName([v class]);
                if (!cn || strstr(cn, "RootFolder") == NULL) return YES;
            }
            [stack addObjectsFromArray:v.subviews];
        }
    }
    return NO;
}

// v2.0.66.147 (perf): 全量刷新合并 —— 状态钩子/滚动/文件夹/前后台等 11 处调用点在同一瞬间常连发多次,
//   每次都是全窗口 BFS + 每个图标 MKUpdate。16ms(一帧)内的重复调用合并为一次【尾随】刷新:
//   第一次立即执行, 窗口内后续调用只排一个尾随, 保证最后的状态一定被刷到(不丢更新)。
static void MKRefreshAllIconsNow(void);
static NSTimeInterval sLastFullRefreshTS = 0;
static BOOL sFullRefreshTrailing = NO;
static void MKRefreshAllIcons() {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - sLastFullRefreshTS >= 0.016) {
        sLastFullRefreshTS = now;
        MKRefreshAllIconsNow();
        return;
    }
    if (sFullRefreshTrailing) return;
    sFullRefreshTrailing = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 16 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        sFullRefreshTrailing = NO;
        sLastFullRefreshTS = [NSDate date].timeIntervalSince1970;
        MKRefreshAllIconsNow();
    });
}
static void MKRefreshAllIconsNow(void) {
    MKSafe(^{
        if (!sInitDone) return;
        MKUpdateDockFrame(); // v2.0.66.38: 刷新时同步 dock 容器 window frame 缓存(供物理位置判定)
        // v1.6.78: folder-open watchdog — if sFolderOpen=YES but no SBFolderView in window,
        // reset it so main-screen icons are no longer skipped.
        if (sFolderOpen) {
            // v2.0.66.156: 判据换 MKAnyFolderViewOnScreen(isKindOfClass 接受子类 + 在屏可见) —— 原精确类名
            //   MKFindDescendantView(w, @"SBFolderView") 对 SBFolderView 子类恒失败, 打开文件夹 1~2s 后
            //   滚动翻停触发本函数 → 误清 sFolderOpen 并复原已藏的主屏/Dock overlay。
            BOOL hasFolder = MKAnyFolderViewOnScreen();
            if (!hasFolder) {
                sFolderOpen = NO;
                sFolderShown = NO;   // v2.0.66.156: 确认屏上无文件夹视图后才清 sFolderShown, 防残留永久压住主屏/Dock overlay
                MKRestoreNonFolderOverlays();   // v2.0.66.155: watchdog 清位时同步复原(底线兜底)
            }
        }
        NSArray *windows = MKIconRootWindows();   // v2.0.66.96 (B): 官方 windows 不全 → 并入我方两表的 window
        for (UIWindow *window in windows) {
            NSMutableArray *stack = [NSMutableArray arrayWithObject:window];
            while (stack.count > 0) {
                UIView *current = [stack lastObject];
                [stack removeLastObject];
                if ([current isKindOfClass:MKSBIconViewClass()]) {
                    MKUpdate((SBIconView *)current);
                    // v2.0.66.140: 「保留小黄点」已移除。非替换分区(角标/侧边)名字不藏 → 把过去随名字藏掉的
                    //   β点等子视图还回去(切模式时); 替换分区由 MKUpdate / layoutSubviews 自行处理。
                    if (!MKHideNamesForView((UIView*)current)) {
                        MKRestoreExtraHidden((UIView *)current);
                    }
                    // v2.0.66.46: dock 串名事件兜底 —— 内联进本趟 BFS, 零额外遍历
                    // (取代 v2.0.66.45 在函数尾部再独立 BFS 一整棵树的 MKDockBandSweep)。
                    // 必须放在 MKUpdate 之后: MKUpdate 会为非运行 App 复显名称, 先藏会被它覆盖。
                    // v2.0.66.86: 门控由 MKHideNames() 改 MKFixStrayNames() —— MKDockStrayHide 是
                    // dock 串名的【唯一防线】, 其动作虽是「藏 label」但语义是「纠正 iOS 把旧名字
                    // 渲染到原生无名字的 dock」, 与我们抢不抢名字位无关。.85 随藏名一并关掉 →
                    // 角标模式 dock 串名无人纠正(用户实机复现的直接根因)。
                    if (MKFixStrayNames()) MKDockStrayHide((SBIconView *)current, NULL);
                }
                for (UIView *child in current.subviews) {
                    [stack addObject:child];
                }
            }
        }
        MKPruneStaleDockOverlayIndicators(); // v2.0.66.161: Dock 实例去重/陈旧键回收(稳态)
    });
}

// ====================================================================
// 定向刷新：只更新指定 bundleID 对应的 SBIconView（v1.5.3 性能优化）
// 避免每次状态变化都遍历整个视图层级
// ====================================================================

static void MKRefreshIconForBundleID(NSString *bid) {
    MKSafe(^{
        if (!sInitDone || !bid.length) return;
        // v1.6.60: 优先用 bid→图标视图 注册表（弱引用），不依赖窗口遍历。
        // iOS 16 SpringBoard 在文件夹/滚动/转场等活跃态下，主屏图标视图常不在
        // [UIApplication sharedApplication].windows 的常规遍历可达路径，导致刷新落空、
        // 活跃态下指示器永远建不出来（静止态靠 layoutSubviews 才偶尔建成）。
        // v2.0.66.131 (P0): 统一弱表取值入口(类型/存活/bid 归属三重校验)。
        //   校验失败的旧实例自然落到下方窗口 BFS 兜底, 不再对已回收视图调 MKUpdate。
        SBIconView *regView = MKSafeWeakIconViewForBid(bid);
        if (regView) {
            NSString *regBid = MKGetCachedBid(regView);
            if (regBid && [regBid isEqualToString:bid]) {
                MKUpdate(regView);
            }
        }
        // v2.0.66.160: 🔴 同一 App 可同时在主屏与悬浮 Dock 最近使用出现(同 bid 两个实例)。注册表
        //   每 bid 只存规范实例 → 不能命中即 return(否则另一分区实例永远收不到状态刷新: Dock 有角标,
        //   主屏空白无替换圆点)。照常扫窗补齐其余同 bid 实例: 遍历入口用 MKIconRootWindows(官方
        //   windows 不全), 跳过已刷新的 regView 避免同帧重复 MKUpdate。
        NSArray *windows = MKIconRootWindows();
        int walked = 0;
        for (UIWindow *window in windows) {
            NSMutableArray *stack = [NSMutableArray arrayWithObject:window];
            while (stack.count > 0) {
                UIView *current = [stack lastObject];
                [stack removeLastObject];
                if ([current isKindOfClass:MKSBIconViewClass()]) {
                    SBIconView *iv = (SBIconView *)current;
                    if (iv != regView) {
                        NSString *ivBid = MKGetCachedBid(iv);
                        if (ivBid && [ivBid isEqualToString:bid]) {
                            walked++;
                            MKUpdate(iv);
                        }
                    }
                }
                for (UIView *child in current.subviews) {
                    [stack addObject:child];
                }
            }
        }
        
    });
}

// ====================================================================
// v1.5.8: 标签渐隐动画（前台→后台时，标签 alpha 1→0 的 250ms 渐隐）
// 替代 v1.5.6 的瞬间隐藏，让过渡更自然
// ====================================================================

static void MKFadeOutLabelForBundleID(NSString *bid) {
    MKSafe(^{
        if (!sInitDone || !bid.length) return;
        if (!MKHideNames()) return;  // 无任何分区为替换模式 → 无名字需渐隐(快速路径; 混搭下逐 icon 判据见循环内)
        MKAddFadingLabel(bid);  // v1.5.8: 标记渐隐状态

        BOOL fadeStarted = NO;  // v1.6.0: 追踪是否实际启动了渐隐动画
        NSArray *windows = [UIApplication sharedApplication].windows;
        for (UIWindow *window in windows) {
            NSMutableArray *stack = [NSMutableArray arrayWithObject:window];
            while (stack.count > 0) {
                UIView *current = [stack lastObject];
                [stack removeLastObject];
                if ([current isKindOfClass:MKSBIconViewClass()]) {
                    SBIconView *iv = (SBIconView *)current;
                    NSString *ivBid = MKGetCachedBid(iv);
                    if (ivBid && [ivBid isEqualToString:bid]) {
                        UIView *label = MKGetCachedLabel(iv);
                        // v2.0.66.126: 混搭模式 —— 仅该图标所属分区为替换模式才渐隐其名字;
                        // 非替换分区(如主屏=角标/竖条)的名字交还系统, 不渐隐、保持可见。
                        if (label && MKHideNamesForView((UIView *)iv)) {
                            // v1.5.8: 250ms 渐隐动画（alpha 1→0）
                            fadeStarted = YES;
                            // v2.0.66.138: 按位记账(只记真正要翻掉的位)
                            MKAddLabelOwned(label, (label.hidden ? 0 : MKOwnHidden)
                                                 | ((label.alpha > 0.01f || label.layer.opacity > 0.01f) ? MKOwnAlpha : 0));
                            BOOL mkPrevH = sMKOurHide; sMKOurHide = YES;   // 动画 block 同步执行, 标记覆盖其中写入
                            [UIView animateWithDuration:0.25
                                                  delay:0
                                                options:UIViewAnimationOptionAllowAnimatedContent
                                             animations:^{
                                label.alpha = 0.0f;
                                label.layer.opacity = 0.0f;
                            } completion:^(BOOL finished) {
                                MKRemoveFadingLabel(bid);
                                // v2.0.66.138: 🔴 completion 不再无条件藏名。250ms 内若 App 回到前台 / 退出,
                                //   复显已经执行过(所有权已清) → 这里再 hidden=YES 就是「永久藏名」;
                                //   label 若已被回收给别的图标, 藏的就是别人的名字。三项任一不符即放弃。
                                if (!MKLabelOwned(label)) return;                       // 已被复显(或交还系统)
                                if (!MKIsAppRunning(bid) || MKIsForeground(bid)) return; // 不再是「后台运行」
                                NSString *curBid = MKLabelToBid(label);
                                if (curBid.length && ![curBid isEqualToString:bid]) return; // 已被回收给别的图标
                                MKHideLabelView(label, bid, MKHideOptOpaque | MKHideOptAssoc);
                            }];
                            sMKOurHide = mkPrevH;
                        }
                    }
                }
                for (UIView *child in current.subviews) {
                    [stack addObject:child];
                }
            }
        }

        // v1.6.0: 如果渐隐动画没有启动（找不到图标或label=nil），
        // 250ms后自动清除fading状态，防止isFading永远卡住
        // 这处理了文件夹内图标（关闭时不在视图层级）和Dock图标（无label）的情况
        if (!fadeStarted) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                MKRemoveFadingLabel(bid);
            });
        }
    });
}

static void MKRestoreLabelForBundleID(NSString *bid) {
    MKSafe(^{
        if (!sInitDone || !bid.length) return;
        MKRemoveFadingLabel(bid);  // v1.5.8: 清除渐隐标记
        MKRemovePending(bid);      // v1.5.8: 清除 pending 标记
        // v2.0.66.85: 角标模式名字永不藏（MKFadeOutLabelForBundleID 已早退）→ 下面这趟
        // 全窗口 BFS 找到的 label 本来就是可见的, 恢复动画等于给每个匹配图标白跑一次
        // 0.15s 动画。标记清理保留（幂等、廉价）, BFS 整段跳过。
        if (!MKHideNames()) return;  // 无任何分区为替换模式 → 无需恢复动画(快速路径; 混搭下逐 icon 判据见循环内)
        NSArray *windows = [UIApplication sharedApplication].windows;
        for (UIWindow *window in windows) {
            NSMutableArray *stack = [NSMutableArray arrayWithObject:window];
            while (stack.count > 0) {
                UIView *current = [stack lastObject];
                [stack removeLastObject];
                if ([current isKindOfClass:MKSBIconViewClass()]) {
                    SBIconView *iv = (SBIconView *)current;
                    NSString *ivBid = MKGetCachedBid(iv);
                    if (ivBid && [ivBid isEqualToString:bid]) {
                        UIView *label = MKGetCachedLabel(iv);
                        // v2.0.66.126: 混搭模式 —— 仅该图标所属分区为替换模式才做恢复动画;
                        // 非替换分区名字本就可见, 无需我们动画恢复(交还系统)。
                        // v2.0.66.136: 只还我们藏的; 缩略图 / foreign 容器内的不还(原生无名)
                        if (label && MKHideNamesForView((UIView *)iv) && MKLabelOwned(label)
                            && !MKViewInFolderThumb(label) && MKForeignContainerCtx(label) == nil) {
                            MKWriteOwnedRestore(label, YES);   // v2.0.66.138: 0.15s 淡回, 按位还 + hook 透传
                            MKAssocLabelBid(label, nil);
                        } else if (label && !MKLabelOwned(label)) {
                            MKAssocLabelBid(label, nil);
                        }
                    }
                }
                for (UIView *child in current.subviews) {
                    [stack addObject:child];
                }
            }
        }
    });
}

// ====================================================================
// 动画感知的状态变更处理（v1.5.8）
// - App 进入前台：立即移除指示器（0ms 延迟，避免动画残留）
// - App 返回后台：标签 250ms 渐隐 + 300ms 后指示器 200ms 渐显
//   → 自然交叉淡入淡出，只有约 50ms 空档
// - App 退出：立即移除指示器 + 恢复标签
// ====================================================================

static void MKOnStateChange(NSString *bid, BOOL running, BOOL foreground) {
    if (!sInitDone || !bid.length) return;
    MKScheduleDockPrune();  // v2.0.66.162: 去抖清最近使用轮换残留(覆盖本函数所有分支)
    // v1.6.30: 黑名单 App（含桌面有图标的越狱工具 Sileo / Dopamine / Filza 等）
    // 不走任何名称渐隐 / 指示器逻辑 —— 反正不显示指示器，名字就保持原样，
    // 避免「名字被渐隐淡出、却没有指示器顶上」的空档（之前观察到的问题）。
    if (MKIsBlacklisted(bid)) return;

    // v1.6.76: 文件夹内容代际 +1（里面 App 运行态变了），并刷新所有文件夹图标
    // v2.0.64: 代际 +1 已下放到 MKRefreshFolderIcons 内（避免单次状态变更双 +1），这里仅调度刷新
    if (sInitDone) dispatch_async(dispatch_get_main_queue(), ^{ MKRefreshFolderIcons(); });

    // v1.6.69: 文件夹打开期间，跳过一切 label 渐隐/指示器逻辑。
    // 否则文件夹内 App 发生 fg→bg 状态切换（打开文件夹瞬间前台 App 退后台）会触发
    // 后台分支的 250ms 渐隐，把文件夹内 App 名称淡出、稍后又被 sFolderOpen 守卫拉回可见
    // → 肉眼"名称闪一下"。簿记（running set / foreground）已由 SBApplication hook 在调用前完成，
    // 这里只管视觉副作用；文件夹关闭时 FOLDER CLOSE 刷新会按正确状态复位。
    // 注意：仍调用 MKStateDidChange 保持去重表新鲜，避免关闭后某次状态切换
    // 被误判为"未变"而漏显指示器（否则 sLastState 在文件夹期间会变陈旧）。
    if (sFolderOpen) {
        MKStateDidChange(bid, running, foreground);
        // v1.6.79: while folder open, an app state change (e.g. fg->bg) used to only
        // update bookkeeping; in-folder indicator then waited for the 300ms pending
        // callback to clear -> visible "blank then appears". Clear pending/fading now and
        // refresh immediately (main-screen icons are FOLDER-GUARD skipped, safe);
        // in-folder running apps get their indicator on the next frame.
        
        MKRemovePending(bid);
        MKRemoveFadingLabel(bid);
        dispatch_async(dispatch_get_main_queue(), ^{ MKRefreshAllIcons(); });
        return;
    }

    // 状态去重：同一 bundleID 的 (running, foreground) 没变就跳过
    // 这能消除 _noteProcess + _setInternalProcessState 重复触发的问题
    if (!MKStateDidChange(bid, running, foreground)) return;

    if (foreground) {
        // ── App 进入前台 → 立即移除指示器（避免动画残留）──
        MKRemovePending(bid);     // 清除 pending 状态
        MKRemoveFadingLabel(bid); // v1.5.8: 清除渐隐状态
        dispatch_async(dispatch_get_main_queue(), ^{
            MKRefreshIconForBundleID(bid);
        });
    } else if (running) {
        // v1.6.31: 只在 App 确实在我们的 running set 中（用户打开/用过）才做标签/指示器逻辑。
        // 纯后台被 iOS 拉起、从未前台过的 App 不在集合里 → 直接跳过，名字保持原样、不亮指示器。
        if (!MKIsAppRunning(bid)) return;
        // ── v2.0.66.87 (B1): 角标模式立即建指示器, 整套渐隐排期交还系统 ──
        // 下面 250ms 渐隐 + 300ms 延迟建 + 800ms 备用刷新这一整套排期, 唯一设计动机写在
        // 原注释里: 「等返回动画结束 + 标签渐隐接近完成」再建指示器, 免名字与圆点重叠一瞬。
        // 角标模式【不藏名、不抢名字位】→ 动机整体消失, 而代价是实打实的:
        //   · MKAddPending/MKAddAnimateIndicator 进两个状态集, 而 layoutSubviews 里
        //     `MKIsPending || MKIsFadingLabel` 那处早退是【无条件】的(.85 改)
        //     → 300ms 内该图标 layoutSubviews 全部被跳过, 指示器晚 300ms 才出现;
        //   · 两个 dispatch_after 各带一次全量 MKRefreshIconForBundleID, 主线程忙时堆积;
        //   · 300ms 内 App 又回前台 → 走 MKRestoreLabelForBundleID(自 .85 已早退成空操作) 纯空转。
        // 渐显动画标记保留 —— 那是我们【自己的 overlay 指示器】的 alpha 动画, 与藏名无关。
        if (!MKHideNames()) {
            MKAddAnimateIndicator(bid);
            dispatch_async(dispatch_get_main_queue(), ^{
                MKRefreshIconForBundleID(bid);
            });
            return;
        }
        // ── App 返回后台 → v1.5.8: 标签渐隐 + 指示器渐显 ──
        // 标签不再瞬间消失：250ms 渐隐 alpha 1→0
        // 300ms 后创建指示器并 200ms 渐显 alpha 0→cfg.opacity
        MKAddPending(bid);          // 标记为"等待指示器"
        MKAddAnimateIndicator(bid); // 标记渐显动画（一次性消费）

        // v1.5.8: 标签渐隐动画（替代 v1.5.6 的瞬间隐藏）
        dispatch_async(dispatch_get_main_queue(), ^{
            MKFadeOutLabelForBundleID(bid);
        });

        // 延迟300ms创建指示器（等返回动画结束 + 标签渐隐接近完成）
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            MKRemovePending(bid);      // 清除 pending 状态
            MKRemoveFadingLabel(bid);  // v1.6.0: 清除渐隐状态（防文件夹/Dock无label导致isFading卡住）
            if (!MKIsForeground(bid) && MKIsAppRunning(bid)) {
                MKRefreshIconForBundleID(bid);  // 创建指示器（带渐显动画）
            } else {
                // 300ms内App又变前台或退出了 → 恢复标签
                MKRestoreLabelForBundleID(bid);
                MKRemoveAnimateIndicator(bid);  // 清除渐显标记
            }
        });

        // v1.6.0: 备用刷新 — 800ms后再试一次
        // 300ms dispatch_after 在动画期间可能被堆积，主线程忙碌导致延迟
        // 800ms 后动画一定已结束，此时再刷新确保指示器可靠创建
        // 同时清除残留的 pending/fading 状态（文件夹/Dock图标可能找不到label导致状态卡住）
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            MKRemoveFadingLabel(bid);  // v1.6.0: 确保清除（防止文件夹/Dock标签找不到导致isFading卡住）
            MKRemovePending(bid);      // v1.6.0: 确保清除
            if (MKIsAppRunning(bid) && !MKIsForeground(bid)) {
                MKRefreshIconForBundleID(bid);
            }
        });
    } else {
        // App exit: remove indicator + restore label immediately
        MKRemovePending(bid);
        MKRemoveFadingLabel(bid);
        // v1.6.78: direct overlay cleanup by bid (in case MKUpdate gates skip removal)
        MKRemoveIndicatorForBid(bid);
        MKRestoreLabelForBundleID(bid);
        dispatch_async(dispatch_get_main_queue(), ^{
            MKRefreshIconForBundleID(bid);
        });
    }
}

// ====================================================================
// 延迟初始化（15 秒后执行，不阻塞 SpringBoard 启动）
// ====================================================================

static void MKDelayedInit() {
    

    // ─── 步骤 1：系统黑名单 ──────
    MKInitBlacklist();

    // ─── v1.6.86：源头级藏名 hook（SBIconLegibilityLabelView + 子类树 setHidden:/setAlpha: swizzle）───
    // 在 MKRefreshAllIcons 之前安装，确保首次刷新时藏名即生效。
    MKInstallLabelHook();

    // ─── 步骤 2：路径缓存 ──────
    MKBuildPathCache();

    // ─── 步骤 3：SBApplicationController 初始同步 ──────
    if (!sRunningSet) sRunningSet = [NSMutableSet set];
    MKSyncFromSBAppCtrl();

    // ─── 步骤 4：进程枚举辅助 ──────
    MKComputeRunningSetFromProc();

    
    

    // ─── v2.0.66.107: 读回落盘的几何缓存(必须在首次刷新之前, 让切模式迁移一上来就有热缓存) ──────
    MKLoadGeoCache();

    // ─── 标记初始化完成 ──────
    sInitDone = YES;
    


    // ─── 首次刷新所有图标 ──────
    MKRefreshAllIcons();
    MKRefreshFolderIcons();
}

// v2.0.66.87: locationMode 切换一次性迁移 —— 恢复所有被我们藏过的 label + 清权威集合。
//
// 【为什么必须有这段】原先「替换 → 角标」切换时恢复名字的唯一执行路径是
// MKUpdate running 分支的 else（把 label 无条件写回 hidden=NO/alpha=1）。
// .87 要把那三处 else 改成「条件恢复」(B2, 只在确实被藏时才写) 就必须先有一条
// 显式的迁移路径, 否则一旦某图标此刻不在窗口层级里(离屏/文件夹内/dock 回收槽),
// 它的 label 永远等不到那次写回 → 名字保持 hidden=YES 永不复原。
// MKRestoreLabelForBundleID 帮不上: 它自 .85 起 `if (!MKHideNames()) return;` 已早退。
//
// 判据: 只认「我们藏的」—— label 带 kMKLabelBidKey 关联键(MKAssocLabelBid 写入)
// 或 bid ∈ sHiddenBids。系统自己藏的 label(dock/负一屏 stray、编辑抖动中间态)
// 一律不碰 —— 否则会把 MKFixStrayNames() 刚擦掉的 stray 名字重新翻出来(.85 血案同源)。
static void MKMigrateLocationMode(void) {
    MKSafe(^{
        if (!sInitDone) return;
        // v2.0.66.96 (B): 官方 windows 不全 → 已并入我方两表元素的 window。
        // v2.0.66.97 (D): 再补一类根 —— sContainerToOverlay 里【window 为 nil】的容器。
        //   window 非 nil 的容器其 window 已被 (B) 并进根集, 无需重复; window 为 nil 说明
        //   该容器整棵子树不在任何可达窗口树内(切模式那一刻的典型状态), 这些图标的 label
        //   若不单独作根就永远等不到迁移 → 名字保持 hidden=YES 永不复原(本函数存在的理由)。
        NSMutableArray *roots = [NSMutableArray arrayWithArray:MKIconRootWindows()];
        if (sContainerToOverlay) {
            for (UIView *c in [[sContainerToOverlay keyEnumerator] allObjects]) {
                if (c && !c.window && ![roots containsObject:c]) [roots addObject:c];
            }
        }
        for (UIView *window in roots) {
            NSMutableArray *stack = [NSMutableArray arrayWithObject:window];
            while (stack.count > 0) {
                UIView *current = [stack lastObject];
                [stack removeLastObject];
                // 只认 label-like 视图（与 layoutSubviews 兜底同款零分配判定）
                BOOL isL = [current isKindOfClass:[UILabel class]] ||
                           (strstr(class_getName([current class]), "Label") != NULL);
                if (isL && (current.hidden || current.alpha <= 0.01f)) {
                    BOOL ours = MKLabelOwned(current);   // v2.0.66.136: 只认所有权标记
                    if (ours) {
                        // stray 容器内的 label 不复显 —— 这些位置原生无名字, 复显 = 制造 bug。
                        // MKFixStrayNames() 恒真, 下一帧也会再擦一遍, 但这里先别添乱。
                        // v2.0.66.88: 判据与 MKRestoreLabelIfOurs 对齐 —— 文件夹缩略图在
                        // 角标模式下已交还系统(不再擦), 故此时【必须】复原我们过去藏的,
                        // 否则切到角标模式后缩略图里那些名字永久 hidden=YES(残留干预)。
                        // 本函数在 reload 之后调用 → MKHideNames() 已是新模式的值。
                        // v2.0.66.89: 角标模式改用 MKBadgeMayEraseName —— 它把「dock 里的
                        // 文件夹缩略图」从不复显名单里排除(我们已不再擦它 → 过去藏的必须还)。
                        // 替换模式分支一字不变(foreign || thumb)。
                        // v2.0.66.121: 混搭模式 —— 逐 label 判据(按 label 所属分区模式), 不再用全局 MKHideNames()
                        BOOL mkKeepHidden = MKHideNamesForView(current)
                              ? (MKForeignContainerCtx(current) != nil || MKViewInFolderThumb(current))
                              : MKBadgeMayEraseName(current);
                        if (mkKeepHidden) {
                            objc_setAssociatedObject(current, &kMKLabelBidKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                        } else {
                            [current.layer removeAllAnimations];
                            MKWriteOwnedRestore(current, NO);   // v2.0.66.138
                            objc_setAssociatedObject(current, &kMKLabelBidKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                        }
                    }
                }
                for (UIView *child in current.subviews) {
                    [stack addObject:child];
                }
            }
        }
        // 权威集合清空: 两个方向都该清。
        //  · → 角标: sHiddenBids 恒空是该模式的不变量, 残留会让源级 setHidden/setAlpha hook 继续强藏。
        //  · → 替换: 残留的旧表项对应的 label 可能已被回收复用, 留着只会误藏。
        //    正确的表项会在下面 MKRefreshAllIcons → MKUpdate 藏名时重新写入。
        if (sHiddenBids) [sHiddenBids removeAllObjects];
        if (sHiddenLabelToBid) [sHiddenLabelToBid removeAllObjects];
        // 排期状态集合也清: 角标模式不再排 300ms/800ms(见 MKStateDidChange), 残留 bid 会让
        // layoutSubviews 的 `MKIsPending || MKIsFadingLabel` 无条件早退一直命中 → 指示器建不出来。
        if (sPendingBIDs)    [sPendingBIDs removeAllObjects];
        if (sFadingLabelBIDs) [sFadingLabelBIDs removeAllObjects];
    });
}

// ────────────────────────────────────────────────────────────────────
// v2.0.66.95 跨模式重建「补做」机制
// ────────────────────────────────────────────────────────────────────
// 用户实机 .94: 「切换模式时只有返回桌面时的那屏会立马切换, 其他屏的有运行的 App
// 需要重新点开一下界面才会重新出现指示器」。
//
// 根因: 切模式的 Darwin 通知抵达时, 用户人在【设置 App】里 —— SpringBoard 不在前台,
//   主屏视图树此刻不可用/未布局。而 .92 修法是「MKRemoveAllIndicators() 全删 +
//   MKRefreshAllIcons() 重建」:
//     · 删除立刻生效(sBidToIndicator 是内存表, 与视图树无关) → 所有页全空;
//     · 重建走 [UIApplication windows] BFS → 此刻【一个图标也遍历不到】, 整趟落空。
//   本工程早在 MKRefreshIconForBundleID 头部就记载过这个坑(iOS 16 SpringBoard 活跃态下
//   主屏图标视图常不在窗口遍历可达路径), 当时的对策是改用 sBidToIconView 注册表。
//   删完又建不出来 → 唯一恢复通道退化成每个图标自己的 layoutSubviews(L4582 的
//   `if (!indicator) { ... MKUpdate(self); }`), 而它只对【用户实际走到的那一页】触发
//   → 精确对应用户描述。
//   这正是 .92 注释里作为「可接受代价」记下的二级病灶换了症状: .92 之前是「别页指示器
//   存在但 frame 是旧模式量级」(巨点/错位小弧), .92 之后变成「别页指示器干脆不存在」。
//
// 修法: 【删除仍留在不可见窗口内】(此时删无闪烁, 是 .92 选这个时机的正当理由),
//   但把【重建】推迟到主屏真正活过来。SpringBoard 回前台必发
//   UIApplicationDidBecomeActiveNotification(见 %ctor 内该观察者的既有断言 ——
//   v1.6.72 正是靠它根治「解锁后指示器不回来」), 由它消费 pending 标记补做重建。
//
// ⚠️ 为什么不改用 sBidToIconView 注册表补刷(第一直觉方案, 已否决):
//   ① 若图标视图仍在窗口树内, 窗口 BFS 本就能遍历到, 注册表纯冗余;
//   ② 若图标视图已脱离(superview == nil), 对它调 MKUpdate 会命中 L3570 的
//      `if (!overlay) { dispatch_async(^{ MKUpdate(self); }); return; }` ——
//      该重试【无次数上限】, 对永久脱离的视图就是自我排期的无限循环烧 CPU。
//   ③ 注册表每个 bid 只存「最后一次 MKUpdate 的实例」, 本就不是全量视图源。
//   故正解是「等树活过来再走原本那条已验证的路径」, 而不是换遍历源。
//
// 三波(立即 + 0.6s + 1.5s)而非一次: becomeActive 抵达时主屏虽已入树, 离屏页的
//   SBIconListView 可能尚未完成布局 → convertRect 得到的是过渡态几何。首波保证
//   指示器【存在】(不存在才是用户能看见的 bug), 后两波经 MKUpdate 复用分支
//   (L3642 `if (!CGRectIsEmpty(indicatorFrame))`) 把 frame 校正到位。
//   这个「一次即时 + 一次延迟兜底」的形状与 MKUnlockRestore(L490/L495) 完全同构。
// v2.0.66.104: 废弃上面的 becomeActive / pending / 三波机制 —— 模式切换改在 MKPrefsChangedCallback
//   的 modeChanged 分支直接调 MKMigrateIndicatorsInPlace(MKConfig sharedConfig), 用几何缓存原地
//   重画所有指示器(离屏页也命中缓存), 不依赖 becomeActive / 不 BFS / 不波次。下方大段注释描述的
//   即是被废弃的策略, 仅作考古保留。
static void MKMigrateIndicatorsInPlace(MKConfig *cfg);

// ────────────────────────────────────────────────────────────────────
// v2.0.66.96 (C) 反查「与指示器同 overlay 坐标系的图标实例」
// ────────────────────────────────────────────────────────────────────
// 修「替换模式拖参数不是每个 App 都即时更新」。
//
// 🔴 先坐实一个死码事实: .92 写的护栏 `[iv isDescendantOfView:ov]`(ov = ind.superview = overlay)
//   【恒为 false】—— MKOverlayForContainer 是 `[container addSubview:ov]`, 图标视图是 container
//   的另一侧后代, 从来不在 overlay 子树内。所以那段 frame 重算自 .92 引入起【一次都没跑过】。
//   替换模式参数之所以「有些 App 会更新」, 靠的是回调末尾 MKRefreshAllIcons → MKUpdate 复用分支
//   (L3642 `indicator.frame = indicatorFrame`) —— 而它只覆盖 BFS 可达的图标 → 当前页更新、别页不更新,
//   与用户实机描述逐字吻合。
//
// 正解: 从 overlay 的【容器】(ov.superview)子树 BFS 反查 bid 匹配的 SBIconView。
//   这样拿到的实例天然与该指示器同处一个 overlay 坐标系 —— 「防指示器飘到别页」的目的由
//   【构造方式】保证, 不再需要一个恒假的事后判据。
//   · 不调 MKOverlayForContainer(不懒建 overlay), 沿用 .92 的这条约束;
//   · 算不出仍一字不动(下方 !CGRectIsEmpty 守卫), 沿用 .92 的保守原则;
//   · 顺带覆盖文件夹指示器(key 为 __folder__%p, 永不进 sBidToIconView) —— 键按
//     MKIsFolderIcon 合成, 与 MKUpdate 文件夹分支(L3195)同款; 它调的正是同一个
//     MKIndicatorFrameInOverlay + MKIconCornerRadius, 故语义一致、无新风险。
// 跳过 overlay 自身子树: 那里只有我们的指示器, 不含图标, 顺带省一段遍历。
// 只在 prefs 变更时调用(非热路径), 每个 overlay 只 BFS 一次(下方 ovCache)。
// v2.0.66.104: 跨模式(MKMigrateIndicatorsInPlace)已改用几何缓存, 不再调用本函数; 但本函数仍被
//   「同模式参数变更」循环(下方 L4624 区域)使用 —— 同模式改 dotSize/badgeCorner 等需按【新 cfg】实时
//   重算 frame, 缓存只存旧尺寸给不了新 frame, 故同模式仍需本 BFS 取 live iv 重算(离屏页取不到 → 跳过,
//   退化为访问时由 MKUpdate 复位, 与 .97 行为一致)。
static NSDictionary *MKBidToIconViewUnderOverlay(UIView *ov) {
    if (!ov) return nil;
    UIView *container = ov.superview;
    if (!container) return nil;
    Class ivCls = MKSBIconViewClass();
    if (!ivCls) return nil;
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    NSMutableArray *stack = [NSMutableArray arrayWithObject:container];
    while (stack.count > 0) {
        UIView *cur = [stack lastObject];
        [stack removeLastObject];
        if (cur == ov) continue;   // overlay 子树内只有指示器, 无图标
        if ([cur isKindOfClass:ivCls]) {
            SBIconView *iv = (SBIconView *)cur;
            NSString *key = nil;
            if (MKIsFolderIcon(iv)) {
                id fIcon = [iv icon];
                if (fIcon) key = [NSString stringWithFormat:@"__folder__%p", fIcon];
            } else {
                // v2.0.66.160: 与 sBidToIndicator 同键口径(Dock 实例带 "#dock"), 否则同 bid 两实例互撞。
                key = MKIndicatorKeyForIconView(MKGetCachedBid(iv), (UIView *)iv);
            }
            if (key.length && !map[key]) map[key] = iv;
        }
        for (UIView *sub in cur.subviews) [stack addObject:sub];
    }
    return map;
}

// v2.0.66.161: Dock overlay 实例级去重 + 陈旧指示器回收
// 场景: 悬浮 Dock「最近使用」槽位轮换、或同 bid 主屏/Dock 两实例并存时,
//   overlay 上可能同时留有两枚 kDotTag 视图(一枚停在旧槽位坐标/旧 AutoIcon 主色,
//   其键仍留在 sBidToIndicator; 重开 App 后两枚都被刷成固定色 → 双弧/双条不消失)。
// 判据(保守 Dock-only):
//   ① 只扫 Dock 容器(sContainerToOverlay 中类名 MKClassNameIsDock)的 overlay;
//   ② 每枚 kDotTag 视图的关联键须能映射到该 overlay 容器的 live 图标实例键
//      (精确键, 或 bid ↔ bid#dock 旧口径互换); __folder__ 合成键跳过;
//   ③ 同一 live 实例键多枚视图时, 优先保留 sBidToIndicator 以该键登记的那枚,
//      否则保留 frame 最接近当前几何的一枚; 其余连视图带 map 键一起撤。
// 🔴 不动 sHiddenBids / sHiddenLabelToBid(跨实例共享藏名权威), 不写任何 label 属性。
// v2.0.66.163: prune 里清 map 条目必须按【登记键】否则 Dock 实例清不掉 —— 创建时(MKUpdate)关联键
//   写的是纯 bundleID, 而 map 键对 Dock 实例是 "<bid>#dock"(.160 起)。只按关联键删 → objectForKey:bid
//   永远不对 → 强持已移除旧视图(泄漏), 且下次 MKUpdate 还能捞出旧对象复活(走 else 分支重挂回 overlay)。
//   关联键不动(解锁揭示循环 MKIsAppRunning(indBid) 依赖它是纯 bid), 这里两个候选键都验身份后删。
static void MKDropIndicatorMapEntry(UIView *ind, NSString *assocBid) {
    if (!sBidToIndicator || !ind || !assocBid.length) return;
    if ([sBidToIndicator objectForKey:assocBid] == ind) [sBidToIndicator removeObjectForKey:assocBid];
    NSString *mkDockKey = [assocBid stringByAppendingString:@"#dock"];
    if ([sBidToIndicator objectForKey:mkDockKey] == ind) [sBidToIndicator removeObjectForKey:mkDockKey];
}

static void MKPruneStaleDockOverlayIndicators(void) {
    if (!sBidToIndicator || !sContainerToOverlay) return;
    // v2.0.66.162: 去掉 sScrolling —— prune 只删「同实例多余/无 live 对应」的视图, 优先保留
    //   sBidToIndicator 登记者, 绝不删某 live 实例唯一那枚, 滚动中执行也安全。
    if (sLocked || sUnlockFading || sFolderOpen || sFolderShown || sFolderClosing) return;
    MKConfig *cfg = [MKConfig sharedConfig];
    if (!cfg) return;
    NSArray *conts = [[sContainerToOverlay keyEnumerator] allObjects];
    for (UIView *cont in conts) {
        if (![cont isKindOfClass:[UIView class]]) continue;
        char cn[128] = {0};
        strncpy(cn, object_getClassName(cont), sizeof(cn) - 1);
        if (!MKClassNameIsDock(cn)) continue;
        UIView *ov = [sContainerToOverlay objectForKey:cont];
        if (!ov || !ov.window) continue;
        NSDictionary *live = MKBidToIconViewUnderOverlay(ov);
        if (!live.count) continue;
        NSMutableArray *views = [NSMutableArray array];
        for (UIView *sub in ov.subviews) {
            if (sub.tag == kDotTag) [views addObject:sub];
        }
        if (!views.count) continue;   // v2.0.66.163: 原 <=1 早退会漏掉「只残留一条」; BFS 在其之前已跑完, 去早退零开销
        NSMutableDictionary<NSString*, NSMutableArray<UIView*> *> *groups = [NSMutableDictionary dictionary];
        NSMutableArray<UIView*> *stale = [NSMutableArray array];
        for (UIView *ind in views) {
            NSString *key = (NSString *)objc_getAssociatedObject(ind, &kMKIndicatorBidKey);
            if (![key isKindOfClass:[NSString class]] || key.length == 0) { [stale addObject:ind]; continue; }
            if ([key hasPrefix:@"__folder__"]) continue;
            NSString *liveKey = nil;
            if (live[key]) liveKey = key;
            else if ([key hasSuffix:@"#dock"]) {
                NSString *plain = MKPlainBidFromIndicatorKey(key);
                if (live[plain]) liveKey = plain;
            } else {
                NSString *dockKey = [key stringByAppendingString:@"#dock"];
                if (live[dockKey]) liveKey = dockKey;
            }
            if (!liveKey) { [stale addObject:ind]; continue; }
            NSMutableArray *g = groups[liveKey];
            if (!g) { g = [NSMutableArray array]; groups[liveKey] = g; }
            [g addObject:ind];
        }
        for (NSString *liveKey in groups) {
            NSArray *g = groups[liveKey];
            if (g.count <= 1) continue;
            UIView *keep = [sBidToIndicator objectForKey:liveKey];
            if (![g containsObject:keep]) {
                SBIconView *iv = live[liveKey];
                CGRect expect = MKIndicatorFrameInOverlay(iv, ov, cfg);
                CGFloat best = CGFLOAT_MAX;
                for (UIView *cand in g) {
                    CGRect f = cand.frame;
                    CGFloat d = fabs(f.origin.x - expect.origin.x) + fabs(f.origin.y - expect.origin.y);
                    if (d < best) { best = d; keep = cand; }
                }
            }
            for (UIView *ind in g) {
                if (ind == keep) continue;
                [ind removeFromSuperview];
                NSString *k = (NSString *)objc_getAssociatedObject(ind, &kMKIndicatorBidKey);
                MKDropIndicatorMapEntry(ind, k);   // v2.0.66.163: 双键试删(纯 bid / bid#dock)
            }
        }
        for (UIView *ind in stale) {
            [ind removeFromSuperview];
            NSString *k = (NSString *)objc_getAssociatedObject(ind, &kMKIndicatorBidKey);
            MKDropIndicatorMapEntry(ind, k);   // v2.0.66.163: 双键试删(纯 bid / bid#dock)
        }
    }
}

// ────────────────────────────────────────────────────────────────────
// v2.0.66.97 (D) 跨模式「原地迁移」—— 取代 .92 的「全删 + 窗口 BFS 重建」
// ────────────────────────────────────────────────────────────────────
// 🔴 .95/.96 都打错了层。.92 那套「MKRemoveAllIndicators() 全删 + MKRefreshAllIcons()
//   重建」是【天生不对称】的:
//     · 删除 = 内存表操作(sBidToIndicator), 与视图树无关 → 无条件即时成功;
//     · 重建 = 依赖视图树可遍历 → 条件成功。
//   切模式的通知抵达时用户人在设置 App 里 → 重建那一半落空 → 「删了没建回来」。
//   .95 试图把重建【推迟】到 becomeActive、.96(B) 试图把遍历根【拓宽】, 两者都是在
//   「让重建变得和删除一样可靠」= 与架构对抗。实机结果: 仍然只有回桌面那一屏立即生效。
//   (且 .96(C) 的 frame 重算位于 MKPrefsChangedCallback 里 `if (modeChanged) { ... return; }`
//    的【下方】→ 对跨模式路径根本不可达, 只服务同模式改参数。)
//
// 正解: 跨模式【不删除】, 原地把已有指示器改成新模式。三条支撑事实(均已核对源码):
//  ① 跨模式真正需要改的只有 {frame, iconCornerRadius, badgeCorner} + applyConfig ——
//     比对 MKUpdate 创建分支(initWithFrame: / setIconCornerRadius: / setBadgeCorner: /
//     applyConfig), 模式相关的初始化恰好只有这些; tag / 关联 bid / 颜色跨模式不变。
//     故「不删而是改」是可证完备的, 不是碰运气。
//  ② 锚点从「窗口」换成「overlay」→ 彻底不依赖前台状态。ind.superview 即 overlay,
//     ov.superview 即容器, 容器子树含该容器全部图标。视图层级【不因 App 不在前台而拆除】,
//     故本路径不碰 [UIApplication windows]、不依赖 becomeActive、不依赖 layoutSubviews。
//  ③ MKContainerForIconView 取的是第一个 UIScrollView 祖先 = 主屏所有页共同的
//     SBIconScrollView → 【全主屏只有一个 overlay, 所有页的指示器都挂在它上面】→
//     从 ov.superview 一趟 BFS 即覆盖所有页。这正是 .96(C) 能修好「别页参数不更新」的
//     机理, 同一机理即可修「别页切模式不生效」。
//
// 保守设计:
//  · 反查不到实例 / 算不出 frame 的【个别】指示器才删(交回 layoutSubviews 重建),
//    而不是一律全删 —— 最坏退化为 .96 的行为, 不会更差。
//  · 名字归属按新模式重置: 替换模式重新藏名并重登 sHiddenBids(上一行 MKMigrateLocationMode
//    刚把两张表清空), 角标模式顺带复原随名字藏掉的子视图(v2.0.66.140 起为 MKRestoreExtraHidden)。
//  · 仍保留 becomeActive pending + 0.6s/1.5s 波次, 降级为【幂等再同步】, 专治离屏页
//    convertRect 拿到过渡态几何。
static void MKMigrateIndicatorsInPlace(MKConfig *cfg) {
    // v2.0.66.104: 回退 .97 风格「原地迁移」, 但用几何缓存替代 .97 的 overlay BFS。
    //   .97 的 MKBidToIconViewUnderOverlay 在离屏页 SBIconView 不在树时反查落空 → 进 orphans 被删
    //   → 别页指示器丢失(用户 .97 实机: 只有回桌面那屏更新)。.103 引入几何缓存后, 离屏页
    //   直接用缓存几何原地重画, 不删、不 BFS、不波次 → 所有屏即时更新。
    //   缓存几何在图标可见时(MKUpdate L3757 / MKRepositionIndicator L671)已落库, 对离屏页永久有效。
    //   包禁隐式动画(.100)避免 0.25s 飘移 + 名字重叠。
    MKWithoutImplicitActions(^{
    MKSafe(^{
        if (!sBidToIndicator || !cfg) return;
        NSArray *bids = [[sBidToIndicator keyEnumerator] allObjects];
        for (NSString *bid in bids) {
            UIView *ind = [sBidToIndicator objectForKey:bid];
            if (![ind isKindOfClass:[MKIndicatorDotView class]]) continue;
            UIView *ov = ind.superview;   // 指示器 superview 即 overlay, 与缓存同一坐标系
            if (!ov) continue;
            CGRect f = MKIndicatorFrameFromCache(bid, ov, cfg);   // 离屏也命中缓存(无需 iv)
            CGFloat rc = MKIconCornerRadiusFromCache(bid);
            if (CGRectIsEmpty(f)) continue;   // 缓存未命中(该页自装包后从未可见): 退化为访问时由 MKUpdate 重建, 不删(最坏=原 .97 行为, 不回归)
            MKIndicatorDotView *dot = (MKIndicatorDotView *)ind;
            if (rc > 0) [dot setIconCornerRadius:rc];
            [dot setBadgeCorner:cfg.badgeCorner];
            dot.frame = f;
            dot.mkLocationMode = MKLocationModeForBid(bid);   // v2.0.66.121: 混搭模式 —— 按新分区模式重绘样式(缓存已在回调内刷新)
            dot.hidden = NO;
            [dot applyConfig];   // alpha = cfg.opacity + setNeedsDisplay(按新模式重画)
            // 名字归属: 离屏无 iv, 补登记由下方 MKRehideNamesForModeSwitch 统一处理。
        }
    });
    });
}

// ────────────────────────────────────────────────────────────────────
// v2.0.66.107: 切【回】替换模式时立刻补登藏名权威 + 主动藏已可见的 label
// ────────────────────────────────────────────────────────────────────
// 症状(用户实机): 角标 → 替换 切换时「部分运行 App 的名称隐藏不及时」。
//
// 根因链(已逐条核对源码):
//  ① 藏名的【权威】是 sHiddenBids —— 源级 setHidden/setAlpha/创建钩子的判据全是
//     `bid ∈ sHiddenBids`(见 L2587 / L2777 / L2986 / L4845 等)。
//  ② 切到角标时 MKMigrateLocationMode 会把 sHiddenBids 清空(角标模式「恒空」是其不变量)。
//  ③ 而 sHiddenBids 的写入点【只在 MKUpdate 内部】。
//  ④ MKMigrateIndicatorsInPlace 按设计不碰 label(名字归属原交给「页面可见时的 MKUpdate」)。
//  ⇒ 在设置里切模式时, MKRefreshAllIcons 够不到的那些图标视图(离屏页/转场态)跑不到 MKUpdate,
//    其 bid 就进不了 sHiddenBids → 所有源级钩子都不认它 → 名字一直亮到用户翻到那一页。
//
// 修法(两路互补):
//  (a) 权威补登: 把「有指示器 且 在运行」的 bid 直接写回 sHiddenBids —— 此后任何钩子/创建路径
//      都会按权威藏名; 连从未访问过的页(其 label 将来被创建时)也会被创建钩子立刻藏住。
//  (b) 主动藏: 覆盖「label 已存在、但此刻没有任何系统事件去触发钩子」的情况。
//      v2.0.66.131 修订: 实例来源由 sBidToIconView 弱表【改为活视图树 BFS 强引用 map】——
//      旧弱表在切模式批量路径上会交出已回收的 iv, 是 .130 SpringBoard UAF 的崩点。
static void MKRehideNamesForModeSwitch(void) {
    if (!MKHideNames()) return;   // 角标模式不抢名字位, 无需处理
    // v2.0.66.131 (P0): 🔴 本函数是 .130 SpringBoard UAF 的崩溃路径 —— 旧实现从
    //   sBidToIconView(strongToWeak) 取 iv, 切模式批量遍历时该 iv 可能刚被系统回收,
    //   block 捕获瞬间的 objc_retain 踩到野指针(far=0x102c88588 未映射空洞)。
    //   改为在 block【外】一次性从活视图树 BFS 收集 {bid: iv} 强引用 map:
    //     · 实例此刻必在树上, NSDictionary 强持有 → block 执行途中不会死亡;
    //     · 无 live iv 的离屏页不再取弱表, 权威补登改走 sBidToMode 缓存判据
    //       (与 .127 的 sBidToMode 重建同款兜底, 彻底不依赖弱表可达性);
    //     · 离屏页无可见 label 可藏, 翻到那页时 MKUpdate/didMoveToWindow 会按
    //       sHiddenBids 权威补藏 —— .107 的语义完整保留, 不再有野指针窗口。
    NSDictionary *liveMap = MKLiveIconViewsByBid();
    MKWithoutImplicitActions(^{   // 🔴 批量写 label 必须禁隐式动画(.100), 否则 0.25s 飘移 + 名字重叠
    MKSafe(^{
        if (!sBidToIndicator) return;
        if (!sHiddenBids) sHiddenBids = [NSMutableSet set];
        NSArray *bids = [[sBidToIndicator keyEnumerator] allObjects];
        for (NSString *bid in bids) {
            if (![bid isKindOfClass:[NSString class]] || bid.length == 0) continue;
            // v2.0.66.160: 键可能是 "<bid>#dock"(悬浮 Dock 实例) —— App 级查询/藏名用 plain bid,
            //   liveMap 与模式缓存用实例键。
            NSString *mkPlainBid = MKPlainBidFromIndicatorKey(bid);
            if (!MKIsAppRunning(mkPlainBid)) continue;   // 只藏运行中的(文件夹合成 key __folder__%p 亦被此过滤)
            SBIconView *iv = [liveMap objectForKey:bid];   // 活树强引用, 非弱表
            // v2.0.66.121: 逐 icon 判据 —— 仅该 bid 所属分区模式为替换才重藏名。
            // v2.0.66.131: live iv 走实时分区; 无 live iv 走缓存 sBidToMode
            //   (prefs 回调已在迁移前按新配置重建该缓存, 见 .127)。
            MKLocationMode mode = iv ? MKLocationModeForIconView((UIView *)iv)
                                     : MKLocationModeForBid(bid);
            if (mode != MKLocationReplace) continue;   // 非替换分区, 名字交还系统
            [sHiddenBids addObject:mkPlainBid];          // (a) 权威补登(不依赖 iv)
            // (b) 主动藏已可见 label —— 仅对树上的 live iv 操作
            if (!iv) continue;
            UIView *lbl = MKGetCachedLabel(iv);
            if (lbl) {
                MKHideLabelView(lbl, mkPlainBid, MKHideOptAlpha | MKHideOptOpaque | MKHideOptAssoc);   // .90 清 opaque / .131 种回关联键, 均收敛入 helper
            }
        }
    });
    });
}

// ────────────────────────────────────────────────────────────────────
// v2.0.66.96 (A) 模式基线 —— 修「装包后第一次切模式必出巨型圆点/错位小弧」
// ────────────────────────────────────────────────────────────────────
// 原实现把这两个变量写成 MKPrefsChangedCallback 的【函数内 static】, 初值
// (MKLocationReplace, NO)。于是 respring 后【第一次】收到 prefs 通知时 hadOld 恒为 NO
// → modeChanged 恒为 NO, 无论用户这次是不是真切了模式。
// 后果: 首次切模式不走下面 .92 的全量重建, 而是掉进「同模式参数变更」循环 ——
// 那个循环只 setNeedsDisplay(frame 重算还恰好是死码, 见上方 C), 于是精确制造出 .92
// 注释里写明的病灶「新模式的绘制代码 + 旧模式的 frame」:
//   · 角标(90x90 frame) → 替换: CGContextFillEllipseInRect 把整个 frame 当圆点本体画
//     = 约 89pt 的【巨型圆点】(用户实机「切换角标模式后出现过一次巨型圆点」);
//   · 替换(6~40pt frame) → 角标: W = rect.w - 30 变负 → 兜底 rc≈2pt = 又小又错位的小弧。
// 之后 sLastModeValid 已为 YES, 重复切换全走正路 → 用户「之后重复切换测试没碰到过」。
// 症状「只出现一次、之后不复现」正是函数内 static 首次未初始化的指纹。
//
// 修法: 提为文件级 static, 在 %ctor 里按【当前真实 locationMode】置好基线。
// 这样首次通知的判定即准确: 真切模式 → YES 走全量重建; 只拖滑块 → NO 走同模式循环。
// 与 MKIsDisabled 早退的关系: ctor 若因 disabled 提前 return, 基线保持 (Replace, NO),
// 但那种情况下插件整体不工作, 无指示器可画错, 无害。
static MKLocationMode sLastLocationMode = MKLocationReplace;  // 主屏分区基线(home 别名)
static MKLocationMode sLastModeDock    = MKLocationReplace;  // v2.0.66.121: 混搭模式 Dock 分区基线
static MKLocationMode sLastModeFolder  = MKLocationReplace;  // v2.0.66.121: 混搭模式 文件夹分区基线
static BOOL sLastModeValid = NO;

static void MKPrefsChangedCallback(CFNotificationCenterRef center, void *observer,
                                    CFStringRef name, const void *object,
                                    CFDictionaryRef userInfo) {
    // v2.0.66.87: locationMode 变化检测必须在 reload 之前取旧值
    // v2.0.66.96 (A): 两个 static 已提到函数外并由 %ctor 初始化基线, 见上方说明。
    // v2.0.66.121: 混搭模式 —— 三分区独立模式键, 任意其一变化即触发全量迁移
    MKLocationMode oldHome = sLastLocationMode;
    MKLocationMode oldDock = sLastModeDock;
    MKLocationMode oldFolder = sLastModeFolder;
    BOOL hadOld = sLastModeValid;
    [[MKConfig sharedConfig] reload];
    MKConfig *cfg = [MKConfig sharedConfig];
    // v2.0.66.122: 主模式(locationMode)为单模式选择器。非混搭 → 三分区都等于主模式;
    //   混搭 → 各读独立子键。下游 MKLocationModeForIconView 已按此口径取模式, 此处仅负责「变化检测」的基线。
    MKLocationMode newHome, newDock, newFolder;
    if (cfg.locationMode != MKLocationMixed) {
        newHome = newDock = newFolder = cfg.locationMode;
    } else {
        newHome = cfg.locationModeHome;
        newDock = cfg.locationModeDock;
        newFolder = cfg.locationModeFolder;
    }
    sLastLocationMode = newHome;
    sLastModeDock = newDock;
    sLastModeFolder = newFolder;
    sLastModeValid = YES;
    BOOL modeChanged = (hadOld && (oldHome != newHome || oldDock != newDock || oldFolder != newFolder));
    if (modeChanged) MKMigrateLocationMode();
    // ★ v2.0.66.92 【跨模式切换必须全量重建指示器，不能只重画】★
    //  病灶: 下面那段循环只 setBadgeCorner/setIconCornerRadius/setNeedsDisplay，【不重算 frame】。
    //  但两模式的 frame 完全不是一个量级(见 MKIndicatorFrameInOverlay):
    //    · 角标模式 frame = 图标图片方形 bounds 四周各扩 MKBadgeFrameExtra(15pt) ≈ 90x90, 原点 -15
    //    · 替换模式 frame = 以 name label 矩形为心的 dotSize / barWidth x barHeight ≈ 6~40pt
    //  于是切模式后至少一帧是「新模式的绘制代码 + 旧模式的 frame」:
    //    · 角标→替换: 旧 frame 90x90, 替换分支 CGContextFillEllipseInRect(CGRectInset(rect,0.5,0.5))
    //      把【整个 frame】当圆点本体画 → 一个约 89pt 的巨型圆点糊住图标。
    //    · 替换→角标: 旧 frame 只有 6~40pt → drawRect 里 W = rect.w - 2*15 变负 → 触发兜底
    //      W = rect.size.width → rc = MIN(W,H)*0.2237 ≈ 2pt → 弧线又小又在错位置。
    //  二级病灶: MKUpdate 复用分支「图标离屏时保留最后位置不重算」(!CGRectIsEmpty 守卫) 会让
    //  当前不在视图树内的图标(别页/dock/已关文件夹内)长期滞留【旧模式】frame, 而 MKRefreshAllIcons
    //  只遍历 [UIApplication windows] 可达的 SBIconView, 覆盖不到 → 旧 frame 可以存活很久。
    //
    //  修法: 跨模式一律全量重建 —— 重建必然走 MKUpdate 的创建分支
    //  (initWithFrame:新frame + setIconCornerRadius + setBadgeCorner + applyConfig 一次性按新模式初始化),
    //  离屏残留问题一并消失(指示器直接不存在, 等该图标下次 layout 时按新模式新建)。
    //  MKRemoveAllIndicators 会清 sHiddenBids/sHiddenLabelToBid, 但 MKMigrateLocationMode 上一行
    //  刚跑完、本来就要清这两张表 → 语义不冲突。
    //
    // ★ v2.0.66.95: 上面这套【只在 SpringBoard 主屏当前可遍历时才完整成立】。
    //   切模式的通知几乎总是在用户【还在设置 App 里】时抵达 → 窗口 BFS 一个图标也遍历不到,
    //   于是「删掉了、没建回来」, 只有用户回桌面后那一页靠 layoutSubviews 补建 →
    //   别页需要手动翻/点开才出现(用户 .94 实机报告)。故追加 pending 标记, 由
    //   UIApplicationDidBecomeActiveNotification 在主屏真正活过来时补做重建。
    //   立即那一趟仍保留: 若通知恰好在桌面态抵达(如从设置返回后再改, 或第三方工具改键),
    //   它一趟就完事, pending 那次只是幂等重刷。
    // ★ v2.0.66.97 (D): 跨模式改为【原地迁移】, 不再 MKRemoveAllIndicators 全删。
    //   上面 .92/.95 那套的病根是「删除无条件成功、重建条件成功」的不对称(详见
    //   MKMigrateIndicatorsInPlace 上方论证)。现改为按 overlay 锚点原地改写已有指示器。
    //
    // ★ v2.0.66.98 (E-2): D 的【执行时机】同样错了 —— 从本回调挪到 becomeActive 消费点。
    //   .97 把 D 放在这里, 逻辑上不依赖前台状态(不碰 [UIApplication windows]、不等
    //   layoutSubviews), 但实机证明前提不成立: 通知抵达时用户还在设置 App 内, 【其他页的
    //   SBIconView 并不在容器子树里】 → MKBidToIconViewUnderOverlay 反查落空 → 那些指示器
    //   进 orphans 被 MKRemoveIndicatorForBid 删掉 → 回桌面后只剩当前页, 其他页要等自然
    //   refresh(打开文件夹即触发)才重建 —— 与 .92 同病, 只是换了个触发条件。
    //   dock 不受影响, 因为 dock 图标在设置 App 期间也不卸载(用户实机: 「dock 不会这样」)。
    //
    //   而 becomeActive 那一刻(上滑回桌面)其他页【是可达的】—— 用户实测「打开文件夹就刷新
    //   出来」证明 refresh 能命中它们; 当前屏能立马好则证明该通知确实派发。把 D 挪到消费点,
    //   一趟容器子树 BFS 即覆盖所有页; 紧随的三波 refresh 作幂等再同步与补齐。
    //
    //   此处只标记 pending, 不迁移也不删除 —— 此刻用户看不见桌面, 晚一点执行零代价,
    //   而在这里执行的唯一后果就是把反查不到的其他页删掉(.97 的实机症状)。
    if (modeChanged) {
        // v2.0.66.127: 混搭模式 —— 模式切换后, 离屏几何缓存里的 sBidToMode 仍是旧分区模式,
        //   须在迁移前按【新配置】重建。旧实现(.121)靠 sBidToIconView 弱引用反查 live icon view 取实时分区,
        //   但切模式通知常在用户【还在设置 App 内】时抵达, 其他页/离屏 SBIconView 已被回收(见 L4907/L4920 注释),
        //   弱引用反查静默落空 → sBidToMode 滞留旧模式 → MKMigrateIndicatorsInPlace 把指示器重绘成旧样式
        //   (直角横条/下划线), 直到 re-enter app 触发 live MKUpdate 才纠正(用户实测症状)。
        //   现改为以「缓存分区 sBidToSection」(图标可见时落库、放置位置稳定不变) 为锚, 套用新配置的子键:
        //   优先用 live iv 的实时分区(最准), 反查不到则用缓存分区兜底, 彻底不依赖 live iv 可达性。
        if (sBidToMode) {
            MKConfig *migCfg = [MKConfig sharedConfig];
            // 收集需要重算的 bid 全集(已缓存模式 / 注册表 / 缓存分区 三者的并集)
            NSMutableArray *migBids = [NSMutableArray array];
            for (NSString *b in [[sBidToMode keyEnumerator] allObjects])      if (![migBids containsObject:b]) [migBids addObject:b];
            if (sBidToIconView)   for (NSString *b in [[sBidToIconView keyEnumerator] allObjects])    if (![migBids containsObject:b]) [migBids addObject:b];
            if (sBidToSection)    for (NSString *b in [[sBidToSection keyEnumerator] allObjects])     if (![migBids containsObject:b]) [migBids addObject:b];
            for (NSString *bid in migBids) {
                MKSection sec = MKSectionHome;
                // v2.0.66.160: 键可能是 "<bid>#dock" —— 缓存分区优先(稳定且按实例落库);
                //   弱表每 bid 只存规范实例(主屏优先), 对 Dock 键反查必落空、对主屏键也可能反查到
                //   同 bid 的另一分区实例 → 用实时分区会写错分区。无缓存时才退回弱表。
                if (sBidToSection && sBidToSection[bid]) {
                    sec = (MKSection)[sBidToSection[bid] integerValue];
                } else {
                    UIView *iv = MKSafeWeakIconViewForBid(MKPlainBidFromIndicatorKey(bid));
                    if (iv) sec = MKSectionForIconView(iv);
                }
                MKLocationMode m;
                if (migCfg.locationMode != MKLocationMixed) m = migCfg.locationMode;
                else if (sec == MKSectionDock)   m = migCfg.locationModeDock;
                else if (sec == MKSectionFolder) m = migCfg.locationModeFolder;
                else                             m = migCfg.locationModeHome;
                sBidToMode[bid] = @(m);
                if (!sBidToSection) sBidToSection = [NSMutableDictionary dictionary];
                sBidToSection[bid] = @(sec);       // 回填, 保证下次迁移也有缓存分区可用
            }
        }
        // v2.0.66.104: 回退 .97 风格「prefs 回调内原地迁移」, 但用几何缓存替代 .97 的
        //   overlay BFS(离屏页 SBIconView 不在树 → 反查落空 → orphans 被删 → 别页不更新)。
        //   缓存几何在图标可见时(MKUpdate / MKRepositionIndicator)已落库, 对离屏页永久有效,
        //   故此处直接按缓存原地重画所有指示器, 无需 becomeActive / BFS / 波次。
        //   包禁隐式动画(.100)避免 0.25s 飘移 + 名字重叠。
        // v2.0.66.106: 切模式后补一趟全量刷新(MKRefreshAllIcons, 整树 BFS, 已验证可扛滚动/翻停
        //   调用) —— 把「从未翻到/未建过指示器」的页(尤其文件夹内部 mini 图标与极少访问页)也建出来,
        //   消除 .104/.105 残留的「部分 App/文件夹更新慢」(那些页此前只能等你翻到才懒建)。
        //   代价: 视图树不可达的离屏页仍无能为力(硬下限, 需从图标模型直接算几何的 B 方案)——本版先上低成本 A。
        MKMigrateIndicatorsInPlace([MKConfig sharedConfig]);
        MKRefreshAllIcons();
        // v2.0.66.107: MKRefreshAllIcons 够不到的图标视图不会被 MKUpdate 重新登记藏名权威,
        //   需在此补登 sHiddenBids + 经弱引用注册表主动藏 label(修「切回替换模式名称隐藏不及时」)。
        MKRehideNamesForModeSwitch();
        return;
    }
    // v2.0.66.81: 角标参数(badgeCorner/thickness/inset)变更时刷新已存在的指示器。
    // thickness/inset 在 drawRect 直接读 cfg → setNeedsDisplay 即重画；badgeCorner 是属性需重设。
    // v2.0.66.91: badgeArcLength(弧长比例)同属「drawRect 直接读 cfg」一类 → 无需新增属性,
    //   下面的 setNeedsDisplay 已覆盖, 拖滑块即时生效。
    // v2.0.66.87: iconCornerRadius 也必须重设 —— 原注释「图标本身没变故不重设」漏了一种情形:
    //   setIconCornerRadius 只在【指示器创建时】调一次(MKUpdate L3365)。从替换模式切到角标模式
    //   时指示器往往已存在(MKFindIndicator 非 nil → 不走创建分支) → 用的是当初创建那一刻取到
    //   的值; 若那时图标图层尚未布好 continuousCornerRadius, 取到的是兜底 m*0.2237。
    //   .82 时代弧线本就不准看不出, .87 改同心圆角后 rc 直接决定外轮廓是否等距 → 必须校正。
    // ★ v2.0.66.92: 同模式内参数变更也必须【重算 frame】——原来只 setNeedsDisplay 是错的:
    //   替换模式的 frame 就是圆点本体尺寸(dotSize / barWidth x barHeight), 只重画不换 frame →
    //   拖 dotSize/barWidth/barHeight 滑块【不即时生效】, 得等那个图标下次 layout 才变。
    //   角标模式因为都在固定 90x90 画布内绘制, 所以 thickness/inset/arcLength 看不出这个缺口。
    //   保守原则: 只在能【可信】算出新 frame 时才写, 算不出就一字不动(退化为改动前行为,
    //   等该图标下次 layout 由 MKRepositionIndicator/MKUpdate 复位) —— 绝不 hidden=YES,
    //   否则文件夹指示器(key 是 __folder__%p, 永不进 sBidToIconView)会被一律藏起来,
    //   而 layoutSubviews 对文件夹指示器只管藏名不管几何 → 可能一直藏到下次 gen 变更, 是回归。
    // ★ v2.0.66.96 (C): 图标实例来源由 sBidToIconView【改为按 overlay 反查】。
    //   原实现两个缺陷叠加导致 frame 重算【从未执行过】:
    //     ① sBidToIconView 每 bid 只存「最后一次 MKUpdate 的实例」, 多页桌面常属别页;
    //     ② 护栏 [iv isDescendantOfView:ov] 中 ov 是 overlay, 而 overlay 是 container 的子视图、
    //        与图标视图是兄弟侧分支 —— 图标【永远不可能】是 overlay 的后代 → 条件恒假。
    //   现改为从 ov.superview(容器)子树反查同 bid 的图标实例: 拿到的实例天然与该指示器
    //   共处同一 overlay 坐标系, 「防飘页」由构造方式保证, 不再依赖那个恒假判据。
    //   每个 overlay 只 BFS 一次(ovCache 按 overlay 指针缓存本次回调内的结果)。
    if (sBidToIndicator) {
        MKConfig *cfg = [MKConfig sharedConfig];
        NSArray *bids = [[sBidToIndicator keyEnumerator] allObjects];
        // overlay(指针) → {bid: SBIconView}; 仅本次回调内有效, 用 NSValue 包指针作 key(不 retain 视图)
        NSMutableDictionary *ovCache = [NSMutableDictionary dictionary];
        for (NSString *bid in bids) {
            UIView *ind = [sBidToIndicator objectForKey:bid];
            if (![ind isKindOfClass:[MKIndicatorDotView class]]) continue;
            [(MKIndicatorDotView *)ind setBadgeCorner:cfg.badgeCorner];
            // v2.0.66.161: 同模式改色 AutoIcon → 固定色时清掉旧 per-icon 主色(旧对象否则永不变色)
            MKIndicatorDotView *mkColorDot = (MKIndicatorDotView *)ind;
            if (cfg.colorMode != MKColorModeAutoIcon && mkColorDot.indicatorColor) mkColorDot.indicatorColor = nil;
            // v2.0.66.130: 同模式参数变更也要同步 alpha —— applyConfig(唯一设 self.alpha=cfg.opacity 处)
            //   只在创建/切模式/迁移调用, 拖「不透明度」滑块(模式不变)走本循环时无 alpha 更新 →
            //   已存在指示器保持旧透明度, 直到切模式/respring/重建才变。与 setBadgeCorner 同层级(覆盖所有
            //   指示器, 与 iv 可达性无关)。稳态下 alpha 已等于 cfg.opacity, 赋值是幂等空操作。
            ind.alpha = cfg.opacity;
            UIView *ov = ind.superview;
            if (ov) {
                NSValue *ovKey = [NSValue valueWithPointer:(__bridge const void *)ov];
                NSDictionary *m = ovCache[ovKey];
                if (!m) {
                    m = MKBidToIconViewUnderOverlay(ov) ?: @{};
                    ovCache[ovKey] = m;
                }
                SBIconView *iv = m[bid];
                if (iv) {
                    CGFloat rc = MKIconCornerRadius((UIView *)iv);
                    if (rc > 0) [(MKIndicatorDotView *)ind setIconCornerRadius:rc];
                    CGRect f = MKIndicatorFrameInOverlay(iv, ov, cfg);
                    // v2.0.66.129: 帧与模式成对写入(同 .128)—— 该循环 setBadgeCorner 后直接
                    //   [ind setNeedsDisplay], 若模式与新几何不同源, 仍会画出巨型实心圆。
                    if (!CGRectIsEmpty(f)) {
                        ind.frame = f;   // 算不出 → 一字不动(绝不 hidden=YES)
                        MKIndicatorDotView *ndot = (MKIndicatorDotView *)ind;
                        MKLocationMode nmode = MKLocationModeForIconView((UIView *)iv);
                        if (ndot.mkLocationMode != nmode) ndot.mkLocationMode = nmode;
                    }
                }
            }
            [ind setNeedsDisplay];
        }
    }
    MKRefreshAllIcons();
    MKRefreshFolderIcons();
}

// ────────────────────────────────────────────────────────────────────
// v2.0.66.93 注销 SpringBoard（设置页「注销 SpringBoard」按钮）
// ────────────────────────────────────────────────────────────────────
// 设置 App 那侧只负责发 Darwin 通知；真正的退出必须在 SpringBoard 进程内做 ——
// 设置 App 没有杀 SpringBoard 的权限, 而我们的 dylib 就注入在 SpringBoard 里。
// 用 exit(0): launchd 监管 SpringBoard, 退出后立即重启, 这就是标准 respring。
//   · 不引入 SpringBoardServices / FBSSystemService(SBSRelaunchAction) 依赖 —— 少一个私有
//     framework 链接 = 少一处跨版本崩点, 且 Makefile 不用改 PRIVATE_FRAMEWORKS。
//   · 不用 -performSelector: 打私有 API —— 本工程 ARC + CI 开 -Werror,
//     -Warc-performSelector-leaks 会直接编译失败(见 MKRootListController.m 同款说明)。
// 延迟 0.35s 再退出: 让本 CFNotification 回调先返回、设置 App 那侧的确认弹窗收起动画走完,
// 否则用户观感是「点一下整个界面卡死」而不是「正常注销」。
static void MKRespringCallback(CFNotificationCenterRef center, void *observer,
                               CFStringRef name, const void *object,
                               CFDictionaryRef userInfo) {
    // v2.0.66.148: 令牌校验 —— Darwin 通知任何进程都能发, 旧实现收到即 exit(0)。
    //   设置页点「注销」时先写入 respringToken(当前时间戳)再发通知; 这里只认 10s 内的令牌, 用后即清。
    CFStringRef dom = CFSTR("com.mk.runningdotindicatorprefs");
    CFPreferencesAppSynchronize(dom);
    NSNumber *tok = (__bridge_transfer NSNumber *)CFPreferencesCopyValue(CFSTR("respringToken"), dom,
                                                                         kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (![tok isKindOfClass:[NSNumber class]] || fabs(now - tok.doubleValue) > 10.0) return;
    CFPreferencesSetValue(CFSTR("respringToken"), NULL, dom, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    CFPreferencesAppSynchronize(dom);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        exit(0);
    });
}

// ====================================================================
// Hook — SBIconView
// ====================================================================

%hook SBIconView

- (void)didMoveToWindow {
    %orig;
    if (!self.window) {
        // v1.6.26: 不再在离屏时销毁指示器 / 清 bid+icon 缓存。
        // 旧逻辑：图标每次滚出屏幕（didMoveToWindow window=nil）都 removeFromSuperview + 清缓存，
        //   再次滚入时 MKUpdate 重新 alloc 一个 → 指示器反复销毁/重建（日志里 CREATE ≈ 2× RUNNING）。
        // 现在只恢复名字标签的可见性；指示器对象与 bid/icon 缓存保留。
        // 真正的图标回收（icon 指针变化）仍由 MKGetCachedBid 检测并清理，不影响正确性。
        UIView *label = MKGetCachedLabel(self);
        if (label) {
            // v1.6.82: 本 bid 当前仍有运行中指示器（名字本就被圆点替代）时，
            // 不要在离屏时恢复名字——否则关文件夹动画期间 in-folder App 名字会闪一下。
            // 图标再次出现在有效上下文（主屏运行中 / 重开文件夹）时由 MKUpdate 重新决断。
            NSString *bid2 = MKGetCachedBid(self);
            // v1.6.98: 关文件夹瞬间（SBFolderView 离窗）内层 App 的 SBIconView 也收到
            // didMoveToWindow(nil)。此时其指示器可能已被文件夹 overlay 拆除、MKFindIndicator
            // 暂返 nil，旧逻辑误判"无指示器"→ 把名字恢复出来 → 缩回动画末尾那一帧
            // 内部 App 名称闪现（第4点）。
            // 改判据：只要该 App 仍在后台运行（名字本就该被圆点替代），无论指示器对象
            // 此刻在否都强制保留隐藏。与 v1.6.96 "sHiddenBids 权威"不变量一致；
            // 关闭后主屏图标 MKUpdate 会接管重显指示器，名字继续由藏名规则压制。
            if (bid2 && MKHideNamesForView((UIView*)self) && (MKFindIndicatorForIcon(bid2, (UIView *)self) || (MKIsAppRunning(bid2) && !MKIsForeground(bid2))) && MKHideNames()) {
                MKHideLabelView(label, nil, MKHideOptAlpha | MKHideOptOpaque);
            } else if (!MKHideNames()) {
                // v2.0.66.87 (B2): 角标模式 —— 交还系统, 仅条件恢复(见 MKRestoreLabelIfOurs)。
                // 注意本 else 是两模式共用: 替换模式下走下面的无条件恢复分支【一字不改】——
                // 那里覆盖的是「App 已退出/前台 → 名字必须复原」, 而替换模式下我们确实
                // 是名字的主动持有者, 无条件写回是正确且必要的(判据失效时也能兜住)。
                MKRestoreLabelIfOurs(label);
            } else {
                // v2.0.66.136: 替换模式也只还我们藏的(离窗图标多为缩略图/回收中, 系统藏着的不碰)
                MKRestoreLabelIfOurs(label);
            }
        }
        // 注意：保留 indicator（关联对象）+ kMKBidKey/kMKIconKey/kMKLabelKey 缓存
        return;
    }
    if (sInitDone) {
        // v1.6.0: 诊断日志 — 追踪 App 图标出现时机（特别是文件夹内图标）
        
        // v2.0.66.154: 🔴 Logos hook 里的 self 是 __unsafe_unretained, block 捕获它【不 retain】。
        //   视图在下一轮主队列前被释放(分屏插件 PanoramicView 反复创建/销毁图标视图时)→ 野指针崩溃。改弱引用。
        __weak SBIconView *mkWeakSelf = (SBIconView *)self;
        dispatch_async(dispatch_get_main_queue(), ^{
            SBIconView *mkStrong = mkWeakSelf;
            if (mkStrong) MKUpdate(mkStrong);
        });
    }
}

- (void)layoutSubviews {
    %orig;
    if (!sInitDone) return;

    // v2.0.66.31: dock 上下文每帧强制藏名 —— 根治 dock 随机串名(主屏 SBIconView 回收复用渲染 dock 槽, 把任意旧名带进来; 名字随机=回收哪个图标随机)。
    // 不依赖 sHiddenBids(随机名可能非运行中 app), 也不依赖创建点钩子(复用后原地改可见性不触发 moveToWindow/superview)。
    // 仅当本 SBIconView 在 dock 容器内时每帧把 name label 归零; dock 仅 ~4 图标开销可忽略; 主屏/文件夹 MKLabelInDock 返回 NO 即跳过, 不误伤。
    // v2.0.66.46: 判定升级为「祖先链 OR 物理位置」二合一(MKDockStrayHide)。
    // 旧实现只判 MKLabelInDock(祖先链含 Dock 类名) → 只覆盖形态 A(iconView 被回收进 dock 子树);
    // 形态 B(label 仅物理漂到 dock 纵带、层级仍主屏)整段跳过 → 每帧藏名对当前复发的串名完全失效。
    {
        BOOL strayHidden = NO;
        // v2.0.66.86: 门控由 MKHideNames() 改 MKFixStrayNames()(见 L3521 同款说明)。
        // 角标模式下这条每帧防线必须在位, 否则 dock 串名照旧。
        if (MKFixStrayNames() && MKDockStrayHide((SBIconView *)self, &strayHidden)) {
            return;  // 真 dock 图标: 名字已钉藏, 不走下方主屏/文件夹逻辑; 指示器几何由 MKUpdate 全局管理
        }
        if (strayHidden) {
            // 主屏图标但 label 物理漂到 dock 纵带(异常瞬态): 已钉藏, 本帧不再往下走 ——
            // 否则下方「非运行 App 恢复名称」分支会立刻把它复显, 白藏。指示器几何仍由 MKUpdate/MKRepositionIndicator 全局兜。
            return;
        }
    }

    // v2.0.66.86: 【角标模式】每帧纠正「iOS 把名字渲染到原生无名字位置」——
    // v2.0.66.88 修订: 缩略图那一路【已删除】。用户实机证实角标模式文件夹名仍在闪, 真因
    // 就是「我们擦 live label, 而 iOS 开合文件夹的 compositor crossfade 快照里名字还在」
    // → live/snapshot 不一致。角标模式契约本是「名字一律不动」, 缩略图名也是名字。
    // 现只保留 foreign 容器一路:
    //   · foreign 容器(负一屏 SBToday*/SBDashboard*/SBWidget*/SBFFocusIsolationView, 及 dock 的
    //     层级形态): 原生无名字, 且未观察到闪(无 crossfade 快照通道)。dock 另由上方
    //     MKDockStrayHide 每帧兜, 此处补齐其余。
    // 判定按容器 default-deny(与运行状态无关), 误伤空间为零: 这些位置本来就没名字。
    // MKLabelInHomeGrid 守卫在 MKForeignContainerCtx 内, 主屏网格名绝不被误杀。
    // 仅角标模式走(替换模式已有既有链路), 且先做廉价的 hidden/alpha 预筛再爬祖先链。
    if (!MKHideNamesForView((UIView*)self) && MKFixStrayNames()) {
        UIView *tl = MKGetCachedLabel((SBIconView *)self);
        if (tl && tl.superview && !tl.hidden && tl.alpha > 0.01f) {
            // ⚠️ 这里曾是第 5 个(也是最强的, 每帧执行)缩略图擦名点 —— 若将来有人把
            //    MKViewInFolderThumb 加回来, 前四处(setHidden/setAlpha/setIconLabelAlpha/
            //    didMoveToWindow)的 .88 修复会被它一并抵消, 文件夹闪名立刻复现。
            // v2.0.66.89 (S3): 改走 MKBadgeMayEraseName —— 该谓词内部把 MKViewInFolderThumb
            //    用作【豁免守卫(return NO)】而非触发器, 与上面这条警告方向相反, 不冲突。
            if (MKBadgeMayEraseName(tl)) {
                MKHideLabelView(tl, nil, MKHideOptAlpha | MKHideOptOpaque | MKHideOptAnim);
                return;   // 非法位置的图标不参与主屏/文件夹指示器决策
            }
        }
    }

    // v1.6.70: 移除"文件夹打开期间一律显示名称并 return"的压制。
    // 现在文件夹内运行中 App 也要显示指示器（与主屏一致），故交下方
    // MKIsIconInFolder / 常规 running 分支处理（运行中→藏名+指示器；非运行→恢复名称）。

    NSString *bid = MKGetCachedBid(self);
    // v2.0.17: 关文件夹缩回时 SBIconView 为新建实例，MKGetCachedBid(self) 此刻
    // 尚未关联 bid → 用 label 直接关联键兜底（移植 v1.6.99 不变量），避免图标
    // 重建瞬间因 bid 为空、后续 `if (!bid) return` 提前退出而漏藏（日志
    // FOLDER-CLOSE-VISIBLE=2 的真凶：APPEAR 新建视图那一帧被 MKUpdate 误显）。
    // MKLabelToBid 仅在 bid 仍属 sHiddenBids 时采信，回收复用残留旧 bid 已被其自身守卫拦掉。
    if (!bid) {
        UIView *mkL = MKGetCachedLabel((SBIconView *)self);
        if (mkL) bid = MKLabelToBid(mkL);
    }
    // v1.6.94: 文件夹图标纳入 layoutSubviews 每帧藏名（治图1 红条与文件夹名重叠）。
    // v2.0.4: 藏名判据升级为以 sHiddenBids 为权威（与下方 App 分支 2782 对称）。
    // 旧 v1.6.94 实现用 if(MKFindIndicator(fBid)) —— 仅当指示器对象当前存在才藏名。
    // 但文件夹打开/缩回动画中，指示器随 overlay 临时脱离或重父 → MKFindIndicator
    // 暂返 nil → 那几帧不藏名 → iOS 把文件夹名称复显 → 与红条重叠(图1) 残留、
    // 即「情况好转但还有」（日志铁证：FICON-LABEL label=YES 同一文件夹重复 23 次）。
    // fBid(__folder__%p) 已在 FICON 创建时加入 sHiddenBids(1952)，只要它仍在集合
    // （=文件夹里有 App 在后台运行、名字必须隐藏）即每帧强制藏名，与指示器对象
    // 此刻是否存在无关 → 彻底钉死文件夹名不闪不叠。几何仍交 MKUpdate / MKRepositionIndicator。
    BOOL isFolder = MKIsFolderIcon((SBIconView *)self);
    if (isFolder) {
        // v2.0.66.85: 角标模式下本分支唯一工作(藏文件夹名)注定不执行, 但原实现每帧仍要
        // [self icon] + stringWithFormat 造一个 __folder__%p 字符串(每帧一次堆分配) +
        // MKFindIndicator 查表。前置门控直接 return, 文件夹图标每帧零开销。
        if (!MKHideNamesForView((UIView*)self)) return;
        id fIcon = [self icon];
        NSString *fBid = fIcon ? [NSString stringWithFormat:@"__folder__%p", fIcon] : nil;
        if (fBid.length) {
            // v2.0.4: sHiddenBids 权威（见上方注释）。只要 fBid 仍在集合即强制藏名，
            // 不再依赖指示器对象当场在场——对齐 App 分支 2782 的不变量。
            BOOL mustHide = (MKFindIndicator(fBid) != nil) || (sHiddenBids && [sHiddenBids containsObject:fBid]);
            if (mustHide && MKHideNames()) {
                UIView *label = MKGetCachedLabel((SBIconView *)self);
                if (label && label.superview) {
                    MKHideLabelView(label, fBid, MKHideOptAlpha | MKHideOptOpaque | MKHideOptAssoc); // 种回关联键由 helper 承担
                }
            }
        }
        return;  // folder 指示器几何由 MKUpdate / MKRepositionIndicator 负责，layout 只管藏名
    }
    if (!bid) return;

    // v1.6.70: 文件夹内图标不再强制"显示名称并 return"——运行中 App 走下方
    // running 分支（隐藏名称、显示指示器在文件夹 overlay）；非运行中 App 落到 !running 分支恢复名称。
    // v2.0.66.78 (A5): 原此处的空 if(MKIsIconInFolder(self)) {} 块已删除(诊断残留, 无副作用)。
    // ⚠️ MKIsIconInFolder 函数本身【不可删】—— 仍在其他多处参与真实分支判断(文件夹内/外区分)。

    BOOL running = MKIsAppRunning(bid);
    BOOL isForeground = MKIsForeground(bid);
    UIView *indicator = MKFindIndicatorForIcon(bid, (UIView *)self);

    // v1.6.84: 主动式堵窗——根治"label 与圆点重叠"残留 race。
    // 根因：%orig(L2393) 内部 SpringBoard 会把 label 复显(alpha=1,hidden=NO)，
    // 而此前所有藏 label 都位于分支内（sScrolling L2413 / 非滚动稳态 L2479 / SKIP L1596 /
    // 完整路径 L1625），分支与分支之间存在空档——那一帧 label 与圆点同显即用户偶见重叠。
    // 修法：在 %orig 之后、任何分支/return 之前，无条件地凡本 bid 有指示器(圆点)即
    // 同步强制藏名。空档被压到同一函数内 = 0。开销可忽略：MKFindIndicator 是 MapTable
    // O(1)、MKGetCachedLabel 已缓存；无指示器图标返回 nil 即 no-op。
    // v1.6.96: 藏名不变量升级为以 sHiddenBids 为权威——
    // 只要本 label 关联的 bid 仍在 sHiddenBids（= App 仍在后台运行、名字必须隐藏），
    // 无论 MKFindIndicator 此刻能否找到指示器（关文件夹瞬间指示器随文件夹 overlay 脱离），
    // 都强制藏名，杜绝缩回动画里名称闪现。
    UIView *label = MKGetCachedLabel(self);
    // v2.0.1: 不变量判据改用本图标自身 bid（= `bid`，MKGetCachedBid(self) 所得），
    // 不再依赖 MKLabelToBid(label) 的层级查找。关文件夹缩回动画中 label 被临时重父/
    // 新建，层级查找失效 → 旧逻辑漏藏 → 内部 App 名称闪现残留。icon bid 可靠、
    // 与层级无关；只要本 bid 仍在 sHiddenBids（App 后台运行、名字须隐藏）即强制藏名。
    // 同时把 bid 种回 label 直接关联键，使源头级 setHidden: hook 稳定命中。
    BOOL mustHide = (indicator != nil) || (bid.length && sHiddenBids && [sHiddenBids containsObject:bid]);
    if (mustHide && MKHideNamesForView((UIView*)self)) {   // v2.0.66.126: 混搭模式改逐 icon 判据(仅本图标所属分区为替换才藏名); 单模式行为一字不变。原 MKHideNames() 全局门控在混搭下会把主屏(非替换分区)同名 bid 误藏。
        // v2.0.8: 主路径仍藏缓存 label；额外 BFS 当前子树，藏任何 label-like 子视图——
        // 缩回动画中 SpringBoard 给内层 App 新建/重父的 label 是【新对象】，MKGetCachedLabel
        // 取不到、MKLabelToBid 也解不出，仅靠缓存 label 会漏藏→名称闪现。每帧 layout
        // 兜底，与 0.016s guard 形成双保险（仅对确有指示器的图标执行，开销可忽略）。
        if (label && label.superview) {
            MKHideLabelView(label, bid.length ? bid : nil, MKHideOptAlpha | MKHideOptOpaque | MKHideOptAssoc);
        }
        // v2.0.66.140: 「保留小黄点」已移除 —— β点与新建 label 一律随名字藏; 打标记供退出时 MKRestoreExtraHidden 还原。
        NSMutableArray *mkSub = [NSMutableArray arrayWithArray:(NSArray *)[(UIView *)self subviews]];
        while (mkSub.count > 0) {
            UIView *mkS = [mkSub lastObject]; [mkSub removeLastObject];
            // v2.0.22: 类名判定统一用 class_getName()+strstr（零分配），见 MKIsFolderIcon 同款。
            BOOL mkIsL = [mkS isKindOfClass:[UILabel class]] ||
                (strstr(class_getName([mkS class]), "Label") != NULL);
            if (mkIsL) {
                if (!mkS.hidden && mkS.alpha > 0.0f) {
                    MKHideLabelView(mkS, bid.length ? bid : nil, MKHideOptAlpha | MKHideOptOpaque | MKHideOptAssoc);
                    if (mkS != label) objc_setAssociatedObject(self, &kMKIvExtraHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
            } else if (MKBetaHideClass(mkS)) {
                // v2.0.66.3: 非 Label 子视图的 beta 点(如 SBIconBetaAccessoryView) —— 随名字藏。
                if (!mkS.hidden && mkS.alpha > 0.0f) {
                    MKHideLabelView(mkS, nil, MKHideOptAlpha | MKHideOptOpaque);
                    objc_setAssociatedObject(self, &kMKIvExtraHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
            }
            [mkSub addObjectsFromArray:mkS.subviews];
        }
    }

    // v1.6.67: 滚动期间不重定位/创建指示器（避免 churn），但必须保持 label 状态同步。
    // 若 App 后台运行且已有指示器，系统可能在滚动中恢复 label，导致"指示器与名称重叠"。
    // v1.6.82: 通用不变量——只要本 bid 当前有指示器（圆点），名字必须隐藏，
    // 否则滚动/转场布局把 label 复显会与圆点重叠。注意 folder 容器图标的 bid 是
    // __folder__%p（非 App），MKIsAppRunning 恒为 NO，旧条件 running&&!fg 会漏藏它 → 改判 indicator。
    // v2.0.66.85: 门控位置修正 —— 原写作 `if (sScrolling && MKHideNames())`, 角标模式下整个
    //   条件为假 → 滚动期间不再早退, 反而每帧走到下方重定位/重父路径, 引入 v1.6.67 明确
    //   要避免的滚动 churn。指示器挂在滚动容器自己的 overlay 上、随滚动天然同步, 滚动中
    //   本就无需重定位。故把「滚动早退」与「藏名」拆开: 早退无条件, 藏名仍受门控。
    if (sScrolling) {
        if (indicator && MKHideNamesForView((UIView*)self)) {
            UIView *label = MKGetCachedLabel(self);
            if (label && label.superview) {
                MKHideLabelView(label, nil, MKHideOptAlpha | MKHideOptOpaque);
            }
        }
        return;
    }

    // v1.6.73: 文件夹打开期间，主屏/Dock 图标实例不管理指示器
    // （与 MKUpdate 同款守卫）。否则主屏实例把指示器重父回主屏 overlay
    // → 被文件夹盖住，造成"重开空位置 / 有些 App 没反应"。
    if (sFolderOpen && !MKIsIconInFolder((UIView *)self)) {
        
        return;
    }

        if (!indicator) {
            // 无 overlay 指示器 → 仅当本图标是运行中后台 App 时才需要创建
            if (!running || isForeground) return;

            // v1.6.70: 后台运行中、指示器待建(pending)或正在渐隐(fading)期间，
            // 立即把名称强制隐藏——否则回桌面转场动画会把 label 复显(系统图标入场
            // 把 alpha 拉回 1)，与 300ms 后建出的指示器同显一瞬 = 名称与指示器重叠。
            // 原先在 isFading 时直接 return 不藏名，正是重叠窗口的成因。
            // v2.0.66.85: 同 sScrolling —— 原写作 `&& MKHideNames()`, 角标模式下条件整体
            //   为假 → 不再早退, 每帧都往下走 MKUpdate(self)。而 pending 表示"指示器创建
            //   已排期(300ms 后)", fading 表示"名字正在渐隐中", 两者都应等排期自然落地,
            //   此处提前 MKUpdate 会与排期竞争重复创建。故早退无条件, 藏名仍受门控。
            // v2.0.66.87 (B1): 角标模式已不再排 300ms/800ms → 两个集合是该模式的
            //   【恒空不变量】, 早退永不该命中。但切模式那一刻可能有 ≤800ms 的残留 bid
            //   (MKMigrateLocationMode 已清一次, 这里再兜一道防竞态: 迁移与排期回调
            //    的执行顺序无保证)。若残留而这里仍无条件早退 → 该图标 layoutSubviews
            //   被永久跳过、指示器建不出来。故角标模式跳过早退。
            if ((MKIsPending(bid) || MKIsFadingLabel(bid)) && MKHideNamesForView((UIView*)self)) {
                UIView *label = MKGetCachedLabel(self);
                if (label && label.superview) {
                    MKHideLabelView(label, nil, MKHideOptAlpha | MKHideOptOpaque);
                }
                // v2.0.66.112: pending/fading 期间自愈 —— 若指示器仍未建出(典型: 视图被回收 /
                // MKRefreshIconForBundleID 按 bid 找不到 sBidToIconView 失效视图 → 300ms/800ms
                // 回调静默 no-op), 兜底重建, 否则名字藏了却永久无指示器(空白+无名)。
                // v2.0.66.113: 原为 dispatch_async(立即) → 会让【所有】App 转后台的圆点提前
                //   ~300ms 出现, 绕过 .106~.109 设计的 250ms 渐隐/300ms 渐显交叉淡入; 且图标
                //   若在滚动/开文件夹动画中, 圆点先按过渡态几何落位再重定位 → 一瞬错位。
                //   改为 dispatch_after(0.4s) 纯兜底: 正常路径 300ms 回调已先建好(时序不变),
                //   只有回调落空(BFS 不可达竞态)时才补建。块内 bid 复核防 SBIconView 复用错建。
                if (MKIsAppRunning(bid) && !MKIsForeground(bid)) {
                    NSString *selfBid = bid;
                    // v2.0.66.154: 🔴 崩溃修复(实机 2026-12-07, PanoramicView 1.2.4 反复打断):
                    //   Logos 的 self 是 __unsafe_unretained, 原 block 直接捕获 self 不 retain,
                    //   0.4s 内图标视图被释放 → MKGetCachedBid 里 objc_retain 野指针(EXC_BAD_ACCESS 0x20)。
                    __weak SBIconView *mkWeakSelf = (SBIconView *)self;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{
                        SBIconView *mkStrong = mkWeakSelf;
                        if (!mkStrong) return;                   // 视图已释放 → 交给正常刷新路径
                        if (MKFindIndicatorForIcon(selfBid, (UIView *)mkStrong)) return;   // 300ms 回调已建好(本实例) → 无需兜底
                        if ([MKGetCachedBid(mkStrong) isEqualToString:selfBid])
                            MKUpdate(mkStrong);
                    });
                }
                return;
            }
            MKUpdate(self);  // 创建（写入 overlay）
            return;
        }

    // v1.6.76: 文件夹【内部】App 各自显自己的圆点（用户要求「保留里面各自显」，主功能不变）。
    // 直接交给 MKUpdate 决断（创建 + 重父/重定位），不在这里做稳态重定位以免绕过 MKUpdate 的创建逻辑。
    if (MKIsIconInFolder((UIView *)self) && running && !isForeground) {
        MKUpdate(self);
        return;
    }

    // 有 overlay 指示器 → 校验是否还应存在
    if (!running || isForeground) {
        MKUpdate(self);  // 移除（App 退出/前台/文件夹）
        return;
    }

    // 仍在运行 → 重定位（overlay 坐标系，transform/滚动安全）+ 保持名字隐藏
    MKConfig *cfg = [MKConfig sharedConfig];
    if (!cfg || !cfg.enabled) { MKUpdate(self); return; }

    label = MKGetCachedLabel(self);   // v1.6.97: 复用 2683 已声明函数级 label，避免同作用域重定义（-Werror 编译失败）
    if (label && label.superview && MKHideNamesForView((UIView*)self)) {
        MKHideLabelView(label, nil, MKHideOptAlpha | MKHideOptOpaque);
    }
    // v1.6.72: 重父到当前容器 overlay（修复"预运行 App 打开其文件夹后指示器不搬到文件夹 overlay"）。
    // 原先稳态路径只 MKRepositionIndicator（在当前容器坐标系内重定位），从不重父，
    // 完全依赖异步 MKUpdate 的 already-exists 分支去搬运；当"主屏在跑的 App 打开
    // 它所在的文件夹"时，指示器若仍挂在主屏 overlay 上，文件夹盖住主屏 → 不可见。
    // 这里若发现指示器不在当前 overlay 上，立即重父（与 MKUpdate already-exists 分支一致），
    // 不再靠异步调用，消除竞态。稳态（主屏在跑 App 没开文件夹）时
    // indicator.superview == overlay，下面 if 不触发，无额外开销/churn。
    UIView *container = MKContainerForIconView((UIView *)self);
    UIView *overlay = MKOverlayForContainer(container);
    if (overlay && indicator.superview != overlay) {
        [indicator removeFromSuperview];
        [overlay addSubview:indicator];
        [overlay bringSubviewToFront:indicator];
        
    }
    MKRepositionIndicator(bid, self, cfg);
}

%end

// ====================================================================
// v1.6.0: Hook — SBFolderView / SBFolderController
// 文件夹打开时，内部 SBIconView 需要刷新以显示运行指示器
// iOS 16 文件夹内的 App 图标可能在文件夹打开时才出现在视图层级
// 如果 SBFolderView/SBFolderController 类不存在，hook 自动跳过
// ====================================================================

// v2.0.8: 关闭保护提前到「关闭起始」武装 —— 原逻辑仅在 SBFolderView -didMoveToWindow(nil)
// （缩回动画【结束】、文件夹移出窗口后）才武装 sFolderClosing+guard；而「缩回【进行中】」内层
// App 新建/重父 label 的复显无人拦截（sFolderClosing 仍 NO、guard 未跑）→ 肉眼见「缩回末尾闪一下」(第③点)。
// ─── MKSafeSnapshotProbe (v2.0.10 截图前 SNAP-PRE-NAME 探针) 已随 .71 诊断清除删除 ───
// 保留结论: 关合缩回时 SpringBoard 用 snapshotView* 拍「此刻长啥样」的 bitmap, 若拍照那刻名字
// 仍可见, 飞回的就是「带名的图」—— 绕过 setHidden/alpha/关联键所有拦截。故藏名必须在
// 「进 window 创建点」先行, 不能依赖事后 setter 事后补救。

// v2.0.66.78 (A3): MKHideFolderThumbLabels 已删除 —— 唯一调用点(关窗守卫主循环的 isFolderIcon 分支)
// 判据把【视图类名】拿去比【模型类名】"SBFolderIcon"(视图侧真名 SBFolderIconView) → 条件恒假,
// 该函数自 .43 引入起从未执行过一次。留之则 -Werror unused-function 编不过, 故整体删除。
// 【类名判据铁律】判"是不是文件夹缩略图/文件夹图标"一律用已验证函数 MKViewInFolderThumb(isKindOfClass)
// 或 MKIsFolderIcon(先取 [iv icon] 再比模型名), 禁止手写 strcmp(视图类名, "SB*Icon")。

// 现抽成独立函数，由 SBFolderController -viewWillDisappear:（关闭起始，sFolderOpen 仍 YES）与
// didMoveToWindow(nil)（结束兜底）共调用，使 0.016s 基础强制藏（每帧对缓存 label 藏名）在缩回动画进行中即运行；不再全树 BFS（回归 2.0.5 方式）。
// v2.0.41: 关窗内 iOS 经任一 hook 试图复显运行 App label 时记一笔(无论 bid 能否解析),定位「末拍闪一下」走哪条 setter。
// ─── MKProbeFolderThumb (v2.0.42 缩略图 THUMB-CHILD 探针) 已随 .71 诊断清除删除 ───
// 保留结论: 文件夹缩略图(SBFolderIcon)里的迷你 app 图标是【独立 view】(非 SBIconView),
// 主屏藏名 hook 与 walker 都不覆盖 → 缩略图内的名称/指示器必须单独按子树处理。

// v2.0.43: 关文件夹过渡窗(sFolderClosing)内创建/重定位「文件夹缩略图运行点」时若直接 alpha=1 显,
// 会随缩略图缩回「啪」地瞬现(用户报的 ① 缩略图点闪)。改为淡入(alpha 0->1, 0.28s easeOut),
// 与 iOS 缩回动画柔和衔接；非关窗期(普通 home 显点/App 启停)保持原瞬显, 不影响任何其它场景。
static void MKFadeInFolderIndicatorIfClosing(UIView *ind) {
    if (!ind) return;
    if (!sFolderClosing) {
        // v2.0.66.1: 关窗结束/初次创建后确保缩略图指示器稳定可见，避免淡入被打断卡半透明造成「闪」。
        // 仅作用于文件夹缩略图指示器(本函数仅由文件夹 MKUpdate 路径调用)，不影响主屏/Dock/打开内部指示器。
        if (ind.alpha < 0.99f) { ind.hidden = NO; ind.alpha = 1.0f; [ind.layer removeAllAnimations]; }
        return;
    }
    if (ind.alpha > 0.99f) return;    // 已可见则不再重启动画
    ind.hidden = NO;
    ind.alpha = 0.0f;
    [UIView animateWithDuration:0.28
                          delay:0
                        options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction
                     animations:^{ ind.alpha = 1.0f; }
                     completion:nil];
}


// v2.0.66.155: 文件夹打开期间隐藏「非文件夹容器」(主屏 SBIconScrollView / Dock SBDock* 等)的 overlay。
//   背景(用户实测): 装了去文件夹/壁纸模糊的插件后, 打开文件夹时主屏不模糊而是原样可见 ——
//   指示器 overlay 是挂在容器上的独立层(不进 SBIconView), 而原逻辑只在 MKUpdate L3702 / layoutSubviews L5382
//   对主屏图标早退(只跳过刷新, 不隐藏既有点) → 主屏其他 App 的点一直压在文件夹背景上。
//   判据与 MKHideFolderOverlaysNow 同源取反: 容器类名含 "Folder" 即文件夹内层(SBFloatyFolderScrollView 等)
//   不藏; 主屏/Dock 等非文件夹容器打开时瞬隐(去动画 + hidden/alpha 双写), 关闭时复原。
static BOOL MKContainerIsFolderInner(UIView *cont) {
    if (!cont) return NO;
    const char *cn = class_getName([cont class]);
    if (!cn) return NO;
    if (strstr(cn, "RootFolder") != NULL) return NO;   // SBRootFolderView 是主屏根, 不属打开的文件夹内层
    return strstr(cn, "Folder") != NULL;
}
static void MKHideNonFolderOverlaysForFolder(void) {
    if (!sContainerToOverlay) return;
    for (UIView *cont in [[sContainerToOverlay keyEnumerator] allObjects]) {
        if (!cont) continue;
        if (MKContainerIsFolderInner(cont)) continue;
        UIView *ov = [sContainerToOverlay objectForKey:cont];
        if (ov && (!ov.hidden || ov.alpha > 0.0f)) {
            [ov.layer removeAllAnimations];
            ov.hidden = YES;
            ov.alpha  = 0.0f;
        }
    }
}
static void MKRestoreNonFolderOverlays(void) {
    if (sLocked) return;   // 锁屏态由全局隐藏接管, 不提前揭开
    // v2.0.66.156: 文件夹仍在屏且非关闭中 → 一律不复原(防任何误触发调用把 .155 藏掉的主屏/Dock overlay 放回来)。
    //   正常复原调用点(viewWillDisappear / didMoveToWindow 离窗 / 两 watchdog)都会先把 sFolderShown 置 NO。
    if (sFolderShown && !sFolderClosing) return;
    if (!sContainerToOverlay) return;
    for (UIView *cont in [[sContainerToOverlay keyEnumerator] allObjects]) {
        if (!cont) continue;
        if (MKContainerIsFolderInner(cont)) continue;
        UIView *ov = [sContainerToOverlay objectForKey:cont];
        if (ov && (ov.hidden || ov.alpha < 0.99f)) {
            [ov.layer removeAllAnimations];
            ov.hidden = NO;
            ov.alpha  = 1.0f;
        }
    }
}

// v2.0.66.139: 关文件夹【起始】即一次性藏掉所有文件夹内层 overlay(指示器的父层)。
//   原先「关窗期藏文件夹内指示器」只靠 MKUpdate 里的逐帧不变量 —— 它要等内层图标恰好跑一次 MKUpdate
//   才生效; 关闭动画开始时内层图标往往没有任何布局/状态变化 → 没人调 MKUpdate → overlay 照常可见,
//   指示器跟着文件夹一路缩进缩略图, 到文件夹视图移出窗口才消失 = 用户看到的「闪一下再消失」(高概率)。
//   现在不等 MKUpdate, 在 viewWillDisappear(动画开始前、截图前)直接把非主屏/非 Dock 容器的 overlay 瞬隐。
//   复原不用管: 再开文件夹时 MKRefreshSubviews → MKUpdate 的逐帧不变量见 sFolderClosing=NO 会自动解除隐藏并淡入(原路径)。
static void MKHideFolderOverlaysNow(void) {
    if (!sContainerToOverlay) return;
    for (UIView *cont in [[sContainerToOverlay keyEnumerator] allObjects]) {
        if (!cont) continue;
        const char *cn = class_getName([cont class]);
        if (!cn || strcmp(cn, "SBIconScrollView") == 0 || strncmp(cn, "SBDock", 6) == 0) continue;   // 与逐帧不变量同一判据
        UIView *ov = [sContainerToOverlay objectForKey:cont];
        if (ov && (!ov.hidden || ov.alpha > 0.0f)) {
            [ov.layer removeAllAnimations];
            ov.hidden = YES;
            ov.alpha  = 0.0f;
        }
    }
}

// v2.0.66.143: 文件夹视图(弱引用)。用于「关窗结束 / 关闭中又立刻重开」时补一次刷新 ——
//   内层 overlay 的复显只发生在 MKUpdate 的逐帧不变量里, 没有 MKUpdate 就一直藏着。
static __weak UIView *sMKFolderViewWeak = nil;
static void MKRevealFolderIfShown(void) {
    UIView *fv = sMKFolderViewWeak;
    if (!sFolderShown || sFolderClosing || !fv || !fv.window) return;
    MKRefreshSubviews(fv);
}
// v2.0.66.143: 关闭途中/刚关完就重开 —— 结束关窗态(取消守卫), 标记在屏, 并补刷新让内层指示器复显。
static NSTimeInterval sLastGuardArmTS = 0;
static NSInteger sGuardGen = 0;
static void MKFolderReopened(UIView *fv) {
    if (fv) sMKFolderViewWeak = fv;
    sGuardGen++;   // .147: 作废关窗延时复位
    sFolderOpen = YES; sFolderShown = YES;
    if (sFolderCloseGuard) { dispatch_source_cancel(sFolderCloseGuard); sFolderCloseGuard = NULL; }
    sFolderClosing = NO;
    MKHideNonFolderOverlaysForFolder();   // v2.0.66.155: 重开/在屏 → 主屏/Dock overlay 让位
    dispatch_async(dispatch_get_main_queue(), ^{ MKRevealFolderIfShown(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ MKRevealFolderIfShown(); });
}

static void MKArmFolderCloseGuard(void) {
    // v2.0.66.147 (perf): 一次关文件夹会先后走 viewWillDisappear 与 SBFolderView 离窗两条路径各武装一次,
    //   旧实现第二次会 cancel 掉刚起的 8ms 守卫再重建一个完整 150 拍 → 白白多跑一轮。
    //   0.3s 内重复武装且守卫仍在跑(或延时复位仍挂着) → 只补一次立即藏 overlay, 不重建。
    NSTimeInterval nowTS = [NSDate date].timeIntervalSince1970;
    if (sFolderClosing && (nowTS - sLastGuardArmTS) < 0.3) {
        @try { MKHideFolderOverlaysNow(); } @catch (NSException *e) {}
        return;
    }
    sLastGuardArmTS = nowTS;
    NSInteger myGen = ++sGuardGen;
    sFolderClosing = YES;
    @try { MKHideFolderOverlaysNow(); } @catch (NSException *e) {}   // v2.0.66.139: 两种模式都要(指示器在角标模式也会缩进缩略图)
        // v2.0.66.85: 角标模式 —— 本守卫的唯一工作(每 8ms 全窗口 BFS 强制藏名)整段被
        // MKHideNames() 门控, 在角标模式下 150 拍全是空转(1.2s 内 150 次全窗口视图树遍历)。
        // 但 sFolderClosing 标志本身仍被 overlay 逐帧不变量(关窗期隐藏文件夹内指示器)使用,
        // 故仅把「密集 BFS 定时器」换成一次性延时复位, 保留标志语义、去掉全部空转。
        if (!MKHideNames()) {
            if (sFolderCloseGuard) { dispatch_source_cancel(sFolderCloseGuard); sFolderCloseGuard = NULL; }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (myGen != sGuardGen) return;   // .147: 期间又重新武装/重开 → 旧延时作废, 不提前清 closing
                sFolderClosing = NO; MKRevealFolderIfShown();
            });
            return;
        }
        if (sFolderCloseGuard) { dispatch_source_cancel(sFolderCloseGuard); sFolderCloseGuard = NULL; }
        sFolderCloseGuard = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        if (sFolderCloseGuard) {
            // v2.0.26: 回归 2.0.5 方式 —— 由 2.0.6+ 的 0.010s×150(≈1.5s) 撤回到 0.016s×50(≈0.8s)。
            // 撤掉 2.0.6 的「全树 BFS + 0.4s 末尾扫描 + 10ms 亚帧采样」过度增强；
            // 仅保留 2.0.3/4 基础逻辑：每帧对缓存 label 强制藏名(kMKLabelIconKey + sHiddenBids) + 0.8s 窗口。
            // 已知后果：第④点 settle 末尾 sub-16ms 单帧复显本就未被 2.0.5 根治，回归后「最后闪一下」可能重新可见。
            // v2.0.41: 由 0.016s×50(0.8s) 升级为 0.008s×150(≈1.2s) —— 更密+更长,
            // 既延长关窗藏名(本身更稳),又在每帧【重新藏名之前】先打 FLASH-PROBE(带毫秒)抓 sub-16ms 单帧复显。
            dispatch_source_set_timer(sFolderCloseGuard, DISPATCH_TIME_NOW, (int64_t)(0.008 * NSEC_PER_SEC), 0);
            __block int fcTicks = 0;
            // v2.0.66.144 (perf): 原实现每 8ms 对【全部窗口】整棵视图树 BFS(150 拍 ≈ 1.2s), 快速反复开关文件夹
            //   时是可感知卡顿的主嫌。藏名语义不变(仍逐拍对缓存 label 强制藏), 只把「找目标」降频:
            //   每 10 拍(及首拍)全树 BFS 一次, 收集【bid 在 sHiddenBids 的 SBIconView】进弱引用表;
            //   其余拍只遍历这张小表(通常个位数) → BFS 次数 150 → 15。
            __block NSHashTable *fcTargets = nil;
            dispatch_source_set_event_handler(sFolderCloseGuard, ^{
                fcTicks++;
                @try {
                    if (!MKHideNames() || !sHiddenBids.count) { fcTargets = nil; }
                    else {
                        Class ivCls2 = MKSBIconViewClass();
                        if (!fcTargets || (fcTicks % 10) == 1) {
                            fcTargets = [NSHashTable weakObjectsHashTable];
                            for (UIWindow *w in [UIApplication sharedApplication].windows) {
                                NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
                                while (stack.count > 0) {
                                    UIView *cur = [stack lastObject]; [stack removeLastObject];
                                    if (ivCls2 && [cur isKindOfClass:ivCls2]) {
                                        NSString *b = MKGetCachedBid((SBIconView *)cur);
                                        if (b.length && [sHiddenBids containsObject:b]) [fcTargets addObject:cur];
                                        if (!MKIsFolderIcon((SBIconView *)cur)) continue;   // 普通图标内部不嵌 SBIconView, 子树不必下钻
                                    }
                                    [stack addObjectsFromArray:cur.subviews];
                                }
                            }
                        }
                        for (UIView *cur in fcTargets.allObjects) {
                            SBIconView *iv = (SBIconView *)cur;
                            NSString *b = MKGetCachedBid(iv);
                            if (b.length && [sHiddenBids containsObject:b]) {
                                UIView *lbl = MKGetCachedLabel(iv);
                                if (lbl) { MKHideLabelView(lbl, b, MKHideOptAlpha | MKHideOptOpaque | MKHideOptAssoc); }
                            }
                        }
                    }
                } @catch (NSException *e) {}
                if (fcTicks >= 150) {
                    dispatch_source_cancel(sFolderCloseGuard); sFolderCloseGuard = NULL;
                    sFolderClosing = NO;
                    MKRevealFolderIfShown();   // v2.0.66.143: 关窗期间又重开 → 守卫结束时补刷新复显
                }
            });
            dispatch_resume(sFolderCloseGuard);
        } else { sFolderClosing = NO;  }}

// v2.0.66.157: 主屏根对象判定 —— SBRootFolderView / SBRootFolderController 是 SBFolderView /
//   SBFolderController 的子类, 会命中下面两个 %hook; 但它们代表「主屏」而非「打开的文件夹」。
//   回桌面时根视图入窗 / 根控制器 viewWillAppear 曾把状态置成「文件夹打开」并调 .155 新增的
//   MKHideNonFolderOverlaysForFolder() → 整桌指示器被藏, 约 1s 后 watchdog 才经
//   MKRestoreNonFolderOverlays() 复原 = 用户实测「从 App 回桌面桌面指示器全空约 1s 才回来」。
//   这两个 hook 入口对 RootFolder 直接早退, 不参与文件夹状态机、不隐藏 overlay。
static BOOL MKIsRootFolderObject(id obj) {
    if (!obj) return NO;
    const char *cn = class_getName([obj class]);
    return (cn != NULL && strstr(cn, "RootFolder") != NULL);
}

// v2.0.8: 关闭保护提前到「关闭起始」武装（见 MKArmFolderCloseGuard 注释）。
// SBFolderController 是文件夹 VC，-viewWillDisappear: 在关闭动画【起始】(文件夹仍在窗口内、
// 内层 App 图标可见) 即触发；门控 sFolderOpen 仅当确在打开态才武装，避免切 App 等其它 disappear 误触发。
%hook SBFolderController
// v2.0.66.143: 关闭中/刚关完立刻重开时, SBFolderView 可能根本没离开窗口(或落在 0.4s 去重里),
//   didMoveToWindow 不会把关窗态清掉 → 内层指示器一直被压。以 VC 出现为准结束关窗态并补刷新。
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    if (!sInitDone) return;
    if (MKIsRootFolderObject(self)) return;   // v2.0.66.157: 主屏根控制器出现 ≠ 打开文件夹(否则会藏掉整桌 overlay)
    UIViewController *mkVC = (UIViewController *)self;
    if (sFolderClosing || !sFolderShown) MKFolderReopened(mkVC.isViewLoaded ? mkVC.view : nil);
}
- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    if (MKIsRootFolderObject(self)) return;   // v2.0.66.157: 主屏根控制器消失 ≠ 关闭文件夹(不置关闭态/不复原)
    // v2.0.66.141: 只要文件夹视图此刻还在屏上就武装(不再依赖可能失真的 sFolderOpen)。
    UIViewController *mkVC = (UIViewController *)self;
    if (sFolderOpen || sFolderShown || (mkVC.isViewLoaded && mkVC.view.window)) {
        sFolderOpen = NO; sFolderShown = NO;
        MKArmFolderCloseGuard();
        MKRestoreNonFolderOverlays();   // v2.0.66.155: 关闭起始即复原主屏/Dock overlay
    }
}
%end
%hook SBFolderView

- (void)didMoveToWindow {
    %orig;
    UIView *me = (UIView *)self;
    if (MKIsRootFolderObject(me)) return;   // v2.0.66.157: 主屏根视图入/离窗 ≠ 文件夹开/关(不置状态/不藏主屏与Dock overlay)
    if (me.window && sInitDone) {
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        // v1.6.26: 同一"打开事件"会触发多次 didMoveToWindow(window≠nil)
        // （打开动画过程中视图被反复加/移出窗口），用 0.4s 时间窗去重
        if (now - sLastFolderOpenTS < 0.4) {
            // v2.0.66.141: 去重只跳过刷新, 打开态仍要置上 —— 快速「关→再开」落在 0.4s 内时,
            //   旧逻辑直接 return 使 sFolderOpen 停在 NO → 下次关闭 viewWillDisappear 不武装守卫。
            sFolderOpen = YES; sFolderShown = YES;
            sMKFolderViewWeak = me;
            // v2.0.66.143: 关闭中又被加回窗口 = 重开(关窗守卫在跑) → 结束关窗态并补刷新
            if (sFolderClosing) MKFolderReopened(me);
            MKHideNonFolderOverlaysForFolder();   // v2.0.66.155: 去重分支同样隐藏主屏/Dock overlay
            return; // 同一打开事件的重复触发，跳过
        }
        sLastFolderOpenTS = now;
        sFolderOpen = YES; sFolderShown = YES;
        sMKFolderViewWeak = me;
        sFolderClosing = NO;  // v2.0.3: 开文件夹即退出关动画窗口，避免上一轮关闭的 sFolderClosing 残留误触发诊断
        MKHideNonFolderOverlaysForFolder();   // v2.0.66.155: 文件夹打开 → 主屏/Dock overlay 让位(去模糊插件下不被盖住)
        
        // v1.6.53: 立即刷新 —— 文件夹打开瞬间标签与指示器会重叠；
        // 0.4s 去重已防止同一打开事件多次触发，这里再排一次异步刷新即可。
        // 布局动画期间 layoutSubviews 会重新校正指示器位置，无需再额外 300ms 延迟。
        if (!sFolderRefreshScheduled) {
            sFolderRefreshScheduled = YES;
            __strong UIView *target = me;
            dispatch_async(dispatch_get_main_queue(), ^{
                sFolderRefreshScheduled = NO;
                MKClearPendingInView(target);
                MKRefreshSubviews(target);
            });
            // v1.6.75: 开文件夹动画期间图标可能稍晚入树，补一轮延迟刷新兜底
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{
                if (sInitDone) { MKRefreshSubviews(target); MKRefreshFolderIcons(); }
            });
        }
    } else if (!me.window) {
        sFolderOpen = NO; sFolderShown = NO;
        MKArmFolderCloseGuard();  // v2.0.8: 关闭保护提前到关闭起始武装（见函数注释）
        MKRestoreNonFolderOverlays();   // v2.0.66.155: 离窗即复原主屏/Dock overlay
          // v2.0.5 探针 A：确认关文件夹窗口是否真的被置位

        // v1.6.86: 动画关闭瞬间先把所有「有指示器」的图标 label 强制隐藏（含文件夹内层运行 App），
        // 防止系统把 label 复显一帧。与源头级 swizzle 形成双保险，杜绝缩回动画里名称闪现。
        MKSafe(^{
            // v2.0.66.85: 角标模式名字永不藏 → 下面两趟全窗口 BFS 的内层条件必然全部落空,
            // 整树遍历纯空转。外层直接早退（原先只在内层有 && MKHideNames() 判据）。
            if (!MKHideNames()) return;
            Class ivCls = MKSBIconViewClass();
            // v1.6.96: 关文件夹瞬间，文件夹内部 App 图标正随文件夹脱离窗口，
            // 已不在 UIApplication.windows 树里（下方扫描会漏）→ 内部 App 名称闪现。
            // 故先扫描 self(文件夹) 子树，在它脱离窗口前把内部运行 App 的 label 强制藏住。
            NSMutableArray *fstack = [NSMutableArray arrayWithObject:me];
            while (fstack.count > 0) {
                UIView *v = [fstack lastObject];
                [fstack removeLastObject];
                if ([v isKindOfClass:ivCls]) {
                    SBIconView *iv = (SBIconView *)v;
                    // v2.0.1: 改用图标自身 bid（可靠、与层级无关），不依赖 MKLabelToBid 的
                    // 层级查找（关文件夹动画中 label 被重父/新建 → 查找失效 → 漏藏 → 名称闪现）。
                    NSString *b = MKGetCachedBid(iv);
                    UIView *lbl = MKGetCachedLabel(iv);
                    if (lbl && b.length && sHiddenBids && [sHiddenBids containsObject:b] && MKHideNames()) {
                        MKHideLabelView(lbl, b, MKHideOptAlpha | MKHideOptOpaque | MKHideOptAssoc);  // 种回直接关联键由 helper 承担
                    }
                }
                [fstack addObjectsFromArray:v.subviews];
            }
            NSArray *wins = [UIApplication sharedApplication].windows;
            for (UIWindow *w in wins) {
                NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
                while (stack.count > 0) {
                    UIView *v = [stack lastObject];
                    [stack removeLastObject];
                    if ([v isKindOfClass:ivCls]) {
                        SBIconView *iv = (SBIconView *)v;
                        // v2.0.1: 同子树段 —— 改用图标自身 bid + 种回关联键
                        NSString *b = MKGetCachedBid(iv);
                        UIView *lbl = MKGetCachedLabel(iv);
                        if (lbl && b.length && sHiddenBids && [sHiddenBids containsObject:b] && MKHideNames()) {
                            MKHideLabelView(lbl, b, MKHideOptAlpha | MKHideOptOpaque | MKHideOptAssoc);
                        }
                    }
                    [stack addObjectsFromArray:v.subviews];
                }
            }
        });
        // v1.6.67: 关闭文件夹立即同步刷新主屏 —— 主屏图标重新可见后系统默认恢复 label 可见，
        // 若不立即重刷，运行 App 的名字会在文件夹缩回动画后才被我们藏回去，肉眼看到"闪一下"。
        // 先同步立即刷一次（动画期间就藏好），再异步补一次确保 layout 稳定后状态仍正确。
        NSArray *wins = [UIApplication sharedApplication].windows;
        for (UIWindow *w in wins) {
            UIView *home = MKFindDescendantView(w, @"SBIconScrollView");
            if (home) { MKRefreshSubviews(home); break; }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            NSArray *wins2 = [UIApplication sharedApplication].windows;
            for (UIWindow *w in wins2) {
                UIView *home = MKFindDescendantView(w, @"SBIconScrollView");
                if (home) { MKRefreshSubviews(home); break; }
            }
            MKRefreshFolderIcons();
        });
    }
}

%end

// ====================================================================
// v2.0.66.78 (A2): 原 %hook UIView 的两个快照 hook(snapshotViewAfterScreenUpdates: /
// resizableSnapshotViewFromRect:afterScreenUpdates:withCapInsets:) 已整体删除。
// 探针(MKSafeSnapshotProbe)已在 .71 移除后, 两个方法体只剩 return %orig —— 纯透传。
// 而 %hook UIView 是【全系统 UIView 级】方法替换: SpringBoard 每一次转场/切换动画的
// 内部截图都要绕经我们的 trampoline, 零收益纯风险面。删之运行期零行为变化。
// 注: .77 已实机证实文件夹开合闪属 iOS 快照/compositor 层 crossfade, 在此处 hook 藏名
// (截图前藏、截图后复原)会把爆炸半径扩到全系统转场, 明确不做。

// ====================================================================
// v1.6.26: 移除冗余 hook
//   - SBFolderController -viewDidAppear: 与 SBFolderView -didMoveToWindow 重复（打开时两处都刷）
//   - SBIconListPageView -didMoveToWindow: 内部的页面图标已是 SBFolderView 子树的一部分，
//     顶层 300ms 合并刷新下降遍历即可覆盖，无需再单独 hook（反而造成双刷）
// 二者删除后，单次文件夹打开只触发一次合并刷新。
// ====================================================================

// ====================================================================
// v1.6.0: Hook — SBIconScrollView (桌面页面滚动)
// 当用户滚动到不同页面时，刷新新页面上的图标指示器
// v1.6.26: 合并滚动刷新 —— 120ms 内只排一次，避免快速滑动时反复全页刷新
// ====================================================================

%hook SBIconScrollView

- (void)scrollViewDidEndDecelerating:(id)scrollView {
    %orig;
    if (sInitDone) {
        
        if (!sScrollRefreshScheduled) {
            sScrollRefreshScheduled = YES;
            UIView *me = (UIView *)self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{
                sScrollRefreshScheduled = NO;
                MKRefreshSubviews(me);
            });
        }
    }
}

- (void)setContentOffset:(CGPoint)offset {
    %orig;
    MKMarkScrolling((UIView *)self);
}

- (void)setContentOffset:(CGPoint)offset animated:(BOOL)animated {
    %orig;
    MKMarkScrolling((UIView *)self);
}

- (void)scrollViewDidEndScrollingAnimation:(id)scrollView {
    %orig;
    if (sInitDone) {
        
        if (!sScrollRefreshScheduled) {
            sScrollRefreshScheduled = YES;
            UIView *me = (UIView *)self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{
                sScrollRefreshScheduled = NO;
                MKRefreshSubviews(me);
            });
        }
    }
}

%end

// ====================================================================
// Hook 1 — SBApplication._noteProcess:(id) didChangeToState:(id)
// 🔴 v1.4.5 BUG FIX: arg3 是 FBProcessState* 对象 (id)，不是 NSInteger！
// 之前把指针地址当整数 → state >= 2 永远 true → 所有 App 都加入 runningSet
// 正确方式：用 [arg3 isRunning] / [arg3 taskState] 获取真实状态
// 参考 iOS 16 运行时头文件：FBProcessState 有 running/taskState/foreground 属性
// ====================================================================

// v2.0.43-refactor(F1): 三个 SBApplication 状态 hook 共用的「set 更新 + 定向刷新」逻辑。
// 原三份一字不差重复（MKSetForeground + add/remove 集合 + MKOnStateChange），统一此处，逻辑等价。
// 语义：runningNow&&foreground → 加入集合；!runningNow → 移出集合；其余（alive 但后台）保留并刷新。
static void MKApplyAppState(NSString *bid, BOOL runningNow, BOOL foreground) {
    if (!bid.length) return;
    MKSetForeground(bid, foreground);
    if (runningNow && foreground)      MKAddToRunningSet(bid);
    else if (!runningNow)            MKRemoveFromRunningSet(bid);
    MKOnStateChange(bid, runningNow, foreground);
}

%hook SBApplication

- (void)_noteProcess:(id)process didChangeToState:(id)state {
    %orig;

    @try {
        NSString *bid = [self bundleIdentifier];
        if (!bid.length && process) {
            // 从 FBApplicationProcess 获取 bundleIdentifier
            bid = [process valueForKey:@"bundleIdentifier"];
            if (![bid isKindOfClass:[NSString class]]) bid = nil;
        }
        if (!bid.length) return;

        // 从 FBProcessState 对象获取运行状态（KVC 安全方式）
        BOOL isRunning = MKGetBoolFromState(state, @"isRunning");
        int taskState = MKGetIntFromState(state, @"taskState");
        BOOL isForeground = MKGetBoolFromState(state, @"isForeground");

        

        // FBProcessState.taskState: 2=Running, 3=Suspended → app alive
        // FBProcessState.taskState: 1=NotRunning/Dead → app exited
        // FBProcessState.isRunning: YES → app process exists
        BOOL isRunningNow = (isRunning || taskState == 2 || taskState == 3);
        // v1.6.31: 仅前台（用户打开/使用中）才进入 running set。
        // 纯后台被 iOS 拉起（日历同步等）foreground=0 → 不进集合 → 不显示指示器。
        // 注意：alive 但后台（用户退回后台的 App）走 else-if(!isRunningNow) 不命中 → 保留在集合（点保留）。
        // v2.0.43-refactor(F1): 三 hook 共用的「set 更新 + 刷新」逻辑抽进 MKApplyAppState，此处只取状态。
        MKApplyAppState(bid, isRunningNow, isForeground);
    } @catch (NSException *e) {
        RDLog(@"_noteProcess EXCEPTION: %@", e.reason);
    }
}

%end

// ====================================================================
// Hook 2 — SBApplication._setInternalProcessState:(id)
// iOS 16.3+ 新增：SBApplicationProcessState 包装类
// 内含 isRunning / taskState / foreground 属性（直接 ObjC 属性）
// 这是更干净的状态更新入口
// ====================================================================

%hook SBApplication

- (void)_setInternalProcessState:(id)internalState {
    %orig;

    @try {
        NSString *bid = [self bundleIdentifier];
        if (!bid.length) return;

        BOOL isRunning = MKGetBoolFromState(internalState, @"isRunning");
        int taskState = MKGetIntFromState(internalState, @"taskState");
        BOOL isForeground = MKGetBoolFromState(internalState, @"isForeground");

        

        BOOL isRunningNow = (isRunning || taskState == 2 || taskState == 3);
        // v1.6.31: 仅前台（用户打开/使用中）才进入 running set；纯后台被 iOS 拉起 foreground=0 不进集合。
        // v2.0.43-refactor(F1): 共用 MKApplyAppState（见 hook 1）。
        MKApplyAppState(bid, isRunningNow, isForeground);
    } @catch (NSException *e) {
        RDLog(@"_setInternalProcState EXCEPTION: %@", e.reason);
    }
}

%end

// ====================================================================
// Hook 3 — SBApplication._setActivationState:(int)
// 备用入口：App UI 激活状态变化
// 实际签名是 (int)，不是 (NSInteger)
// state 值：0=Inactive/Dead, 1=Background, 2=Foreground
// ====================================================================

%hook SBApplication

- (void)_setActivationState:(int)state {
    %orig;

    @try {
        NSString *bid = [self bundleIdentifier];
        if (!bid.length) return;

        

        BOOL isForeground = (state == 2);
        BOOL isRunningNow = (state >= 1);
        // v1.6.31: 仅前台（state==2）才进入 running set；纯后台（state==1）不进。
        // v2.0.43-refactor(F1): 共用 MKApplyAppState（见 hook 1）。
        MKApplyAppState(bid, isRunningNow, isForeground);
    } @catch (NSException *e) {
        RDLog(@"_setActivationState EXCEPTION: %@", e.reason);
    }
}

%end

// ====================================================================
// 构造函数（只做最轻量工作）
// ====================================================================

// 宽松系统版本守卫（v1.6.28 重加，仅挡老系统）：
//   只挡 iOS 15 及更低（majorVersion < 16），避免 iOS 15/14 上因 16.x 私有 API 崩溃。
//   上限开放（iOS 16.x / 16.6+ 均挂钩）。
//   注：SBApplicationProcessState 等私有类为 iOS 16.3+ 引入；16.0–16.2 上挂钩不崩，
//       但进程状态检测可能降级（hook 不触发），指示器可能不显示——属已知边界，不硬崩。
static BOOL MKIsSupportedOS(void) {
    NSOperatingSystemVersion v = [[NSProcessInfo processInfo] operatingSystemVersion];
    return (v.majorVersion >= 16);
}

// v1.6.76: 刷新所有文件夹图标（桌面/Dock）。
// 遍历主屏 SBIconScrollView 与 Dock（SBDockIconListView/SBDockView）子视图，
// 对文件夹图标类实例调 MKUpdate，使里面 App 运行态变化时文件夹图标的圆点及时刷新。
static NSMutableSet<NSString*> *sSeenFolderKeys = nil;   // v2.0.66.138: 本轮 MKRefreshFolderIcons 见到的文件夹合成 key
static NSInteger MKUpdateFolderIconsUnder(UIView *view, Class ivCls) {
    NSInteger count = 0;
    for (UIView *v in view.subviews) {
        if ([v isKindOfClass:ivCls] && MKIsFolderIcon((SBIconView *)v)) {
            id fIcon = [(SBIconView *)v icon];
            if (fIcon && sSeenFolderKeys) [sSeenFolderKeys addObject:[NSString stringWithFormat:@"__folder__%p", fIcon]];
            MKUpdate((SBIconView *)v);
            count++;
        } else {
            count += MKUpdateFolderIconsUnder(v, ivCls);
        }
    }
    return count;
}
static void MKRefreshFolderIcons(void) {
    if (!sInitDone) return;
    MKSafe(^{
        // v1.6.81: force contained-bids recalculation on every explicit folder refresh,
        // so reordering / new running apps are reflected in folder icon indicator color.
        sFolderContentGen++;
        Class ivCls = MKSBIconViewClass();
        NSInteger total = 0;
        BOOL sawHome = NO;
        sSeenFolderKeys = [NSMutableSet set];
        NSArray *wins = MKIconRootWindows();   // v2.0.66.96 (B): 同 MKRefreshAllIcons, 官方 windows 不全
        for (UIWindow *w in wins) {
            UIView *home = MKFindDescendantView(w, @"SBIconScrollView");
            if (home) { sawHome = YES; total += MKUpdateFolderIconsUnder(home, ivCls); }
            UIView *dock = MKFindDescendantView(w, @"SBFloatingDockIconListView");
            if (!dock) dock = MKFindDescendantView(w, @"SBDockIconListView");
            if (!dock) dock = MKFindDescendantView(w, @"SBDockView");
            if (dock) total += MKUpdateFolderIconsUnder(dock, ivCls);
        }
        // v2.0.66.138: 清理已不存在的文件夹合成 key(__folder__%p)。
        //   此前只有「同一个文件夹图标再跑一次 MKUpdate 且内部无运行 App」才会移除 —— 文件夹被拆掉
        //   (拖出最后一个运行中 App)后它的图标视图不再更新 → 原位置留幽灵点; key 留在 sHiddenBids,
        //   新文件夹若复用同一地址则名字被藏。只在确实找到主屏容器时清(锁屏等树不完整时不误删)。
        NSSet *seen = sSeenFolderKeys;
        sSeenFolderKeys = nil;
        //   文件夹开/合动画期间桌面文件夹图标会被临时重父到别的容器(v1.6.92) → 此时不清, 免误删。
        if (sawHome && !sFolderOpen && !sFolderClosing && sBidToIndicator) {
            for (NSString *k in [[sBidToIndicator keyEnumerator] allObjects]) {
                if (![k isKindOfClass:[NSString class]] || ![k hasPrefix:@"__folder__"] || [seen containsObject:k]) continue;
                MKRemoveIndicatorForBid(k);
                if (sHiddenBids) [sHiddenBids removeObject:k];
                [sBidToMode removeObjectForKey:k];
                [sBidToSection removeObjectForKey:k];
                [sBidToBadgeR removeObjectForKey:k];
                [sBidToReplaceR removeObjectForKey:k];
            }
        }
        
    });
}

// v2.0.66.144 (perf): 设置页拖滑块会连发 reload 通知, 每条都触发一次全量 reload + 全图标刷新。
//   改为 120ms 合并: 拖动中只在停顿时刷新一次, 最后一次通知必定落地(值不会丢)。
static NSInteger sPrefsDebounceGen = 0;
static void MKPrefsChangedDebounced(CFNotificationCenterRef center, void *observer,
                                    CFStringRef name, const void *object,
                                    CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSInteger gen = ++sPrefsDebounceGen;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (gen != sPrefsDebounceGen) return;
            MKPrefsChangedCallback(NULL, NULL, NULL, NULL, NULL);
        });
    });
}

%ctor {
    NSOperatingSystemVersion v = [[NSProcessInfo processInfo] operatingSystemVersion];
    if (!MKIsSupportedOS()) {
        NSLog(@"[RunningDotIndicator] ctor: iOS %ld.%ld unsupported (need iOS 16+), skip hooking.",
              (long)v.majorVersion, (long)v.minorVersion);
        RDLog(@"======== ctor: iOS < 16 (need 16+) unsupported, skip hooking ========");
        return; // 不调用 %init → 不挂钩 → 老系统优雅失效
    }

    %init;

    // v2.0.66.39: 启动日志彻底精简 —— 单行版本戳也收进 sDebugLog(诊断关时彻底零输出, 仅 @catch 异常仍可见); 多行改动清单同收进 sDebugLog。
    
    if (MKIsDisabled()) {
        RDLog(@"DISABLED at load; exiting ctor.");
        return;
    }

    // ★ v2.0.66.96 (A): locationMode 基线初始化 —— 必须在注册 prefs 观察者【之前】。
    //   原实现两个变量是 MKPrefsChangedCallback 的函数内 static(初值 Replace/NO) →
    //   respring 后第一次收到通知时 modeChanged 恒为 NO, 首次切模式因此走进「同模式参数
    //   变更」分支 = 新模式绘制代码 + 旧模式 frame → 巨型圆点 / 错位小弧(用户实机第②点)。
    //   此处按当前真实配置置基线, 首次判定即准确。sharedConfig 首次访问会自行 reload。
    MKConfig *bootCfg = [MKConfig sharedConfig];
    // v2.0.66.122: 主模式(locationMode)单选择器。非混搭 → 三分区基线=主模式; 混搭 → 各读子键。
    if (bootCfg.locationMode != MKLocationMixed) {
        sLastLocationMode = sLastModeDock = sLastModeFolder = bootCfg.locationMode;
    } else {
        sLastLocationMode = bootCfg.locationModeHome;
        sLastModeDock = bootCfg.locationModeDock;
        sLastModeFolder = bootCfg.locationModeFolder;
    }
    sLastModeValid = YES;

    // ─── Darwin 通知 ──────────
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL, MKPrefsChangedDebounced,
        CFSTR("com.mk.runningdotindicator.reload"),
        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

    // v2.0.66.93: 设置页「注销 SpringBoard」按钮 → 设置 App 发此通知, 由 SpringBoard 内自行退出。
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL, MKRespringCallback,
        CFSTR("com.mk.runningdotindicator.respring"),
        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

    // ─── 锁屏/解锁通知（v1.6.69）──────────
    // 锁屏时隐藏所有指示器；解锁动画结束（~600ms）后再复位，避免解锁动画透出指示器圆点。
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL, MKLockStateCallback,
        CFSTR("com.apple.springboard.lockcomplete"),
        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL, MKLockStateCallback,
        CFSTR("com.apple.springboard.lockstate"),
        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

    // ─── 解锁可靠复位（v1.6.72）──────────
    // v1.6.70 把"解锁后复位"全押在 MKUpdate 时间闸门上，但该闸门依赖
    // "解锁后第一次 layoutSubviews 调用 MKUpdate"才翻闸；若解锁后静置不触发布局，
    // sLocked 卡 YES、overlay 永久 hidden → 指示器消失、得滑动才回来（用户一直反馈的现象）。
    // 改用 UIApplicationDidBecomeActiveNotification：解锁/回到前台时 SpringBoard 必然变 active、
    // 必定触发（不依赖任何布局），立即全局恢复所有指示器。该通知在解锁动画结束后才派发，
    // 故无"动画透出"风险。原 MKUpdate 时间闸门保留为后备（极少数此通知不派发时仍可由布局翻闸）。
    // 注意：普通"切 App 回前台"也会派发此通知，但彼时 sLocked 已为 NO（非锁屏态），
    // 下方 `if (!sLocked) return;` 直接跳过，不误触。
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:[NSOperationQueue mainQueue]
        usingBlock:^(NSNotification *note){
            @try {
                // v1.6.78: folder-open watchdog — reset stale sFolderOpen when becoming active
                if (sFolderOpen) {
                    // v2.0.66.156: 同上, 判据换 MKAnyFolderViewOnScreen(接受 SBFolderView 子类 + 在屏可见)
                    if (!MKAnyFolderViewOnScreen()) {
                        sFolderOpen = NO;
                        sFolderShown = NO;   // v2.0.66.156: 同步清 sFolderShown, 防残留压住主屏/Dock overlay
                        MKRestoreNonFolderOverlays();   // v2.0.66.155: watchdog 清位时同步复原(底线兜底)
                    }
                }
                // v2.0.66.104: 跨模式重建不再经此观察者 —— 已改到 MKPrefsChangedCallback 的 modeChanged 分支
                //   直接 MKMigrateIndicatorsInPlace(几何缓存, 离屏也命中)。下方 `if (!sLocked) return;` 解锁复位逻辑保持不变。
                if (!sLocked) return;   // 非锁屏态（如普通切 App 回前台），不动
                sLocked = NO;
                // v2.0.66.32: 解锁即时 un-hide(原生携带), 圆点随原生锁屏揭开与主屏一同揭示, 统一解锁动画。
                MKUnlockRestore();
                
            } @catch (NSException *e) {}
        }];

    // ─── 屏幕旋转/尺寸变更失效 dock frame 缓存（v2.0.66.39）──────────
    // sDockFrame 缓存 dock 容器 window frame, 仅供 MKLabelPhysicallyInDock 物理位置判定。
    // 旋转/窗口尺寸变化后 dock 位置改变, 旧缓存帧失效 → 既可能让 dock 串名在旋转后复发,
    // 也可能在过渡期误藏主屏标签。监听旋转通知把缓存清空, 下次物理判定惰性重算正确帧。
    // (MKRefreshAllIcons 也会周期刷新, 但旋转不一定立即触发它, 故显式失效更稳。)
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIDeviceOrientationDidChangeNotification object:nil queue:[NSOperationQueue mainQueue]
        usingBlock:^(NSNotification *note){
            @try { sDockFrame = CGRectZero; } @catch (NSException *e) {}
        }];

    // ─── 生命周期通知（只保留 exit，iOS 16 上只有 exit 有效）──────────
    if (!sLifecycleObservers) sLifecycleObservers = [NSMutableArray array];
    NSArray *exitNoteNames = @[
        @"SBApplicationDidExitNotification",
        @"SBApplicationProcessDidExitNotification",
    ];
    for (NSString *nm in exitNoteNames) {
        id obs = [[NSNotificationCenter defaultCenter]
            addObserverForName:nm object:nil queue:[NSOperationQueue mainQueue]
            usingBlock:^(NSNotification *note){
            @try {
                NSString *bid = MKBidFromNote(note);
                 // v2.0.66.37: 收进 sDebugLog(事件追踪, 关掉即安静; 实际退出处理不依赖此日志)
                if (!bid) return;
                MKRemoveFromRunningSet(bid);
                if (sInitDone) MKOnStateChange(bid, NO, NO);
            } @catch (NSException *e) {
                RDLog(@"EXIT NOTE exception: %@", e.reason);
            }
        }];
        if (obs) [sLifecycleObservers addObject:obs];
    }

     // v2.0.66.37: 收进 sDebugLog

    // ─── 延迟 15 秒执行重量级初始化 ──────────
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        MKSafe(^{ MKDelayedInit(); });
    });

    // ─── 无定时器：_setInternalProcessState hook 已实时检测所有状态变化 ──
    // v1.4.4~v1.4.6 曾用8秒定时器做补充扫描，但 hook 已完全覆盖所有 App 启动/退出
}