/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef WINVM_VIRTIO_GPU_H
#define WINVM_VIRTIO_GPU_H

#include <pthread.h>
#include <stdint.h>

#include "fb_display.h"
#include "virtio.h"

/* virtio-gpu 1.x, 2D subset (no virgl/3D). Enough for the Red Hat viogpudo
   Windows driver: display info + EDID, 2D resources with guest backing pages,
   scanout, transfer-to-host and flush. The pixels land in a host buffer that
   the existing Metal presenter shows instead of ramfb. */

#define HV_VGPU_MAX_RES 8

typedef struct HvVgpuBacking {
    uint64_t addr;
    uint32_t len;
} HvVgpuBacking;

typedef struct HvVgpuRes {
    uint32_t id, format, width, height, stride;
    uint8_t *pixels;              /* width*height*4 host buffer */
    HvVgpuBacking *backing;
    uint32_t nbacking;
} HvVgpuRes;

typedef struct HvVirtioGpu {
    HvVirtio vio;
    HvFbDisplay *fb;
    pthread_mutex_t mu;

    HvVgpuRes res[HV_VGPU_MAX_RES];
    uint32_t scanout_res;
    int shown;      /* override is live (a flushed frame exists) */

    uint32_t pref_w, pref_h;
    uint32_t resets;
    uint32_t info_w, info_h;
    uint64_t cmds, info_reqs, edid_reqs, flushes;
    uint64_t c_create, c_unref, c_attach, c_detach, c_scanout;
    uint64_t ring_err;   /* descriptor chains we had to fail instead of dropping */
    /* Command types we do not implement (answered with an error) and how often;
       a driver waiting on one of these dies right after it. */
    uint32_t unk_type[4], unk_count[4];
    /* Last few commands with the resource id they carried, kept separate from
       the long trace so it is never truncated. */
    uint32_t last_type[4], last_res[4];
    /* Last few control-queue commands and the response we gave, so a driver that
       fails to start can be traced from boot_status.txt alone. */
    uint32_t hist_type[10], hist_resp[10];
    uint32_t hist_n;
} HvVirtioGpu;

HvVirtioGpu *hv_virtio_gpu_create(HvMachine *m, HvPcie *bus, HvFbDisplay *fb,
                                  uint32_t pref_w, uint32_t pref_h);
int hv_virtio_gpu_describe(HvVirtioGpu *g, char *buf, unsigned len);

#endif
