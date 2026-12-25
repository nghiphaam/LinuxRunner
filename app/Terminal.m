//
//  Terminal.m
//  iSH
//
//  Created by Theodore Dubois on 10/18/17.
//

#import "Terminal.h"
#import "LRArgumentBlock.h"
#import "DelayedUITask.h"
#import "UserPreferences.h"
#include "LinuxInterop.h"
#include "fs/devices.h"
#include "fs/tty.h"

extern struct tty_driver ios_pty_driver;

#if !ISH_LINUX
typedef struct tty *tty_t;
#else
typedef struct linux_tty *tty_t;
#endif

@interface Terminal () <WKScriptMessageHandler, WKNavigationDelegate> {
#if !ISH_LINUX
    lock_t _dataLock;
    cond_t _dataConsumed;
#endif
}

@property BOOL loaded;
@property (nonatomic) tty_t tty;
// lock with dataLock for !linux and @synchronized(self) for linux
@property (nonatomic) NSMutableData *pendingData;
// sending output is an asynchronous thing due to javascript, this is used to ensure it doesn't happen twice at once
@property (nonatomic) BOOL outputInProgress;

@property DelayedUITask *refreshTask;
@property BOOL applicationCursor;
@property BOOL programScrolls;
@property BOOL bracketedPaste;
// Input the program has not taken yet, main thread only
@property (nonatomic) NSMutableData *pendingInput;
// The latest output, to draw the terminal again when iOS ends the page's process
@property (nonatomic) NSMutableData *history;
@property (nonatomic) BOOL historyNeedsReplay;
@property (nonatomic) NSUInteger pageGeneration;
@property (nonatomic) NSDate *pageEnded;
@property (nonatomic, copy) NSString *composedText;
@property (nonatomic) NSUInteger windowSizeRequestID;
@property (nonatomic) int lastWindowCols;
@property (nonatomic) int lastWindowRows;

@property NSNumber *terminalsKey;
@property NSUUID *uuid;

@end

@interface CustomWebView : WKWebView
@end
@implementation CustomWebView
- (BOOL)becomeFirstResponder {
    if (@available(iOS 13.4, *)) {
        return [super becomeFirstResponder];
    }
    return NO;
}

- (BOOL)canPerformAction:(SEL)action withSender:(id)sender {
    if (action == @selector(copy:) || action == @selector(paste:)) {
        return NO;
    }
    return [super canPerformAction:action withSender:sender];
}
@end

static NSString *LRTerminalBootstrapBackground(NSString *hex) {
    id setting = [NSUserDefaults.standardUserDefaults objectForKey:@"LinuxRunnerTerminal.trueBlack"];
    if (setting && ![setting boolValue]) return hex;
    UIColor *c = [[UIColor alloc] ish_initWithHexString:hex]; CGFloat r = 1, g = 1, b = 1;
    if ([c getRed:&r green:&g blue:&b alpha:NULL] && (r + g + b) / 3 < 0.3) return @"#000000";
    return hex;
}
@implementation Terminal
@synthesize webView = _webView;

// Output a guest writer can leave here before it has to wait for the main thread.
// With 16 KiB a busy main thread (one pass per screen frame) limited commands
// that print a lot to about 1 MB/s.
static const int BUF_SIZE = 1<<17;
static const int BUF_CAPACITY = 1<<14;
static const NSUInteger HISTORY_SIZE = 1<<18;
static const NSUInteger PENDING_INPUT_MAX = 1<<23;

static NSMapTable<NSNumber *, Terminal *> *terminals;
static NSMapTable<NSUUID *, Terminal *> *terminalsByUUID;

- (instancetype)initWithType:(int)type number:(int)num {
    @synchronized (Terminal.class) {
        self.terminalsKey = @(dev_make(type, num));
        Terminal *terminal = [terminals objectForKey:self.terminalsKey];
        if (terminal)
            return terminal;

        if (self = [super init]) {
            self.pendingData = [[NSMutableData alloc] initWithCapacity:BUF_CAPACITY];
            self.pendingInput = [NSMutableData new];
            self.history = [NSMutableData new];
            self.refreshTask = [[DelayedUITask alloc] initWithTarget:self action:@selector(refresh)];
#if !ISH_LINUX
            lock_init(&_dataLock);
            cond_init(&_dataConsumed);
#endif

            [terminals setObject:self forKey:self.terminalsKey];
            self.uuid = [NSUUID UUID];
            [terminalsByUUID setObject:self forKey:self.uuid];
        }
        return self;
    }
}

- (WKWebView *)webView {
    if (_webView == nil) {
        WKWebViewConfiguration *config = [WKWebViewConfiguration new];
        NSString *bootstrapStyleJSON = [self bootstrapStyleJSONForNewWebView];
        NSString *bootstrapStyleScript = [NSString stringWithFormat:
            @"(() => {"
             "const style = %@;"
             "window.__terminalInitialStyle = style;"
             "const apply = () => {"
                "const root = document.documentElement;"
                "if (!root) return;"
                "if (style.backgroundColor) root.style.setProperty('--terminal-background', style.backgroundColor);"
                "if (style.foregroundColor) root.style.setProperty('--terminal-foreground', style.foregroundColor);"
             "};"
             "apply();"
             "document.addEventListener('DOMContentLoaded', apply, {once: true});"
            "})();", bootstrapStyleJSON];
        WKUserScript *bootstrapStyleUserScript = [[WKUserScript alloc] initWithSource:bootstrapStyleScript
                                                                        injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                                     forMainFrameOnly:YES];
        [config.userContentController addUserScript:bootstrapStyleUserScript];
        [config.userContentController addScriptMessageHandler:self name:@"load"];
        [config.userContentController addScriptMessageHandler:self name:@"log"];
        [config.userContentController addScriptMessageHandler:self name:@"sendInput"];
        [config.userContentController addScriptMessageHandler:self name:@"resize"];
        [config.userContentController addScriptMessageHandler:self name:@"propUpdate"];
        // Make the web view really big so that if a program tries to write to the terminal before it's displayed, the text probably won't wrap too badly.
        CGRect webviewSize = CGRectMake(0, 0, 10000, 10000);
        _webView = [[CustomWebView alloc] initWithFrame:webviewSize configuration:config];
        if (@available(macOS 13.3, iOS 16.4, tvOS 16.4, *))
            _webView.inspectable = YES;
        _webView.layer.drawsAsynchronously = YES;
        _webView.scrollView.scrollEnabled = NO;
        _webView.navigationDelegate = self;
        [self loadPage];
    }
    return _webView;
}

- (void)loadPage {
#if USE_XTERM_RENDERER
    NSURL *xtermHtmlFile = [NSBundle.mainBundle URLForResource:@"xterm-term" withExtension:@"html"];
#else
    NSURL *xtermHtmlFile = [NSBundle.mainBundle URLForResource:@"term" withExtension:@"html"];
#endif
    // Give WebKit access to the containing bundle directory so the
    // terminal frontend can load adjacent classic scripts and assets.
    [_webView loadFileURL:xtermHtmlFile allowingReadAccessToURL:xtermHtmlFile.URLByDeletingLastPathComponent];
}

// iOS ends the web page's process to free memory, mostly while the app is in
// the background. The shell keeps running; without this its terminal stayed
// blank until the app was started again.
- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    NSLog(@"terminal page process ended; loading it again");
    self.loaded = NO;
    self.pageGeneration++;
    self.historyNeedsReplay = YES;
    // Ended again right away: do not feed it the same output a third time.
    if (self.pageEnded != nil && -self.pageEnded.timeIntervalSinceNow < 10)
        self.history.length = 0;
    self.pageEnded = [NSDate date];
#if !ISH_LINUX
    lock(&_dataLock);
    _outputInProgress = NO;
    unlock(&_dataLock);
#else
    @synchronized (self) { _outputInProgress = NO; }
#endif
    [self loadPage];
}

- (NSString *)bootstrapStyleJSONForNewWebView {
    if (self.bootstrapStyleJSON.length > 0)
        return self.bootstrapStyleJSON;

    UserPreferences *prefs = UserPreferences.shared;
    Palette *palette = prefs.palette;
    NSMutableDictionary<NSString *, id> *themeInfo = [@{
        @"fontFamily": prefs.fontFamily,
        @"fontSize": prefs.fontSize,
        @"foregroundColor": palette.foregroundColor,
        @"backgroundColor": LRTerminalBootstrapBackground(palette.backgroundColor),
        @"cursorColor": palette.cursorColor ?: palette.foregroundColor,
        @"blinkCursor": @(prefs.blinkCursor),
        @"cursorShape": prefs.htermCursorShape,
        @"sharpness": [NSUserDefaults.standardUserDefaults stringForKey:@"LinuxRunnerTerminal.sharpness"] ?: @"sharp",
    } mutableCopy];
    if (palette.colorPaletteOverrides)
        themeInfo[@"colorPaletteOverrides"] = palette.colorPaletteOverrides;

    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:themeInfo options:0 error:nil];
    NSString *json = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    return json ?: @"{}";
}

#if !ISH_LINUX
+ (Terminal *)createPseudoTerminal:(struct tty **)tty {
    *tty = pty_open_fake(&ios_pty_driver);
    if (IS_ERR(*tty))
        return nil;
    return (__bridge Terminal *) (*tty)->data;
}
#endif

- (void)setTty:(tty_t)tty {
    @synchronized (self) {
        _tty = tty;
        _lastWindowCols = 0;
        _lastWindowRows = 0;
        _windowSizeRequestID++;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self syncWindowSize];
    });
}

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    if ([message.name isEqualToString:@"load"]) {
        NSLog(@"terminal frontend loaded");
        self.loaded = YES;
        if (self.historyNeedsReplay)
            [self replayHistory];
        else
            [self.refreshTask schedule];
        // make sure this setting works if it's set before loading
        self.enableVoiceOverAnnounce = self.enableVoiceOverAnnounce;
    } else if ([message.name isEqualToString:@"log"]) {
        NSLog(@"%@", message.body);
    } else if ([message.name isEqualToString:@"sendInput"]) {
        if (![message.body isKindOfClass:NSString.class])
            return;
        NSData *data = [message.body dataUsingEncoding:NSUTF8StringEncoding];
        if (data == nil)
            return;
        [self sendInput:data];
    } else if ([message.name isEqualToString:@"resize"]) {
        [self syncWindowSize];
    } else if ([message.name isEqualToString:@"propUpdate"]) {
        if (![message.body isKindOfClass:NSArray.class])
            return;
        NSArray *body = message.body;
        if (body.count != 2 || ![body[0] isKindOfClass:NSString.class])
            return;
        NSString *property = body[0];
        if ([property isEqualToString:@"applicationCursor"] && [body[1] isKindOfClass:NSNumber.class])
            self.applicationCursor = [body[1] boolValue];
        else if ([property isEqualToString:@"bracketedPaste"] && [body[1] isKindOfClass:NSNumber.class])
            self.bracketedPaste = [body[1] boolValue];
        else if ([property isEqualToString:@"wheelMode"] && [body[1] isKindOfClass:NSNumber.class])
            self.programScrolls = [body[1] boolValue];
    }
}

- (void)syncWindowSize {
    NSUInteger requestID;
    @synchronized (self) {
        requestID = ++_windowSizeRequestID;
    }
    [self.webView evaluateJavaScript:@"exports.getSize()" completionHandler:^(NSArray<NSNumber *> *dimensions, NSError *error) {
        if (error != nil || ![dimensions isKindOfClass:NSArray.class] || dimensions.count < 2 ||
            ![dimensions[0] isKindOfClass:NSNumber.class] || ![dimensions[1] isKindOfClass:NSNumber.class])
            return;
        int cols = dimensions[0].intValue;
        int rows = dimensions[1].intValue;
        tty_t tty;
        @synchronized (self) {
            if (requestID != self->_windowSizeRequestID)
                return;
            tty = self->_tty;
            if (cols <= 0 || rows <= 0 || tty == NULL)
                return;
            if (cols == self->_lastWindowCols && rows == self->_lastWindowRows)
                return;
            self->_lastWindowCols = cols;
            self->_lastWindowRows = rows;
        }
#if !ISH_LINUX
        lock(&tty->lock);
        tty_set_winsize(tty, (struct winsize_) {.col = cols, .row = rows});
        unlock(&tty->lock);
#else
        async_do_in_workqueue(^{
            @synchronized (self) {
                if (self->_tty != tty)
                    return;
                tty->ops->resize(tty, cols, rows);
            }
        });
#endif
    }];
}

- (void)setEnableVoiceOverAnnounce:(BOOL)enableVoiceOverAnnounce {
    _enableVoiceOverAnnounce = enableVoiceOverAnnounce;
    [self.webView evaluateJavaScript:[NSString stringWithFormat:@"exports.setAccessibilityEnabled(%@)",
                                      enableVoiceOverAnnounce ? @"true" : @"false"]
                   completionHandler:nil];
}

- (int)sendOutput:(const void *)buf length:(int)len {
#if !ISH_LINUX
    lock(&_dataLock);
    if (!NSThread.isMainThread) {
        // The main thread is the only one that can unblock this, so sleeping here would be a deadlock.
        // The only reason for this to be called on the main thread is if input is echoed.
        while (_pendingData.length > BUF_SIZE)
            wait_for_ignore_signals(&_dataConsumed, &_dataLock, NULL);
    }
    [_pendingData appendBytes:buf length:len];
    [self.refreshTask schedule];
    unlock(&_dataLock);
#else
    @synchronized (self) {
        int room = [self roomForOutput];
        if (len > room)
            len = room;
        if (len > 0) {
            [_pendingData appendBytes:buf length:len];
            [_refreshTask schedule];
        }
    }
#endif
    return len;
}

#if ISH_LINUX
- (int)roomForOutput {
    @synchronized (self) {
        if (_pendingData.length > BUF_SIZE)
            return 0;
        return BUF_SIZE - (int) _pendingData.length;
    }
}
#endif

- (void)sendInput:(NSData *)input {
    tty_t tty;
    @synchronized (self) {
        tty = self->_tty;
    }
    if (tty == NULL || input == nil)
        return;
#if !ISH_LINUX
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self sendInput:input]; });
        return;
    }
    // The tty holds 4 KB. What does not fit waits here in order: the rest of a
    // longer paste used to be lost.
    const char *bytes = input.bytes;
    if (input.length == 1 && (*bytes == 3 || *bytes == 0x1c || *bytes == 0x1a))
        _pendingInput.length = 0;   // Ctrl-C, Ctrl-Z and SIGQUIT's key also stop a paste
    if (_pendingInput.length + input.length > PENDING_INPUT_MAX)
        return;
    BOOL waiting = _pendingInput.length > 0;
    [_pendingInput appendData:input];
    if (!waiting)
        [self sendPendingInput:0.005];
#else
    async_do_in_workqueue(^{
        NSData *inputRef = input;
        @synchronized (self) {
            if (self->_tty != tty)
                return;
            tty->ops->send_input(tty, inputRef.bytes, inputRef.length);
        }
    });
#endif
}

#if !ISH_LINUX
- (void)sendPendingInput:(NSTimeInterval)delay {
    if (_pendingInput.length == 0)
        return;
    tty_t tty;
    @synchronized (self) {
        tty = self->_tty;
    }
    if (tty == NULL) {
        _pendingInput.length = 0;
        return;
    }
    NSData *data = _pendingInput;
    ssize_t taken = tty_input(tty, data.bytes, data.length, 0);
    if (taken > 0) {
        if ((NSUInteger) taken >= data.length)
            _pendingInput.length = 0;
        else
            [_pendingInput replaceBytesInRange:NSMakeRange(0, taken) withBytes:NULL length:0];
        delay = 0.005;
    }
    if (_pendingInput.length == 0)
        return;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t) (delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf sendPendingInput:MIN(delay * 2, 0.25)];
    });
}
#endif

- (void)pasteText:(NSString *)text {
    // Return, as typed; Windows and old Mac line ends count as one.
    text = [text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\r"];
    text = [text stringByReplacingOccurrencesOfString:@"\n" withString:@"\r"];
    if (self.bracketedPaste) {
        // Text that contains the end mark could type commands after it.
        text = [text stringByReplacingOccurrencesOfString:@"\x1b" withString:@""];
        text = [NSString stringWithFormat:@"\x1b[200~%@\x1b[201~", text];
    }
    [self sendInput:[text dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES]];
}

- (void)scrollProgramBy:(CGFloat)dy at:(CGPoint)point began:(BOOL)began {
    if (!self.loaded || !isfinite(dy))
        return;
    [self.webView evaluateJavaScript:[NSString stringWithFormat:@"exports.wheel?.(%f,%f,%f,%@)", dy, point.x, point.y, began ? @"true" : @"false"] completionHandler:nil];
}

- (void)showComposedText:(NSString *)text {
    if (!self.loaded || [self.composedText ?: @"" isEqualToString:text])
        return;
    self.composedText = text;
    [self.webView callAsyncJavaScript:@"exports.setComposedText?.(text)" arguments:@{@"text": text} inFrame:nil
                       inContentWorld:WKContentWorld.pageWorld completionHandler:nil];
}

- (void)clearScrollback {
    self.history.length = 0;
    [self.webView evaluateJavaScript:@"exports.clearScrollback()" completionHandler:nil];
}

// Main thread. Keeps the end of the output, starting at a line.
- (void)rememberOutput:(NSData *)data {
    [_history appendData:data];
    if (_history.length <= 2 * HISTORY_SIZE)
        return;
    NSUInteger cut = _history.length - HISTORY_SIZE;
    const char *bytes = _history.bytes, *line = memchr(bytes + cut, '\n', HISTORY_SIZE);
    if (line != NULL)
        cut = line + 1 - bytes;
    [_history replaceBytesInRange:NSMakeRange(0, cut) withBytes:NULL length:0];
}

- (void)replayHistory {
    self.historyNeedsReplay = NO;
#if !ISH_LINUX
    lock(&_dataLock);
    _outputInProgress = YES;
    unlock(&_dataLock);
#else
    @synchronized (self) { _outputInProgress = YES; }
#endif
    NSUInteger generation = self.pageGeneration;
    NSString *text = [[NSString alloc] initWithBytes:_history.bytes length:_history.length encoding:NSISOLatin1StringEncoding];
    [self.webView callAsyncJavaScript:@"return exports.replay?.(data)" arguments:@{@"data": text ?: @""} inFrame:nil
                       inContentWorld:WKContentWorld.pageWorld completionHandler:^(id result, NSError *error) {
        if (generation != self.pageGeneration)
            return;
        // A full-screen program draws its screen again when the size is set.
        @synchronized (self) {
            self->_lastWindowCols = 0;
            self->_lastWindowRows = 0;
        }
        [self syncWindowSize];
        [self outputDone];
    }];
}

- (void)outputDone {
    BOOL needsRefresh = NO;
#if !ISH_LINUX
    lock(&_dataLock);
    _outputInProgress = NO;
    needsRefresh = _pendingData.length > 0;
    unlock(&_dataLock);
#else
    @synchronized (self) {
        _outputInProgress = NO;
        needsRefresh = _pendingData.length > 0;
    }
#endif
    if (needsRefresh)
        [self.refreshTask schedule];
}

- (NSString *)arrow:(char)direction {
    return [NSString stringWithFormat:@"\x1b%c%c", self.applicationCursor ? 'O' : '[', direction];
}

- (void)refresh {
    if (!self.loaded)
        return;

#if !ISH_LINUX
    lock(&_dataLock);
    if (_outputInProgress) {
        unlock(&_dataLock);
        return;
    }
    NSData *data = _pendingData;
    if (data.length == 0) {
        unlock(&_dataLock);
        return;
    }
    _pendingData = [[NSMutableData alloc] initWithCapacity:BUF_CAPACITY];
    _outputInProgress = YES;
    notify(&self->_dataConsumed);
    unlock(&_dataLock);
#else
    NSData *data;
    @synchronized (self) {
        if (_outputInProgress)
            return;
        data = _pendingData;
        if (data.length == 0)
            return;
        _pendingData = [[NSMutableData alloc] initWithCapacity:BUF_CAPACITY];
        _outputInProgress = YES;
        tty_t tty = self->_tty;
        if (tty != NULL)
            async_do_in_irq(^{
                @synchronized (self) {
                    if (self->_tty != tty)
                        return;
                    tty->ops->can_output(tty);
                }
            });
    }
#endif

    [self rememberOutput:data];
    NSUInteger generation = self.pageGeneration;
    NSString *dataString = [[NSString alloc] initWithBytes:data.bytes length:data.length encoding:NSISOLatin1StringEncoding];
    // Passed as an argument: writing the text into JavaScript source had it
    // escaped, copied and compiled as a new program for every piece of output.
    // The page answers late when it has too much left to draw, which holds the
    // writer back instead of letting the backlog grow (exports.write).
    [self.webView callAsyncJavaScript:@"return exports.write(data)" arguments:@{@"data": dataString ?: @""} inFrame:nil
                       inContentWorld:WKContentWorld.pageWorld completionHandler:^(id result, NSError *error) {
        if (generation != self.pageGeneration)
            return;   // that page is gone; the new one gets the output from history
        [self outputDone];
        if (error != nil) {
            NSLog(@"error sending bytes to the terminal: %@", error);
            return;
        }
    }];
}

// argv as do_execve takes it: each string NUL-terminated, then one more NUL.
// Sized to the command: a fixed buffer used to cut a long command off without
// a word (NixOS's boot script, 4392 bytes, lost its tail and bash exited 2).
+ (NSData *)argumentBlockForCommand:(NSArray<NSString *> *)command {
    return LRArgumentBlock(command);
}

// Fixed-buffer form, kept for callers with a known small command. Returns NO
// (and writes an empty argument list) when the command does not fit, instead
// of truncating it or writing past the buffer.
+ (BOOL)convertCommand:(NSArray<NSString *> *)command toArgs:(char *)argv limitSize:(size_t)maxSize {
    NSData *block = [self argumentBlockForCommand:command];
    if (maxSize < 2) return NO;
    if (block.length > maxSize) { argv[0] = argv[1] = '\0'; return NO; }
    memcpy(argv, block.bytes, block.length);
    return YES;
}

+ (Terminal *)terminalWithType:(int)type number:(int)number {
    return [[Terminal alloc] initWithType:type number:number];
}

+ (Terminal *)terminalWithUUID:(NSUUID *)uuid {
    @synchronized (Terminal.class) {
        return [terminalsByUUID objectForKey:uuid];
    }
}

- (BOOL)foregroundCommandRunning {
#if !ISH_LINUX
    // Two plain reads under the same lock tty cleanup uses to clear _tty (no
    // tty->lock: cleanup may hold it while taking this one).
    @synchronized (self) {
        tty_t tty = self->_tty;
        if (tty == NULL) return NO;
        pid_t_ fg = tty->fg_group, session = tty->session;
        return fg > 0 && session > 0 && fg != session;
    }
#else
    return NO;
#endif
}

- (void)destroy {
    tty_t tty = self.tty;
    if (tty != NULL) {
#if !ISH_LINUX
        if (tty != NULL) {
            lock(&tty->lock);
            tty_hangup(tty);
            unlock(&tty->lock);
        }
#else
        tty->ops->hangup(tty);
#endif
    }
    @synchronized (Terminal.class) {
        [terminals removeObjectForKey:self.terminalsKey];
    }
}

+ (void)initialize {
    if (self == Terminal.class) {
        terminals = [NSMapTable strongToWeakObjectsMapTable];
        terminalsByUUID = [NSMapTable strongToWeakObjectsMapTable];
    }
}

@end

#if ISH_LINUX
nsobj_t Terminal_terminalWithType_number(int type, int number) {
    return CFBridgingRetain([Terminal terminalWithType:type number:number]);
}
int Terminal_sendOutput_length(nsobj_t _self, const char *data, int size) {
    return [(__bridge Terminal *) _self sendOutput:data length:size];
}
int Terminal_roomForOutput(nsobj_t _self) {
    return [(__bridge Terminal *) _self roomForOutput];
}
void Terminal_setLinuxTTY(nsobj_t _self, struct linux_tty *tty) {
    return [(__bridge Terminal *) _self setTty:tty];
}
#endif

#if !ISH_LINUX
static int ios_tty_init(struct tty *tty) {
    // This is called with ttys_lock but that results in deadlock since the main thread can also acquire ttys_lock. So release it.
    unlock(&ttys_lock);
    void (^init_block)(void) = ^{
        Terminal *terminal = [Terminal terminalWithType:tty->type number:tty->num];
        tty->data = (void *) CFBridgingRetain(terminal);
        terminal.tty = tty;
    };
    if ([NSThread isMainThread])
        init_block();
    else
        dispatch_sync(dispatch_get_main_queue(), init_block);

    lock(&ttys_lock);
    return 0;
}

extern struct tty_driver ios_console_driver;
#ifdef LINUXRUNNER
void LRBootEvent(const char *message);
// The system console (pid 1's stdout/stderr) has no terminal anyone reads at
// boot: keep its first lines in the persistent startup log, so a failing init
// says why (NixOS's init exited 2 with a bash message nobody could see).
static void ios_console_log(struct tty *tty, const void *buf, size_t len) {
    static _Atomic size_t logged;
    if (tty->driver != &ios_console_driver || tty->num != 1 || len == 0) return;   // the boot console only, never a user terminal
    size_t room = 8192 > logged ? 8192 - logged : 0;
    if (room == 0) return;
    size_t take = len < room ? len : room;
    logged += take;
    char line[1100];
    for (size_t at = 0; at < take; ) {
        size_t n = take - at < 1000 ? take - at : 1000;
        int k = snprintf(line, sizeof line, "[CONSOLE] %.*s", (int) n, (const char *) buf + at);
        for (int i = 0; i < k; i++) if (line[i] == '\n' || line[i] == '\r') line[i] = ' ';
        LRBootEvent(line);
        at += n;
    }
}
#endif
static int ios_tty_write(struct tty *tty, const void *buf, size_t len, bool blocking) {
#ifdef LINUXRUNNER
    ios_console_log(tty, buf, len);
#endif
    Terminal *terminal = (__bridge Terminal *) tty->data;
    return [terminal sendOutput:buf length:(int) len];
}

static void ios_tty_cleanup(struct tty *tty) {
    Terminal *terminal = CFBridgingRelease(tty->data);
    tty->data = NULL;
    terminal.tty = NULL;
}

struct tty_driver_ops ios_tty_ops = {
    .init = ios_tty_init,
    .write = ios_tty_write,
    .cleanup = ios_tty_cleanup,
};
DEFINE_TTY_DRIVER(ios_console_driver, &ios_tty_ops, TTY_CONSOLE_MAJOR, 64);
struct tty_driver ios_pty_driver = {.ops = &ios_tty_ops};
#endif
