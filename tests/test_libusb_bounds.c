/* The libusb stand-in (host/libusb_shim.c): descriptors that do not fit, and which event loop runs a client's callbacks.
   The guest's USB device is played here; nothing is translated or run. */
#include <libusb-1.0/libusb.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#include "usb_host.h"
#include "vmapple.h"

static int failures;
#define CHECK(cond) do { if (!(cond)) { fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); failures++; } } while (0)

#define RAM_SIZE (32ull << 20)

static HvMachine m;
static HvVirtioUsb *port;

/* The guest's USB device: answers control requests from these descriptors, and every IN request at once. */
static uint8_t config[256];
static uint16_t config_len;
static atomic_int stop_guest;
static atomic_int reconnect_on_reset; /* the next bus reset meets a guest that starts a new connection */

static void *guest(void *arg) {
    (void)arg;
    static const uint8_t device[18] = {18, 1, 0, 2, 0, 0, 0, 64, 0xac, 0x05, 0xa8, 0x12, 0, 1, 0, 0, 0, 1};
    while (!atomic_load(&stop_guest)) {
        HvVusbMsg q;
        if (!hv_vusb_take_request(port, &q)) {
            usleep(500);
            continue;
        }
        if (q.type == HV_VUSB_REQ_RESET && atomic_exchange(&reconnect_on_reset, 0)) {
            usleep(300000); /* let the other event loop come to wait for this enumeration */
            hv_vusb_set_online(port, 1);
        } else if (q.type == HV_VUSB_REQ_RESET) {
            hv_vusb_put_response(port, HV_VUSB_RSP_RESET, 0, NULL, 0);
        } else if (q.ep & 0x80) {
            hv_vusb_put_response(port, HV_VUSB_RSP_DATA, q.ep, "hello", 5);
        } else if (q.ep == 0 && q.data && q.len >= 8 && q.data[0] == 0x80 && q.data[1] == 6) {
            uint32_t want = (uint32_t)(q.data[6] | q.data[7] << 8);
            const uint8_t *d = q.data[3] == 1 ? device : config;
            uint32_t n = q.data[3] == 1 ? 18 : config_len;
            hv_vusb_put_response(port, HV_VUSB_RSP_DATA, 0, d, n < want ? n : want);
        } else {
            hv_vusb_put_response(port, HV_VUSB_RSP_DATA, q.ep, NULL, 0);
        }
        free(q.data);
    }
    return NULL;
}

/* Reconnect with a configuration, and read it back the way usbmuxd does. */
static struct libusb_config_descriptor *read_config(libusb_context *ctx, const uint8_t *raw, uint16_t len) {
    hv_vusb_set_online(port, 0);
    memcpy(config, raw, len);
    config_len = len;
    hv_vusb_set_online(port, 1);
    libusb_device **list = NULL;
    struct libusb_config_descriptor *c = NULL;
    CHECK(libusb_get_device_list(ctx, &list) == 1);
    if (list && list[0]) CHECK(libusb_get_config_descriptor(list[0], 0, &c) == 0);
    libusb_free_device_list(list, 1);
    return c;
}

#define CONFIG(total, interfaces) 9, 2, (total), 0, (interfaces), 1, 0, 0x80, 50
#define INTERFACE(n, endpoints) 9, 4, (n), 0, (endpoints), 0xff, 0xfe, 2, 0
#define ENDPOINT(address) 7, 5, (address), 2, 0, 2, 0

static void test_config_descriptors(libusb_context *ctx) {
    static const uint8_t whole[] = {CONFIG(41, 2), INTERFACE(0, 2), ENDPOINT(0x04), ENDPOINT(0x85), INTERFACE(1, 0)};
    struct libusb_config_descriptor *c = read_config(ctx, whole, sizeof whole);
    CHECK(c && c->bNumInterfaces == 2 && c->interface[0].num_altsetting == 1 && c->interface[1].num_altsetting == 1);
    CHECK(c && c->interface[0].altsetting[0].bNumEndpoints == 2 &&
          c->interface[0].altsetting[0].endpoint[1].bEndpointAddress == 0x85);
    libusb_free_config_descriptor(c);

    /* Fewer interfaces than promised, none at all, and only the second: each one listed has a setting. */
    static const uint8_t none[] = {CONFIG(9, 1)};
    static const uint8_t second[] = {CONFIG(18, 2), INTERFACE(1, 0)};
    c = read_config(ctx, none, sizeof none);
    for (int i = 0; c && i < c->bNumInterfaces; i++) CHECK(c->interface[i].altsetting != NULL);
    libusb_free_config_descriptor(c);
    c = read_config(ctx, second, sizeof second);
    CHECK(c && c->interface[0].altsetting && c->interface[0].altsetting[0].bInterfaceNumber == 1);
    for (int i = 0; c && i < c->bNumInterfaces; i++) CHECK(c->interface[i].altsetting != NULL);
    libusb_free_config_descriptor(c);

    /* The last descriptor's length runs past the end: it is not read. */
    static const uint8_t cut[] = {CONFIG(20, 255), INTERFACE(0, 0), 9, 4};
    static const uint8_t cut_endpoint[] = {CONFIG(20, 1), INTERFACE(0, 1), 7, 5};
    c = read_config(ctx, cut, sizeof cut);
    int settings = 0;
    for (int i = 0; c && i < c->bNumInterfaces; i++) settings += c->interface[i].num_altsetting;
    CHECK(settings == 1);
    libusb_free_config_descriptor(c);
    c = read_config(ctx, cut_endpoint, sizeof cut_endpoint);
    CHECK(c && c->interface[0].altsetting[0].bNumEndpoints == 0);
    libusb_free_config_descriptor(c);
}

static int transfers_done;
static libusb_context *run_inside; /* the event loop a callback runs, as usbmuxd's do when a device closes */

static void on_transfer(struct libusb_transfer *t) {
    CHECK(t->status == LIBUSB_TRANSFER_COMPLETED && t->actual_length == 5 && !memcmp(t->buffer, "hello", 5));
    transfers_done++;
    struct timeval none = {0, 0};
    libusb_handle_events_timeout(run_inside, &none);
}

typedef struct { int arrived, left; } Seen;
static int on_hotplug(libusb_context *ctx, libusb_device *d, libusb_hotplug_event event, void *user) {
    (void)ctx, (void)d;
    Seen *s = user;
    if (event == LIBUSB_HOTPLUG_EVENT_DEVICE_ARRIVED) s->arrived++;
    else s->left++;
    return 0;
}

static void run_loop(libusb_context *ctx, int times) {
    for (int i = 0; i < times; i++) {
        struct timeval tv = {0, 20000};
        libusb_handle_events_timeout(ctx, &tv);
    }
}

/* a and b are two clients in one process; everything here runs on one thread, so a callback that arrives while b's
   event loop runs is one that would run on b's thread. */
static void test_contexts(libusb_context *a, libusb_context *b) {
    hv_vusb_set_online(port, 0);
    run_loop(a, 1);
    run_loop(b, 1);
    Seen seen_a = {0, 0}, seen_b = {0, 0};
    libusb_hotplug_callback_handle ha, hb;
    int events = LIBUSB_HOTPLUG_EVENT_DEVICE_ARRIVED | LIBUSB_HOTPLUG_EVENT_DEVICE_LEFT, any = LIBUSB_HOTPLUG_MATCH_ANY;
    CHECK(libusb_hotplug_register_callback(a, events, LIBUSB_HOTPLUG_ENUMERATE, any, any, any, on_hotplug, &seen_a, &ha) == 0);
    CHECK(libusb_hotplug_register_callback(b, events, LIBUSB_HOTPLUG_ENUMERATE, any, any, any, on_hotplug, &seen_b, &hb) == 0);
    hv_vusb_set_online(port, 1);
    libusb_device **list = NULL;
    CHECK(libusb_get_device_list(b, &list) == 1);
    CHECK(seen_a.arrived == 0 && seen_b.arrived == 0); /* only an event loop runs callbacks */
    libusb_free_device_list(list, 1);
    run_loop(b, 2);
    CHECK(seen_a.arrived == 0 && seen_b.arrived == 1);
    run_loop(a, 2);
    CHECK(seen_a.arrived == 1 && seen_b.arrived == 1);

    libusb_device_handle *h = NULL;
    CHECK(libusb_get_device_list(a, &list) == 1);
    CHECK(list && list[0] && libusb_open(list[0], &h) == 0);
    libusb_free_device_list(list, 1);
    if (!h) return;
    static uint8_t buffer[64];
    int n = 0;
    CHECK(libusb_bulk_transfer(h, 0x81, buffer, sizeof buffer, &n, 5000) == 0 && n == 5);
    struct libusb_transfer *t = libusb_alloc_transfer(0);
    run_inside = a;
    transfers_done = 0;
    libusb_fill_bulk_transfer(t, h, 0x81, buffer, sizeof buffer, on_transfer, NULL, 0);
    CHECK(libusb_submit_transfer(t) == 0);
    /* a's descriptor says when the transfer is finished; b's loop leaves it alone. */
    const struct libusb_pollfd **fds = libusb_get_pollfds(a);
    struct pollfd p = {.fd = fds[0]->fd, .events = POLLIN};
    CHECK(poll(&p, 1, 5000) == 1);
    libusb_free_pollfds(fds);
    run_loop(b, 5);
    CHECK(transfers_done == 0);
    for (int i = 0; i < 100 && !transfers_done; i++) run_loop(a, 1);
    CHECK(transfers_done == 1);
    libusb_free_transfer(t);
    libusb_close(h);

    hv_vusb_set_online(port, 0);
    run_loop(b, 2);
    CHECK(seen_a.left == 0 && seen_b.left == 1);
    libusb_hotplug_deregister_callback(b, hb);
    run_loop(a, 2);
    CHECK(seen_a.left == 1 && seen_b.left == 1);
    CHECK(seen_a.arrived == 1 && seen_b.arrived == 1);
    libusb_hotplug_deregister_callback(a, ha);
}

static void *loop_thread(void *ctx) {
    run_loop(ctx, 2);
    return NULL;
}

/* The guest goes from one connection to the next without leaving the bus, while one client's event loop enumerates the
   first and the other's waits to: each client hears of one arrival, the new connection's, and of no departure. */
static void test_reconnect_while_enumerating(libusb_context *a, libusb_context *b) {
    hv_vusb_set_online(port, 0);
    run_loop(a, 1);
    run_loop(b, 1);
    Seen seen_a = {0, 0}, seen_b = {0, 0};
    libusb_hotplug_callback_handle ha, hb;
    int events = LIBUSB_HOTPLUG_EVENT_DEVICE_ARRIVED | LIBUSB_HOTPLUG_EVENT_DEVICE_LEFT, any = LIBUSB_HOTPLUG_MATCH_ANY;
    CHECK(libusb_hotplug_register_callback(a, events, LIBUSB_HOTPLUG_ENUMERATE, any, any, any, on_hotplug, &seen_a, &ha) == 0);
    CHECK(libusb_hotplug_register_callback(b, events, LIBUSB_HOTPLUG_ENUMERATE, any, any, any, on_hotplug, &seen_b, &hb) == 0);
    atomic_store(&reconnect_on_reset, 1);
    hv_vusb_set_online(port, 1);
    pthread_t ta, tb;
    int have_a = pthread_create(&ta, NULL, loop_thread, a) == 0, have_b = pthread_create(&tb, NULL, loop_thread, b) == 0;
    CHECK(have_a && have_b);
    if (have_a) pthread_join(ta, NULL);
    if (have_b) pthread_join(tb, NULL);
    run_loop(a, 3);
    run_loop(b, 3);
    CHECK(atomic_load(&reconnect_on_reset) == 0);
    CHECK(seen_a.arrived == 1 && seen_a.left == 0);
    CHECK(seen_b.arrived == 1 && seen_b.left == 0);
    hv_vusb_set_online(port, 0);
    run_loop(a, 2);
    run_loop(b, 2);
    CHECK(seen_a.arrived == 1 && seen_a.left == 1);
    CHECK(seen_b.arrived == 1 && seen_b.left == 1);
    libusb_hotplug_deregister_callback(a, ha);
    libusb_hotplug_deregister_callback(b, hb);
}

static void test_libusb(void) {
    hv_libusb_shim_attach(port);
    pthread_t th;
    if (pthread_create(&th, NULL, guest, NULL) != 0) {
        CHECK(!"the guest's thread starts");
        return;
    }
    libusb_context *a = NULL;
    CHECK(libusb_init(&a) == 0 && libusb_init(NULL) == 0);
    test_config_descriptors(a);
    test_contexts(a, NULL); /* usbmuxd uses the default context, libirecovery its own */
    test_contexts(NULL, a);
    test_reconnect_while_enumerating(a, NULL);
    libusb_exit(a);
    atomic_store(&stop_guest, 1);
    pthread_join(th, NULL);
}

int main(void) {
    alarm(120); /* a lock that never ends fails here; the whole test takes a few seconds */
    if (hv_machine_init(&m, 4 << 20) != 0) {
        fprintf(stderr, "no machine\n");
        return 1;
    }
    uint8_t *mem = mmap(NULL, RAM_SIZE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mem == MAP_FAILED || hv_machine_add_ram(&m, VMAPPLE_MEM, RAM_SIZE, mem, 0) != 0) {
        fprintf(stderr, "no guest memory\n");
        return 1;
    }
    HvGic *gic = hv_gicv3_create(&m, VMAPPLE_GIC_DIST, VMAPPLE_GIC_REDIST);
    HvPcie *bus = hv_pcie_create(&m, gic, VMAPPLE_PCIE_ECAM, 0x10000000, VMAPPLE_PCIE_MMIO, 0x1fff0000, 32 + VMAPPLE_IRQ_PCIE);
    port = hv_virtio_usb_create(&m, bus);
    test_libusb();
    printf(failures ? "%d failures\n" : "ok\n", failures);
    return failures != 0;
}
