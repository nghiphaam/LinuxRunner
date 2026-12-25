// Host unit test for app/LinuxRunner/TypedText.h: a program with a line editor
// (one Backspace removes one letter) must end up with the text the keyboard has.
// Any Foundation will do, for example on a Mac:
//   clang -fobjc-arc -framework Foundation -I app/LinuxRunner tests/linuxrunner/input/typed_text_test.m -o /tmp/tt && /tmp/tt
#import "TypedText.h"
#include <stdio.h>
static int fails;
static NSMutableString *line;   // what the program shows
static void type(NSString *keys) {
    for (NSUInteger i = 0; i < keys.length; i++) {
        unichar c = [keys characterAtIndex:i];
        if (c != 0x7f) { [line appendString:[keys substringWithRange:NSMakeRange(i, 1)]]; continue; }
        // readline: back over zero width characters to the letter that carries them
        BOOL zero = YES;
        while (line.length && zero) {
            NSUInteger n = line.length > 1 && ([line characterAtIndex:line.length - 1] & 0xfc00) == 0xdc00 ? 2 : 1;
            uint32_t last = [line characterAtIndex:line.length - 1];
            zero = n == 1 && LRZeroWidth(last);
            [line deleteCharactersInRange:NSMakeRange(line.length - n, n)];
        }
    }
}
static void check(const char *name, BOOL ok) { printf("%s %s\n", ok ? "PASS" : "FAIL", name); fails += !ok; }
static void expect(const char *name, NSString *want) {
    BOOL ok = [line isEqualToString:want];
    printf("%s %s%s%s\n", ok ? "PASS" : "FAIL", name, ok ? "" : ": got ", ok ? "" : line.UTF8String); fails += !ok;
}
#define START LRTypedText *t = [LRTypedText new]; line = [NSMutableString string]
#define END_AT NSMakeRange(t.string.length, 0)
static NSRange back(LRTypedText *t, NSUInteger n) { return NSMakeRange(t.string.length - n, n); }

int main(void) {
    @autoreleasepool {
        { START; // Telex by Backspace and insert: t i e (e -> delete, ê) n g (s -> delete ê n g ...)
          for (NSString *c in @[@"t", @"i", @"e"]) type([t insert:c]);
          type([t deleteBackward]); type([t insert:@"ê"]); type([t insert:@"n"]); type([t insert:@"g"]);
          for (int i = 0; i < 3; i++) type([t deleteBackward]);
          type([t insert:@"ếng"]); expect("Telex with Backspace", @"tiếng"); check("nothing of ours", !t.changedByUs); }
        { START; // Telex by replacing a range
          for (NSString *c in @[@"V", @"i", @"e"]) type([t insert:c]);
          type([t replace:back(t, 1) with:@"ê"]); type([t insert:@"t"]); type([t replace:back(t, 2) with:@"ệt"]);
          expect("Telex with replaceRange", @"Việt"); check("the keyboard sees its text", [t.string hasSuffix:@" Việt"]); }
        { START; // a tone inside the word: only the changed end is sent again
          type([t insert:@"hoan"]); NSString *keys = [t replace:back(t, 3) with:@"oàn"]; type(keys);
          expect("tone inside a word", @"hoàn"); check("shortest change", [keys isEqualToString:@"\x7f\x7fàn"]); }
        { START; // a keyboard that adds a combining mark alone
          type([t insert:@"e"]); type([t insert:@"\u0302"]); type([t insert:@"\u0301"]); expect("combining marks", @"ế");
          type([t deleteBackward]); expect("and one Backspace", @""); check("keyboard's text is gone too", t.string.length == LR_TYPED_LEAD); }
        { START; // decomposed text from a keyboard or dictation arrives composed
          type([t insert:@"Tie\u0302\u0301ng Vie\u0323\u0302t"]); expect("decomposed text", @"Tiếng Việt"); }
        { START; // marked text (Telex on some keyboards, Chinese, Japanese)
          [t setMarked:@"d" selection:NSMakeRange(1, 0)]; [t setMarked:@"đ" selection:NSMakeRange(1, 0)];
          expect("nothing sent while composing", @""); check("shown", [t.markedString isEqualToString:@"đ"]);
          [t setMarked:@"đi" selection:NSMakeRange(2, 0)]; type([t commitMarked]); type([t insert:@" "]); expect("commit", @"đi ");
          [t setMarked:@"xx" selection:NSMakeRange(2, 0)]; type([t insert:@"点点"]); expect("chosen candidate", @"đi 点点");
          [t setMarked:@"x" selection:NSMakeRange(1, 0)]; type([t deleteBackward]); expect("Backspace while composing", @"đi 点点");
          [t setMarked:@"x" selection:NSMakeRange(1, 0)]; [t setMarked:nil selection:NSMakeRange(0, 0)]; type([t commitMarked]); expect("composition cancelled", @"đi 点点"); }
        { START; // Backspace over text the program has and the keyboard never saw
          type(@"git status"); for (int i = 0; i < 9; i++) type([t deleteBackward]); expect("Backspace beyond typed text", @"g");
          check("the keyboard always has something to delete", t.string.length == LR_TYPED_LEAD && t.selection.location == LR_TYPED_LEAD && t.changedByUs);
          type([t insert:@"o"]); expect("then typing", @"go"); }
        { START; type(@"abcdef"); type([t insert:@"xy"]); type([t replace:NSMakeRange(LR_TYPED_LEAD - 2, 4) with:@""]); expect("word delete over both", @"abcd"); }
        { START; // the double space shortcut, both ways keyboards do it
          type([t insert:@"ls"]); type([t insert:@" "]); type([t deleteBackward]); type([t insert:@". "]); expect("no full stop, Backspace form", @"ls  ");
          check("the keyboard is told", t.changedByUs);
          type([t insert:@"x"]); type([t insert:@" "]); type([t replace:back(t, 1) with:@". "]); expect("no full stop, replace form", @"ls  x  "); }
        { START; type([t insert:@"a"]); type([t insert:@". "]); expect("a typed full stop stays", @"a. "); }
        { START; type([t insert:@"👨‍👩‍👧"]); type([t insert:@"✌️"]); type([t deleteBackward]); expect("emoji with a selector", @"👨‍👩‍👧"); type([t deleteBackward]); check("joined emoji", [line isEqualToString:[t.string substringFromIndex:LR_TYPED_LEAD]]); }
        { START; type([t insert:@"mot"]); [t reset]; check("after Enter a new text", t.string.length == LR_TYPED_LEAD && t.changedByUs); line.string = @""; type([t insert:@"ộ"]); expect("not joined with the last line", @"ộ"); }
        { START; for (int i = 0; i < 200; i++) type([t insert:@"từ "]); check("bounded", t.string.length <= LR_TYPED_MAX + 8); check("nothing lost", line.length == 600); }
        { START; type([t insert:@"abc"]); type([t replace:NSMakeRange(900, 5) with:@"d"]); expect("a range outside", @"abcd"); [t select:NSMakeRange(700, 3)]; check("selection clamped", NSMaxRange(t.selection) == t.string.length); }
        // Random edits: the program always has exactly the keyboard's text.
        srandom(1); int bad = 0; NSArray *pieces = @[@"a", @"ê", @"ế", @"đ", @"ương", @"\u0301", @" ", @"x y", @"", @"ộ", @"👍"];
        for (int run = 0; run < 3000 && !bad; run++) {
            START;
            for (int step = 0; step < 25; step++) {
                NSString *p = [pieces objectAtIndex:random() % pieces.count];
                switch (random() % 4) {
                    case 0: case 1: type([t insert:p]); break;
                    case 2: if (t.string.length > LR_TYPED_LEAD) type([t deleteBackward]); break;
                    default: { NSUInteger n = t.string.length - LR_TYPED_LEAD; NSUInteger a = random() % (n + 1);
                        NSRange r = NSMakeRange(LR_TYPED_LEAD + a, 0); if (a < n) r = [t.string rangeOfComposedCharacterSequencesForRange:NSMakeRange(LR_TYPED_LEAD + a, 1 + random() % (n - a))];
                        if (r.location < LR_TYPED_LEAD) break; type([t replace:r with:p]); [t select:END_AT]; }
                }
                NSString *want = [t.string substringFromIndex:LR_TYPED_LEAD].precomposedStringWithCanonicalMapping;
                if (![line isEqualToString:want]) { printf("FAIL random run %d step %d: \"%s\" want \"%s\"\n", run, step, line.UTF8String, want.UTF8String); bad = 1; break; }
            }
        }
        check("random edits", !bad);
    }
    puts(fails ? "FAILED" : "PASS typed text"); return fails != 0;
}
