// SPDX-License-Identifier: GPL-2.0
/*
 * ramboot: a minimal kexec for the stock Revue kernel.
 *
 * The stock Google TV kernel (2.6.35.14, i386) is built with CONFIG_KEXEC=n,
 * so it cannot hand off to another kernel. This module supplies just enough
 * kexec to boot a plain 32-bit bzImage from RAM: uniprocessor, no crashdump,
 * no preserve-context. It is compiled against the stock kernel's own config,
 * so the CONFIG_X86_PAE paths below match whatever that kernel actually runs.
 *
 * Char device /dev/ramboot, two ioctls mirroring sys_kexec_load and
 * reboot(LINUX_REBOOT_CMD_KEXEC):
 *   RAMBOOT_LOAD  stage segments + build the relocate indirection list
 *   RAMBOOT_EXEC  build the control-page identity map, copy the relocate stub,
 *                 and jump (does not return)
 *
 * The machine-dependent core is ported from arch/x86/kernel/machine_kexec_32.c
 * (GPL-2); relocate_kernel_32.S is that tree's file verbatim, linked in via
 * Kbuild. asm/kexec.h supplies PA_*, KEXEC_CONTROL_CODE_MAX_SIZE and the
 * relocate_kernel prototype.
 *
 * STATUS: UNVERIFIED. Cannot run until the box is rooted. The relocate jump is
 * unforgiving: watch netconsole the first time. See ../../docs/BRINGUP.md.
 *
 * KNOWN LIMITATION (LOAD): source/list pages are plain alloc_page() and are not
 * guaranteed to sit outside the destination physical ranges. Real kexec avoids
 * that with kimage_alloc_page(); porting it is the next hardening step. On a
 * 667 MB box with destinations at 0x100000 and high RAM, a collision is
 * possible and would corrupt the copy. Treat first boots as experiments.
 */
#include <linux/module.h>
#include <linux/miscdevice.h>
#include <linux/fs.h>
#include <linux/slab.h>
#include <linux/mm.h>
#include <linux/uaccess.h>
#include <linux/kallsyms.h>
#include <linux/list.h>
#include <asm/page.h>
#include <asm/pgtable.h>
#include <asm/pgalloc.h>
#include <asm/tlbflush.h>
#include <asm/desc.h>
#include <asm/cacheflush.h>
#include <asm/segment.h>
#include <asm/kexec.h>		/* PA_*, PAGES_NR, KEXEC_CONTROL_CODE_MAX_SIZE, relocate_kernel() */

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

/* relocate page-list control words (include/linux/kexec.h) */
#define IND_DESTINATION 0x1
#define IND_INDIRECTION 0x2
#define IND_DONE	0x4
#define IND_SOURCE	0x8

extern const unsigned char relocate_kernel[];
extern const unsigned char relocate_kernel_end[];

/* reload the data/stack segments, as machine_kexec_32.c does before the jump */
#define load_segments()					\
	asm volatile(					\
		"\tmovl %0,%%ds\n"			\
		"\tmovl %0,%%es\n"			\
		"\tmovl %0,%%fs\n"			\
		"\tmovl %0,%%gs\n"			\
		"\tmovl %0,%%ss\n"			\
		:: "a" (__KERNEL_DS) : "memory")

/* ---- single in-flight image, serialized by the fops ---- */
static DEFINE_MUTEX(ramboot_lock);
static bool image_loaded;
static unsigned long image_entry;

/* staging + indirection list pages, tracked for teardown */
struct kpage { struct list_head node; struct page *page; };
static LIST_HEAD(kept_pages);

static struct page *ind_head;		/* image->head equivalent */
static unsigned long *ind_cur;
static unsigned long ind_left;

/* control page + kexec page tables (allocated at EXEC, freed on failure) */
static struct page *control_page;
static struct page *swap_page;
static pgd_t *kx_pgd;
#ifdef CONFIG_X86_PAE
static pmd_t *kx_pmd0, *kx_pmd1;
#endif
static pte_t *kx_pte0, *kx_pte1;
static unsigned long page_list[PAGES_NR];

static struct page *keep_alloc(void)
{
	struct page *p = alloc_page(GFP_KERNEL);
	struct kpage *k;

	if (!p)
		return NULL;
	k = kmalloc(sizeof(*k), GFP_KERNEL);
	if (!k) { __free_page(p); return NULL; }
	k->page = p;
	list_add(&k->node, &kept_pages);
	return p;
}

static void image_free(void)
{
	struct kpage *k, *tmp;

	list_for_each_entry_safe(k, tmp, &kept_pages, node) {
		list_del(&k->node);
		__free_page(k->page);
		kfree(k);
	}
	ind_head = NULL; ind_cur = NULL; ind_left = 0;
	image_loaded = false;
}

/* append one physical entry to the relocate indirection list, chaining a new
 * list page via IND_INDIRECTION when the current one fills */
static int ind_push(unsigned long entry)
{
	if (!ind_cur || ind_left == 0) {
		struct page *p = keep_alloc();

		if (!p)
			return -ENOMEM;
		if (ind_cur)
			*ind_cur = page_to_phys(p) | IND_INDIRECTION;
		else
			ind_head = p;
		ind_cur = page_address(p);
		ind_left = (PAGE_SIZE / sizeof(unsigned long)) - 1; /* reserve 1 for the chain word */
	}
	*ind_cur++ = entry;
	ind_left--;
	return 0;
}

static long ramboot_do_load(struct ramboot_load __user *uarg)
{
	struct ramboot_load ld;
	unsigned int i;
	int ret;

	if (image_loaded)
		return -EBUSY;
	if (copy_from_user(&ld, uarg, sizeof(ld)))
		return -EFAULT;
	if (ld.nr_segments == 0 || ld.nr_segments > 16)
		return -EINVAL;

	for (i = 0; i < ld.nr_segments; i++) {
		struct ramboot_segment seg;
		unsigned long off;

		if (copy_from_user(&seg, &ld.segments[i], sizeof(seg))) { ret = -EFAULT; goto fail; }
		if ((seg.mem & ~PAGE_MASK) || (seg.memsz & ~PAGE_MASK) || seg.bufsz > seg.memsz) {
			ret = -EINVAL; goto fail;
		}

		ret = ind_push((seg.mem & PAGE_MASK) | IND_DESTINATION);
		if (ret) goto fail;

		for (off = 0; off < seg.memsz; off += PAGE_SIZE) {
			struct page *p = keep_alloc();
			void *dst;
			size_t chunk = 0;

			if (!p) { ret = -ENOMEM; goto fail; }
			dst = page_address(p);
			if (off < seg.bufsz) {
				chunk = min_t(size_t, PAGE_SIZE, seg.bufsz - off);
				if (copy_from_user(dst, seg.buf + off, chunk)) { ret = -EFAULT; goto fail; }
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

/* ---- machine_kexec_32.c port: control-page identity map ---- */

static void kx_set_one(pgd_t *pgd, pmd_t *pmd, pte_t *pte,
		       unsigned long vaddr, unsigned long paddr)
{
	pud_t *pud;

	pgd += pgd_index(vaddr);
#ifdef CONFIG_X86_PAE
	if (!(pgd_val(*pgd) & _PAGE_PRESENT))
		set_pgd(pgd, __pgd(__pa(pmd) | _PAGE_PRESENT));
#endif
	pud = pud_offset(pgd, vaddr);
	pmd = pmd_offset(pud, vaddr);
	if (!(pmd_val(*pmd) & _PAGE_PRESENT))
		set_pmd(pmd, __pmd(__pa(pte) | _PAGE_TABLE));
	pte = pte_offset_kernel(pmd, vaddr);
	set_pte(pte, pfn_pte(paddr >> PAGE_SHIFT, PAGE_KERNEL_EXEC));
}

static int kx_alloc_tables(void)
{
	kx_pgd = (pgd_t *)get_zeroed_page(GFP_KERNEL);
#ifdef CONFIG_X86_PAE
	kx_pmd0 = (pmd_t *)get_zeroed_page(GFP_KERNEL);
	kx_pmd1 = (pmd_t *)get_zeroed_page(GFP_KERNEL);
#endif
	kx_pte0 = (pte_t *)get_zeroed_page(GFP_KERNEL);
	kx_pte1 = (pte_t *)get_zeroed_page(GFP_KERNEL);
	if (!kx_pgd ||
#ifdef CONFIG_X86_PAE
	    !kx_pmd0 || !kx_pmd1 ||
#endif
	    !kx_pte0 || !kx_pte1)
		return -ENOMEM;
	return 0;
}

static void kx_free_tables(void)
{
	if (kx_pgd)  free_page((unsigned long)kx_pgd);
#ifdef CONFIG_X86_PAE
	if (kx_pmd0) free_page((unsigned long)kx_pmd0);
	if (kx_pmd1) free_page((unsigned long)kx_pmd1);
#endif
	if (kx_pte0) free_page((unsigned long)kx_pte0);
	if (kx_pte1) free_page((unsigned long)kx_pte1);
	kx_pgd = NULL; kx_pte0 = kx_pte1 = NULL;
#ifdef CONFIG_X86_PAE
	kx_pmd0 = kx_pmd1 = NULL;
#endif
}

static void kx_prepare_tables(void *control)
{
	pmd_t *pmd = NULL;
#ifdef CONFIG_X86_PAE
	pmd = kx_pmd0;
#endif
	kx_set_one(kx_pgd, pmd, kx_pte0, (unsigned long)control, __pa(control));
#ifdef CONFIG_X86_PAE
	pmd = kx_pmd1;
#endif
	kx_set_one(kx_pgd, pmd, kx_pte1, __pa(control), __pa(control));
}

static void ramboot_do_exec(void)
{
	unsigned long (*relocate)(unsigned long, unsigned long, unsigned long,
				  unsigned int, unsigned int);
	void *control;
	struct desc_ptr null_desc = { 0, (unsigned long)phys_to_virt(0) };

	if (!image_loaded)
		return;

	control_page = alloc_page(GFP_KERNEL);
	swap_page = alloc_page(GFP_KERNEL);
	if (!control_page || !swap_page || kx_alloc_tables())
		goto out;
	control = page_address(control_page);

	kx_prepare_tables(control);
	memcpy(control, relocate_kernel, KEXEC_CONTROL_CODE_MAX_SIZE);
	relocate = (void *)control;

	page_list[PA_CONTROL_PAGE] = __pa(control);
	page_list[VA_CONTROL_PAGE] = (unsigned long)control;
	page_list[PA_PGD] = __pa(kx_pgd);
	page_list[PA_SWAP_PAGE] = page_to_pfn(swap_page) << PAGE_SHIFT;

	/* quiesce; UP, so no other CPUs to stop */
	local_irq_disable();
	load_segments();
	load_gdt(&null_desc);
	load_idt(&null_desc);

	/* does not return on success */
	relocate((unsigned long)page_to_phys(ind_head),
		 (unsigned long)page_list,
		 image_entry,
		 cpu_has_pae,
		 0 /* preserve_context */);

	/* only here if the jump failed */
	local_irq_enable();
out:
	kx_free_tables();
	if (swap_page) { __free_page(swap_page); swap_page = NULL; }
	if (control_page) { __free_page(control_page); control_page = NULL; }
	pr_err("ramboot: EXEC returned (jump failed); see BRINGUP.md\n");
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
		ramboot_do_exec();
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
	BUILD_BUG_ON(PAGES_NR < 4);
	if (relocate_kernel_end - relocate_kernel > KEXEC_CONTROL_CODE_MAX_SIZE)
		pr_warn("ramboot: relocate stub larger than control code max\n");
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
