// SPDX-License-Identifier: GPL-2.0
/*
 * ramboot: a minimal kexec for the stock Revue kernel.
 *
 * The stock Google TV kernel (2.6.35.14, i386) is built with CONFIG_KEXEC=n,
 * so there is no way to hand off to another kernel. This module supplies just
 * enough kexec to boot a plain 32-bit bzImage from RAM: uniprocessor, non-PAE,
 * no crashdump, no preserve-context.
 *
 * Char device /dev/ramboot, two ioctls that mirror sys_kexec_load and
 * reboot(LINUX_REBOOT_CMD_KEXEC):
 *   RAMBOOT_LOAD  stage segments + build the relocate page list
 *   RAMBOOT_EXEC  build the identity map, copy the relocate stub, jump
 *
 * The machine-dependent core is ported from arch/x86/kernel/machine_kexec_32.c
 * of the matching tree; relocate_kernel_32.S is that tree's file verbatim.
 *
 * STATUS: UNVERIFIED. Cannot run until the box is rooted. The LOAD/staging and
 * device plumbing are complete; the EXEC finalize (identity map + the call into
 * relocate_kernel) is marked TODO where it must mirror machine_kexec_32.c.
 * See ../../docs/BRINGUP.md.
 */
#include <linux/module.h>
#include <linux/miscdevice.h>
#include <linux/fs.h>
#include <linux/slab.h>
#include <linux/mm.h>
#include <linux/vmalloc.h>
#include <linux/uaccess.h>
#include <linux/kallsyms.h>
#include <linux/list.h>
#include <asm/page.h>

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("minimal kexec (RAM boot) for the CONFIG_KEXEC=n Revue kernel");

/* ---- userspace ABI (mirrors struct kexec_segment) ---- */
struct ramboot_segment {
	const void __user *buf;
	size_t bufsz;
	unsigned long mem;	/* physical destination, page aligned */
	size_t memsz;		/* page aligned */
};
struct ramboot_load {
	unsigned long entry;	/* physical entry to jump to (our shim) */
	unsigned int nr_segments;
	struct ramboot_segment __user *segments;
};
#define RAMBOOT_IOC_MAGIC 'R'
#define RAMBOOT_LOAD _IOW(RAMBOOT_IOC_MAGIC, 1, struct ramboot_load)
#define RAMBOOT_EXEC _IO(RAMBOOT_IOC_MAGIC, 2)

/* ---- relocate page-list control words (from include/linux/kexec.h) ---- */
#define IND_DESTINATION 0x1
#define IND_INDIRECTION 0x2
#define IND_DONE	0x4
#define IND_SOURCE	0x8

/* relocate_kernel from relocate_kernel_32.S (copied from the stock tree). */
extern const unsigned char relocate_kernel[];
extern const unsigned char relocate_kernel_end[];
typedef asmlinkage unsigned long (*relocate_fn)(unsigned long indirection_page,
	unsigned long control_page, unsigned long start_address,
	unsigned int has_pae, unsigned int preserve_context);

/* resolved from kallsyms at load (exported-symbol-free path) */
static void (*p_machine_shutdown)(void);

/* ---- single in-flight image (serialized by the fops) ---- */
static DEFINE_MUTEX(ramboot_lock);
static bool image_loaded;
static unsigned long image_entry;

/* source pages we allocated, for teardown if the jump never happens */
struct src_page { struct list_head node; struct page *page; };
static LIST_HEAD(src_pages);

/* the relocate indirection list, as a chain of pages holding ulong entries */
static struct page *ind_head;		/* first list page */
static unsigned long *ind_cur;		/* write cursor in the current list page */
static unsigned long ind_left;		/* entries left in the current list page */
static struct page *ind_tail_page;	/* current list page */

static void image_free(void)
{
	struct src_page *sp, *tmp;

	list_for_each_entry_safe(sp, tmp, &src_pages, node) {
		list_del(&sp->node);
		__free_page(sp->page);
		kfree(sp);
	}
	/* ind list pages are themselves tracked as src pages above if we add
	 * them there; keep this simple and free the head chain separately if
	 * not. (TODO: unify tracking.) */
	ind_head = ind_tail_page = NULL;
	ind_cur = NULL;
	ind_left = 0;
	image_loaded = false;
}

/* Append one entry to the relocate list, chaining a new list page via
 * IND_INDIRECTION when the current one fills. Entries hold physical addresses,
 * which is what the stub consumes. */
static int ind_push(unsigned long entry)
{
	if (!ind_cur || ind_left == 0) {
		struct page *p = alloc_page(GFP_KERNEL);
		struct src_page *sp;

		if (!p)
			return -ENOMEM;
		sp = kmalloc(sizeof(*sp), GFP_KERNEL);
		if (!sp) { __free_page(p); return -ENOMEM; }
		sp->page = p;
		list_add(&sp->node, &src_pages);

		if (ind_cur) {
			/* link previous page to this one, leaving room for the
			 * IND_INDIRECTION word we are about to write. */
			*ind_cur = page_to_phys(p) | IND_INDIRECTION;
		} else {
			ind_head = p;
		}
		ind_tail_page = p;
		ind_cur = page_address(p);
		/* one slot reserved at the end for a possible chain word */
		ind_left = (PAGE_SIZE / sizeof(unsigned long)) - 1;
	}
	*ind_cur++ = entry;
	ind_left--;
	return 0;
}

static long ramboot_do_load(struct ramboot_load __user *uarg)
{
	struct ramboot_load ld;
	unsigned int i;
	int ret = 0;

	if (image_loaded)
		return -EBUSY;
	if (copy_from_user(&ld, uarg, sizeof(ld)))
		return -EFAULT;
	if (ld.nr_segments == 0 || ld.nr_segments > 16)
		return -EINVAL;

	for (i = 0; i < ld.nr_segments; i++) {
		struct ramboot_segment seg;
		unsigned long off;

		if (copy_from_user(&seg, &ld.segments[i], sizeof(seg))) {
			ret = -EFAULT; goto fail;
		}
		if ((seg.mem & ~PAGE_MASK) || (seg.memsz & ~PAGE_MASK) ||
		    seg.bufsz > seg.memsz) {
			ret = -EINVAL; goto fail;
		}

		/* destination marker, then one source page per page of memsz */
		ret = ind_push((seg.mem & PAGE_MASK) | IND_DESTINATION);
		if (ret) goto fail;

		for (off = 0; off < seg.memsz; off += PAGE_SIZE) {
			struct page *p = alloc_page(GFP_KERNEL);
			struct src_page *sp;
			void *dst;
			size_t chunk;

			if (!p) { ret = -ENOMEM; goto fail; }
			sp = kmalloc(sizeof(*sp), GFP_KERNEL);
			if (!sp) { __free_page(p); ret = -ENOMEM; goto fail; }
			sp->page = p;
			list_add(&sp->node, &src_pages);

			dst = page_address(p);
			chunk = 0;
			if (off < seg.bufsz) {
				chunk = min_t(size_t, PAGE_SIZE, seg.bufsz - off);
				if (copy_from_user(dst, seg.buf + off, chunk)) {
					ret = -EFAULT; goto fail;
				}
			}
			if (chunk < PAGE_SIZE)
				memset(dst + chunk, 0, PAGE_SIZE - chunk);

			ret = ind_push(page_to_phys(p) | IND_SOURCE);
			if (ret) goto fail;
		}
	}

	ret = ind_push(IND_DONE);
	if (ret) goto fail;

	image_entry = ld.entry;
	image_loaded = true;
	return 0;
fail:
	image_free();
	return ret;
}

static void ramboot_do_exec(void)
{
	relocate_fn relocate;
	struct page *control;
	unsigned long control_phys, ind_phys;

	if (!image_loaded)
		return;

	control = alloc_page(GFP_KERNEL);
	if (!control)
		return;
	control_phys = page_to_phys(control);
	ind_phys = page_to_phys(ind_head);

	/* copy the relocate stub into the control page */
	memcpy(page_address(control), relocate_kernel,
	       relocate_kernel_end - relocate_kernel);
	relocate = (relocate_fn)page_address(control);

	/*
	 * TODO (the remaining port from machine_kexec_32.c):
	 *  1. Build the temporary identity page tables (kexec_pgd / kexec_pmd /
	 *     kexec_pte) that map the control page phys == virt, and set
	 *     page_list[PA_PGD] etc. the way machine_kexec() loads them before
	 *     the call. Non-PAE, so a 2-level map.
	 *  2. set_pages_x / make the control page executable.
	 *  3. Quiesce: local_irq_disable(); if (p_machine_shutdown)
	 *     p_machine_shutdown();  (UP: no stop_other_cpus needed.)
	 *
	 * Once that is in place, the jump is:
	 *
	 *   local_irq_disable();
	 *   relocate(ind_phys, control_phys, image_entry,
	 *            0 ,  // has_pae = 0
	 *            0);  // preserve_context = 0  (does not return)
	 *
	 * Until the idmap is built, do NOT call relocate: it would run with the
	 * stock page tables and fault. Left unconnected on purpose.
	 */
	(void)relocate; (void)control_phys; (void)ind_phys;
	pr_warn("ramboot: EXEC finalize not yet wired (idmap port pending); see BRINGUP.md\n");
	__free_page(control);
}

static long ramboot_ioctl(struct file *f, unsigned int cmd, unsigned long arg)
{
	long ret;

	if (mutex_lock_interruptible(&ramboot_lock))
		return -EINTR;
	switch (cmd) {
	case RAMBOOT_LOAD:
		ret = ramboot_do_load((struct ramboot_load __user *)arg);
		break;
	case RAMBOOT_EXEC:
		ramboot_do_exec();	/* returns only on failure */
		ret = -EIO;
		break;
	default:
		ret = -ENOTTY;
	}
	mutex_unlock(&ramboot_lock);
	return ret;
}

static const struct file_operations ramboot_fops = {
	.owner = THIS_MODULE,
	.unlocked_ioctl = ramboot_ioctl,
};
static struct miscdevice ramboot_dev = {
	.minor = MISC_DYNAMIC_MINOR,
	.name = "ramboot",
	.fops = &ramboot_fops,
};

static int __init ramboot_init(void)
{
	p_machine_shutdown = (void *)kallsyms_lookup_name("machine_shutdown");
	if (!p_machine_shutdown)
		pr_warn("ramboot: machine_shutdown not found; continuing\n");
	return misc_register(&ramboot_dev);
}

static void __exit ramboot_exit(void)
{
	misc_deregister(&ramboot_dev);
	mutex_lock(&ramboot_lock);
	image_free();
	mutex_unlock(&ramboot_lock);
}
module_init(ramboot_init);
module_exit(ramboot_exit);
