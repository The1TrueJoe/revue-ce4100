# Build ramboot-load: static i386, to run on the stock Android/Bionic box.
# Not built on the Mac. Use a Linux builder or CI with gcc-multilib.
CC     ?= gcc
CFLAGS ?= -m32 -O2 -static -Wall

ramboot-load: ramboot-load.c
	$(CC) $(CFLAGS) -o $@ $<

clean:
	rm -f ramboot-load
