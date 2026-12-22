#!/bin/sh
# Usage: build-initramfs.sh <output.cpio.gz> <guest script> <module dir>
set -eu
out=$(realpath -m "$1")
here=$(cd "$(dirname "$0")" && pwd)
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT

for d in bin sbin dev proc sys lib64 etc t mnt run mod; do mkdir -p "$root/$d"; done
cp "$(command -v busybox)" "$root/bin/busybox"
for a in $("$root/bin/busybox" --list); do
	[ -e "$root/bin/$a" ] || ln -s busybox "$root/bin/$a"
done
for b in mdadm dmsetup fio drbdsetup drbdmeta dd cmp blkdiscard mke2fs e2fsck integritysetup dmesg fstrim; do
	p=$(PATH=$PATH:/sbin:/usr/sbin command -v $b) || { echo "no $b"; exit 1; }
	rm -f "$root/bin/$b"
	cp -L "$p" "$root/bin/$b"
done
# drbdsetup hands over to the one that matches the version of the driver
for d in /usr/lib/drbd /lib/drbd; do
	[ -d $d ] && { mkdir -p "$root$d"; cp -rL $d/. "$root$d/"; }
done
find "$root/bin" "$root/lib" "$root/usr" -type f 2>/dev/null | while read -r p; do
	ldd "$p" 2>/dev/null | awk '/=>/ {print $3} /ld-linux/ {print $1}'
done | sort -u | while read -r lib; do
	[ -f "$lib" ] || continue
	mkdir -p "$root$(dirname "$lib")"
	cp -L "$lib" "$root$lib"
done
gcc -static -O2 -Wall -pthread -o "$root/bin/wct" "$here/wct.c"
cp "$here/lib.sh" "$here"/guest-*.sh "$root/"
cp -r "$3/." "$root/mod/"
cat > "$root/init" <<EOS
#!/bin/sh
export PATH=/sbin:/bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev 2>/dev/null
mount -t tmpfs tmpfs /t
mkdir -p /run/lock /run/cryptsetup /etc/mdadm /var/lib/drbd /var/run/drbd /var/lock
echo "uname: \$(uname -r)"
sh /$2
echo "GUEST-DONE"
poweroff -f
EOS
chmod +x "$root/init"
(cd "$root" && find . | cpio -o -H newc --quiet | gzip -1) > "$out"
