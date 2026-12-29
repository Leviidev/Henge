#include "timer.h"

#include "sysreg.h"

uint64_t hv_timer_update(HvGic *g, HvCpu *cpu) {
    int c = (int)cpu->index;
    if ((unsigned)c >= HV_MAX_CPUS) return 0;
    int v_en = (cpu->cntv_ctl & 1) && !(cpu->cntv_ctl & 2);
    int p_en = (cpu->cntp_ctl & 1) && !(cpu->cntp_ctl & 2);
    uint64_t now = (v_en || p_en) ? hv_counter() : 0;
    uint64_t v = 0, p = 0;
    if (v_en) {
        int fired = now - cpu->cntvoff >= cpu->cntv_cval;
        if (fired != __atomic_load_n(&g->cpu[c].level[HV_PPI_VTIMER], __ATOMIC_RELAXED))
            hv_gicv3_set_ppi(g, c, HV_PPI_VTIMER, fired);
        if (!fired) v = cpu->cntv_cval + cpu->cntvoff;
    } else if (__atomic_load_n(&g->cpu[c].level[HV_PPI_VTIMER], __ATOMIC_RELAXED)) {
        hv_gicv3_set_ppi(g, c, HV_PPI_VTIMER, 0);
    }
    if (p_en) {
        int fired = now >= cpu->cntp_cval;
        if (fired != __atomic_load_n(&g->cpu[c].level[HV_PPI_PTIMER], __ATOMIC_RELAXED))
            hv_gicv3_set_ppi(g, c, HV_PPI_PTIMER, fired);
        if (!fired) p = cpu->cntp_cval;
    } else if (__atomic_load_n(&g->cpu[c].level[HV_PPI_PTIMER], __ATOMIC_RELAXED)) {
        hv_gicv3_set_ppi(g, c, HV_PPI_PTIMER, 0);
    }
    if (!v) return p;
    if (!p) return v;
    return v < p ? v : p;
}
