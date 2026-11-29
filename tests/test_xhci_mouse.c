#include <assert.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "xhci.h"
#include "machine.h"

/* The queue and capability registers do not need a running CPU. PCI attachment
   is a fixture; reads below use the real controller's installed MMIO callbacks. */
void hv_machine_wake(HvMachine *m) { (void)m; }
void hv_pci_init(HvPciDev *d, uint16_t vendor, uint16_t device, uint32_t class_rev,
                 uint16_t sub_vendor, uint16_t sub_id) {
    (void)vendor; (void)device; (void)class_rev; (void)sub_vendor; (void)sub_id;
    memset(d, 0, sizeof *d);
}
void hv_pci_add_bar(HvPciDev *d, int bar, uint64_t size, int is64) {
    d->bar_size[bar] = size;
    d->bar64[bar] = (uint8_t)is64;
}
int hv_pcie_attach(HvPcie *bus, HvPciDev *d) { d->bus = bus; return 0; }
void hv_pci_set_intx(HvPciDev *d, int level) { d->intx = level; }
/* No guest transfer has been posted: any DMA would be a fixture error. */
int hv_phys_read(HvMachine *m, uint64_t pa, void *buf, unsigned len) {
    (void)m; (void)pa; (void)buf; (void)len; abort();
}
int hv_phys_write(HvMachine *m, uint64_t pa, const void *buf, unsigned len) {
    (void)m; (void)pa; (void)buf; (void)len; abort();
}
void *hv_phys_ptr(HvMachine *m, uint64_t pa, uint64_t len) {
    (void)m; (void)pa; (void)len; abort();
}

static int16_t axis(const uint8_t *p) {
    return (int16_t)((uint16_t)p[0] | (uint16_t)p[1] << 8);
}

static void test_port_capability(void) {
    unsetenv("HV_USB_MOUSE");
    HvXhci *x = hv_xhci_create(NULL, NULL);
    assert(x);
    uint32_t ports = (uint32_t)x->pci.bar_read(&x->pci, 0, 0x04, 4) >> 24;
    uint32_t xecp = ((uint32_t)x->pci.bar_read(&x->pci, 0, 0x10, 4) >> 16) * 4;
    uint32_t range = (uint32_t)x->pci.bar_read(&x->pci, 0, xecp + 8, 4);
    assert(ports == 3);
    assert((range & 0xff) == 1);          /* Compatible Port Offset */
    assert(((range >> 8) & 0xff) == ports); /* Compatible Port Count, not a mask */
    assert(x->pci.bar_read(&x->pci, 0, 0x460, 4) & 1); /* port 3 connected */
    assert(!hv_xhci_mouse_ready(x));      /* not enumerated by the guest yet */
    pthread_mutex_destroy(&x->mu);
    free(x);
}

static void init_mouse(HvXhci *x, int ready) {
    memset(x, 0, sizeof *x);
    assert(pthread_mutex_init(&x->mu, NULL) == 0);
    atomic_init(&x->ms_ready, ready);
}

static void assert_button_report(const HvXhci *x, uint32_t at, unsigned buttons) {
    const uint8_t *r = x->ms_reports[at % HV_MS_REPORTS];
    assert(r[0] == buttons);
    for (size_t i = 1; i < HV_MS_REPORT_LEN; i++) assert(r[i] == 0);
}

static void test_secondary_click(void) {
    HvXhci x;
    init_mouse(&x, 1);
    /* A right tap must neither synthesize Control nor disturb keys already held. */
    hv_xhci_key(&x, 0xe1, 1); /* left Shift */
    hv_xhci_key(&x, 0x04, 1); /* A */
    uint8_t keys[sizeof x.state], key_reports[sizeof x.reports];
    memcpy(keys, x.state, sizeof keys);
    memcpy(key_reports, x.reports, sizeof key_reports);
    uint32_t key_head = x.rhead, key_tail = x.rtail;

    assert(hv_xhci_mouse_click(&x, 1) == 1);
    assert(x.ms_rtail - x.ms_rhead == 2);
    assert_button_report(&x, x.ms_rhead, 2);
    assert_button_report(&x, x.ms_rhead + 1, 0);
    assert(x.ms_buttons == 0);
    assert(x.rhead == key_head && x.rtail == key_tail);
    assert(memcmp(keys, x.state, sizeof keys) == 0);
    assert(memcmp(key_reports, x.reports, sizeof key_reports) == 0);
    pthread_mutex_destroy(&x.mu);
}

static void test_click_preserves_physical_buttons(void) {
    /* Each other button and a simultaneous chord survive the secondary tap. */
    const unsigned held_masks[] = {1, 4, 8, 16, 1 | 4 | 8 | 16};
    for (size_t i = 0; i < sizeof held_masks / sizeof held_masks[0]; i++) {
        HvXhci x;
        init_mouse(&x, 1);
        unsigned held = held_masks[i];
        hv_xhci_mouse_buttons(&x, held);
        x.ms_rhead = x.ms_rtail; /* guest consumed the physical press */
        assert(hv_xhci_mouse_click(&x, 1) == 1);
        assert(x.ms_rtail - x.ms_rhead == 2);
        assert_button_report(&x, x.ms_rhead, held | 2);
        assert_button_report(&x, x.ms_rhead + 1, held);
        assert(x.ms_buttons == held);
        hv_xhci_mouse_buttons(&x, 0); /* its real release still works */
        assert_button_report(&x, x.ms_rtail - 1, 0);
        assert(x.ms_buttons == 0);
        pthread_mutex_destroy(&x.mu);
    }

    /* An already held secondary button is handled without lifting it or asking
       the caller to fall back to a synthetic Control-click. */
    const unsigned secondary_held[] = {2, 0x1f};
    for (size_t i = 0; i < sizeof secondary_held / sizeof secondary_held[0]; i++) {
        HvXhci x;
        init_mouse(&x, 1);
        hv_xhci_mouse_buttons(&x, secondary_held[i]);
        uint32_t head = x.ms_rhead, tail = x.ms_rtail;
        assert(hv_xhci_mouse_click(&x, 1) == 1);
        assert(x.ms_rhead == head && x.ms_rtail == tail);
        assert(x.ms_buttons == secondary_held[i]);
        hv_xhci_mouse_buttons(&x, 0);
        assert_button_report(&x, x.ms_rtail - 1, 0);
        pthread_mutex_destroy(&x.mu);
    }
}

static void assert_click_unavailable(HvXhci *x, unsigned button) {
    uint8_t mouse_reports[sizeof x->ms_reports], key_reports[sizeof x->reports];
    uint8_t keys[sizeof x->state];
    memcpy(mouse_reports, x->ms_reports, sizeof mouse_reports);
    memcpy(key_reports, x->reports, sizeof key_reports);
    memcpy(keys, x->state, sizeof keys);
    uint32_t head = x->ms_rhead, tail = x->ms_rtail;
    uint32_t key_head = x->rhead, key_tail = x->rtail;
    unsigned held = x->ms_buttons;
    assert(hv_xhci_mouse_click(x, button) == 0);
    assert(x->ms_rhead == head && x->ms_rtail == tail);
    assert(x->ms_buttons == held);
    assert(x->rhead == key_head && x->rtail == key_tail);
    assert(memcmp(mouse_reports, x->ms_reports, sizeof mouse_reports) == 0);
    assert(memcmp(key_reports, x->reports, sizeof key_reports) == 0);
    assert(memcmp(keys, x->state, sizeof keys) == 0);
}

static void test_click_availability(void) {
    assert(hv_xhci_mouse_click(NULL, 1) == 0);
    HvXhci x;
    init_mouse(&x, 0);
    hv_xhci_mouse_buttons(&x, 1);
    assert_click_unavailable(&x, 1); /* not enumerated: caller may use fallback */
    atomic_store(&x.ms_ready, 1);
    assert_click_unavailable(&x, 5);
    assert_click_unavailable(&x, UINT_MAX);
    x.ms_unplugged = 1;
    assert_click_unavailable(&x, 1);
    x.ms_unplugged = 0;
    assert(hv_xhci_mouse_click(&x, 1) == 1);
    assert_button_report(&x, x.ms_rtail - 2, 3);
    assert_button_report(&x, x.ms_rtail - 1, 1);
    pthread_mutex_destroy(&x.mu);
}

static void test_click_with_full_queue(void) {
    HvXhci x;
    init_mouse(&x, 1);
    for (int i = 0; i < HV_MS_REPORTS; i++) hv_xhci_mouse_buttons(&x, i % 2 ? 0 : 1);
    assert(x.ms_rtail - x.ms_rhead == HV_MS_REPORTS);
    assert(x.ms_buttons == 0);
    uint32_t tail = x.ms_rtail;
    assert(hv_xhci_mouse_click(&x, 1) == 1);
    assert(x.ms_rtail == tail + 2);
    assert(x.ms_rtail - x.ms_rhead == HV_MS_REPORTS);
    /* Both transitions survive saturation, and no button remains held. */
    assert_button_report(&x, x.ms_rtail - 2, 2);
    assert_button_report(&x, x.ms_rtail - 1, 0);
    assert(x.ms_buttons == 0);
    pthread_mutex_destroy(&x.mu);
}

int main(void) {
    test_port_capability();
    test_secondary_click();
    test_click_preserves_physical_buttons();
    test_click_availability();
    test_click_with_full_queue();
    HvXhci x = {0};
    pthread_mutex_init(&x.mu, NULL);
    atomic_init(&x.ms_ready, 0);

    hv_xhci_mouse_buttons(&x, 1);
    hv_xhci_mouse(&x, 20, -10, 0, 0);
    hv_xhci_mouse_buttons(&x, 0);
    assert(x.ms_rtail - x.ms_rhead == 2);
    assert(x.ms_reports[0][0] == 1);
    assert(axis(x.ms_reports[0] + 1) == 20);
    assert(axis(x.ms_reports[0] + 3) == -10);
    assert(x.ms_reports[1][0] == 0);
    assert(axis(x.ms_reports[1] + 1) == 0);

    /* A release must survive a full queue, even if the guest stops consuming
       events for longer than a burst of motion and clicks. */
    for (int i = 0; i < HV_MS_REPORTS + 8; i++) hv_xhci_mouse_buttons(&x, i % 2);
    hv_xhci_mouse_buttons(&x, 1);
    hv_xhci_mouse_buttons(&x, 0);
    assert(x.ms_rtail - x.ms_rhead == HV_MS_REPORTS);
    assert(x.ms_reports[(x.ms_rtail - 1) % HV_MS_REPORTS][0] == 0);

    x.ms_rhead = x.ms_rtail = 0;
    hv_xhci_mouse(&x, 70000, -70000, 300, -300);
    int dx = 0, dy = 0, wheel = 0, pan = 0;
    for (uint32_t i = x.ms_rhead; i < x.ms_rtail; i++) {
        const uint8_t *r = x.ms_reports[i % HV_MS_REPORTS];
        assert(r[0] == 0);
        dx += axis(r + 1); dy += axis(r + 3);
        wheel += (int8_t)r[5]; pan += (int8_t)r[6];
    }
    assert(dx == 70000 && dy == -70000 && wheel == 300 && pan == -300);
    pthread_mutex_destroy(&x.mu);
    puts("USB mouse: port capability, atomic secondary taps, held buttons, readiness, keyboard isolation, full-queue release, and large deltas passed");
    return 0;
}
