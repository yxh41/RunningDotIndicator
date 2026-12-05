//
//  MKConfig.m
//  RunningDotIndicator
//
//  v1.4.8: 简化配置 — 圆点/横条两种形状，固定替换名字位置
//

#import "MKConfig.h"

static NSString * const kPrefsDomain = @"com.mk.runningdotindicatorprefs";

@implementation MKConfig {
    NSDictionary *_prefs;
}

+ (instancetype)sharedConfig {
    static MKConfig *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[MKConfig alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [self reload];
    }
    return self;
}

- (void)reload {
    CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsDomain);
    CFArrayRef keys = CFPreferencesCopyKeyList(
        (__bridge CFStringRef)kPrefsDomain,
        kCFPreferencesCurrentUser,
        kCFPreferencesAnyHost);
    if (keys) {
        NSDictionary *d = (__bridge_transfer NSDictionary *)CFPreferencesCopyMultiple(
            keys,
            (__bridge CFStringRef)kPrefsDomain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost);
        CFRelease(keys);
        _prefs = d ?: @{};
    } else {
        _prefs = @{};
    }
    // v2.0.66.93: 此处原有一条【无条件 NSLog】(打 keys 数 / enabled / shape / color)。
    //   工程其余诊断早在 .73/.78 就全部 RDLog 化(编译期 no-op)、sDebugLog/sProbeLog 一并删除,
    //   唯独这条漏了 —— 而 reload 是热路径: 拖任一滑块都会经由 Darwin 通知触发一次,
    //   等于拖动过程中持续往 syslog 刷字符串格式化。诊断价值为零(线上取不到日志), 直接删除。
    //   若将来确需排查配置读取, 请用 Tweak.x 的 RDLog 宏, 不要在此恢复裸 NSLog。
}

#pragma mark - 读取字段(带默认值)

- (BOOL)enabled {
    id v = _prefs[@"enabled"];
    return v ? [v boolValue] : YES;
}

- (MKColorMode)colorMode {
    id v = _prefs[@"colorMode"];
    return v ? (MKColorMode)[v integerValue] : MKColorModeFixed;
}

- (MKShape)shape {
    id v = _prefs[@"shape"];
    return v ? (MKShape)[v integerValue] : MKShapeDot;
}

- (CGFloat)dotSize {
    id v = _prefs[@"dotSize"];
    CGFloat s = v ? [v floatValue] : 6.0f;
    return (s < 3.0f) ? 3.0f : (s > 12.0f ? 12.0f : s);
}

- (CGFloat)barWidth {
    id v = _prefs[@"barWidth"];
    CGFloat w = v ? [v floatValue] : 24.0f;
    return (w < 12.0f) ? 12.0f : (w > 48.0f ? 48.0f : w);
}

- (CGFloat)barHeight {
    id v = _prefs[@"barHeight"];
    CGFloat h = v ? [v floatValue] : 4.0f;
    return (h < 2.0f) ? 2.0f : (h > 8.0f ? 8.0f : h);
}

- (CGFloat)opacity {
    id v = _prefs[@"opacity"];
    CGFloat o = v ? [v floatValue] : 1.0f;
    return (o < 0.1f) ? 0.1f : (o > 1.0f ? 1.0f : o);
}

- (UIColor *)color {
    NSString *custom = _prefs[@"customColor"];
    if ([custom isKindOfClass:[NSString class]] && [custom length]) {
        // v2.0.66.148: 自定义色无效 → 退回预设色(旧实现直接变绿)
        UIColor *c = [[self class] strictColorFromHex:custom];
        if (c) return c;
    }
    NSString *hex = _prefs[@"color"];
    if (![hex length]) hex = @"#34C759";
    return [[self class] colorFromHex:hex];
}

// v1.6.75: 桌面文件夹指示器总开关，默认开（保留原行为：文件夹内显示）
- (BOOL)folderIndicators {
    id v = _prefs[@"folderIndicators"];
    if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    return YES;
}

// v2.0.66.140: 「保留小黄点」(keepBetaDot) 已移除 —— β点跟名字走, 无需开关。

// v2.0.66.80: 位置模式(主模式选择器), 默认替换名称
// v2.0.66.133: 钳制 [0,4] —— 0=替换 1=角标 3=混搭 4=侧边竖条。越界/缺省回落 MKLocationReplace。
// v2.0.66.137: 2(原底沿下划线, 已移除) → 迁移为角标(MKLocationBadge): 同为「名称保留」类,
//   避免老用户升级后名字突然被藏(若回落到替换名称会是明显的行为突变)。
static MKLocationMode MKSanitizeMode(id v, BOOL allowMixed) {
    if (!v) return MKLocationReplace;
    NSInteger m = [v integerValue];
    if (m == 2) return MKLocationBadge;
    if (m == 0 || m == 1 || m == 4) return (MKLocationMode)m;
    if (m == 3 && allowMixed) return MKLocationMixed;
    return MKLocationReplace;
}
- (MKLocationMode)locationMode {
    return MKSanitizeMode(_prefs[@"locationMode"], YES);
}
// v2.0.66.122: 混搭模式三分区独立子键 —— 仅当主模式(locationMode)为 MKLocationMixed 时生效;
//   非混搭时三分区共用主模式, 子键不参与计算(故移除旧键「locationMode 作主屏别名」的回落,
//   避免主模式==3 被误读为某分区模式)。
// v2.0.66.133: 子键白名单 {0,1,4} —— 允许侧边竖条(4), 但【绝不能含 3=混搭】
//   (分区模式只能是单模式, 混搭只能作主模式; 否则分区再嵌套混搭会无限递归取模式)。
//   v2.0.66.137: 旧值 2(下划线)同样迁移为角标。
- (MKLocationMode)locationModeHome {
    return MKSanitizeMode(_prefs[@"locationModeHome"], NO);
}
- (MKLocationMode)locationModeDock {
    return MKSanitizeMode(_prefs[@"locationModeDock"], NO);
}
- (MKLocationMode)locationModeFolder {
    return MKSanitizeMode(_prefs[@"locationModeFolder"], NO);
}
// v2.0.66.80: 角标角落，默认左上
- (MKBadgeCorner)badgeCorner {
    id v = _prefs[@"badgeCorner"];
    if (!v) return MKBadgeCornerTopLeft;
    NSInteger c = [v integerValue];
    return (c >= 0 && c <= 3) ? (MKBadgeCorner)c : MKBadgeCornerTopLeft;
}
// v2.0.66.81: 角标粗细，默认 4，钳制 1-6，支持小数（drawRect 直接读 float）
- (CGFloat)badgeThickness {
    id v = _prefs[@"badgeThickness"];
    CGFloat t = v ? [v floatValue] : 4.0f;
    return (t < 1.0f) ? 1.0f : (t > 6.0f ? 6.0f : t);
}
// v2.0.66.81: 角标与图标距离，默认 0(内贴图标边角)，越大越向外离图标越远，钳制 0-12
- (CGFloat)badgeInset {
    id v = _prefs[@"badgeInset"];
    CGFloat i = v ? [v floatValue] : 0.0f;
    return (i < 0.0f) ? 0.0f : (i > 12.0f ? 12.0f : i);
}
// v2.0.66.91: 角标弧线长度比例。plist 存 60~100 的百分数(滑块直观)，此处换算为 0.60~1.00 小数。
// 默认 90 —— 用户实机对比 .90 的 100% 后要求「再短 10%」，故新默认即 90%。
// 下限 60: 60pt 图标上 60% ≈ 8pt 弧，再短就接近 .88「太短」的观感，不给踩坑空间。
- (CGFloat)badgeArcLength {
    id v = _prefs[@"badgeArcLength"];
    CGFloat p = v ? [v floatValue] : 90.0f;
    if (p < 60.0f) p = 60.0f; else if (p > 100.0f) p = 100.0f;
    return p / 100.0f;
}

// v2.0.66.133: 侧边竖条四参数 —— 钳制形态照抄角标(百分数换算勿漏 /100)。
- (CGFloat)sideLengthRatio {
    id v = _prefs[@"sideLengthRatio"];
    CGFloat p = v ? [v floatValue] : 45.0f;
    if (p < 30.0f) p = 30.0f; else if (p > 90.0f) p = 90.0f;
    return p / 100.0f;
}
- (CGFloat)sideThickness {
    id v = _prefs[@"sideThickness"];
    CGFloat t = v ? [v floatValue] : 3.0f;
    return (t < 1.0f) ? 1.0f : (t > 4.0f ? 4.0f : t);
}
- (CGFloat)sideGap {
    id v = _prefs[@"sideGap"];
    CGFloat g = v ? [v floatValue] : 1.0f;
    return (g < 0.0f) ? 0.0f : (g > 4.0f ? 4.0f : g);
}
- (BOOL)sidePosition {
    id v = _prefs[@"sidePosition"];
    if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    return NO;   // 默认右侧
}

// v2.0.66.148: 严格解析。只接受 3 / 6 / 8 位纯十六进制(可带 # 或 0x 前缀、首尾空白; 8 位按 RRGGBBAA 取前 6 位),
//   其余一律返回 nil —— 旧实现对 "12zz34" 只扫前缀当有效、对 8 位整串溢出成错色。
+ (UIColor *)strictColorFromHex:(NSString *)hex {
    if (![hex isKindOfClass:[NSString class]]) return nil;
    NSString *c = [hex stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([c hasPrefix:@"#"]) c = [c substringFromIndex:1];
    else if (c.length >= 2 && [[c substringToIndex:2] caseInsensitiveCompare:@"0x"] == NSOrderedSame) c = [c substringFromIndex:2];
    NSCharacterSet *nonHex = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"] invertedSet];
    if (!c.length || [c rangeOfCharacterFromSet:nonHex].location != NSNotFound) return nil;
    if (c.length == 3) {
        NSMutableString *e = [NSMutableString string];
        for (NSUInteger k = 0; k < 3; k++) { unichar ch = [c characterAtIndex:k]; [e appendFormat:@"%C%C", ch, ch]; }
        c = e;
    } else if (c.length == 8) {
        c = [c substringToIndex:6];
    } else if (c.length != 6) {
        return nil;
    }
    unsigned int value = 0;
    [[NSScanner scannerWithString:c] scanHexInt:&value];
    return [UIColor colorWithRed:((value >> 16) & 0xFF) / 255.0f
                           green:((value >> 8) & 0xFF) / 255.0f
                            blue:(value & 0xFF) / 255.0f alpha:1.0f];
}

+ (UIColor *)colorFromHex:(NSString *)hex {
    return [self strictColorFromHex:hex] ?: [UIColor systemGreenColor];
}

@end
