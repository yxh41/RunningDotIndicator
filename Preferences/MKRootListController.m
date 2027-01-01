//
//  MKRootListController.m
//  设置页主控制器 —— 在原生 PSListController 外层做澎湃 OS 风格实心卡片包装（v2.0.66.144 起）
//  所有 Root.plist 控件(开关/形状/滑块/颜色/不透明度)保持原样，仅做视觉美化
//

#import "MKRootListController.h"
#import <UIKit/UIKit.h>
#import <Preferences/PSSpecifier.h>
#import <math.h>

// v2.0.66.86: PSTableCell / PSControlTableCell 的两个私有访问器。
// ⚠️ 必须用【类别声明】而不是 -performSelector: —— ARC 下 performSelector 会触发
//    -Warc-performSelector-leaks, 而 CI 开了 -Werror → 直接编译失败。
@interface NSObject (MKPSCellPrivate)
- (id)control;      // PSControlTableCell: UISwitch / UISegmentedControl / UISlider
- (id)specifier;    // PSTableCell: 该行对应的 PSSpecifier
@end

// 偏好设置域名(与 Tweak 读取的文件一致)
static NSString * const kPrefsDomain = @"com.mk.runningdotindicatorprefs";
// 每次值变化时广播的 Darwin 通知名
static NSString * const kReloadNotification = @"com.mk.runningdotindicator.reload";
// v2.0.66.93: 「注销 SpringBoard」通知 —— 设置 App 无权杀 SpringBoard,
// 只能发通知, 由注入在 SpringBoard 内的 dylib(MKRespringCallback) 自行 exit(0)。
static NSString * const kRespringNotification = @"com.mk.runningdotindicator.respring";

// v2.0.66.93: 「恢复默认设置」要清空的全部偏好键。
// 清空(而非写回默认值)的理由: 读取侧(MKConfig 各 getter / readPreferenceValue)在键缺失时
// 一律回落到默认值, 且 plist 的 <default> 与 MKConfig 里的默认值逐项一致 —— 删键即真正的
// 「出厂状态」, 也避免将来改默认值时这里成为一份必须同步维护的重复清单。
// ⚠️ 新增偏好项时必须把 key 加进本数组, 否则「恢复默认」会漏掉它。
static NSArray *MKAllPrefKeys(void) {
    static NSArray *keys = nil;
    if (!keys) keys = @[ @"enabled", @"shape", @"dotSize", @"barWidth", @"barHeight",
                         @"colorMode", @"color", @"customColor",
                         @"folderIndicators", @"keepBetaDot" /* v2.0.66.140 已移除, 留键供恢复默认清残留 */, @"opacity",
                         @"locationMode", @"locationModeHome", @"locationModeDock", @"locationModeFolder",
                         @"badgeCorner", @"badgeThickness",
                         @"badgeArcLength", @"badgeInset",
                         // v2.0.66.137: 下划线模式已移除; 旧键仍留在清单里, 让「恢复默认」顺手清掉残留值。
                         @"underlineWidthRatio", @"underlineThickness", @"underlineGap",
                         @"sidePosition", @"sideLengthRatio", @"sideThickness", @"sideGap" ];
    return keys;
}

// v2.0.66.122: 前向声明(定义在文件后部), 供上方 specifiers getter / 预览方法调用, 避免隐式声明(-Werror)。
static NSInteger MKReadIntPref(NSString *key);
static NSInteger MKEffectiveMode(void);
// v2.0.66.135: 方案A 动态展开 —— 按当前模式过滤「模式专属参数组」。
//   定义在文件后部(MKKeyDisabledForAnyMode 之后), 这里前置声明供 getter / reloadSpecifiers 调用。
//   返回新的 NSMutableArray(不改入参) —— _specifiers ivar 类型是 NSMutableArray*, 返回值须同型(-Werror)。
static NSMutableArray *MKFilterSpecifiersForMode(NSArray *specs);
static void MKMigrateLegacyModes(void);

// ── 澎湃 OS 风格常量（v2.0.66.144 起；原 2026 玻璃风格已废弃）──
static const CGFloat kHeroHeight = 150.0f;
static const CGFloat kHeroPad    = 24.0f;
static UIColor *MKHyperCardColor(void);
static UIImage *MKRowIcon(NSString *key, NSString *label);
static void MKApplyBigSliderFrames(UITableViewCell *cell, UISlider *slider, UILabel *val, UILabel *title);   // v2.0.66.153: viewDidLayoutSubviews 重排用
static const CGFloat kCardRadius = 13.0f;   // v2.0.66.145: 22 对单行卡片太圆(近胶囊), 用户实机认可 ~13 的效果
static const CGFloat kCardAlpha  = 1.0f;  // v2.0.66.144: 澎湃 OS 风格为实心白卡(不再半透明玻璃)

// 🔴 v2.0.66.152: 行内容左缘的【实测基准】。
//   原生行的 imageView / textLabel 坐标由 PSTableCell 自己算(图标 ~15, 文字 ~53~54),
//   而滑块行是自建视图、坐标写死(16 / 58), 两条路径差 3~5pt -> 用户看到「设置项没对齐」。
//   下面两个静态量在展示原生行时由系统真实坐标回填, 滑块行照抄, 换机型/iOS 版本都不必再猜。
static CGFloat sRefRowIconX = 0.0f;   // 原生行 imageView 左缘
static CGFloat sRefRowTextX = 0.0f;   // 原生行 textLabel 左缘
static CGFloat MKRefIconX(void) { return (sRefRowIconX > 1.0f) ? sRefRowIconX : 16.0f; }
static CGFloat MKRefTextX(void) { return (sRefRowTextX > 1.0f) ? sRefRowTextX : 0.0f; }

// 头图模拟图标尺寸（更精致，与真实桌面图标比例一致）
static const CGFloat kIconSize   = 52.0f;
static const CGFloat kIconRadius = 12.0f;
static const CGFloat kGlyphSize  = 32.0f;
static const CGFloat kGlyphRadius = 8.0f;
static const CGFloat kIconTopY   = 34.0f;
static const CGFloat kLabelAreaH = 14.0f; // 图标下方名称区域典型高度

@interface MKRootListController ()
@property (nonatomic, strong) UIView   *heroView;        // 顶部头图卡片
@property (nonatomic, strong) UIView   *previewIcon;     // 头图里的模拟 App 图标
@property (nonatomic, strong) UIView   *previewGlyph;    // 图标内白色 glyph
@property (nonatomic, strong) UIView   *previewIndicator;// 实时预览指示点/横条
@property (nonatomic, strong) UILabel  *previewName;     // v2.0.66.84: 角标模式下显示的图标名称
@property (nonatomic, strong) CAShapeLayer *previewBadge;// v2.0.66.84: 角标模式实时预览弧线
@property (nonatomic, strong) UILabel  *previewTitle;    // 头图标题行
@property (nonatomic, strong) UILabel  *previewCaption;   // 头图副标题
@property (nonatomic, assign) BOOL      heroAnimated;     // 入场动画只播一次
// v2.0.66.117: 滑块行的实际行高缓存(indexPath → 78)。见 -tableView:heightForRowAtIndexPath:
@property (nonatomic, strong) NSMutableDictionary *rowHeights;
// v2.0.66.164: refreshHero 缓存 —— 拖滑块时本函数每 tick 进一次, 颜色/文案/重排都按输入指纹跳过。
@property (nonatomic, copy)   NSString *mkHeroColorKey;      // 颜色输入指纹(custom|preset)
@property (nonatomic, strong) UIColor  *mkHeroColor;         // 解析缓存(指针复用 = 未变)
@property (nonatomic, strong) UIColor  *mkAppliedColor;      // 已写进视图的颜色
@property (nonatomic, copy)   NSString *mkCaptionKey;        // 标题/副标题输入指纹
@property (nonatomic, assign) CFAbsoluteTime mkLastChromeTS; // layoutHeroChrome 节流时戳
@end

@implementation MKRootListController

// v2.0.66.145: 图标挂到 specifier 的 iconImage 上 —— PSTableCell 每次 refreshCellContents(开关一动就会)
//   都按 specifier 重设 imageView, 只在 willDisplay 里塞 cell.imageView 会被清掉(实机: 动开关后图标消失)。
//   滑块行用自建图标视图(tag 8615), 不挂 iconImage 以免与自建标题重叠。
static void MKAttachRowIcons(NSArray *specs) {
    for (id obj in specs) {
        if (![obj isKindOfClass:[PSSpecifier class]]) continue;
        PSSpecifier *spec = (PSSpecifier *)obj;
        NSString *cls = [spec propertyForKey:@"cell"] ?: @"";
        if ([cls rangeOfString:@"Slider"].location != NSNotFound) continue;
        if ([cls rangeOfString:@"Group"].location != NSNotFound) continue;
        UIImage *img = MKRowIcon([spec propertyForKey:@"key"], [spec propertyForKey:@"label"]);
        if (img) [spec setProperty:img forKey:@"iconImage"];
    }
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        MKMigrateLegacyModes();   // v2.0.66.137: 旧值 2(下划线) → 1(角标), 须在过滤/置灰读模式之前
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
        // v2.0.66.117: 规格重载(切换模式/恢复默认后 reloadSpecifiers)时清掉行高缓存,
        //   避免旧的 indexPath→78 落到结构变了的行上。
        [self.rowHeights removeAllObjects];
        // v2.0.66.117: 给滑块行打 height 标记。
        //   PSListController 自己实现了 -tableView:heightForRowAtIndexPath:, 会【完全忽略】
        //   tableView.rowHeight(.116 就是栽在这: 行仍是 44pt, 而滑块被写在 y=44 处 → 整条被裁掉)。
        //   若它读 specifier 的 height 属性, 这里就能一步到位(首帧即 78, 无跳变);
        //   若不读, 下面 -tableView:heightForRowAtIndexPath: 的缓存兜底仍会把高度抬起来。
        for (id obj in _specifiers) {
            if (![obj isKindOfClass:[PSSpecifier class]]) continue;
            PSSpecifier *spec = (PSSpecifier *)obj;
            NSString *cls = [spec propertyForKey:@"cell"] ?: @"";
            if ([cls rangeOfString:@"Slider"].location != NSNotFound) {
                [spec setProperty:[NSNumber numberWithFloat:78.0f] forKey:@"height"];
            }
        }
        // v2.0.66.135 (方案A): 按当前模式原地过滤 —— 隐藏【模式专属参数组】+【非混搭的三分区子选择器】。
        //   表格数据源读的是 _specifiers ivar 本体 —— .122 只改 getter 返回值无效; .123 的「按 plist id 定位」
        //   实测落空(plist id 键未必映射进 specifier identifier)。故双保险:
        //   ①此处 getter 载入时改 _specifiers 本体; ②reloadSpecifiers 里按【同一函数】再过滤一次
        //   (reloadSpecifiers 会先 self.specifiers=nil 让 super 从 plist 还原全量, 须重新过滤)。
        _specifiers = MKFilterSpecifiersForMode(_specifiers);
        MKAttachRowIcons(_specifiers);
    }
    return _specifiers;
}

// v2.0.66.124: 条件隐藏三分区子选择器 —— 仅当主模式为混搭(=3)时才显示 locationModeHome/Dock/Folder。
//   双保险(与 specifiers getter 同口径): 直接在【数据源 _specifiers ivar 本体】里按「key 属性」原地过滤,
//   而非依赖「按 plist id 定位子选择器」的私有方法(.123 实测: id 键未必映射进 specifier 的 identifier,
//   查找落空, 移除循环静默空转, 三子选择器仍显示)。
//   ⚠️ 不用「定位后逐个删」的私有方法: 它会在删除同时直接动表格视图, 与 reloadSpecifiers 的整表重载
//      时序打架; 直接原地重建 _specifiers 数组, super 随后的 reload 自然按新计数刷新, 无任何表格副作用。
- (void)reloadSpecifiers {
    // 先清空, 让 super 从 plist 重新载入(还原上一次被我们过滤掉、但当前应显示的子选择器),
    // 否则切回混搭时子选择器不会回来。
    self.specifiers = nil;
    [super reloadSpecifiers];
    // v2.0.66.135 (方案A): 与 getter【同口径】的统一过滤(模式专属组 + 三分区子选择器)。
    _specifiers = MKFilterSpecifiersForMode(_specifiers);
    MKAttachRowIcons(_specifiers);
}

// v2.0.66.145: 单行刷新(动开关/选完下拉)后 PSTableCell 会重设内容与背景, 我们的卡片样式/图标丢失,
//   直到返回再进才恢复。刷新后对可见行补跑一次样式(只做几何与外观, 无副作用)。
- (void)reloadSpecifier:(PSSpecifier *)specifier animated:(BOOL)animated {
    [super reloadSpecifier:specifier animated:animated];
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            UITableView *t = [self mk_table];
            for (NSIndexPath *ip in [t indexPathsForVisibleRows]) {
                UITableViewCell *c = [t cellForRowAtIndexPath:ip];
                if (c) [self tableView:t willDisplayCell:c forRowAtIndexPath:ip];
            }
        } @catch (NSException *e) {}
    });
}

// v2.0.66.117: 逐行行高 —— 只把滑块行抬到 78pt, 其余行保持系统默认。
// 🔴 绝不能再写 `tableView.rowHeight = 78`: 那是【全局】的, 会把开关/下拉/按钮/分组行
//    一起撑成 78pt; 而且 PSListController 若实现了本回调, rowHeight 会被无视。
// 判定顺序: 先看首帧是否已知该行是滑块(缓存) → 否则问 super(它可能已读 height 属性返 78)。
- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    CGFloat base = 44.0f;
    @try {
        if ([[self superclass] instancesRespondToSelector:_cmd]) {
            base = [super tableView:tableView heightForRowAtIndexPath:indexPath];
        } else if (tableView.rowHeight > 0.0f) {
            base = tableView.rowHeight;
        }
    } @catch (NSException *e) {
        base = (tableView.rowHeight > 0.0f) ? tableView.rowHeight : 44.0f;
    }
    if (base <= 0.0f) base = 44.0f;
    NSNumber *h = [self.rowHeights objectForKey:indexPath];
    // v2.0.66.117: 滑块行取 78(缓存命中时) —— 缓存由 willDisplayCell 首帧写入。
    return h ? [h floatValue] : base;
}

#pragma mark - 配置读取 / 颜色解析

// 读取偏好值，缺失时返回默认值；若磁盘值类型与 default 不一致也退回 default，
// 防止其他插件或旧版本把错误类型（如 NSDictionary）写进偏好，导致读取 boolValue/integerValue 崩溃。
- (id)readValueForKey:(NSString *)key default:(id)def expectedClass:(Class)cls {
    CFPropertyListRef v = CFPreferencesCopyAppValue(
        (__bridge CFStringRef)key,
        (__bridge CFStringRef)kPrefsDomain);
    if (v) {
        id obj = (__bridge_transfer id)v;
        if (cls && [obj isKindOfClass:cls]) return obj;
        if (!cls) return obj;
    }
    return def;
}

// 兼容旧调用：不强制类型，仅做 CFPreferences 读取
- (id)readValueForKey:(NSString *)key default:(id)def {
    return [self readValueForKey:key default:def expectedClass:nil];
}

// #RRGGBB / RRGGBB / #RGB → UIColor，非法返回 nil
// v2.0.66.148: 与 Tweak 侧 MKConfig +strictColorFromHex 同一套规则(3/6/8 位纯十六进制, 无效 → nil)。
static UIColor *MKColorFromHex(NSString *hex) {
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
    unsigned int rgb = 0;
    [[NSScanner scannerWithString:c] scanHexInt:&rgb];
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0f
                           green:((rgb >> 8) & 0xFF) / 255.0f
                            blue:(rgb & 0xFF) / 255.0f
                           alpha:1.0f];
}

#pragma mark - 头图卡片(实时预览)

// 构建一次头图视图；纯视觉，失败时静默跳过
- (void)ensureHero {
    if (self.heroView) return;
    @try {
        CGFloat W = (self.view.bounds.size.width > 0) ? self.view.bounds.size.width : 320.0f;

        UIView *hero = [[UIView alloc] initWithFrame:CGRectMake(0, 0, W, kHeroHeight)];
        hero.backgroundColor = [UIColor clearColor];
        hero.clipsToBounds = YES;

        // v2.0.66.144: 澎湃 OS 风格 —— 头图改为浮在浅灰底上的实心大圆角卡片(原为全宽毛玻璃)。
        UIView *glass = [[UIView alloc] initWithFrame:CGRectInset(hero.bounds, 12.0f, 8.0f)];
        glass.backgroundColor = MKHyperCardColor();
        glass.layer.cornerRadius = kCardRadius;
        if (@available(iOS 13.0, *)) glass.layer.cornerCurve = kCACornerCurveContinuous;
        glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        glass.userInteractionEnabled = NO;
        glass.tag = 8620;   // v2.0.66.146: layoutHero 按真实表宽/卡片位置显式摆放
        [hero addSubview:glass];

        // 内容层(透明，浮在卡片上)
        UIView *content = [[UIView alloc] initWithFrame:hero.bounds];
        content.autoresizingMask = glass.autoresizingMask;
        content.tag = 8621;   // v2.0.66.149: 内容层跟随卡片摆放(见 layoutHero)
        content.backgroundColor = [UIColor clearColor];
        [hero addSubview:content];

        // 模拟 App 图标（圆角方块，强调色填充；尺寸与真实图标一致）
        // 图标固定在左侧，与 v1.6.18 一致
        UIView *icon = [[UIView alloc] initWithFrame:CGRectMake(kHeroPad, kIconTopY, kIconSize, kIconSize)];
        icon.layer.cornerRadius = kIconRadius;
        icon.layer.masksToBounds = YES;
        [content addSubview:icon];

        // 图标内白色 glyph（比例适中，避免绿色外圈过粗）
        CGFloat glyphInset = (kIconSize - kGlyphSize) / 2.0f;
        UIView *glyph = [[UIView alloc] initWithFrame:CGRectMake(glyphInset, glyphInset, kGlyphSize, kGlyphSize)];
        glyph.backgroundColor = [UIColor whiteColor];
        glyph.layer.cornerRadius = kGlyphRadius;
        glyph.layer.masksToBounds = YES;
        [icon addSubview:glyph];

        // 标题行（图标右侧，左对齐）
        UILabel *title = [[UILabel alloc] initWithFrame:CGRectZero];
        title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
        title.textAlignment = NSTextAlignmentLeft;
        if (@available(iOS 13.0, *)) title.textColor = [UIColor labelColor];
        else title.textColor = [UIColor blackColor];
        [content addSubview:title];

        // 副标题（图标右侧，左对齐）
        UILabel *cap = [[UILabel alloc] initWithFrame:CGRectZero];
        cap.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
        cap.textAlignment = NSTextAlignmentLeft;
        if (@available(iOS 13.0, *)) cap.textColor = [UIColor secondaryLabelColor];
        else cap.textColor = [UIColor grayColor];
        [content addSubview:cap];

        // 实时预览指示点/横条(放在图标正下方，像主屏那样替换图标名称)
        UIView *ind = [[UIView alloc] initWithFrame:CGRectZero];
        ind.layer.masksToBounds = YES;
        [content addSubview:ind];

        // v2.0.66.84: 角标模式预览 —— 图标下方保留名称 + 图标角落画 squircle 弧线
        UILabel *name = [[UILabel alloc] initWithFrame:CGRectZero];
        name.font = [UIFont systemFontOfSize:10 weight:UIFontWeightRegular];
        name.textAlignment = NSTextAlignmentCenter;
        name.text = @"App";
        if (@available(iOS 13.0, *)) name.textColor = [UIColor labelColor];
        else name.textColor = [UIColor blackColor];
        name.hidden = YES;
        [content addSubview:name];

        // 弧线层挂在 content 上（不挂 icon，避免被 icon 的 masksToBounds 裁掉外移部分）
        CAShapeLayer *badge = [CAShapeLayer layer];
        badge.fillColor   = [UIColor clearColor].CGColor;
        badge.lineCap     = kCALineCapRound;
        badge.hidden      = YES;
        [content.layer addSublayer:badge];

        self.heroView          = hero;
        self.previewIcon        = icon;
        self.previewGlyph       = glyph;
        self.previewTitle       = title;
        self.previewCaption     = cap;
        self.previewIndicator   = ind;
        self.previewName        = name;
        self.previewBadge       = badge;
    } @catch (NSException *e) {
        self.heroView = nil;
    }
}

// 根据当前配置重算预览指示点的位置/尺寸/圆角
- (void)updateIndicatorFrame {
    if (!self.previewIndicator || !self.previewIcon) return;

    // v2.0.66.84: 角标模式 —— 隐藏圆点/横条，改在图标角落画 squircle 1/4 弧，名称保留
    // v2.0.66.122: 非混搭读主模式, 混搭读主屏子键(预览单图标反映主屏分区)。
    NSInteger locMode = MKEffectiveMode();
    if (locMode == 1) {
        self.previewIndicator.hidden = YES;
        self.previewName.hidden      = NO;
        self.previewBadge.hidden     = NO;
        [self updateBadgePreview];
        return;
    }
    // v2.0.66.133: 侧边竖条 —— 与 drawRect 同构: 长 = 图标高 × ratio, 粗 = thickness,
    //   左右由 sidePosition。名称保留(不藏)。预览图标固定 52pt, 与桌面 60pt 不同,
    //   gap 不乘 scale。
    if (locMode == 4) {
        self.previewIndicator.hidden = NO;
        self.previewName.hidden      = NO;
        self.previewBadge.hidden     = YES;
        CGFloat ratio = [[self readValueForKey:@"sideLengthRatio" default:@45 expectedClass:[NSNumber class]] floatValue];
        if (ratio < 30.0f) ratio = 30.0f; else if (ratio > 90.0f) ratio = 90.0f;
        CGFloat th = [[self readValueForKey:@"sideThickness" default:@3 expectedClass:[NSNumber class]] floatValue];
        if (th < 1.0f) th = 1.0f; else if (th > 4.0f) th = 4.0f;
        CGFloat gap = [[self readValueForKey:@"sideGap" default:@1 expectedClass:[NSNumber class]] floatValue];
        if (gap < 0.0f) gap = 0.0f; else if (gap > 4.0f) gap = 4.0f;
        BOOL left = [[self readValueForKey:@"sidePosition" default:@0 expectedClass:[NSNumber class]] boolValue];
        CGRect ic = self.previewIcon.frame;
        CGFloat sl = ic.size.height * ratio / 100.0f;
        CGFloat sx = left ? (CGRectGetMinX(ic) - gap - th) : (CGRectGetMaxX(ic) + gap);
        self.previewIndicator.frame = CGRectMake(sx, CGRectGetMidY(ic) - sl/2.0f, th, sl);
        // v2.0.66.135: 恒圆角 —— 与 drawRect 的 Side 分支同构(去掉 <3 直角分支)。
        self.previewIndicator.layer.cornerRadius = th / 2.0f;
        return;
    }
    self.previewIndicator.hidden = NO;
    self.previewName.hidden      = YES;
    self.previewBadge.hidden     = YES;

    NSInteger shape = [[self readValueForKey:@"shape" default:@0 expectedClass:[NSNumber class]] integerValue];
    CGFloat dot = [[self readValueForKey:@"dotSize"  default:@6  expectedClass:[NSNumber class]] floatValue];
    CGFloat bw  = [[self readValueForKey:@"barWidth"  default:@24 expectedClass:[NSNumber class]] floatValue];
    CGFloat bh  = [[self readValueForKey:@"barHeight" default:@4  expectedClass:[NSNumber class]] floatValue];

    CGFloat w, h;
    if (shape == 1) {                 // 横条：与真实桌面使用完全一致尺寸
        w = bw;
        h = bh;
    } else {                           // 圆点：与真实桌面使用完全一致尺寸
        w = dot;
        h = dot;
    }

    // 指示器放在图标名称区域，与主屏真实位置一致
    CGFloat iconBottom = CGRectGetMaxY(self.previewIcon.frame);
    CGFloat iy = iconBottom + 4.0f + (kLabelAreaH - h) / 2.0f;
    CGFloat ix = CGRectGetMidX(self.previewIcon.frame) - w / 2.0f;
    self.previewIndicator.frame = CGRectMake(ix, iy, w, h);
    self.previewIndicator.layer.cornerRadius = h / 2.0f;
}

// v2.0.66.84: 角标模式实时预览 —— 与 MKIndicatorDotView.m drawRect 同一套几何
// (squircle 1/4 三次贝塞尔 k=0.528，inset 沿角落单位向量平移整段弧线)
// v2.0.66.91: 同步新增弧长裁剪(badgeArcLength)。⚠️ 设置 bundle 与 tweak 是两个二进制,
// 不能共享 MKIndicatorDotView.m 里的 static 函数 → 此处必须保留一份【逐字等价】的实现。
// 改任一侧务必同步另一侧(同构铁律, .87/.88 血案由来)。
static inline CGPoint MKPvLerp(CGPoint a, CGPoint b, CGFloat t) {
    return CGPointMake(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t);
}
static void MKPvSplit(const CGPoint p[4], CGFloat t, CGPoint L[4], CGPoint R[4]) {
    CGPoint ab  = MKPvLerp(p[0], p[1], t);
    CGPoint bc  = MKPvLerp(p[1], p[2], t);
    CGPoint cd  = MKPvLerp(p[2], p[3], t);
    CGPoint abc = MKPvLerp(ab, bc, t);
    CGPoint bcd = MKPvLerp(bc, cd, t);
    CGPoint m   = MKPvLerp(abc, bcd, t);
    L[0] = p[0]; L[1] = ab;  L[2] = abc; L[3] = m;
    R[0] = m;    R[1] = bcd; R[2] = cd;  R[3] = p[3];
}
static void MKPvSub(const CGPoint p[4], CGFloat t0, CGFloat t1, CGPoint out[4]) {
    if (t1 <= t0) { for (int i = 0; i < 4; i++) out[i] = p[0]; return; }
    CGPoint L[4], R[4];
    MKPvSplit(p, t1, L, R);
    if (t0 <= 0.0f) { for (int i = 0; i < 4; i++) out[i] = L[i]; return; }
    CGPoint L2[4], R2[4];
    MKPvSplit(L, t0 / t1, L2, R2);
    for (int i = 0; i < 4; i++) out[i] = R2[i];
}

- (void)updateBadgePreview {
    if (!self.previewBadge || !self.previewIcon) return;

    NSInteger corner = [[self readValueForKey:@"badgeCorner" default:@0 expectedClass:[NSNumber class]] integerValue];
    CGFloat t = [[self readValueForKey:@"badgeThickness" default:@4.0f expectedClass:[NSNumber class]] floatValue];
    CGFloat inset = [[self readValueForKey:@"badgeInset" default:@0.0f expectedClass:[NSNumber class]] floatValue];
    // v2.0.66.91: 弧长比例(plist 存 60~100 百分数, 与 MKConfig.badgeArcLength 同一换算)
    CGFloat arcPct = [[self readValueForKey:@"badgeArcLength" default:@90.0f expectedClass:[NSNumber class]] floatValue];
    if (t < 1.0f) t = 1.0f; else if (t > 6.0f) t = 6.0f;
    if (inset < 0.0f) inset = 0.0f; else if (inset > 12.0f) inset = 12.0f;
    if (arcPct < 60.0f) arcPct = 60.0f; else if (arcPct > 100.0f) arcPct = 100.0f;
    CGFloat f = arcPct / 100.0f;

    // 预览图标 52pt / 圆角 12pt；按真实图标比例(60pt/13.5pt)等比缩放粗细与距离，视觉更接近实机
    CGFloat scale = kIconSize / 60.0f;
    CGFloat tt = t * scale;
    CGFloat ss = inset * scale * 0.70710678f;   // 1/√2

    CGRect ic = self.previewIcon.frame;         // 与弧线层同处 content 坐标系
    CGFloat W = ic.size.width, H = ic.size.height;
    CGFloat rc = kIconRadius;
    CGFloat ox = ic.origin.x, oy = ic.origin.y;
    switch (corner) {
        case 1:  ox += ss;  oy -= ss;  break;   // 右上
        case 2:  ox -= ss;  oy += ss;  break;   // 左下
        case 3:  ox += ss;  oy += ss;  break;   // 右下
        default: ox -= ss;  oy -= ss;  break;   // 左上
    }

    CGFloat k = 0.528f;
    // v2.0.66.91: 与 drawRect 同构 —— 先算 4 控制点, 再按 f 沿两端等量裁剪。
    CGPoint cp[4];
    switch (corner) {
        case 1:  // 右上
            cp[0] = CGPointMake(ox + W - rc,     oy);
            cp[1] = CGPointMake(ox + W - rc * k, oy);
            cp[2] = CGPointMake(ox + W,          oy + rc * (1 - k));
            cp[3] = CGPointMake(ox + W,          oy + rc);
            break;
        case 2:  // 左下
            cp[0] = CGPointMake(ox + rc,     oy + H);
            cp[1] = CGPointMake(ox + rc * k, oy + H);
            cp[2] = CGPointMake(ox,          oy + H - rc * (1 - k));
            cp[3] = CGPointMake(ox,          oy + H - rc);
            break;
        case 3:  // 右下
            cp[0] = CGPointMake(ox + W,          oy + H - rc);
            cp[1] = CGPointMake(ox + W,          oy + H - rc * (1 - k));
            cp[2] = CGPointMake(ox + W - rc * k, oy + H);
            cp[3] = CGPointMake(ox + W - rc,     oy + H);
            break;
        default: // 左上
            cp[0] = CGPointMake(ox,          oy + rc);
            cp[1] = CGPointMake(ox,          oy + rc * (1 - k));
            cp[2] = CGPointMake(ox + rc * k, oy);
            cp[3] = CGPointMake(ox + rc,     oy);
            break;
    }
    if (f < 0.9999f) {
        CGFloat t0 = (1.0f - f) * 0.5f;
        CGPoint sub[4];
        MKPvSub(cp, t0, 1.0f - t0, sub);
        for (int i = 0; i < 4; i++) cp[i] = sub[i];
    }
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:cp[0]];
    [p addCurveToPoint:cp[3] controlPoint1:cp[1] controlPoint2:cp[2]];
    // v2.0.66.164: previewBadge 是独立 CAShapeLayer(非 UIView 的 backing layer) —— 直接写
    //   frame/path/lineWidth 会被 CATransaction 隐式 0.25s 动画接管: 拖角标滑块时预览弧线慢半拍,
    //   且每 tick 新起一个动画。禁掉动作, 立即跟手。
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.previewBadge.frame     = self.previewIcon.superview.bounds;
    self.previewBadge.path      = p.CGPath;
    self.previewBadge.lineWidth = tt;
    [CATransaction commit];

    // 名称占回图标下方（角标模式不藏名）
    self.previewName.frame = CGRectMake(ic.origin.x - 6.0f, CGRectGetMaxY(ic) + 3.0f,
                                       ic.size.width + 12.0f, kLabelAreaH);
}

// 头图内子视图排版：图标(左) + 指示器(图标下居中) + 标题/副标题(右)，与 v1.6.18 一致
// v2.0.66.164: layoutHero 拆两半 —— Chrome(卡片/内容层/标题几何, 含可见行扫描) 与
//   updateIndicatorFrame。refreshHero(拖滑块每 tick)只按 ~16ms 节流跑 Chrome, 指示器几何
//   仍每 tick 算; viewDidLayoutSubviews 照旧走 layoutHero 全量(不节流)。
- (void)layoutHeroChrome {
    if (!self.heroView) return;
    CGFloat W = self.heroView.bounds.size.width;
    if (W < 1) W = (self.view.bounds.size.width > 0) ? self.view.bounds.size.width : 320.0f;

    // v2.0.66.146: 头图卡片右侧贴屏 —— hero 按 self.view 宽创建, 可能比表格宽, 右缘被裁掉。
    //   这里把 hero 宽度对齐表格, 卡片左右边与下方设置卡片对齐(取一个可见行的 x/宽), 两侧都露出圆角。
    @try {
        UITableView *t = [self mk_table];
        CGFloat TW = t.bounds.size.width;
        if (TW > 1 && fabs(TW - W) > 0.5f) {
            CGRect f = self.heroView.frame; f.size.width = TW; self.heroView.frame = f;
            W = TW;
            t.tableHeaderView = self.heroView;
        }
        CGFloat cx = 12.0f, cw = W - 24.0f;
        for (UITableViewCell *c in t.visibleCells) {
            UIView *bgv = c.backgroundView;
            CGRect r = bgv ? [bgv convertRect:bgv.bounds toView:t] : c.frame;
            if (r.size.width > 100.0f && r.size.width <= W) { cx = r.origin.x; cw = r.size.width; break; }
        }
        if (cx + cw > W - 4.0f) { cx = 12.0f; cw = W - 24.0f; }   // 行卡片本身贴边 → 用固定内缩
        UIView *glass = [self.heroView viewWithTag:8620];
        if (glass) glass.frame = CGRectMake(cx, 8.0f, MAX(0.0f, cw), self.heroView.bounds.size.height - 16.0f);
        // v2.0.66.149: 内容层(图标/标题/预览)与卡片同框 —— 原内容层铺满整个 hero, 图标固定在 hero x=24;
        //   卡片 x 跟随行卡片变化(切模式 reloadSpecifiers 时行在重排)后, 图标就贴到卡片左缘甚至露出去。
        //   改为内容层坐标 = 卡片坐标, 图标恒在卡片内 24pt 处; 预览几何都在 content 坐标系内算, 相对关系不变。
        UIView *content = [self.heroView viewWithTag:8621];
        if (content && glass) { content.frame = CGRectMake(glass.frame.origin.x - 12.0f, 0, glass.frame.size.width + 24.0f, self.heroView.bounds.size.height); W = content.bounds.size.width; }
    } @catch (NSException *e) {}

    CGFloat leftW = kHeroPad + kIconSize + 20.0f; // 图标 + 标题左侧间距
    CGRect t1 = CGRectMake(leftW, 44, W - leftW - kHeroPad, 22);
    CGRect t2 = CGRectMake(leftW, 72, W - leftW - kHeroPad, 18);
    self.previewTitle.frame   = t1;
    self.previewCaption.frame = t2;
}

- (void)layoutHero {
    if (!self.heroView) return;
    [self layoutHeroChrome];
    [self updateIndicatorFrame];
}

// 刷新头图：读取当前设置 → 重绘预览 + 强调色联动
- (void)refreshHero {
    @try {
        [self ensureHero];
        if (!self.heroView) return;

        NSString *custom = [self readValueForKey:@"customColor" default:@"" expectedClass:[NSString class]];
        NSString *preset = [self readValueForKey:@"color" default:@"#34C759" expectedClass:[NSString class]];
        // v2.0.66.164: 拖滑块时本函数每 tick 进一次(60/s)。颜色输入指纹未变 → 复用上帧解析结果,
        //   不再每 tick 重跑 MKColorFromHex(NSScanner/NSCharacterSet/UIColor 分配)。
        NSString *colKey = [NSString stringWithFormat:@"%@|%@", custom ?: @"", preset ?: @""];
        UIColor *col = nil;
        if (self.mkHeroColor && [self.mkHeroColorKey isEqualToString:colKey]) {
            col = self.mkHeroColor;
        } else {
            // v2.0.66.148: 自定义色无效 → 退回预设色, 与 Tweak 实际显示一致
            col = (custom.length > 0) ? MKColorFromHex(custom) : nil;
            if (!col) col = MKColorFromHex(preset);
            if (!col) col = [UIColor systemGreenColor];
            self.mkHeroColorKey = colKey;
            self.mkHeroColor = col;
        }
        NSInteger mode = [[self readValueForKey:@"colorMode" default:@0 expectedClass:[NSNumber class]] integerValue];
        CGFloat opacity = [[self readValueForKey:@"opacity" default:@1.0f expectedClass:[NSNumber class]] floatValue];

        // v2.0.66.164: 颜色未变(缓存复用 = 同一对象)不重写视图; previewBadge 的层属性写入包
        //   CATransaction 禁隐式动画(独立 CAShapeLayer 否则每次写都起 0.25s 动画)。
        if (self.mkAppliedColor != col) {
            self.mkAppliedColor = col;
            self.previewIndicator.backgroundColor = col;
            self.previewIcon.backgroundColor = col;
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            self.previewBadge.strokeColor = col.CGColor;
            [CATransaction commit];
        }
        // 透明度未变不写(免无谓重绘)
        if (fabs(self.previewIndicator.alpha - opacity) > 0.0005f) self.previewIndicator.alpha = opacity;
        if (fabs(self.previewBadge.opacity - opacity) > 0.0005f) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            self.previewBadge.opacity = opacity;
            [CATransaction commit];
        }

        // 强调色联动：开关/滑块跟随指示器颜色。v2.0.66.164: 颜色未变不赋值 —— tintColor 写入
        //   会触发整棵视图树 tint 传播, 原来拖任意滑块每 tick 都白跑一次。
        if ([self.view respondsToSelector:@selector(setTintColor:)] && ![self.view.tintColor isEqual:col]) {
            self.view.tintColor = col;
        }

        // v2.0.66.164: 标题/副标题按输入指纹(模式/分区/角点等)缓存, 未变不再每 tick 重写 UILabel.text。
        NSInteger locMode = MKEffectiveMode(); // v2.0.66.122: 非混搭读主模式, 混搭读主屏子键
        if (locMode == 1) {
            NSInteger corner = [[self readValueForKey:@"badgeCorner" default:@0 expectedClass:[NSNumber class]] integerValue];
            NSString *capKey = [NSString stringWithFormat:@"1|%ld|%ld", (long)mode, (long)corner];
            if (![self.mkCaptionKey isEqualToString:capKey]) {
                self.mkCaptionKey = capKey;
                NSArray *names = @[@"左上", @"右上", @"左下", @"右下"];
                NSString *cn = (corner >= 0 && corner < 4) ? names[corner] : names[0];
                self.previewTitle.text   = @"实时预览 · 角标模式";
                self.previewCaption.text = (mode == 1)
                    ? [NSString stringWithFormat:@"%@角 · 主色调近似", cn]
                    : [NSString stringWithFormat:@"%@角 · 名称保留", cn];
            }
        } else if (locMode == 4) {
            BOOL left = [[self readValueForKey:@"sidePosition" default:@0 expectedClass:[NSNumber class]] boolValue];
            NSString *capKey = [NSString stringWithFormat:@"4|%d", left ? 1 : 0];
            if (![self.mkCaptionKey isEqualToString:capKey]) {
                self.mkCaptionKey = capKey;
                self.previewTitle.text   = @"实时预览 · 侧边竖条";
                self.previewCaption.text = [NSString stringWithFormat:@"%@侧 · 名称保留", left ? @"左" : @"右"];
            }
        } else {
            NSString *capKey = [NSString stringWithFormat:@"%ld|%ld", (long)locMode, (long)mode];
            if (![self.mkCaptionKey isEqualToString:capKey]) {
                self.mkCaptionKey = capKey;
                if (mode == 1) {
                    self.previewTitle.text   = @"实时预览 · 主色调";
                    self.previewCaption.text = @"主色调模式下为近似预览";
                } else {
                    self.previewTitle.text   = @"实时预览";
                    self.previewCaption.text = @"当前配置随设置变化";
                }
            }
        }

        // v2.0.66.164: 重活(可见行扫描/卡片几何)节流到 ~16ms —— 拖滑块时不必每 tick 重排；
        //   预览指示器几何(dotSize/barWidth/badge* 全部随滑块变)仍每 tick 重算。
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - self.mkLastChromeTS >= 0.016) {
            self.mkLastChromeTS = now;
            [self layoutHeroChrome];
        }
        [self updateIndicatorFrame];
    } @catch (NSException *e) {}
}

// 防御式取表视图：PSListController 在 iOS 各版本上暴露的属性名不同
// （有的叫 table，有的叫 tableView），用 respondsToSelector + performSelector 兜底，
// 避免“未声明选择器”导致的编译失败或运行崩溃
- (UITableView *)mk_table {
    @try {
        if ([self respondsToSelector:@selector(table)]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            id t = [self performSelector:@selector(table)];
#pragma clang diagnostic pop
            if ([t isKindOfClass:[UITableView class]]) return t;
        }
        if ([self respondsToSelector:@selector(tableView)]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            id t = [self performSelector:@selector(tableView)];
#pragma clang diagnostic pop
            if ([t isKindOfClass:[UITableView class]]) return t;
        }
    } @catch (NSException *e) {}
    return nil;
}

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];
    @try {
        UITableView *t = [self mk_table];
        if (t) {
            // v2.0.66.144: 澎湃 OS 风格 —— 纯色浅灰页面底(深色模式纯黑), 不再用毛玻璃。
            t.backgroundColor = MKHyperPageColor();
            t.backgroundView = nil;
            self.view.backgroundColor = MKHyperPageColor();
            // 隐藏系统分隔线，改用悬浮卡片
            t.separatorStyle = UITableViewCellSeparatorStyleNone;
            t.separatorColor  = [UIColor clearColor];
        }

        [self ensureHero];
        if (self.heroView && t) {
            t.tableHeaderView = self.heroView;
            [self refreshHero];
        }
    } @catch (NSException *e) {}
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    @try {
        if (self.heroView) {
            // reload 可能丢弃 tableHeaderView，这里重新挂接
            UITableView *t = [self mk_table];
            if (t) t.tableHeaderView = self.heroView;
            [self refreshHero];

            if (!self.heroAnimated) {
                self.heroAnimated = YES;
                self.heroView.alpha = 0.0f;
                self.heroView.transform = CGAffineTransformMakeTranslation(0, 10);
                [UIView animateWithDuration:0.5
                                      delay:0
                     usingSpringWithDamping:0.82
                      initialSpringVelocity:0.6
                                    options:UIViewAnimationOptionCurveEaseOut
                                 animations:^{
                                     self.heroView.alpha = 1.0f;
                                     self.heroView.transform = CGAffineTransformIdentity;
                                 } completion:nil];
            }
        }
    } @catch (NSException *e) {}
}

// 旋转/尺寸变化时重排头图
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    @try { if (self.heroView) [self layoutHero]; } @catch (NSException *e) {}
    @try { [self mk_realignSliderRows]; } @catch (NSException *e) {}
}

// v2.0.66.153: 表格真实布局完成后, 从可见原生行重新量基准, 再把可见滑块行按基准重排。
//   解决两件事: ① willDisplay 时量到的是未布局坐标; ② 滑块行在基准测到之前就已上屏(首屏上方的滑块),
//   之后不会再被重排 → 永远停在兜底坐标。这里每次 layout 都收敛一次(只遍历可见行, 开销可忽略)。
- (void)mk_realignSliderRows {
    UITableView *tv = [self mk_table];
    if (![tv isKindOfClass:[UITableView class]]) return;
    NSArray *cells = tv.visibleCells;
    for (UITableViewCell *c in cells) {
        BOOL isSlider = NO;
        for (UIView *sub in c.contentView.subviews) { if (sub.tag == 8614) { isSlider = YES; break; } }
        if (isSlider || !c.imageView.image || c.textLabel.text.length == 0) continue;
        if ([NSStringFromClass([c class]) containsString:@"Group"]) continue;
        CGRect ixf = c.imageView.frame;
        if (ixf.size.width > 1.0f) sRefRowIconX = ixf.origin.x;
        CGFloat txl = c.textLabel.frame.origin.x;
        if (txl > 1.0f) sRefRowTextX = txl;
        break;   // 一行足够当基准
    }
    for (UITableViewCell *c in cells) {
        UISlider *sl = nil; UILabel *v = nil, *t = nil;
        for (UIView *sub in c.contentView.subviews) {
            if (sub.tag == 8614 && [sub isKindOfClass:[UISlider class]]) sl = (UISlider *)sub;
            else if (sub.tag == 8611 && [sub isKindOfClass:[UILabel class]]) v = (UILabel *)sub;
            else if (sub.tag == 8613 && [sub isKindOfClass:[UILabel class]]) t = (UILabel *)sub;
        }
        if (sl) MKApplyBigSliderFrames(c, sl, v, t);
    }
}

#pragma mark - 按 locationMode 置灰无关控件 (v2.0.66.86)

// 当前显示位置模式下，哪些偏好项是【无作用】的 → 置灰 + 禁交互。
//   locationMode: 0 = 替换名称(MKLocationReplace)  1 = 角标(MKLocationBadge)  3 = 混搭  4 = 侧边竖条
//   (2 = 原底沿下划线, v2.0.66.137 移除, 由 MKMigrateLegacyModes 迁移为 1)
//
// 角标模式无关项:
//   shape/dotSize/barWidth/barHeight —— 角标只画弧线, 形状与点/横条尺寸全不读取。
//   folderIndicators                —— 角标模式下文件夹指示器【强制生效】, 开关已被 Tweak 侧忽略。
// 替换名称模式无关项:
//   badgeCorner/badgeThickness/badgeInset/badgeArcLength —— 角标专属几何参数。
//
// ⚠️ 不置灰 enabled/colorMode/color/customColor/opacity/locationMode/locationModeHome/locationModeDock/locationModeFolder: 各模式共用。
static BOOL MKKeyDisabledForMode(NSString *key, NSInteger mode) {
    if (!key.length) return NO;
    if (mode == 1) { // 角标模式
        static NSSet *badgeOff = nil;
        if (!badgeOff) badgeOff = [NSSet setWithArray:@[ @"shape", @"dotSize", @"barWidth",
                                                        @"barHeight",
                                                        @"folderIndicators",
                                                        @"sidePosition", @"sideLengthRatio",
                                                        @"sideThickness", @"sideGap" ]];
        return [badgeOff containsObject:key];
    }
    // v2.0.66.133: 侧边竖条(4) —— 专属参数是 side*; 与角标/替换的专属参数全用不到。
    //   同样不藏名 → 与角标共用「shape/dotSize/.../folderIndicators 置灰」名单。
    if (mode == 4) {
        static NSSet *sideOff = nil;
        if (!sideOff) sideOff = [NSSet setWithArray:@[ @"badgeCorner", @"badgeThickness",
                                                       @"badgeInset", @"badgeArcLength",
                                                       @"shape", @"dotSize", @"barWidth",
                                                       @"barHeight",
                                                       @"folderIndicators" ]];
        return [sideOff containsObject:key];
    }
    // 默认 = 替换名称(0): 角标 + 侧边专属参数全置灰。
    static NSSet *replaceOff = nil;
    if (!replaceOff) replaceOff = [NSSet setWithArray:@[ @"badgeCorner", @"badgeThickness",
                                                         @"badgeInset", @"badgeArcLength",
                                                         @"sidePosition", @"sideLengthRatio",
                                                         @"sideThickness", @"sideGap" ]];
    return [replaceOff containsObject:key];
}

// v2.0.66.121: 混搭模式 —— 置灰按【三个分区模式的并集】判定: 某控件仅当它在「所有」当前生效的
//   分区模式下都无作用时才置灰(否则只要有一个分区用到它就该亮)。例: shape(替换专属) 仅当没有任何
//   分区为替换模式时才灰; badgeCorner(角标专属) 仅当没有任何分区为角标模式时才灰; 三模式共用项
//   (enabled/color/opacity/三分区模式键) 因各模式下 MKKeyDisabledForMode 均返 NO → 永不灰。
static NSInteger MKReadIntPref(NSString *key) {
    CFPropertyListRef v = CFPreferencesCopyAppValue(
        (__bridge CFStringRef)key,
        (__bridge CFStringRef)kPrefsDomain);
    if (v) {
        id obj = (__bridge_transfer id)v;
        if ([obj isKindOfClass:[NSNumber class]]) return [obj integerValue];
    }
    return 0;
}
// v2.0.66.137: 底沿下划线(2)已移除 —— 把旧配置里的 2 一次性改写为 1(角标, 同为名称保留类),
//   与 Tweak 侧 MKConfig 的读取迁移同口径。写回后广播 reload, 让 SpringBoard 立即同步。
static void MKMigrateLegacyModes(void) {
    BOOL changed = NO;
    for (NSString *k in @[ @"locationMode", @"locationModeHome", @"locationModeDock", @"locationModeFolder" ]) {
        CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)k, (__bridge CFStringRef)kPrefsDomain);
        if (!v) continue;
        id obj = (__bridge_transfer id)v;
        if ([obj isKindOfClass:[NSNumber class]] && [obj integerValue] == 2) {
            CFPreferencesSetValue((__bridge CFStringRef)k, (__bridge CFPropertyListRef)@1,
                                  (__bridge CFStringRef)kPrefsDomain,
                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
            changed = YES;
        }
    }
    if (changed) {
        CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsDomain);
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)kReloadNotification, NULL, NULL, TRUE);
    }
}
// v2.0.66.122: 预览/读取用的「当前生效主模式」。非混搭 → 主模式; 混搭 → 主屏子键(预览单图标反映主屏)。
static NSInteger MKEffectiveMode(void) {
    NSInteger master = MKReadIntPref(@"locationMode");
    if (master != 3) return master;
    return MKReadIntPref(@"locationModeHome");
}
static BOOL MKKeyDisabledForAnyMode(NSString *key) {
    if (!key.length) return NO;
    // v2.0.66.122: 非混搭 → 按主模式单键判定; 混搭 → 三分区并集(与前版一致)。
    NSInteger master = MKReadIntPref(@"locationMode");
    if (master != 3) return MKKeyDisabledForMode(key, master);
    NSInteger home   = MKReadIntPref(@"locationModeHome");
    NSInteger dock   = MKReadIntPref(@"locationModeDock");
    NSInteger folder = MKReadIntPref(@"locationModeFolder");
    return MKKeyDisabledForMode(key, home)
        && MKKeyDisabledForMode(key, dock)
        && MKKeyDisabledForMode(key, folder);
}

// ── v2.0.66.135 方案A: 模式专属参数组动态显示 ──────────────────────────
//  group cell 的 label(与 Root.plist 逐字一致) → 专属模式值。
//  0=替换名称 / 1=角标 / 4=侧边竖条。
//  v2.0.66.137: 替换专属原「形状/圆点大小/横条尺寸/文件夹图标」4 组合并为一组「替换名称设置」。
static NSInteger MKModeForGroupLabel(NSString *label) {
    if (!label.length) return -1;
    if ([label isEqualToString:@"替换名称设置"]) return 0;
    if ([label isEqualToString:@"角标设置"]) return 1;
    if ([label isEqualToString:@"侧边竖条设置"]) return 4;
    return -1;   // 非模式专属组(通用/颜色/位置模式等), 恒显示
}

// 某模式的专属组当前是否该显示。非混搭 → 主模式匹配; 混搭 → 三分区并集(任一分区用到即显示),
//  与 MKKeyDisabledForAnyMode 的并集哲学一致(否则混搭下角标分区的参数全被隐藏, 用户调不了)。
static BOOL MKModeGroupVisible(NSInteger groupMode) {
    if (groupMode < 0) return YES;
    NSInteger master = MKReadIntPref(@"locationMode");
    if (master != 3) return (master == groupMode);
    NSInteger home   = MKReadIntPref(@"locationModeHome");
    NSInteger dock   = MKReadIntPref(@"locationModeDock");
    NSInteger folder = MKReadIntPref(@"locationModeFolder");
    return (home == groupMode || dock == groupMode || folder == groupMode);
}

// 过滤出新的数组: ①模式专属组(组头+其下所有行)按当前模式显隐; ②非混搭时移除三分区子选择器。
//  ⚠️ 直接重建数组(不用逐个删行的私有方法), 避免与 reloadSpecifiers 的整表重载时序打架(.122/.124 铁律)。
//  ⚠️ 不改入参、返回新数组 —— loadSpecifiersFromPlistName 的返回类型不保证可变。
static NSMutableArray *MKFilterSpecifiersForMode(NSArray *specs) {
    if (!specs) return [NSMutableArray array];
    BOOL masterMixed = (MKReadIntPref(@"locationMode") == 3);
    BOOL shapeBar = (MKReadIntPref(@"shape") == 1);   // v2.0.66.137: 圆点只显示直径, 横条只显示宽/高
    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:[specs count]];
    BOOL inModeGroup = NO;      // 当前行是否落在某个「模式专属组」内
    BOOL groupVisible = YES;    // 该组当前是否该显示
    for (id obj in specs) {
        if (![obj isKindOfClass:[PSSpecifier class]]) { [kept addObject:obj]; continue; }
        PSSpecifier *spec = (PSSpecifier *)obj;
        NSString *cell = [spec propertyForKey:@"cell"] ?: @"";
        if ([cell isEqualToString:@"PSGroupCell"]) {
            // 新组开始 —— 判定该组是否模式专属、是否显示
            NSInteger gm = MKModeForGroupLabel([spec propertyForKey:@"label"]);
            inModeGroup = (gm >= 0);
            groupVisible = MKModeGroupVisible(gm);
            if (!groupVisible) continue;   // 整组隐藏: 组头不要
            [kept addObject:obj];
            continue;
        }
        // 普通行: 落在隐藏的模式专属组内 → 丢弃
        if (inModeGroup && !groupVisible) continue;
        // 三分区子选择器: 非混搭时隐藏(沿用 .124 口径, 现与模式组过滤合并到一处)
        NSString *k = [spec propertyForKey:@"key"];
        if (!masterMixed && k && ([k isEqualToString:@"locationModeHome"]
                               || [k isEqualToString:@"locationModeDock"]
                               || [k isEqualToString:@"locationModeFolder"])) {
            continue;
        }
        if (k && ((shapeBar && [k isEqualToString:@"dotSize"])
               || (!shapeBar && ([k isEqualToString:@"barWidth"] || [k isEqualToString:@"barHeight"])))) {
            continue;
        }
        [kept addObject:obj];
    }
    return kept;
}

// 对一个 cell 施加/解除「灰化」。
// ⚠️ 只设 cell.userInteractionEnabled = NO 【不够】: PSSwitchTableCell 的 UISwitch、
//    PSSegmentTableCell 的 UISegmentedControl、PSSliderTableCell 的 UISlider 都挂在
//    accessoryView / contentView 上, 各自独立接收 touch。必须同时把 -control 置 enabled=NO。
#pragma mark - 澎湃 OS 风格 (v2.0.66.144)

// 页面底色: 浅色 #F7F7F7 / 深色纯黑; 卡片: 浅色白 / 深色 #1C1C1E。
static UIColor *MKHyperPageColor(void) {
    if (@available(iOS 13.0, *)) {
        return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
            return tc.userInterfaceStyle == UIUserInterfaceStyleDark
                ? [UIColor blackColor] : [UIColor colorWithRed:0.969f green:0.969f blue:0.969f alpha:1.0f];
        }];
    }
    return [UIColor colorWithRed:0.969f green:0.969f blue:0.969f alpha:1.0f];
}
static UIColor *MKHyperCardColor(void) {
    if (@available(iOS 13.0, *)) {
        return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
            return tc.userInterfaceStyle == UIUserInterfaceStyleDark
                ? [UIColor colorWithRed:0.110f green:0.110f blue:0.118f alpha:1.0f] : [UIColor whiteColor];
        }];
    }
    return [UIColor whiteColor];
}
static UIColor *MKRGB(uint32_t hex) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0f green:((hex >> 8) & 0xFF) / 255.0f
                            blue:(hex & 0xFF) / 255.0f alpha:1.0f];
}
// 每个设置项的图标: 彩色圆角方块 + 白色 SF Symbol(澎湃 OS 设置页同款)。按 key(按钮行按标题)取。
static UIImage *MKRowIcon(NSString *key, NSString *label) {
    static NSMutableDictionary *cache = nil;
    if (!cache) cache = [NSMutableDictionary dictionary];
    NSString *ck = key.length ? key : (label ?: @"");
    if (!ck.length) return nil;
    UIImage *hit = cache[ck];
    if (hit) return hit;
    static NSDictionary *map = nil;
    if (!map) map = @{
        @"enabled":            @[@"power",                          @(0x34C759)],
        @"locationMode":       @[@"square.grid.2x2.fill",           @(0x3482FF)],
        @"locationModeHome":   @[@"house.fill",                     @(0x3482FF)],
        @"locationModeDock":   @[@"dock.rectangle",                 @(0x5E5CE6)],
        @"locationModeFolder": @[@"folder.fill",                    @(0x1FB6D9)],
        @"shape":              @[@"circle.square",                  @(0xAF52DE)],
        @"dotSize":            @[@"circle.fill",                    @(0xFF9500)],
        @"barWidth":           @[@"arrow.left.and.right",           @(0xFF9500)],
        @"barHeight":          @[@"arrow.up.and.down",              @(0xFF9500)],
        @"folderIndicators":   @[@"folder.badge.plus",              @(0x1FB6D9)],
        @"badgeCorner":        @[@"arrow.up.right.square",          @(0xFF4F8B)],
        @"badgeThickness":     @[@"lineweight",                     @(0xFF4F8B)],
        @"badgeArcLength":     @[@"ruler",                          @(0xFF4F8B)],
        @"badgeInset":         @[@"arrow.up.left.and.arrow.down.right", @(0xFF4F8B)],
        @"sidePosition":       @[@"sidebar.left",                   @(0x5E5CE6)],
        @"sideLengthRatio":    @[@"ruler",                          @(0x5E5CE6)],
        @"sideThickness":      @[@"lineweight",                     @(0x5E5CE6)],
        @"sideGap":            @[@"arrow.left.and.right",           @(0x5E5CE6)],
        @"colorMode":          @[@"paintpalette.fill",              @(0xFF3B30)],
        @"color":              @[@"paintbrush.fill",                @(0xFF3B30)],
        @"customColor":        @[@"eyedropper",                     @(0xFF3B30)],
        @"opacity":            @[@"circle.lefthalf.filled",         @(0x8E8E93)],
        @"恢复默认设置":         @[@"arrow.counterclockwise",         @(0xFF9500)],
        @"注销 SpringBoard":    @[@"arrow.clockwise.circle.fill",    @(0xFF3B30)],
    };
    NSArray *e = map[ck];
    if (!e) return nil;
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:15.0f weight:UIImageSymbolWeightSemibold];
        UIImage *glyph = [UIImage systemImageNamed:e[0] withConfiguration:cfg]
                      ?: [UIImage systemImageNamed:@"circle.fill" withConfiguration:cfg];
        UIColor *bgc = MKRGB((uint32_t)[e[1] unsignedIntValue]);
        CGSize sz = CGSizeMake(30.0f, 30.0f);
        UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:sz];
        UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [bgc setFill];
            [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, sz.width, sz.height) cornerRadius:9.0f] fill];
            UIImage *w = [glyph imageWithTintColor:[UIColor whiteColor] renderingMode:UIImageRenderingModeAlwaysOriginal];
            CGSize g = w.size;
            [w drawInRect:CGRectMake((sz.width - g.width) / 2.0f, (sz.height - g.height) / 2.0f, g.width, g.height)];
        }];
        img = [img imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
        if (img) cache[ck] = img;
        return img;
    }
    return nil;
}

static void MKApplyDimmed(UITableViewCell *cell, BOOL dimmed) {
    if (!cell) return;
    cell.userInteractionEnabled = !dimmed;
    cell.selectionStyle = dimmed ? UITableViewCellSelectionStyleNone
                                 : UITableViewCellSelectionStyleDefault;
    if (@available(iOS 13.0, *)) {
        cell.textLabel.textColor       = dimmed ? [UIColor tertiaryLabelColor]
                                                : [UIColor labelColor];
        cell.detailTextLabel.textColor = dimmed ? [UIColor quaternaryLabelColor]
                                                : [UIColor secondaryLabelColor];
    } else {
        cell.textLabel.textColor       = dimmed ? [UIColor lightGrayColor] : [UIColor blackColor];
        cell.detailTextLabel.textColor = dimmed ? [UIColor lightGrayColor] : [UIColor darkGrayColor];
    }
    // PSControlTableCell 家族: -control 返回真实控件
    if ([cell respondsToSelector:@selector(control)]) {
        id ctl = [(NSObject *)cell control];
        if ([ctl isKindOfClass:[UIControl class]]) {
            UIControl *c = (UIControl *)ctl;
            c.enabled = !dimmed;
            c.alpha   = dimmed ? 0.40f : 1.0f;
        }
    }
    // 兜底: 某些 cell 把控件放 accessoryView 而未实现 -control
    if ([cell.accessoryView isKindOfClass:[UIControl class]]) {
        UIControl *a = (UIControl *)cell.accessoryView;
        a.enabled = !dimmed;
        a.alpha   = dimmed ? 0.40f : 1.0f;
    }
}

// v2.0.66.119: 大号滑块卡片 —— 把 PSSliderCell 重排成「标题左 / 数值右 / 通栏滑块」卡片。
//   动机: 原来 10 个滑块外观完全一致, 用户看不出哪条调哪个参数(尤其下划线三条
//   宽度/粗细/距离)。分行布局 + 常显数值后, 每条滑块自解释。
// ⚠️ v2.0.66.119 起改为【自建 UISlider】: 原生滑块藏死不再复用(见函数内注释),
//    持久化仍走 PSSliderCell 原生链路(拖动值转发回去触发它自己的 value-changed)。
static NSString *MKSliderDisplayValue(PSSpecifier *spec, id current) {
    CGFloat v = [current respondsToSelector:@selector(floatValue)] ? [current floatValue] : 0.0f;
    NSString *k = [spec propertyForKey:@"key"] ?: @"";
    // 比例类参数(%) 显示百分号; 其余显示 pt, 去掉无意义的 .0
    if ([k hasSuffix:@"Ratio"] || [k hasSuffix:@"Length"]) {
        return [NSString stringWithFormat:@"%.0f%%", v];
    }
    if (fabs(v - (long)v) < 0.005f) return [NSString stringWithFormat:@"%ld", (long)v];
    return [NSString stringWithFormat:@"%.1f", v];
}

// v2.0.66.119: 自建滑块拖动 —— 数值 label 同步 + 转发给 PSSliderCell 的原生滑块。
// ⚠️ 写入绝不自己做: 把值塞回原生滑块再 sendActions, 由 PSSliderCell 自己的
//    value-changed 链路完成「写偏好 + 发 Darwin 通知 + 头图实时预览」, 行为零差异。
- (void)mk_ownSliderChanged:(UISlider *)sender {
    @try {
        UITableViewCell *cell = nil;
        UIView *v = sender;
        while (v && !cell) {
            if ([v isKindOfClass:[UITableViewCell class]]) cell = (UITableViewCell *)v;
            v = v.superview;
        }
        if (!cell) return;
        // 1) 取 specifier(转发原生滑块与兜底直写都要用到)
        PSSpecifier *spec = nil;
        if ([cell respondsToSelector:@selector(specifier)]) {
            id s = [(NSObject *)cell specifier];
            if ([s isKindOfClass:[PSSpecifier class]]) spec = (PSSpecifier *)s;
        }
        // 2) 转发给原生滑块(它在 PSSliderCell 里挂着真正的持久化 target)
        UISlider *orig = nil;
        @try {
            if ([cell respondsToSelector:@selector(control)]) {
                id c = [(NSObject *)cell control];
                if ([c isKindOfClass:[UISlider class]]) orig = (UISlider *)c;
            }
        } @catch (NSException *e) {}
        if (orig && orig != sender) {
            orig.value = sender.value;
            [orig sendActionsForControlEvents:UIControlEventValueChanged];
            // 若 PSSliderCell 在自己的处理器里做了分段吸附, 把吸附结果回贴到自建滑块
            if (fabs(orig.value - sender.value) > 0.0001f) sender.value = orig.value;
        } else if (spec) {
            // v2.0.66.165 (S3): 原生滑块拿不到时不再静默丢值 —— 旧逻辑这一支直接跳过: 自建滑块能拖、
            //   右上角数字会变, 但偏好从未写入(Darwin 通知也没发) → 头图/桌面预览不动、退出重进回弹,
            //   且无日志无崩溃。现直接走控制器自己的写值链路(写偏好 + 广播 + 头图刷新), 与原生链路等价。
            [self setPreferenceValue:@(sender.value) specifier:spec];
        }
        // 3) 同步右上角数值
        for (UIView *sub in [cell.contentView subviews]) {
            if (sub.tag == 8611 && [sub isKindOfClass:[UILabel class]]) {
                ((UILabel *)sub).text = MKSliderDisplayValue(spec, @(sender.value));
            }
        }
    } @catch (NSException *e) {}
}

#pragma mark - 卡片（同 section 多行共用一张卡片）

// v2.0.66.118: 按【cell 实际高度】摆放四件套(标题/数值/滑块) —— 绝不写死 y=44。
// 🔴 .116 把滑块写死在 y=44: 一旦行高没真的抬到 78(PSListController 无视 rowHeight),
//    滑块整条落在 contentView 之外被裁掉 = 「滑块不见了」。这里按 H 自适应:
//      H >= 66 → 两行卡片(标题/数值在上, 通栏滑块在下)
//      H <  66 → 退化成单行紧凑(标题左/滑块中/数值右), 宁可小也绝不出界。
// 🔴 标题必须用【自建 label】: .116 实机截图证实 PSSliderCell 的标题跟滑块同住
//    accessoryView 容器, 摘走滑块 + accessoryView=nil 时标题被一起扔掉 → 只剩数值。
//    cell.textLabel 里根本没有字, 不能指望它。
static void MKApplyBigSliderFrames(UITableViewCell *cell, UISlider *slider, UILabel *val, UILabel *title) {
    if (!cell || !slider) return;
    CGFloat W = cell.contentView.bounds.size.width;
    CGFloat H = cell.contentView.bounds.size.height;
    if (W <= 0.0f) W = 320.0f;
    if (H <= 0.0f) H = 44.0f;
    // v2.0.66.144: 行图标(tag 8615)在左, 标题右移让位。
    UIView *icon = nil;
    for (UIView *v in cell.contentView.subviews) { if (v.tag == 8615) { icon = v; break; } }
    // v2.0.66.152: 坐标取【原生行实测基准】, 不再写死 16/58 —— 否则文字左缘比原生行差 3~5pt。
    //   未测到基准(首帧/异常)时按旧口径退回: 图标 16、标题 = 图标 + 42。
    CGFloat ix = MKRefIconX();
    CGFloat tx = icon ? (MKRefTextX() > 1.0f ? MKRefTextX() : (ix + 42.0f)) : 16.0f;
    if (H >= 66.0f) {
        if (icon) icon.frame = CGRectMake(ix, 7.0f, 30.0f, 30.0f);
        if (title) title.frame = CGRectMake(tx, 10.0f, W * 0.58f - (tx - 16.0f), 24.0f);
        if (val)   val.frame   = CGRectMake(W * 0.62f, 12.0f, W * 0.38f - 16.0f, 20.0f);
        slider.frame = CGRectMake(16.0f, H - 34.0f, W - 32.0f, 28.0f);
    } else {
        if (icon) icon.frame = CGRectMake(ix, (H - 30.0f) / 2.0f, 30.0f, 30.0f);
        if (title) title.frame = CGRectMake(tx, (H - 22.0f) / 2.0f, W * 0.30f, 22.0f);
        slider.frame = CGRectMake(W * 0.36f, (H - 28.0f) / 2.0f, W * 0.38f, 28.0f);
        if (val)   val.frame   = CGRectMake(W * 0.76f, (H - 20.0f) / 2.0f, W * 0.24f - 16.0f, 20.0f);
    }
}

// 把一个 PSSliderCell 改造成大号两行卡片布局。返回 NO 表示不是滑块行, 调用方走原逻辑。
// owner = 本控制器(static 函数里没有 self, target 要靠它传进来)。
static BOOL MKLayoutBigSliderCell(id owner, UITableViewCell *cell, PSSpecifier *spec) {
    NSString *cellCls = [spec propertyForKey:@"cell"] ?: @"";
    if ([cellCls rangeOfString:@"Slider"].location == NSNotFound) return NO;
    if (![cell respondsToSelector:@selector(control)]) return NO;

    UISlider *slider = nil;
    @try {
        id c = [(NSObject *)cell control];
        if ([c isKindOfClass:[UISlider class]]) slider = (UISlider *)c;
    } @catch (NSException *e) {}
    if (!slider) return NO;

    // 行高由 -tableView:heightForRowAtIndexPath: 抬到 78(见文件上方)。
    // ⚠️ UITableViewCell 没有 .height 属性(误用会编译失败), 高度只能在 tableView 侧决定。
    // 🔴 v2.0.66.118: 标题一律【自建 label】, 不用 cell.textLabel ——
    //    PSSliderCell 的标题与滑块同住 accessoryView 容器, 摘滑块时标题已被一起扔掉
    //    (实机截图: 行里只剩数值)。自带的 textLabel 若有内容反而会造成重复, 藏掉。
    cell.textLabel.hidden = YES;
    cell.textLabel.text   = nil;
    cell.textLabel.numberOfLines = 1;

    // 自建标题：左上，与原生行标题同口径（v2.0.66.151: 17pt Regular）。
    //   .144 这里写的是 16pt Medium 并注释「与普通行标题一致」—— 实则 Medium ≠ Regular、
    //   16 ≠ 17，10 个滑块行比别的行明显偏粗偏小。换实心白卡后对比更强，肉眼一眼看出不统一。
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectZero];
    title.tag = 8613;
    title.font = [UIFont systemFontOfSize:17.0f weight:UIFontWeightRegular];
    title.textColor = [UIColor labelColor];
    title.backgroundColor = [UIColor clearColor];
    title.numberOfLines = 1;
    title.text = [spec propertyForKey:@"label"] ?: @"";
    [cell.contentView addSubview:title];
    title.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleBottomMargin;

    // 数值：右上, 15pt 等宽数字, 次级色。值直接取滑块当前位置 —— 与拖动天然同步,
    // 无需另挂 KVO/target(避免与 PSSliderCell 自身的 value-changed 链路打架)。
    UILabel *val = [[UILabel alloc] initWithFrame:CGRectZero];
    val.tag = 8611;
    val.font = [UIFont monospacedDigitSystemFontOfSize:15.0f weight:UIFontWeightRegular];
    val.textColor = [UIColor secondaryLabelColor];
    val.textAlignment = NSTextAlignmentRight;
    val.backgroundColor = [UIColor clearColor];
    val.text = MKSliderDisplayValue(spec, @(slider.value));
    [cell.contentView addSubview:val];
    val.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleBottomMargin;

    // 🔴 v2.0.66.119: 滑块一律【自建 UISlider】, 不再复用 PSSliderCell 的原生滑块。
    //    .118 实机: 即便把原生滑块摘进 contentView 摆好, 它随后仍被 PSSliderCell 自己的
    //    布局/容器接管(摘走或藏掉) → 行里只剩标题+数值。自建的它动不了。
    //    拖动经 mk_ownSliderChanged: 转发给原生滑块 → 持久化/通知/头图预览零差异。
    UISlider *mine = [[UISlider alloc] initWithFrame:CGRectZero];
    mine.tag = 8614;
    mine.minimumValue = slider.minimumValue;
    mine.maximumValue = slider.maximumValue;
    mine.value        = slider.value;
    mine.continuous   = slider.continuous;
    [mine addTarget:owner action:@selector(mk_ownSliderChanged:)
   forControlEvents:UIControlEventValueChanged];
    mine.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    [cell.contentView addSubview:mine];

    // 原生滑块: 摘下来并藏死, 防止它的布局把它递回来造成重复
    [slider removeFromSuperview];
    slider.hidden = YES;
    cell.accessoryView = nil;

    // 已填充轨道用 tintColor, 未填充轨道淡灰; 保留系统默认大圆钮
    mine.minimumTrackTintColor = [UIColor systemBlueColor];
    mine.maximumTrackTintColor = [[UIColor systemFillColor] colorWithAlphaComponent:0.35f];

    // ⚠️ 坐标一律走自适应函数, 不写死 —— 行高没抬起来时退化为单行, 滑块绝不越界。
    MKApplyBigSliderFrames(cell, mine, val, title);

    return YES;
}

- (void)tableView:(UITableView *)tableView
  willDisplayCell:(UITableViewCell *)cell
forRowAtIndexPath:(NSIndexPath *)indexPath {
    // ⚠️ 关键修复 v1.6.15：iOS 16 的 PSListController 很可能【未实现】
    //   tableView:willDisplayCell:forRowAtIndexPath:，无条件 [super ...] 会抛
    //   unrecognized selector → 整个设置 App 闪退（进本页即崩，其他页正常）。
    //   仅当父类确实实现该方法时才调 super；同时整段 @try 兜底，绝不外抛异常。
    if ([[self superclass] instancesRespondToSelector:_cmd]) {
        @try {
            [super tableView:tableView willDisplayCell:cell forRowAtIndexPath:indexPath];
        } @catch (NSException *e) {}
    }
    @try {
        cell.backgroundColor = [UIColor clearColor];

        // 同 section 里一共有几行数据（PSGroupCell 是 header/footer，不占 row）
        NSInteger rows = [tableView numberOfRowsInSection:indexPath.section];
        BOOL isFirst = (indexPath.row == 0);
        BOOL isLast  = (indexPath.row == rows - 1);

        // 分组卡片（v2.0.66.144 起：澎湃 OS 风格实心卡片，无阴影，大连续圆角；
        // 原「半透明玻璃 + 柔和阴影」已废弃）
        UIView *bg = [[UIView alloc] init];
        UIView *card = bg;
        card.backgroundColor = [MKHyperCardColor() colorWithAlphaComponent:kCardAlpha];

        // 按 section 内位置决定圆角：首行只圆上角，末行只圆下角，中间行不圆角，
        // 这样多行分组的子设置拼成【同一张连续卡片】（整体性）。单行 group 则四角都圆。
        // ⚠️ 旧代码此处有 `if (corners == 0) corners = UIRectCornerAllCorners;`
        // 会把中间行也全圆角 → 中间行变成独立小卡片（如「文件夹图标」分组的中间分段控件），
        // 与上下行断开、失去整体性。中间行 corners 必须保持 0（不圆角、与相邻行拼合）。
        UIRectCorner corners = 0;
        if (rows == 1 || isFirst) {
            corners |= UIRectCornerTopLeft | UIRectCornerTopRight;
        }
        if (rows == 1 || isLast) {
            corners |= UIRectCornerBottomLeft | UIRectCornerBottomRight;
        }

        if (@available(iOS 11.0, *)) {
            card.layer.maskedCorners = (CACornerMask)corners;
            card.layer.cornerRadius = kCardRadius;
        } else {
            card.layer.cornerRadius = kCardRadius;
        }
        if (@available(iOS 13.0, *)) card.layer.cornerCurve = kCACornerCurveContinuous;

        // v2.0.66.125: 移除卡片内部分隔黑线 —— 原 .117 给非末行加的 sep(tag 8612) 在半透明
        //   卡片 + 模糊暗背景上被看成一条黑线, 且只画在非末行(分组标题下 + 同组倒数第二行),
        //   导致「部分设置项底部有黑线」。该段已整段删除: 卡片改为无缝拼合, 仅靠圆角拼出分组整体性
        //   (v2.0.66.144 起卡片为实心白卡, 分隔线一并不再绘制)。
        cell.backgroundView = bg;

        // label 背景透明，文字才浮在卡片上
        cell.textLabel.backgroundColor       = [UIColor clearColor];
        cell.detailTextLabel.backgroundColor = [UIColor clearColor];

        // v2.0.66.86: 按当前「显示位置」模式置灰无关控件, 让用户一眼看出哪些项对本模式无作用。
        // specifier 从 cell 自带的 -specifier (PSTableCell 属性) 取; 拿不到就不做灰化,
        // 绝不影响原有视觉逻辑。
        PSSpecifier *spec = nil;
        if ([cell respondsToSelector:@selector(specifier)]) {
            id s = [(NSObject *)cell specifier];
            if ([s isKindOfClass:[PSSpecifier class]]) spec = (PSSpecifier *)s;
        }
        // 🔴 v2.0.66.151: 行标题字体统一。原生行不设字体 -> 完全依赖各 cell 类的默认值
        //   (PSTableCell 为 17pt Regular)，而滑块行是自建 UILabel -> 两套混用必然不统一。
        //   此处对「有 specifier 且非分组头」的行显式钉成同一口径；PSGroupCell 的 textLabel
        //   是组标题(更小/更淡)，绝不能一并改；spec 取不到时不动，保持系统默认。
        if (spec) {
            NSString *mkRowCellCls = [spec propertyForKey:@"cell"] ?: @"";
            if (![mkRowCellCls isEqualToString:@"PSGroupCell"]) {
                cell.textLabel.font = [UIFont systemFontOfSize:17.0f weight:UIFontWeightRegular];
            }
        }
        NSString *rowKey = spec ? [spec propertyForKey:@"key"] : nil;
        // v2.0.66.116: 滑块行改造成大号两行卡片(标题/数值/通栏滑块三层)。
        //   放在灰化判定【之前】—— 灰化只改 userInteractionEnabled + alpha, 与布局正交。
        if (spec) {
            // 先清掉上一次布局可能残留的自建视图(cell 复用), 再重建 ——
            //   顺序反了会把刚建好的那个也删掉。(8611=数值, 8613=标题, 8614=自建滑块)
            for (UIView *v in [cell.contentView subviews]) {
                if (v.tag == 8611 || v.tag == 8613 || v.tag == 8614 || v.tag == 8615) [v removeFromSuperview];
            }
            // v2.0.66.144: 每个设置项加彩色图标。滑块行(自建标题)用独立 UIImageView(tag 8615), 其余走 imageView。
            UIImage *rowIcon = MKRowIcon(rowKey, [spec propertyForKey:@"label"]);
            NSString *cellClsName = [spec propertyForKey:@"cell"] ?: @"";
            BOOL isSliderRow = [cellClsName rangeOfString:@"Slider"].location != NSNotFound;
            if (rowIcon && isSliderRow) {
                UIImageView *iv = [[UIImageView alloc] initWithImage:rowIcon];
                iv.tag = 8615;
                iv.frame = CGRectMake(MKRefIconX(), 7.0f, 30.0f, 30.0f);   // v2.0.66.152: 跟原生行图标同 x
                [cell.contentView addSubview:iv];
                cell.imageView.image = nil;
            } else if (rowIcon) {
                cell.imageView.image = rowIcon;
            }
            // v2.0.66.152: 趁原生行展示时回填实测基准(此刻 cell 已由 PSTableCell 布局完毕)。
            //   只取「有图标、非滑块、非分组头」的行 —— 正是滑块行要对齐的那一类。
            if (!isSliderRow && rowIcon && ![cellClsName isEqualToString:@"PSGroupCell"]) {
                // v2.0.66.153: 刚设完 imageView.image, PSTableCell 还没重新布局 → 不先 layout 就量,
                //   textLabel 还停在「没图标/复用前」的旧坐标, 基准被量偏(实机: 滑块行文字比原生行靠左)。
                [cell layoutIfNeeded];
                CGRect ixf = cell.imageView.frame;
                if (ixf.size.width > 1.0f) sRefRowIconX = ixf.origin.x;
                CGFloat txl = cell.textLabel.frame.origin.x;
                if (txl > 1.0f) sRefRowTextX = txl;
            }
            if (MKLayoutBigSliderCell(self, cell, spec)) {
                // v2.0.66.117: 行高走【逐行回调 + 缓存】, 不再碰全局 rowHeight。
                //   首帧 super 可能仍返 44(即它没读 specifier 的 height 属性) → 记下
                //   「本行=滑块, 要 78」, 再让 tableView 重算一次高度
                //   (空 beginUpdates/endUpdates 即触发重查)。缓存命中后不再触发, 不会自激循环。
                if (!self.rowHeights) self.rowHeights = [NSMutableDictionary dictionary];
                if (![self.rowHeights objectForKey:indexPath]) {
                    [self.rowHeights setObject:[NSNumber numberWithFloat:78.0f] forKey:indexPath];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        @try {
                            [tableView beginUpdates];
                            [tableView endUpdates];
                        } @catch (NSException *e) {}
                    });
                }
                // v2.0.66.119: 行高变化后(44→78)再贴一次坐标, 让滑块从紧凑行切换到通栏。
                //   自建滑块(tag 8614)谁也动不了, 这里纯粹是几何刷新。
                UISlider *sl = nil;
                for (UIView *v in [cell.contentView subviews]) {
                    if (v.tag == 8614 && [v isKindOfClass:[UISlider class]]) sl = (UISlider *)v;
                }
                if (sl) {
                    UITableViewCell *theCell = cell;
                    UISlider *theSlider = sl;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        @try {
                            if (theSlider.superview != theCell.contentView) return;
                            UILabel *v = nil, *t = nil;
                            for (UIView *sub in [theCell.contentView subviews]) {
                                if (![sub isKindOfClass:[UILabel class]]) continue;
                                if (sub.tag == 8611) v = (UILabel *)sub;
                                else if (sub.tag == 8613) t = (UILabel *)sub;
                            }
                            MKApplyBigSliderFrames(theCell, theSlider, v, t);
                        } @catch (NSException *e) {}
                    });
                }
            }
        }
        // v2.0.66.93: 无 key 的行 = 操作按钮(PSButtonCell「恢复默认 / 注销」)。
        //   MKApplyDimmed(cell, NO) 会把 textLabel.textColor 强写成 labelColor,
        //   把按钮文字画成普通黑字, 失去「这是可点操作」的视觉线索(PSButtonCell 本应用 tintColor)。
        //   故这类行【整段跳过灰化逻辑】, 保留系统默认外观。
        //   现有 16 个偏好行全部带 key, 此分支对它们无影响。
        if (rowKey != nil) {
            BOOL dimmed = MKKeyDisabledForAnyMode(rowKey);
            MKApplyDimmed(cell, dimmed);
            cell.imageView.alpha = dimmed ? 0.40f : 1.0f;
            // v2.0.66.119: 自建标题/数值/滑块不在 -control 链路上, 灰化要单独跟上,
            //   否则滑块已半透明而标题仍是全黑, 视觉上不成一组。
            for (UIView *v in [cell.contentView subviews]) {
                if (v.tag == 8611 || v.tag == 8613 || v.tag == 8615) v.alpha = dimmed ? 0.40f : 1.0f;
                if (v.tag == 8614 && [v isKindOfClass:[UIControl class]]) {
                    UIControl *c = (UIControl *)v;
                    c.enabled = !dimmed;
                    c.alpha   = dimmed ? 0.40f : 1.0f;
                }
            }
        }

        // v2.0.24: folderIndicatorMode 选择已移除，代表 App 固定为位置靠前活跃（原 mode 0）。
    } @catch (NSException *e) {}
}

#pragma mark - 操作按钮 (v2.0.66.93)

// 广播「配置已变」通知 + 刷新头图预览。setPreferenceValue: 与恢复默认共用。
- (void)mk_postReloadAndRefresh {
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)kReloadNotification,
        NULL, NULL, TRUE);
    [self refreshHero];
}

// 「恢复默认设置」—— 二次确认后删除本域全部键, 让读取侧回落到默认值。
// ⚠️ 必须 reloadSpecifiers 而不是只 reloadSpecifier: 所有行的显示值都变了,
//    且 locationMode 归零会让置灰集合整体反转(见 MKKeyDisabledForMode)。
- (void)mkResetDefaults:(PSSpecifier *)specifier {
    UIAlertController *ac = [UIAlertController
        alertControllerWithTitle:@"恢复默认设置"
                         message:@"将把本插件的全部选项恢复为出厂默认值（位置模式、形状、尺寸、颜色、角标与竖条参数等）。此操作不可撤销。"
                  preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消"
                                          style:UIAlertActionStyleCancel
                                        handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"恢复默认"
                                          style:UIAlertActionStyleDestructive
                                        handler:^(UIAlertAction *a) {
        @try {
            for (NSString *k in MKAllPrefKeys()) {
                CFPreferencesSetValue((__bridge CFStringRef)k, NULL,
                                      (__bridge CFStringRef)kPrefsDomain,
                                      kCFPreferencesCurrentUser,
                                      kCFPreferencesAnyHost);
            }
            CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsDomain);
            [self reloadSpecifiers];
            [self mk_postReloadAndRefresh];
        } @catch (NSException *e) {}
    }]];
    @try { [self presentViewController:ac animated:YES completion:nil]; } @catch (NSException *e) {}
}

// 「注销 SpringBoard」—— 设置 App 自己没权限杀 SpringBoard, 只发 Darwin 通知,
// 由注入在 SpringBoard 内的 dylib 收到后 exit(0)(launchd 负责重启)。
// 若插件未加载/被紧急开关关掉, 通知无人接收 → 什么也不会发生, 不会崩、不会卡。
- (void)mkRespring:(PSSpecifier *)specifier {
    UIAlertController *ac = [UIAlertController
        alertControllerWithTitle:@"注销 SpringBoard"
                         message:@"桌面将立即重启，未保存的界面状态会丢失。正常情况下修改设置无需注销。"
                  preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消"
                                          style:UIAlertActionStyleCancel
                                        handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"注销"
                                          style:UIAlertActionStyleDestructive
                                        handler:^(UIAlertAction *a) {
        // v2.0.66.148: 先写令牌, SpringBoard 侧只认 10s 内的令牌才注销(防其他进程乱发通知)
        CFPreferencesSetValue(CFSTR("respringToken"),
                              (__bridge CFPropertyListRef)@([NSDate date].timeIntervalSince1970),
                              (__bridge CFStringRef)kPrefsDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsDomain);
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)kRespringNotification,
            NULL, NULL, TRUE);
    }]];
    @try { [self presentViewController:ac animated:YES completion:nil]; } @catch (NSException *e) {}
}

#pragma mark - 拦截写值

// 拦截写值: 先写偏好, 再广播通知让 Tweak 实时刷新
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key) {
        CFPreferencesSetValue((__bridge CFStringRef)key,
                              (__bridge CFPropertyListRef)value,
                              (__bridge CFStringRef)kPrefsDomain,
                              kCFPreferencesCurrentUser,
                              kCFPreferencesAnyHost);
        CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsDomain);
    }
    // 同步刷新界面显示
    // v2.0.66.84: 连续滑块（badgeThickness/badgeInset 等 isContinuous）在拖动中每 tick 都会
    //   进来一次，此时 reloadSpecifier 会重建 cell → 滑块被打断/回弹，无法平滑拖动。
    //   故仅对非滑块 cell 做 reload；滑块靠头图实时预览反馈即可。
    NSString *cellCls = [specifier propertyForKey:@"cell"];
    BOOL isSlider = (cellCls && [cellCls rangeOfString:@"Slider"].location != NSNotFound);
    if (!isSlider) {
        [self reloadSpecifier:specifier animated:YES];
    }

    // v2.0.66.86: 切换「显示位置」模式 → 整表重载, 让 willDisplayCell: 重新按新模式
    //   计算灰化状态 (仅 reloadSpecifier 只刷本行, 其他行的灰/亮不会跟着变)。
    if ([key isEqualToString:@"shape"] || [key isEqualToString:@"locationMode"] || [key isEqualToString:@"locationModeHome"]
        || [key isEqualToString:@"locationModeDock"] || [key isEqualToString:@"locationModeFolder"]) {
        @try { [self reloadSpecifiers]; } @catch (NSException *e) {}
    }

    // 广播 Darwin 通知 + 头图实时预览同步刷新
    [self mk_postReloadAndRefresh];
}

// 颜色选择等需要返回当前值的 cell
- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (!key) return nil;
    CFPropertyListRef v = CFPreferencesCopyAppValue(
        (__bridge CFStringRef)key,
        (__bridge CFStringRef)kPrefsDomain);
    if (v) {
        id result = (__bridge_transfer id)v;
        // v2.0.66.165 (S4): 类型校验 —— 本页的键只有两类: 开关/下拉/滑块是 NSNumber, 颜色与自定义色
        //   两个编辑行是 NSString。plist 若被写进错误类型(dict/array/data…), 原样返回会让
        //   PSSliderCell/PSSwitchTableCell 直接对其 floatValue/boolValue → unrecognized selector,
        //   打开设置页即崩(还进不到页面点「恢复默认」自救)。不合法一律退回 specifier 的 default,
        //   与上面的 -readValueForKey:default:expectedClass: 同口径。
        if ([result isKindOfClass:[NSNumber class]] || [result isKindOfClass:[NSString class]]) return result;
    }
    return [specifier propertyForKey:@"default"];
}

@end
