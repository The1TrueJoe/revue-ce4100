// SPDX-License-Identifier: GPL-2.0
/*
 * ramboot-load: stage a 32-bit bzImage + initramfs into RAM through
 * /dev/ramboot and jump to it. Runs as root on the stock Revue (i386, 2.6.35,
 * Android/Bionic userspace); build static so it needs no on-box libc.
 *
 * It ports kexec-tools' i386 bzImage loader to the ramboot ioctls:
 *   - parse the bzImage boot protocol,
 *   - lay out kernel / initramfs / boot_params / cmdline / shim segments,
 *   - build boot_params (zero page) with cmdline, ramdisk and an e820 map,
 *   - RAMBOOT_LOAD then RAMBOOT_EXEC.
 *
 * The shim (emitted here, not a separate asm file) satisfies the 32-bit boot
 * protocol: %esi = boot_params, %ebp/%edi/%ebx = 0, jmp code32_start.
 *
 * STATUS: UNVERIFIED (cannot run until the box is rooted). See ../../docs/BRINGUP.md.
 *
 *   ramboot-load <bzImage> <initramfs.cpio.gz> ["cmdline..."]
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/stat.h>

#define PAGE_SIZE 4096UL
#define ROUND_UP(x, a) (((x) + (a) - 1) & ~((a) - 1))

/* ---- /dev/ramboot ABI (must match boot/ramboot/ramboot_main.c) ---- */
struct ramboot_segment { const void *buf; size_t bufsz; unsigned long mem; size_t memsz; };
struct ramboot_load { unsigned long entry; unsigned int nr_segments; struct ramboot_segment *segments; };
#define RAMBOOT_IOC_MAGIC 'R'
#define RAMBOOT_LOAD _IOW(RAMBOOT_IOC_MAGIC, 1, struct ramboot_load)
#define RAMBOOT_EXEC _IO(RAMBOOT_IOC_MAGIC, 2)

/* ---- bzImage setup_header offsets (Documentation/x86/boot.txt) ---- */
#define H_SETUP_SECTS   0x1f1   /* u8  */
#define H_HEADER_MAGIC  0x202   /* "HdrS" */
#define H_VERSION       0x206   /* u16 */
#define H_TYPE_LOADER   0x210   /* u8  */
#define H_LOADFLAGS     0x211   /* u8  */
#define H_CODE32_START  0x214   /* u32 */
#define H_RAMDISK_IMAGE 0x218   /* u32 */
#define H_RAMDISK_SIZE  0x21c   /* u32 */
#define H_CMD_LINE_PTR  0x228   /* u32 */
#define H_INIT_SIZE     0x260   /* u32 */
/* boot_params (zero page) offsets */
#define BP_E820_ENTRIES 0x1e8   /* u8  */
#define BP_E820_MAP     0x2d0   /* struct e820entry[128] */
#define LOADFLAG_LOADED_HIGH 0x01
#define E820_RAM 1

static uint8_t  rd8 (const uint8_t *p, unsigned o){ return p[o]; }
static uint16_t rd16(const uint8_t *p, unsigned o){ uint16_t v; memcpy(&v,p+o,2); return v; }
static uint32_t rd32(const uint8_t *p, unsigned o){ uint32_t v; memcpy(&v,p+o,4); return v; }
static void     wr8 (uint8_t *p, unsigned o, uint8_t v){ p[o]=v; }
static void     wr32(uint8_t *p, unsigned o, uint32_t v){ memcpy(p+o,&v,4); }

static void *slurp(const char *path, size_t *sz)
{
	int fd = open(path, O_RDONLY);
	struct stat st;
	void *buf;
	if (fd < 0 || fstat(fd, &st)) { perror(path); exit(1); }
	buf = malloc(st.st_size);
	if (!buf || read(fd, buf, st.st_size) != st.st_size) { perror("read"); exit(1); }
	close(fd);
	*sz = st.st_size;
	return buf;
}

/* struct e820entry is packed: u64 addr, u64 size, u32 type (20 bytes). */
struct e820entry { uint64_t addr; uint64_t size; uint32_t type; } __attribute__((packed));

/* Fill boot_params e820 from /proc/iomem System RAM lines. Returns top of RAM. */
static unsigned long build_e820(uint8_t *bp)
{
	FILE *f = fopen("/proc/iomem", "r");
	char line[256];
	int n = 0;
	unsigned long top = 0;
	struct e820entry *map = (struct e820entry *)(bp + BP_E820_MAP);

	if (!f) { perror("/proc/iomem"); exit(1); }
	while (fgets(line, sizeof line, f) && n < 128) {
		unsigned long a, b;
		/* top-level entries only (no leading space) */
		if (line[0] == ' ' || line[0] == '\t') continue;
		if (!strstr(line, ": System RAM")) continue;
		if (sscanf(line, "%lx-%lx", &a, &b) != 2) continue;
		map[n].addr = a; map[n].size = (b - a + 1); map[n].type = E820_RAM;
		if (b + 1 > top) top = b + 1;
		n++;
	}
	fclose(f);
	wr8(bp, BP_E820_ENTRIES, (uint8_t)n);
	if (!n) { fprintf(stderr, "no System RAM in /proc/iomem\n"); exit(1); }
	return top;
}

int main(int argc, char **argv)
{
	if (argc < 3) { fprintf(stderr, "usage: %s bzImage initramfs [cmdline]\n", argv[0]); return 2; }
	const char *cmdline = argc > 3 ? argv[3] :
		"console=ttyS0,115200 console=tty0 earlyprintk=serial";

	size_t kfsz, ifsz;
	uint8_t *kf = slurp(argv[1], &kfsz);
	uint8_t *initrd = slurp(argv[2], &ifsz);

	if (memcmp(kf + H_HEADER_MAGIC, "HdrS", 4)) { fprintf(stderr, "not a bzImage\n"); return 1; }
	unsigned setup_sects = rd8(kf, H_SETUP_SECTS); if (!setup_sects) setup_sects = 4;
	unsigned long pm_off = (setup_sects + 1) * 512UL;        /* protected-mode image */
	size_t pm_sz = kfsz - pm_off;
	uint32_t code32 = rd32(kf, H_CODE32_START);             /* usually 0x100000 */
	uint32_t init_size = rd32(kf, H_INIT_SIZE);

	/* boot_params zero page */
	uint8_t *bp = calloc(1, PAGE_SIZE);
	/* copy the setup header (0x1f1 .. 0x280 covers all fields we touch) */
	memcpy(bp + H_SETUP_SECTS, kf + H_SETUP_SECTS, 0x280 - H_SETUP_SECTS);
	unsigned long top = build_e820(bp);

	/* layout (all page aligned, non-overlapping, below top of RAM) */
	unsigned long kernel_mem  = code32;                                   /* 0x100000 */
	unsigned long kernel_msz  = ROUND_UP(init_size ? init_size : pm_sz, PAGE_SIZE);
	unsigned long bp_mem      = ROUND_UP(kernel_mem + kernel_msz, PAGE_SIZE);
	unsigned long cmd_mem     = bp_mem + PAGE_SIZE;
	unsigned long shim_mem    = cmd_mem + PAGE_SIZE;
	unsigned long initrd_mem  = (top - ROUND_UP(ifsz, PAGE_SIZE)) & ~(PAGE_SIZE - 1);
	if (initrd_mem <= shim_mem) { fprintf(stderr, "layout overflow\n"); return 1; }

	/* finish boot_params */
	wr8 (bp, H_TYPE_LOADER, 0xFF);
	wr8 (bp, H_LOADFLAGS, (uint8_t)(rd8(bp, H_LOADFLAGS) | LOADFLAG_LOADED_HIGH));
	wr32(bp, H_RAMDISK_IMAGE, initrd_mem);
	wr32(bp, H_RAMDISK_SIZE, (uint32_t)ifsz);
	wr32(bp, H_CMD_LINE_PTR, cmd_mem);

	/* cmdline page */
	uint8_t *cmd = calloc(1, PAGE_SIZE);
	strncpy((char *)cmd, cmdline, PAGE_SIZE - 1);

	/*
	 * 32-bit boot protocol shim (18 bytes):
	 *   31 ed              xor  %ebp,%ebp
	 *   31 ff              xor  %edi,%edi
	 *   31 db              xor  %ebx,%ebx
	 *   be <imm32>         mov  $boot_params,%esi   imm at offset 7
	 *   b8 <imm32>         mov  $code32_start,%eax   imm at offset 12
	 *   ff e0              jmp  *%eax
	 */
	uint8_t shim[18] = {
		0x31,0xed, 0x31,0xff, 0x31,0xdb,
		0xbe, 0,0,0,0,          /* offset 6: mov imm32,%esi; imm at 7..10 */
		0xb8, 0,0,0,0,          /* offset 11: mov imm32,%eax; imm at 12..15 */
		0xff,0xe0,              /* offset 16: jmp *%eax */
	};
	uint8_t shimbuf[PAGE_SIZE];
	memset(shimbuf, 0, sizeof shimbuf);
	memcpy(shimbuf, shim, sizeof shim);
	memcpy(shimbuf + 7, &bp_mem, 4);
	memcpy(shimbuf + 12, &code32, 4);

	struct ramboot_segment segs[] = {
		{ kf + pm_off, pm_sz,    kernel_mem, kernel_msz },
		{ initrd,      ifsz,     initrd_mem, ROUND_UP(ifsz, PAGE_SIZE) },
		{ bp,          PAGE_SIZE, bp_mem,    PAGE_SIZE },
		{ cmd,         PAGE_SIZE, cmd_mem,   PAGE_SIZE },
		{ shimbuf,     PAGE_SIZE, shim_mem,  PAGE_SIZE },
	};
	struct ramboot_load ld = { shim_mem, 5, segs };

	printf("kernel=%#lx+%#lx initrd=%#lx+%zx bp=%#lx cmd=%#lx shim=%#lx top=%#lx\n",
	       kernel_mem, kernel_msz, initrd_mem, ifsz, bp_mem, cmd_mem, shim_mem, top);

	int fd = open("/dev/ramboot", O_RDWR);
	if (fd < 0) { perror("/dev/ramboot"); return 1; }
	if (ioctl(fd, RAMBOOT_LOAD, &ld)) { perror("RAMBOOT_LOAD"); return 1; }
	printf("loaded; jumping...\n");
	ioctl(fd, RAMBOOT_EXEC);            /* returns only on failure */
	perror("RAMBOOT_EXEC");
	return 1;
}
