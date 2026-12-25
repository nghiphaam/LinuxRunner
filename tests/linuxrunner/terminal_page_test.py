#!/usr/bin/env python3
"""Tests the terminal page (app/terminal/xterm-term.html) in a browser with touch
events and a stand-in for the native side. Needs playwright with Chromium.
  python3 tests/linuxrunner/terminal_page_test.py [directory of the page]"""
import pathlib, sys
from playwright.sync_api import sync_playwright

page_dir = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else pathlib.Path(__file__).parents[2] / 'app/terminal').resolve()
failed = 0


def check(name, got, want):
    global failed
    ok = want(got) if callable(want) else got == want
    failed += not ok
    print(('ok   ' if ok else 'FAIL ') + name + ('' if ok else f': got {got!r}'))


with sync_playwright() as p:
    browser = p.chromium.launch(args=['--allow-file-access-from-files'])
    context = browser.new_context(viewport={'width': 390, 'height': 500}, device_scale_factor=3, has_touch=True)
    page = context.new_page()
    errors = []
    page.on('pageerror', lambda e: errors.append(str(e)))
    page.add_init_script("""window.msgs=[];window.webkit={messageHandlers:new Proxy({},
        {get:(_,k)=>({postMessage(m){msgs.push([k,m])}})})}""")
    page.goto(f'file://{page_dir}/xterm-term.html')
    page.wait_for_function("document.querySelector('.xterm-screen')&&window.exports.getSize()[0]>0&&msgs.some(m=>m[0]=='load')")
    cols, rows = page.evaluate('exports.getSize()')
    width, height = page.evaluate('exports.getCharacterSize()')
    left, top = page.evaluate("(()=>{const r=document.querySelector('.xterm-screen').getBoundingClientRect();return [r.left,r.top]})()")

    def write(text):
        page.evaluate("async d=>{await exports.write(d);await new Promise(r=>setTimeout(r,60))}", text.encode().decode('latin1'))

    def sent():
        return page.evaluate("(()=>{const r=msgs.filter(m=>m[0]=='sendInput').map(m=>m[1]).join('');msgs=msgs.filter(m=>m[0]!='sendInput');return r})()")

    def last(name):
        return page.evaluate("n=>msgs.filter(m=>m[0]==n).map(m=>m[1]).pop()", name)

    def prop(name):
        return page.evaluate("n=>msgs.filter(m=>m[0]=='propUpdate'&&m[1][0]==n).map(m=>m[1][1]).pop()", name)

    def tap(col, row):
        page.evaluate("msgs=msgs.filter(m=>m[0]!='focus'&&m[0]!='openLink')")
        page.touchscreen.tap(left + (col + .5) * width, top + (row + .5) * height)

    # Wide characters: the cursor is where wcwidth() puts it.
    write('\x1bc')
    for text, columns in (('é', 1), ('Tiếng Việt', 10), ('✅', 2), ('🚀', 2), ('中文', 4), ('⚡', 2), ('\ue0a0', 1), ('─', 1), ('e\u0301', 1)):
        write('\r\x1b[K' + text + '\x1b[6n')
        check(f'width of {text!r}', sent(), f'\x1b[1;{columns + 1}R')

    # Addresses open on a tap.
    write('\x1bc')
    url = 'https://example.com/a_(b)/' + 'x' * cols + '?q=1&r=2#end'
    write('See (https://ubuntu.com/server). Then\r\n' + url + ' next\r\nplain text\r\n')
    tap(8, 0); check('link in a sentence', last('openLink'), 'https://ubuntu.com/server')
    check('a link does not open the keyboard', last('focus'), None)
    tap(3, 1); check('wrapped link, first row', last('openLink'), url)
    tap(3, 2); check('wrapped link, second row', last('openLink'), url)
    tap(2, 0); check('text beside a link', last('openLink'), None)
    tap(34, 0); check('text after a link', last('openLink'), None)
    tap(3, 3 if len(url) < 2 * cols else 4); check('plain text', last('openLink'), None)
    check('a tap opens the keyboard', page.evaluate("msgs.some(m=>m[0]=='focus')"), True)
    check('a tap sends nothing at a prompt', sent(), '')

    # Modes the native side follows.
    check('bracketed paste off', prop('bracketedPaste'), False)
    write('\x1b[?2004h'); check('bracketed paste on', prop('bracketedPaste'), True)
    check('history scrolls at a prompt', prop('wheelMode'), False)
    page.evaluate('exports.wheel(100,50,50,true)'); check('no wheel at a prompt', sent(), '')

    # Full-screen program without mouse: arrow keys.
    write('\x1b[?1049h'); check('drags go to a full-screen program', prop('wheelMode'), True)
    page.evaluate('([h])=>{exports.wheel(h*2.5,50,50,true);exports.wheel(h*.5,50,50,false)}', [height]); check('drag down', sent(), '\x1b[A' * 3)
    write('\x1b[?1h'); page.evaluate('([h])=>exports.wheel(-h*2,50,50,true)', [height]); check('drag up, application keys', sent(), '\x1bOB' * 2)
    # With mouse: wheel reports and clicks.
    write('\x1b[?1000h\x1b[?1006h')
    page.evaluate('([h,x,y])=>exports.wheel(h,x,y,true)', [height, left + 4.5 * width, top + 6.5 * height]); check('wheel up', sent(), '\x1b[<64;5;7M')
    page.evaluate('([h,x,y])=>exports.wheel(-h,x,y,true)', [height, left + 4.5 * width, top + 6.5 * height]); check('wheel down', sent(), '\x1b[<65;5;7M')
    tap(9, 3); check('tap is a click', sent(), '\x1b[<0;10;4M\x1b[<0;10;4m')
    write('\x1b[?1000l\x1b[?1006l\x1b[?1049l\x1b[?1l'); check('back to the prompt', prop('wheelMode'), False)
    tap(9, 3); check('no click after the mouse is off', sent(), '')

    # Text a keyboard is composing is drawn at the cursor and not sent.
    write('\x1bc$ ')
    page.evaluate("exports.setComposedText('nghiê')")
    box = page.evaluate("(()=>{const e=document.getElementById('composed-text'),r=e.getBoundingClientRect();return [e.textContent,r.left,r.top]})()")
    check('composing text at the cursor', (box[0], round((box[1] - left) / width), round((box[2] - top) / height)), ('nghiê', 2, 0))
    write('\r\nabc'); box = page.evaluate("(()=>{const r=document.getElementById('composed-text').getBoundingClientRect();return [r.left,r.top]})()")
    check('it follows the cursor', (round((box[0] - left) / width), round((box[1] - top) / height)), (3, 1))
    page.evaluate("exports.setComposedText('')"); check('and goes away', page.evaluate("document.getElementById('composed-text')"), None)
    check('composing sends nothing', sent(), '')

    # Every Vietnamese letter comes from a bundled font at the width of a cell.
    letters = page.evaluate('''async () => {
        const text = 'aăâeêioôơuưyđAĂÂEÊIOÔƠUƯYĐ', marks = ['', '\\u0300', '\\u0301', '\\u0303', '\\u0309', '\\u0323'], wrong = [];
        const context = document.createElement('canvas').getContext('2d');
        for (const family of ['JetBrainsMono Nerd Font Mono', 'FiraCode Nerd Font Mono']) {
            await exports.updateStyle({fontFamily: family, fontSize: 20, foregroundColor: '#fff', backgroundColor: '#000'});
            context.font = `20px "${family}", serif`;
            const cell = context.measureText('W').width;
            for (const base of text) for (const mark of marks) {
                const letter = (base + mark).normalize('NFC');
                if (letter.length === 1 && Math.abs(context.measureText(letter).width - cell) > 0.6) wrong.push(letter);
            }
        }
        return wrong.join('');
    }''')
    check('Vietnamese letters in both fonts', letters, '')

    # Page process ended by iOS: replay shows the text and answers no old query.
    page.reload(); page.wait_for_function("window.exports.getSize()[0]>0&&msgs.some(m=>m[0]=='load')")
    page.evaluate("d=>exports.replay(d)", 'before\r\n\x1b[6n\x1b[c\x1b[?2004hagain'.encode().decode('latin1'))
    check('replay is silent', sent(), ''); check('replay restores modes', prop('bracketedPaste'), True)
    page.evaluate("exports.selectAll()"); check('replay restores text', page.evaluate("exports.copy()").strip(), 'before\nagain')
    write('\x1b[6n'); check('queries work after replay', sent(), '\x1b[2;6R')
    check('no page errors', errors, [])
    browser.close()
print('PASS' if not failed else f'{failed} FAILED')
sys.exit(bool(failed))
