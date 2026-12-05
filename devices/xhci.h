#ifndef HENGEVM_XHCI_H
#define HENGEVM_XHCI_H

#include <pthread.h>

#include "pcie.h"

/* xHCI 1.0 USB host controller (MSI-X + INTx) with:
   - Port 1: USB HID Boot Keyboard
   - Port 2: composite HID device: absolute mouse (report ID 1) and a Windows
     touch screen (report ID 2, 5 contacts; feature report ID 3 = max contacts).
     Both live in one device so Windows enumerates it like the working pointer.
   Zero guest drivers required in EDK2 UEFI or Windows 11 ARM64. */
#define HV_XHCI_SLOTS 8
#define HV_XHCI_PORTS 2
#define HV_XHCI_INTRS 4
#define HV_XHCI_EPS 32 /* device context index 1..31 */
#define HV_XHCI_REPORTS 256

/* Port 2 touch report (32 bytes, byte-aligned): [report id 2][contact count]
 * then five Finger collections of (contact id, tip switch, x lo/hi, y lo/hi).
 * A lifted contact stays in the report for one report with tip switch = 0
 * (count still includes it) so Windows sees the release; it is dropped on
 * the next event. */
#define HV_XHCI_TOUCH_MAX_CONTACTS 5
#define HV_XHCI_TAB_REPORT_LEN 7   /* report ID + 6 mouse bytes */
#define HV_XHCI_TOUCH_REPORT_LEN (2 + 6 * HV_XHCI_TOUCH_MAX_CONTACTS)

typedef struct HvXhciRing {
    uint64_t dequeue; /* guest PA of the next TRB */
    int ccs;          /* consumer cycle state */
} HvXhciRing;

typedef struct HvXhciSlot {
    int used;
    int port;         /* 1 = keyboard, 2 = tablet, 3 = touch */
    int configured;
    uint8_t protocol; /* 0 = boot, 1 = report */
    uint8_t idle;
    HvXhciRing ep[HV_XHCI_EPS];
    int ep_running[HV_XHCI_EPS];
} HvXhciSlot;

typedef struct HvXhci {
    HvPciDev pci;
    HvMachine *m;
    /* operational */
    uint32_t usbcmd, usbsts, dnctrl, config;
    uint64_t dcbaap;
    HvXhciRing cmd;
    int cmd_running;
    uint32_t portsc[HV_XHCI_PORTS];
    /* interrupters and their event rings */
    struct HvXhciIntr {
        uint32_t iman, imod, erstsz;
        uint64_t erstba, erdp;
        uint64_t seg_base;
        uint32_t seg_size, seg_index, index;
        int pcs;
    } intr[HV_XHCI_INTRS];

    HvXhciSlot slots[HV_XHCI_SLOTS + 1];
    int kbd_slot;
    int tab_slot;
    int touch_slot;

    pthread_mutex_t mu;
    /* Port 1 keyboard reports (8 bytes each) */
    uint8_t reports[HV_XHCI_REPORTS][8];
    uint32_t rhead, rtail;
    uint8_t state[8];
    /* Port 2 mouse reports (7 bytes: report ID, buttons, x_lo, x_hi, y_lo, y_hi, wheel) */
    uint8_t tab_reports[HV_XHCI_REPORTS][HV_XHCI_TAB_REPORT_LEN];
    uint32_t thead, ttail;
    uint8_t tab_state[HV_XHCI_TAB_REPORT_LEN];
    /* Touch frames on the same composite device (HV_XHCI_TOUCH_REPORT_LEN bytes each) */
    uint8_t tch_reports[HV_XHCI_REPORTS][HV_XHCI_TOUCH_REPORT_LEN];
    uint32_t tch_head, tch_tail;
    uint8_t tch_state[HV_XHCI_TOUCH_REPORT_LEN];
    uint8_t tch_ids[HV_XHCI_TOUCH_MAX_CONTACTS];
    uint8_t tch_present[HV_XHCI_TOUCH_MAX_CONTACTS]; /* slot in report */
    uint8_t tch_tip[HV_XHCI_TOUCH_MAX_CONTACTS];     /* tip switch */
    uint8_t tch_lifted[HV_XHCI_TOUCH_MAX_CONTACTS];  /* got its release report */
    int tch_x[HV_XHCI_TOUCH_MAX_CONTACTS];
    int tch_y[HV_XHCI_TOUCH_MAX_CONTACTS];

    uint64_t delivered;
    uint64_t tch_queued;   /* touch frames handed to the guest queue */
    uint64_t tch_delivered;/* touch frames actually transferred */
    uint64_t ctl_requests; /* EP0 requests served on the composite port */
} HvXhci;

HvXhci *hv_xhci_create(HvMachine *m, HvPcie *bus);
/* Any thread: HID usage page 7 key down/up (e.g. 4 = A; 0xe0-0xe7 modifiers). */
void hv_xhci_key(HvXhci *x, uint8_t usage, int down);
/* Any thread: Linux input key code down/up. */
void hv_xhci_key_linux(HvXhci *x, uint16_t code, int down);
/* Any thread: USB HID Absolute Tablet event (x, y in 0..32767; buttons bit0=L, bit1=R, bit2=M; wheel -127..127). */
void hv_xhci_tablet(HvXhci *x, int abs_x, int abs_y, uint8_t buttons, int8_t wheel);
/* Any thread: USB HID Digitizer Touch Screen contact event. x_norm/y_norm in
 * [0.0, 1.0] mapped to 0..32767; contact_id 1..HV_XHCI_TOUCH_MAX_CONTACTS;
 * down = contact touched (1) or lifted (0). Windows-native HID touch. */
void hv_xhci_touch(HvXhci *x, uint32_t contact_id, int down, double x_norm, double y_norm);
/* CPU thread: hand waiting keyboard, tablet & touch reports to the guest. */
void hv_xhci_poll(HvXhci *x);
/* Diagnostics: touch frames queued/delivered and EP0 request count. */
void hv_xhci_touch_stats(HvXhci *x, uint64_t *queued, uint64_t *delivered, uint64_t *ctl);

#endif
