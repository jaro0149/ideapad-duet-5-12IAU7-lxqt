// SPDX-License-Identifier: GPL-2.0-only
/*
 * Lenovo Duet 5 BT Folio (keyboard cover of the IdeaPad Duet 5 12IAU7) over
 * Bluetooth LE.
 *
 * The folio's HID report map is longer than the 512 bytes the Bluetooth
 * HID-over-GATT spec allows. BlueZ stops every long GATT read at 512 bytes
 * (src/shared/gatt-client.c, BT_ATT_MAX_VALUE_LEN), so the kernel receives a
 * descriptor that ends in the middle of an item ("item fetching failed at
 * offset 511/512") and creates no input device: keys do nothing.
 *
 * The first 244 bytes are complete top-level collections:
 *   report 1  keyboard (11-byte input report), LEDs, keyboard feature
 *   report 2  touchpad as a mouse: buttons, X/Y, wheel, AC Pan
 *   report 3  consumer control (media keys)
 *   report 4  system control (power/sleep/wake)
 *   0x54, 0xc4 vendor feature reports
 * After that come vendor-defined collections that are cut off. This program
 * keeps only the complete part, so the kernel can parse it.
 *
 * It only touches a descriptor of exactly 512 bytes that starts and ends
 * (at byte 244) as expected: if BlueZ ever passes the whole map, nothing
 * changes.
 */

#include "vmlinux.h"
#include "hid_bpf.h"
#include "hid_bpf_helpers.h"
#include <bpf/bpf_tracing.h>

#define VID_LENOVO		0x17EF
#define PID_DUET5_FOLIO		0x6139

#define TRUNCATED_RDESC_SIZE	512	/* what BlueZ hands over */
#define FIXED_RDESC_SIZE	244	/* end of the last complete collection */

HID_BPF_CONFIG(
	HID_DEVICE(BUS_BLUETOOTH, HID_GROUP_ANY, VID_LENOVO, PID_DUET5_FOLIO)
);

/* start of the descriptor: Usage Page (Generic Desktop), Usage (Keyboard),
 * Collection (Application), Report ID (1), ... */
static const __u8 rdesc_head[] = {
	0x05, 0x01, 0x09, 0x06, 0xa1, 0x01, 0x85, 0x01,
	0x15, 0x00, 0x25, 0x01, 0x05, 0x07, 0x1a, 0xe0,
};

/* the 16 bytes before FIXED_RDESC_SIZE: end of the vendor collection with
 * Report ID (0xc4): ... Feature (Data,Var,Abs), End Collection */
static const __u8 rdesc_tail[] = {
	0xff, 0x09, 0x18, 0xa1, 0x01, 0x85, 0xc4, 0x09,
	0x11, 0x75, 0x08, 0x95, 0x01, 0xb1, 0x02, 0xc0,
};

static __always_inline bool is_truncated_folio_rdesc(const __u8 *data)
{
	return !__builtin_memcmp(data, rdesc_head, sizeof(rdesc_head)) &&
	       !__builtin_memcmp(data + FIXED_RDESC_SIZE - sizeof(rdesc_tail),
				 rdesc_tail, sizeof(rdesc_tail));
}

SEC(HID_BPF_RDESC_FIXUP)
int BPF_PROG(duet5_folio_fix_rdesc, struct hid_bpf_ctx *hctx)
{
	__u8 *data = hid_bpf_get_data(hctx, 0 /* offset */, 4096 /* size */);

	if (!data)
		return 0; /* EPERM check */

	if (hctx->size != TRUNCATED_RDESC_SIZE || !is_truncated_folio_rdesc(data))
		return 0;

	return FIXED_RDESC_SIZE;
}

HID_BPF_OPS(duet5_folio) = {
	.hid_rdesc_fixup = (void *)duet5_folio_fix_rdesc,
};

SEC("syscall")
int probe(struct hid_bpf_probe_args *ctx)
{
	/*
	 * Attach to the truncated descriptor. When udev runs this, the kernel
	 * has usually already failed to parse that descriptor and sysfs shows
	 * it as empty (0 bytes): attach then too. The fixup itself checks the
	 * original bytes before changing anything.
	 */
	ctx->retval = -EINVAL;
	if (ctx->rdesc_size == 0 ||
	    (ctx->rdesc_size == TRUNCATED_RDESC_SIZE &&
	     is_truncated_folio_rdesc(ctx->rdesc)))
		ctx->retval = 0;

	return 0;
}

char _license[] SEC("license") = "GPL";
