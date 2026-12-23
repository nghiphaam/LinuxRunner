/* clip-bridge <directory> <command>
 *   Joins the clipboard of the X server ($DISPLAY, which the app reads and
 *   writes) with that of a Wayland desktop shown inside it. A new text on the X
 *   side is written to <directory>/to-desktop and <command> runs (sh -c).
 * clip-bridge --put <directory>
 *   A new text of the desktop, on standard input: offered on the X side.
 * Text only, at most 1 MiB. Waits for events, never polls. Exits with the X
 * server. GPLv3/GPLv2. */
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#define LIMIT (1 << 20)

/* From Xfixes.h: the library is there with x11vnc, its header is not. */
typedef struct { int type; unsigned long serial; Bool send_event; Display *display; Window window; int subtype; Window owner; Atom selection; Time timestamp, selection_timestamp; } FixesEvent;
Bool XFixesQueryExtension(Display *, int *, int *);
void XFixesSelectSelectionInput(Display *, Window, Atom, unsigned long);

static char dir[512], *text; static size_t length;   /* what both sides have */
static int wake[2];
static void on_signal(int s) { (void) s; int e = errno; if (write(wake[1], "", 1) < 0) {} errno = e; }
static int broken(Display *d) { (void) d; _exit(0); }
static int ignore(Display *d, XErrorEvent *e) { (void) d; (void) e; return 0; }
static char *name(const char *file) { static char path[2][600]; static int n; n ^= 1; snprintf(path[n], sizeof path[n], "%s/%s", dir, file); return path[n]; }

static char *load(int fd, size_t *size) {
    char *data = malloc(LIMIT + 1); size_t n = 0; ssize_t got;
    if (!data) return NULL;
    while (n <= LIMIT && (got = read(fd, data + n, LIMIT + 1 - n)) != 0) { if (got < 0) { if (errno == EINTR) continue; break; } n += (size_t) got; }
    if (n > LIMIT) { free(data); return NULL; }
    *size = n; return data;
}
static int save(const char *file, const char *data, size_t size) {
    int fd = open(name("new"), O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) return -1;
    size_t n = 0; ssize_t put;
    while (n < size && ((put = write(fd, data + n, size - n)) > 0 || errno == EINTR)) if (put > 0) n += (size_t) put;
    close(fd);
    char *from = strdup(name("new")); int r = n == size && from ? rename(from, name(file)) : -1;
    free(from); return r;
}
/* Takes data. True when it is new. */
static int changed(char *data, size_t size) {
    if (!data || !size || (size == length && !memcmp(data, text, size))) { free(data); return 0; }
    free(text); text = data; length = size; return 1;
}
static char *utf8(const unsigned char *in, size_t n, size_t *size) {
    char *out = malloc(2 * n + 1); size_t o = 0;
    if (!out) return NULL;
    for (size_t i = 0; i < n; i++) if (in[i] < 0x80) out[o++] = (char) in[i]; else { out[o++] = (char) (0xC0 | in[i] >> 6); out[o++] = (char) (0x80 | (in[i] & 0x3F)); }
    *size = o; return out;
}

int main(int argc, char **argv) {
    if (argc != 3) { fprintf(stderr, "usage: clip-bridge <directory> <command> | --put <directory>\n"); return 2; }
    int put = !strcmp(argv[1], "--put");
    snprintf(dir, sizeof dir, "%s", argv[put ? 2 : 1]);
    if (put) {
        size_t size = 0; char *data = load(0, &size);
        FILE *f = data && size && !save("from-desktop", data, size) ? fopen(name("pid"), "r") : NULL;
        int pid = 0; if (f && fscanf(f, "%d", &pid) == 1 && pid > 1) kill(pid, SIGUSR1);
        return 0;
    }
    const char *command = argv[2];
    if (pipe(wake)) return 1;
    for (int i = 0; i < 2; i++) { fcntl(wake[i], F_SETFL, O_NONBLOCK); fcntl(wake[i], F_SETFD, FD_CLOEXEC); }
    signal(SIGUSR1, on_signal);
    Display *d = XOpenDisplay(NULL); int event, error;
    if (!d || !XFixesQueryExtension(d, &event, &error)) { fprintf(stderr, "CLIP_BRIDGE: no display or XFixes\n"); return 1; }
    fcntl(ConnectionNumber(d), F_SETFD, FD_CLOEXEC);
    XSetErrorHandler(ignore); XSetIOErrorHandler(broken);
    char pid[32]; save("pid", pid, (size_t) snprintf(pid, sizeof pid, "%d\n", (int) getpid()));
    Window w = XCreateSimpleWindow(d, DefaultRootWindow(d), -10, -10, 1, 1, 0, 0, 0);
    Atom clipboard = XInternAtom(d, "CLIPBOARD", False), utf = XInternAtom(d, "UTF8_STRING", False), targets = XInternAtom(d, "TARGETS", False),
         plain = XInternAtom(d, "text/plain;charset=utf-8", False), incr = XInternAtom(d, "INCR", False), mine = XInternAtom(d, "LR_CLIPBOARD", False);
    XSelectInput(d, w, PropertyChangeMask);
    XFixesSelectSelectionInput(d, w, clipboard, 1 /* SetSelectionOwner */);
    if (XGetSelectionOwner(d, clipboard)) XConvertSelection(d, clipboard, utf, mine, w, CurrentTime);
    char *part = NULL; size_t parts = 0; int receiving = 0;
    for (;;) {
        while (XPending(d)) {
            XEvent e; XNextEvent(d, &e);
            if (e.type == event) {
                if (((FixesEvent *) &e)->owner && ((FixesEvent *) &e)->owner != w) { receiving = 0; XConvertSelection(d, clipboard, utf, mine, w, CurrentTime); }
            } else if (e.type == SelectionRequest) {
                XSelectionRequestEvent *q = &e.xselectionrequest; Atom to = q->property ? q->property : q->target;
                XSelectionEvent r = {.type = SelectionNotify, .requestor = q->requestor, .selection = q->selection, .target = q->target, .property = to, .time = q->time};
                if (q->target == targets) { Atom list[] = {targets, utf, XA_STRING, plain}; XChangeProperty(d, q->requestor, to, XA_ATOM, 32, PropModeReplace, (unsigned char *) list, 4); }
                else if (text && (q->target == utf || q->target == XA_STRING || q->target == plain)) XChangeProperty(d, q->requestor, to, q->target, 8, PropModeReplace, (unsigned char *) text, (int) length);
                else r.property = None;
                XSendEvent(d, q->requestor, False, 0, (XEvent *) &r);
            } else if ((e.type == SelectionNotify && e.xselection.property) || (receiving && e.type == PropertyNotify && e.xproperty.atom == mine && e.xproperty.state == PropertyNewValue)) {
                Atom type; int format; unsigned long n, left; unsigned char *data = NULL;
                if (XGetWindowProperty(d, w, mine, 0, LIMIT / 4 + 1, True, AnyPropertyType, &type, &format, &n, &left, &data)) continue;
                char *got = NULL; size_t size = 0;
                if (type == incr) { free(part); part = NULL; parts = 0; receiving = 1; }
                else if (e.type == PropertyNotify) {   /* a piece; an empty one ends it */
                    if (n && format == 8 && parts + n <= LIMIT) { char *more = realloc(part, parts + n); if (more) { memcpy(more + parts, data, n); part = more; parts += n; } }
                    else { receiving = 0; if (!n) { got = part; size = parts; part = NULL; } }
                } else if (format == 8 && !left && n <= LIMIT) {
                    if (type == XA_STRING) got = utf8(data, n, &size); else if ((got = malloc(n + 1))) { memcpy(got, data, n); size = n; }
                }
                if (data) XFree(data);
                XFlush(d);
                if (changed(got, size) && !save("to-desktop", text, length)) { if (system(command)) fprintf(stderr, "CLIP_BRIDGE: command failed\n"); }
            } else if (e.type == SelectionNotify && e.xselection.target == utf) XConvertSelection(d, clipboard, XA_STRING, mine, w, CurrentTime);
        }
        XFlush(d);
        struct pollfd p[2] = {{ConnectionNumber(d), POLLIN, 0}, {wake[0], POLLIN, 0}};
        if (poll(p, 2, -1) < 0 && errno != EINTR) return 1;
        char drop[64]; int woken = 0; while (read(wake[0], drop, sizeof drop) > 0) woken = 1;
        if (woken) {
            int fd = open(name("from-desktop"), O_RDONLY); size_t size = 0; char *data = fd < 0 ? NULL : load(fd, &size);
            if (fd >= 0) close(fd);
            if (changed(data, size)) XSetSelectionOwner(d, clipboard, w, CurrentTime);
        }
    }
}
