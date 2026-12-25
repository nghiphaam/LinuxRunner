/**
 * xterm-term-bridge.js — xterm.js terminal bridge for ios-linuxkit.
 *
 * Drop-in alternative to term.js (Ghostty). Uses the same native bridge API
 * (window.exports / webkit.messageHandlers) so the Obj-C host code doesn't
 * need changes — only the HTML entry point differs (xterm-term.html vs term.html).
 *
 * Build switch: in Terminal.m, load xterm-term.html instead of term.html to use
 * the xterm.js renderer instead of Ghostty WebGL/Canvas2D.
 */

(async () => {
    'use strict';

    window.exports = {
        write() {},
        getSize: () => [0, 0],
        copy: () => false,
        setFocused() {},
        scrollToBottom() {},
        newScrollTop() {},
        updateStyle() {},
        getCharacterSize: () => [0, 0],
        clearScrollback() {},
        setUserGesture() {},
        setAccessibilityEnabled() {},
    };

    const terminalElement = document.getElementById('terminal');
    const { Terminal, FitAddon, WebLinksAddon, LigaturesAddon, Unicode11Addon } = window.xtermModules || {};
    const { CanvasAddon } = window.CanvasAddon || {};
    if (!Terminal || !FitAddon || !WebLinksAddon || !LigaturesAddon) {
        window.__terminalBootstrapLog?.('terminal xterm modules were not loaded');
        return;
    }
    if (!CanvasAddon) {
        window.__terminalBootstrapLog?.('terminal xterm canvas addon was not loaded');
        return;
    }

    const ansiColorNames = [
        'black',
        'red',
        'green',
        'yellow',
        'blue',
        'magenta',
        'cyan',
        'white',
        'brightBlack',
        'brightRed',
        'brightGreen',
        'brightYellow',
        'brightBlue',
        'brightMagenta',
        'brightCyan',
        'brightWhite',
    ];

    // ── Native bridge (same as term.js) ──────────────────────────────────────
    const native = new Proxy({}, {
        get(_, prop) {
            return (...args) => {
                if (!window.webkit?.messageHandlers?.[prop])
                    return;
                let body = null;
                if (args.length == 1)
                    body = args[0];
                else if (args.length > 1)
                    body = args;
                window.webkit.messageHandlers[prop].postMessage(body);
            };
        }
    });

    const FALLBACK_FONT = 'JetBrainsMono Nerd Font Mono';

    // ── Style state ──────────────────────────────────────────────────────────
    let styleState = {
        foregroundColor: '#d4d4d4',
        backgroundColor: '#1e1e1e',
        cursorColor: undefined,
        fontSize: 12,
        fontFamily: '"JetBrainsMono Nerd Font Mono", "FiraCode Nerd Font Mono", ui-monospace, "SFMono-Regular", Menlo, Monaco, monospace',
        colorPaletteOverrides: undefined,
        blinkCursor: false,
        cursorShape: 'BLOCK',
    };
    styleState = {...styleState, ...normalizeStyleUpdate(window.__terminalInitialStyle)};
    applyDocumentStyle(styleState);
    await loadConfiguredFont(styleState);

    let resizeFrame = null;
    let pendingScrollSync = false;
    let lastNativeScrollHeight;
    let lastNativeScrollTop;
    let nativeScrollRequest = null;
    let oldProps = {};
    let xtermAppActive = null;
    let selectionAnchor = null;
    let unparsedBytes = 0;
    let tapStart = null;
    let composedText = '';
    let composedElement = null;
    let wheelRemainder = 0;
    let replaying = false;
    let streaming = false, streamStart = 0, streamBytes = 0, streamTimer;

    // ── Terminal setup ────────────────────────────────────────────────────────
    const term = new Terminal({
        cols: 80,
        rows: 24,
        fontSize: styleState.fontSize,
        fontFamily: styleState.fontFamily,
        lineHeight: lineHeightFor(styleState.fontFamily),
        theme: {
            foreground: styleState.foregroundColor,
            background: styleState.backgroundColor,
            cursor: styleState.cursorColor || styleState.foregroundColor,
            cursorAccent: styleState.backgroundColor,
        },
        cursorBlink: styleState.blinkCursor,
        cursorStyle: cursorStyleForXterm(styleState.cursorShape),
        allowTransparency: true,
        scrollback: 10000,
        convertEol: false,
        allowProposedApi: true,
        overviewRuler: {width: 0},
        smoothScrollDuration: 0,
        windowsMode: false,
    });

    const fitAddon = new FitAddon();
    term.loadAddon(new CanvasAddon());
    term.loadAddon(fitAddon);
    term.loadAddon(new WebLinksAddon());
    // Emoji and other wide characters take two columns, as programs count them
    // (wcwidth). xterm.js's own table is Unicode 6: a prompt or status line
    // with an emoji was drawn one column off and editing it looked broken.
    if (Unicode11Addon) {
        term.loadAddon(new Unicode11Addon());
        term.unicode.activeVersion = '11';
    }

    // Mouse reports and answers to queries (cursor position, colours). While
    // old output is replayed its queries were answered long ago.
    term.onData((data) => {
        if (replaying)
            return;
        native.sendInput(data);
        syncModes();
    });
    term.onBinary((data) => {
        if (!replaying)
            native.sendInput(data);
    });
    term.onResize(() => {
        native.resize();
        scheduleScrollSync();
    });
    term.onScroll(scheduleScrollSync);
    term.onCursorMove(() => {
        syncModes();
        if (composedText)
            drawComposedText();
    });
    term.onSelectionChange(() => native.selectionChanged(term.getSelection()));

    term.open(terminalElement);
    installNativeFocusAdapter();
    installLigatures();
    disableWebTextInput();
    installFocusBridge();
    fitAddon.fit();
    syncModes();
    scheduleScrollSync();

    // ── Resize handling ──────────────────────────────────────────────────────
    function fitTerminal() {
        if (resizeFrame !== null)
            return;
        resizeFrame = requestAnimationFrame(() => {
            resizeFrame = null;
            fitAddon.fit();
            // The glyph atlas is built for the pixel density seen when the
            // terminal opened (1x while the web view was still offscreen);
            // WKWebView sends no DPR change, so rebuild it when the density
            // differs from the one the atlas was drawn at.
            if (window.devicePixelRatio !== fitTerminal.atlasRatio) {
                fitTerminal.atlasRatio = window.devicePixelRatio;
                term.clearTextureAtlas?.();
                term.refresh(0, term.rows - 1);
            }
            native.resize();
            scheduleScrollSync();
        });
    }

    const ro = new ResizeObserver(() => fitTerminal());
    ro.observe(terminalElement);

    // ── Exports (native → JS) ────────────────────────────────────────────────
    function latin1StringToBytes(str) {
        const bytes = new Uint8Array(str.length);
        for (let i = 0; i < str.length; i++) {
            bytes[i] = str.charCodeAt(i) & 0xff;
        }
        return bytes;
    }

    window.exports = {
        // Resolves at once while the parser keeps up, otherwise when this data
        // has been parsed: the native side sends the next piece only then, so
        // a flood of output slows the program down instead of queueing here
        // (Ctrl-C then takes effect at once). Timers of a hidden page are
        // throttled by WebKit; there only a very large backlog waits.
        write(data) {
            const bytes = typeof data === 'string' ? latin1StringToBytes(data) : new Uint8Array(data);
            const escape = bytes.includes(0x1b);
            unparsedBytes += bytes.length;
            noteOutput(bytes.length);
            const parsed = new Promise((resolve) => term.write(bytes, () => {
                unparsedBytes -= bytes.length;
                if (escape)
                    syncModes();
                scheduleScrollSync();
                resolve();
            }));
            return unparsedBytes > (document.hidden ? 8 << 20 : 256 << 10) ? parsed : undefined;
        },
        getSize() {
            return [term.cols, term.rows];
        },
        // Output from before WebKit ended the page's process (iOS does that to
        // free memory): shows the screen and history again.
        async replay(data) {
            replaying = true;
            await new Promise((resolve) => term.write(latin1StringToBytes(data), resolve));
            replaying = false;
            syncModes();
            scheduleScrollSync();
        },
        // A finger drag for the program instead of the history (see wheelMode).
        // dy > 0 moves the finger down: towards older lines.
        wheel(dy, x, y, began) {
            const {height} = getCellSize();
            if (!height || !Number.isFinite(dy))
                return;
            if (began)
                wheelRemainder = 0;
            wheelRemainder += dy;
            const lines = Math.trunc(wheelRemainder / height);
            if (!lines)
                return;
            wheelRemainder -= lines * height;
            sendWheel(lines > 0, Math.min(Math.abs(lines), term.rows), x, y);
        },
        // Text the keyboard is still composing; the program has not got it.
        setComposedText(text) {
            composedText = String(text || '');
            drawComposedText();
        },
        copy() {
            return term.getSelection();
        },
        beginSelection(x, y) {
            selectionAnchor = selectionCell(x, y);
            if (selectionAnchor)
                term.select(selectionAnchor.col, selectionAnchor.row, 1);
        },
        extendSelection(x, y) {
            const end = selectionCell(x, y);
            if (!selectionAnchor || !end)
                return;
            const a = selectionAnchor.row * term.cols + selectionAnchor.col;
            const b = end.row * term.cols + end.col;
            const start = Math.min(a, b);
            term.select(start % term.cols, Math.floor(start / term.cols), Math.abs(a - b) + 1);
        },
        selectAll() { term.selectAll(); },
        clearSelection() { selectionAnchor = null; term.clearSelection(); },
        setFocused(focused) {
            terminalElement.classList.toggle('terminal-focused', !!focused);
            setXtermAppActive(!!focused);
        },
        scrollToBottom() {
            term.scrollToBottom();
            scheduleScrollSync();
        },
        newScrollTop(top) {
            if (!Number.isFinite(top))
                return;
            const cellHeight = getCellSize().height;
            if (!cellHeight)
                return;
            const buffer = term.buffer.active;
            const line = Math.max(0, Math.min(buffer.baseY, Math.round(top / cellHeight)));
            // UIKit owns fractional offsets and momentum. Do not snap its
            // offset back to the rounded row when acknowledging this request.
            nativeScrollRequest = {buffer, line, cellHeight};
            term.scrollToLine(line);
            scheduleScrollSync();
        },
        async updateStyle(newStyle) {
            styleState = {...styleState, ...normalizeStyleUpdate(newStyle)};
            applyDocumentStyle(styleState);
            await loadConfiguredFont(styleState);

            if (term.options.fontSize !== styleState.fontSize)
                term.options.fontSize = styleState.fontSize;
            if (term.options.fontFamily !== styleState.fontFamily)
                term.options.fontFamily = styleState.fontFamily;
            term.options.lineHeight = lineHeightFor(styleState.fontFamily);
            term.options.cursorBlink = !!styleState.blinkCursor;
            term.options.cursorStyle = cursorStyleForXterm(styleState.cursorShape);
            term.options.theme = themeForXterm(styleState);

            fitTerminal();
            term.refresh(0, term.rows - 1);
            scheduleScrollSync();
        },
        getCharacterSize() {
            const size = getCellSize();
            return [size.width || 0, size.height || 0];
        },
        clearScrollback() {
            term.clear();
            term.scrollToBottom();
            scheduleScrollSync();
        },
        setUserGesture() {},
        setAccessibilityEnabled() {},
    };

    // ── Signal ready ─────────────────────────────────────────────────────────
    setXtermAppActive(true);
    fitTerminal();
    native.load();
    native.syncFocus();

    // iOS handles text input natively. Not with disableStdin: that also drops
    // the terminal's own answers (cursor position, device attributes, colours)
    // and mouse reports, and programs that ask wait for them until they give
    // up (fish 4 two seconds at every start).
    function disableWebTextInput() {
        term.attachCustomKeyEventHandler(() => false);
        for (const type of ['keydown', 'keypress', 'keyup', 'input', 'paste'])
            terminalElement.addEventListener(type, (event) => event.stopImmediatePropagation(), {capture: true});
        if (!term.textarea)
            return;
        term.textarea.readOnly = true;
        term.textarea.tabIndex = -1;
        term.textarea.autocapitalize = 'off';
        term.textarea.autocomplete = 'off';
        term.textarea.autocorrect = 'off';
        term.textarea.spellcheck = false;
    }

    function selectionCell(x, y) {
        const screen = terminalElement.querySelector('.xterm-screen');
        const cell = getCellSize();
        if (!screen || !cell.width || !cell.height || !Number.isFinite(x) || !Number.isFinite(y))
            return null;
        const rect = screen.getBoundingClientRect();
        return {
            col: Math.max(0, Math.min(term.cols - 1, Math.floor((x - rect.left) / cell.width))),
            row: term.buffer.active.viewportY + Math.max(0, Math.min(term.rows - 1, Math.floor((y - rect.top) / cell.height))),
        };
    }

    function touchMoved(event) {
        const touch = event.changedTouches[0];
        return !tapStart || !touch || Math.hypot(touch.clientX - tapStart.x, touch.clientY - tapStart.y) > 10;
    }

    function installFocusBridge() {
        terminalElement.addEventListener('touchstart', (event) => {
            const touch = event.touches.length === 1 ? event.touches[0] : null;
            tapStart = touch && {x: touch.clientX, y: touch.clientY};
            if (!term.hasSelection())
                event.preventDefault();
        }, {capture: true});
        terminalElement.addEventListener('touchcancel', () => { tapStart = null; }, {capture: true});
        terminalElement.addEventListener('touchend', (event) => {
            const tap = !touchMoved(event) && !term.hasSelection() ? tapStart : null;
            tapStart = null;
            if (term.hasSelection())
                term.clearSelection();
            event.preventDefault();
            event.stopImmediatePropagation();
            const link = tap && linkAt(tap.x, tap.y);
            if (link) {
                native.openLink(link);
                return;
            }
            if (tap)
                sendClick(tap.x, tap.y);
            native.focus();
        }, {capture: true});
        terminalElement.addEventListener('mousedown', (event) => {
            event.preventDefault();
            if (!term.hasSelection())
                native.focus();
        }, {capture: true});
        terminalElement.addEventListener('focus', () => native.syncFocus());
        terminalElement.addEventListener('blur', () => native.syncFocus());
    }

    function drawComposedText() {
        if (!composedText) {
            composedElement?.remove();
            composedElement = null;
            return;
        }
        const screen = terminalElement.querySelector('.xterm-screen');
        const {width, height} = getCellSize();
        if (!screen || !width || !height)
            return;
        if (!composedElement) {
            composedElement = document.createElement('div');
            composedElement.id = 'composed-text';
            composedElement.style.cssText = 'position:absolute;z-index:20;white-space:pre;pointer-events:none;text-decoration:underline';
            screen.append(composedElement);
        }
        const theme = term.options.theme || {};
        const row = term.buffer.active.baseY + term.buffer.active.cursorY - term.buffer.active.viewportY;
        Object.assign(composedElement.style, {
            top: `${row * height}px`, height: `${height}px`, lineHeight: `${height}px`,
            fontFamily: term.options.fontFamily, fontSize: `${term.options.fontSize}px`,
            color: theme.foreground || '#fff', background: theme.background || '#000',
        });
        composedElement.textContent = composedText;
        // Kept on the screen when the cursor is near its right edge.
        const room = term.cols * width - composedElement.offsetWidth;
        composedElement.style.left = `${Math.max(0, Math.min(term.buffer.active.cursorX * width, room))}px`;
    }

    // The web address under a point, also when it wraps over several rows.
    function linkAt(x, y) {
        const cell = selectionCell(x, y);
        if (!cell)
            return null;
        const buffer = term.buffer.active;
        let first = cell.row;
        while (first > 0 && cell.row - first < 20 && buffer.getLine(first)?.isWrapped)
            first--;
        let text = '';
        let at = -1;
        for (let row = first; row < buffer.length && row - first < 40; row++) {
            const line = buffer.getLine(row);
            if (!line || (row > first && !line.isWrapped))
                break;
            for (let col = 0; col < term.cols; col++) {
                const char = line.getCell(col);
                if (!char || char.getWidth() === 0)
                    continue;
                if (row === cell.row && col <= cell.col)
                    at = text.length;
                text += char.getChars() || ' ';
            }
        }
        for (const match of text.matchAll(/https?:\/\/[^\s"'<>`{}|\\^\u2500-\u259f]+/gi)) {
            // Punctuation after an address in a sentence is not part of it.
            let link = match[0].replace(/[.,;:!?*]+$/, '');
            for (const [open, close] of ['()', '[]']) {
                while (link.endsWith(close) && link.split(close).length > link.split(open).length)
                    link = link.slice(0, -1).replace(/[.,;:!?*]+$/, '');
            }
            if (at >= match.index && at < match.index + link.length)
                return link;
        }
        return null;
    }

    function mouseReport(x, y, button, action) {
        const cell = selectionCell(x, y);
        const mouse = term._core?.coreMouseService;
        if (!cell || !mouse)
            return;
        mouse.triggerMouseEvent({
            col: cell.col, row: cell.row - term.buffer.active.viewportY,
            x: Math.round(x), y: Math.round(y), button, action, ctrl: false, alt: false, shift: false,
        });
    }

    // tmux, vim, htop or mc with the mouse on: a tap is a left click.
    function sendClick(x, y) {
        if (term.modes.mouseTrackingMode === 'none')
            return;
        mouseReport(x, y, 0, 1);
        mouseReport(x, y, 0, 0);
    }

    function sendWheel(up, lines, x, y) {
        const mode = term.modes.mouseTrackingMode;
        if (mode !== 'none' && mode !== 'x10') {
            for (let i = 0; i < lines; i++)
                mouseReport(x, y, 4, up ? 0 : 1);
        } else if (term.buffer.active.type === 'alternate') {
            // As every terminal: full-screen programs without mouse support
            // (less, man) scroll with the arrow keys.
            const key = `\x1b${term.modes.applicationCursorKeysMode ? 'O' : '['}${up ? 'A' : 'B'}`;
            native.sendInput(key.repeat(lines));
        }
    }

    // Ligatures are looked up for every drawn row. While output is streaming
    // nobody reads them: leave them out and redraw once when it settles.
    function noteOutput(size) {
        const now = performance.now();
        if (now - streamStart > 250) {
            streamStart = now;
            streamBytes = 0;
        }
        streamBytes += size;
        if (streamBytes < 32768) // a screenful now and then (top, an editor) is not a stream
            return;
        streaming = true;
        clearTimeout(streamTimer);
        streamTimer = setTimeout(() => {
            streaming = false;
            term.refresh(0, term.rows - 1);
        }, 300);
    }

    function installLigatures() {
        const register = term.registerCharacterJoiner.bind(term);
        term.registerCharacterJoiner = (joiner) => register((text) => streaming ? [] : joiner(text));
        try {
            term.loadAddon(new LigaturesAddon());
        } catch (error) {
            native.log(`terminal ligatures addon failed: ${error?.stack || error}`);
        } finally {
            delete term.registerCharacterJoiner;
        }
    }

    function installNativeFocusAdapter() {
        const browserService = term._core?._coreBrowserService;
        if (!browserService)
            return;
        try {
            Object.defineProperty(browserService, 'isFocused', {
                configurable: true,
                get: () => !!xtermAppActive,
            });
        } catch (error) {
            native.log(`terminal focus adapter failed: ${error?.stack || error}`);
        }
    }

    function setXtermAppActive(active) {
        if (xtermAppActive === active) {
            if (active)
                ensureCursorVisible();
            return;
        }
        xtermAppActive = active;

        const core = term._core;
        try {
            if (core?.element)
                core.element.classList.toggle('focus', active);
            if (active) {
                core?._renderService?.handleFocus?.();
                ensureCursorVisible();
            } else {
                core?._renderService?.handleBlur?.();
            }
        } catch (error) {
            native.log(`terminal focus sync failed: ${error?.stack || error}`);
        }
    }

    function ensureCursorVisible() {
        const coreService = term._core?.coreService;
        if (coreService)
            coreService.isCursorInitialized = true;
        term.refresh(term.buffer.active.cursorY, term.buffer.active.cursorY);
    }

    function scheduleScrollSync() {
        if (pendingScrollSync)
            return;
        pendingScrollSync = true;
        requestAnimationFrame(() => {
            pendingScrollSync = false;
            syncScroll();
        });
    }

    function syncScroll() {
        const cellHeight = getCellSize().height;
        if (!cellHeight)
            return;
        const buffer = term.buffer.active;
        // Fit rounds rows down; the unused fraction still belongs to UIKit's
        // viewport. Its maximum offset must equal baseY * cellHeight exactly.
        const scrollHeight = buffer.baseY * cellHeight + terminalElement.clientHeight;
        const scrollTop = buffer.viewportY * cellHeight;

        if (scrollHeight !== lastNativeScrollHeight) {
            native.newScrollHeight(scrollHeight);
            lastNativeScrollHeight = scrollHeight;
        }
        const acknowledgesNativeScroll = nativeScrollRequest?.buffer === buffer &&
            nativeScrollRequest.line === buffer.viewportY &&
            nativeScrollRequest.cellHeight === cellHeight;
        nativeScrollRequest = null;
        if (!acknowledgesNativeScroll && scrollTop !== lastNativeScrollTop) {
            native.newScrollTop(scrollTop);
        }
        lastNativeScrollTop = scrollTop;
    }

    function syncModes() {
        const modes = term.modes;
        syncProp('applicationCursor', !!modes?.applicationCursorKeysMode);
        syncProp('bracketedPaste', !!modes?.bracketedPasteMode);
        // There is no history to scroll in a full-screen program, and one that
        // reads the mouse does its own scrolling: drags go to the program.
        const mouse = modes?.mouseTrackingMode;
        syncProp('wheelMode', term.buffer.active.type === 'alternate' || (!!mouse && mouse !== 'none' && mouse !== 'x10'));
    }

    function syncProp(name, value) {
        if (oldProps[name] !== value)
            native.propUpdate(name, value);
        oldProps[name] = value;
    }

    function getCellSize() {
        const dims = term._core?._renderService?.dimensions;
        return {
            width: dims?.css?.cell?.width || 0,
            height: dims?.css?.cell?.height || 0,
        };
    }

    function normalizeStyleUpdate(nextStyle) {
        const style = {...(nextStyle || {})};
        if (!Array.isArray(style.colorPaletteOverrides))
            style.colorPaletteOverrides = undefined;
        if (typeof style.fontFamily === 'string')
            style.fontFamily = withFallbackFonts(style.fontFamily);
        return style;
    }

    function applyDocumentStyle(style) {
        if (style.backgroundColor)
            document.documentElement.style.setProperty('--terminal-background', style.backgroundColor);
        if (style.foregroundColor)
            document.documentElement.style.setProperty('--terminal-foreground', style.foregroundColor);
    }

    async function loadConfiguredFont(style) {
        if (!document.fonts?.load)
            return;
        const family = firstFontFamily(style.fontFamily);
        if (!family)
            return;
        try {
            // Both fonts before anything is drawn: the canvas keeps the glyphs
            // it drew first, also those of a font that was only a stand-in.
            await Promise.all([family, FALLBACK_FONT].flatMap((name) => [
                document.fonts.load(`${style.fontSize}px ${quoteCssFontFamily(name)}`, 'aế'),
                document.fonts.load(`700 ${style.fontSize}px ${quoteCssFontFamily(name)}`, 'aế'),
            ]));
            await document.fonts.ready;
        } catch (error) {
            native.log(`terminal font load failed: ${error}`);
        }
    }

    // Fira Code has no Vietnamese letters beyond the basic ones (92 of 134 are
    // missing), and a font chosen by its name alone fell back to a proportional
    // one for them. JetBrains Mono has them all at the same width.
    function withFallbackFonts(familyList) {
        const list = String(familyList || '').trim();
        if (!list || list.includes(FALLBACK_FONT))
            return list;
        const single = !list.includes(',') && !/^['"]/.test(list) ? quoteCssFontFamily(list) : list;
        return `${single}, "${FALLBACK_FONT}", ui-monospace, Menlo, monospace`;
    }

    // Fira Code's lines are too low for a capital with two marks ("Ấ").
    function lineHeightFor(familyList) {
        return firstFontFamily(familyList).startsWith('FiraCode') ? 1.1 : 1;
    }

    function firstFontFamily(familyList) {
        const trimmed = String(familyList || '').trim();
        if (!trimmed)
            return '';
        const match = trimmed.match(/^(['"])(.*?)\1/);
        if (match)
            return match[2];
        return trimmed.split(',')[0].trim();
    }

    function quoteCssFontFamily(family) {
        const trimmed = String(family || '').trim();
        if (!trimmed || trimmed.startsWith('"') || trimmed.startsWith("'"))
            return trimmed;
        if (/^[a-zA-Z_-][a-zA-Z0-9_-]*$/.test(trimmed))
            return trimmed;
        return `"${trimmed.replace(/\\/g, '\\\\').replace(/"/g, '\\"')}"`;
    }

    function cursorStyleForXterm(cursorShape) {
        switch (cursorShape) {
            case 'BEAM':
            case 'bar':
                return 'bar';
            case 'UNDERLINE':
            case 'underline':
                return 'underline';
            case 'BLOCK':
            case 'block':
            default:
                return 'block';
        }
    }

    function themeForXterm(style) {
        const theme = {
            foreground: style.foregroundColor,
            background: style.backgroundColor,
            cursor: style.cursorColor || style.foregroundColor,
            cursorAccent: style.backgroundColor,
            selectionBackground: style.foregroundColor,
            selectionForeground: style.backgroundColor,
        };
        if (Array.isArray(style.colorPaletteOverrides)) {
            for (let i = 0; i < Math.min(ansiColorNames.length, style.colorPaletteOverrides.length); i++)
                theme[ansiColorNames[i]] = style.colorPaletteOverrides[i];
        }
        return theme;
    }

})();
