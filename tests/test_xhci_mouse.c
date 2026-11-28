#include <assert.h>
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

int main(void) {
    test_port_capability();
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
    puts("USB mouse: port capability, button ordering, full-queue release, and large deltas passed");
    return 0;
}
