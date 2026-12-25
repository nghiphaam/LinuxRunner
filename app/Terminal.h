//
//  Terminal.h
//  iSH
//
//  Created by Theodore Dubois on 10/18/17.
//

#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>

struct tty;

@interface Terminal : NSObject

+ (Terminal *)terminalWithType:(int)type number:(int)number;
#if !ISH_LINUX
// Returns a strong struct tty and a Terminal that has a weak reference to the same tty
+ (Terminal *)createPseudoTerminal:(struct tty **)tty;
#endif

+ (Terminal *)terminalWithUUID:(NSUUID *)uuid;
@property (readonly) NSUUID *uuid;

+ (NSData *)argumentBlockForCommand:(NSArray<NSString *> *)command;
+ (BOOL)convertCommand:(NSArray<NSString *> *)command toArgs:(char *)argv limitSize:(size_t)maxSize;

- (int)sendOutput:(const void *)buf length:(int)len;
- (void)sendInput:(NSData *)input;
/// Text from the clipboard: marked as pasted for programs that ask for it
/// (bracketed paste), so a shell or editor does not run or reindent it.
- (void)pasteText:(NSString *)text;
/// A drag for the program: rows for a full-screen program or one that reads the mouse.
- (void)scrollProgramBy:(CGFloat)dy at:(CGPoint)point began:(BOOL)began;

- (NSString *)arrow:(char)direction;
@property (readonly) BOOL applicationCursor;
// Use KVO on this: a drag scrolls inside the program, there is no history to show.
@property (readonly) BOOL programScrolls;
- (void)clearScrollback;
/// Text a keyboard is composing, drawn at the cursor; empty: none.
- (void)showComposedText:(NSString *)text;

// Make this terminal no longer be the singleton terminal with its type and number. Will happen eventually if all references go away, but sometimes you want it to happen now.
- (void)destroy;
/// A command (not the shell) owns the terminal's foreground: the tty's
/// foreground process group differs from its session. Keep Screen Awake uses it.
- (BOOL)foregroundCommandRunning;

@property (readonly) WKWebView *webView;
@property (nonatomic, copy) NSString *bootstrapStyleJSON;
@property (nonatomic) BOOL enableVoiceOverAnnounce;
// Use KVO on this
@property (readonly) BOOL loaded;

@end

extern struct tty_driver ios_console_driver;
