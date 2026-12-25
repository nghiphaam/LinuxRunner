#include <ifaddrs.h>
#include <inttypes.h>
#include <net/if.h>
#include <string.h>
#include <stdbool.h>
#include <stdio.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#ifdef __APPLE__
#include <net/if_dl.h>
#else
#include <linux/if_link.h>
#include <netpacket/packet.h>
#endif
#include "fs/proc.h"
#include "fs/netlink.h"
#include "fs/sock.h"
#include "kernel/errno.h"

// A fresh read-only host snapshot, like the route-netlink and ioctl views.
// Counters cover the host interface, not traffic attributable to this guest.
// Darwin does not expose every Linux counter; those legacy fields remain zero.
static int proc_show_net_dev(struct proc_entry *UNUSED(entry), struct proc_data *buf) {
    struct ifaddrs *all;
    if (getifaddrs(&all) < 0) return errno_map();
    proc_printf(buf, "Inter-|   Receive                                                |  Transmit\n");
    proc_printf(buf, " face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed\n");
    for (struct ifaddrs *p = all; p; p = p->ifa_next) {
        if (!p->ifa_name || !p->ifa_addr || !p->ifa_data) continue;
#ifdef __APPLE__
        if (p->ifa_addr->sa_family != AF_LINK) continue;
        const struct if_data *d = p->ifa_data;
        uint64_t rx[] = {d->ifi_ibytes, d->ifi_ipackets, d->ifi_ierrors,
                        d->ifi_iqdrops, 0, 0, 0, d->ifi_imcasts};
        uint64_t tx[] = {d->ifi_obytes, d->ifi_opackets, d->ifi_oerrors,
                        0, 0, d->ifi_collisions, 0, 0};
#else
        if (p->ifa_addr->sa_family != AF_PACKET) continue;
        const struct rtnl_link_stats *d = p->ifa_data;
        uint64_t rx[] = {d->rx_bytes, d->rx_packets, d->rx_errors, d->rx_dropped,
                        d->rx_fifo_errors, d->rx_frame_errors, d->rx_compressed, d->multicast};
        uint64_t tx[] = {d->tx_bytes, d->tx_packets, d->tx_errors, d->tx_dropped,
                        d->tx_fifo_errors, d->collisions, d->tx_carrier_errors, d->tx_compressed};
#endif
        // IP aliases are excluded. No invented eth0 or loopback name is added.
        proc_printf(buf, "%6s:", p->ifa_name);
        for (unsigned i = 0; i < 8; i++) proc_printf(buf, " %" PRIu64, rx[i]);
        for (unsigned i = 0; i < 8; i++) proc_printf(buf, " %" PRIu64, tx[i]);
        proc_printf(buf, "\n");
    }
    freeifaddrs(all);
    return 0;
}

// Linux /proc/net/route (IPv4 main table) from the host routing snapshot.
// Addresses are the raw network-order words, printed as Linux does.
static int route_line(const struct lr_route *r, void *context) {
    struct proc_data *buf = context;
    char name[IF_NAMESIZE] = "*";
    if (r->ifindex && !if_indextoname(r->ifindex, name)) return 0;
    uint32_t dst, gateway, mask = r->dst_len ? htonl(~0u << (32 - r->dst_len)) : 0;
    memcpy(&dst, r->dst, 4); memcpy(&gateway, r->gateway, 4);
    unsigned flags = 0x1 | (r->has_gateway ? 0x2 : 0) | (r->dst_len == 32 ? 0x4 : 0) | (r->type == 7 ? 0x200 : 0);
    char line[160];
    int n = snprintf(line, sizeof(line), "%s\t%08X\t%08X\t%04X\t%d\t%u\t%d\t%08X\t%d\t%u\t%u",
            name, dst, gateway, flags, 0, 0, 0, mask, 0, 0, 0);
    proc_printf(buf, "%-127s\n", n > 0 ? line : "");
    return 0;
}
static int proc_show_net_route(struct proc_entry *UNUSED(entry), struct proc_data *buf) {
    proc_printf(buf, "%-127s\n", "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT");
    return lr_route_snapshot(AF_INET, route_line, buf);
}

// Linux /proc/net/if_inet6: one line per IPv6 address of a host interface.
static int proc_show_net_if_inet6(struct proc_entry *UNUSED(entry), struct proc_data *buf) {
    struct ifaddrs *all;
    if (getifaddrs(&all) < 0) return errno_map();
    for (struct ifaddrs *p = all; p; p = p->ifa_next) {
        if (!p->ifa_name || !p->ifa_addr || p->ifa_addr->sa_family != AF_INET6) continue;
        unsigned index = if_nametoindex(p->ifa_name);
        if (!index) continue;
        uint8_t a[16], m[16] = {0};
        memcpy(a, &((const struct sockaddr_in6 *) p->ifa_addr)->sin6_addr, 16);
        if (p->ifa_netmask) memcpy(m, &((const struct sockaddr_in6 *) p->ifa_netmask)->sin6_addr, 16);
        bool link = a[0] == 0xfe && (a[1] & 0xc0) == 0x80;
#ifdef __APPLE__
        if (link) a[2] = a[3] = 0; // Darwin embeds the scope in bytes 2..3
#endif
        bool loop = !memcmp(a, (uint8_t[16]) {[15] = 1}, 16);
        unsigned prefix = 0;
        for (int i = 0; i < 16 && m[i] == 0xff; i++) prefix += 8;
        for (int i = prefix / 8; i < 16 && prefix % 8 == 0 && m[i]; i++)
            for (uint8_t bit = 0x80; bit && (m[i] & bit); bit >>= 1) prefix++;
        unsigned scope = loop ? 0x10 : link ? 0x20 : (a[0] == 0xfe && (a[1] & 0xc0) == 0xc0) ? 0x40 : 0;
        for (int i = 0; i < 16; i++) proc_printf(buf, "%02x", a[i]);
        proc_printf(buf, " %02x %02x %02x %02x %8s\n", index, prefix, scope, 0x80, p->ifa_name);
    }
    freeifaddrs(all);
    return 0;
}

// /proc/net/tcp, udp, raw and their IPv6 forms: the sockets of the guest's own
// programs (not of other apps, which iOS does not show). netstat and ss read
// these; without them both listed nothing, not even a running sshd.
struct inet_table { struct proc_data *buf; int domain; bool tcp; unsigned line; };
static void inet_address(struct proc_data *buf, const struct sockaddr_storage *address, int domain) {
    uint32_t words[4] = {0};
    unsigned port = 0;
    if (address->ss_family == AF_INET6) {
        const struct sockaddr_in6 *in6 = (const void *) address;
        memcpy(words, &in6->sin6_addr, 16); port = ntohs(in6->sin6_port);
    } else if (address->ss_family == AF_INET) {
        const struct sockaddr_in *in = (const void *) address;
        memcpy(words, &in->sin_addr, 4); port = ntohs(in->sin_port);
    }
    // Network-order words printed as numbers, as Linux does.
    for (int i = 0; i < (domain == AF_INET6_ ? 4 : 1); i++) proc_printf(buf, "%08X", words[i]);
    proc_printf(buf, ":%04X", port);
}
static bool inet_bound(const struct sockaddr_storage *address) {
    return address->ss_family == AF_INET6 ? ((const struct sockaddr_in6 *) address)->sin6_port != 0
                                          : ((const struct sockaddr_in *) address)->sin_port != 0;
}
static void inet_line(const struct sock_info *info, void *context) {
    struct inet_table *table = context;
    // Linux lists a TCP socket once it listens or connects, a UDP one once bound.
    if (table->tcp ? info->state == 7 : info->type != SOCK_RAW_ && !inet_bound(&info->local)) return;
    proc_printf(table->buf, "%4u: ", table->line++);
    inet_address(table->buf, &info->local, table->domain);
    proc_printf(table->buf, " ");
    inet_address(table->buf, &info->remote, table->domain);
    proc_printf(table->buf, " %02X %08X:%08X 00:00000000 00000000 %5u        0 %lu 1 0000000000000000%s\n",
            info->state, 0, info->receive_queue, info->uid, info->inode, table->tcp ? " 100 0 0 10 0" : " 0");
}
static int show_inet(struct proc_data *buf, int domain, int type) {
    struct inet_table table = {.buf = buf, .domain = domain, .tcp = type == SOCK_STREAM_};
    const char *space = domain == AF_INET6_ ? "                        " : "";
    proc_printf(buf, "  sl  local_address %s%s %s st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode%s\n",
            space, domain == AF_INET6_ ? "remote_address" : "rem_address  ", space, table.tcp ? "" : " ref pointer drops");
    sock_info_each(domain, type, inet_line, &table);
    return 0;
}
#define INET_TABLE(name, domain, type) \
    static int name(struct proc_entry *UNUSED(entry), struct proc_data *buf) { return show_inet(buf, domain, type); }
INET_TABLE(proc_show_net_tcp, AF_INET_, SOCK_STREAM_)
INET_TABLE(proc_show_net_tcp6, AF_INET6_, SOCK_STREAM_)
INET_TABLE(proc_show_net_udp, AF_INET_, SOCK_DGRAM_)
INET_TABLE(proc_show_net_udp6, AF_INET6_, SOCK_DGRAM_)
INET_TABLE(proc_show_net_raw, AF_INET_, SOCK_RAW_)
INET_TABLE(proc_show_net_raw6, AF_INET6_, SOCK_RAW_)

static void unix_line(const struct sock_info *info, void *context) {
    struct proc_data *buf = context;
    proc_printf(buf, "0000000000000000: 00000002 00000000 %08X %04X %02X %5lu", info->listening ? 0x10000 : 0,
            info->type, info->connected ? 3 : 1, info->inode);
    if (info->name_len) {
        proc_printf(buf, " ");
        // An abstract name starts with a NUL, shown as "@"; a path ends with one.
        for (unsigned i = 0; i < info->name_len && (info->name[i] || info->name[0] == 0); i++)
            proc_printf(buf, "%c", info->name[i] ? info->name[i] : '@');
    }
    proc_printf(buf, "\n");
}
static int proc_show_net_unix(struct proc_entry *UNUSED(entry), struct proc_data *buf) {
    proc_printf(buf, "Num               RefCount Protocol Flags    Type St Inode Path\n");
    sock_info_each(AF_LOCAL_, 0, unix_line, buf);
    return 0;
}

struct proc_children proc_net_children = PROC_CHILDREN({
    {"dev", .show = proc_show_net_dev},
    {"if_inet6", .show = proc_show_net_if_inet6},
    {"raw", .show = proc_show_net_raw},
    {"raw6", .show = proc_show_net_raw6},
    {"route", .show = proc_show_net_route},
    {"tcp", .show = proc_show_net_tcp},
    {"tcp6", .show = proc_show_net_tcp6},
    {"udp", .show = proc_show_net_udp},
    {"udp6", .show = proc_show_net_udp6},
    {"unix", .show = proc_show_net_unix},
});
