#!/bin/ksh -p
# SPDX-License-Identifier: CDDL-1.0
#
# This file and its contents are supplied under the terms of the
# Common Development and Distribution License ("CDDL"), version 1.0.
# You may only use this file in accordance with the terms of version
# 1.0 of the CDDL.
#
# A full copy of the text of the CDDL should have accompanied this
# source.  A copy of the CDDL is also available via the Internet at
# https://opensource.org/license/CDDL-1.0.
#

#
# Copyright (c) 2026 by Umer Saleem.  All rights reserved.
#

. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
#	Verify that an mmap store on a non-lazy ZFS mount updates mtime and
#	ctime immediately and leaves atime unchanged.
#
# STRATEGY:
#	1. Set atime=on and relatime=off; create a one-page file and set
#	   fixed old atime and mtime.
#	2. Sync, sync the pool and record baseline atime, mtime and ctime.
#	3. mmap the page clean, store one byte, and verify mtime/ctime
#	   advance in memory while atime stays unchanged.
#	4. Without sync(2), sync the pool and verify the new mtime/ctime
#	   reach disk.
#	5. Sync, export and import the pool and verify the values persist.
#	6. Read the file through a read-only mapping and verify no
#	   timestamp changes.
#

verify_runnable "both"

if ! is_linux; then
	log_unsupported "mmap update_time is Linux-only"
fi

log_assert "mmap store persists mtime/ctime without changing atime"

mtpt=""
file=""
obj=""
ds="$TESTPOOL/$TESTFS"

function wait_next_second
{
	typeset now
	typeset cur
	typeset -i i

	now=$(date +%s)
	for ((i = 0; i < 100; i++)); do
		sleep 0.1
		cur=$(date +%s)
		if (( cur >= now + 2 )); then
			return 0
		fi
	done

	print -u2 "clock did not pass the next second"
	return 1
}

function get_inode_time # <path> <format>
{
	typeset path=$1
	typeset fmt=$2
	typeset val

	val=$(stat -c "$fmt" "$path" 2>/dev/null) || return 1
	[[ -n $val && $val != *[!0-9]* ]] || return 1
	print -r -- "$val"
}

function get_disk_time # <dataset> <object> <field>
{
	typeset dataset=$1
	typeset object=$2
	typeset field=$3
	typeset out
	typeset str
	typeset epoch

	out=$(zdb -dddd "$dataset" "$object") || return 1
	[[ -n $out ]] || return 1
	str=$(print -r -- "$out" |
	    awk -F '\t' -v f="$field" '$2 == f { print $3; exit }')
	[[ -n $str ]] || return 1
	epoch=$(LC_ALL=C date -d "$str" +%s 2>/dev/null) || return 1
	[[ -n $epoch && $epoch != *[!0-9]* ]] || return 1
	print -r -- "$epoch"
}

function import_testpool
{
	if ! zpool import "$TESTPOOL" >/dev/null 2>&1; then
		log_must zpool import -d "$TEST_BASE_DIR" "$TESTPOOL"
	fi
}

function cleanup
{
	if ! poolexists "$TESTPOOL"; then
		import_testpool
	fi

	[[ -n $file ]] && log_must rm -f "$file"

	if datasetexists "$ds"; then
		log_must zfs inherit atime "$ds"
		log_must zfs inherit relatime "$ds"
	fi

	return 0
}

log_onexit cleanup

mtpt=$(get_prop mountpoint "$ds") ||
    log_fail "failed to get mountpoint for $ds"
if [[ -z $mtpt ]]; then
	log_fail "empty mountpoint for $ds"
fi
file="$mtpt/update_time_002.$$.file"

typeset -i baseline_atime=1000000000
typeset -i baseline_mtime=1000000001

log_must zfs set atime=on "$ds"
log_must zfs set relatime=off "$ds"

log_must touch "$file"
log_must truncate -s 4096 "$file"
log_must touch -a -d "@$baseline_atime" "$file"
log_must touch -m -d "@$baseline_mtime" "$file"

obj=$(get_objnum "$file") ||
    log_fail "failed to get object number for $file"
if [[ -z $obj || $obj == *[!0-9]* ]]; then
	log_fail "invalid object number '$obj' for $file"
fi

# Move past the baseline second so the store gets a newer ctime.
log_must wait_next_second
log_must sync
sync_pool "$TESTPOOL" true

typeset disk_atime disk_mtime disk_ctime
disk_atime=$(get_disk_time "$ds" "$obj" atime) ||
    log_fail "cannot read baseline on-disk atime"
disk_mtime=$(get_disk_time "$ds" "$obj" mtime) ||
    log_fail "cannot read baseline on-disk mtime"
disk_ctime=$(get_disk_time "$ds" "$obj" ctime) ||
    log_fail "cannot read baseline on-disk ctime"
log_note "baseline on-disk: $disk_atime/$disk_mtime/$disk_ctime"

if (( disk_atime != baseline_atime )); then
	log_fail "baseline atime $disk_atime != $baseline_atime"
fi
if (( disk_mtime != baseline_mtime )); then
	log_fail "baseline mtime $disk_mtime != $baseline_mtime"
fi
if (( disk_ctime <= baseline_mtime )); then
	log_fail "baseline ctime $disk_ctime is not after $baseline_mtime"
fi

typeset base_atime base_mtime base_ctime
base_atime=$(get_inode_time "$file" %X) ||
    log_fail "cannot read baseline in-memory atime"
base_mtime=$(get_inode_time "$file" %Y) ||
    log_fail "cannot read baseline in-memory mtime"
base_ctime=$(get_inode_time "$file" %Z) ||
    log_fail "cannot read baseline in-memory ctime"
if (( base_atime != disk_atime )); then
	log_fail "baseline atime $base_atime != $disk_atime"
fi
if (( base_mtime != disk_mtime )); then
	log_fail "baseline mtime $base_mtime != $disk_mtime"
fi
if (( base_ctime != disk_ctime )); then
	log_fail "baseline ctime $base_ctime != $disk_ctime"
fi

# Fault the page clean first, then store one byte.  O_NOATIME keeps
# atime unchanged.
log_must python3 - "$file" <<'EOF'
import mmap
import os
import sys

fd = os.open(sys.argv[1], os.O_RDWR | os.O_NOATIME)
mm = mmap.mmap(fd, 0, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE)
_ = mm[0]
mm[0] = 0x5a
mm.close()
os.close(fd)
EOF

typeset live_atime live_mtime live_ctime
live_atime=$(get_inode_time "$file" %X) ||
    log_fail "cannot read in-memory atime after mmap"
live_mtime=$(get_inode_time "$file" %Y) ||
    log_fail "cannot read in-memory mtime after mmap"
live_ctime=$(get_inode_time "$file" %Z) ||
    log_fail "cannot read in-memory ctime after mmap"
log_note "in-memory after mmap: $live_atime/$live_mtime/$live_ctime"

if (( live_atime != base_atime )); then
	log_fail "mmap changed atime $base_atime -> $live_atime"
fi
if (( live_mtime <= base_mtime )); then
	log_fail "mmap mtime did not advance: $live_mtime"
fi
if (( live_ctime <= base_ctime )); then
	log_fail "mmap ctime did not advance: $live_ctime"
fi

# Do not call sync(2); sync_pool commits ZFS txgs only.
sync_pool "$TESTPOOL" true

typeset disk_atime2 disk_mtime2 disk_ctime2
disk_atime2=$(get_disk_time "$ds" "$obj" atime) ||
    log_fail "cannot read on-disk atime before sync"
disk_mtime2=$(get_disk_time "$ds" "$obj" mtime) ||
    log_fail "cannot read on-disk mtime before sync"
disk_ctime2=$(get_disk_time "$ds" "$obj" ctime) ||
    log_fail "cannot read on-disk ctime before sync"
log_note "on-disk before sync: $disk_atime2/$disk_mtime2/$disk_ctime2"

if (( disk_atime2 != baseline_atime )); then
	log_fail "CMTIME changed atime $baseline_atime -> $disk_atime2"
fi
if (( disk_mtime2 <= baseline_mtime )); then
	log_fail "on-disk mtime did not advance: $disk_mtime2"
fi
if (( disk_ctime2 <= disk_ctime )); then
	log_fail "on-disk ctime did not advance: $disk_ctime2"
fi
if (( disk_mtime2 != live_mtime )); then
	log_fail "on-disk mtime $disk_mtime2 != live $live_mtime"
fi
if (( disk_ctime2 != live_ctime )); then
	log_fail "on-disk ctime $disk_ctime2 != live $live_ctime"
fi

log_must sync
sync_pool "$TESTPOOL" true

log_must zfs unmount "$ds"
log_must zpool export "$TESTPOOL"
import_testpool
if ! ismounted "$ds" zfs; then
	log_must zfs mount "$ds"
fi

typeset post_atime post_mtime post_ctime
post_atime=$(get_disk_time "$ds" "$obj" atime) ||
    log_fail "cannot read on-disk atime after import"
post_mtime=$(get_disk_time "$ds" "$obj" mtime) ||
    log_fail "cannot read on-disk mtime after import"
post_ctime=$(get_disk_time "$ds" "$obj" ctime) ||
    log_fail "cannot read on-disk ctime after import"
log_note "on-disk after import: $post_atime/$post_mtime/$post_ctime"

if (( post_atime != baseline_atime )); then
	log_fail "imported atime $post_atime != $baseline_atime"
fi
if (( post_mtime != live_mtime )); then
	log_fail "imported mtime $post_mtime != $live_mtime"
fi
if (( post_ctime != live_ctime )); then
	log_fail "imported ctime $post_ctime != $live_ctime"
fi

typeset mem_atime mem_mtime mem_ctime
mem_atime=$(get_inode_time "$file" %X) ||
    log_fail "cannot read inode atime after import"
mem_mtime=$(get_inode_time "$file" %Y) ||
    log_fail "cannot read inode mtime after import"
mem_ctime=$(get_inode_time "$file" %Z) ||
    log_fail "cannot read inode ctime after import"
if (( mem_atime != baseline_atime )); then
	log_fail "inode atime $mem_atime != $baseline_atime"
fi
if (( mem_mtime != live_mtime )); then
	log_fail "inode mtime $mem_mtime != $live_mtime"
fi
if (( mem_ctime != live_ctime )); then
	log_fail "inode ctime $mem_ctime != $live_ctime"
fi

# A read-only mapping must not change timestamps.
typeset ro_atime ro_mtime ro_ctime
ro_atime=$(get_inode_time "$file" %X) ||
    log_fail "cannot read atime before read-only mmap"
ro_mtime=$(get_inode_time "$file" %Y) ||
    log_fail "cannot read mtime before read-only mmap"
ro_ctime=$(get_inode_time "$file" %Z) ||
    log_fail "cannot read ctime before read-only mmap"
log_must python3 - "$file" <<'EOF'
import mmap
import os
import sys

fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NOATIME)
mm = mmap.mmap(fd, 0, mmap.MAP_SHARED, mmap.PROT_READ)
_ = mm[0]
mm.close()
os.close(fd)
EOF

typeset ro_atime2 ro_mtime2 ro_ctime2
ro_atime2=$(get_inode_time "$file" %X) ||
    log_fail "cannot read atime after read-only mmap"
ro_mtime2=$(get_inode_time "$file" %Y) ||
    log_fail "cannot read mtime after read-only mmap"
ro_ctime2=$(get_inode_time "$file" %Z) ||
    log_fail "cannot read ctime after read-only mmap"
if (( ro_atime2 != ro_atime )); then
	log_fail "read-only mmap changed atime $ro_atime -> $ro_atime2"
fi
if (( ro_mtime2 != ro_mtime )); then
	log_fail "read-only mmap changed mtime $ro_mtime -> $ro_mtime2"
fi
if (( ro_ctime2 != ro_ctime )); then
	log_fail "read-only mmap changed ctime $ro_ctime -> $ro_ctime2"
fi

log_pass "mmap store persists mtime/ctime without changing atime"
