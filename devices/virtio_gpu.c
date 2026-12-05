/* SPDX-License-Identifier: GPL-2.0-or-later
 *
 * virtio-gpu 1.x, 2D subset, for the Red Hat viogpudo Windows driver.
 * Structure and command handling follow the QEMU/AppleVM 2D path; the 3D
 * (virgl) half is deliberately absent, so no host GPU frameworks are needed.
 */
#include "virtio_gpu.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CTRLQ 0
#define CURSORQ 1

#define F_EDID (1ull << 1)

#define CMD_GET_DISPLAY_INFO 0x0100
#define CMD_RESOURCE_CREATE_2D 0x0101
#define CMD_RESOURCE_UNREF 0x0102
#define CMD_SET_SCANOUT 0x0103
#define CMD_RESOURCE_FLUSH 0x0104
#define CMD_TRANSFER_TO_HOST_2D 0x0105
#define CMD_RESOURCE_ATTACH_BACKING 0x0106
#define CMD_RESOURCE_DETACH_BACKING 0x0107
#define CMD_GET_CAPSET_INFO 0x0108
#define CMD_GET_EDID 0x010a
#define CMD_UPDATE_CURSOR 0x0300
#define CMD_MOVE_CURSOR 0x0301

#define RESP_OK_NODATA 0x1100
#define RESP_OK_DISPLAY_INFO 0x1101
#define RESP_OK_EDID 0x1104
#define RESP_ERR_UNSPEC 0x1200
#define RESP_ERR_OUT_OF_MEMORY 0x1201
#define RESP_ERR_INVALID_SCANOUT_ID 0x1202
#define RESP_ERR_INVALID_RESOURCE_ID 0x1203
#define RESP_ERR_INVALID_PARAMETER 0x1205

#define FLAG_FENCE 1u
#define EVENT_DISPLAY 1u

#define HDR 24
#define MAX_DIM 8192
#define MAX_BACKING 4096

typedef struct {
    uint32_t type, flags;
    uint64_t fence_id;
    uint32_t ctx_id, padding;
} GpuHdr;

typedef struct { uint32_t x, y, w, h; } GpuRect;

static int gpu_log = -1;
#define LOG(...)                                                    \
    do {                                                            \
        if (gpu_log < 0) gpu_log = getenv("HV_GPU_LOG") != NULL;    \
        if (gpu_log) fprintf(stderr, "virtio-gpu: " __VA_ARGS__);   \
    } while (0)

static HvVgpuRes *find_res(HvVirtioGpu *g, uint32_t id) {
    if (!id) return NULL;
    for (int i = 0; i < HV_VGPU_MAX_RES; i++)
        if (g->res[i].id == id) return &g->res[i];
    return NULL;
}

static void show_scanout(HvVirtioGpu *g) {
    HvVgpuRes *r = find_res(g, g->scanout_res);
    if (r && r->pixels)
        hv_fb_display_set_override(g->fb, r->pixels, r->width, r->height, r->stride);
    else
        hv_fb_display_set_override(g->fb, NULL, 0, 0, 0);
}

static void destroy_res(HvVirtioGpu *g, HvVgpuRes *r) {
    if (r->id == g->scanout_res) {
        g->scanout_res = 0;
        g->shown = 0;
        hv_fb_display_set_override(g->fb, NULL, 0, 0, 0);
    }
    free(r->pixels);
    free(r->backing);
    memset(r, 0, sizeof *r);
}

static void drop_all(HvVirtioGpu *g) {
    g->scanout_res = 0;
    g->shown = 0;
    hv_fb_display_set_override(g->fb, NULL, 0, 0, 0);
    for (int i = 0; i < HV_VGPU_MAX_RES; i++)
        if (g->res[i].id) destroy_res(g, &g->res[i]);
}

/* EDID 1.4 with the preferred mode first, plus common standard timings so the
   guest's display list is usable. */
static void std_timing(uint8_t *d, uint32_t w, int aspect) {
    d[0] = (uint8_t)(w / 8 - 31);
    d[1] = (uint8_t)(aspect << 6);
}

static void make_edid(uint8_t e[128], uint32_t w, uint32_t h) {
    memset(e, 0, 128);
    static const uint8_t header[8] = {0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0};
    memcpy(e, header, 8);
    uint16_t mfg = (uint16_t)((('W' - '@') << 10) | (('I' - '@') << 5) | ('N' - '@'));
    e[8] = (uint8_t)(mfg >> 8);
    e[9] = (uint8_t)mfg;
    e[10] = 0x01;
    e[16] = 1;
    e[17] = 36;
    e[18] = 1;
    e[19] = 4;
    e[20] = 0xa5;
    e[21] = 23;
    e[22] = 16;
    e[23] = 120;
    e[24] = 0x06;
    static const uint8_t chroma[10] = {0xee, 0x91, 0xa3, 0x54, 0x4c, 0x99, 0x26, 0x0f, 0x50, 0x54};
    memcpy(e + 25, chroma, 10);
    e[35] = 0x21;
    e[36] = 0x08;
    uint8_t *st = e + 38;
    std_timing(st + 0, 1280, 0);
    std_timing(st + 2, 1440, 0);
    std_timing(st + 4, 1680, 0);
    std_timing(st + 6, 1920, 0);
    std_timing(st + 8, 1280, 1);
    std_timing(st + 10, 1600, 1);
    std_timing(st + 12, 1920, 3);
    std_timing(st + 14, 2048, 1);

    uint32_t hb = 160, vb = 30, hso = 48, hsw = 32, vso = 3, vsw = 6, hz = 60;
    uint64_t clk64 = ((uint64_t)(w + hb) * (h + vb) * hz) / 10000;
    uint32_t clk = clk64 > 0xffff ? 0xffff : (uint32_t)clk64;
    uint8_t *d = e + 54;
    d[0] = (uint8_t)clk;
    d[1] = (uint8_t)(clk >> 8);
    d[2] = (uint8_t)w;
    d[3] = (uint8_t)hb;
    d[4] = (uint8_t)(((w >> 8) & 0xf) << 4 | ((hb >> 8) & 0xf));
    d[5] = (uint8_t)h;
    d[6] = (uint8_t)vb;
    d[7] = (uint8_t)(((h >> 8) & 0xf) << 4 | ((vb >> 8) & 0xf));
    d[8] = (uint8_t)hso;
    d[9] = (uint8_t)hsw;
    d[10] = (uint8_t)((vso & 0xf) << 4 | (vsw & 0xf));
    d[11] = (uint8_t)(((hso >> 8) & 3) << 6 | ((hsw >> 8) & 3) << 4 | ((vso >> 4) & 3) << 2 | ((vsw >> 4) & 3));
    d[12] = 230 & 0xff;
    d[13] = 160;
    d[17] = 0x1e;
    uint8_t *n = e + 72;
    n[3] = 0xfc;
    memcpy(n + 5, "WindowsiOS\n  ", 13);
    uint8_t *rl = e + 90;
    rl[3] = 0xfd;
    rl[5] = 24; rl[6] = 75; rl[7] = 30; rl[8] = 255;
    rl[9] = 255; rl[10] = 0x01; rl[11] = 0x0a;
    memset(rl + 12, 0x20, 6);
    uint8_t *x = e + 108;
    x[3] = 0x10;
    uint8_t sum = 0;
    for (int i = 0; i < 127; i++) sum += e[i];
    e[127] = (uint8_t)(0x100 - sum);
}

static int backing_read(HvVirtioGpu *g, HvVgpuRes *r, uint64_t off, uint8_t *dst, uint32_t len) {
    uint64_t base = 0;
    for (uint32_t i = 0; i < r->nbacking && len; i++) {
        uint64_t elen = r->backing[i].len;
        if (off >= base + elen) { base += elen; continue; }
        uint64_t in = off - base;
        uint32_t n = (uint32_t)(elen - in < len ? elen - in : len);
        const uint8_t *src = hv_phys_ptr(g->vio.m, r->backing[i].addr + in, n);
        if (!src) return -1;
        memcpy(dst, src, n);
        dst += n; len -= n; off += n; base += elen;
    }
    return len ? -1 : 0;
}

static void guest_mode(HvVirtioGpu *g, uint32_t *w, uint32_t *h) {
    /* Before the OS driver takes over, report the firmware's ramfb mode so the
       firmware console and the driver agree on one size. */
    if (g->resets <= 1) {
        uint32_t fw = g->pref_w, fh = g->pref_h;
        HvFbDisplay *fb = g->fb;
        if (fb) {
            pthread_mutex_lock(&fb->mu);
            if (fb->active && fb->width >= 640 && fb->height >= 480) {
                fw = fb->width; fh = fb->height;
            }
            pthread_mutex_unlock(&fb->mu);
        }
        *w = fw; *h = fh;
        return;
    }
    *w = g->pref_w; *h = g->pref_h;
}

static uint32_t handle2d(HvVirtioGpu *g, const HvVirtqElem *e, uint8_t *resp, uint32_t resp_cap) {
    HvVirtio *v = &g->vio;
    uint8_t req[HDR + 64];
    memset(req, 0, sizeof req);
    uint32_t got = hv_virtq_read(v, e, 0, req, sizeof req);
    GpuHdr h;
    memcpy(&h, req, sizeof h);
    uint8_t *b = req + HDR;
    uint32_t rtype = RESP_OK_NODATA, rlen = HDR;
    g->cmds++;
    if (got < HDR) { rtype = RESP_ERR_UNSPEC; goto out; }
    if (g->cmds <= 40) LOG("cmd #%llu type %#x (%u bytes)\n", (unsigned long long)g->cmds, h.type, got);
    switch (h.type) {
    case CMD_GET_DISPLAY_INFO: {
        rtype = RESP_OK_DISPLAY_INFO;
        memset(resp + HDR, 0, 16 * 24);
        uint32_t mw, mh;
        guest_mode(g, &mw, &mh);
        uint32_t pm[6] = {0, 0, mw, mh, 1, 0};
        memcpy(resp + HDR, pm, sizeof pm);
        rlen = HDR + 16 * 24;
        g->info_reqs++;
        g->info_w = mw; g->info_h = mh;
        LOG("display info -> %ux%u\n", mw, mh);
        break;
    }
    case CMD_GET_EDID: {
        uint32_t scanout;
        memcpy(&scanout, b, 4);
        if (scanout != 0) { rtype = RESP_ERR_INVALID_SCANOUT_ID; break; }
        rtype = RESP_OK_EDID;
        memset(resp + HDR, 0, 8 + 1024);
        uint32_t size = 128;
        memcpy(resp + HDR, &size, 4);
        uint32_t ew, eh;
        guest_mode(g, &ew, &eh);
        make_edid(resp + HDR + 8, ew, eh);
        rlen = HDR + 8 + 1024;
        g->edid_reqs++;
        break;
    }
    case CMD_RESOURCE_CREATE_2D: {
        uint32_t a[4];
        memcpy(a, b, sizeof a);
        if (!a[0] || find_res(g, a[0]) || !a[2] || !a[3] || a[2] > MAX_DIM || a[3] > MAX_DIM) {
            rtype = RESP_ERR_INVALID_PARAMETER;
            break;
        }
        /* Only the 32-bit formats are presentable: the framebuffer is BGRA.
           Anything else is refused so the driver picks a mode we can show
           instead of painting garbage. */
        if (a[1] < 1 || a[1] > 5) {
            LOG("refused resource format %u (%ux%u)\n", a[1], a[2], a[3]);
            rtype = RESP_ERR_INVALID_PARAMETER;
            break;
        }
        HvVgpuRes *r = NULL;
        for (int i = 0; i < HV_VGPU_MAX_RES; i++)
            if (!g->res[i].id) { r = &g->res[i]; break; }
        uint8_t *px = r ? calloc((size_t)a[2] * a[3], 4) : NULL;
        if (!px) { rtype = RESP_ERR_OUT_OF_MEMORY; break; }
        g->c_create++;
        *r = (HvVgpuRes){.id = a[0], .format = a[1], .width = a[2], .height = a[3],
                         .stride = a[2] * 4, .pixels = px};
        LOG("create res %u fmt %u %ux%u\n", a[0], a[1], a[2], a[3]);
        break;
    }
    case CMD_RESOURCE_UNREF: {
        uint32_t id;
        memcpy(&id, b, 4);
        HvVgpuRes *r = find_res(g, id);
        g->c_unref++;
        if (!r) rtype = RESP_ERR_INVALID_RESOURCE_ID;
        else destroy_res(g, r);
        break;
    }
    case CMD_RESOURCE_ATTACH_BACKING: {
        uint32_t a[2];
        memcpy(a, b, sizeof a);
        HvVgpuRes *r = find_res(g, a[0]);
        if (!r) { rtype = RESP_ERR_INVALID_RESOURCE_ID; break; }
        if (!a[1] || a[1] > MAX_BACKING || a[1] > 0xffff) {
            rtype = RESP_ERR_INVALID_PARAMETER;
            break;
        }
        HvVgpuBacking *bk = calloc(a[1], sizeof *bk);
        uint8_t *raw = malloc((size_t)a[1] * 16);
        if (!bk || !raw) { free(bk); free(raw); rtype = RESP_ERR_OUT_OF_MEMORY; break; }
        if (hv_virtq_read(v, e, HDR + 8, raw, a[1] * 16) != a[1] * 16) {
            free(bk); free(raw);
            rtype = RESP_ERR_INVALID_PARAMETER;
            break;
        }
        for (uint32_t i = 0; i < a[1]; i++) {
            memcpy(&bk[i].addr, raw + 16 * i, 8);
            memcpy(&bk[i].len, raw + 16 * i + 8, 4);
        }
        free(raw);
        free(r->backing);
        r->backing = bk;
        r->nbacking = a[1];
        g->c_attach++;
        LOG("attach res %u: %u entries\n", a[0], a[1]);
        break;
    }
    case CMD_RESOURCE_DETACH_BACKING: {
        uint32_t id;
        memcpy(&id, b, 4);
        HvVgpuRes *r = find_res(g, id);
        if (!r) { rtype = RESP_ERR_INVALID_RESOURCE_ID; break; }
        free(r->backing);
        r->backing = NULL;
        g->c_detach++;
        r->nbacking = 0;
        break;
    }
    case CMD_SET_SCANOUT: {
        GpuRect rc;
        uint32_t a[2];
        memcpy(&rc, b, sizeof rc);
        memcpy(a, b + 16, sizeof a);
        if (a[0] != 0) { rtype = RESP_ERR_INVALID_SCANOUT_ID; break; }
        if (a[1] && !find_res(g, a[1])) { rtype = RESP_ERR_INVALID_RESOURCE_ID; break; }
        g->scanout_res = a[1];
        g->c_scanout++;
        g->shown = 0; /* keep ramfb visible until the driver flushes a frame */
        LOG("scanout -> res %u\n", a[1]);
        break;
    }
    case CMD_TRANSFER_TO_HOST_2D: {
        GpuRect rc;
        uint64_t off;
        uint32_t id;
        memcpy(&rc, b, sizeof rc);
        memcpy(&off, b + 16, 8);
        memcpy(&id, b + 24, 4);
        HvVgpuRes *r = find_res(g, id);
        if (!r) { rtype = RESP_ERR_INVALID_RESOURCE_ID; break; }
        if (!r->backing || rc.x + rc.w > r->width || rc.y + rc.h > r->height ||
            rc.x + rc.w < rc.x || rc.y + rc.h < rc.y) {
            rtype = RESP_ERR_INVALID_PARAMETER;
            break;
        }
        for (uint32_t y = 0; y < rc.h; y++) {
            uint8_t *dst = r->pixels + (size_t)(rc.y + y) * r->stride + (size_t)rc.x * 4;
            if (backing_read(g, r, off + (uint64_t)r->stride * y, dst, rc.w * 4) != 0) {
                rtype = RESP_ERR_INVALID_PARAMETER;
                break;
            }
        }
        break;
    }
    case CMD_RESOURCE_FLUSH: {
        uint32_t id;
        memcpy(&id, b + 16, 4);
        if (!find_res(g, id)) { rtype = RESP_ERR_INVALID_RESOURCE_ID; break; }
        if (id == g->scanout_res) {
            g->flushes++;
            if (!g->shown && !getenv("WINIOS_GPU_NO_SCANOUT")) { g->shown = 1; show_scanout(g); }
            else hv_fb_display_override_flushed(g->fb);
        }
        break;
    }
    case CMD_GET_CAPSET_INFO:
        rtype = RESP_ERR_INVALID_PARAMETER; /* no 3D */
        break;
    default: {
        LOG("unhandled command %#x\n", h.type);
        int slot = -1;
        for (int i = 0; i < 4; i++) {
            if (g->unk_count[i] && g->unk_type[i] == h.type) { slot = i; break; }
        }
        if (slot < 0) for (int i = 0; i < 4; i++) if (!g->unk_count[i]) { slot = i; g->unk_type[i] = h.type; break; }
        if (slot >= 0) g->unk_count[slot]++;
        rtype = RESP_ERR_UNSPEC;
        break;
    }
    }
out:;
    {
        uint32_t slot = g->hist_n % 10;
        g->hist_type[slot] = h.type;
        g->hist_resp[slot] = rtype;
        g->hist_n++;
        uint32_t k = g->hist_n % 4;
        g->last_type[k] = h.type;
        /* resource id lives at different offsets per command; keep the first
           dword after the header for the commands that carry one */
        uint32_t res = 0;
        switch (h.type) {
        case 0x0101: case 0x0102: case 0x0107: res = b[0] | b[1] << 8 | b[2] << 16 | (uint32_t)b[3] << 24; break;
        default: break;
        }
        g->last_res[k] = res;
    }
    GpuHdr o = {.type = rtype, .flags = h.flags & FLAG_FENCE,
                .fence_id = (h.flags & FLAG_FENCE) ? h.fence_id : 0, .ctx_id = h.ctx_id};
    memcpy(resp, &o, sizeof o);
    if (rlen > resp_cap) rlen = resp_cap;
    return rlen;
}

static void notify(HvVirtio *v, int q) {
    HvVirtioGpu *g = v->dev;
    if (!g) return;
    /* Four vCPUs may ring the control and cursor queues at the same time. The
       descriptor state, the response buffer and the used-ring bookkeeping are
       all per-device, so the whole pass runs under the device lock and keeps its
       working buffers on the stack: sharing them corrupts the used ring and the
       guest faults later at raised IRQL inside ntoskrnl. */
    HvVirtqElem e;
    uint8_t resp[HDR + 8 + 1024];
    int any = 0;

    pthread_mutex_lock(&g->mu);
    if (q == CURSORQ) {
        int rc;
        while ((rc = hv_virtq_pop(v, q, &e)) != 0) {
            if (rc < 0) {
                /* A broken chain must be handed back, not dropped: a lost head
                   leaves the driver waiting forever, which ends in a TDR, a
                   device reset loop and finally a bugcheck. */
                g->ring_err++;
                hv_virtq_push(v, q, &e, 0);
                any = 1;
                continue;
            }
            uint8_t req[HDR + 32];
            memset(req, 0, sizeof req);
            uint32_t got = hv_virtq_read(v, &e, 0, req, sizeof req);
            GpuHdr h;
            memcpy(&h, req, sizeof h);
            GpuHdr o = {.type = got < HDR ? RESP_ERR_UNSPEC : RESP_OK_NODATA,
                        .flags = h.flags & FLAG_FENCE,
                        .fence_id = (h.flags & FLAG_FENCE) ? h.fence_id : 0,
                        .ctx_id = h.ctx_id};
            memcpy(resp, &o, sizeof o);
            uint32_t n = hv_virtq_write(v, &e, 0, resp, (uint32_t)sizeof o);
            hv_virtq_push(v, q, &e, n);
            any = 1;
        }
    } else {
        int rc;
        while ((rc = hv_virtq_pop(v, q, &e)) != 0) {
            if (rc < 0) {
                g->ring_err++;
                GpuHdr o = {.type = RESP_ERR_UNSPEC};
                memcpy(resp, &o, sizeof o);
                uint32_t n = hv_virtq_write(v, &e, 0, resp, (uint32_t)sizeof o);
                hv_virtq_push(v, q, &e, n);
                any = 1;
                continue;
            }
            uint32_t n = handle2d(g, &e, resp, sizeof resp);
            n = hv_virtq_write(v, &e, 0, resp, n);
            hv_virtq_push(v, q, &e, n);
            any = 1;
        }
    }
    pthread_mutex_unlock(&g->mu);

    if (any) hv_virtio_interrupt_q(v, q);
}

static void config_write(HvVirtio *v, uint32_t off, uint64_t val, unsigned size) {
    (void)size;
    if (off == 4) { /* events_clear */
        uint32_t ev;
        memcpy(&ev, v->config, 4);
        ev &= ~(uint32_t)val;
        memcpy(v->config, &ev, 4);
    }
}

static void on_reset(HvVirtio *v) {
    HvVirtioGpu *g = v->dev;
    if (!g) return;
    pthread_mutex_lock(&g->mu);
    g->resets++;
    LOG("device reset (#%u)\n", g->resets);
    drop_all(g);
    pthread_mutex_unlock(&g->mu);
}

HvVirtioGpu *hv_virtio_gpu_create(HvMachine *m, HvPcie *bus, HvFbDisplay *fb,
                                  uint32_t pref_w, uint32_t pref_h) {
    HvVirtioGpu *g = calloc(1, sizeof *g);
    if (!g) return NULL;
    HvVirtio *v = &g->vio;
    hv_virtio_init(v, m, 16, 0x038000, 2, F_EDID);
    v->pci.config[0x2e] = 0x00; /* SUBSYS_11001AF4, the ID viogpudo.inf matches */
    v->pci.config[0x2f] = 0x11;
    v->dev = g;
    v->trace_cfg = 1;
    v->notify = notify;
    v->config_write = config_write;
    v->on_reset = on_reset;
    /* viogpudo.inf sets MessageNumberLimit = 4 and refuses to start when fewer
       vectors are available (Code 43, no command ever sent). config vector plus
       one per queue covers that. WINIOS_GPU_MSIX=0 keeps the device on legacy
       line interrupts, which separates interrupt problems from data problems. */
    const char *msix = getenv("WINIOS_GPU_MSIX");
    if (!msix || strcmp(msix, "0") != 0) hv_virtio_enable_msix(v, 4);
    g->fb = fb;
    pthread_mutex_init(&g->mu, NULL);
    g->pref_w = (pref_w >= 640 && pref_w <= MAX_DIM) ? pref_w : 1024;
    g->pref_h = (pref_h >= 480 && pref_h <= MAX_DIM) ? pref_h : 768;
    uint32_t cfg[4] = {0, 0, 1, 0}; /* events_read, events_clear, num_scanouts, num_capsets */
    memcpy(v->config, cfg, sizeof cfg);
    v->config_len = sizeof cfg;
    hv_pcie_attach(bus, &v->pci);
    fprintf(stderr, "winvm: virtio-gpu (2D) attached, preferred %ux%u\n", g->pref_w, g->pref_h);
    return g;
}

int hv_virtio_gpu_describe(HvVirtioGpu *g, char *buf, unsigned len) {
    if (!g || !buf || !len) return -1;
    pthread_mutex_lock(&g->mu);
    HvVgpuRes *r = find_res(g, g->scanout_res);
    int n = snprintf(buf, len,
                     "gpu2d: resets=%u driver_ok=%d scanout=%ux%u pref=%ux%u cmds=%llu flushes=%llu msix=%d feat=%llx/%llx status=%u cnt=%llu/%llu/%llu/%llu/%llu err=%llu",
                     g->resets, (g->vio.status & 4) != 0, r ? r->width : 0, r ? r->height : 0,
                     g->pref_w, g->pref_h, (unsigned long long)g->cmds,
                     (unsigned long long)g->flushes, hv_pci_msix_enabled(&g->vio.pci),
                     (unsigned long long)g->vio.features,
                     (unsigned long long)g->vio.driver_features,
                     (unsigned)g->vio.status,
                     (unsigned long long)g->c_create, (unsigned long long)g->c_unref,
                     (unsigned long long)g->c_attach, (unsigned long long)g->c_detach,
                     (unsigned long long)g->c_scanout,
                     (unsigned long long)g->ring_err);
    /* command trace: oldest first, as type:response pairs */
    uint32_t shown = g->hist_n < 10 ? g->hist_n : 10;
    if ((unsigned)n < len) n += snprintf(buf + n, len - (unsigned)n, " hist=");
    for (uint32_t i = 0; i < shown && (unsigned)n < len; i++) {
        uint32_t slot = (g->hist_n - shown + i) % 10;
        n += snprintf(buf + n, len - (unsigned)n, "%s%x:%x", i ? "," : "",
                      g->hist_type[slot], g->hist_resp[slot]);
    }
    if ((unsigned)n < len) {
        n += snprintf(buf + n, len - (unsigned)n, " last=");
        uint32_t cnt = g->hist_n < 4 ? g->hist_n : 4;
        for (uint32_t i = 0; i < cnt && (unsigned)n < len; i++) {
            uint32_t k = (g->hist_n - cnt + i) % 4;
            n += snprintf(buf + n, len - (unsigned)n, "%s%x:%x", i ? "," : "",
                          g->last_type[k], g->last_res[k]);
        }
    }
    if ((unsigned)n < len) {
        n += snprintf(buf + n, len - (unsigned)n, " cfg=");
        uint32_t c = g->vio.cfg_n < 8 ? g->vio.cfg_n : 8;
        for (uint32_t i = 0; i < c && (unsigned)n < len; i++) {
            uint32_t k = (g->vio.cfg_n - c + i) % 8;
            n += snprintf(buf + n, len - (unsigned)n, "%s%x=%x", i ? "," : "",
                          g->vio.cfg_off[k], g->vio.cfg_val[k]);
        }
    }
    if ((unsigned)n < len) {
        n += snprintf(buf + n, len - (unsigned)n, " unk=");
        int wrote = 0;
        for (int i = 0; i < 4 && (unsigned)n < len; i++) {
            if (!g->unk_count[i]) continue;
            n += snprintf(buf + n, len - (unsigned)n, "%s%x:%u", wrote++ ? "," : "",
                          g->unk_type[i], g->unk_count[i]);
        }
        if (!wrote && (unsigned)n < len) n += snprintf(buf + n, len - (unsigned)n, "-");
    }
    pthread_mutex_unlock(&g->mu);
    return n;
}
