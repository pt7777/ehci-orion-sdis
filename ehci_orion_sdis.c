// SPDX-License-Identifier: GPL-2.0
/*
 * ehci_orion_sdis - set USB_MODE[4] (SDIS, "streaming disable") on Marvell
 * Orion EHCI controllers (88F6281 / Kirkwood class, Device Tree boot).
 *
 * Marvell erratum GL# USB-5 asks for SDIS after every controller reset.
 * drivers/usb/host/ehci-orion.c has that write in orion_usb_phy_v1_setup(),
 * but on Device Tree systems phy_version is EHCI_PHY_NA and the function is
 * never called, so the bit stays 0.  With SDIS=0 a USB 2.0 disk behind a hub
 * showed "DataBufferErr" on bulk OUT transfers and was dropped after 6-75 GB
 * of writing; with SDIS=1 no DataBufferErr and no drop were seen.
 *
 * The module does not map anything itself.  It uses the mapping of the bound
 * orion-ehci driver (hcd->regs) and touches it only while that mapping is
 * guaranteed to exist:
 *  - USB_DEVICE_ADD notifier: runs inside the probe of the reported device,
 *    with its device lock held by the driver core; the controller cannot be
 *    removed before that probe returns.  The lock is not taken again here.
 *  - scan at load time and "recheck": usb_lock_device(root hub) and a check
 *    for USB_STATE_NOTATTACHED.  usb_disconnect() of the root hub marks it
 *    NOTATTACHED and then needs the same lock, and usb_remove_hcd() (and with
 *    it the devm unmapping after ->remove) can only finish after that.
 *
 * SDIS is written only when the bus has no device besides hubs (no bulk
 * traffic can be running).  Otherwise the module only warns.  SDIS is never
 * cleared; unloading leaves it set.
 */
#define pr_fmt(fmt) KBUILD_MODNAME ": " fmt

#include <linux/bits.h>
#include <linux/device.h>
#include <linux/io.h>
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/moduleparam.h>
#include <linux/mutex.h>
#include <linux/notifier.h>
#include <linux/of.h>
#include <linux/string.h>
#include <linux/timekeeping.h>
#include <linux/usb.h>
#include <linux/usb/hcd.h>

/*
 * Offset from the start of the controller's MMIO window (hcd->regs), the same
 * base that wrl()/rdl() in drivers/usb/host/ehci-orion.c use.  Do NOT turn
 * this into an offset from ehci->regs: ehci-orion sets
 * ehci->caps = hcd->regs + 0x100 and the operational registers follow the
 * capability registers, so ehci->regs + 0x1a8 is a different register.
 */
#define SDIS_USB_MODE		0x1a8
#define SDIS_USB_MODE_MASK	GENMASK(1, 0)
#define SDIS_USB_MODE_HOST	0x3
#define SDIS_USB_MODE_SDIS	BIT(4)

#define SDIS_DRV_NAME		"orion-ehci"
#define SDIS_MAX_CTRL		4

enum sdis_src { SDIS_SRC_RH, SDIS_SRC_SCAN, SDIS_SRC_CHILD, SDIS_SRC_RECHECK };

static const char * const sdis_src_name[] = {
	[SDIS_SRC_RH] = "rh",
	[SDIS_SRC_SCAN] = "scan",
	[SDIS_SRC_CHILD] = "child",
	[SDIS_SRC_RECHECK] = "recheck",
};

struct sdis_ctrl {
	char name[32];
	u32 val;
	enum sdis_src src;
	time64_t when;
	bool gone;
	bool warned;
};

static struct sdis_ctrl sdis_ctrls[SDIS_MAX_CTRL];
static unsigned int sdis_nctrls;
static bool sdis_full_warned;
static bool sdis_ready;
static DEFINE_MUTEX(sdis_mutex);	/* sdis_ctrls, read-modify-write of USB_MODE */

static bool enable = true;
module_param(enable, bool, 0444);
MODULE_PARM_DESC(enable, "1 (default): set SDIS; 0: only read it. Load time only.");

static bool sdis_is_orion(struct usb_bus *bus)
{
	struct device *ctrl = bus->controller;
	struct usb_hcd *hcd = bus_to_hcd(bus);

	if (!ctrl || !ctrl->driver || strcmp(ctrl->driver->name, SDIS_DRV_NAME))
		return false;
	if (!ctrl->of_node ||
	    !of_device_is_compatible(ctrl->of_node, "marvell,orion-ehci"))
		return false;
	/* other SoCs that use or fall back to the same driver: not touched */
	if (of_device_is_compatible(ctrl->of_node, "marvell,armada-3700-ehci") ||
	    of_device_is_compatible(ctrl->of_node, "marvell,ac5-ehci"))
		return false;
	return hcd->regs && hcd->rsrc_len >= SDIS_USB_MODE + 4;
}

/* caller holds sdis_mutex */
static struct sdis_ctrl *sdis_entry(struct device *ctrl)
{
	unsigned int i;

	for (i = 0; i < sdis_nctrls; i++)
		if (!strcmp(sdis_ctrls[i].name, dev_name(ctrl)))
			return &sdis_ctrls[i];
	if (sdis_nctrls == SDIS_MAX_CTRL) {
		if (!sdis_full_warned)
			pr_warn("%s: more than %d controllers, ignored\n",
				dev_name(ctrl), SDIS_MAX_CTRL);
		sdis_full_warned = true;
		return NULL;
	}
	strscpy(sdis_ctrls[sdis_nctrls].name, dev_name(ctrl),
		sizeof(sdis_ctrls[0].name));
	return &sdis_ctrls[sdis_nctrls++];
}

struct sdis_count {
	struct usb_bus *bus;
	unsigned int nonhub;
};

/*
 * Counts devices on the bus that are not hubs.  Hubs that report their class
 * only in the interface are recognised by maxchild (set by the hub driver
 * before USB_DEVICE_ADD).  A device that is being removed is still counted,
 * which only makes the decision more careful.
 */
static int sdis_count_fn(struct usb_device *udev, void *data)
{
	struct sdis_count *c = data;

	if (udev->bus != c->bus || !udev->parent)
		return 0;
	if (udev->descriptor.bDeviceClass == USB_CLASS_HUB || udev->maxchild > 0)
		return 0;
	c->nonhub++;
	return 0;
}

/*
 * Reads USB_MODE and sets SDIS if allowed.  The caller guarantees that
 * hcd->regs is mapped (see the comment at the top of the file).
 *
 * The device count and the write are not atomic: a device enumerated behind
 * another hub in between can see the write during its control transfers.
 * Bulk (mass storage) traffic cannot have started at that point.
 */
static void sdis_check_bus(struct usb_bus *bus, enum sdis_src src)
{
	struct usb_hcd *hcd = bus_to_hcd(bus);
	struct device *ctrl = bus->controller;
	void __iomem *reg = hcd->regs + SDIS_USB_MODE;
	struct sdis_count c = { .bus = bus };
	const char *sname = sdis_src_name[src];
	struct sdis_ctrl *e;
	u32 v, nv;

	usb_for_each_dev(&c, sdis_count_fn);

	mutex_lock(&sdis_mutex);
	e = sdis_entry(ctrl);
	if (!e)
		goto out;

	v = readl(reg);
	e->val = v;
	e->src = src;
	e->when = ktime_get_boottime_seconds();
	e->gone = false;

	if (v & SDIS_USB_MODE_SDIS) {
		e->warned = false;
		if (src == SDIS_SRC_CHILD)
			pr_debug("%s: USB_MODE 0x%08x (SDIS=1, %s)\n",
				 dev_name(ctrl), v, sname);
		else
			pr_info("%s: USB_MODE 0x%08x (SDIS=1, %s)\n",
				dev_name(ctrl), v, sname);
		goto out;
	}

	if (!enable) {
		pr_info("%s: USB_MODE 0x%08x (SDIS=0, %s), enable=0: not changed\n",
			dev_name(ctrl), v, sname);
		goto out;
	}

	if ((v & SDIS_USB_MODE_MASK) != SDIS_USB_MODE_HOST) {
		if (!e->warned || src == SDIS_SRC_RECHECK)
			pr_warn("%s: USB_MODE 0x%08x not in host mode, not changed (%s)\n",
				dev_name(ctrl), v, sname);
		e->warned = true;
		goto out;
	}

	if (src == SDIS_SRC_RECHECK || c.nonhub) {
		if (!e->warned || src == SDIS_SRC_RECHECK)
			pr_warn("%s: USB_MODE 0x%08x: SDIS=0 with %u active device(s) (%s), not changed; unmount, then unbind/bind %s\n",
				dev_name(ctrl), v, c.nonhub, sname, dev_name(ctrl));
		e->warned = true;
		goto out;
	}

	writel(v | SDIS_USB_MODE_SDIS, reg);
	nv = readl(reg);
	e->val = nv;
	if (nv & SDIS_USB_MODE_SDIS) {
		e->warned = false;
		pr_info("%s: USB_MODE 0x%08x -> 0x%08x (%s)\n",
			dev_name(ctrl), v, nv, sname);
	} else {
		e->warned = true;
		pr_warn("%s: USB_MODE 0x%08x -> 0x%08x (%s): SDIS did not stick\n",
			dev_name(ctrl), v, nv, sname);
	}
out:
	mutex_unlock(&sdis_mutex);
}

static void sdis_mark_gone(struct device *ctrl)
{
	unsigned int i;

	mutex_lock(&sdis_mutex);
	for (i = 0; i < sdis_nctrls; i++)
		if (!strcmp(sdis_ctrls[i].name, dev_name(ctrl)))
			sdis_ctrls[i].gone = true;
	mutex_unlock(&sdis_mutex);
}

static int sdis_notify(struct notifier_block *nb, unsigned long action,
		       void *data)
{
	struct usb_device *udev = data;
	struct usb_bus *bus = udev->bus;

	switch (action) {
	case USB_DEVICE_ADD:
		/*
		 * Called from usb_generic_driver_probe() of udev with its
		 * device lock held; do not take usb_lock_device() here.  For
		 * the root hub this runs in register_root_hub(), after
		 * ->reset and ->start and before any downstream device can be
		 * enumerated (hub_event() needs the root hub lock).
		 */
		if (!sdis_is_orion(bus))
			break;
		sdis_check_bus(bus, udev->parent ? SDIS_SRC_CHILD : SDIS_SRC_RH);
		break;
	case USB_DEVICE_REMOVE:
		if (!udev->parent)
			sdis_mark_gone(bus->controller);
		break;
	}
	return NOTIFY_OK;
}

static struct notifier_block sdis_nb = {
	.notifier_call = sdis_notify,
};

/*
 * usb_for_each_dev() holds only a reference on udev while calling us, no
 * lock, so taking the root hub lock here cannot invert the parent -> child
 * lock order of the USB core (nothing else is held).
 */
static int sdis_scan_fn(struct usb_device *udev, void *data)
{
	enum sdis_src src = *(enum sdis_src *)data;

	if (udev->parent)
		return 0;
	usb_lock_device(udev);
	if (udev->state != USB_STATE_NOTATTACHED && udev->bus->root_hub == udev &&
	    sdis_is_orion(udev->bus))
		sdis_check_bus(udev->bus, src);
	usb_unlock_device(udev);
	return 0;
}

static void sdis_scan(enum sdis_src src)
{
	unsigned int i;

	/* entries not seen in this pass stay marked as gone */
	mutex_lock(&sdis_mutex);
	for (i = 0; i < sdis_nctrls; i++)
		sdis_ctrls[i].gone = true;
	mutex_unlock(&sdis_mutex);

	usb_for_each_dev(&src, sdis_scan_fn);

	if (src == SDIS_SRC_RECHECK) {
		mutex_lock(&sdis_mutex);
		for (i = 0; i < sdis_nctrls; i++)
			if (sdis_ctrls[i].gone)
				pr_warn("%s: recheck: controller not present\n",
					sdis_ctrls[i].name);
		if (!sdis_nctrls)
			pr_warn("recheck: no %s controller found\n", SDIS_DRV_NAME);
		mutex_unlock(&sdis_mutex);
	}
}

static int sdis_state_get(char *buf, const struct kernel_param *kp)
{
	unsigned int i;
	int len = 0;

	mutex_lock(&sdis_mutex);
	if (!sdis_nctrls)
		len = scnprintf(buf, PAGE_SIZE, "none\n");
	for (i = 0; i < sdis_nctrls; i++) {
		struct sdis_ctrl *e = &sdis_ctrls[i];

		len += scnprintf(buf + len, PAGE_SIZE - len,
				 "%s 0x%08x sdis=%u %s %llds%s\n", e->name,
				 e->val, !!(e->val & SDIS_USB_MODE_SDIS),
				 sdis_src_name[e->src], (long long)e->when,
				 e->gone ? " gone" : "");
	}
	mutex_unlock(&sdis_mutex);
	return len;
}

static int sdis_state_set(const char *val, const struct kernel_param *kp)
{
	return -EPERM;
}

static const struct kernel_param_ops sdis_state_ops = {
	.set = sdis_state_set,
	.get = sdis_state_get,
};
module_param_cb(state, &sdis_state_ops, NULL, 0444);
MODULE_PARM_DESC(state, "Last USB_MODE value read per controller (no register access on read)");

static int sdis_recheck_set(const char *val, const struct kernel_param *kp)
{
	bool doit;
	int ret;

	ret = kstrtobool(val, &doit);
	if (ret)
		return ret;
	/* at load time the scan in sdis_init() does the same */
	if (doit && READ_ONCE(sdis_ready))
		sdis_scan(SDIS_SRC_RECHECK);
	return 0;
}

static const struct kernel_param_ops sdis_recheck_ops = {
	.set = sdis_recheck_set,
};
module_param_cb(recheck, &sdis_recheck_ops, NULL, 0200);
MODULE_PARM_DESC(recheck, "Write 1: read USB_MODE again (never writes it) and update state");

static int __init sdis_init(void)
{
	/* notifier first, then the scan: no gap in between */
	usb_register_notify(&sdis_nb);
	sdis_scan(SDIS_SRC_SCAN);
	WRITE_ONCE(sdis_ready, true);
	mutex_lock(&sdis_mutex);
	pr_info("loaded, enable=%d, %u controller(s) found\n", enable, sdis_nctrls);
	mutex_unlock(&sdis_mutex);
	return 0;
}

static void __exit sdis_exit(void)
{
	unsigned int i;

	usb_unregister_notify(&sdis_nb);
	mutex_lock(&sdis_mutex);
	for (i = 0; i < sdis_nctrls; i++)
		if (!sdis_ctrls[i].gone &&
		    (sdis_ctrls[i].val & SDIS_USB_MODE_SDIS))
			pr_info("%s: SDIS stays set; reboot with enable=0 to clear\n",
				sdis_ctrls[i].name);
	mutex_unlock(&sdis_mutex);
}

module_init(sdis_init);
module_exit(sdis_exit);

MODULE_DESCRIPTION("Set SDIS (erratum GL# USB-5) on Marvell Orion EHCI");
MODULE_LICENSE("GPL");
