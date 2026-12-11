#!/usr/bin/env bash
#
# qemu-deb-smoke.sh - install the packages built by `make deb-all` and
# exercise them on the machine that holds them.
#
# Run this on the machine that has the built packages and is allowed to load
# the zfs kernel module: inside vm0 in the Debian packaging workflow, and
# directly on a developer machine for local acceptance.  It never touches a
# real block device or an existing pool: the pool is created from two file
# vdevs under /tmp.
#
# Usage: [DEB_OUT=/path/to/deb/out] sudo -E ./qemu-deb-smoke.sh
#   DEB_OUT defaults to $HOME/zfs/deb/out.

set -eu

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export DEBIAN_FRONTEND="noninteractive"

if [ "$(id -u)" -ne 0 ] ; then
	echo "error: must run as root (it installs packages and loads zfs)" >&2
	exit 1
fi

DEB_OUT="${DEB_OUT:-$HOME/zfs/deb/out}"

pool=
vdevdir=
# The userspace postinst runs `modprobe -v zfs || true`, so record whether
# the module was already loaded before any package is installed.
if lsmod | grep -q '^zfs ' ; then
	loaded_by_us=0
else
	loaded_by_us=1
fi
installed_by_us=()

cleanup() {
	rc=$?
	trap - EXIT
	set +e
	if [ -n "$pool" ] && zpool list -H -o name "$pool" >/dev/null 2>&1 ; then
		zpool destroy -f "$pool"
	fi
	if [ -n "$vdevdir" ] ; then
		rm -rf "$vdevdir"
	fi
	if [ "${#installed_by_us[@]}" -gt 0 ] ; then
		apt-get purge -y "${installed_by_us[@]}" ||
			echo "warning: failed to purge: ${installed_by_us[*]}" >&2
	fi
	if [ "$loaded_by_us" -eq 1 ] ; then
		used=$(awk '$1 == "zfs" {print $3}' /proc/modules 2>/dev/null || true)
		if [ "$used" = "0" ] ; then
			modprobe -r zfs 2>/dev/null || rmmod zfs ||
				echo "warning: could not unload zfs" >&2
		fi
	fi
	if [ "$rc" -eq 0 ] ; then
		echo "PASS"
	else
		echo "FAIL (exit $rc)"
	fi
	exit "$rc"
}
trap cleanup EXIT

echo "##[group]Locate packages"
if [ ! -d "$DEB_OUT" ] ; then
	echo "error: no such directory: $DEB_OUT" >&2
	exit 1
fi
shopt -s nullglob
all_debs=("$DEB_OUT"/*.deb)
if [ "${#all_debs[@]}" -eq 0 ] ; then
	echo "error: no .deb files in $DEB_OUT" >&2
	exit 1
fi

# deb/out may hold more than one build.  Pick one version for the whole set:
# mixing versions fails on the exact (= <version>) pins the packages carry.
target_ver=
for deb in "${all_debs[@]}" ; do
	v=$(dpkg-deb -f "$deb" Version)
	if [ -z "$target_ver" ] || dpkg --compare-versions "$v" gt "$target_ver" ; then
		target_ver=$v
	fi
done
declare -A newest_deb=()
for deb in "${all_debs[@]}" ; do
	if [ "$(dpkg-deb -f "$deb" Version)" = "$target_ver" ] ; then
		newest_deb[$(dpkg-deb -f "$deb" Package)]=$deb
	fi
done
for deb in "${all_debs[@]}" ; do
	pkg=$(dpkg-deb -f "$deb" Package)
	if [ -z "${newest_deb[$pkg]:-}" ] ; then
		echo "error: $pkg exists only at $(dpkg-deb -f "$deb" Version)," >&2
		echo "       not at $target_ver; rebuild the whole set or" >&2
		echo "       clean $DEB_OUT" >&2
		exit 1
	fi
done
debs=("${newest_deb[@]}")

install_debs=()
for deb in "${debs[@]}" ; do
	case "$(basename "$deb")" in
	*-dbgsym_*|*-dkms_*|*-dracut_*)
		continue
		;;
	esac
	install_debs+=("$deb")
done
if [ "${#install_debs[@]}" -eq 0 ] ; then
	echo "error: no installable .deb files in $DEB_OUT" >&2
	exit 1
fi

# Remember which packages were already installed before we touch anything so
# that cleanup only removes what this script added.
for deb in "${install_debs[@]}" ; do
	pkg=$(dpkg-deb -f "$deb" Package)
	if ! dpkg-query -W -f='${db:Status-Abbrev}' "$pkg" 2>/dev/null |
	    grep -q '^ii' ; then
		installed_by_us+=("$pkg")
	fi
done
printf '  %s\n' "${install_debs[@]##*/}"
echo "##[endgroup]"

echo "##[group]Install userspace and modules packages"
apt-get install -y "${install_debs[@]}"

# The debug-symbol check below needs the separate -dbgsym package: the
# installed /usr/sbin/zfs is stripped and only carries a .gnu_debuglink that
# points at the file shipped in openzfs-zfsutils-dbgsym.
debug_deb=${newest_deb[openzfs-zfsutils-dbgsym]:-}
if [ -z "$debug_deb" ] ; then
	echo "error: openzfs-zfsutils-dbgsym is required for the debug-symbol check" >&2
	exit 1
fi
pkg=$(dpkg-deb -f "$debug_deb" Package)
if ! dpkg-query -W -f='${db:Status-Abbrev}' "$pkg" 2>/dev/null |
    grep -q '^ii' ; then
	installed_by_us+=("$pkg")
fi
apt-get install -y "$debug_deb"
echo "##[endgroup]"

echo "##[group]Load the module and print the version"
modprobe zfs
if ! lsmod | grep -q '^zfs ' ; then
	echo "error: modprobe zfs did not load the module" >&2
	exit 1
fi

pkgver=$(dpkg-query -W -f='${Version}' openzfs-zfsutils)
base=${pkgver%%~*}
ver_out=$(zfs version)
printf '%s\n' "$ver_out"
if ! printf '%s\n' "$ver_out" | grep -qx "zfs-$base" ||
    ! printf '%s\n' "$ver_out" | grep -qx "zfs-kmod-$base" ; then
	echo "error: 'zfs version' does not report $base for both" >&2
	echo "       userland and the loaded module" >&2
	exit 1
fi
echo "##[endgroup]"

echo "##[group]Create and destroy a pool on file vdevs"
vdevdir=$(mktemp -d /tmp/zfs-deb-smoke.XXXXXX)
truncate -s 256M "$vdevdir/vdev1" "$vdevdir/vdev2"
pool="zfsdeb$$"
mkdir -p "$vdevdir/mnt"
zpool create -f -o cachefile=none -O mountpoint="$vdevdir/mnt" "$pool" \
    "$vdevdir/vdev1" "$vdevdir/vdev2"
zpool status "$pool"
zfs create "$pool/data"
printf 'hello from the smoke test\n' > "$vdevdir/mnt/data/hello.txt"
grep -qx 'hello from the smoke test' "$vdevdir/mnt/data/hello.txt"
zpool destroy "$pool"
pool=
echo "##[endgroup]"

echo "##[group]Check debug symbols"
if ! command -v gdb >/dev/null 2>&1 ; then
	echo "error: gdb is required for the debug-symbol check" >&2
	exit 1
fi
gdb_out=$(gdb -batch -ex 'info line main' /usr/sbin/zfs 2>&1 || true)
printf '%s\n' "$gdb_out"
if ! printf '%s\n' "$gdb_out" | grep -qE '^Line [0-9]+ of "' ; then
	echo "error: gdb did not resolve main to a source line;" >&2
	echo "       /usr/sbin/zfs must carry a .gnu_debuglink and the" >&2
	echo "       openzfs-zfsutils-dbgsym package must be installed" >&2
	exit 1
fi
echo "##[endgroup]"
