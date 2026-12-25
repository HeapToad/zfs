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
#	Exercise lazy timestamp updates with the Linux lazytime mount
#	option: mmap stores, xattr and ACL shortcuts, explicit touch,
#	fdatasync and fsync.
#
# STRATEGY:
#	1. Set atime=on, relatime=off and xattr=dir (and acltype=posix
#	   when setfacl is available).  Create files with fixed old
#	   atime/mtime, sync and record on-disk baselines.
#	2. Remount with lazytime.
#	3. mmap store: timestamps change in memory but do not reach disk
#	   until sync(2).
#	4. setxattr on an xattr=dir file and setfacl when available: the
#	   ctime update persists through dirty_inode on the pool sync
#	   alone.
#	5. touch -a and touch -m: the requested timestamp persists
#	   directly under lazytime.
#	6. Read, fdatasync and fsync: fdatasync leaves the pending lazy
#	   atime unflushed and fsync persists it.
#

verify_runnable "both"

if ! is_linux; then
	log_unsupported "lazytime is Linux-only"
fi

log_assert "lazytime CMTIME, xattr/ACL shortcuts and fsync lazy atime"

mtpt=""
ds="$TESTPOOL/$TESTFS"
mmap_file=""
xattr_file=""
touch_file=""
fsync_file=""
fdatasync_file=""
acl_file=""
acl_test=false

old_atime=1000000000
old_mtime=1000000001
new_atime=1000000010
new_mtime=1000000011

function mount_has_option # <mountpoint> <option>
{
	typeset mnt=$1
	typeset opt=$2

	LC_ALL=C awk -v mnt="$mnt" -v opt="$opt" '
	    $2 == mnt && $3 == "zfs" {
		n = split($4, opts, ",")
		for (i = 1; i <= n; i++) {
			if (opts[i] == opt) {
				found = 1
				exit
			}
		}
	    }
	    END { exit !found }' /proc/mounts
}

function remount_option # <mountpoint> <option>
{
	LC_ALL=C mount -i -o "remount,$2" "$1"
}

function get_inode_time # <path> <stat-format>
{
	typeset path=$1
	typeset fmt=$2
	typeset val
	typeset status

	val=$(stat -c "$fmt" "$path" 2>/dev/null)
	status=$?
	if (( status != 0 )) || [[ -z $val || $val == *[!0-9]* ]]; then
		print -u2 "cannot get in-memory $fmt for $path"
		return 1
	fi

	print -r -- "$val"
}

function read_disk_times # <dataset> <object>
{
	typeset dataset=$1
	typeset object=$2
	typeset out
	typeset field
	typeset line
	typeset epoch
	typeset status

	out=$(zdb -dddd "$dataset" "$object")
	status=$?
	if (( status != 0 )); then
		print -u2 "zdb -dddd $dataset $object exited $status"
		return 1
	fi
	if [[ -z $out ]]; then
		print -u2 "zdb -dddd $dataset $object produced no output"
		return 1
	fi

	for field in atime mtime ctime; do
		line=$(print -r -- "$out" |
		    awk -F '\t' -v f="$field" \
		    '$2 == f { print $3; exit }')
		if [[ -z $line ]]; then
			print -u2 "no $field field in zdb output for" \
			    "$dataset $object"
			return 1
		fi
		epoch=$(LC_ALL=C date -d "$line" +%s 2>/dev/null)
		status=$?
		if (( status != 0 )) || [[ -z $epoch ||
		    $epoch == *[!0-9]* ]]; then
			print -u2 "cannot convert zdb $field '$line' to epoch"
			return 1
		fi
		case $field in
			atime) disk_atime=$epoch ;;
			mtime) disk_mtime=$epoch ;;
			ctime) disk_ctime=$epoch ;;
		esac
	done

	line=$(print -r -- "$out" |
	    awk -F '\t' '$2 == "mode" { print $3; exit }')
	if [[ -z $line ]]; then
		print -u2 "no mode field in zdb output for" \
		    "$dataset $object"
		return 1
	fi
	disk_mode=$line

	return 0
}

function assert_eq # <what> <got> <want>
{
	typeset what=$1
	typeset got=$2
	typeset want=$3

	if [[ $got != "$want" ]]; then
		log_fail "$what is '$got', expected '$want'"
	fi
}

function assert_gt # <what> <got> <ref>
{
	typeset what=$1
	typeset got=$2
	typeset ref=$3

	if (( got <= ref )); then
		log_fail "$what is $got, expected > $ref"
	fi
}

function assert_num # <what> <value>
{
	if [[ -z $2 || $2 == *[!0-9]* ]]; then
		log_fail "$1 is not an unsigned number: '$2'"
	fi
}

function check_baseline # <what> <object> <expected-mode>
{
	read_disk_times "$ds" "$2" ||
	    log_fail "failed to read baseline zdb times for $1"
	assert_eq "$1 baseline on-disk atime" "$disk_atime" "$old_atime"
	assert_eq "$1 baseline on-disk mtime" "$disk_mtime" "$old_mtime"
	assert_eq "$1 baseline on-disk mode" "$disk_mode" "$3"
}

function get_object # <what> <path>
{
	typeset what=$1
	typeset path=$2
	typeset obj
	typeset status

	obj=$(get_objnum "$path")
	status=$?
	if (( status != 0 )) || [[ -z $obj || $obj == *[!0-9]* ]]; then
		print -u2 "$what: invalid object number '$obj' for $path"
		return 1
	fi

	print -r -- "$obj"
}

function wait_next_second # <old-epoch>
{
	typeset ref=$1
	typeset now
	typeset tries=0

	# Wait until the clock is at least two seconds past ref so the coarse
	# clock used for inode timestamps cannot report ref's second.
	now=$(date +%s)
	while (( now <= ref + 1 )); do
		(( tries = tries + 1 ))
		if (( tries > 5 )); then
			print -u2 "system clock did not pass $ref"
			return 1
		fi
		sleep 1
		now=$(date +%s)
	done

	return 0
}

function set_old_times # <path>
{
	log_must touch -a -d "@$old_atime" "$1"
	log_must touch -m -d "@$old_mtime" "$1"
}

function read_and_sync # <path> <old-atime> <sync-op>
{
	python3 -c '
import os, sys
path = sys.argv[1]
baseline = int(sys.argv[2])
op = sys.argv[3]
fd = os.open(path, os.O_RDWR)
try:
    if not os.read(fd, 1):
        sys.exit("empty file: %s" % path)
    live = os.fstat(fd).st_atime_ns // 1000000000
    if live <= baseline:
        sys.exit("atime did not advance: %d" % live)
    getattr(os, op)(fd)
finally:
    os.close(fd)
print(live)
' "$1" "$2" "$3"
}

function sync_file # <path> <sync-op>
{
	python3 -c '
import os, sys
fd = os.open(sys.argv[1], os.O_RDONLY)
try:
    getattr(os, sys.argv[2])(fd)
finally:
    os.close(fd)
' "$1" "$2"
}

function import_testpool
{
	if ! zpool import "$TESTPOOL" >/dev/null 2>&1; then
		log_must zpool import -d "$TEST_BASE_DIR" "$TESTPOOL"
	fi
}

function cleanup
{
	typeset f

	if ! poolexists "$TESTPOOL"; then
		import_testpool
	fi

	if [[ -n $mtpt ]] && datasetexists "$ds" &&
	    ! ismounted "$mtpt" zfs; then
		log_must zfs mount "$ds"
	fi

	if [[ -n $mtpt ]] && ismounted "$mtpt" zfs; then
		if mount_has_option "$mtpt" lazytime; then
			log_must remount_option "$mtpt" nolazytime
		fi
		if mount_has_option "$mtpt" lazytime; then
			log_fail "lazytime is still set on $mtpt"
		fi
	fi

	for f in "$mmap_file" "$xattr_file" "$touch_file" \
	    "$fsync_file" "$fdatasync_file" "$acl_file"; do
		[[ -z $f ]] && continue
		if [[ -e $f ]]; then
			log_must rm -f "$f"
		fi
	done

	if datasetexists "$ds"; then
		log_must zfs inherit atime "$ds"
		log_must zfs inherit relatime "$ds"
		log_must zfs inherit xattr "$ds"
		if [[ $acl_test == true ]]; then
			log_must zfs inherit acltype "$ds"
		fi
	fi

	return 0
}

log_onexit cleanup

mtpt=$(get_prop mountpoint "$ds") ||
    log_fail "failed to get mountpoint for $ds"
if [[ -z $mtpt ]]; then
	log_fail "empty mountpoint for $ds"
fi

mmap_file="$mtpt/lazytime_002.mmap.$$"
xattr_file="$mtpt/lazytime_002.xattr.$$"
touch_file="$mtpt/lazytime_002.touch.$$"
fsync_file="$mtpt/lazytime_002.fsync.$$"
fdatasync_file="$mtpt/lazytime_002.fdatasync.$$"

log_must zfs set atime=on "$ds"
log_must zfs set relatime=off "$ds"
log_must zfs set xattr=dir "$ds"

if command -v setfacl >/dev/null 2>&1 &&
    command -v getfacl >/dev/null 2>&1; then
	if zfs set acltype=posix "$ds" >/dev/null 2>&1; then
		acl_test=true
		acl_file="$mtpt/lazytime_002.acl.$$"
	else
		log_note "acltype=posix is unavailable; skipping ACL subcase"
	fi
else
	log_note "setfacl/getfacl are unavailable; skipping ACL subcase"
fi

log_must touch "$mmap_file"
log_must truncate -s 4096 "$mmap_file"
log_must touch "$xattr_file"
log_must touch "$touch_file"
log_must touch "$fsync_file"
log_must dd if=/dev/zero of="$fsync_file" bs=1 count=1
log_must touch "$fdatasync_file"
log_must dd if=/dev/zero of="$fdatasync_file" bs=1 count=1
log_must chmod 644 "$mmap_file" "$xattr_file" "$touch_file"
log_must chmod 644 "$fsync_file" "$fdatasync_file"
if [[ $acl_test == true ]]; then
	log_must touch "$acl_file"
	log_must chmod 600 "$acl_file"
fi

set_old_times "$mmap_file"
set_old_times "$xattr_file"
set_old_times "$touch_file"
set_old_times "$fsync_file"
set_old_times "$fdatasync_file"
if [[ $acl_test == true ]]; then
	set_old_times "$acl_file"
fi

log_must sync
sync_pool "$TESTPOOL" true

mmap_obj=$(get_object mmap "$mmap_file") ||
    log_fail "failed to get object number for $mmap_file"
xattr_obj=$(get_object xattr "$xattr_file") ||
    log_fail "failed to get object number for $xattr_file"
touch_obj=$(get_object touch "$touch_file") ||
    log_fail "failed to get object number for $touch_file"
fsync_obj=$(get_object fsync "$fsync_file") ||
    log_fail "failed to get object number for $fsync_file"
fdatasync_obj=$(get_object fdatasync "$fdatasync_file") ||
    log_fail "failed to get object number for $fdatasync_file"
if [[ $acl_test == true ]]; then
	acl_obj=$(get_object acl "$acl_file") ||
	    log_fail "failed to get object number for $acl_file"
fi

check_baseline mmap "$mmap_obj" 100644
mmap_base_ctime=$disk_ctime
check_baseline xattr "$xattr_obj" 100644
xattr_base_ctime=$disk_ctime
check_baseline touch "$touch_obj" 100644
touch_base_ctime=$disk_ctime
check_baseline fsync "$fsync_obj" 100644
check_baseline fdatasync "$fdatasync_obj" 100644
if [[ $acl_test == true ]]; then
	check_baseline acl "$acl_obj" 100600
	acl_base_ctime=$disk_ctime
fi

log_must remount_option "$mtpt" lazytime
if ! mount_has_option "$mtpt" lazytime; then
	log_fail "lazytime is missing from /proc/mounts for $mtpt"
fi

# 1. mmap store under lazytime
#
log_note "mmap store under lazytime"

wait_next_second "$mmap_base_ctime" ||
    log_fail "system clock did not pass $mmap_base_ctime"

# O_NOATIME keeps atime unchanged.
python3 -c '
import mmap, os, sys
fd = os.open(sys.argv[1], os.O_RDWR | os.O_NOATIME)
try:
    m = mmap.mmap(fd, 4096, access=mmap.ACCESS_WRITE)
    m[0] = 0x41
    m.close()
finally:
    os.close(fd)
' "$mmap_file" || log_fail "mmap store failed on $mmap_file"

live_atime=$(get_inode_time "$mmap_file" %X) ||
    log_fail "failed to read in-memory atime for $mmap_file"
live_mtime=$(get_inode_time "$mmap_file" %Y) ||
    log_fail "failed to read in-memory mtime for $mmap_file"
live_ctime=$(get_inode_time "$mmap_file" %Z) ||
    log_fail "failed to read in-memory ctime for $mmap_file"
log_note "mmap in-memory times: atime=$live_atime" \
    "mtime=$live_mtime ctime=$live_ctime"
assert_eq "mmap in-memory atime" "$live_atime" "$old_atime"
assert_gt "mmap in-memory mtime" "$live_mtime" "$old_mtime"
assert_gt "mmap in-memory ctime" "$live_ctime" "$mmap_base_ctime"

sync_pool "$TESTPOOL" true
read_disk_times "$ds" "$mmap_obj" ||
    log_fail "failed to read on-disk times after mmap sync_pool"
assert_eq "mmap on-disk atime before sync" "$disk_atime" "$old_atime"
assert_eq "mmap on-disk mtime before sync" "$disk_mtime" "$old_mtime"
assert_eq "mmap on-disk ctime before sync" "$disk_ctime" "$mmap_base_ctime"

log_must sync
sync_pool "$TESTPOOL" true
read_disk_times "$ds" "$mmap_obj" ||
    log_fail "failed to read on-disk times after mmap sync"
assert_eq "mmap on-disk atime after sync" "$disk_atime" "$old_atime"
assert_eq "mmap on-disk mtime after sync" "$disk_mtime" "$live_mtime"
assert_eq "mmap on-disk ctime after sync" "$disk_ctime" "$live_ctime"

# 2. xattr=dir shortcut: dirty_inode persists ctime.
#
log_note "xattr=dir shortcut under lazytime"

wait_next_second "$xattr_base_ctime" ||
    log_fail "system clock did not pass $xattr_base_ctime"

python3 -c 'import os, sys; os.setxattr(sys.argv[1], "user.x", b"v")' \
    "$xattr_file" || log_fail "setxattr failed on $xattr_file"

live_atime=$(get_inode_time "$xattr_file" %X) ||
    log_fail "failed to read in-memory atime for $xattr_file"
live_mtime=$(get_inode_time "$xattr_file" %Y) ||
    log_fail "failed to read in-memory mtime for $xattr_file"
live_ctime=$(get_inode_time "$xattr_file" %Z) ||
    log_fail "failed to read in-memory ctime for $xattr_file"
live_mode=$(get_inode_time "$xattr_file" %a) ||
    log_fail "failed to read in-memory mode for $xattr_file"
assert_eq "xattr in-memory mode" "$live_mode" "644"
assert_eq "xattr in-memory atime" "$live_atime" "$old_atime"
assert_eq "xattr in-memory mtime" "$live_mtime" "$old_mtime"
assert_gt "xattr in-memory ctime" "$live_ctime" "$xattr_base_ctime"

sync_pool "$TESTPOOL" true
read_disk_times "$ds" "$xattr_obj" ||
    log_fail "failed to read on-disk times after setxattr"
assert_eq "xattr on-disk mode" "$disk_mode" "100644"
assert_eq "xattr on-disk atime" "$disk_atime" "$old_atime"
assert_eq "xattr on-disk mtime" "$disk_mtime" "$old_mtime"
assert_eq "xattr on-disk ctime" "$disk_ctime" "$live_ctime"

# 3. Explicit touch persists directly under lazytime.
#
log_note "explicit touch under lazytime"

wait_next_second "$touch_base_ctime" ||
    log_fail "system clock did not pass $touch_base_ctime"

log_must touch -a -d "@$new_atime" "$touch_file"
live_atime=$(get_inode_time "$touch_file" %X) ||
    log_fail "failed to read in-memory atime for $touch_file"
live_mtime=$(get_inode_time "$touch_file" %Y) ||
    log_fail "failed to read in-memory mtime for $touch_file"
live_ctime=$(get_inode_time "$touch_file" %Z) ||
    log_fail "failed to read in-memory ctime for $touch_file"
assert_eq "touch -a in-memory atime" "$live_atime" "$new_atime"
assert_eq "touch -a in-memory mtime" "$live_mtime" "$old_mtime"
assert_gt "touch -a in-memory ctime" "$live_ctime" "$touch_base_ctime"

sync_pool "$TESTPOOL" true
read_disk_times "$ds" "$touch_obj" ||
    log_fail "failed to read on-disk times after touch -a"
assert_eq "touch -a on-disk atime" "$disk_atime" "$new_atime"
assert_eq "touch -a on-disk mtime" "$disk_mtime" "$old_mtime"
assert_eq "touch -a on-disk ctime" "$disk_ctime" "$live_ctime"

touch_ctime=$live_ctime
wait_next_second "$touch_ctime" ||
    log_fail "system clock did not pass $touch_ctime"

log_must touch -m -d "@$new_mtime" "$touch_file"
live_atime=$(get_inode_time "$touch_file" %X) ||
    log_fail "failed to read in-memory atime for $touch_file"
live_mtime=$(get_inode_time "$touch_file" %Y) ||
    log_fail "failed to read in-memory mtime for $touch_file"
live_ctime=$(get_inode_time "$touch_file" %Z) ||
    log_fail "failed to read in-memory ctime for $touch_file"
assert_eq "touch -m in-memory atime" "$live_atime" "$new_atime"
assert_eq "touch -m in-memory mtime" "$live_mtime" "$new_mtime"
assert_gt "touch -m in-memory ctime" "$live_ctime" "$touch_ctime"

sync_pool "$TESTPOOL" true
read_disk_times "$ds" "$touch_obj" ||
    log_fail "failed to read on-disk times after touch -m"
assert_eq "touch -m on-disk atime" "$disk_atime" "$new_atime"
assert_eq "touch -m on-disk mtime" "$disk_mtime" "$new_mtime"
assert_eq "touch -m on-disk ctime" "$disk_ctime" "$live_ctime"

# 4. fsync flushes the pending lazy atime.
#
log_note "fsync lazy timestamp fallback"

live_atime=$(read_and_sync "$fsync_file" "$old_atime" fsync) ||
    log_fail "read/fsync failed on $fsync_file"
assert_num "fsync in-memory atime" "$live_atime"
assert_gt "fsync in-memory atime" "$live_atime" "$old_atime"
log_note "fsync in-memory atime: $live_atime"

sync_pool "$TESTPOOL" true
read_disk_times "$ds" "$fsync_obj" ||
    log_fail "failed to read on-disk atime after fsync"
assert_eq "fsync on-disk atime" "$disk_atime" "$live_atime"

log_must sync
sync_pool "$TESTPOOL" true
read_disk_times "$ds" "$fsync_obj" ||
    log_fail "failed to read on-disk atime after fsync sync"
assert_eq "fsync on-disk atime after sync" "$disk_atime" "$live_atime"

# 5. fdatasync leaves the pending lazy atime until a later fsync.
#
log_note "fdatasync lazy timestamp fallback"

live_atime=$(read_and_sync "$fdatasync_file" "$old_atime" fdatasync) ||
    log_fail "read/fdatasync failed on $fdatasync_file"
assert_num "fdatasync in-memory atime" "$live_atime"
assert_gt "fdatasync in-memory atime" "$live_atime" "$old_atime"
log_note "fdatasync in-memory atime: $live_atime"

sync_pool "$TESTPOOL" true
read_disk_times "$ds" "$fdatasync_obj" ||
    log_fail "failed to read on-disk atime after fdatasync"
assert_eq "fdatasync on-disk atime" "$disk_atime" "$old_atime"

log_must sync_file "$fdatasync_file" fsync
sync_pool "$TESTPOOL" true
read_disk_times "$ds" "$fdatasync_obj" ||
    log_fail "failed to read on-disk atime after later fsync"
assert_eq "fsync after fdatasync on-disk atime" "$disk_atime" \
    "$live_atime"

# 6. Optional posix ACL shortcut.
#
if [[ $acl_test == true ]]; then
	log_note "posix ACL shortcut under lazytime"

	wait_next_second "$acl_base_ctime" ||
	    log_fail "system clock did not pass $acl_base_ctime"

	log_must setfacl -m u:nobody:r-- "$acl_file"
	live_atime=$(get_inode_time "$acl_file" %X) ||
	    log_fail "failed to read in-memory atime for $acl_file"
	live_mtime=$(get_inode_time "$acl_file" %Y) ||
	    log_fail "failed to read in-memory mtime for $acl_file"
	live_ctime=$(get_inode_time "$acl_file" %Z) ||
	    log_fail "failed to read in-memory ctime for $acl_file"
	live_mode=$(get_inode_time "$acl_file" %a) ||
	    log_fail "failed to read in-memory mode for $acl_file"
	assert_eq "ACL in-memory mode" "$live_mode" "640"
	assert_eq "ACL in-memory atime" "$live_atime" "$old_atime"
	assert_eq "ACL in-memory mtime" "$live_mtime" "$old_mtime"
	assert_gt "ACL in-memory ctime" "$live_ctime" "$acl_base_ctime"

	acl_text=$(getfacl -cp "$acl_file") ||
	    log_fail "getfacl failed on $acl_file"
	if [[ $acl_text != *"user:nobody:r--"* ]]; then
		log_fail "ACL lacks user:nobody:r-- after setfacl"
	fi

	sync_pool "$TESTPOOL" true
	read_disk_times "$ds" "$acl_obj" ||
	    log_fail "failed to read on-disk times after setfacl"
	assert_eq "ACL on-disk mode" "$disk_mode" "100640"
	assert_eq "ACL on-disk atime" "$disk_atime" "$old_atime"
	assert_eq "ACL on-disk mtime" "$disk_mtime" "$old_mtime"
	assert_eq "ACL on-disk ctime" "$disk_ctime" "$live_ctime"

	log_must sync
	log_must zpool export "$TESTPOOL"
	import_testpool
	if ! ismounted "$mtpt" zfs; then
		log_must zfs mount "$ds"
	fi

	acl_text=$(getfacl -cp "$acl_file") ||
	    log_fail "getfacl failed after import on $acl_file"
	if [[ $acl_text != *"user:nobody:r--"* ]]; then
		log_fail "ACL lost across export/import"
	fi
	read_disk_times "$ds" "$acl_obj" ||
	    log_fail "failed to read on-disk times after import"
	assert_eq "ACL on-disk mode after import" "$disk_mode" "100640"
	assert_eq "ACL on-disk ctime after import" \
	    "$disk_ctime" "$live_ctime"

	log_must setfacl -b "$acl_file"
	acl_text=$(getfacl -cp "$acl_file") ||
	    log_fail "getfacl failed after setfacl -b"
	if [[ $acl_text == *"user:nobody"* ]]; then
		log_fail "setfacl -b left user:nobody in the ACL"
	fi
fi

log_pass "lazytime CMTIME, xattr/ACL shortcuts and fsync lazy atime pass"
