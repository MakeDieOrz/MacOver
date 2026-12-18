//
//  PTNetworkSocketIf.m
//  PlayTools
//

#import "PSInternal.h"
#import "PTDetectionRules.h"
#import "PTFSInternal.h"
#import "PTRegistration.h"
#import "PTSystemSpooferInternal.h"
#import "PTTelemetryShm.h"
#include <arpa/inet.h>
#include <ctype.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/if_media.h>
#include <netinet/in.h>
#include <netinet6/in6_var.h>
#include <sys/ioctl.h>
#include <time.h>

#ifndef SIOCGIFEFLAGS
#define SIOCGIFEFLAGS _IOWR('i', 142, struct ifreq)
#endif
#ifndef SIOCGIFXFLAGS
#define SIOCGIFXFLAGS _IOWR('i', 206, struct ifreq)
#endif
#ifndef SIOCGIFTYPE
#define SIOCGIFTYPE _IOWR('i', 159, struct ifreq)
#endif
#ifndef SIOCGIFINDEX
#define SIOCGIFINDEX _IOWR('i', 32, struct ifreq)
#endif
#ifndef SIOCGIFDESC
typedef struct {
    char ifdr_name[IFNAMSIZ];
    u_int32_t ifdr_len;
    u_int8_t ifdr_desc[128];
} pt_if_descreq_t;
#define SIOCGIFDESC _IOWR('i', 144, pt_if_descreq_t)
#endif

static inline void pt_net_record_host_block(void) {
    pt_shield_hit(PT_SHIELD_INPROC_NET_RULE);
    pt_telemetry_record_inproc_net(false, true, false);
}

static BOOL pt_should_block_host_and_record(const char *host) {
    if (host != NULL && ps_should_block_host_cstr(host) != 0) {
        pt_net_record_host_block();
        return YES;
    }
    return NO;
}

static BOOL pt_should_block_cfhost_and_record(CFStringRef hostRef) {
    if (hostRef == NULL) return NO;
    char buf[512];
    const char *cstr = CFStringGetCStringPtr(hostRef, kCFStringEncodingUTF8);
    if (cstr == NULL && CFStringGetCString(hostRef, buf, sizeof(buf), kCFStringEncodingUTF8)) {
        cstr = buf;
    }
    return pt_should_block_host_and_record(cstr);
}

static void pt_mitm_record_recent_dns_from_addrinfo(const struct addrinfo *res);
static void pt_net_cache_dns_addrinfo(const char *hostname, const struct addrinfo *res);

static int pt_getaddrinfo(const char *hostname, const char *servname,
                          const struct addrinfo *hints, struct addrinfo **res) {
    if (pt_should_block_host_and_record(hostname)) {
        pt_net_flow_emit_deduped(hostname, 0, NULL, PT_NET_FLOW_PROTO_UDP,
                                 PT_NET_FLOW_DISP_BLOCKED, PT_NET_FLOW_METHOD_CONNECT,
                                 PT_NET_FLOW_SRC_DNS, NULL);
        PT_DEBUG_TRACE("network", "blocked getaddrinfo host=%s", hostname);
        return EAI_NONAME;
    }
    int rc = getaddrinfo(hostname, servname, hints, res);
    if (rc == 0 && res != NULL && *res != NULL) {
        pt_mitm_record_recent_dns_from_addrinfo(*res);
        pt_net_cache_dns_addrinfo(hostname, *res);
    }
    return rc;
}

static struct hostent *pt_gethostbyname(const char *name) {
    if (pt_should_block_host_and_record(name)) {
        h_errno = HOST_NOT_FOUND;
        return NULL;
    }
    return gethostbyname(name);
}

static struct hostent *pt_gethostbyname2(const char *name, int af) {
    if (pt_should_block_host_and_record(name)) {
        h_errno = HOST_NOT_FOUND;
        return NULL;
    }
    return gethostbyname2(name, af);
}

static DNSServiceErrorType pt_DNSServiceGetAddrInfo(
    DNSServiceRef *sdRef,
    DNSServiceFlags flags,
    uint32_t interfaceIndex,
    DNSServiceProtocol protocol,
    const char *hostname,
    DNSServiceGetAddrInfoReply callBack,
    void *context) {
    if (pt_should_block_host_and_record(hostname)) {
        return kDNSServiceErr_NoSuchRecord;
    }
    return DNSServiceGetAddrInfo(sdRef, flags, interfaceIndex, protocol, hostname, callBack, context);
}

static CFHostRef pt_CFHostCreateWithName(CFAllocatorRef allocator, CFStringRef hostname) {
    if (pt_should_block_cfhost_and_record(hostname)) {
        return CFHostCreateWithName(allocator, CFSTR("invalid.invalid."));
    }
    return CFHostCreateWithName(allocator, hostname);
}

static void pt_CFStreamCreatePairWithSocketToHost(
    CFAllocatorRef alloc,
    CFStringRef host,
    UInt32 port,
    CFReadStreamRef *readStream,
    CFWriteStreamRef *writeStream) {
    if (pt_should_block_cfhost_and_record(host)) {
        CFStreamCreatePairWithSocketToHost(alloc, CFSTR("0.0.0.0"), 1, readStream, writeStream);
        return;
    }
    CFStreamCreatePairWithSocketToHost(alloc, host, port, readStream, writeStream);
}

static NW_RETURNS_RETAINED nw_endpoint_t pt_nw_endpoint_create_host(const char *hostname, const char *port) {
    if (hostname == NULL || port == NULL) {
        return NULL;
    }
    if (ps_should_block_host_cstr(hostname)) {
        PSNetworkRuleSnapshot *snap = ps_get_network_rules();
        // Defer HTTP/HTTPS ports (including alternate 8080/8443) to LocalMITMProxyServer
        // for TCP connections; UDP/QUIC blocking is enforced in pt_nw_connection_create.
        BOOL deferToMITM = (snap != nil && snap.isBuiltInMITM && snap.proxyPort > 0 &&
                            (strcmp(port, "80") == 0 || strcmp(port, "443") == 0 ||
                             strcmp(port, "8080") == 0 || strcmp(port, "8443") == 0 ||
                             strcasecmp(port, "http") == 0 || strcasecmp(port, "https") == 0));
        if (!deferToMITM) {
            pt_net_record_host_block();
            PT_DEBUG_TRACE("network", "blocked nw_endpoint host=%s port=%s", hostname, port);
            return nw_endpoint_create_host("0.0.0.0", "1");
        }
    }
    return nw_endpoint_create_host(hostname, port);
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static SCNetworkReachabilityRef pt_SCNetworkReachabilityCreateWithName(
    CFAllocatorRef allocator,
    const char *nodename) {
    if (nodename == NULL) {
        return NULL;
    }
    if (ps_should_block_host_cstr(nodename)) {
        PSNetworkRuleSnapshot *snap = ps_get_network_rules();
        BOOL deferToMITM = (snap != nil && snap.isBuiltInMITM && snap.proxyPort > 0);
        if (!deferToMITM) {
            pt_net_record_host_block();
            return SCNetworkReachabilityCreateWithName(allocator, "invalid.invalid.");
        }
    }
    return SCNetworkReachabilityCreateWithName(allocator, nodename);
}
#pragma clang diagnostic pop


typedef struct {
    BOOL active;
    BOOL prev_tls_cwd;
    int dirfd;
    int saved_fd;
    int (*fn_pthread_fchdir)(int);
} pt_unix_fchdir_guard_t;

static int (*pt_get_pthread_fchdir_fn(void))(int) {
    static _Atomic(void *) s_fn = NULL;
    static _Atomic(int) s_inited = 0;
    if (atomic_load_explicit(&s_inited, memory_order_acquire) == 0) {
        void *sym = dlsym(RTLD_DEFAULT, "__pthread_fchdir");
        atomic_store_explicit(&s_fn, sym, memory_order_relaxed);
        atomic_store_explicit(&s_inited, 1, memory_order_release);
        return (int (*)(int))sym;
    }
    return (int (*)(int))atomic_load_explicit(&s_fn, memory_order_relaxed);
}

extern int pt_orig_close_nocancel(int fd) __asm("_close$NOCANCEL");

typedef struct {
    BOOL in_use;
    int fd;
    uint64_t sock_ino;
    uint64_t seq;
} pt_fd_slot_hdr_t;

typedef struct {
    os_unfair_lock lock;
    void *entries;
    size_t entry_size;
    size_t slot_count;
    uint64_t seq;
    _Atomic int tracked_count;
    _Atomic uint64_t fd_bitmap[4];
    _Atomic uint32_t high_count;
} pt_fd_table_t;

static inline pt_fd_slot_hdr_t *pt_fd_table_slot(const pt_fd_table_t *t, size_t i) {
    return (pt_fd_slot_hdr_t *)((uint8_t *)t->entries + i * t->entry_size);
}

static void pt_fd_table_recompute_bitmap_locked(pt_fd_table_t *t) {
    uint64_t bits[4] = {0ULL, 0ULL, 0ULL, 0ULL};
    uint32_t high = 0U;
    for (size_t i = 0; i < t->slot_count; i++) {
        const pt_fd_slot_hdr_t *e = pt_fd_table_slot(t, i);
        if (e->in_use && e->fd >= 0) {
            if ((unsigned int)e->fd < 256U) {
                bits[(unsigned int)e->fd >> 6U] |= (1ULL << ((unsigned int)e->fd & 63U));
            } else {
                high++;
            }
        }
    }
    for (size_t w = 0; w < 4U; w++) {
        atomic_store_explicit(&t->fd_bitmap[w], bits[w], memory_order_release);
    }
    atomic_store_explicit(&t->high_count, high, memory_order_release);
}

static BOOL pt_fd_table_may_contain_fd(const pt_fd_table_t *t, int fd) {
    if (fd < 0 || atomic_load_explicit(&t->tracked_count, memory_order_acquire) <= 0) {
        return NO;
    }
    if ((unsigned int)fd < 256U) {
        uint64_t word = atomic_load_explicit(&t->fd_bitmap[(unsigned int)fd >> 6U], memory_order_acquire);
        return ((word >> ((unsigned int)fd & 63U)) & 1ULL) != 0ULL;
    }
    return atomic_load_explicit(&t->high_count, memory_order_acquire) != 0U;
}

static pt_fd_slot_hdr_t *pt_fd_table_find_or_alloc_locked(pt_fd_table_t *t, int fd, BOOL *out_was_existing) {
    pt_fd_slot_hdr_t *free_slot = NULL;
    pt_fd_slot_hdr_t *oldest_slot = pt_fd_table_slot(t, 0U);
    for (size_t i = 0; i < t->slot_count; i++) {
        pt_fd_slot_hdr_t *e = pt_fd_table_slot(t, i);
        if (!e->in_use) {
            if (free_slot == NULL) {
                free_slot = e;
            }
            continue;
        }
        if (e->fd == fd) {
            if (out_was_existing != NULL) *out_was_existing = YES;
            return e;
        }
        if (e->seq < oldest_slot->seq) {
            oldest_slot = e;
        }
    }
    if (out_was_existing != NULL) *out_was_existing = NO;
    return (free_slot != NULL) ? free_slot : oldest_slot;
}

static void pt_fd_table_forget_fd(pt_fd_table_t *t, int fd) {
    if (!pt_fd_table_may_contain_fd(t, fd)) {
        return;
    }
    os_unfair_lock_lock(&t->lock);
    BOOL changed = NO;
    for (size_t i = 0; i < t->slot_count; i++) {
        pt_fd_slot_hdr_t *e = pt_fd_table_slot(t, i);
        if (e->in_use && e->fd == fd) {
            memset(e, 0, t->entry_size);
            atomic_fetch_sub_explicit(&t->tracked_count, 1, memory_order_release);
            changed = YES;
        }
    }
    if (changed) {
        pt_fd_table_recompute_bitmap_locked(t);
    }
    os_unfair_lock_unlock(&t->lock);
}

static void pt_fd_table_dup_fd(pt_fd_table_t *t, int oldfd, int newfd) {
    if (oldfd < 0 || newfd < 0 || oldfd == newfd ||
        atomic_load_explicit(&t->tracked_count, memory_order_acquire) <= 0) {
        return;
    }
    os_unfair_lock_lock(&t->lock);
    pt_fd_slot_hdr_t *src = NULL;
    pt_fd_slot_hdr_t *stale_new = NULL;
    pt_fd_slot_hdr_t *free_slot = NULL;
    pt_fd_slot_hdr_t *oldest_slot = pt_fd_table_slot(t, 0U);
    for (size_t i = 0; i < t->slot_count; i++) {
        pt_fd_slot_hdr_t *e = pt_fd_table_slot(t, i);
        if (!e->in_use) {
            if (free_slot == NULL) {
                free_slot = e;
            }
            continue;
        }
        if (e->fd == oldfd && src == NULL) {
            src = e;
        } else if (e->fd == newfd && stale_new == NULL) {
            stale_new = e;
        }
        if (e->seq < oldest_slot->seq) {
            oldest_slot = e;
        }
    }
    if (src != NULL) {
        pt_fd_slot_hdr_t *dst = (stale_new != NULL) ? stale_new : ((free_slot != NULL) ? free_slot : oldest_slot);
        BOOL was_in_use = dst->in_use;
        memmove(dst, src, t->entry_size);
        dst->in_use = YES;
        dst->fd = newfd;
        dst->seq = ++t->seq;
        if (!was_in_use) {
            atomic_fetch_add_explicit(&t->tracked_count, 1, memory_order_release);
        }
    } else if (stale_new != NULL) {
        memset(stale_new, 0, t->entry_size);
        atomic_fetch_sub_explicit(&t->tracked_count, 1, memory_order_release);
    }
    pt_fd_table_recompute_bitmap_locked(t);
    os_unfair_lock_unlock(&t->lock);
}

#define PT_UNIX_REL_SOCK_SLOTS 256U
#define PT_UNIX_SUN_PATH_CAP sizeof(((struct sockaddr_un *)0)->sun_path)

typedef struct {
    pt_fd_slot_hdr_t hdr;
    BOOL has_local;
    BOOL has_peer;
    char leaf[PT_UNIX_SUN_PATH_CAP];
    char local_path[PT_UNIX_SUN_PATH_CAP];
    char peer_path[PT_UNIX_SUN_PATH_CAP];
} pt_unix_rel_sock_entry_t;
_Static_assert(offsetof(pt_unix_rel_sock_entry_t, hdr) == 0, "hdr must be first");

static pt_unix_rel_sock_entry_t s_unix_rel_sock_table[PT_UNIX_REL_SOCK_SLOTS];
static pt_fd_table_t s_unix_sock_table_ctl = {
    .lock = OS_UNFAIR_LOCK_INIT,
    .entries = s_unix_rel_sock_table,
    .entry_size = sizeof(pt_unix_rel_sock_entry_t),
    .slot_count = PT_UNIX_REL_SOCK_SLOTS,
};

#define PT_MITM_PEER_SLOTS 256U

typedef struct {
    pt_fd_slot_hdr_t hdr;
    struct sockaddr_storage orig_peer;
    socklen_t orig_len;
} pt_mitm_peer_entry_t;
_Static_assert(offsetof(pt_mitm_peer_entry_t, hdr) == 0, "hdr must be first");

static pt_mitm_peer_entry_t s_mitm_peer_table[PT_MITM_PEER_SLOTS];
static pt_fd_table_t s_mitm_peer_table_ctl = {
    .lock = OS_UNFAIR_LOCK_INIT,
    .entries = s_mitm_peer_table,
    .entry_size = sizeof(pt_mitm_peer_entry_t),
    .slot_count = PT_MITM_PEER_SLOTS,
};

static BOOL s_recent_dns_has_v4 = NO;
static struct sockaddr_in s_recent_dns_v4;
static uint64_t s_recent_dns_v4_ns = 0;
static BOOL s_recent_dns_has_v6 = NO;
static struct sockaddr_in6 s_recent_dns_v6;
static uint64_t s_recent_dns_v6_ns = 0;

static os_unfair_lock s_spoofed_local_ip_lock = OS_UNFAIR_LOCK_INIT;
static uint64_t s_spoofed_local_ip_ts_ns = 0;
static BOOL s_spoofed_local_has_v4 = NO;
static struct in_addr s_spoofed_local_v4;
static BOOL s_spoofed_local_has_v6 = NO;
static struct in6_addr s_spoofed_local_v6;

static uint64_t pt_net_monotonic_ns(void);
static uint64_t pt_unix_sock_ino(int fd);

static inline BOOL pt_ipv4_be_is_loopback(uint32_t addr_be) {
    return (ntohl(addr_be) & 0xFF000000U) == 0x7F000000U;
}

static inline BOOL pt_ipv4_be_is_unroutable(uint32_t addr_be, BOOL reject_linklocal) {
    uint32_t ip = ntohl(addr_be);
    return ip == 0U ||
           (ip & 0xFF000000U) == 0x7F000000U ||
           (reject_linklocal && (ip & 0xFFFF0000U) == 0xA9FE0000U);
}

static BOOL pt_ipv6_is_loopback(const struct in6_addr *a, BOOL check_v4mapped) {
    if (IN6_IS_ADDR_LOOPBACK(a)) {
        return YES;
    }
    if (check_v4mapped && IN6_IS_ADDR_V4MAPPED(a)) {
        uint32_t v4be = 0U;
        memcpy(&v4be, &a->s6_addr[12], sizeof(v4be));
        return pt_ipv4_be_is_loopback(v4be);
    }
    return NO;
}

static BOOL pt_ipv6_is_unroutable(const struct in6_addr *a, BOOL reject_linklocal, BOOL check_v4mapped) {
    if (IN6_IS_ADDR_UNSPECIFIED(a) || IN6_IS_ADDR_LOOPBACK(a) ||
        (reject_linklocal && IN6_IS_ADDR_LINKLOCAL(a))) {
        return YES;
    }
    if (check_v4mapped && IN6_IS_ADDR_V4MAPPED(a)) {
        uint32_t v4be = 0U;
        memcpy(&v4be, &a->s6_addr[12], sizeof(v4be));
        return pt_ipv4_be_is_unroutable(v4be, reject_linklocal);
    }
    return NO;
}

static void pt_sockaddr_init_v4(struct sockaddr_in *sin, uint32_t addr_be, uint16_t port_host) {
    memset(sin, 0, sizeof(*sin));
    sin->sin_len = (uint8_t)sizeof(*sin);
    sin->sin_family = AF_INET;
    sin->sin_port = htons(port_host);
    sin->sin_addr.s_addr = addr_be;
}

static void pt_sockaddr_init_v6(struct sockaddr_in6 *sin6, const struct in6_addr *addr6, uint16_t port_host) {
    memset(sin6, 0, sizeof(*sin6));
    sin6->sin6_len = (uint8_t)sizeof(*sin6);
    sin6->sin6_family = AF_INET6;
    sin6->sin6_port = htons(port_host);
    sin6->sin6_addr = *addr6;
}

static void pt_mitm_record_recent_dns_from_addrinfo(const struct addrinfo *res) {
    if (res == NULL) {
        return;
    }
    BOOL found_v4 = NO;
    struct sockaddr_in v4;
    memset(&v4, 0, sizeof(v4));
    BOOL found_v6 = NO;
    struct sockaddr_in6 v6;
    memset(&v6, 0, sizeof(v6));
    for (const struct addrinfo *cur = res; cur != NULL && (!found_v4 || !found_v6); cur = cur->ai_next) {
        if (cur->ai_addr == NULL || ps_is_hidden_proxy_sockaddr(cur->ai_addr, cur->ai_addrlen)) {
            continue;
        }
        if (!found_v4 && cur->ai_family == AF_INET && cur->ai_addrlen >= (socklen_t)sizeof(struct sockaddr_in)) {
            struct sockaddr_in sin;
            memcpy(&sin, cur->ai_addr, sizeof(sin));
            if (!pt_ipv4_be_is_unroutable(sin.sin_addr.s_addr, NO)) {
                sin.sin_len = (uint8_t)sizeof(sin);
                if (sin.sin_port == 0) {
                    sin.sin_port = htons(443);
                }
                v4 = sin;
                found_v4 = YES;
            }
        } else if (!found_v6 && cur->ai_family == AF_INET6 && cur->ai_addrlen >= (socklen_t)sizeof(struct sockaddr_in6)) {
            struct sockaddr_in6 sin6;
            memcpy(&sin6, cur->ai_addr, sizeof(sin6));
            if (!pt_ipv6_is_unroutable(&sin6.sin6_addr, NO, NO)) {
                sin6.sin6_len = (uint8_t)sizeof(sin6);
                if (sin6.sin6_port == 0) {
                    sin6.sin6_port = htons(443);
                }
                v6 = sin6;
                found_v6 = YES;
            }
        }
    }
    if (!found_v4 && !found_v6) {
        return;
    }
    uint64_t now_ns = pt_net_monotonic_ns();
    os_unfair_lock_lock(&s_mitm_peer_table_ctl.lock);
    if (found_v4) {
        s_recent_dns_v4 = v4;
        s_recent_dns_v4_ns = now_ns;
        s_recent_dns_has_v4 = YES;
    }
    if (found_v6) {
        s_recent_dns_v6 = v6;
        s_recent_dns_v6_ns = now_ns;
        s_recent_dns_has_v6 = YES;
    }
    os_unfair_lock_unlock(&s_mitm_peer_table_ctl.lock);
}

#define PT_NET_DNS_HOST_CACHE_SLOTS 64U
#define PT_NET_DNS_HOST_CACHE_TTL_NS (120ULL * 1000000000ULL)

typedef struct {
    sa_family_t family;
    uint8_t addr[16];
    char host[96];
    uint64_t timestamp_ns;
} pt_net_dns_host_entry_t;

static os_unfair_lock s_dns_host_cache_lock = OS_UNFAIR_LOCK_INIT;
static pt_net_dns_host_entry_t s_dns_host_cache[PT_NET_DNS_HOST_CACHE_SLOTS];
static uint32_t s_dns_host_cache_cursor = 0U;
static _Atomic uint32_t s_dns_host_cache_count = 0U;

static void pt_net_cache_dns_addrinfo(const char *hostname, const struct addrinfo *res) {
    if (hostname == NULL || hostname[0] == '\0' || res == NULL) {
        return;
    }
    struct in_addr dummy4;
    struct in6_addr dummy6;
    if (inet_pton(AF_INET, hostname, &dummy4) == 1 || inet_pton(AF_INET6, hostname, &dummy6) == 1) {
        return;
    }

    uint64_t now_ns = pt_net_monotonic_ns();
    os_unfair_lock_lock(&s_dns_host_cache_lock);
    size_t cached_count = 0U;
    for (const struct addrinfo *cur = res; cur != NULL && cached_count < 8U; cur = cur->ai_next) {
        if (cur->ai_addr == NULL || ps_is_hidden_proxy_sockaddr(cur->ai_addr, cur->ai_addrlen)) {
            continue;
        }
        sa_family_t fam = cur->ai_family;
        uint8_t addr_bytes[16] = {0};
        size_t addr_len = 0U;
        if (fam == AF_INET && cur->ai_addrlen >= (socklen_t)sizeof(struct sockaddr_in)) {
            struct sockaddr_in sin;
            memcpy(&sin, cur->ai_addr, sizeof(sin));
            if (pt_ipv4_be_is_unroutable(sin.sin_addr.s_addr, NO)) {
                continue;
            }
            memcpy(addr_bytes, &sin.sin_addr, 4U);
            addr_len = 4U;
        } else if (fam == AF_INET6 && cur->ai_addrlen >= (socklen_t)sizeof(struct sockaddr_in6)) {
            struct sockaddr_in6 sin6;
            memcpy(&sin6, cur->ai_addr, sizeof(sin6));
            if (pt_ipv6_is_unroutable(&sin6.sin6_addr, NO, NO)) {
                continue;
            }
            memcpy(addr_bytes, &sin6.sin6_addr, 16U);
            addr_len = 16U;
        } else {
            continue;
        }

        pt_net_dns_host_entry_t *dst = NULL;
        for (uint32_t i = 0U; i < PT_NET_DNS_HOST_CACHE_SLOTS; i++) {
            if (s_dns_host_cache[i].family == fam &&
                memcmp(s_dns_host_cache[i].addr, addr_bytes, addr_len) == 0) {
                dst = &s_dns_host_cache[i];
                break;
            }
        }
        if (dst == NULL) {
            dst = &s_dns_host_cache[s_dns_host_cache_cursor % PT_NET_DNS_HOST_CACHE_SLOTS];
            s_dns_host_cache_cursor = (s_dns_host_cache_cursor + 1U) % PT_NET_DNS_HOST_CACHE_SLOTS;
            uint32_t cur_cnt = atomic_load_explicit(&s_dns_host_cache_count, memory_order_relaxed);
            if (cur_cnt < PT_NET_DNS_HOST_CACHE_SLOTS) {
                atomic_store_explicit(&s_dns_host_cache_count, cur_cnt + 1U, memory_order_release);
            }
        }
        memset(dst, 0, sizeof(*dst));
        dst->family = fam;
        memcpy(dst->addr, addr_bytes, addr_len);
        strlcpy(dst->host, hostname, sizeof(dst->host));
        dst->timestamp_ns = now_ns;
        cached_count++;
    }
    os_unfair_lock_unlock(&s_dns_host_cache_lock);
}

static BOOL pt_net_lookup_cached_hostname(const struct sockaddr *sa, socklen_t sa_len, char *out_host, size_t out_cap) {
    if (sa == NULL || out_host == NULL || out_cap == 0U) {
        return NO;
    }
    uint32_t active = atomic_load_explicit(&s_dns_host_cache_count, memory_order_acquire);
    if (active == 0U) {
        return NO;
    }
    if (active > PT_NET_DNS_HOST_CACHE_SLOTS) {
        active = PT_NET_DNS_HOST_CACHE_SLOTS;
    }
    sa_family_t fam = sa->sa_family;
    uint8_t addr_bytes[16] = {0};
    size_t addr_len = 0U;
    if (fam == AF_INET && sa_len >= (socklen_t)sizeof(struct sockaddr_in)) {
        struct sockaddr_in sin;
        memcpy(&sin, sa, sizeof(sin));
        memcpy(addr_bytes, &sin.sin_addr, 4U);
        addr_len = 4U;
    } else if (fam == AF_INET6 && sa_len >= (socklen_t)sizeof(struct sockaddr_in6)) {
        struct sockaddr_in6 sin6;
        memcpy(&sin6, sa, sizeof(sin6));
        if (IN6_IS_ADDR_V4MAPPED(&sin6.sin6_addr)) {
            fam = AF_INET;
            memcpy(addr_bytes, &sin6.sin6_addr.s6_addr[12], 4U);
            addr_len = 4U;
        } else {
            memcpy(addr_bytes, &sin6.sin6_addr, 16U);
            addr_len = 16U;
        }
    } else {
        return NO;
    }

    uint64_t now_ns = pt_net_monotonic_ns();
    BOOL found = NO;
    os_unfair_lock_lock(&s_dns_host_cache_lock);
    for (uint32_t i = 0U; i < active; i++) {
        const pt_net_dns_host_entry_t *e = &s_dns_host_cache[i];
        if (e->family != fam || e->host[0] == '\0' || e->timestamp_ns == 0ULL) {
            continue;
        }
        if (now_ns > e->timestamp_ns && (now_ns - e->timestamp_ns) > PT_NET_DNS_HOST_CACHE_TTL_NS) {
            continue;
        }
        if (memcmp(e->addr, addr_bytes, addr_len) == 0) {
            strlcpy(out_host, e->host, out_cap);
            found = YES;
            break;
        }
    }
    os_unfair_lock_unlock(&s_dns_host_cache_lock);
    return found;
}

static void pt_net_emit_direct_socket_flow(int sockfd, const struct sockaddr *sa, socklen_t sa_len, const void *caller) {
    if (sa == NULL || caller == NULL ||
        ps_is_effective_system_or_playtools_caller(caller) ||
        pt_is_hidden_fd(sockfd) ||
        ps_is_hidden_proxy_sockaddr(sa, sa_len)) {
        return;
    }

    uint16_t port = 0U;
    char host_buf[96] = {0};
    if (sa->sa_family == AF_INET) {
        if (sa_len < (socklen_t)sizeof(struct sockaddr_in)) {
            return;
        }
        struct sockaddr_in sin;
        memcpy(&sin, sa, sizeof(sin));
        if (pt_ipv4_be_is_unroutable(sin.sin_addr.s_addr, NO)) {
            return;
        }
        port = ntohs(sin.sin_port);
        if (!pt_net_lookup_cached_hostname(sa, sa_len, host_buf, sizeof(host_buf)) &&
            inet_ntop(AF_INET, &sin.sin_addr, host_buf, (socklen_t)sizeof(host_buf)) == NULL) {
            return;
        }
    } else if (sa->sa_family == AF_INET6) {
        if (sa_len < (socklen_t)sizeof(struct sockaddr_in6)) {
            return;
        }
        struct sockaddr_in6 sin6;
        memcpy(&sin6, sa, sizeof(sin6));
        if (pt_ipv6_is_unroutable(&sin6.sin6_addr, NO, YES)) {
            return;
        }
        port = ntohs(sin6.sin6_port);
        if (!pt_net_lookup_cached_hostname(sa, sa_len, host_buf, sizeof(host_buf)) &&
            inet_ntop(AF_INET6, &sin6.sin6_addr, host_buf, (socklen_t)sizeof(host_buf)) == NULL) {
            return;
        }
    } else {
        return;
    }

    if (host_buf[0] == '\0' || port == 0U) {
        return;
    }

    int sock_type = 0;
    socklen_t opt_len = (socklen_t)sizeof(sock_type);
    if (getsockopt(sockfd, SOL_SOCKET, SO_TYPE, &sock_type, &opt_len) != 0) {
        sock_type = SOCK_STREAM;
    }
    BOOL is_udp = (sock_type == SOCK_DGRAM);
    uint8_t proto = is_udp ? ((port == 443U) ? PT_NET_FLOW_PROTO_QUIC : PT_NET_FLOW_PROTO_UDP) : PT_NET_FLOW_PROTO_TCP;
    uint8_t method_id = is_udp ? PT_NET_FLOW_METHOD_UDP : PT_NET_FLOW_METHOD_CONNECT;
    pt_net_flow_emit_deduped(host_buf, port, NULL, proto, PT_NET_FLOW_DISP_DIRECT,
                             method_id, PT_NET_FLOW_SRC_SOCKET, NULL);
}

__attribute__((visibility("hidden")))
void pt_network_record_mitm_peer(int fd, const struct sockaddr *peer, socklen_t len) {
    if (fd < 0 || peer == NULL || len == 0 || (size_t)len > sizeof(struct sockaddr_storage)) {
        return;
    }
    uint64_t ino = pt_unix_sock_ino(fd);
    os_unfair_lock_lock(&s_mitm_peer_table_ctl.lock);
    BOOL was_existing = NO;
    pt_mitm_peer_entry_t *dst = (pt_mitm_peer_entry_t *)pt_fd_table_find_or_alloc_locked(
        &s_mitm_peer_table_ctl, fd, &was_existing);
    BOOL was_in_use = dst->hdr.in_use;
    memset(dst, 0, sizeof(*dst));
    dst->hdr.in_use = YES;
    dst->hdr.fd = fd;
    dst->hdr.sock_ino = ino;
    dst->hdr.seq = ++s_mitm_peer_table_ctl.seq;
    memcpy(&dst->orig_peer, peer, (size_t)len);
    dst->orig_len = len;
    if (!was_in_use) {
        atomic_fetch_add_explicit(&s_mitm_peer_table_ctl.tracked_count, 1, memory_order_release);
    }
    pt_fd_table_recompute_bitmap_locked(&s_mitm_peer_table_ctl);
    os_unfair_lock_unlock(&s_mitm_peer_table_ctl.lock);
}

__attribute__((visibility("hidden")))
BOOL pt_network_get_or_synth_mitm_peer(int fd,
                                       int family,
                                       BOOL record_in_table,
                                       struct sockaddr_storage *out_addr,
                                       socklen_t *out_len) {
    if (out_addr == NULL || out_len == NULL) {
        return NO;
    }
    if (fd >= 0 && pt_network_lookup_mitm_peer(fd, out_addr, out_len)) {
        return YES;
    }
    struct sockaddr_storage synth;
    memset(&synth, 0, sizeof(synth));
    socklen_t synth_len = 0;
    uint64_t now_ns = pt_net_monotonic_ns();
    const uint64_t kRecentDnsTTLNs = 30000000000ULL;

    os_unfair_lock_lock(&s_mitm_peer_table_ctl.lock);
    if (family == AF_INET6) {
        if (s_recent_dns_has_v6 &&
            (now_ns == 0 || (now_ns >= s_recent_dns_v6_ns && (now_ns - s_recent_dns_v6_ns) < kRecentDnsTTLNs))) {
            memcpy(&synth, &s_recent_dns_v6, sizeof(s_recent_dns_v6));
            synth_len = (socklen_t)sizeof(struct sockaddr_in6);
        }
    } else if (s_recent_dns_has_v4 &&
               (now_ns == 0 || (now_ns >= s_recent_dns_v4_ns && (now_ns - s_recent_dns_v4_ns) < kRecentDnsTTLNs))) {
        memcpy(&synth, &s_recent_dns_v4, sizeof(s_recent_dns_v4));
        synth_len = (socklen_t)sizeof(struct sockaddr_in);
    }
    os_unfair_lock_unlock(&s_mitm_peer_table_ctl.lock);

    if (synth_len == 0) {
        os_unfair_lock_lock(&s_dns_host_cache_lock);
        uint32_t cnt = atomic_load_explicit(&s_dns_host_cache_count, memory_order_acquire);
        uint64_t best_ts = 0;
        for (uint32_t i = 0; i < cnt && i < PT_NET_DNS_HOST_CACHE_SLOTS; i++) {
            const pt_net_dns_host_entry_t *e = &s_dns_host_cache[i];
            if (e->family != family || e->host[0] == '\0') {
                continue;
            }
            if (now_ns != 0 && e->timestamp_ns > 0 && now_ns >= e->timestamp_ns &&
                (now_ns - e->timestamp_ns) >= PT_NET_DNS_HOST_CACHE_TTL_NS) {
                continue;
            }
            if (e->timestamp_ns >= best_ts) {
                best_ts = e->timestamp_ns;
                if (family == AF_INET6) {
                    struct sockaddr_in6 sin6;
                    struct in6_addr addr6;
                    memcpy(&addr6, e->addr, sizeof(addr6));
                    pt_sockaddr_init_v6(&sin6, &addr6, 443);
                    memcpy(&synth, &sin6, sizeof(sin6));
                    synth_len = (socklen_t)sizeof(sin6);
                } else {
                    struct sockaddr_in sin;
                    uint32_t ip_be = 0;
                    memcpy(&ip_be, e->addr, 4U);
                    pt_sockaddr_init_v4(&sin, ip_be, 443);
                    memcpy(&synth, &sin, sizeof(sin));
                    synth_len = (socklen_t)sizeof(sin);
                }
            }
        }
        os_unfair_lock_unlock(&s_dns_host_cache_lock);
    }
    if (synth_len == 0) {
        uint32_t h = (uint32_t)getpid() * 2654435761U ^ (uint32_t)(fd >= 0 ? fd : 7) * 40503U;
        if (family == AF_INET6) {
            struct sockaddr_in6 sin6;
            struct in6_addr addr6;
            memset(&addr6, 0, sizeof(addr6));
            addr6.s6_addr[0] = 0x26U;
            addr6.s6_addr[1] = 0x06U;
            addr6.s6_addr[2] = 0x47U;
            addr6.s6_addr[3] = 0x00U;
            addr6.s6_addr[12] = (uint8_t)((h >> 24U) & 0xFFU);
            addr6.s6_addr[13] = (uint8_t)((h >> 16U) & 0xFFU);
            addr6.s6_addr[14] = (uint8_t)((h >> 8U) & 0xFFU);
            addr6.s6_addr[15] = (uint8_t)((h & 0xFEU) | 1U);
            pt_sockaddr_init_v6(&sin6, &addr6, 443);
            memcpy(&synth, &sin6, sizeof(sin6));
            synth_len = (socklen_t)sizeof(sin6);
        } else {
            struct sockaddr_in sin;
            // Deterministic non-Apple, non-RFC1918, non-RFC5737 public unicast fallback (104.20.x.y)
            uint32_t ip_host = (104U << 24U) | (20U << 16U) | (((h >> 8U) & 0xFFU) << 8U) | ((h & 0xFCU) | 2U);
            pt_sockaddr_init_v4(&sin, htonl(ip_host), 443);
            memcpy(&synth, &sin, sizeof(sin));
            synth_len = (socklen_t)sizeof(sin);
        }
    }
    if (record_in_table && fd >= 0) {
        pt_network_record_mitm_peer(fd, (const struct sockaddr *)&synth, synth_len);
    }
    *out_addr = synth;
    *out_len = synth_len;
    return YES;
}

__attribute__((visibility("hidden")))
BOOL pt_network_get_spoofed_local_ip_for_proxied_socket(int family,
                                                        struct sockaddr_storage *out_addr,
                                                        socklen_t *out_len) {
    if (out_addr == NULL || out_len == NULL) {
        return NO;
    }
    uint64_t now_ns = pt_net_monotonic_ns();
    BOOL need_refresh = NO;
    BOOL have_v4 = NO;
    struct in_addr v4;
    memset(&v4, 0, sizeof(v4));
    BOOL have_v6 = NO;
    struct in6_addr v6;
    memset(&v6, 0, sizeof(v6));

    os_unfair_lock_lock(&s_spoofed_local_ip_lock);
    if (s_spoofed_local_ip_ts_ns == 0 ||
        (now_ns != 0 && now_ns >= s_spoofed_local_ip_ts_ns &&
         (now_ns - s_spoofed_local_ip_ts_ns) >= 5000000000ULL)) {
        need_refresh = YES;
    } else {
        have_v4 = s_spoofed_local_has_v4;
        v4 = s_spoofed_local_v4;
        have_v6 = s_spoofed_local_has_v6;
        v6 = s_spoofed_local_v6;
    }
    os_unfair_lock_unlock(&s_spoofed_local_ip_lock);

    static _Thread_local int tls_refreshing_local_ip = 0;
    if (need_refresh && tls_refreshing_local_ip == 0) {
        tls_refreshing_local_ip = 1;
        int saved_errno = errno;
        struct ifaddrs *iflist = NULL;
        if (getifaddrs(&iflist) == 0 && iflist != NULL) {
            for (int pass = 0; pass < 2; pass++) {
                for (struct ifaddrs *cur = iflist; cur != NULL; cur = cur->ifa_next) {
                    if (cur->ifa_name == NULL || cur->ifa_addr == NULL) {
                        continue;
                    }
                    if ((cur->ifa_flags & (IFF_UP | IFF_RUNNING)) != (IFF_UP | IFF_RUNNING) ||
                        (cur->ifa_flags & IFF_LOOPBACK) != 0) {
                        continue;
                    }
                    if ((pass == 0 && strcmp(cur->ifa_name, "en0") != 0) ||
                        (pass == 1 && pt_is_hidden_network_ifname(cur->ifa_name))) {
                        continue;
                    }
                    if (!have_v4 && cur->ifa_addr->sa_family == AF_INET) {
                        const struct sockaddr_in *sin = (const struct sockaddr_in *)cur->ifa_addr;
                        if (!pt_ipv4_be_is_unroutable(sin->sin_addr.s_addr, YES)) {
                            v4 = sin->sin_addr;
                            have_v4 = YES;
                        }
                    } else if (!have_v6 && cur->ifa_addr->sa_family == AF_INET6) {
                        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)cur->ifa_addr;
                        if (!pt_ipv6_is_unroutable(&sin6->sin6_addr, YES, NO)) {
                            v6 = sin6->sin6_addr;
                            have_v6 = YES;
                        }
                    }
                }
            }
            freeifaddrs(iflist);
        }
        errno = saved_errno;
        os_unfair_lock_lock(&s_spoofed_local_ip_lock);
        s_spoofed_local_has_v4 = have_v4;
        if (have_v4) s_spoofed_local_v4 = v4;
        s_spoofed_local_has_v6 = have_v6;
        if (have_v6) s_spoofed_local_v6 = v6;
        s_spoofed_local_ip_ts_ns = (now_ns != 0) ? now_ns : 1ULL;
        os_unfair_lock_unlock(&s_spoofed_local_ip_lock);
        tls_refreshing_local_ip = 0;
    }

    memset(out_addr, 0, sizeof(*out_addr));
    if (family == AF_INET6) {
        struct in6_addr addr6 = v6;
        if (!have_v6) {
            memset(&addr6, 0, sizeof(addr6));
            (void)inet_pton(AF_INET6, "fd00::2", &addr6);
        }
        struct sockaddr_in6 sin6;
        pt_sockaddr_init_v6(&sin6, &addr6, 0);
        memcpy(out_addr, &sin6, sizeof(sin6));
        *out_len = (socklen_t)sizeof(sin6);
        return YES;
    }
    struct sockaddr_in sin;
    pt_sockaddr_init_v4(&sin, have_v4 ? v4.s_addr : htonl(0xC0A80164U), 0); // 192.168.1.100
    memcpy(out_addr, &sin, sizeof(sin));
    *out_len = (socklen_t)sizeof(sin);
    return YES;
}

__attribute__((visibility("hidden")))
BOOL pt_network_lookup_mitm_peer(int fd, struct sockaddr_storage *out_addr, socklen_t *out_len) {
    if (fd < 0 || out_addr == NULL || out_len == NULL ||
        atomic_load_explicit(&s_mitm_peer_table_ctl.tracked_count, memory_order_acquire) <= 0) {
        return NO;
    }
    uint64_t ino = pt_unix_sock_ino(fd);
    BOOL found = NO;
    os_unfair_lock_lock(&s_mitm_peer_table_ctl.lock);
    for (size_t i = 0; i < PT_MITM_PEER_SLOTS; i++) {
        pt_mitm_peer_entry_t *e = &s_mitm_peer_table[i];
        if (e->hdr.in_use && e->hdr.fd == fd) {
            if (ino != 0 && e->hdr.sock_ino != 0 && e->hdr.sock_ino != ino) {
                memset(e, 0, sizeof(*e));
                atomic_fetch_sub_explicit(&s_mitm_peer_table_ctl.tracked_count, 1, memory_order_release);
                pt_fd_table_recompute_bitmap_locked(&s_mitm_peer_table_ctl);
            } else {
                *out_addr = e->orig_peer;
                *out_len = e->orig_len;
                found = YES;
            }
            break;
        }
    }
    os_unfair_lock_unlock(&s_mitm_peer_table_ctl.lock);
    return found;
}

static BOOL pt_sockaddr_is_hidden_loopback_peer(const struct sockaddr *sa, socklen_t sa_len) {
    if (sa == NULL) {
        return NO;
    }
    if (sa->sa_family == AF_INET && sa_len >= (socklen_t)sizeof(struct sockaddr_in)) {
        struct sockaddr_in sin;
        memcpy(&sin, sa, sizeof(sin));
        return pt_ipv4_be_is_loopback(sin.sin_addr.s_addr) &&
               pt_is_hidden_loopback_port(ntohs(sin.sin_port));
    }
    if (sa->sa_family == AF_INET6 && sa_len >= (socklen_t)sizeof(struct sockaddr_in6)) {
        struct sockaddr_in6 sin6;
        memcpy(&sin6, sa, sizeof(sin6));
        return pt_ipv6_is_loopback(&sin6.sin6_addr, YES) &&
               pt_is_hidden_loopback_port(ntohs(sin6.sin6_port));
    }
    return NO;
}

static uint64_t pt_unix_sock_ino(int fd) {
    struct stat st;
    return (fd >= 0 && fstat(fd, &st) == 0) ? (uint64_t)st.st_ino : 0;
}

static void pt_unix_record_sock_path(int fd, BOOL is_peer, const char *leaf, const char *reported_path) {
    if (fd < 0 || reported_path == NULL || reported_path[0] == '\0' ||
        strlen(reported_path) >= PT_UNIX_SUN_PATH_CAP) {
        return;
    }
    uint64_t ino = pt_unix_sock_ino(fd);
    os_unfair_lock_lock(&s_unix_sock_table_ctl.lock);
    BOOL was_existing = NO;
    pt_unix_rel_sock_entry_t *dst = (pt_unix_rel_sock_entry_t *)pt_fd_table_find_or_alloc_locked(
        &s_unix_sock_table_ctl, fd, &was_existing);
    if (was_existing) {
        if (ino != 0 && dst->hdr.sock_ino != 0 && dst->hdr.sock_ino != ino) {
            dst->has_local = NO;
            dst->has_peer = NO;
            dst->leaf[0] = '\0';
            dst->local_path[0] = '\0';
            dst->peer_path[0] = '\0';
        }
    } else {
        if (!dst->hdr.in_use) {
            atomic_fetch_add_explicit(&s_unix_sock_table_ctl.tracked_count, 1, memory_order_release);
        }
        memset(dst, 0, sizeof(*dst));
        dst->hdr.in_use = YES;
        dst->hdr.fd = fd;
    }
    dst->hdr.sock_ino = ino;
    dst->hdr.seq = ++s_unix_sock_table_ctl.seq;
    if (leaf != NULL && leaf[0] != '\0') {
        strlcpy(dst->leaf, leaf, sizeof(dst->leaf));
    }
    if (is_peer) {
        dst->has_peer = YES;
        strlcpy(dst->peer_path, reported_path, sizeof(dst->peer_path));
    } else {
        dst->has_local = YES;
        strlcpy(dst->local_path, reported_path, sizeof(dst->local_path));
    }
    pt_fd_table_recompute_bitmap_locked(&s_unix_sock_table_ctl);
    os_unfair_lock_unlock(&s_unix_sock_table_ctl.lock);
}

static void pt_unix_copy_local_for_accept(int listen_fd, int client_fd) {
    if (listen_fd < 0 || client_fd < 0) {
        return;
    }
    uint64_t listen_ino = pt_unix_sock_ino(listen_fd);
    char leaf_buf[PT_UNIX_SUN_PATH_CAP] = {0};
    char local_buf[PT_UNIX_SUN_PATH_CAP] = {0};
    BOOL found = NO;

    os_unfair_lock_lock(&s_unix_sock_table_ctl.lock);
    const pt_unix_rel_sock_entry_t *best = NULL;
    for (size_t i = 0; i < PT_UNIX_REL_SOCK_SLOTS; i++) {
        const pt_unix_rel_sock_entry_t *e = &s_unix_rel_sock_table[i];
        if (!e->hdr.in_use || !e->has_local || e->local_path[0] == '\0') {
            continue;
        }
        if (e->hdr.fd == listen_fd && (listen_ino == 0 || e->hdr.sock_ino == 0 || e->hdr.sock_ino == listen_ino)) {
            best = e;
            break;
        }
        if (listen_ino != 0 && e->hdr.sock_ino == listen_ino && (best == NULL || e->hdr.seq > best->hdr.seq)) {
            best = e;
        }
    }
    if (best != NULL) {
        strlcpy(leaf_buf, best->leaf, sizeof(leaf_buf));
        strlcpy(local_buf, best->local_path, sizeof(local_buf));
        found = YES;
    }
    os_unfair_lock_unlock(&s_unix_sock_table_ctl.lock);

    if (found) {
        pt_unix_record_sock_path(client_fd, NO, leaf_buf, local_buf);
    }
}

__attribute__((visibility("hidden")))
void pt_network_notify_fd_dup(int oldfd, int newfd) {
    if (oldfd < 0 || newfd < 0 || oldfd == newfd) {
        return;
    }
    pt_fd_table_dup_fd(&s_mitm_peer_table_ctl, oldfd, newfd);
    pt_fd_table_dup_fd(&s_unix_sock_table_ctl, oldfd, newfd);
}

static BOOL pt_unix_lookup_sock_path(int fd,
                                     BOOL is_peer,
                                     const char *raw_kernel_path,
                                     char *out_path,
                                     size_t out_cap) {
    if (out_path == NULL || out_cap == 0) {
        return NO;
    }
    uint64_t ino = pt_unix_sock_ino(fd);
    BOOL found = NO;
    os_unfair_lock_lock(&s_unix_sock_table_ctl.lock);
    const pt_unix_rel_sock_entry_t *matched = NULL;
    if (fd >= 0) {
        for (size_t i = 0; i < PT_UNIX_REL_SOCK_SLOTS; i++) {
            const pt_unix_rel_sock_entry_t *e = &s_unix_rel_sock_table[i];
            if (!e->hdr.in_use || e->hdr.fd != fd) {
                continue;
            }
            if (ino != 0 && e->hdr.sock_ino != 0 && e->hdr.sock_ino != ino) {
                continue;
            }
            if (is_peer ? e->has_peer : e->has_local) {
                matched = e;
            }
            break;
        }
    }
    if (matched == NULL && ino != 0) {
        for (size_t i = 0; i < PT_UNIX_REL_SOCK_SLOTS; i++) {
            const pt_unix_rel_sock_entry_t *e = &s_unix_rel_sock_table[i];
            if (!e->hdr.in_use || e->hdr.sock_ino != ino || !(is_peer ? e->has_peer : e->has_local)) {
                continue;
            }
            if (matched == NULL || e->hdr.seq > matched->hdr.seq) {
                matched = e;
            }
        }
    }
    if (matched == NULL && raw_kernel_path != NULL &&
        strncmp(raw_kernel_path, "./", 2) == 0 && raw_kernel_path[2] != '\0') {
        const char *leaf = raw_kernel_path + 2;
        for (size_t i = 0; i < PT_UNIX_REL_SOCK_SLOTS; i++) {
            const pt_unix_rel_sock_entry_t *e = &s_unix_rel_sock_table[i];
            if (!e->hdr.in_use || e->leaf[0] == '\0' || strcmp(e->leaf, leaf) != 0) {
                continue;
            }
            if (((is_peer && (e->has_peer || e->has_local)) || (!is_peer && e->has_local)) &&
                (matched == NULL || e->hdr.seq > matched->hdr.seq)) {
                matched = e;
            }
        }
    }
    if (matched != NULL) {
        const char *val = NULL;
        if (is_peer) {
            val = matched->has_peer ? matched->peer_path : (matched->has_local ? matched->local_path : NULL);
        } else {
            val = matched->has_local ? matched->local_path : NULL;
        }
        if (val != NULL && val[0] != '\0' && strlcpy(out_path, val, out_cap) < out_cap) {
            found = YES;
        }
    }
    os_unfair_lock_unlock(&s_unix_sock_table_ctl.lock);
    return found;
}

static BOOL pt_normalize_relative_path(const char *src, char *dst, size_t dst_size) {
    if (src == NULL || dst == NULL || dst_size < 2 || src[0] == '\0' || src[0] == '/') {
        return NO;
    }
    const char *seg_ptrs[128];
    size_t seg_lens[128];
    size_t depth = 0;

    const char *p = src;
    while (*p != '\0') {
        while (*p == '/') {
            p++;
        }
        if (*p == '\0') {
            break;
        }
        const char *start = p;
        while (*p != '\0' && *p != '/') {
            p++;
        }
        size_t len = (size_t)(p - start);
        if (len == 1U && start[0] == '.') {
            continue;
        }
        if (len == 2U && start[0] == '.' && start[1] == '.') {
            if (depth > 0U && !(seg_lens[depth - 1U] == 2U &&
                                seg_ptrs[depth - 1U][0] == '.' &&
                                seg_ptrs[depth - 1U][1] == '.')) {
                depth--;
            } else {
                if (depth >= 128U) {
                    return NO;
                }
                seg_ptrs[depth] = start;
                seg_lens[depth] = len;
                depth++;
            }
            continue;
        }
        if (depth >= 128U) {
            return NO;
        }
        seg_ptrs[depth] = start;
        seg_lens[depth] = len;
        depth++;
    }

    if (depth == 0U) {
        if (dst_size < 2U) {
            return NO;
        }
        dst[0] = '.';
        dst[1] = '\0';
        return YES;
    }

    size_t out = 0U;
    for (size_t i = 0U; i < depth; i++) {
        if (i > 0U) {
            if (out + 1U >= dst_size) {
                return NO;
            }
            dst[out++] = '/';
        }
        if (out + seg_lens[i] >= dst_size) {
            return NO;
        }
        memcpy(dst + out, seg_ptrs[i], seg_lens[i]);
        out += seg_lens[i];
    }
    dst[out] = '\0';
    return YES;
}

static void pt_unix_guard_init(pt_unix_fchdir_guard_t *out_guard) {
    if (out_guard != NULL) {
        memset(out_guard, 0, sizeof(*out_guard));
        out_guard->dirfd = -1;
        out_guard->saved_fd = -1;
    }
}

static int pt_prepare_unix_sockaddr(const struct sockaddr *address,
                                    socklen_t address_len,
                                    const void *caller,
                                    struct sockaddr_un *out_mapped,
                                    socklen_t *out_len,
                                    pt_unix_fchdir_guard_t *out_guard,
                                    char *out_leaf,
                                    size_t out_leaf_cap,
                                    char *out_virt,
                                    size_t out_virt_cap) {
    pt_unix_guard_init(out_guard);
    if (out_leaf != NULL && out_leaf_cap > 0) {
        out_leaf[0] = '\0';
    }
    if (out_virt != NULL && out_virt_cap > 0) {
        out_virt[0] = '\0';
    }
    if (address == NULL ||
        address_len <= (socklen_t)offsetof(struct sockaddr_un, sun_path) ||
        address->sa_family != AF_UNIX) {
        return 0;
    }
    const struct sockaddr_un *un = (const struct sockaddr_un *)address;
    size_t max_sun = (size_t)address_len - offsetof(struct sockaddr_un, sun_path);
    if (max_sun == 0U || un->sun_path[0] == '\0') {
        return 0;
    }
    char raw_path[PATH_MAX];
    size_t copy_len = strnlen(un->sun_path, MIN(max_sun, sizeof(raw_path) - 1U));
    memcpy(raw_path, un->sun_path, copy_len);
    raw_path[copy_len] = '\0';

    BOOL is_relative = (raw_path[0] != '/');
    char norm_rel[PT_UNIX_SUN_PATH_CAP];
    char abs_raw[PATH_MAX];
    const char *fs_input = raw_path;

    if (is_relative) {
        if (!pt_is_bypass_enabled() || pt_is_effective_system_or_playtools_caller(caller)) {
            return 0;
        }
        if (!pt_normalize_relative_path(raw_path, norm_rel, sizeof(norm_rel))) {
            errno = ENAMETOOLONG;
            return -1;
        }
        char cwd_buf[PATH_MAX];
        if (getcwd(cwd_buf, sizeof(cwd_buf)) == NULL || cwd_buf[0] != '/') {
            return 0;
        }
        const char *cwd = cwd_buf;
        if (strncmp(cwd, "/System/Volumes/Data/", 21) == 0) {
            cwd += 20;
        }
        int jn = snprintf(abs_raw, sizeof(abs_raw), "%s/%s",
                          (strcmp(cwd, "/") == 0) ? "" : cwd, raw_path);
        if (jn < 0 || (size_t)jn >= sizeof(abs_raw)) {
            errno = ENAMETOOLONG;
            return -1;
        }
        fs_input = abs_raw;
    }

    char resolved_buf[PATH_MAX];
    const char *resolved = NULL;
    int is_sys = -1;
    pt_fs_path_disposition_t disp = pt_prepare_fs_path_cached_caller(
        fs_input, caller, resolved_buf, sizeof(resolved_buf), &resolved, &is_sys);
    if (disp == PT_FS_PATH_HIDDEN) {
        errno = ENOENT;
        return -1;
    }
    if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
        errno = EACCES;
        return -1;
    }
    char norm_resolved_buf[PATH_MAX];
    if (resolved != NULL && resolved[0] == '/' && pt_needs_lexical_norm(resolved)) {
        const char *collapsed = pt_normalize_lexical_path(resolved, norm_resolved_buf, sizeof(norm_resolved_buf));
        if (collapsed == NULL) {
            errno = ENAMETOOLONG;
            return -1;
        }
        resolved = collapsed;
    }
    if (resolved == NULL || (!is_relative && strcmp(resolved, raw_path) == 0)) {
        return 0;
    }
    size_t rlen = strlen(resolved);
    if (rlen < sizeof(out_mapped->sun_path)) {
        if (is_relative && out_virt != NULL && out_virt_cap > 0) {
            strlcpy(out_virt, norm_rel, out_virt_cap);
        }
        memset(out_mapped, 0, sizeof(*out_mapped));
        out_mapped->sun_family = AF_UNIX;
        memcpy(out_mapped->sun_path, resolved, rlen + 1U);
        out_mapped->sun_len = (unsigned char)SUN_LEN(out_mapped);
        *out_len = (socklen_t)sizeof(*out_mapped);
        return 1;
    }
    if (out_guard == NULL) {
        errno = ENAMETOOLONG;
        return -1;
    }
    const char *slash = strrchr(resolved, '/');
    if (slash == NULL || slash[1] == '\0') {
        errno = ENAMETOOLONG;
        return -1;
    }
    size_t parent_len = (size_t)(slash - resolved);
    char parent_dir[PATH_MAX];
    if (parent_len == 0) {
        parent_dir[0] = '/';
        parent_dir[1] = '\0';
    } else if (parent_len < sizeof(parent_dir)) {
        memcpy(parent_dir, resolved, parent_len);
        parent_dir[parent_len] = '\0';
    } else {
        errno = ENAMETOOLONG;
        return -1;
    }
    const char *leaf = slash + 1;
    char rel[sizeof(out_mapped->sun_path)];
    int rn = snprintf(rel, sizeof(rel), "./%s", leaf);
    if (rn < 0 || (size_t)rn >= sizeof(rel)) {
        errno = ENAMETOOLONG;
        return -1;
    }
    int (*fn)(int) = pt_get_pthread_fchdir_fn();
    if (fn == NULL) {
        errno = ENAMETOOLONG;
        return -1;
    }
    int dirfd = pt_orig_open_nocancel(parent_dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dirfd < 0) {
        return -1;
    }
    int saved_fd = pt_orig_open_nocancel(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fn(dirfd) != 0) {
        int saved_err = errno;
        close(dirfd);
        if (saved_fd >= 0) {
            close(saved_fd);
        }
        errno = saved_err;
        return -1;
    }
    out_guard->active = YES;
    out_guard->prev_tls_cwd = pt_has_tls_per_thread_cwd();
    pt_set_tls_per_thread_cwd(YES);
    out_guard->dirfd = dirfd;
    out_guard->saved_fd = saved_fd;
    out_guard->fn_pthread_fchdir = fn;

    if (out_leaf != NULL && out_leaf_cap > 0) {
        strlcpy(out_leaf, leaf, out_leaf_cap);
    }
    if (out_virt != NULL && out_virt_cap > 0) {
        if (is_relative) {
            strlcpy(out_virt, norm_rel, out_virt_cap);
        } else if ((strncmp(raw_path, "/var/", 5) == 0 || strncmp(raw_path, "/private/var/", 13) == 0) &&
                   strlen(raw_path) < out_virt_cap) {
            strlcpy(out_virt, raw_path, out_virt_cap);
        } else {
            char vbuf[PATH_MAX];
            const char *vp = pt_virtualize_path_for_app(resolved, vbuf, sizeof(vbuf), NO);
            if (vp != NULL && vp[0] == '/' && strlen(vp) < out_virt_cap) {
                strlcpy(out_virt, vp, out_virt_cap);
            }
        }
    }

    memset(out_mapped, 0, sizeof(*out_mapped));
    out_mapped->sun_family = AF_UNIX;
    memcpy(out_mapped->sun_path, rel, (size_t)rn + 1U);
    out_mapped->sun_len = (unsigned char)SUN_LEN(out_mapped);
    *out_len = (socklen_t)sizeof(*out_mapped);
    return 1;
}

static void pt_end_unix_fchdir(pt_unix_fchdir_guard_t *guard) {
    if (guard == NULL || !guard->active) {
        return;
    }
    int saved_errno = errno;
    BOOL restored_to_proc_cwd = NO;
    if (guard->fn_pthread_fchdir != NULL) {
        if (guard->saved_fd >= 0) {
            struct stat st_saved, st_proc;
            BOOL have_saved = (fstat(guard->saved_fd, &st_saved) == 0);
            if (guard->fn_pthread_fchdir(-1) == 0) {
                if (have_saved) {
                    int pfd = pt_orig_open_nocancel(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
                    BOOL match_proc = (pfd >= 0 && fstat(pfd, &st_proc) == 0 &&
                                       st_proc.st_dev == st_saved.st_dev &&
                                       st_proc.st_ino == st_saved.st_ino);
                    if (pfd >= 0) {
                        close(pfd);
                    }
                    if (!match_proc) {
                        (void)guard->fn_pthread_fchdir(guard->saved_fd);
                    } else {
                        restored_to_proc_cwd = YES;
                    }
                } else {
                    restored_to_proc_cwd = YES;
                }
            } else {
                (void)guard->fn_pthread_fchdir(guard->saved_fd);
            }
        } else {
            if (guard->fn_pthread_fchdir(-1) == 0) {
                restored_to_proc_cwd = YES;
            }
        }
    }
    if (guard->saved_fd >= 0) {
        close(guard->saved_fd);
    }
    if (guard->dirfd >= 0) {
        close(guard->dirfd);
    }
    pt_set_tls_per_thread_cwd(restored_to_proc_cwd ? NO : YES);
    guard->active = NO;
    guard->dirfd = -1;
    guard->saved_fd = -1;
    errno = saved_errno;
}

static void pt_unix_clear_sensitive_sockaddr(struct sockaddr_un *un, socklen_t *address_len, size_t avail) {
    memset(un->sun_path, 0, avail);
    un->sun_len = (unsigned char)offsetof(struct sockaddr_un, sun_path);
    *address_len = (socklen_t)offsetof(struct sockaddr_un, sun_path);
}

static void pt_virtualize_unix_sockaddr_out(int socket_fd,
                                            BOOL is_peer,
                                            struct sockaddr *address,
                                            socklen_t *address_len,
                                            socklen_t caller_cap,
                                            const void *caller) {
    if (address == NULL || address_len == NULL ||
        caller_cap <= (socklen_t)offsetof(struct sockaddr_un, sun_path) ||
        *address_len <= (socklen_t)offsetof(struct sockaddr_un, sun_path) ||
        address->sa_family != AF_UNIX ||
        !pt_is_bypass_enabled() ||
        pt_is_effective_system_or_playtools_caller(caller)) {
        return;
    }
    struct sockaddr_un *un = (struct sockaddr_un *)address;
    size_t written = (size_t)MIN(*address_len, caller_cap);
    size_t avail = written - offsetof(struct sockaddr_un, sun_path);
    if (avail == 0 || un->sun_path[0] == '\0') {
        return;
    }
    char raw_path[PATH_MAX];
    size_t n = strnlen(un->sun_path, MIN(avail, sizeof(raw_path) - 1U));
    memcpy(raw_path, un->sun_path, n);
    raw_path[n] = '\0';

    char vbuf[PATH_MAX];
    const char *virt = NULL;
    if (pt_unix_lookup_sock_path(socket_fd, is_peer, raw_path, vbuf, sizeof(vbuf))) {
        virt = vbuf;
    } else if (raw_path[0] == '/') {
        virt = pt_virtualize_path_for_app(raw_path, vbuf, sizeof(vbuf), NO);
    }
    if (virt == NULL || strcmp(virt, raw_path) == 0) {
        if (pt_is_sensitive_unix_socket_path(raw_path, caller)) {
            pt_unix_clear_sensitive_sockaddr(un, address_len, avail);
        }
        return;
    }
    if (pt_is_sensitive_unix_socket_path(virt, caller)) {
        pt_unix_clear_sensitive_sockaddr(un, address_len, avail);
        return;
    }
    size_t vlen = strlen(virt);
    size_t path_cap = (size_t)caller_cap - offsetof(struct sockaddr_un, sun_path);
    socklen_t needed_len = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + vlen + 1U);
    if (needed_len <= caller_cap && vlen + 1U <= path_cap) {
        memcpy(un->sun_path, virt, vlen + 1U);
        un->sun_len = (unsigned char)MIN((size_t)needed_len, (size_t)UCHAR_MAX);
        *address_len = needed_len;
    } else if (avail > 0) {
        size_t copy_n = MIN(vlen, avail - 1U);
        memcpy(un->sun_path, virt, copy_n);
        un->sun_path[copy_n] = '\0';
        un->sun_len = (unsigned char)MIN(written, (size_t)UCHAR_MAX);
    }
}

static BOOL pt_msghdr_contains_hidden_fd(const struct msghdr *message) {
    if (message == NULL || message->msg_control == NULL ||
        !pt_is_valid_user_pointer(message->msg_control) ||
        message->msg_controllen < (socklen_t)sizeof(struct cmsghdr)) {
        return NO;
    }
    const unsigned char *ctrl_base = (const unsigned char *)message->msg_control;
    const unsigned char *ctrl_end = ctrl_base + (size_t)message->msg_controllen;
    const unsigned char *ptr = ctrl_base;
    const size_t data_hdr_len = (size_t)CMSG_LEN(0);
    while ((size_t)(ctrl_end - ptr) >= sizeof(struct cmsghdr)) {
        struct cmsghdr hdr;
        memcpy(&hdr, ptr, sizeof(hdr));
        if (hdr.cmsg_len < (socklen_t)sizeof(struct cmsghdr) ||
            (size_t)hdr.cmsg_len > (size_t)(ctrl_end - ptr)) {
            break;
        }
        if (hdr.cmsg_level == SOL_SOCKET && hdr.cmsg_type == SCM_RIGHTS &&
            (size_t)hdr.cmsg_len >= data_hdr_len + sizeof(int)) {
            size_t data_bytes = (size_t)hdr.cmsg_len - data_hdr_len;
            size_t fd_count = data_bytes / sizeof(int);
            const unsigned char *data = ptr + data_hdr_len;
            for (size_t i = 0; i < fd_count; i++) {
                int passed_fd = -1;
                memcpy(&passed_fd, data + i * sizeof(int), sizeof(int));
                if (pt_is_hidden_fd(passed_fd)) {
                    return YES;
                }
            }
        }
        size_t step = (size_t)__DARWIN_ALIGN32((uint32_t)hdr.cmsg_len);
        if (step < sizeof(struct cmsghdr) || step > (size_t)(ctrl_end - ptr)) {
            break;
        }
        ptr += step;
    }
    return NO;
}

static void pt_rewrite_loopback_local_sockaddr_in_place(struct sockaddr *address, socklen_t len) {
    if (address == NULL) {
        return;
    }
    if (address->sa_family == AF_INET && len >= (socklen_t)sizeof(struct sockaddr_in)) {
        struct sockaddr_in sin;
        memcpy(&sin, address, sizeof(sin));
        if (pt_ipv4_be_is_loopback(sin.sin_addr.s_addr)) {
            struct sockaddr_storage local_ss;
            socklen_t local_len = 0;
            if (pt_network_get_spoofed_local_ip_for_proxied_socket(AF_INET, &local_ss, &local_len) &&
                local_ss.ss_family == AF_INET) {
                struct sockaddr_in lsin;
                memcpy(&lsin, &local_ss, sizeof(lsin));
                sin.sin_addr = lsin.sin_addr;
                memcpy(address, &sin, sizeof(sin));
            }
        }
    } else if (address->sa_family == AF_INET6 && len >= (socklen_t)sizeof(struct sockaddr_in6)) {
        struct sockaddr_in6 sin6;
        memcpy(&sin6, address, sizeof(sin6));
        if (pt_ipv6_is_loopback(&sin6.sin6_addr, YES)) {
            struct sockaddr_storage local_ss;
            socklen_t local_len = 0;
            if (pt_network_get_spoofed_local_ip_for_proxied_socket(AF_INET6, &local_ss, &local_len) &&
                local_ss.ss_family == AF_INET6) {
                struct sockaddr_in6 lsin6;
                memcpy(&lsin6, &local_ss, sizeof(lsin6));
                sin6.sin6_addr = lsin6.sin6_addr;
                memcpy(address, &sin6, sizeof(sin6));
            }
        }
    }
}

static inline BOOL pt_hidden_fd_denied(int fd, const void *caller) {
    if (pt_is_hidden_fd(fd) && !ps_is_effective_system_or_playtools_caller(caller)) {
        errno = EBADF;
        return YES;
    }
    return NO;
}

static void pt_maybe_track_proxied_connect(int socket, const struct sockaddr *addr, socklen_t addr_len) {
    if (socket < 0 || addr == NULL ||
        (addr->sa_family != AF_INET && addr->sa_family != AF_INET6) ||
        pt_is_hidden_fd(socket) ||
        pt_sockaddr_is_hidden_loopback_peer(addr, addr_len)) {
        return;
    }
    if (ps_is_hidden_proxy_sockaddr(addr, addr_len)) {
        struct sockaddr_storage synth_ss;
        socklen_t synth_len = 0;
        (void)pt_network_get_or_synth_mitm_peer(socket, addr->sa_family, YES, &synth_ss, &synth_len);
    }
}

__attribute__((visibility("hidden")))
int pt_network_bind_with_caller(int socket,
                                const struct sockaddr *address,
                                socklen_t address_len,
                                int raw_syscall_num,
                                const void *caller) {
    if (pt_hidden_fd_denied(socket, caller)) {
        return -1;
    }
    struct sockaddr_un mapped;
    socklen_t mapped_len = address_len;
    pt_unix_fchdir_guard_t guard;
    char leaf_buf[sizeof(mapped.sun_path)];
    char virt_buf[sizeof(mapped.sun_path)];
    int prep = pt_prepare_unix_sockaddr(address, address_len, caller,
                                          &mapped, &mapped_len, &guard,
                                          leaf_buf, sizeof(leaf_buf), virt_buf, sizeof(virt_buf));
    if (prep < 0) {
        return -1;
    }
    const struct sockaddr *use_addr = (prep > 0) ? (const struct sockaddr *)&mapped : address;
    socklen_t use_len = (prep > 0) ? mapped_len : address_len;
    int ret = (raw_syscall_num >= 0)
        ? (int)pt_orig_syscall(raw_syscall_num, (uintptr_t)socket, (uintptr_t)use_addr, (uintptr_t)use_len, 0, 0, 0, 0, 0)
        : bind(socket, use_addr, use_len);
    int saved_err = errno;
    pt_end_unix_fchdir(&guard);
    if (ret == 0 && virt_buf[0] != '\0') {
        pt_unix_record_sock_path(socket, NO, leaf_buf, virt_buf);
    }
    errno = saved_err;
    return ret;
}

static int pt_bind(int socket, const struct sockaddr *address, socklen_t address_len) {
    return pt_network_bind_with_caller(socket, address, address_len, -1, __builtin_return_address(0));
}

extern int pt_orig_connect_nocancel(int, const struct sockaddr *, socklen_t)
    __asm__("_connect$NOCANCEL") __attribute__((weak_import));

static int pt_network_connect_impl(int socket,
                                   const struct sockaddr *address,
                                   socklen_t address_len,
                                   int raw_syscall_num,
                                   BOOL nocancel,
                                   const void *caller) {
    if (pt_hidden_fd_denied(socket, caller)) {
        return -1;
    }
    struct sockaddr_un mapped;
    socklen_t mapped_len = address_len;
    pt_unix_fchdir_guard_t guard;
    char leaf_buf[sizeof(mapped.sun_path)];
    char virt_buf[sizeof(mapped.sun_path)];
    int prep = pt_prepare_unix_sockaddr(address, address_len, caller,
                                          &mapped, &mapped_len, &guard,
                                          leaf_buf, sizeof(leaf_buf), virt_buf, sizeof(virt_buf));
    if (prep < 0) {
        return -1;
    }
    const struct sockaddr *use_addr = (prep > 0) ? (const struct sockaddr *)&mapped : address;
    socklen_t use_len = (prep > 0) ? mapped_len : address_len;
    int ret;
    if (raw_syscall_num >= 0) {
        ret = (int)pt_orig_syscall(raw_syscall_num, (uintptr_t)socket, (uintptr_t)use_addr, (uintptr_t)use_len, 0, 0, 0, 0, 0);
    } else if (nocancel && &pt_orig_connect_nocancel != NULL) {
        ret = pt_orig_connect_nocancel(socket, use_addr, use_len);
    } else {
        ret = connect(socket, use_addr, use_len);
    }
    int saved_err = errno;
    pt_end_unix_fchdir(&guard);
    if (ret == 0 || (ret < 0 && saved_err == EINPROGRESS)) {
        if (virt_buf[0] != '\0') {
            pt_unix_record_sock_path(socket, YES, leaf_buf, virt_buf);
        } else {
            pt_maybe_track_proxied_connect(socket, use_addr, use_len);
            pt_net_emit_direct_socket_flow(socket, use_addr, use_len, caller);
        }
    }
    errno = saved_err;
    return ret;
}

__attribute__((visibility("hidden")))
int pt_network_connectx_with_caller(int socket,
                                    const sa_endpoints_t *endpoints,
                                    sae_associd_t associd,
                                    unsigned int flags,
                                    const struct iovec *iov,
                                    unsigned int iovcnt,
                                    size_t *len,
                                    sae_connid_t *connid,
                                    int raw_syscall_num,
                                    const void *caller) {
    if (pt_hidden_fd_denied(socket, caller)) {
        return -1;
    }
    struct sockaddr_un dst_mapped;
    socklen_t dst_mapped_len = 0;
    pt_unix_fchdir_guard_t dst_guard;
    pt_unix_guard_init(&dst_guard);
    char dst_leaf[sizeof(dst_mapped.sun_path)] = {0};
    char dst_virt[sizeof(dst_mapped.sun_path)] = {0};

    struct sockaddr_un src_mapped;
    socklen_t src_mapped_len = 0;
    pt_unix_fchdir_guard_t src_guard;
    pt_unix_guard_init(&src_guard);
    char src_leaf[sizeof(src_mapped.sun_path)] = {0};
    char src_virt[sizeof(src_mapped.sun_path)] = {0};

    sa_endpoints_t local_ep;
    const sa_endpoints_t *use_ep = endpoints;
    if (endpoints != NULL) {
        local_ep = *endpoints;
        if (endpoints->sae_dstaddr != NULL && endpoints->sae_dstaddrlen > 0) {
            dst_mapped_len = endpoints->sae_dstaddrlen;
            int dst_prep = pt_prepare_unix_sockaddr(endpoints->sae_dstaddr, endpoints->sae_dstaddrlen, caller,
                                                    &dst_mapped, &dst_mapped_len, &dst_guard,
                                                    dst_leaf, sizeof(dst_leaf), dst_virt, sizeof(dst_virt));
            if (dst_prep < 0) {
                return -1;
            }
            if (dst_prep > 0) {
                local_ep.sae_dstaddr = (const struct sockaddr *)&dst_mapped;
                local_ep.sae_dstaddrlen = dst_mapped_len;
                use_ep = &local_ep;
            }
        }
        if (endpoints->sae_srcaddr != NULL && endpoints->sae_srcaddrlen > 0) {
            src_mapped_len = endpoints->sae_srcaddrlen;
            int src_prep = pt_prepare_unix_sockaddr(endpoints->sae_srcaddr, endpoints->sae_srcaddrlen, caller,
                                                    &src_mapped, &src_mapped_len,
                                                    dst_guard.active ? NULL : &src_guard,
                                                    src_leaf, sizeof(src_leaf), src_virt, sizeof(src_virt));
            if (src_prep < 0) {
                int saved_err = errno;
                pt_end_unix_fchdir(&dst_guard);
                errno = saved_err;
                return -1;
            }
            if (src_prep > 0) {
                local_ep.sae_srcaddr = (const struct sockaddr *)&src_mapped;
                local_ep.sae_srcaddrlen = src_mapped_len;
                use_ep = &local_ep;
            }
        }
    }

    int ret = (raw_syscall_num >= 0)
        ? (int)pt_orig_syscall(raw_syscall_num,
                               (uintptr_t)socket, (uintptr_t)use_ep, (uintptr_t)associd, (uintptr_t)flags,
                               (uintptr_t)iov, (uintptr_t)iovcnt, (uintptr_t)len, (uintptr_t)connid)
        : connectx(socket, use_ep, associd, flags, iov, iovcnt, len, connid);
    int saved_err = errno;
    pt_end_unix_fchdir(&src_guard);
    pt_end_unix_fchdir(&dst_guard);
    if (ret == 0 || (ret < 0 && saved_err == EINPROGRESS)) {
        if (dst_virt[0] != '\0') {
            pt_unix_record_sock_path(socket, YES, dst_leaf, dst_virt);
        } else if (endpoints != NULL && endpoints->sae_dstaddr != NULL) {
            pt_maybe_track_proxied_connect(socket, endpoints->sae_dstaddr, endpoints->sae_dstaddrlen);
            pt_net_emit_direct_socket_flow(socket, endpoints->sae_dstaddr, endpoints->sae_dstaddrlen, caller);
        }
        if (src_virt[0] != '\0') {
            pt_unix_record_sock_path(socket, NO, src_leaf, src_virt);
        }
    }
    errno = saved_err;
    return ret;
}

static int pt_connectx(int socket,
                       const sa_endpoints_t *endpoints,
                       sae_associd_t associd,
                       unsigned int flags,
                       const struct iovec *iov,
                       unsigned int iovcnt,
                       size_t *len,
                       sae_connid_t *connid) {
    return pt_network_connectx_with_caller(socket, endpoints, associd, flags, iov, iovcnt, len, connid,
                                           -1, __builtin_return_address(0));
}

extern int pt_orig_accept_nocancel(int, struct sockaddr *, socklen_t *)
    __asm__("_accept$NOCANCEL") __attribute__((weak_import));
extern ssize_t pt_orig_sendto_nocancel(int, const void *, size_t, int, const struct sockaddr *, socklen_t)
    __asm__("_sendto$NOCANCEL") __attribute__((weak_import));
extern ssize_t pt_orig_sendmsg_nocancel(int, const struct msghdr *, int)
    __asm__("_sendmsg$NOCANCEL") __attribute__((weak_import));
extern ssize_t pt_orig_recvfrom_nocancel(int, void *, size_t, int, struct sockaddr *, socklen_t *)
    __asm__("_recvfrom$NOCANCEL") __attribute__((weak_import));
extern ssize_t pt_orig_recvmsg_nocancel(int, struct msghdr *, int)
    __asm__("_recvmsg$NOCANCEL") __attribute__((weak_import));

static int pt_network_accept_impl(int socket,
                                  struct sockaddr * __restrict address,
                                  socklen_t * __restrict address_len,
                                  int raw_syscall_num,
                                  BOOL nocancel,
                                  const void *caller) {
    if (pt_hidden_fd_denied(socket, caller)) {
        return -1;
    }
    socklen_t caller_cap = (address_len != NULL) ? *address_len : 0;
    int ret;
    if (raw_syscall_num >= 0) {
        ret = (int)pt_orig_syscall(raw_syscall_num, (uintptr_t)socket, (uintptr_t)address, (uintptr_t)address_len, 0, 0, 0, 0, 0);
    } else if (nocancel && &pt_orig_accept_nocancel != NULL) {
        ret = pt_orig_accept_nocancel(socket, address, address_len);
    } else {
        ret = accept(socket, address, address_len);
    }
    if (ret >= 0) {
        pt_unix_copy_local_for_accept(socket, ret);
        if (address != NULL && address_len != NULL) {
            pt_virtualize_unix_sockaddr_out(ret, YES, address, address_len, caller_cap, caller);
        }
    }
    return ret;
}

static ssize_t pt_network_sendto_impl(int socket,
                                      const void *buffer,
                                      size_t length,
                                      int flags,
                                      const struct sockaddr *dest_addr,
                                      socklen_t dest_len,
                                      int raw_syscall_num,
                                      BOOL nocancel,
                                      const void *caller) {
    if (pt_hidden_fd_denied(socket, caller)) {
        return -1;
    }
    struct sockaddr_un mapped;
    socklen_t mapped_len = dest_len;
    pt_unix_fchdir_guard_t guard;
    int prep = pt_prepare_unix_sockaddr(dest_addr, dest_len, caller,
                                          &mapped, &mapped_len, &guard,
                                          NULL, 0, NULL, 0);
    if (prep < 0) {
        return -1;
    }
    const struct sockaddr *use_addr = (prep > 0) ? (const struct sockaddr *)&mapped : dest_addr;
    socklen_t use_len = (prep > 0) ? mapped_len : dest_len;
    ssize_t ret;
    if (raw_syscall_num >= 0) {
        ret = (ssize_t)pt_orig_syscall(raw_syscall_num, (uintptr_t)socket, (uintptr_t)buffer, (uintptr_t)length, (uintptr_t)flags, (uintptr_t)use_addr, (uintptr_t)use_len, 0, 0);
    } else if (nocancel && &pt_orig_sendto_nocancel != NULL) {
        ret = pt_orig_sendto_nocancel(socket, buffer, length, flags, use_addr, use_len);
    } else {
        ret = sendto(socket, buffer, length, flags, use_addr, use_len);
    }
    int saved_err = errno;
    pt_end_unix_fchdir(&guard);
    errno = saved_err;
    return ret;
}

static ssize_t pt_network_sendmsg_impl(int socket,
                                       const struct msghdr *message,
                                       int flags,
                                       int raw_syscall_num,
                                       BOOL nocancel,
                                       const void *caller) {
    BOOL is_sys = ps_is_effective_system_or_playtools_caller(caller);
    if (!is_sys && (pt_is_hidden_fd(socket) || pt_msghdr_contains_hidden_fd(message))) {
        errno = EBADF;
        return -1;
    }
    struct sockaddr_un mapped;
    socklen_t mapped_len = 0;
    pt_unix_fchdir_guard_t guard;
    pt_unix_guard_init(&guard);
    struct msghdr local_msg;
    const struct msghdr *use_msg = message;
    if (message != NULL && message->msg_name != NULL && message->msg_namelen > 0) {
        mapped_len = message->msg_namelen;
        int prep = pt_prepare_unix_sockaddr((const struct sockaddr *)message->msg_name,
                                            message->msg_namelen, caller,
                                            &mapped, &mapped_len, &guard, NULL, 0, NULL, 0);
        if (prep < 0) {
            return -1;
        }
        if (prep > 0) {
            local_msg = *message;
            local_msg.msg_name = &mapped;
            local_msg.msg_namelen = mapped_len;
            use_msg = &local_msg;
        }
    }
    ssize_t ret;
    if (raw_syscall_num >= 0) {
        ret = (ssize_t)pt_orig_syscall(raw_syscall_num, (uintptr_t)socket, (uintptr_t)use_msg, (uintptr_t)flags, 0, 0, 0, 0, 0);
    } else if (nocancel && &pt_orig_sendmsg_nocancel != NULL) {
        ret = pt_orig_sendmsg_nocancel(socket, use_msg, flags);
    } else {
        ret = sendmsg(socket, use_msg, flags);
    }
    int saved_err = errno;
    pt_end_unix_fchdir(&guard);
    errno = saved_err;
    return ret;
}

static ssize_t pt_network_recvfrom_impl(int socket,
                                        void * __restrict buffer,
                                        size_t length,
                                        int flags,
                                        struct sockaddr * __restrict address,
                                        socklen_t * __restrict address_len,
                                        int raw_syscall_num,
                                        BOOL nocancel,
                                        const void *caller) {
    if (pt_hidden_fd_denied(socket, caller)) {
        return -1;
    }
    socklen_t caller_cap = (address_len != NULL) ? *address_len : 0;
    ssize_t ret;
    if (raw_syscall_num >= 0) {
        ret = (ssize_t)pt_orig_syscall(raw_syscall_num,
                                       (uintptr_t)socket, (uintptr_t)buffer, (uintptr_t)length,
                                       (uintptr_t)flags, (uintptr_t)address, (uintptr_t)address_len, 0, 0);
    } else if (nocancel && &pt_orig_recvfrom_nocancel != NULL) {
        ret = pt_orig_recvfrom_nocancel(socket, buffer, length, flags, address, address_len);
    } else {
        ret = recvfrom(socket, buffer, length, flags, address, address_len);
    }
    if (ret >= 0 && address != NULL && address_len != NULL) {
        pt_virtualize_unix_sockaddr_out(socket, YES, address, address_len, caller_cap, caller);
    }
    return ret;
}

static ssize_t pt_network_recvmsg_impl(int socket,
                                       struct msghdr *message,
                                       int flags,
                                       int raw_syscall_num,
                                       BOOL nocancel,
                                       const void *caller) {
    if (pt_hidden_fd_denied(socket, caller)) {
        return -1;
    }
    socklen_t caller_cap = (message != NULL && message->msg_name != NULL) ? message->msg_namelen : 0;
    ssize_t ret;
    if (raw_syscall_num >= 0) {
        ret = (ssize_t)pt_orig_syscall(raw_syscall_num, (uintptr_t)socket, (uintptr_t)message, (uintptr_t)flags, 0, 0, 0, 0, 0);
    } else if (nocancel && &pt_orig_recvmsg_nocancel != NULL) {
        ret = pt_orig_recvmsg_nocancel(socket, message, flags);
    } else {
        ret = recvmsg(socket, message, flags);
    }
    if (ret >= 0 && message != NULL && message->msg_name != NULL && message->msg_namelen > 0) {
        pt_virtualize_unix_sockaddr_out(socket, YES,
                                        (struct sockaddr *)message->msg_name,
                                        &message->msg_namelen, caller_cap, caller);
    }
    return ret;
}

#define PT_NET_WRAPPER_TRIPLET(retType, name, protoParams, implCallArgs) \
    __attribute__((visibility("hidden"))) \
    retType pt_network_##name##_with_caller(protoParams, int raw_syscall_num, const void *caller) { \
        return pt_network_##name##_impl(implCallArgs, raw_syscall_num, NO, caller); \
    } \
    static retType pt_##name(protoParams) { \
        return pt_network_##name##_impl(implCallArgs, -1, NO, __builtin_return_address(0)); \
    } \
    static retType pt_##name##_nocancel(protoParams) { \
        return pt_network_##name##_impl(implCallArgs, -1, YES, __builtin_return_address(0)); \
    }

#define PT_ARGS(...) __VA_ARGS__
PT_NET_WRAPPER_TRIPLET(int, connect,
    PT_ARGS(int socket, const struct sockaddr *address, socklen_t address_len),
    PT_ARGS(socket, address, address_len))
PT_NET_WRAPPER_TRIPLET(int, accept,
    PT_ARGS(int socket, struct sockaddr * __restrict address, socklen_t * __restrict address_len),
    PT_ARGS(socket, address, address_len))
PT_NET_WRAPPER_TRIPLET(ssize_t, sendto,
    PT_ARGS(int socket, const void *buffer, size_t length, int flags, const struct sockaddr *dest_addr, socklen_t dest_len),
    PT_ARGS(socket, buffer, length, flags, dest_addr, dest_len))
PT_NET_WRAPPER_TRIPLET(ssize_t, sendmsg,
    PT_ARGS(int socket, const struct msghdr *message, int flags),
    PT_ARGS(socket, message, flags))
PT_NET_WRAPPER_TRIPLET(ssize_t, recvfrom,
    PT_ARGS(int socket, void * __restrict buffer, size_t length, int flags, struct sockaddr * __restrict address, socklen_t * __restrict address_len),
    PT_ARGS(socket, buffer, length, flags, address, address_len))
PT_NET_WRAPPER_TRIPLET(ssize_t, recvmsg,
    PT_ARGS(int socket, struct msghdr *message, int flags),
    PT_ARGS(socket, message, flags))
#undef PT_ARGS
#undef PT_NET_WRAPPER_TRIPLET

__attribute__((visibility("hidden")))
int pt_network_getsockname_with_caller(int socket,
                                       struct sockaddr * __restrict address,
                                       socklen_t * __restrict address_len,
                                       int raw_syscall_num,
                                       const void *caller) {
    if (address == NULL || address_len == NULL) {
        errno = EFAULT;
        return -1;
    }
    BOOL is_sys = ps_is_effective_system_or_playtools_caller(caller);
    if (!is_sys && pt_is_hidden_fd(socket)) {
        errno = EBADF;
        return -1;
    }
    BOOL cloak = pt_is_bypass_enabled() && !is_sys;
    socklen_t caller_cap = *address_len;
    int ret = (raw_syscall_num >= 0)
        ? (int)pt_orig_syscall(raw_syscall_num, (uintptr_t)socket, (uintptr_t)address, (uintptr_t)address_len, 0, 0, 0, 0, 0)
        : getsockname(socket, address, address_len);
    if (ret == 0) {
        socklen_t avail_len = (*address_len < caller_cap) ? *address_len : caller_cap;
        const socklen_t min_family_len = (socklen_t)(offsetof(struct sockaddr, sa_family) + sizeof(sa_family_t));
        if (cloak && avail_len >= min_family_len &&
            (address->sa_family == AF_INET || address->sa_family == AF_INET6)) {
            struct sockaddr_storage peer_ss;
            socklen_t peer_len = (socklen_t)sizeof(peer_ss);
            if (getpeername(socket, (struct sockaddr *)&peer_ss, &peer_len) == 0) {
                if (pt_sockaddr_is_hidden_loopback_peer((const struct sockaddr *)&peer_ss, peer_len)) {
                    if (caller_cap > 0) {
                        memset(address, 0, caller_cap);
                    }
                    errno = EBADF;
                    return -1;
                }
                if (ps_is_hidden_proxy_sockaddr((const struct sockaddr *)&peer_ss, peer_len)) {
                    // Proxied app socket: synthesize non-loopback local IP instead of failing with EBADF.
                    pt_rewrite_loopback_local_sockaddr_in_place(address, avail_len);
                    return 0;
                }
            }
        }
        pt_virtualize_unix_sockaddr_out(socket, NO, address, address_len, caller_cap, caller);
    }
    return ret;
}

static int pt_getsockname(int socket, struct sockaddr * __restrict address, socklen_t * __restrict address_len) {
    return pt_network_getsockname_with_caller(socket, address, address_len, -1, __builtin_return_address(0));
}

__attribute__((visibility("hidden")))
int pt_network_getpeername_with_caller(int socket,
                                       struct sockaddr * __restrict address,
                                       socklen_t * __restrict address_len,
                                       int raw_syscall_num,
                                       const void *caller) {
    if (address == NULL || address_len == NULL) {
        errno = EFAULT;
        return -1;
    }
    BOOL is_sys = ps_is_effective_system_or_playtools_caller(caller);
    if (!is_sys && pt_is_hidden_fd(socket)) {
        errno = EBADF;
        return -1;
    }
    BOOL cloak = pt_is_bypass_enabled() && !is_sys;
    socklen_t caller_cap = *address_len;
    int ret = (raw_syscall_num >= 0)
        ? (int)pt_orig_syscall(raw_syscall_num, (uintptr_t)socket, (uintptr_t)address, (uintptr_t)address_len, 0, 0, 0, 0, 0)
        : getpeername(socket, address, address_len);
    if (ret == 0) {
        socklen_t avail_len = (*address_len < caller_cap) ? *address_len : caller_cap;
        const socklen_t min_family_len = (socklen_t)(offsetof(struct sockaddr, sa_family) + sizeof(sa_family_t));
        if (cloak && avail_len >= min_family_len &&
            (address->sa_family == AF_INET || address->sa_family == AF_INET6)) {
            socklen_t out_len = avail_len;
            if (pt_sockaddr_is_hidden_loopback_peer(address, out_len)) {
                if (caller_cap > 0) {
                    memset(address, 0, caller_cap);
                }
                errno = EBADF;
                return -1;
            }
            struct sockaddr_storage mapped_ss;
            socklen_t mapped_len = 0;
            BOOL has_peer = pt_network_lookup_mitm_peer(socket, &mapped_ss, &mapped_len);
            if (!has_peer && ps_is_hidden_proxy_sockaddr(address, out_len)) {
                has_peer = pt_network_get_or_synth_mitm_peer(socket, address->sa_family, YES, &mapped_ss, &mapped_len);
            }
            if (has_peer && mapped_len > 0) {
                socklen_t copy_len = (caller_cap < mapped_len) ? caller_cap : mapped_len;
                if (copy_len > 0) {
                    memcpy(address, &mapped_ss, copy_len);
                }
                *address_len = mapped_len;
                return 0;
            }
        }
        pt_virtualize_unix_sockaddr_out(socket, YES, address, address_len, caller_cap, caller);
    }
    return ret;
}

static int pt_getpeername(int socket, struct sockaddr * __restrict address, socklen_t * __restrict address_len) {
    return pt_network_getpeername_with_caller(socket, address, address_len, -1, __builtin_return_address(0));
}

__attribute__((visibility("hidden")))
void pt_network_notify_fd_close(int fd) {
    pt_fd_table_forget_fd(&s_unix_sock_table_ctl, fd);
    pt_fd_table_forget_fd(&s_mitm_peer_table_ctl, fd);
}

extern int pt_orig_guarded_close_np(int fd, const void *guard)
    __asm__("_guarded_close_np") __attribute__((weak_import));
extern int pt_orig_dup3(int fd, int fd2, int flags)
    __asm__("_dup3") __attribute__((weak_import));

static int pt_close_common(int fd, int kind, const void *guard, const void *caller) {
    if (pt_hidden_fd_denied(fd, caller)) {
        return -1;
    }
    int ret;
    if (kind == 0) {
        ret = close(fd);
    } else if (kind == 1) {
        ret = pt_orig_close_nocancel(fd);
    } else {
        ret = (&pt_orig_guarded_close_np != NULL)
            ? pt_orig_guarded_close_np(fd, guard)
            : (int)pt_orig_syscall(442, (uintptr_t)fd, (uintptr_t)guard, 0, 0, 0, 0, 0, 0);
    }
    if (ret == 0) {
        pt_fs_notify_dir_fd_changed(fd);
        pt_network_notify_fd_close(fd);
    }
    return ret;
}

static int pt_close(int fd) {
    return pt_close_common(fd, 0, NULL, __builtin_return_address(0));
}

static int pt_close_nocancel(int fd) {
    return pt_close_common(fd, 1, NULL, __builtin_return_address(0));
}

static int pt_guarded_close_np(int fd, const void *guard) {
    return pt_close_common(fd, 2, guard, __builtin_return_address(0));
}

static int pt_dup_common(int fd, int fd2, int flags, int kind, const void *caller) {
    BOOL is_sys = ps_is_effective_system_or_playtools_caller(caller);
    if (!is_sys && (pt_is_hidden_fd(fd) || (kind != 0 && pt_is_hidden_fd(fd2)))) {
        errno = EBADF;
        return -1;
    }
    if (pt_is_bypass_enabled() && !is_sys && pt_fd_is_sensitive(fd, caller)) {
        errno = EBADF;
        return -1;
    }
    int ret;
    if (kind == 0) {
        ret = dup(fd);
    } else if (kind == 1) {
        ret = dup2(fd, fd2);
    } else {
        ret = (&pt_orig_dup3 != NULL)
            ? pt_orig_dup3(fd, fd2, flags)
            : (int)pt_orig_syscall(149, (uintptr_t)fd, (uintptr_t)fd2, (uintptr_t)flags, 0, 0, 0, 0, 0);
    }
    if (ret >= 0) {
        if (kind != 0 && fd2 >= 0 && fd2 != fd) {
            pt_fs_notify_dir_fd_changed(fd2);
            pt_network_notify_fd_close(fd2);
        }
        pt_network_notify_fd_dup(fd, ret);
    }
    return ret;
}

static int pt_dup(int fd) {
    return pt_dup_common(fd, -1, 0, 0, __builtin_return_address(0));
}

static int pt_dup2(int fd, int fd2) {
    return pt_dup_common(fd, fd2, 0, 1, __builtin_return_address(0));
}

static int pt_dup3(int fd, int fd2, int flags) {
    return pt_dup_common(fd, fd2, flags, 2, __builtin_return_address(0));
}

#define PT_IFADDRS_HEAD_MAP_CAP 64

typedef struct {
    struct ifaddrs *returned_head;
    struct ifaddrs *orig_head;
} pt_ifaddrs_head_entry_t;

static os_unfair_lock s_ifaddrs_lock = OS_UNFAIR_LOCK_INIT;
static pt_ifaddrs_head_entry_t s_ifaddrs_head_map[PT_IFADDRS_HEAD_MAP_CAP];

static uint64_t pt_net_monotonic_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC_RAW, &ts) == 0) {
        return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
    }
    return 0;
}

__attribute__((visibility("hidden")))
void pt_alias_sockaddr_dl_ifname(struct sockaddr_dl *sdl, size_t max_len, const char *primary) {
    if (sdl == NULL || primary == NULL || strcmp(primary, "en0") == 0 ||
        max_len < offsetof(struct sockaddr_dl, sdl_data)) {
        return;
    }
    size_t plen = strlen(primary);
    size_t avail = max_len - offsetof(struct sockaddr_dl, sdl_data);
    if (plen < 3U || (size_t)sdl->sdl_nlen != plen || plen > avail ||
        memcmp(sdl->sdl_data, primary, plen) != 0) {
        return;
    }
    if (plen > 3U) {
        size_t tail_len = (size_t)sdl->sdl_alen + (size_t)sdl->sdl_slen;
        if (plen + tail_len <= avail && tail_len > 0U) {
            memmove(sdl->sdl_data + 3U, sdl->sdl_data + plen, tail_len);
        }
    }
    memcpy(sdl->sdl_data, "en0", 3U);
    sdl->sdl_nlen = 3U;
}

__attribute__((visibility("hidden")))
void pt_mask_sockaddr_dl_mac(struct sockaddr_dl *sdl, size_t max_len) {
    if (sdl == NULL || max_len < offsetof(struct sockaddr_dl, sdl_data)) {
        return;
    }
    if (sdl->sdl_family != AF_LINK || sdl->sdl_alen != 6U) {
        return;
    }
    size_t sdl_limit = ((size_t)sdl->sdl_len > 0U && (size_t)sdl->sdl_len < max_len)
        ? (size_t)sdl->sdl_len
        : max_len;
    size_t mac_end = offsetof(struct sockaddr_dl, sdl_data) + (size_t)sdl->sdl_nlen + 6U;
    if (mac_end > sdl_limit) {
        return;
    }
    static const uint8_t kMaskedMac[6] = { 0x02U, 0x00U, 0x00U, 0x00U, 0x00U, 0x00U };
    memcpy(LLADDR(sdl), kMaskedMac, 6U);
}

static BOOL pt_is_en_digits_ifname(const char *name, unsigned int *out_num) {
    if (name == NULL || name[0] != 'e' || name[1] != 'n' || name[2] < '0' || name[2] > '9') {
        return NO;
    }
    unsigned int val = 0U;
    for (size_t i = 2U; name[i] != '\0'; i++) {
        if (name[i] < '0' || name[i] > '9' || i >= 6U) {
            return NO;
        }
        val = val * 10U + (unsigned int)(name[i] - '0');
    }
    if (out_num != NULL) {
        *out_num = val;
    }
    return YES;
}

static os_unfair_lock s_primary_en_lock = OS_UNFAIR_LOCK_INIT;
static char s_primary_en_cached[IFNAMSIZ] = "en0";
static uint64_t s_primary_en_ts_ns = 0ULL;
static BOOL s_primary_en_wired_only = NO;

static void pt_compute_primary_en_ifname_unlocked(char out_name[IFNAMSIZ], BOOL *out_wired_only) {
    int saved_errno = errno;
    char best_name[IFNAMSIZ] = "en0";
    unsigned int best_num = UINT_MAX;

    pt_enter_internal_scope();
    @try {
        struct ifaddrs *iflist = NULL;
        if (getifaddrs(&iflist) == 0 && iflist != NULL) {
            for (struct ifaddrs *cur = iflist; cur != NULL; cur = cur->ifa_next) {
                unsigned int idx = 0U;
                if (cur->ifa_name == NULL || !pt_is_en_digits_ifname(cur->ifa_name, &idx)) {
                    continue;
                }
                unsigned int needed = (unsigned int)(IFF_UP | IFF_RUNNING);
                if ((cur->ifa_flags & needed) != needed || cur->ifa_addr == NULL) {
                    continue;
                }
                BOOL routable = NO;
                if (cur->ifa_addr->sa_family == AF_INET) {
                    const struct sockaddr_in *sin = (const struct sockaddr_in *)cur->ifa_addr;
                    uint32_t ip = ntohl(sin->sin_addr.s_addr);
                    if (ip != 0U && (ip & 0xFFFF0000U) != 0xA9FE0000U) {
                        routable = YES;
                    }
                } else if (cur->ifa_addr->sa_family == AF_INET6) {
                    const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)cur->ifa_addr;
                    if (!pt_ipv6_is_unroutable(&sin6->sin6_addr, YES, NO)) {
                        routable = YES;
                    }
                }
                if (!routable) {
                    continue;
                }
                if (idx == 0U) {
                    strlcpy(best_name, "en0", sizeof(best_name));
                    break;
                }
                if (idx < best_num) {
                    best_num = idx;
                    strlcpy(best_name, cur->ifa_name, sizeof(best_name));
                }
            }
            freeifaddrs(iflist);
        }

        BOOL wired_only = NO;
#ifdef SIOCGIFFUNCTIONALTYPE
        int sockfd = socket(AF_INET, SOCK_DGRAM, 0);
        if (sockfd >= 0) {
            struct ifreq ifr;
            memset(&ifr, 0, sizeof(ifr));
            strlcpy(ifr.ifr_name, best_name, sizeof(ifr.ifr_name));
            if (ioctl(sockfd, SIOCGIFFUNCTIONALTYPE, &ifr) == 0 &&
                ifr.ifr_ifru.ifru_functional_type == IFRTYPE_FUNCTIONAL_WIRED) {
                wired_only = YES;
            }
            close(sockfd);
        }
#endif
        if (out_wired_only != NULL) {
            *out_wired_only = wired_only;
        }
    } @finally {
        pt_leave_internal_scope();
    }

    strlcpy(out_name, best_name, IFNAMSIZ);
    errno = saved_errno;
}

static void pt_get_primary_en_snapshot(char out_buf[IFNAMSIZ], BOOL *out_wired_only) {
    uint64_t now_ns = pt_net_monotonic_ns();
    os_unfair_lock_lock(&s_primary_en_lock);
    BOOL stale = (s_primary_en_ts_ns == 0ULL ||
                  (now_ns != 0ULL && now_ns >= s_primary_en_ts_ns &&
                   (now_ns - s_primary_en_ts_ns) >= 2000000000ULL));
    if (!stale) {
        if (out_buf != NULL) strlcpy(out_buf, s_primary_en_cached, IFNAMSIZ);
        if (out_wired_only != NULL) *out_wired_only = s_primary_en_wired_only;
        os_unfair_lock_unlock(&s_primary_en_lock);
        return;
    }
    os_unfair_lock_unlock(&s_primary_en_lock);

    char fresh_name[IFNAMSIZ] = "en0";
    BOOL fresh_wired = NO;
    pt_compute_primary_en_ifname_unlocked(fresh_name, &fresh_wired);

    os_unfair_lock_lock(&s_primary_en_lock);
    strlcpy(s_primary_en_cached, fresh_name, sizeof(s_primary_en_cached));
    s_primary_en_wired_only = fresh_wired;
    s_primary_en_ts_ns = (now_ns != 0ULL) ? now_ns : 1ULL;
    if (out_buf != NULL) strlcpy(out_buf, s_primary_en_cached, IFNAMSIZ);
    if (out_wired_only != NULL) *out_wired_only = s_primary_en_wired_only;
    os_unfair_lock_unlock(&s_primary_en_lock);
}

__attribute__((visibility("hidden")))
void pt_get_primary_en_ifname(char out_buf[IFNAMSIZ]) {
    if (out_buf == NULL) {
        return;
    }
    pt_get_primary_en_snapshot(out_buf, NULL);
}

__attribute__((visibility("hidden")))
BOOL pt_is_primary_en_ifname(const char *name) {
    if (name == NULL || name[0] == '\0') {
        return NO;
    }
    char primary[IFNAMSIZ];
    pt_get_primary_en_snapshot(primary, NULL);
    return (strcmp(name, primary) == 0);
}

__attribute__((visibility("hidden")))
BOOL pt_host_active_route_is_wired_only(void) {
    BOOL wiredOnly = NO;
    pt_get_primary_en_snapshot(NULL, &wiredOnly);
    return wiredOnly;
}

__attribute__((visibility("hidden")))
BOOL pt_is_hidden_network_ifname_with_primary(const char *name, const char *primary) {
    if (pt_is_hidden_network_ifname_prefix_cstr(name)) {
        return YES;
    }
    if (pt_is_en_digits_ifname(name, NULL)) {
        return (primary == NULL || strcmp(name, primary) != 0);
    }
    return NO;
}

__attribute__((visibility("hidden")))
BOOL pt_is_hidden_network_ifname(const char *name) {
    if (pt_is_hidden_network_ifname_prefix_cstr(name)) {
        return YES;
    }
    if (pt_is_en_digits_ifname(name, NULL)) {
        return !pt_is_primary_en_ifname(name);
    }
    return NO;
}

static BOOL pt_record_ifaddrs_head_remap(struct ifaddrs *returned_head, struct ifaddrs *orig_head) {
    BOOL stored = NO;
    os_unfair_lock_lock(&s_ifaddrs_lock);
    for (size_t i = 0; i < PT_IFADDRS_HEAD_MAP_CAP; i++) {
        if (s_ifaddrs_head_map[i].returned_head == NULL) {
            s_ifaddrs_head_map[i].returned_head = returned_head;
            s_ifaddrs_head_map[i].orig_head = orig_head;
            stored = YES;
            break;
        }
    }
    os_unfair_lock_unlock(&s_ifaddrs_lock);
    return stored;
}

static struct ifaddrs *pt_consume_ifaddrs_head_remap(struct ifaddrs *ifa) {
    struct ifaddrs *orig = ifa;
    os_unfair_lock_lock(&s_ifaddrs_lock);
    for (size_t i = 0; i < PT_IFADDRS_HEAD_MAP_CAP; i++) {
        if (s_ifaddrs_head_map[i].returned_head == ifa) {
            orig = s_ifaddrs_head_map[i].orig_head;
            s_ifaddrs_head_map[i].returned_head = NULL;
            s_ifaddrs_head_map[i].orig_head = NULL;
            break;
        }
    }
    os_unfair_lock_unlock(&s_ifaddrs_lock);
    return orig;
}

static int pt_getifaddrs(struct ifaddrs **ifap) {
    int ret = getifaddrs(ifap);
    if (ret != 0 || ifap == NULL || *ifap == NULL) {
        return ret;
    }
    if (!pt_is_bypass_enabled() ||
        pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return 0;
    }

    char primary[IFNAMSIZ];
    pt_get_primary_en_snapshot(primary, NULL);
    BOOL is_aliased = (strcmp(primary, "en0") != 0 && strncmp(primary, "en", 2) == 0);

    struct ifaddrs *orig_head = *ifap;
    struct ifaddrs *new_head = NULL;
    struct ifaddrs *tail = NULL;
    BOOL skipped_hidden = NO;
    for (struct ifaddrs *cur = orig_head; cur != NULL; cur = cur->ifa_next) {
        if (pt_is_hidden_network_ifname_with_primary(cur->ifa_name, primary)) {
            skipped_hidden = YES;
            continue;
        }
        if (is_aliased && cur->ifa_name != NULL && strcmp(cur->ifa_name, primary) == 0 &&
            strlen(cur->ifa_name) >= 3U) {
            cur->ifa_name[0] = 'e';
            cur->ifa_name[1] = 'n';
            cur->ifa_name[2] = '0';
            cur->ifa_name[3] = '\0';
        }
        if (cur->ifa_addr != NULL && cur->ifa_addr->sa_family == AF_LINK) {
            if (is_aliased) {
                pt_alias_sockaddr_dl_ifname((struct sockaddr_dl *)cur->ifa_addr, (size_t)cur->ifa_addr->sa_len, primary);
            }
            pt_mask_sockaddr_dl_mac((struct sockaddr_dl *)cur->ifa_addr, (size_t)cur->ifa_addr->sa_len);
        }
        if (new_head == NULL) {
            new_head = cur;
        } else {
            tail->ifa_next = cur;
        }
        tail = cur;
    }
    if (skipped_hidden) {
        pt_shield_hit(PT_SHIELD_IFADDRS_UTUN_CLOAK);
    }
    if (tail != NULL) {
        tail->ifa_next = NULL;
    }
    if (new_head == NULL) {
        freeifaddrs(orig_head);
        *ifap = NULL;
        return 0;
    }
    if (new_head != orig_head && !pt_record_ifaddrs_head_remap(new_head, orig_head)) {
        // Restore original chain rather than risking an untracked freeifaddrs pointer.
        struct ifaddrs *kept_tail = orig_head;
        for (struct ifaddrs *cur = orig_head->ifa_next; cur != NULL; cur = cur->ifa_next) {
            if (!pt_is_hidden_network_ifname(cur->ifa_name)) {
                kept_tail->ifa_next = cur;
                kept_tail = cur;
            }
        }
        kept_tail->ifa_next = NULL;
        *ifap = orig_head;
        return 0;
    }
    *ifap = new_head;
    return 0;
}

static void pt_freeifaddrs(struct ifaddrs *ifa) {
    if (ifa == NULL) {
        return;
    }
    freeifaddrs(pt_consume_ifaddrs_head_remap(ifa));
}

#define PT_IFNI_PTR_CAP 256

static os_unfair_lock s_ifni_lock = OS_UNFAIR_LOCK_INIT;
static struct if_nameindex *s_custom_ifni_ptrs[PT_IFNI_PTR_CAP];

static BOOL pt_record_custom_ifni(struct if_nameindex *ptr) {
    if (ptr == NULL) {
        return NO;
    }
    BOOL stored = NO;
    os_unfair_lock_lock(&s_ifni_lock);
    for (size_t i = 0; i < PT_IFNI_PTR_CAP; i++) {
        if (s_custom_ifni_ptrs[i] == NULL) {
            s_custom_ifni_ptrs[i] = ptr;
            stored = YES;
            break;
        }
    }
    os_unfair_lock_unlock(&s_ifni_lock);
    return stored;
}

static BOOL pt_take_custom_ifni(struct if_nameindex *ptr) {
    if (ptr == NULL) {
        return NO;
    }
    BOOL found = NO;
    os_unfair_lock_lock(&s_ifni_lock);
    for (size_t i = 0; i < PT_IFNI_PTR_CAP; i++) {
        if (s_custom_ifni_ptrs[i] == ptr) {
            s_custom_ifni_ptrs[i] = NULL;
            found = YES;
            break;
        }
    }
    os_unfair_lock_unlock(&s_ifni_lock);
    return found;
}

static struct if_nameindex *pt_if_nameindex(void) {
    struct if_nameindex *orig = if_nameindex();
    if (orig == NULL ||
        !pt_is_bypass_enabled() ||
        pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return orig;
    }

    char primary[IFNAMSIZ];
    pt_get_primary_en_snapshot(primary, NULL);
    BOOL is_aliased = (strcmp(primary, "en0") != 0 && strncmp(primary, "en", 2) == 0);

    size_t total = 0;
    for (size_t i = 0; orig[i].if_index != 0; i++) {
        total++;
    }
    uint8_t stack_keep[256];
    uint8_t *keep_flags = (total <= sizeof(stack_keep)) ? stack_keep : (uint8_t *)calloc(total, 1U);
    if (keep_flags == NULL) {
        return orig;
    }

    size_t kept = 0;
    size_t str_bytes = 0;
    BOOL any_aliased = NO;
    for (size_t i = 0; i < total; i++) {
        const char *name = orig[i].if_name;
        if (pt_is_hidden_network_ifname_with_primary(name, primary)) {
            keep_flags[i] = 0U;
            continue;
        }
        keep_flags[i] = 1U;
        kept++;
        if (is_aliased && name != NULL && strcmp(name, primary) == 0) {
            any_aliased = YES;
            str_bytes += 4U; // "en0"
        } else if (name != NULL) {
            str_bytes += strlen(name) + 1U;
        }
    }
    if (kept == total && !any_aliased) {
        if (keep_flags != stack_keep) free(keep_flags);
        return orig;
    }

    size_t arr_bytes = (kept + 1U) * sizeof(struct if_nameindex);
    uint8_t *block = (uint8_t *)calloc(1, arr_bytes + str_bytes);
    if (block == NULL) {
        if (keep_flags != stack_keep) free(keep_flags);
        return orig;
    }

    struct if_nameindex *filtered = (struct if_nameindex *)block;
    if (!pt_record_custom_ifni(filtered)) {
        free(block);
        if (keep_flags != stack_keep) free(keep_flags);
        return orig;
    }

    char *str_cur = (char *)(block + arr_bytes);
    char *str_end = (char *)(block + arr_bytes + str_bytes);
    size_t out_idx = 0;
    for (size_t i = 0; i < total && out_idx < kept; i++) {
        if (keep_flags[i] == 0U) {
            continue;
        }
        const char *raw_name = orig[i].if_name;
        const char *eff_name = (is_aliased && raw_name != NULL && strcmp(raw_name, primary) == 0)
            ? "en0"
            : raw_name;
        filtered[out_idx].if_index = orig[i].if_index;
        if (eff_name != NULL) {
            size_t len = strlen(eff_name) + 1U;
            if ((size_t)(str_end - str_cur) >= len) {
                memcpy(str_cur, eff_name, len);
                filtered[out_idx].if_name = str_cur;
                str_cur += len;
            }
        }
        out_idx++;
    }
    filtered[out_idx].if_index = 0;
    filtered[out_idx].if_name = NULL;
    if (keep_flags != stack_keep) {
        free(keep_flags);
    }

    if_freenameindex(orig);
    return filtered;
}

static void pt_if_freenameindex(struct if_nameindex *ptr) {
    if (ptr == NULL) {
        return;
    }
    if (pt_take_custom_ifni(ptr)) {
        free(ptr);
        return;
    }
    if_freenameindex(ptr);
}

static unsigned int pt_if_nametoindex(const char *ifname) {
    if (ifname != NULL &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        char primary[IFNAMSIZ];
        pt_get_primary_en_snapshot(primary, NULL);
        BOOL is_aliased = (strcmp(primary, "en0") != 0 && strncmp(primary, "en", 2) == 0);
        if (is_aliased && strcmp(ifname, "en0") == 0) {
            return if_nametoindex(primary);
        }
        if (pt_is_hidden_network_ifname_with_primary(ifname, primary) ||
            (is_aliased && strcmp(ifname, primary) == 0)) {
            errno = ENXIO;
            return 0;
        }
    }
    return if_nametoindex(ifname);
}

static char *pt_if_indextoname(unsigned int ifindex, char *ifname) {
    char *ret = if_indextoname(ifindex, ifname);
    if (ret != NULL &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        char primary[IFNAMSIZ];
        pt_get_primary_en_snapshot(primary, NULL);
        if (pt_is_hidden_network_ifname_with_primary(ret, primary)) {
            if (ifname != NULL) {
                ifname[0] = '\0';
            }
            errno = ENXIO;
            return NULL;
        }
        if (strcmp(primary, "en0") != 0 && strcmp(ret, primary) == 0) {
            strlcpy(ret, "en0", IFNAMSIZ);
        }
    }
    return ret;
}

static void pt_filter_ifconf_buffer(struct ifconf *ifc) {
    if (ifc == NULL || !pt_is_valid_user_pointer(ifc) ||
        ifc->ifc_buf == NULL || !pt_is_valid_user_pointer(ifc->ifc_buf) ||
        ifc->ifc_len <= 0) {
        return;
    }
    char primary[IFNAMSIZ];
    pt_get_primary_en_snapshot(primary, NULL);
    BOOL is_aliased = (strcmp(primary, "en0") != 0 && strncmp(primary, "en", 2) == 0);
    uint8_t *base = (uint8_t *)ifc->ifc_buf;
    size_t total = (size_t)ifc->ifc_len;
    size_t read_off = 0;
    size_t write_off = 0;
    const size_t min_entry = sizeof(struct ifreq);
    const size_t addr_off = offsetof(struct ifreq, ifr_addr);
    while (read_off + min_entry <= total) {
        const struct ifreq *ifr = (const struct ifreq *)(base + read_off);
        size_t sa_len = (size_t)ifr->ifr_addr.sa_len;
        size_t step = (addr_off + sa_len > min_entry) ? (addr_off + sa_len) : min_entry;
        if (step > total - read_off) {
            size_t rem = total - read_off;
            if (write_off != read_off) {
                memmove(base + write_off, base + read_off, rem);
            }
            write_off += rem;
            break;
        }
        char namebuf[IFNAMSIZ + 1];
        memcpy(namebuf, ifr->ifr_name, IFNAMSIZ);
        namebuf[IFNAMSIZ] = '\0';
        if (!pt_is_hidden_network_ifname_with_primary(namebuf, primary)) {
            if (write_off != read_off) {
                memmove(base + write_off, base + read_off, step);
            }
            struct ifreq *kept = (struct ifreq *)(base + write_off);
            if (is_aliased && strcmp(namebuf, primary) == 0) {
                memset(kept->ifr_name, 0, IFNAMSIZ);
                strlcpy(kept->ifr_name, "en0", IFNAMSIZ);
            }
            if (kept->ifr_addr.sa_family == AF_LINK) {
                if (is_aliased) {
                    pt_alias_sockaddr_dl_ifname((struct sockaddr_dl *)&kept->ifr_addr, step - addr_off, primary);
                }
                pt_mask_sockaddr_dl_mac((struct sockaddr_dl *)&kept->ifr_addr, step - addr_off);
            }
            write_off += step;
        }
        read_off += step;
    }
    ifc->ifc_len = (int)write_off;
}

static BOOL pt_is_ifreq_query_ioctl(unsigned long request) {
    static const unsigned long kIfreqIoctls[] = {
        SIOCGIFFLAGS, SIOCGIFADDR, SIOCGIFNETMASK, SIOCGIFBRDADDR, SIOCGIFDSTADDR, SIOCGIFMTU,
#ifdef SIOCGIFINDEX
        SIOCGIFINDEX,
#endif
#ifdef SIOCGIFTYPE
        SIOCGIFTYPE,
#endif
#ifdef SIOCGIFPHYS
        SIOCGIFPHYS,
#endif
#ifdef SIOCGIFMETRIC
        SIOCGIFMETRIC,
#endif
#ifdef SIOCGIFVLAN
        SIOCGIFVLAN,
#endif
#ifdef SIOCGIFBOND
        SIOCGIFBOND,
#endif
#ifdef SIOCGIFDESC
        SIOCGIFDESC,
#endif
#ifdef SIOCGIFWAKEFLAGS
        SIOCGIFWAKEFLAGS,
#endif
#ifdef SIOCGIFALIFETIME_IN6
        SIOCGIFALIFETIME_IN6,
#endif
#ifdef SIOCGIFFUNCTIONALTYPE
        SIOCGIFFUNCTIONALTYPE,
#endif
#ifdef SIOCGIFSTATUS
        SIOCGIFSTATUS,
#endif
#ifdef SIOCGIFALTMTU
        SIOCGIFALTMTU,
#endif
#ifdef SIOCGIFGENERIC
        SIOCGIFGENERIC,
#endif
#ifdef SIOCGIFMEDIA
        SIOCGIFMEDIA,
#endif
#ifdef SIOCGIFDEVMTU
        SIOCGIFDEVMTU,
#endif
#ifdef SIOCGIFCAP
        SIOCGIFCAP,
#endif
#ifdef SIOCGIFEFLAGS
        SIOCGIFEFLAGS,
#endif
#ifdef SIOCGIFXFLAGS
        SIOCGIFXFLAGS,
#endif
#ifdef SIOCGIFXMEDIA
        SIOCGIFXMEDIA,
#endif
#ifdef SIOCGIFAFLAG_IN6
        SIOCGIFAFLAG_IN6,
#endif
#ifdef SIOCGIFSTAT_IN6
        SIOCGIFSTAT_IN6,
#endif
    };
    for (size_t i = 0; i < sizeof(kIfreqIoctls) / sizeof(kIfreqIoctls[0]); i++) {
        if (kIfreqIoctls[i] == request) {
            return YES;
        }
    }
    return NO;
}

__attribute__((visibility("hidden")))
int pt_network_ioctl_with_caller(int fd, unsigned long request, uintptr_t arg, const void *caller) {
    BOOL is_sys = ps_is_effective_system_or_playtools_caller(caller);
    if (!is_sys && pt_is_hidden_fd(fd)) {
        errno = EBADF;
        return -1;
    }
    BOOL has_arg = ((request & (IOC_IN | IOC_OUT)) != 0);
    BOOL filter = (pt_is_bypass_enabled() && !is_sys);
    char primary[IFNAMSIZ];
    BOOL is_aliased = NO;
    BOOL rewrote_en0_to_primary = NO;
    if (filter && has_arg && arg != 0 && pt_is_valid_user_pointer((const void *)arg) &&
        pt_is_ifreq_query_ioctl(request)) {
        pt_get_primary_en_snapshot(primary, NULL);
        is_aliased = (strcmp(primary, "en0") != 0 && strncmp(primary, "en", 2) == 0);
        struct ifreq *ifr = (struct ifreq *)arg;
        char namebuf[IFNAMSIZ + 1];
        memcpy(namebuf, ifr->ifr_name, IFNAMSIZ);
        namebuf[IFNAMSIZ] = '\0';
        if (is_aliased && strcmp(namebuf, "en0") == 0) {
            memset(ifr->ifr_name, 0, IFNAMSIZ);
            strlcpy(ifr->ifr_name, primary, IFNAMSIZ);
            rewrote_en0_to_primary = YES;
        } else if (pt_is_hidden_network_ifname_with_primary(namebuf, primary) ||
                   (is_aliased && strcmp(namebuf, primary) == 0)) {
            errno = ENXIO;
            return -1;
        }
    }
    int ret = has_arg ? ioctl(fd, request, (void *)arg) : ioctl(fd, request);
    int saved_errno = errno;
    if (rewrote_en0_to_primary && arg != 0 && pt_is_valid_user_pointer((const void *)arg)) {
        struct ifreq *ifr = (struct ifreq *)arg;
        memset(ifr->ifr_name, 0, IFNAMSIZ);
        strlcpy(ifr->ifr_name, "en0", IFNAMSIZ);
    }
    if (ret == 0 && filter && arg != 0 && pt_is_valid_user_pointer((const void *)arg)) {
        if (request == SIOCGIFCONF) {
            pt_filter_ifconf_buffer((struct ifconf *)arg);
        }
#ifdef SIOCGIFFUNCTIONALTYPE
        else if (request == SIOCGIFFUNCTIONALTYPE) {
            struct ifreq *wifr = (struct ifreq *)arg;
            char namebuf[IFNAMSIZ + 1];
            memcpy(namebuf, wifr->ifr_name, IFNAMSIZ);
            namebuf[IFNAMSIZ] = '\0';
            if ((strcmp(namebuf, "en0") == 0 || pt_is_primary_en_ifname(namebuf)) &&
                wifr->ifr_ifru.ifru_functional_type == IFRTYPE_FUNCTIONAL_WIRED) {
                wifr->ifr_ifru.ifru_functional_type = IFRTYPE_FUNCTIONAL_WIFI_INFRA;
            }
        }
#endif
#if defined(SIOCGIFMEDIA) || defined(SIOCGIFXMEDIA)
        else if (
#ifdef SIOCGIFMEDIA
            request == SIOCGIFMEDIA
#endif
#if defined(SIOCGIFMEDIA) && defined(SIOCGIFXMEDIA)
            ||
#endif
#ifdef SIOCGIFXMEDIA
            request == SIOCGIFXMEDIA
#endif
        ) {
            struct ifmediareq *ifmr = (struct ifmediareq *)arg;
            char namebuf[IFNAMSIZ + 1];
            memcpy(namebuf, ifmr->ifm_name, IFNAMSIZ);
            namebuf[IFNAMSIZ] = '\0';
            if ((strcmp(namebuf, "en0") == 0 || pt_is_primary_en_ifname(namebuf)) &&
                (IFM_TYPE(ifmr->ifm_active) != IFM_IEEE80211 || IFM_TYPE(ifmr->ifm_current) != IFM_IEEE80211)) {
                int wifiMedia = IFM_IEEE80211 | IFM_AUTO;
                if (IFM_TYPE(ifmr->ifm_current) != IFM_IEEE80211) {
                    ifmr->ifm_current = wifiMedia;
                }
                if (IFM_TYPE(ifmr->ifm_active) != IFM_IEEE80211) {
                    ifmr->ifm_active = wifiMedia;
                }
                ifmr->ifm_status = IFM_AVALID | (ifmr->ifm_status & IFM_ACTIVE);
                if (ifmr->ifm_ulist != NULL && ifmr->ifm_count > 0 &&
                    pt_is_valid_user_pointer((const void *)ifmr->ifm_ulist)) {
                    int n = (ifmr->ifm_count < 256) ? ifmr->ifm_count : 256;
                    for (int i = 0; i < n; i++) {
                        if (IFM_TYPE(ifmr->ifm_ulist[i]) == IFM_ETHER) {
                            ifmr->ifm_ulist[i] = wifiMedia;
                        }
                    }
                }
            }
        }
#endif
    }
    errno = saved_errno;
    return ret;
}

static int pt_ioctl(int fd, unsigned long request, ...) {
    uintptr_t arg = 0;
    if ((request & (IOC_IN | IOC_OUT)) != 0) {
        va_list ap;
        va_start(ap, request);
        arg = va_arg(ap, uintptr_t);
        va_end(ap);
    }
    return pt_network_ioctl_with_caller(fd, request, arg, __builtin_return_address(0));
}

static const char *pt_net_get_real_host_short_name(void) {
    static char s_host_short[256];
    static dispatch_once_t s_once;
    dispatch_once(&s_once, ^{
        char raw[256] = {0};
        if (gethostname(raw, sizeof(raw) - 1U) == 0 && raw[0] != '\0') {
            raw[sizeof(raw) - 1U] = '\0';
            char *dot = strchr(raw, '.');
            if (dot != NULL) {
                *dot = '\0';
            }
            strlcpy(s_host_short, raw, sizeof(s_host_short));
        }
    });
    return s_host_short;
}

static BOOL pt_net_is_desktop_or_host_rdns_name(const char *host) {
    if (host == NULL || host[0] == '\0') {
        return NO;
    }
    if (strcasecmp(host, "localhost") == 0) {
        return NO;
    }
    const char *real_short = pt_net_get_real_host_short_name();
    if (real_short != NULL && real_short[0] != '\0') {
        size_t rlen = strlen(real_short);
        if (strncasecmp(host, real_short, rlen) == 0 &&
            (host[rlen] == '\0' || host[rlen] == '.')) {
            return YES;
        }
    }
    static const char *const kDesktopNeedles[] = {
        "macbook", "mac-mini", "macmini", "mac-studio", "macstudio",
        "mac-pro", "macpro", "imac", "macos", "playcover", "macover",
    };
    for (size_t i = 0; i < sizeof(kDesktopNeedles) / sizeof(kDesktopNeedles[0]); i++) {
        if (strcasestr(host, kDesktopNeedles[i]) != NULL) {
            return YES;
        }
    }
    return NO;
}

static BOOL pt_net_sockaddr_is_loopback(const struct sockaddr *sa) {
    if (sa == NULL) {
        return NO;
    }
    if (sa->sa_family == AF_INET) {
        return pt_ipv4_be_is_loopback(((const struct sockaddr_in *)sa)->sin_addr.s_addr);
    }
    if (sa->sa_family == AF_INET6) {
        return pt_ipv6_is_loopback(&((const struct sockaddr_in6 *)sa)->sin6_addr, NO);
    }
    return NO;
}

static const char *pt_net_spoofed_rdns_replacement(const char *orig_host, BOOL is_loopback) {
    if (is_loopback) {
        return "localhost";
    }
    BOOL is_local = NO;
    if (orig_host != NULL) {
        size_t len = strlen(orig_host);
        if (len >= 6U && strcasecmp(orig_host + len - 6U, ".local") == 0) {
            is_local = YES;
        } else if (len >= 7U && strcasecmp(orig_host + len - 7U, ".local.") == 0) {
            is_local = YES;
        }
    }
    BOOL is_ipad = pt_get_spoofed_device_is_ipad();
    if (is_local) {
        return is_ipad ? "iPad.local" : "iPhone.local";
    }
    return is_ipad ? "iPad" : "iPhone";
}

static int pt_getnameinfo(const struct sockaddr *sa,
                          socklen_t salen,
                          char *host,
                          socklen_t hostlen,
                          char *serv,
                          socklen_t servlen,
                          int flags) {
    int ret = getnameinfo(sa, salen, host, hostlen, serv, servlen, flags);
    if (ret == 0 && host != NULL && hostlen > 0 &&
        (flags & NI_NUMERICHOST) == 0 &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        host[hostlen - 1U] = '\0';
        if (pt_net_is_desktop_or_host_rdns_name(host)) {
            const char *repl = pt_net_spoofed_rdns_replacement(host, pt_net_sockaddr_is_loopback(sa));
            strlcpy(host, repl, (size_t)hostlen);
        }
    }
    return ret;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static struct hostent *pt_gethostbyaddr(const void *addr, socklen_t len, int type) {
    struct hostent *he = gethostbyaddr(addr, len, type);
    if (he == NULL ||
        !pt_is_bypass_enabled() ||
        pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return he;
    }
    BOOL needs_sanitize = pt_net_is_desktop_or_host_rdns_name(he->h_name);
    if (!needs_sanitize && he->h_aliases != NULL) {
        for (char **a = he->h_aliases; *a != NULL; a++) {
            if (pt_net_is_desktop_or_host_rdns_name(*a)) {
                needs_sanitize = YES;
                break;
            }
        }
    }
    if (!needs_sanitize) {
        return he;
    }
    BOOL is_loopback = NO;
    if (addr != NULL) {
        if (type == AF_INET && len >= (socklen_t)sizeof(struct in_addr)) {
            struct in_addr in4;
            memcpy(&in4, addr, sizeof(in4));
            is_loopback = pt_ipv4_be_is_loopback(in4.s_addr);
        } else if (type == AF_INET6 && len >= (socklen_t)sizeof(struct in6_addr)) {
            struct in6_addr in6;
            memcpy(&in6, addr, sizeof(in6));
            is_loopback = pt_ipv6_is_loopback(&in6, NO);
        }
    }
    static _Thread_local struct hostent s_tls_he;
    static _Thread_local char s_tls_name[64];
    static _Thread_local char *s_tls_aliases[1];
    static _Thread_local char *s_tls_addr_list[2];
    static _Thread_local uint8_t s_tls_addr_buf[16];
    const char *repl = pt_net_spoofed_rdns_replacement(he->h_name, is_loopback);
    strlcpy(s_tls_name, repl, sizeof(s_tls_name));
    s_tls_aliases[0] = NULL;
    s_tls_he.h_name = s_tls_name;
    s_tls_he.h_aliases = s_tls_aliases;
    s_tls_he.h_addrtype = he->h_addrtype;
    s_tls_he.h_length = he->h_length;
    if (he->h_addr_list != NULL && he->h_addr_list[0] != NULL &&
        he->h_length > 0 && (size_t)he->h_length <= sizeof(s_tls_addr_buf)) {
        memcpy(s_tls_addr_buf, he->h_addr_list[0], (size_t)he->h_length);
        s_tls_addr_list[0] = (char *)s_tls_addr_buf;
        s_tls_addr_list[1] = NULL;
        s_tls_he.h_addr_list = s_tls_addr_list;
    } else {
        s_tls_addr_list[0] = NULL;
        s_tls_he.h_addr_list = s_tls_addr_list;
    }
    return &s_tls_he;
}
#pragma clang diagnostic pop

PT_INTERPOSE(pt_getaddrinfo, getaddrinfo)
PT_INTERPOSE(pt_getnameinfo, getnameinfo)
PT_INTERPOSE(pt_gethostbyaddr, gethostbyaddr)
PT_INTERPOSE(pt_ioctl, ioctl)
PT_INTERPOSE(pt_gethostbyname, gethostbyname)
PT_INTERPOSE(pt_gethostbyname2, gethostbyname2)
PT_INTERPOSE(pt_DNSServiceGetAddrInfo, DNSServiceGetAddrInfo)
PT_INTERPOSE(pt_CFHostCreateWithName, CFHostCreateWithName)
PT_INTERPOSE(pt_CFStreamCreatePairWithSocketToHost, CFStreamCreatePairWithSocketToHost)
PT_INTERPOSE(pt_nw_endpoint_create_host, nw_endpoint_create_host)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static Boolean pt_SCNetworkReachabilityGetFlags(SCNetworkReachabilityRef target,
                                                SCNetworkReachabilityFlags *flags) {
    Boolean ok = SCNetworkReachabilityGetFlags(target, flags);
    if (ok && flags != NULL &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        *flags &= ~(SCNetworkReachabilityFlags)kSCNetworkReachabilityFlagsIsWWAN;
    }
    return ok;
}
PT_INTERPOSE(pt_SCNetworkReachabilityCreateWithName, SCNetworkReachabilityCreateWithName)
PT_INTERPOSE(pt_SCNetworkReachabilityGetFlags, SCNetworkReachabilityGetFlags)
#pragma clang diagnostic pop
PT_INTERPOSE(pt_bind, bind)
PT_INTERPOSE(pt_connect, connect)
PT_INTERPOSE_WEAK_NAMED(pt_connect_nocancel, pt_orig_connect_nocancel, "connect$NOCANCEL")
PT_INTERPOSE(pt_connectx, connectx)
PT_INTERPOSE(pt_accept, accept)
PT_INTERPOSE_WEAK_NAMED(pt_accept_nocancel, pt_orig_accept_nocancel, "accept$NOCANCEL")
PT_INTERPOSE(pt_sendto, sendto)
PT_INTERPOSE_WEAK_NAMED(pt_sendto_nocancel, pt_orig_sendto_nocancel, "sendto$NOCANCEL")
PT_INTERPOSE(pt_sendmsg, sendmsg)
PT_INTERPOSE_WEAK_NAMED(pt_sendmsg_nocancel, pt_orig_sendmsg_nocancel, "sendmsg$NOCANCEL")
PT_INTERPOSE(pt_recvfrom, recvfrom)
PT_INTERPOSE_WEAK_NAMED(pt_recvfrom_nocancel, pt_orig_recvfrom_nocancel, "recvfrom$NOCANCEL")
PT_INTERPOSE(pt_recvmsg, recvmsg)
PT_INTERPOSE_WEAK_NAMED(pt_recvmsg_nocancel, pt_orig_recvmsg_nocancel, "recvmsg$NOCANCEL")
PT_INTERPOSE(pt_getsockname, getsockname)
PT_INTERPOSE(pt_getpeername, getpeername)
PT_INTERPOSE(pt_close, close)
PT_INTERPOSE_NAMED(pt_close_nocancel, pt_orig_close_nocancel, "close$NOCANCEL")
PT_INTERPOSE_WEAK_NAMED(pt_guarded_close_np, pt_orig_guarded_close_np, "guarded_close_np")
PT_INTERPOSE(pt_dup, dup)
PT_INTERPOSE(pt_dup2, dup2)
PT_INTERPOSE_WEAK_NAMED(pt_dup3, pt_orig_dup3, "dup3")
PT_INTERPOSE(pt_getifaddrs, getifaddrs)
PT_INTERPOSE(pt_freeifaddrs, freeifaddrs)
PT_INTERPOSE(pt_if_nameindex, if_nameindex)
PT_INTERPOSE(pt_if_freenameindex, if_freenameindex)
PT_INTERPOSE(pt_if_nametoindex, if_nametoindex)
PT_INTERPOSE(pt_if_indextoname, if_indextoname)
