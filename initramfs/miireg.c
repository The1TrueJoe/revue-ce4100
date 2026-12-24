/* Print a NIC's MII PHY registers: miireg [ifname] [reg ...]
 * Default registers are BMCR, BMSR, PHYID1/2, ANAR, ANLPAR, ANER.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <net/if.h>
#include <linux/mii.h>
#include <linux/sockios.h>

static const char *const names[] = {
	"BMCR", "BMSR", "PHYID1", "PHYID2", "ANAR", "ANLPAR", "ANER",
};

int main(int argc, char **argv)
{
	const char *dev = argc > 1 ? argv[1] : "eth0";
	struct ifreq ifr;
	struct mii_ioctl_data *mii = (struct mii_ioctl_data *)&ifr.ifr_data;
	int fd, i, n = argc > 2 ? argc - 2 : 7;

	fd = socket(AF_INET, SOCK_DGRAM, 0);
	if (fd < 0) {
		perror("socket");
		return 1;
	}
	memset(&ifr, 0, sizeof(ifr));
	strncpy(ifr.ifr_name, dev, IFNAMSIZ - 1);
	if (ioctl(fd, SIOCGMIIPHY, &ifr) < 0) {
		perror("SIOCGMIIPHY");
		return 1;
	}
	printf("%s: phy addr %u\n", dev, mii->phy_id);

	for (i = 0; i < n; i++) {
		unsigned int reg = argc > 2 ? strtoul(argv[i + 2], NULL, 0) : i;

		mii->reg_num = reg;
		if (ioctl(fd, SIOCGMIIREG, &ifr) < 0) {
			printf("  reg 0x%02x: read failed\n", reg);
			continue;
		}
		printf("  reg 0x%02x %-6s = 0x%04x\n", reg,
		       reg < 7 ? names[reg] : "", mii->val_out);
	}
	close(fd);
	return 0;
}
