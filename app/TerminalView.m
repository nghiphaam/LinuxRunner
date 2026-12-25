//
//  TerminalView.m
//  iSH
//
//  Created by Theodore Dubois on 11/3/17.
//

#import "ScrollbarView.h"
#import "TerminalView.h"
#import "UserPreferences.h"
#import "UIApplication+OpenURL.h"
#import "NSObject+SaneKVO.h"
#import "LinuxRunner/TerminalKeys.h"
#import "LinuxRunner/TypedText.h"

#include <math.h>

struct rowcol {
    int row;
    int col;
};

@interface WeakScriptMessageHandler : NSObject <WKScriptMessageHandler>
@property (weak) id <WKScriptMessageHandler> handler;
@end
@implementation WeakScriptMessageHandler
- (instancetype)initWithHandler:(id <WKScriptMessageHandler>)handler {
    if (self = [super init]) {
        self.handler = handler;
    }
    return self;
}
- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    [self.handler userContentController:userContentController didReceiveScriptMessage:message];
}
@end

// Places in LRTypedText's string.
@interface LRTextPosition : UITextPosition
@property (nonatomic) NSInteger offset;
@end
@implementation LRTextPosition
@end
@interface LRTextRange : UITextRange
@property (nonatomic) NSRange range;
@end
@implementation LRTextRange
+ (instancetype)rangeWith:(NSRange)range { LRTextRange *result = [LRTextRange new]; result.range = range; return result; }
- (UITextPosition *)positionAt:(NSUInteger)offset { LRTextPosition *result = [LRTextPosition new]; result.offset = offset; return result; }
- (UITextPosition *)start { return [self positionAt:self.range.location]; }
- (UITextPosition *)end { return [self positionAt:NSMaxRange(self.range)]; }
- (BOOL)isEmpty { return self.range.length == 0; }
@end

@interface TerminalView () <UIEditMenuInteractionDelegate>

@property (nonatomic) NSMutableArray<UIKeyCommand *> *keyCommands;
@property ScrollbarView *scrollbarView;
@property (nonatomic) BOOL terminalFocused;
@property (nonatomic) BOOL updatingTerminalScroll;
@property UIPanGestureRecognizer *programScrollGesture;
@property UIEditMenuInteraction *terminalEditMenu API_AVAILABLE(ios(16.0));

@property LRTypedText *typed;
@property (nullable) NSString *selectedText;   // in the terminal page, for Copy

@property struct rowcol floatingCursor;
@property CGSize floatingCursorSensitivity;
@property CGSize actualFloatingCursorSensitivity;

@end

static NSString *LRTerminalBackground(NSString *hex) {
    // LinuxRunner's terminal: true black for dark themes (default on).
    id setting = [NSUserDefaults.standardUserDefaults objectForKey:@"LinuxRunnerTerminal.trueBlack"];
    if (setting && ![setting boolValue]) return hex;
    UIColor *c = [[UIColor alloc] ish_initWithHexString:hex]; CGFloat w = 1;
    if ([c getWhite:&w alpha:NULL] && w < 0.3) return @"#000000";
    CGFloat r = 1, g = 1, b = 1; if ([c getRed:&r green:&g blue:&b alpha:NULL] && (r + g + b) / 3 < 0.3) return @"#000000";
    return hex;
}
@implementation TerminalView
@synthesize inputDelegate;
@synthesize tokenizer = _tokenizer;
@synthesize canBecomeFirstResponder;

- (void)awakeFromNib {
    [super awakeFromNib];
    self.inputAssistantItem.leadingBarButtonGroups = @[];
    self.inputAssistantItem.trailingBarButtonGroups = @[];

    ScrollbarView *scrollbarView = self.scrollbarView = [[ScrollbarView alloc] initWithFrame:self.bounds];
    scrollbarView.delegate = self;
    scrollbarView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    scrollbarView.bounces = NO;
    scrollbarView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.clipsToBounds = YES;
    [self addSubview:scrollbarView];
#if USE_XTERM_RENDERER
    UILongPressGestureRecognizer *selectionGesture = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(selectTerminalText:)];
    [self addGestureRecognizer:selectionGesture];
    // Drags in vim, less, tmux and other full-screen programs scroll there.
    // They used to do nothing: there is no history to move in such a program.
    UIPanGestureRecognizer *programScroll = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(scrollProgram:)];
    programScroll.maximumNumberOfTouches = 1;
    if (@available(iOS 13.4, *))
        programScroll.allowedScrollTypesMask = UIScrollTypeMaskAll;   // trackpad and mouse wheel
    programScroll.enabled = NO;
    [self addGestureRecognizer:programScroll];
    self.programScrollGesture = programScroll;
    if (@available(iOS 16.0, *)) {
        self.terminalEditMenu = [[UIEditMenuInteraction alloc] initWithDelegate:self];
        [self addInteraction:self.terminalEditMenu];
    }
#endif

    UserPreferences *prefs = UserPreferences.shared;
    [prefs observe:@[@"capsLockMapping", @"optionMapping", @"backtickMapEscape", @"overrideControlSpace"]
           options:0 owner:self usingBlock:^(typeof(self) self) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_keyCommands = nil;
        });
    }];
    [prefs observe:@[@"colorScheme", @"fontFamily", @"fontSize", @"theme", @"cursorStyle", @"blinkCursor"]
           options:0 owner:self usingBlock:^(typeof(self) self) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self _updateStyle];
        });
    }];

    self.typed = [LRTypedText new];

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self
               selector:@selector(applicationDidBecomeActive:)
                   name:UIApplicationDidBecomeActiveNotification
                 object:UIApplication.sharedApplication];
    [center addObserver:self
               selector:@selector(applicationWillResignActive:)
                   name:UIApplicationWillResignActiveNotification
                 object:UIApplication.sharedApplication];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    self.terminal = nil;
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary<NSKeyValueChangeKey,id> *)change context:(void *)context {
    if (object == _terminal && [keyPath isEqualToString:@"programScrolls"]) {
        [self syncProgramScroll];
    } else if (object == _terminal) {
        if (_terminal.loaded) {
            [self installTerminalView];
            [self _updateStyle];
        }
    }
}

static NSString *const HANDLERS[] = {@"syncFocus", @"focus", @"newScrollHeight", @"newScrollTop", @"openLink", @"selectionChanged"};

- (void)setTerminal:(Terminal *)terminal {
    if (_terminal) {
        [_terminal removeObserver:self forKeyPath:@"loaded"];
        [_terminal removeObserver:self forKeyPath:@"programScrolls"];
        [self uninstallTerminalView];
    }

    _terminal = terminal;
    [self.typed reset];
    self.selectedText = nil;
    self.typed.changedByUs = YES;
    [self typedTextChanged];
    if (_terminal == nil)
        return;
    [self _updateStyle];
    [_terminal addObserver:self forKeyPath:@"loaded" options:NSKeyValueObservingOptionInitial context:nil];
    [_terminal addObserver:self forKeyPath:@"programScrolls" options:NSKeyValueObservingOptionInitial context:nil];
    [self installTerminalView];
}

- (void)installTerminalView {
    UIView *superview = self.terminal.webView.superview;
    if (superview != nil) {
        NSAssert(superview == self.scrollbarView, @"installing terminal that is already installed elsewhere");
        return;
    }

    WKWebView *webView = _terminal.webView;
    if (_terminal.loaded)
        _terminal.enableVoiceOverAnnounce = YES;
    webView.scrollView.scrollEnabled = NO;
    webView.scrollView.delaysContentTouches = NO;
    webView.scrollView.canCancelContentTouches = NO;
    webView.scrollView.panGestureRecognizer.enabled = NO;
    id <WKScriptMessageHandler> handler = [[WeakScriptMessageHandler alloc] initWithHandler:self];
    for (int i = 0; i < sizeof(HANDLERS)/sizeof(HANDLERS[0]); i++) {
        [webView.configuration.userContentController addScriptMessageHandler:handler name:HANDLERS[i]];
    }
    webView.frame = self.bounds;
    self.opaque = webView.opaque = NO;
    webView.backgroundColor = UIColor.clearColor;
    webView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    self.scrollbarView.contentView = webView;
    [self.scrollbarView addSubview:webView];
}

- (void)uninstallTerminalView {
    // remove old terminal
    UIView *superview = _terminal.webView.superview;
    if (superview != self.scrollbarView) {
        NSAssert(superview == nil, @"uninstalling terminal that is installed elsewhere");
        return;
    }

    [_terminal.webView removeFromSuperview];
    self.scrollbarView.contentView = nil;
    for (int i = 0; i < sizeof(HANDLERS)/sizeof(HANDLERS[0]); i++) {
        [_terminal.webView.configuration.userContentController removeScriptMessageHandlerForName:HANDLERS[i]];
    }
    _terminal.enableVoiceOverAnnounce = NO;
}

#pragma mark Styling

- (void)_updateStyle {
    NSAssert(NSThread.isMainThread, @"This method needs to be called on the main thread");
    UserPreferences *prefs = [UserPreferences shared];
    Palette *palette = prefs.palette;
    if (self.overrideAppearance != OverrideAppearanceNone) {
        palette = self.overrideAppearance == OverrideAppearanceLight ? prefs.theme.lightPalette : prefs.theme.darkPalette;
    }
    NSString *background = LRTerminalBackground(palette.backgroundColor);
    UIColor *backgroundColor = [[UIColor alloc] ish_initWithHexString:background];
    self.backgroundColor = backgroundColor;
    self.scrollbarView.backgroundColor = backgroundColor;
    if (_overrideFontSize == prefs.fontSize.doubleValue)
        _overrideFontSize = 0;
    NSMutableDictionary<NSString *, id> *themeInfo = [@{
        @"fontFamily": prefs.fontFamily,
        @"fontSize": @(self.effectiveFontSize),
        @"foregroundColor": palette.foregroundColor,
        @"backgroundColor": background,
        @"cursorColor": palette.cursorColor ?: palette.foregroundColor,
        @"blinkCursor": @(prefs.blinkCursor),
        @"cursorShape": prefs.htermCursorShape,
        @"sharpness": [NSUserDefaults.standardUserDefaults stringForKey:@"LinuxRunnerTerminal.sharpness"] ?: @"sharp",
    } mutableCopy];
    if (palette.colorPaletteOverrides) {
        themeInfo[@"colorPaletteOverrides"] = palette.colorPaletteOverrides;
    }
    NSString *json = [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:themeInfo options:0 error:nil] encoding:NSUTF8StringEncoding];
    self.terminal.bootstrapStyleJSON = json;
    if (!self.terminal.loaded)
        return;
    [self.terminal.webView evaluateJavaScript:[NSString stringWithFormat:@"exports.updateStyle(%@)", json] completionHandler:^(id result, NSError *error){
        [self updateFloatingCursorSensitivity];
    }];
}

- (void)setOverrideFontSize:(CGFloat)overrideFontSize {
    _overrideFontSize = overrideFontSize;
    [self _updateStyle];
}

- (void)setOverrideAppearance:(enum OverrideAppearance)overrideAppearance {
    _overrideAppearance = overrideAppearance;
    [self _updateStyle];
}

- (CGFloat)effectiveFontSize {
    if (self.overrideFontSize != 0)
        return self.overrideFontSize;
    return UserPreferences.shared.fontSize.doubleValue;
}

#pragma mark Focus and scrolling

- (BOOL)terminalShouldRenderFocused {
    if (self.window == nil)
        return NO;
    if (@available(iOS 13.0, *))
        return self.window.windowScene.activationState == UISceneActivationStateForegroundActive;
    return UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
}

- (void)syncTerminalRenderFocus {
    self.terminalFocused = self.terminalShouldRenderFocused;
}

- (void)setTerminalFocused:(BOOL)terminalFocused {
    _terminalFocused = terminalFocused;
    NSString *script = terminalFocused ? @"exports.setFocused(true)" : @"exports.setFocused(false)";
    [self.terminal.webView evaluateJavaScript:script completionHandler:nil];
}

- (BOOL)becomeFirstResponder {
    [self syncTerminalRenderFocus];
    [self reloadInputViews];
    return [super becomeFirstResponder];
}
- (BOOL)resignFirstResponder {
    [self syncTerminalRenderFocus];
    return [super resignFirstResponder];
}
- (void)windowDidBecomeKey:(NSNotification *)notif {
    [self syncTerminalRenderFocus];
}
- (void)windowDidResignKey:(NSNotification *)notif {
    [self syncTerminalRenderFocus];
}
- (void)applicationDidBecomeActive:(NSNotification *)notif {
    [self syncTerminalRenderFocus];
}
- (void)applicationWillResignActive:(NSNotification *)notif {
    self.terminalFocused = NO;
}

- (IBAction)loseFocus:(id)sender {
    [self resignFirstResponder];
}

- (void)willMoveToWindow:(UIWindow *)newWindow {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    if (self.window != nil) {
        [center removeObserver:self
                          name:UIWindowDidBecomeKeyNotification
                        object:self.window];
        [center removeObserver:self
                          name:UIWindowDidResignKeyNotification
                        object:self.window];
    }
    if (newWindow != nil) {
        [center addObserver:self
                   selector:@selector(windowDidBecomeKey:)
                       name:UIWindowDidBecomeKeyNotification
                     object:newWindow];
        [center addObserver:self
                   selector:@selector(windowDidResignKey:)
                       name:UIWindowDidResignKeyNotification
                     object:newWindow];
    }
}

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    if ([message.name isEqualToString:@"syncFocus"]) {
        [self syncTerminalRenderFocus];
    } else if ([message.name isEqualToString:@"focus"]) {
        if (!self.isFirstResponder) {
            [self becomeFirstResponder];
        }
    } else if ([message.name isEqualToString:@"newScrollHeight"]) {
        if (![message.body isKindOfClass:NSNumber.class])
            return;
        CGFloat newHeight = [message.body doubleValue];
        if (!isfinite(newHeight) || newHeight < 0)
            return;
        self.updatingTerminalScroll = YES;
        self.scrollbarView.contentSize = CGSizeMake(0, newHeight);
        self.updatingTerminalScroll = NO;
    } else if ([message.name isEqualToString:@"newScrollTop"]) {
        if (![message.body isKindOfClass:NSNumber.class])
            return;
        CGFloat newOffset = [message.body doubleValue];
        if (!isfinite(newOffset) || newOffset < 0)
            return;
        newOffset = MIN(newOffset, MAX(0, self.scrollbarView.contentSize.height - self.scrollbarView.bounds.size.height));
        if (self.scrollbarView.contentOffset.y == newOffset)
            return;
        self.updatingTerminalScroll = YES;
        [self.scrollbarView setContentOffset:CGPointMake(0, newOffset) animated:NO];
        self.updatingTerminalScroll = NO;
    } else if ([message.name isEqualToString:@"openLink"]) {
        if ([message.body isKindOfClass:NSString.class])
            [UIApplication openURL:message.body];
    } else if ([message.name isEqualToString:@"selectionChanged"]) {
        if ([message.body isKindOfClass:NSString.class])
            self.selectedText = message.body;
    }
}

- (void)syncProgramScroll {
    BOOL program = self.terminal.programScrolls;
    self.programScrollGesture.enabled = program;
    self.scrollbarView.scrollEnabled = !program;
}

- (void)scrollProgram:(UIPanGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan && gesture.state != UIGestureRecognizerStateChanged)
        return;
    CGFloat dy = [gesture translationInView:self].y;
    [gesture setTranslation:CGPointZero inView:self];
    [self.terminal scrollProgramBy:dy at:[gesture locationInView:self.terminal.webView] began:gesture.state == UIGestureRecognizerStateBegan];
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    // Terminal output updates the indicator, not the user's scroll position.
    if (self.updatingTerminalScroll)
        return;
    [self.terminal.webView evaluateJavaScript:[NSString stringWithFormat:@"exports.newScrollTop(%f)", scrollView.contentOffset.y] completionHandler:nil];
}

- (void)setKeyboardAppearance:(UIKeyboardAppearance)keyboardAppearance {
    BOOL needsFirstResponderDance = self.isFirstResponder && _keyboardAppearance != keyboardAppearance;
    if (needsFirstResponderDance) {
        [self resignFirstResponder];
    }
    _keyboardAppearance = keyboardAppearance;
    if (needsFirstResponderDance) {
        [self becomeFirstResponder];
    }
    if (keyboardAppearance == UIKeyboardAppearanceLight) {
        self.scrollbarView.indicatorStyle = UIScrollViewIndicatorStyleBlack;
    } else {
        self.scrollbarView.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    }
}

#pragma mark Keyboard Input

// implementing these makes a keyboard pop up when this view is first responder

- (void)insertText:(NSString *)text {
    text = [text stringByReplacingOccurrencesOfString:@"\n" withString:@"\r"];
    if (text.length == 0)
        return;
    BOOL key = NO; // a key press, not text the keyboard may come back to
    if ([self takeLatchedControl] && text.length == 1 && ![text isEqualToString:@"\r"]) {
        int control = lr_terminal_control_character([text characterAtIndex:0]);
        if (control < 0)
            return;
        unichar character = control;
        text = [NSString stringWithCharacters:&character length:1];
        key = YES;
    }
    if (self.altKey.selected && text.length == 1) {
        self.altKey.selected = NO;
        [self.altKey sendActionsForControlEvents:UIControlEventValueChanged];
        text = [@"\x1b" stringByAppendingString:text];
        key = YES;
    }
    if (key || [text rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) {
        // Return, Tab, a control character: the line may be another one now.
        NSString *composed = [self.typed commitMarked];
        [self sendKeys:[composed stringByAppendingString:text]];
        [self forgetTypedText];
        return;
    }
    [self sendKeys:[self.typed insert:text]];
    [self typedTextChanged];
}

- (void)sendKeys:(NSString *)keys {
    if (keys.length > 0)
        [self.terminal sendInput:[keys dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES]];
}

// Anything but typing text can change the line in the program: a history entry,
// a completion, another cursor position. What was typed before is not what
// stands before the cursor any more, and the keyboard must not edit it.
- (void)forgetTypedText {
    [self.typed reset];
    [self typedTextChanged];
}

- (void)typedTextChanged {
    [self.terminal showComposedText:self.typed.markedString];
    if (!self.typed.changedByUs)
        return;
    self.typed.changedByUs = NO;
    [self.inputDelegate selectionWillChange:self];
    [self.inputDelegate textWillChange:self];
    [self.inputDelegate textDidChange:self];
    [self.inputDelegate selectionDidChange:self];
}

- (BOOL)takeLatchedControl {
    if (self.controlKey.highlighted)
        self.controlKey.selected = YES;
    if (!self.controlKey.selected)
        return NO;
    if (!self.controlKey.highlighted)
        self.controlKey.selected = NO;
    return YES;
}

- (void)insertControlChar:(unichar)ch {
    int control = lr_terminal_control_character(ch);
    if (control >= 0) {
        char byte = control;
        [self.terminal sendInput:[NSData dataWithBytes:&byte length:1]];
        [self forgetTypedText];
    }
}

- (void)pressSpecialKey:(int)key modifiers:(unsigned)modifiers {
    [self sendKeys:[self.typed commitMarked]];
    [self forgetTypedText];
    if ([self takeLatchedControl])
        modifiers |= LR_KEY_CTRL;
    if (self.altKey.selected) {
        self.altKey.selected = NO;
        modifiers |= LR_KEY_ALT;
    }
    char sequence[16];
    int length = lr_terminal_key_sequence(sequence, key, modifiers, self.terminal.applicationCursor);
    if (length > 0)
        [self.terminal sendInput:[NSData dataWithBytes:sequence length:length]];
}

- (void)deleteBackward {
    if ([self takeLatchedControl] || self.altKey.selected) {
        // Ctrl-Backspace and Alt-Backspace remove a word in shells and editors.
        self.altKey.selected = NO;
        [self sendKeys:@"\x1b\x7f"];
        [self forgetTypedText];
        return;
    }
    [self sendKeys:[self.typed deleteBackward]];
    [self typedTextChanged];
}

- (BOOL)hasText {
    return YES; // it's always ok to send a "delete"
}

#pragma mark IME Input and Selection

// Text a keyboard is still composing is drawn at the cursor and sent once it is
// final: a program would take every intermediate step as input.
- (void)setMarkedText:(nullable NSString *)markedText selectedRange:(NSRange)selectedRange {
    [self.typed setMarked:markedText selection:selectedRange];
    [self typedTextChanged];
}

- (void)unmarkText {
    [self sendKeys:[self.typed commitMarked]];
    [self typedTextChanged];
}

- (UITextRange *)markedTextRange {
    NSRange marked = self.typed.marked;
    return marked.location == NSNotFound ? nil : [LRTextRange rangeWith:marked];
}

- (UITextRange *)selectedTextRange {
    return [LRTextRange rangeWith:self.typed.selection];
}
- (void)setSelectedTextRange:(UITextRange *)selectedTextRange {
    if ([selectedTextRange isKindOfClass:LRTextRange.class])
        [self.typed select:((LRTextRange *) selectedTextRange).range];
}

// Vietnamese keyboards put the accents on with this: "tie" becomes "tiê".
- (void)replaceRange:(UITextRange *)range withText:(NSString *)text {
    if (![range isKindOfClass:LRTextRange.class])
        return;
    text = [text stringByReplacingOccurrencesOfString:@"\n" withString:@"\r"];
    [self sendKeys:[self.typed replace:((LRTextRange *) range).range with:text]];
    [self typedTextChanged];
}

- (NSString *)textInRange:(UITextRange *)range {
    if (![range isKindOfClass:LRTextRange.class])
        return nil;
    NSString *string = self.typed.string;
    NSRange wanted = ((LRTextRange *) range).range;
    if (wanted.location > string.length)
        return @"";
    return [string substringWithRange:NSMakeRange(wanted.location, MIN(wanted.length, string.length - wanted.location))];
}

- (id)insertDictationResultPlaceholder {
    return @"";
}
- (void)removeDictationResultPlaceholder:(id)placeholder willInsertResult:(BOOL)willInsertResult {
}

#pragma mark Keyboard Actions

- (void)paste:(id)sender {
    NSString *string = UIPasteboard.generalPasteboard.string;
    if (string.length > 0) {
        [self sendKeys:[self.typed commitMarked]];
        [self forgetTypedText];
        [self.terminal pasteText:string];
    }
}

- (void)copy:(id)sender {
    [self.terminal.webView evaluateJavaScript:@"exports.copy()" completionHandler:^(id result, NSError *error) {
        if (error == nil && [result isKindOfClass:NSString.class] && [result length] > 0)
            UIPasteboard.generalPasteboard.string = result;
    }];
}

- (BOOL)canPerformAction:(SEL)action withSender:(id)sender {
#if USE_XTERM_RENDERER
    if (action == @selector(copy:))
        return self.selectedText.length > 0;
    if (action == @selector(selectAll:))
        return self.terminal.loaded;
#endif
    return [super canPerformAction:action withSender:sender];
}

- (void)selectAll:(id)sender {
    [self.terminal.webView evaluateJavaScript:@"exports.selectAll?.()" completionHandler:nil];
}

- (void)selectTerminalText:(UILongPressGestureRecognizer *)gesture {
    if (!self.terminal.loaded)
        return;
    CGPoint point = [gesture locationInView:self.terminal.webView];
    if (gesture.state == UIGestureRecognizerStateBegan || gesture.state == UIGestureRecognizerStateChanged) {
        self.scrollbarView.scrollEnabled = NO;
        NSString *method = gesture.state == UIGestureRecognizerStateBegan ? @"beginSelection" : @"extendSelection";
        NSString *script = [NSString stringWithFormat:@"exports.%@(%f,%f)", method, point.x, point.y];
        [self.terminal.webView evaluateJavaScript:script completionHandler:nil];
    } else if (gesture.state == UIGestureRecognizerStateEnded) {
        [self syncProgramScroll];
        [self becomeFirstResponder];
        CGPoint anchor = [gesture locationInView:self];
        if (@available(iOS 16.0, *)) {
            [self.terminalEditMenu presentEditMenuWithConfiguration:[UIEditMenuConfiguration configurationWithIdentifier:nil sourcePoint:anchor]];
        } else {
            [UIMenuController.sharedMenuController showMenuFromView:self rect:CGRectMake(anchor.x, anchor.y, 1, 1)];
        }
    } else if (gesture.state == UIGestureRecognizerStateCancelled || gesture.state == UIGestureRecognizerStateFailed) {
        [self syncProgramScroll];
    }
}

- (UIMenu *)editMenuInteraction:(UIEditMenuInteraction *)interaction menuForConfiguration:(UIEditMenuConfiguration *)configuration suggestedActions:(NSArray<UIMenuElement *> *)suggestedActions API_AVAILABLE(ios(16.0)) {
    __weak TerminalView *view = self;
    UIAction *copy = [UIAction actionWithTitle:@"Copy" image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil handler:^(UIAction *action) { [view copy:nil]; }];
    UIAction *selectAll = [UIAction actionWithTitle:@"Select All" image:nil identifier:nil handler:^(UIAction *action) { [view selectAll:nil]; }];
    return [UIMenu menuWithChildren:@[copy, selectAll]];
}

- (void)clearScrollback:(UIKeyCommand *)command {
    [self.terminal clearScrollback];
}

#pragma mark Floating cursor

- (void)updateFloatingCursorSensitivity {
    [self.terminal.webView evaluateJavaScript:@"exports.getCharacterSize()" completionHandler:^(NSArray *charSizeRaw, NSError *error) {
        if (error != nil) {
            NSLog(@"error getting character size: %@", error);
            return;
        }
        if (![charSizeRaw isKindOfClass:NSArray.class] || charSizeRaw.count < 2 ||
            ![charSizeRaw[0] isKindOfClass:NSNumber.class] || ![charSizeRaw[1] isKindOfClass:NSNumber.class])
            return;
        CGSize charSize = CGSizeMake([charSizeRaw[0] doubleValue], [charSizeRaw[1] doubleValue]);
        if (!isfinite(charSize.width) || !isfinite(charSize.height) || charSize.width <= 0 || charSize.height <= 0)
            return;
        double sensitivity = 0.5;
        self.floatingCursorSensitivity = CGSizeMake(charSize.width / sensitivity, charSize.height / sensitivity);
    }];
}

- (struct rowcol)rowcolFromPoint:(CGPoint)point {
    CGSize sensitivity = self.actualFloatingCursorSensitivity;
    return (struct rowcol) {
        .row = (int) (-point.y / sensitivity.height),
        .col = (int) (point.x / sensitivity.width),
    };
}

- (void)beginFloatingCursorAtPoint:(CGPoint)point {
    self.actualFloatingCursorSensitivity = self.floatingCursorSensitivity;
    self.floatingCursor = [self rowcolFromPoint:point];
}

- (void)updateFloatingCursorAtPoint:(CGPoint)point {
    struct rowcol newPos = [self rowcolFromPoint:point];
    int rowDiff = newPos.row - self.floatingCursor.row;
    int colDiff = newPos.col - self.floatingCursor.col;
    NSMutableString *arrows = [NSMutableString string];
    for (int i = 0; i < abs(rowDiff); i++) {
        [arrows appendString:[self.terminal arrow:rowDiff > 0 ? 'A': 'B']];
    }
    for (int i = 0; i < abs(colDiff); i++) {
        [arrows appendString:[self.terminal arrow:colDiff > 0 ? 'C': 'D']];
    }
    [self sendKeys:arrows]; // the keyboard hears of it when the finger is lifted
    self.floatingCursor = newPos;
}

- (void)endFloatingCursor {
    self.floatingCursor = (struct rowcol) {};
    [self forgetTypedText];
}

#pragma mark Keyboard Traits

- (UITextSmartDashesType)smartDashesType API_AVAILABLE(ios(11)) {
    return UITextSmartDashesTypeNo;
}
- (UITextSmartQuotesType)smartQuotesType API_AVAILABLE(ios(11)) {
    return UITextSmartQuotesTypeNo;
}
- (UITextSmartInsertDeleteType)smartInsertDeleteType API_AVAILABLE(ios(11)) {
    return UITextSmartInsertDeleteTypeNo;
}
- (UITextAutocapitalizationType)autocapitalizationType {
    return UITextAutocapitalizationTypeNone;
}
- (UITextAutocorrectionType)autocorrectionType {
    return UITextAutocorrectionTypeNo;
}
// Apparently required on iOS 15+: https://stackoverflow.com/a/72359764
- (UITextSpellCheckingType)spellCheckingType {
    return UITextSpellCheckingTypeNo;
}

// The grey completions of iOS 17 are for prose.
- (UITextInlinePredictionType)inlinePredictionType API_AVAILABLE(ios(17)) {
    return UITextInlinePredictionTypeNo;
}

#pragma mark Hardware Keyboard

static NSDictionary<NSString *, NSNumber *> *LRSpecialKeys(void);

- (void)handleKeyCommand:(UIKeyCommand *)command {
    NSString *key = command.input;
    NSNumber *special = LRSpecialKeys()[key];
    if (special != nil) {
        unsigned modifiers = 0;
        if (command.modifierFlags & UIKeyModifierShift) modifiers |= LR_KEY_SHIFT;
        if (command.modifierFlags & UIKeyModifierAlternate) modifiers |= LR_KEY_ALT;
        if (command.modifierFlags & UIKeyModifierControl) modifiers |= LR_KEY_CTRL;
        [self pressSpecialKey:special.intValue modifiers:modifiers];
        return;
    }
    if (command.modifierFlags == 0) {
        if ([key isEqualToString:@"`"] && UserPreferences.shared.backtickMapEscape)
            key = UIKeyInputEscape;
        if ([key isEqualToString:UIKeyInputEscape])
            key = @"\x1b";
        [self insertText:key];
    } else if (command.modifierFlags & UIKeyModifierShift) {
        [self insertText:[key uppercaseString]];
    } else if (command.modifierFlags & UIKeyModifierAlternate) {
        [self insertText:[@"\x1b" stringByAppendingString:key]];
    } else if (command.modifierFlags & UIKeyModifierAlphaShift) {
        [self handleCapsLockWithCommand:command];
    } else if (command.modifierFlags & UIKeyModifierControl || command.modifierFlags & UIKeyModifierAlphaShift) {
        if (key.length == 0)
            return;
        if ([key isEqualToString:@"2"])
            key = @"@";
        else if ([key isEqualToString:@"6"])
            key = @"^";
        else if ([key isEqualToString:@"-"])
            key = @"_";
        [self insertControlChar:[key characterAtIndex:0]];
    }
}

static const char *alphabet = "abcdefghijklmnopqrstuvwxyz";
static const char *controlKeys = "abcdefghijklmnopqrstuvwxyz@^26-=[]\\/ ";
static const char *metaKeys = "abcdefghijklmnopqrstuvwxyz0123456789-=[]\\;',./";

// Keys of a hardware keyboard that type no character.
static NSDictionary<NSString *, NSNumber *> *LRSpecialKeys(void) {
    static NSDictionary<NSString *, NSNumber *> *keys;
    if (keys != nil)
        return keys;
    NSMutableDictionary<NSString *, NSNumber *> *all = [@{
        UIKeyInputUpArrow: @(LR_KEY_UP), UIKeyInputDownArrow: @(LR_KEY_DOWN),
        UIKeyInputLeftArrow: @(LR_KEY_LEFT), UIKeyInputRightArrow: @(LR_KEY_RIGHT),
        UIKeyInputPageUp: @(LR_KEY_PAGE_UP), UIKeyInputPageDown: @(LR_KEY_PAGE_DOWN),
        @"\t": @(LR_KEY_TAB),
    } mutableCopy];
    if (@available(iOS 13.4, *)) {
        all[UIKeyInputHome] = @(LR_KEY_HOME);
        all[UIKeyInputEnd] = @(LR_KEY_END);
        NSArray<NSString *> *functions = @[UIKeyInputF1, UIKeyInputF2, UIKeyInputF3, UIKeyInputF4, UIKeyInputF5, UIKeyInputF6,
                                           UIKeyInputF7, UIKeyInputF8, UIKeyInputF9, UIKeyInputF10, UIKeyInputF11, UIKeyInputF12];
        for (NSUInteger i = 0; i < functions.count; i++)
            all[functions[i]] = @(LR_KEY_F1 + (int) i);
    }
    if (@available(iOS 15.0, *))
        all[UIKeyInputDelete] = @(LR_KEY_DELETE);
    return keys = all;
}

- (NSArray<UIKeyCommand *> *)keyCommands {
    if (_keyCommands != nil)
        return _keyCommands;
    _keyCommands = [NSMutableArray new];
    [self addKeys:controlKeys withModifiers:UIKeyModifierControl];
    [self addKey:UIKeyInputEscape withModifiers:0];
    for (NSString *specialKey in LRSpecialKeys()) {
        [self addKey:specialKey withModifiers:0];
        [self addKey:specialKey withModifiers:UIKeyModifierShift];
        if ([specialKey isEqualToString:@"\t"])
            continue;   // Ctrl-Tab and Alt-Tab belong to the system
        [self addKey:specialKey withModifiers:UIKeyModifierControl];
        [self addKey:specialKey withModifiers:UIKeyModifierAlternate];
    }
    if (UserPreferences.shared.capsLockMapping != CapsLockMapNone) {
        if (@available(iOS 13, *)); else {
            [self addKeys:controlKeys withModifiers:UIKeyModifierAlphaShift];
            [self addKeys:alphabet withModifiers:0];
            [self addKeys:alphabet withModifiers:UIKeyModifierShift];
            [self addKey:@"" withModifiers:UIKeyModifierAlphaShift]; // otherwise tap of caps lock can switch layouts
        }
    }
    if (UserPreferences.shared.optionMapping == OptionMapEsc) {
        [self addKeys:metaKeys withModifiers:UIKeyModifierAlternate];
    }
    if (UserPreferences.shared.backtickMapEscape) {
        [self addKey:@"`" withModifiers:0];
    }
    [_keyCommands addObject:[UIKeyCommand keyCommandWithInput:@"k"
                                                modifierFlags:UIKeyModifierCommand|UIKeyModifierShift
                                                       action:@selector(clearScrollback:)
                                         discoverabilityTitle:@"Clear Scrollback"]];
    return _keyCommands;
}

- (void)addKeys:(const char *)keys withModifiers:(UIKeyModifierFlags)modifiers {
    for (size_t i = 0; keys[i] != '\0'; i++) {
        [self addKey:[NSString stringWithFormat:@"%c", keys[i]] withModifiers:modifiers];
    }
}

- (void)addKey:(NSString *)key withModifiers:(UIKeyModifierFlags)modifiers {
    UIKeyCommand *command = [UIKeyCommand keyCommandWithInput:key
                                                modifierFlags:modifiers
                                                       action:@selector(handleKeyCommand:)];
    if (@available(iOS 15, *)) {
        command.wantsPriorityOverSystemBehavior = YES;
    }
    [_keyCommands addObject:command];
}

- (void)keyCommandTriggered:(UIKeyCommand *)sender {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self handleKeyCommand:sender];
    });
}

- (void)handleCapsLockWithCommand:(UIKeyCommand *)command {
    CapsLockMapping target = UserPreferences.shared.capsLockMapping;
    NSString *newInput = command.input ? command.input : @"";
    UIKeyModifierFlags flags = command.modifierFlags;
    flags ^= UIKeyModifierAlphaShift;
    if(target == CapsLockMapEscape) {
        newInput = UIKeyInputEscape;
    } else if(target == CapsLockMapControl) {
        if([newInput length] == 0) {
            return;
        }
        flags |= UIKeyModifierControl;
    } else {
        return;
    }

    UIKeyCommand *newCommand = [UIKeyCommand keyCommandWithInput:newInput
                                                   modifierFlags:flags
                                                          action:@selector(keyCommandTriggered:)];
    [self handleKeyCommand:newCommand];
}

- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    if (@available(iOS 13.4, *)) {
        UIKey *key = presses.anyObject.key;
        if (UserPreferences.shared.overrideControlSpace &&
            key.keyCode == UIKeyboardHIDUsageKeyboardSpacebar &&
            key.modifierFlags & UIKeyModifierControl) {
            return [self insertControlChar:' '];
        }
    }
    return [super pressesBegan:presses withEvent:event];
}

#pragma mark UITextInput positions

#if 0
#define LogStub() NSLog(@"%s", __func__)
#else
#define LogStub()
#endif

- (NSWritingDirection)baseWritingDirectionForPosition:(nonnull UITextPosition *)position inDirection:(UITextStorageDirection)direction { LogStub(); return NSWritingDirectionLeftToRight; }
- (void)setBaseWritingDirection:(NSWritingDirection)writingDirection forRange:(nonnull UITextRange *)range { LogStub(); }
- (nullable UITextPosition *)textPosition:(NSInteger)offset {
    if (offset < 0 || offset > (NSInteger) self.typed.string.length)
        return nil;
    LRTextPosition *position = [LRTextPosition new];
    position.offset = offset;
    return position;
}
- (id<UITextInputTokenizer>)tokenizer {
    if (_tokenizer == nil)
        _tokenizer = [[UITextInputStringTokenizer alloc] initWithTextInput:self];
    return _tokenizer;
}
- (UITextPosition *)beginningOfDocument {
    return [self textPosition:0];
}
- (CGRect)caretRectForPosition:(nonnull UITextPosition *)position { LogStub(); return CGRectZero; }
- (nullable UITextRange *)characterRangeAtPoint:(CGPoint)point { LogStub(); return nil; }
- (nullable UITextRange *)characterRangeByExtendingPosition:(nonnull UITextPosition *)position inDirection:(UITextLayoutDirection)direction { LogStub(); return nil; }
- (nullable UITextPosition *)closestPositionToPoint:(CGPoint)point { LogStub(); return nil; }
- (nullable UITextPosition *)closestPositionToPoint:(CGPoint)point withinRange:(nonnull UITextRange *)range { LogStub(); return nil; }
- (NSComparisonResult)comparePosition:(nonnull UITextPosition *)position toPosition:(nonnull UITextPosition *)other {
    NSInteger offset = [self offsetFromPosition:position toPosition:other];
    return offset > 0 ? NSOrderedAscending : offset < 0 ? NSOrderedDescending : NSOrderedSame;
}
- (UITextPosition *)endOfDocument {
    return [self textPosition:self.typed.string.length];
}
- (CGRect)firstRectForRange:(nonnull UITextRange *)range { LogStub(); return CGRectZero; }
- (NSDictionary<NSAttributedStringKey,id> *)markedTextStyle { LogStub(); return nil; }
- (void)setMarkedTextStyle:(NSDictionary<NSAttributedStringKey,id> *)markedTextStyle { LogStub(); }
- (NSInteger)offsetFromPosition:(nonnull UITextPosition *)from toPosition:(nonnull UITextPosition *)toPosition {
    if (![from isKindOfClass:LRTextPosition.class] || ![toPosition isKindOfClass:LRTextPosition.class])
        return 0;
    return ((LRTextPosition *) toPosition).offset - ((LRTextPosition *) from).offset;
}
- (nullable UITextPosition *)positionFromPosition:(nonnull UITextPosition *)position inDirection:(UITextLayoutDirection)direction offset:(NSInteger)offset {
    if (direction == UITextLayoutDirectionUp || direction == UITextLayoutDirectionDown)
        return nil;
    return [self positionFromPosition:position offset:direction == UITextLayoutDirectionLeft ? -offset : offset];
}
- (nullable UITextPosition *)positionFromPosition:(nonnull UITextPosition *)position offset:(NSInteger)offset {
    return [position isKindOfClass:LRTextPosition.class] ? [self textPosition:((LRTextPosition *) position).offset + offset] : nil;
}
- (nullable UITextPosition *)positionWithinRange:(nonnull UITextRange *)range farthestInDirection:(UITextLayoutDirection)direction {
    return direction == UITextLayoutDirectionLeft || direction == UITextLayoutDirectionUp ? range.start : range.end;
}
- (nonnull NSArray<UITextSelectionRect *> *)selectionRectsForRange:(nonnull UITextRange *)range { LogStub(); return @[]; }
- (nullable UITextRange *)textRangeFromPosition:(nonnull UITextPosition *)fromPosition toPosition:(nonnull UITextPosition *)toPosition {
    if (![fromPosition isKindOfClass:LRTextPosition.class] || ![toPosition isKindOfClass:LRTextPosition.class])
        return nil;
    NSInteger from = ((LRTextPosition *) fromPosition).offset, to = ((LRTextPosition *) toPosition).offset;
    return [LRTextRange rangeWith:NSMakeRange(MIN(from, to), labs(to - from))];
}

// conforming to UITextInput makes this view default to being an accessibility element, which blocks selecting anything in it
- (BOOL)isAccessibilityElement { return NO; }

@end
