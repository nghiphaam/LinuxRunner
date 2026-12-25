// The text the keyboard believes it is editing.
//
// iOS keyboards do more than insert letters. Vietnamese (Telex, VNI, VIQR) and
// other composing keyboards read the text before the cursor and replace part of
// it: "tie" + "e" makes "tiê". A terminal has no such text, so this keeps what
// was typed since the last key that is not text, and turns each edit into the
// keys a program understands: Backspaces, then the new letters.
//
// Foundation only, no UIKit; tested by tests/linuxrunner/input/typed_text_test.m.
#ifndef LR_TYPED_TEXT_H
#define LR_TYPED_TEXT_H
#import <Foundation/Foundation.h>

// A keyboard stops repeating Backspace when it sees nothing before the cursor,
// but there may be plenty in the terminal (a completed command, history). So a
// few spaces always stand before the typed text. They are not in the terminal.
#define LR_TYPED_LEAD 6
#define LR_TYPED_MAX 400

@interface LRTypedText : NSObject {
    NSMutableString *_text;
    NSRange _selection, _marked;
    BOOL _deletedSpace, _changedByUs;
}
@property (readonly) NSString *string;         // lead, typed text and any marked text
@property (readonly) NSRange selection;
@property (readonly) NSRange marked;           // location NSNotFound without marked text
@property (readonly) NSString *markedString;   // still being composed: not sent yet
// The string changed in a way the keyboard did not ask for; tell it, then clear.
@property BOOL changedByUs;
// Each returns the keys to send to the program, possibly none.
- (NSString *)insert:(NSString *)text;
- (NSString *)deleteBackward;
- (NSString *)replace:(NSRange)range with:(NSString *)text;
- (NSString *)commitMarked;
- (void)setMarked:(NSString *)text selection:(NSRange)selection;
- (void)select:(NSRange)range;
- (void)reset;
@end

// Does one Backspace of a line editor remove this together with the letter
// before it? (Zero width: combining marks, joiners, emoji variation selectors.)
static inline BOOL LRZeroWidth(uint32_t c) {
    return (c >= 0x300 && c <= 0x36f) || (c >= 0x1ab0 && c <= 0x1aff) || (c >= 0x1dc0 && c <= 0x1dff) ||
        (c >= 0x200b && c <= 0x200f) || (c >= 0x20d0 && c <= 0x20ff) || (c >= 0xfe00 && c <= 0xfe0f) ||
        (c >= 0xfe20 && c <= 0xfe2f) || (c >= 0xe0100 && c <= 0xe01ef);
}

// The keys that turn before into after, the cursor being at the end of both.
static inline NSString *LRKeysForChange(NSString *before, NSString *after) {
    // One letter, one character: programs and fonts handle "ế" better than an
    // "e" followed by two marks, and one Backspace removes it.
    before = before.precomposedStringWithCanonicalMapping;
    after = after.precomposedStringWithCanonicalMapping;
    NSUInteger same = 0, limit = MIN(before.length, after.length);
    while (same < limit && [before characterAtIndex:same] == [after characterAtIndex:same]) same++;
    // Never cut a letter with its marks, or an emoji, in two.
    while (same > 0 &&
           ((same < before.length && [before rangeOfComposedCharacterSequenceAtIndex:same].location != same) ||
            (same < after.length && [after rangeOfComposedCharacterSequenceAtIndex:same].location != same))) same--;
    NSMutableString *keys = [NSMutableString string];
    for (NSUInteger i = same; i < before.length; i++) {
        uint32_t c = [before characterAtIndex:i];
        if (c >= 0xd800 && c < 0xdc00 && i + 1 < before.length)
            c = 0x10000 + ((c - 0xd800) << 10) + ([before characterAtIndex:++i] - 0xdc00);
        if (!LRZeroWidth(c) || i == same) [keys appendString:@"\x7f"];
    }
    [keys appendString:[after substringFromIndex:same]];
    return keys;
}

@implementation LRTypedText
@synthesize changedByUs = _changedByUs;

- (instancetype)init {
    if (self = [super init]) {
        _text = [NSMutableString new];
        [self reset];
        _changedByUs = NO;
    }
    return self;
}
- (NSString *)string { return [_text copy]; }
- (NSRange)selection { return _selection; }
- (NSRange)marked { return _marked; }
- (NSString *)markedString { return _marked.location == NSNotFound ? @"" : [_text substringWithRange:_marked]; }

- (void)reset {
    NSString *lead = [@"" stringByPaddingToLength:LR_TYPED_LEAD withString:@" " startingAtIndex:0];
    if (![_text isEqualToString:lead] || _marked.location != NSNotFound) _changedByUs = YES;
    [_text setString:lead];
    _selection = NSMakeRange(_text.length, 0);
    _marked = NSMakeRange(NSNotFound, 0);
    _deletedSpace = NO;
}

- (NSRange)clamp:(NSRange)range {
    NSUInteger start = MIN(range.location, _text.length);
    return NSMakeRange(start, MIN(range.length, _text.length - start));
}
// What the program has: without the lead and what is still being composed.
- (NSString *)sent {
    NSMutableString *text = [_text mutableCopy];
    if (_marked.location != NSNotFound) [text deleteCharactersInRange:_marked];
    return text.length > LR_TYPED_LEAD ? [text substringFromIndex:LR_TYPED_LEAD] : @"";
}

- (NSString *)replace:(NSRange)range with:(NSString *)text {
    range = [self clamp:range];
    text = text ?: @"";
    NSString *before = [self sent];
    BOOL intoLead = range.location < LR_TYPED_LEAD;
    NSUInteger leadDeleted = intoLead ? MIN(NSMaxRange(range), LR_TYPED_LEAD) - range.location : 0;
    // "." for two spaces is a shortcut for prose. A command needs its spaces.
    BOOL shortcut = [text isEqualToString:@". "] &&
        (_deletedSpace || (range.length && [[_text substringWithRange:range] isEqualToString:@" "]));
    if (shortcut) {
        text = _deletedSpace ? @"  " : @" ";
        if (!_deletedSpace) range = NSMakeRange(NSMaxRange(range), 0);
        _changedByUs = YES;
    }
    _deletedSpace = NO;
    _marked = NSMakeRange(NSNotFound, 0);
    if (intoLead) {
        // The keyboard deleted text it cannot see: that many Backspaces more.
        // What was typed after the lead goes with it only if it was in the range.
        NSUInteger end = NSMaxRange(range);
        NSString *rest = [_text substringFromIndex:MAX(end, (NSUInteger) LR_TYPED_LEAD)];
        NSString *after = [text stringByAppendingString:rest];
        NSMutableString *keys = [NSMutableString string];
        if (before.length == 0 || leadDeleted == 0) {
            for (NSUInteger i = 0; i < leadDeleted; i++) [keys appendString:@"\x7f"];
            [keys appendString:LRKeysForChange(before, after)];
        } else {
            [keys appendString:LRKeysForChange(before, @"")];
            for (NSUInteger i = 0; i < leadDeleted; i++) [keys appendString:@"\x7f"];
            [keys appendString:LRKeysForChange(@"", after)];
        }
        [self reset];
        [_text appendString:after];
        _selection = NSMakeRange(_text.length - rest.length, 0);
        _changedByUs = YES;
        return keys;
    }
    [_text replaceCharactersInRange:range withString:text];
    _selection = NSMakeRange(range.location + text.length, 0);
    return LRKeysForChange(before, [self sent]);
}

- (NSString *)insert:(NSString *)text {
    NSRange target = _marked.location != NSNotFound ? _marked : _selection;
    NSString *keys;
    if (_marked.location != NSNotFound) {
        // Nothing of the marked text was sent.
        NSString *before = [self sent];
        [_text replaceCharactersInRange:target withString:text];
        _marked = NSMakeRange(NSNotFound, 0);
        _selection = NSMakeRange(target.location + text.length, 0);
        _deletedSpace = NO;
        keys = LRKeysForChange(before, [self sent]);
    } else {
        keys = [self replace:target with:text];
    }
    // A long line: forget its beginning between two words.
    if (_text.length > LR_TYPED_MAX && [text hasSuffix:@" "] && NSMaxRange(_selection) == _text.length) [self reset];
    return keys;
}

- (NSString *)deleteBackward {
    if (_marked.location != NSNotFound) {
        [_text deleteCharactersInRange:_marked];
        _selection = NSMakeRange(_marked.location, 0);
        _marked = NSMakeRange(NSNotFound, 0);
        return @"";
    }
    NSRange range = _selection;
    if (range.length == 0) {
        if (range.location == 0) return @"\x7f";
        range = [_text rangeOfComposedCharacterSequenceAtIndex:range.location - 1];
    }
    BOOL space = range.location >= LR_TYPED_LEAD && NSMaxRange(range) == _text.length &&
        [[_text substringWithRange:range] isEqualToString:@" "];
    NSString *keys = [self replace:range with:@""];
    _deletedSpace = space;
    return keys;
}

- (void)setMarked:(NSString *)text selection:(NSRange)selection {
    NSRange target = _marked.location != NSNotFound ? _marked : NSMakeRange(NSMaxRange(_selection), 0);
    text = text ?: @"";
    [_text replaceCharactersInRange:target withString:text];
    _marked = text.length ? NSMakeRange(target.location, text.length) : NSMakeRange(NSNotFound, 0);
    NSUInteger start = MIN(selection.location, text.length);
    _selection = NSMakeRange(target.location + start, MIN(selection.length, text.length - start));
    _deletedSpace = NO;
}
- (NSString *)commitMarked {
    return _marked.location == NSNotFound ? @"" : [self insert:self.markedString];
}
- (void)select:(NSRange)range { _selection = [self clamp:range]; }
@end
#endif
