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
#	Verify that reads from read-only mounts and snapshots succeed and
#	leave on-disk object times unchanged.
#
# STRATEGY:
#	1. Set atime=on and relatime=off, create a file with fixed old
#	   atime/mtime, sync and record the baseline on-disk times.
#	2. Snapshot the dataset, read the file through the snapshot mount,
#	   and verify the snapshot object's on-disk times are unchanged.
#	3. Set readonly=on, read the file, and verify the read succeeds
#	   without EROFS and the on-disk times are unchanged.
#	4. Remount the dataset read-only, read the file, verify the same,
#	   and restore the read-write mount.
#

verify_runnable "both"

if ! is_linux; then
	log_unsupported "update_time is Linux-only"
fi

log_assert "readonly and snapshot reads leave on-disk times unchanged"

mtpt=""
file=""
obj=""
ds="$TESTPOOL/$TESTFS"
snap=""
snapmtpt=""
snapfile=""
props_dirty=0
readonly_on=0
remounted_ro=0
sentinel="update_time_003_sentinel"
fixed_atime=1000000000
fixed_mtime=1000000001

function path_is_mounted
{
	LC_ALL=C awk -v p="$1" '
	    $2 == p && $3 == "zfs" { found = 1 }
	    END { exit !found }' /proc/mounts
}

function wait_next_second
{
	typeset now
	typeset cur
	typeset -i i

	now=$(LC_ALL=C date +%s)
	for ((i = 0; i < 100; i++)); do
		sleep 0.1
		cur=$(LC_ALL=C date +%s)
		if (( cur >= now + 2 )); then
			return 0
		fi
	done

	print -u2 "clock did not pass the next second"
	return 1
}

function get_disk_time # <dataset> <object> <field>
{
	typeset dataset=$1
	typeset object=$2
	typeset field=$3
	typeset out
	typeset str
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

	str=$(print -r -- "$out" |
	    awk -F '\t' -v f="$field" '$2 == f { print $3; exit }')
	if [[ -z $str ]]; then
		print -u2 "no $field field in zdb output for $dataset $object"
		return 1
	fi

	epoch=$(LC_ALL=C date -d "$str" +%s 2>/dev/null)
	status=$?
	if (( status != 0 )) ||
	    [[ -z $epoch || $epoch == *[!0-9]* ]]; then
		print -u2 "cannot convert zdb $field '$str' to epoch"
		return 1
	fi

	print -r -- "$epoch"
}

function check_disk_times # <dataset> <object> <label> <a> <m> <c>
{
	typeset dataset=$1
	typeset object=$2
	typeset label=$3
	typeset exp_atime=$4
	typeset exp_mtime=$5
	typeset exp_ctime=$6
	typeset got_atime got_mtime got_ctime

	got_atime=$(get_disk_time "$dataset" "$object" atime) ||
	    log_fail "$label: cannot read on-disk atime"
	got_mtime=$(get_disk_time "$dataset" "$object" mtime) ||
	    log_fail "$label: cannot read on-disk mtime"
	got_ctime=$(get_disk_time "$dataset" "$object" ctime) ||
	    log_fail "$label: cannot read on-disk ctime"

	if (( got_atime != exp_atime )); then
		log_fail "$label: on-disk atime $got_atime != $exp_atime"
	fi
	if (( got_mtime != exp_mtime )); then
		log_fail "$label: on-disk mtime $got_mtime != $exp_mtime"
	fi
	if (( got_ctime != exp_ctime )); then
		log_fail "$label: on-disk ctime $got_ctime != $exp_ctime"
	fi

	log_note "$label: on-disk times unchanged (atime=$got_atime" \
	    "mtime=$got_mtime ctime=$got_ctime)"
}

function read_file_ok # <path> <label>
{
	typeset path=$1
	typeset label=$2
	typeset out
	typeset status

	out=$(cat "$path" 2>&1)
	status=$?
	if (( status != 0 )); then
		log_fail "$label: read of $path exited $status: $out"
	fi
	case "$out" in
	*"Read-only file system"*|*EROFS*|*panic*|*"BUG:"*)
		log_fail "$label: read of $path reported an error: $out"
		;;
	esac
	if [[ $out != "$sentinel" ]]; then
		log_fail "$label: read of $path returned '$out'," \
		    "expected '$sentinel'"
	fi
	log_note "$label: read of $path succeeded with expected data"
}

function cleanup
{
	if (( readonly_on )); then
		if datasetexists "$ds"; then
			log_must zfs set readonly=off "$ds"
		fi
		readonly_on=0
	fi
	if (( remounted_ro )); then
		if [[ -n $mtpt ]] && path_is_mounted "$mtpt"; then
			log_must mount -i -o remount,rw "$mtpt"
		fi
		remounted_ro=0
	fi
	if [[ -n $snapmtpt ]] && path_is_mounted "$snapmtpt"; then
		log_must umount "$snapmtpt"
	fi
	if [[ -n $snap ]] && snapexists "$ds@$snap"; then
		log_must zfs destroy "$ds@$snap"
	fi
	if [[ -n $file && -e $file ]]; then
		log_must rm -f "$file"
	fi
	if (( props_dirty )) && datasetexists "$ds"; then
		log_must zfs inherit atime "$ds"
		log_must zfs inherit relatime "$ds"
		props_dirty=0
	fi

	return 0
}

log_onexit cleanup

mtpt=$(get_prop mountpoint "$ds") ||
    log_fail "failed to get mountpoint for $ds"
if [[ -z $mtpt ]]; then
	log_fail "empty mountpoint for $ds"
fi
file="$mtpt/update_time_003.$$.file"

props_dirty=1
log_must zfs set atime=on "$ds"
log_must zfs set relatime=off "$ds"

log_must eval "print -r -- \"$sentinel\" > \"$file\""
obj=$(get_objnum "$file") ||
    log_fail "failed to get object number for $file"
if [[ -z $obj || $obj == *[!0-9]* ]]; then
	log_fail "invalid object number '$obj' for $file"
fi

log_must touch -a -d "@$fixed_atime" "$file"
log_must touch -m -d "@$fixed_mtime" "$file"
# Start the baseline in a new second so a later update is visible.
wait_next_second || log_fail "clock did not roll to the next second"
log_must sync
sync_pool "$TESTPOOL" true

base_atime=$(get_disk_time "$ds" "$obj" atime) ||
    log_fail "failed to read baseline on-disk atime for $file"
base_mtime=$(get_disk_time "$ds" "$obj" mtime) ||
    log_fail "failed to read baseline on-disk mtime for $file"
base_ctime=$(get_disk_time "$ds" "$obj" ctime) ||
    log_fail "failed to read baseline on-disk ctime for $file"
log_note "baseline on-disk times: atime=$base_atime" \
    "mtime=$base_mtime ctime=$base_ctime"
if (( base_atime != fixed_atime )); then
	log_fail "baseline on-disk atime is $base_atime," \
	    "expected $fixed_atime"
fi
if (( base_mtime != fixed_mtime )); then
	log_fail "baseline on-disk mtime is $base_mtime," \
	    "expected $fixed_mtime"
fi
if (( base_ctime <= fixed_mtime )); then
	log_fail "baseline ctime $base_ctime is not newer than" \
	    "fixed mtime $fixed_mtime"
fi

snap="update_time_003_$$"
log_must zfs snapshot "$ds@$snap"
snapmtpt=$(snapshot_mountpoint "$ds@$snap")
if [[ -z $snapmtpt ]]; then
	log_fail "empty snapshot mountpoint for $ds@$snap"
fi
snapfile="$snapmtpt/${file##*/}"
# Opening a path below .zfs/snapshot/<snap> triggers the automount.
read_file_ok "$snapfile" "snapshot read"
if ! path_is_mounted "$snapmtpt"; then
	log_fail "snapshot $ds@$snap is not mounted at $snapmtpt"
fi
# zdb reads the on-disk snapshot, not the live inode times.
check_disk_times "$ds@$snap" "$obj" "snapshot object" \
    "$base_atime" "$base_mtime" "$base_ctime"

log_must zfs set readonly=on "$ds"
readonly_on=1
read_file_ok "$file" "readonly property read"
sync_pool "$TESTPOOL" true
check_disk_times "$ds" "$obj" "readonly property object" \
    "$base_atime" "$base_mtime" "$base_ctime"
log_must zfs set readonly=off "$ds"
readonly_on=0

log_must mount -i -o remount,ro "$mtpt"
remounted_ro=1
read_file_ok "$file" "read-only remount read"
sync_pool "$TESTPOOL" true
check_disk_times "$ds" "$obj" "read-only remount object" \
    "$base_atime" "$base_mtime" "$base_ctime"
log_must mount -i -o remount,rw "$mtpt"
remounted_ro=0

log_pass "readonly and snapshot reads keep on-disk times unchanged."
