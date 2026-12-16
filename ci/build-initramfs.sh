#!/bin/sh
# Build an initramfs with busybox, mdadm, dmsetup and the guest test.
# Usage: build-initramfs.sh <output.cpio.gz>
set -eu
out=$(realpath -m "$1")
here=$(cd "$(dirname "$0")" && pwd)
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT

mkdir -p "$root/bin" "$root/sbin" "$root/dev" "$root/proc" "$root/sys" "$root/lib64" "$root/etc"
cp "$(command -v busybox)" "$root/bin/busybox"
for a in $("$root/bin/busybox" --list); do
	[ -e "$root/bin/$a" ] || ln -s busybox "$root/bin/$a"
done

# mdadm, dmsetup and strace (if there) are dynamically linked; bring their libraries along
for b in "${MDADM:-$(command -v mdadm)}" "$(command -v dmsetup)" $(command -v strace); do
	cp "$b" "$root/sbin/"
	ldd "$b" | awk '/=>/ {print $3} /ld-linux/ {print $1}' | while read -r lib; do
		[ -f "$lib" ] || continue
		mkdir -p "$root$(dirname "$lib")"
		cp -L "$lib" "$root$lib"
	done
done

# keep the distribution's mdadm beside a patched one, to compare
if [ -n "${MDADM:-}" ] && command -v mdadm >/dev/null; then
	cp "$(command -v mdadm)" "$root/sbin/mdadm-distro"
fi
cp "$here/guest-test.sh" "$root/guest-test.sh"
printf '#!/bin/sh\necho "$*" >> /run/events\n' > "$root/ev.sh"
chmod +x "$root/ev.sh"
# mdadm --monitor mails through /usr/sbin/sendmail; keep what it sends
mkdir -p "$root/usr/sbin"
printf '#!/bin/sh\ncat >> /run/mail\n' > "$root/usr/sbin/sendmail"
chmod +x "$root/usr/sbin/sendmail"
cat > "$root/init" <<'EOF'
#!/bin/sh
export PATH=/sbin:/bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev 2>/dev/null
mkdir -p /run /tmp /etc/mdadm
echo "uname: $(uname -r)"
sh /guest-test.sh
echo "GUEST-DONE"
poweroff -f
EOF
chmod +x "$root/init" "$root/guest-test.sh"
(cd "$root" && find . | cpio -o -H newc --quiet | gzip -9) > "$out"
