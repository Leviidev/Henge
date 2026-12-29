/* The guest's network: user-mode NAT through libslirp (as QEMU's -netdev user),
   so it needs no root and no entitlement. 10.0.2.0/24: the host is 10.0.2.2,
   DNS 10.0.2.3, the guest gets 10.0.2.15 by DHCP. DNS over UDP is answered through the
   host's own resolver (dns_proxy.c), not libslirp's choice of name server.

   libslirp is not thread-safe, so it lives on one thread with its sockets and
   timers. Frames the guest sends are queued to it (and the thread woken through
   a pipe); frames for the guest are queued the other way and handed to the
   virtio-net device on the CPU thread (hv_net_poll), which may only take them
   when the guest has posted receive buffers. */
#include "net_slirp.h"
#include "dns_proxy.h"
#include "share.h"

#include <arpa/inet.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <libslirp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#if !SLIRP_CHECK_VERSION(4, 9, 5)
#error "libslirp 4.9.5 or later is needed: brew upgrade libslirp, or ios/scripts/fetch_deps.sh for iOS"
#endif

#define QUEUE 512
#define MAX_FRAME 65550
#define MAX_TIMERS 64
#define MAX_POLL 1024

#define INLINE_FRAME 2048

typedef struct Frame {
    uint32_t len;
    uint8_t *data;
    uint8_t inline_buf[INLINE_FRAME];
} Frame;

typedef struct Queue {
    Frame f[QUEUE];
    uint32_t head, tail;
    _Atomic uint32_t pending;
    pthread_mutex_t mu;
} Queue;

typedef struct Timer {
    int used;
    SlirpTimerId id;
    void *cb_opaque;
    int64_t expire_ms; /* -1: not armed */
} Timer;

static Slirp *slirp;
static HvVirtioNet *net;
static HvMachine *machine;
static Queue to_guest, to_host;
static int wake_pipe[2] = {-1, -1};
static _Atomic int pipe_armed;
static int in_slirp_poll, rx_need_wake;
static pthread_t network_thread;
static int thread_started, queues_initialized;
static _Atomic int stopping;
static Timer timers[MAX_TIMERS];
static struct pollfd pfds[MAX_POLL];
static int npfd;
uint64_t hv_net_tx_frames, hv_net_rx_frames;

static char share_socket[256];

void hv_net_set_share_socket(const char *path) {
    snprintf(share_socket, sizeof share_socket, "%s", path ? path : "");
}

static void wake_net_thread(void) {
    if (atomic_exchange_explicit(&pipe_armed, 1, memory_order_seq_cst) == 0) {
        char c = 0;
        (void)!write(wake_pipe[1], &c, 1);
    }
}

static int push(Queue *q, const uint8_t *data, uint32_t len) {
    pthread_mutex_lock(&q->mu);
    int ok = q->tail - q->head < QUEUE;
    if (ok) {
        Frame *f = &q->f[q->tail % QUEUE];
        if (len <= INLINE_FRAME) f->data = f->inline_buf;
        else {
            f->data = malloc(len);
            if (!f->data) {
                pthread_mutex_unlock(&q->mu);
                return 0;
            }
        }
        memcpy(f->data, data, len);
        f->len = len;
        q->tail++;
        atomic_store_explicit(&q->pending, q->tail - q->head, memory_order_seq_cst);
    }
    pthread_mutex_unlock(&q->mu);
    return ok;
}

/* HV_NET_LOG: one line per frame (ethertype, IP protocol, ports). */
static void log_frame(const char *dir, const uint8_t *p, uint32_t len) {
    static int on = -1;
    if (on < 0) on = getenv("HV_NET_LOG") != NULL;
    if (!on || len < 14) return;
    unsigned et = p[12] << 8 | p[13];
    if (et == 0x0800 && len >= 34) {
        unsigned ihl = (p[14] & 15) * 4, proto = p[23];
        unsigned sp = 0, dp = 0;
        if ((proto == 6 || proto == 17) && len >= 14 + ihl + 4) {
            sp = p[14 + ihl] << 8 | p[15 + ihl];
            dp = p[16 + ihl] << 8 | p[17 + ihl];
        }
        fprintf(stderr, "net %s ipv4 %u.%u.%u.%u:%u -> %u.%u.%u.%u:%u proto %u len %u\n", dir, p[26], p[27], p[28],
                p[29], sp, p[30], p[31], p[32], p[33], dp, proto, len);
    } else {
        fprintf(stderr, "net %s ethertype %#06x len %u\n", dir, et, len);
    }
}

static int64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* ---- slirp callbacks (all on the network thread) ---- */

static slirp_ssize_t send_packet(const void *buf, size_t len, void *opaque) {
    (void)opaque;
    if (len > MAX_FRAME) return (slirp_ssize_t)len;
    log_frame("rx", buf, (uint32_t)len);
    if (push(&to_guest, buf, (uint32_t)len)) {
        if (in_slirp_poll) rx_need_wake = 1;
        else hv_machine_wake(machine);
    }
    return (slirp_ssize_t)len;
}

static void guest_error(const char *msg, void *opaque) {
    (void)opaque;
    fprintf(stderr, "hengevm: net: %s\n", msg);
}

static int64_t clock_get_ns(void *opaque) {
    (void)opaque;
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}

static void *timer_new_opaque(SlirpTimerId id, void *cb_opaque, void *opaque) {
    (void)opaque;
    for (int i = 0; i < MAX_TIMERS; i++)
        if (!timers[i].used) {
            timers[i] = (Timer){1, id, cb_opaque, -1};
            return &timers[i];
        }
    return NULL;
}

static void timer_free(void *timer, void *opaque) {
    (void)opaque;
    if (timer) ((Timer *)timer)->used = 0;
}

static void timer_mod(void *timer, int64_t expire_ms, void *opaque) {
    (void)opaque;
    if (timer) ((Timer *)timer)->expire_ms = expire_ms;
}

static void register_poll_socket(slirp_os_socket fd, void *opaque) {
    (void)opaque;
    int buf = 1 << 20;
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf, sizeof(buf));
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, sizeof(buf));
}

static void unregister_poll_socket(slirp_os_socket fd, void *opaque) {
    (void)fd, (void)opaque;
}

static void notify(void *opaque) {
    (void)opaque;
    wake_net_thread();
}

static int add_poll(slirp_os_socket fd, int events, void *opaque) {
    (void)opaque;
    if (npfd == MAX_POLL) return -1;
    short ev = 0;
    if (events & SLIRP_POLL_IN) ev |= POLLIN;
    if (events & SLIRP_POLL_OUT) ev |= POLLOUT;
    if (events & SLIRP_POLL_PRI) ev |= POLLPRI;
    pfds[npfd] = (struct pollfd){fd, ev, 0};
    return npfd++;
}

static int get_revents(int idx, void *opaque) {
    (void)opaque;
    short r = pfds[idx].revents;
    int ev = 0;
    if (r & POLLIN) ev |= SLIRP_POLL_IN;
    if (r & POLLOUT) ev |= SLIRP_POLL_OUT;
    if (r & POLLPRI) ev |= SLIRP_POLL_PRI;
    if (r & POLLERR) ev |= SLIRP_POLL_ERR;
    if (r & POLLHUP) ev |= SLIRP_POLL_HUP;
    return ev;
}

static const SlirpCb callbacks = {
    .send_packet = send_packet,
    .guest_error = guest_error,
    .clock_get_ns = clock_get_ns,
    .timer_free = timer_free,
    .timer_mod = timer_mod,
    .notify = notify,
    .timer_new_opaque = timer_new_opaque,
    .register_poll_socket = register_poll_socket,
    .unregister_poll_socket = unregister_poll_socket,
};

/* ---- the network thread ---- */

static void *net_thread(void *unused) {
    (void)unused;
#ifdef __APPLE__
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, -10);
#endif
    while (!atomic_load(&stopping)) {
        uint32_t timeout = 1000;
        int64_t now = now_ms();
        for (int i = 0; i < MAX_TIMERS; i++)
            if (timers[i].used && timers[i].expire_ms >= 0) {
                int64_t left = timers[i].expire_ms - now;
                if (left < 0) left = 0;
                if ((uint64_t)left < timeout) timeout = (uint32_t)left;
            }
        npfd = 0;
        pfds[npfd++] = (struct pollfd){wake_pipe[0], POLLIN, 0};
        slirp_pollfds_fill_socket(slirp, &timeout, add_poll, NULL);
        int r = poll(pfds, (nfds_t)npfd, (int)timeout);
        if (pfds[0].revents & POLLIN) {
            char buf[64];
            while (read(wake_pipe[0], buf, sizeof buf) > 0) {}
            atomic_store_explicit(&pipe_armed, 0, memory_order_seq_cst);
        }
        in_slirp_poll = 1;
        rx_need_wake = 0;
        slirp_pollfds_poll(slirp, r < 0, get_revents, NULL);
        now = now_ms();
        for (int i = 0; i < MAX_TIMERS; i++)
            if (timers[i].used && timers[i].expire_ms >= 0 && timers[i].expire_ms <= now) {
                timers[i].expire_ms = -1;
                slirp_handle_timer(slirp, timers[i].id, timers[i].cb_opaque);
            }
        in_slirp_poll = 0;
        if (rx_need_wake) {
            rx_need_wake = 0;
            hv_machine_wake(machine);
        }
        /* What the guest sent since (re-checked after clearing pipe_armed so no wake is missed). */
        if (atomic_load_explicit(&to_host.pending, memory_order_seq_cst)) {
            enum { TX_BATCH = 32 };
            in_slirp_poll = 1;
            rx_need_wake = 0;
            for (;;) {
                if (!atomic_load_explicit(&to_host.pending, memory_order_seq_cst)) break;
                uint8_t stack_bufs[TX_BATCH][INLINE_FRAME];
                uint8_t *heap_bufs[TX_BATCH];
                const uint8_t *srcs[TX_BATCH];
                uint32_t flens[TX_BATCH];
                int n = 0;
                pthread_mutex_lock(&to_host.mu);
                while (to_host.head != to_host.tail && n < TX_BATCH) {
                    Frame *f = &to_host.f[to_host.head++ % QUEUE];
                    flens[n] = f->len;
                    if (f->data == f->inline_buf) {
                        memcpy(stack_bufs[n], f->inline_buf, f->len);
                        srcs[n] = stack_bufs[n];
                        heap_bufs[n] = NULL;
                    } else {
                        heap_bufs[n] = f->data;
                        srcs[n] = heap_bufs[n];
                    }
                    f->data = NULL;
                    n++;
                }
                atomic_store_explicit(&to_host.pending, to_host.tail - to_host.head, memory_order_seq_cst);
                pthread_mutex_unlock(&to_host.mu);
                if (!n) break;
                for (int i = 0; i < n; i++) {
                    slirp_input(slirp, srcs[i], (int)flens[i]);
                    free(heap_bufs[i]);
                }
            }
            in_slirp_poll = 0;
            if (rx_need_wake) {
                rx_need_wake = 0;
                hv_machine_wake(machine);
            }
        }
    }
    return NULL;
}

/* A DNS lookup's thread (dns_proxy.c): its answer for the guest, or the query back for libslirp. */
static void dns_send(const uint8_t *frame, uint32_t len, int guest) {
    if (guest) {
        log_frame("rx dns", frame, len);
        if (push(&to_guest, frame, len)) hv_machine_wake(machine);
    } else if (push(&to_host, frame, len)) {
        wake_net_thread();
    }
}

/* An IPv4 frame to 127.0.0.0/8 or 0.0.0.0/8: neither belongs on a wire, and older versions of libslirp (the iOS
   build's) would connect it to the host itself. */
static int to_this_host(const uint8_t *p, uint32_t len) {
    return len >= 14 + 20 && p[12] == 0x08 && p[13] == 0x00 && (p[30] == 127 || p[30] == 0);
}

/* CPU thread: the guest sent a frame. */
static void transmit(void *opaque, const uint8_t *frame, uint32_t len) {
    (void)opaque;
    hv_net_tx_frames++;
    log_frame("tx", frame, len);
    if (to_this_host(frame, len)) return;
    if (hv_dns_proxy_take(frame, len, dns_send)) return;
    if (push(&to_host, frame, len)) wake_net_thread();
}

/* CPU thread: enqueue a burst of guest TX frames under one lock and wake net_thread once. */
static void transmit_batch(void *opaque, const uint8_t *const *frames, const uint32_t *lens, int count) {
    (void)opaque;
    int queued = 0;
    int idx[32];
    int nq = 0;
    for (int i = 0; i < count; i++) {
        const uint8_t *frame = frames[i];
        uint32_t len = lens[i];
        hv_net_tx_frames++;
        log_frame("tx", frame, len);
        if (to_this_host(frame, len)) continue;
        if (hv_dns_proxy_take(frame, len, dns_send)) continue;
        if (nq < 32) idx[nq++] = i;
        else if (push(&to_host, frame, len)) queued = 1;
    }
    if (nq > 0) {
        pthread_mutex_lock(&to_host.mu);
        for (int k = 0; k < nq; k++) {
            const uint8_t *data = frames[idx[k]];
            uint32_t len = lens[idx[k]];
            if (to_host.tail - to_host.head >= QUEUE) break;
            Frame *f = &to_host.f[to_host.tail % QUEUE];
            if (len <= INLINE_FRAME) f->data = f->inline_buf;
            else {
                f->data = malloc(len);
                if (!f->data) break;
            }
            memcpy(f->data, data, len);
            f->len = len;
            to_host.tail++;
            queued = 1;
        }
        if (queued) atomic_store_explicit(&to_host.pending, to_host.tail - to_host.head, memory_order_seq_cst);
        pthread_mutex_unlock(&to_host.mu);
    }
    if (queued) wake_net_thread();
}

void hv_net_poll(void) {
    if (!net || !atomic_load_explicit(&to_guest.pending, memory_order_acquire)) return;
    enum { BATCH = 32 };
    for (;;) {
        if (!atomic_load_explicit(&to_guest.pending, memory_order_acquire)) return;
        const uint8_t *frames[BATCH];
        uint8_t *heap_ptrs[BATCH];
        uint32_t lens[BATCH];
        int n = 0;
        pthread_mutex_lock(&to_guest.mu);
        uint32_t h = to_guest.head, t = to_guest.tail;
        while (h != t && n < BATCH) {
            Frame *f = &to_guest.f[h % QUEUE];
            frames[n] = f->data;
            heap_ptrs[n] = f->data == f->inline_buf ? NULL : f->data;
            lens[n] = f->len;
            n++;
            h++;
        }
        pthread_mutex_unlock(&to_guest.mu);
        if (!n) return;
        int sent = hv_virtio_net_receive_batch(net, frames, lens, n);
        if (sent <= 0) return; /* no buffer posted yet: try again later */
        hv_net_rx_frames += (uint32_t)sent;
        pthread_mutex_lock(&to_guest.mu);
        to_guest.head += (uint32_t)sent;
        atomic_store_explicit(&to_guest.pending, to_guest.tail - to_guest.head, memory_order_release);
        pthread_mutex_unlock(&to_guest.mu);
        for (int i = 0; i < sent; i++) free(heap_ptrs[i]);
        if (sent < n) return;
    }
}

static void rx_ready_cb(void *opaque) {
    (void)opaque;
    if (atomic_load_explicit(&to_guest.pending, memory_order_acquire)) hv_net_poll();
}

int hv_net_attach(HvMachine *m, HvVirtioNet *n) {
    if (machine) return -1;
    machine = m;
    atomic_store(&stopping, 0);
    atomic_store(&pipe_armed, 0);
    in_slirp_poll = rx_need_wake = 0;
    hv_dns_proxy_start();
    hv_net_tx_frames = hv_net_rx_frames = 0;
    pthread_mutex_init(&to_guest.mu, NULL);
    pthread_mutex_init(&to_host.mu, NULL);
    queues_initialized = 1;
    if (pipe(wake_pipe) != 0) { hv_net_detach(); return -1; }
    fcntl(wake_pipe[0], F_SETFL, O_NONBLOCK);
    fcntl(wake_pipe[1], F_SETFL, O_NONBLOCK);
    SlirpConfig cfg;
    memset(&cfg, 0, sizeof cfg);
    cfg.version = 6; /* below 6 it calls the old register_poll_fd, which we leave unset */
    cfg.in_enabled = true;
    inet_pton(AF_INET, "10.0.2.0", &cfg.vnetwork);
    inet_pton(AF_INET, "255.255.255.0", &cfg.vnetmask);
    inet_pton(AF_INET, "10.0.2.2", &cfg.vhost);
    inet_pton(AF_INET, "10.0.2.15", &cfg.vdhcp_start);
    inet_pton(AF_INET, "10.0.2.3", &cfg.vnameserver);
    cfg.vhostname = "hengevm";
    cfg.if_mtu = 1500;
    cfg.if_mru = 1500;
    cfg.disable_host_loopback = true; /* 10.0.2.2 is a gateway, not a way to what listens on the host's 127.0.0.1 */
    slirp = slirp_new(&cfg, &callbacks, NULL);
    if (!slirp) { hv_net_detach(); return -1; }
    if (getenv("HV_NET_FWD")) { /* debugging: "hostport:guestport", from this Mac's loopback into the guest */
        int hp, gp;
        struct in_addr h, g;
        if (sscanf(getenv("HV_NET_FWD"), "%d:%d", &hp, &gp) == 2) {
            inet_pton(AF_INET, "127.0.0.1", &h);
            inet_pton(AF_INET, "10.0.2.15", &g);
            if (slirp_add_hostfwd(slirp, 0, h, hp, g, gp) != 0) fprintf(stderr, "hengevm: no forward for port %d\n", hp);
        }
    }
    if (share_socket[0]) { /* 10.0.2.4:80 is the shared folder and clipboard: see share.c */
        struct in_addr addr;
        inet_pton(AF_INET, HV_SHARE_ADDR, &addr);
        if (slirp_add_unix(slirp, share_socket, &addr, 80) != 0) fprintf(stderr, "hengevm: net: no route to the shared folder\n");
    }
    net = n;
    n->transmit = transmit;
    n->transmit_batch = transmit_batch;
    n->rx_ready = rx_ready_cb;
    if (pthread_create(&network_thread, NULL, net_thread, NULL) != 0) { hv_net_detach(); return -1; }
    thread_started = 1;
    return 0;
}

void hv_net_detach(void) {
    atomic_store(&stopping, 1);
    hv_dns_proxy_stop();
    if (thread_started) {
        char byte = 0;
        (void)!write(wake_pipe[1], &byte, 1);
        pthread_join(network_thread, NULL);
        thread_started = 0;
    }
    if (net) {
        net->transmit = NULL;
        net->rx_ready = NULL;
    }
    if (slirp) slirp_cleanup(slirp);
    slirp = NULL;
    if (queues_initialized) {
        Queue *queues[] = {&to_guest, &to_host};
        for (int i = 0; i < 2; i++) {
            Queue *q = queues[i];
            while (q->head != q->tail) {
                Frame *f = &q->f[q->head++ % QUEUE];
                if (f->data != f->inline_buf) free(f->data);
            }
            pthread_mutex_destroy(&q->mu);
            memset(q, 0, sizeof *q);
        }
        queues_initialized = 0;
    }
    for (int i = 0; i < 2; i++) {
        if (wake_pipe[i] >= 0) close(wake_pipe[i]);
        wake_pipe[i] = -1;
    }
    memset(timers, 0, sizeof timers);
    net = NULL;
    machine = NULL;
}
