#!/bin/sh
# Usage: build-initramfs.sh <output.cpio.gz>
set -eu
out=$(realpath -m "$1")
here=$(cd "$(dirname "$0")" && pwd)
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
for d in bin sbin dev proc sys lib64 etc/mdadm t run; do mkdir -p "$root/$d"; done
cp "$(command -v busybox)" "$root/bin/busybox"
for a in $("$root/bin/busybox" --list); do
	[ -e "$root/bin/$a" ] || ln -s busybox "$root/bin/$a"
done
for b in mdadm; do
	p=$(PATH=$PATH:/sbin:/usr/sbin command -v $b)
	cp -L "$p" "$root/sbin/$b"
	ldd "$p" | awk '/=>/ {print $3} /ld-linux/ {print $1}' | while read -r lib; do
		[ -f "$lib" ] || continue
		mkdir -p "$root$(dirname "$lib")"
		cp -L "$lib" "$root$lib"
	done
done
gcc -static -O2 -Wall -Wextra -pthread -o "$root/bin/readers" "$here/readers.c"
cp "$here/guest.sh" "$root/"
cat > "$root/init" <<'EOS'
#!/bin/sh
export PATH=/sbin:/bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev 2>/dev/null
mount -t tmpfs tmpfs /t
sh /guest.sh "$(sed 's/.*guestcase=\([^ ]*\).*/\1/' /proc/cmdline)"
poweroff -f
EOS
chmod +x "$root/init"
(cd "$root" && find . | cpio -o -H newc --quiet | gzip -1) > "$out"
