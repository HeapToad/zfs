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
#	Stress concurrent timestamp updates on a non-lazy ZFS mount, then
#	verify explicit utime preserves atime and all fields remain
#	monotonic and consistent on disk.
#
# STRATEGY:
#	1. Set atime=on, relatime=off and xattr=dir.  Create a 1 MiB file
#	   and record baseline in-memory and on-disk times.
#	2. Without a reader, do a write, an mmap store and an xattr set.
#	   Verify atime is unchanged while mtime and ctime advance.
#	3. Run reader, writer, mmap and xattr workers concurrently for a
#	   few seconds.  Verify atime advances and no field regresses.
#	4. With workers stopped, apply two os.utime() calls that preserve
#	   atime and set increasing mtime values.
#	5. Sync, export and import the pool and verify the final times.
#

verify_runnable "both"

if ! is_linux; then
	log_unsupported "update_time is Linux-only"
fi

log_assert "concurrent timestamp updates keep fields isolated and monotonic"

mtpt=""
file=""
obj=""
ds="$TESTPOOL/$TESTFS"
workdir=""
worker=""
worker_pids=""
started_roles=""
props_dirty=0
pool_exported=0
sentinel_atime=1000000000
fixed_mtime=1000000001
last_mtime_sentinel=0
last_post_sync_ctime=0
# Keep nanosecond arithmetic in 64-bit integers.
typeset -li p2_atime_sec utime_mtime1 utime_mtime2
typeset -li mtime1_ns mtime2_ns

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

function get_inode_ns # <path>
{
	typeset path=$1
	typeset out
	typeset status

	out=$(python3 -c '
import os
import sys
st = os.stat(sys.argv[1])
print(st.st_atime_ns, st.st_mtime_ns, st.st_ctime_ns)
' "$path" 2>/dev/null)
	status=$?
	if (( status != 0 )) || [[ -z $out ]]; then
		print -u2 "cannot get inode times for $path"
		return 1
	fi

	print -r -- "$out"
}

function parse_disk_time # <zdb output> <field>
{
	typeset out=$1
	typeset field=$2
	typeset str
	typeset epoch
	typeset status

	str=$(print -r -- "$out" |
	    awk -F '\t' -v f="$field" '$2 == f { print $3; exit }')
	if [[ -z $str ]]; then
		print -u2 "no $field field in zdb output"
		return 1
	fi

	epoch=$(LC_ALL=C date -d "$str" +%s 2>/dev/null)
	status=$?
	if (( status != 0 )) || [[ -z $epoch || $epoch == *[!0-9]* ]]; then
		print -u2 "cannot convert zdb $field '$str' to epoch"
		return 1
	fi

	print -r -- "$epoch"
}

function get_disk_times # <dataset> <object>
{
	typeset dataset=$1
	typeset object=$2
	typeset out
	typeset atime mtime ctime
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

	atime=$(parse_disk_time "$out" atime) || return 1
	mtime=$(parse_disk_time "$out" mtime) || return 1
	ctime=$(parse_disk_time "$out" ctime) || return 1

	print -r -- "$atime $mtime $ctime"
}

function start_worker # <role>
{
	typeset role=$1
	typeset pid

	python3 "$worker" "$role" "$file" "$workdir" \
	    > "$workdir/$role.log" 2>&1 &
	pid=$!
	worker_pids="$worker_pids $pid"
	started_roles="$started_roles $role"

	return 0
}

function stop_all_workers
{
	typeset role pid
	typeset -i i
	typeset -i all_done
	typeset -i alive

	if [[ -z $worker_pids ]]; then
		return 0
	fi

	if [[ -n $workdir && -d $workdir ]]; then
		: > "$workdir/stop"
		for ((i = 0; i < 40; i++)); do
			all_done=1
			for role in $started_roles; do
				[[ -e $workdir/done.$role ]] || all_done=0
			done
			(( all_done )) && break
			sleep 0.1
		done
	fi

	for pid in $worker_pids; do
		if kill -0 "$pid" 2>/dev/null; then
			kill "$pid" 2>/dev/null
		fi
	done

	# Give the workers time to exit before killing them.
	#
	for ((i = 0; i < 30; i++)); do
		alive=0
		for pid in $worker_pids; do
			if kill -0 "$pid" 2>/dev/null; then
				alive=1
			fi
		done
		(( alive == 0 )) && break
		sleep 0.1
	done

	for pid in $worker_pids; do
		if kill -0 "$pid" 2>/dev/null; then
			kill -9 "$pid" 2>/dev/null
		fi
	done
	for pid in $worker_pids; do
		wait "$pid" 2>/dev/null
	done
	worker_pids=""

	return 0
}

function wait_workers_ready
{
	typeset role
	typeset -i i
	typeset -i all_ready

	for ((i = 0; i < 100; i++)); do
		all_ready=1
		for role in $started_roles; do
			[[ -e $workdir/ready.$role ]] || all_ready=0
		done
		(( all_ready )) && return 0
		sleep 0.1
	done

	return 1
}

function worker_ops # <role>
{
	typeset role=$1
	typeset opsfile="$workdir/ops.$role"
	typeset val

	[[ -f $opsfile ]] || return 1
	val=$(cat "$opsfile" 2>/dev/null) || return 1
	if [[ -z $val || $val == *[!0-9]* ]]; then
		return 1
	fi

	print -r -- "$val"
}

function import_testpool
{
	if ! zpool import "$TESTPOOL" >/dev/null 2>&1; then
		log_must zpool import -d "$TEST_BASE_DIR" "$TESTPOOL"
	fi
}

function cleanup
{
	stop_all_workers

	if (( pool_exported )) && ! poolexists "$TESTPOOL"; then
		import_testpool
	fi
	pool_exported=0

	if [[ -n $workdir && -d $workdir ]]; then
		log_must rm -rf "$workdir"
	fi
	if [[ -n $file && -e $file ]]; then
		log_must rm -f "$file"
	fi
	if (( props_dirty )) && datasetexists "$ds"; then
		log_must zfs inherit atime "$ds"
		log_must zfs inherit relatime "$ds"
		log_must zfs inherit xattr "$ds"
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
workdir=$(mktemp -d "$TEST_BASE_DIR/update_time_004.XXXXXX") ||
    log_fail "failed to create temp directory"
file="$mtpt/update_time_004.$$.file"
worker="$workdir/worker.py"

cat > "$worker" <<'PYEOF'
import mmap
import os
import sys
import time

MAX_WAIT = 10.0
MAX_RUN = 8.0
SLEEP = 0.002
BUF = 4096


def flag_path(workdir, name):
    return os.path.join(workdir, name)


def has_flag(workdir, name):
    return os.path.exists(flag_path(workdir, name))


def set_flag(workdir, name, value=""):
    path = flag_path(workdir, name)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(str(value))
    os.replace(tmp, path)


def do_op(role, path, count):
    if role == "reader":
        with open(path, "rb") as f:
            f.read(BUF)
    elif role == "writer":
        fd = os.open(path, os.O_RDWR)
        try:
            size = os.fstat(fd).st_size
            blocks = max(1, size // BUF)
            off = (count % blocks) * BUF
            data = bytes([count & 0xff]) * BUF
            os.pwrite(fd, data, off)
        finally:
            os.close(fd)
    elif role == "mmap":
        # O_NOATIME keeps atime unchanged.
        fd = os.open(path, os.O_RDWR | os.O_NOATIME)
        try:
            mm = mmap.mmap(fd, 0, mmap.MAP_SHARED,
                           mmap.PROT_READ | mmap.PROT_WRITE)
            try:
                off = (count % 16) * BUF
                _ = mm[off]
                mm[off] = count & 0xff
            finally:
                mm.close()
        finally:
            os.close(fd)
    elif role == "xattr":
        val = ("v%d" % count).encode()
        os.setxattr(path, "user.update_time_004", val)
    else:
        raise ValueError("unknown role: " + role)


def main():
    role = sys.argv[1]
    path = sys.argv[2]

    if role == "write_once":
        do_op("writer", path, 1)
        return
    if role == "mmap_once":
        do_op("mmap", path, 1)
        return
    if role == "xattr_once":
        do_op("xattr", path, 7)
        return
    if role == "utime_once":
        old_atime_ns = int(sys.argv[3])
        new_mtime_ns = int(sys.argv[4])
        os.utime(path, ns=(old_atime_ns, new_mtime_ns))
        return

    workdir = sys.argv[3]
    set_flag(workdir, "ready." + role, os.getpid())
    wait_deadline = time.monotonic() + MAX_WAIT
    while not has_flag(workdir, "go"):
        if has_flag(workdir, "stop") or time.monotonic() > wait_deadline:
            set_flag(workdir, "ops." + role, 0)
            set_flag(workdir, "done." + role, 0)
            return
        time.sleep(0.02)

    count = 0
    run_deadline = time.monotonic() + MAX_RUN
    while not has_flag(workdir, "stop") and time.monotonic() < run_deadline:
        do_op(role, path, count)
        count += 1
        time.sleep(SLEEP)
    set_flag(workdir, "ops." + role, count)
    set_flag(workdir, "done." + role, count)


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        role = sys.argv[1] if len(sys.argv) > 1 else "unknown"
        if role in ("reader", "writer", "mmap", "xattr") and \
                len(sys.argv) > 3:
            try:
                set_flag(sys.argv[3], "error." + role, str(exc))
            except Exception:
                pass
        raise
PYEOF
if [[ ! -s $worker ]]; then
	log_fail "failed to write worker script $worker"
fi

props_dirty=1
log_must zfs set atime=on "$ds"
log_must zfs set relatime=off "$ds"
log_must zfs set xattr=dir "$ds"

log_must touch "$file"
log_must truncate -s 1048576 "$file"
log_must touch -a -d "@$sentinel_atime" "$file"
log_must touch -m -d "@$fixed_mtime" "$file"

obj=$(get_objnum "$file") ||
    log_fail "failed to get object number for $file"
if [[ -z $obj || $obj == *[!0-9]* ]]; then
	log_fail "invalid object number '$obj' for $file"
fi

wait_next_second || log_fail "clock did not advance to next second"
log_must sync
sync_pool "$TESTPOOL" true

base_disk=$(get_disk_times "$ds" "$obj") ||
    log_fail "failed to read baseline on-disk times"
read -r base_atime base_mtime base_ctime <<< "$base_disk"
log_note "baseline on-disk times:" \
    "atime=$base_atime mtime=$base_mtime ctime=$base_ctime"
if (( base_atime != sentinel_atime )); then
	log_fail "baseline on-disk atime is $base_atime," \
	    "expected $sentinel_atime"
fi
if (( base_mtime != fixed_mtime )); then
	log_fail "baseline on-disk mtime is $base_mtime," \
	    "expected $fixed_mtime"
fi

base_in=$(get_inode_ns "$file") ||
    log_fail "failed to read baseline in-memory times"
read -r base_atime_ns base_mtime_ns base_ctime_ns <<< "$base_in"
if (( base_atime_ns != sentinel_atime * 1000000000 )); then
	log_fail "baseline in-memory atime is $base_atime_ns ns," \
	    "expected $sentinel_atime s"
fi
if (( base_mtime_ns != fixed_mtime * 1000000000 )); then
	log_fail "baseline in-memory mtime is $base_mtime_ns ns," \
	    "expected $fixed_mtime s"
fi
if (( base_ctime_ns / 1000000000 != base_ctime )); then
	log_fail "baseline ctime seconds mismatch: $base_ctime_ns ns" \
	    "vs on-disk $base_ctime"
fi
last_mtime_sentinel=$base_mtime
last_post_sync_ctime=$base_ctime

log_note "phase 1: no-reader atime sentinel"
log_must python3 "$worker" write_once "$file"
log_must python3 "$worker" mmap_once "$file"
log_must python3 "$worker" xattr_once "$file"

p1_in=$(get_inode_ns "$file") ||
    log_fail "failed to read phase 1 in-memory times"
read -r p1_atime_ns p1_mtime_ns p1_ctime_ns <<< "$p1_in"
if (( p1_atime_ns != sentinel_atime * 1000000000 )); then
	log_fail "phase 1 changed atime sentinel to $p1_atime_ns ns"
fi
if (( p1_mtime_ns <= base_mtime_ns )); then
	log_fail "phase 1 mtime did not advance: $p1_mtime_ns ns"
fi
if (( p1_ctime_ns <= base_ctime_ns )); then
	log_fail "phase 1 ctime did not advance: $p1_ctime_ns ns"
fi

sync_pool "$TESTPOOL" true
p1_disk=$(get_disk_times "$ds" "$obj") ||
    log_fail "failed to read phase 1 on-disk times"
read -r p1_disk_atime p1_disk_mtime p1_disk_ctime <<< "$p1_disk"
log_note "phase 1 on-disk times:" \
    "atime=$p1_disk_atime mtime=$p1_disk_mtime ctime=$p1_disk_ctime"
if (( p1_disk_atime != sentinel_atime )); then
	log_fail "phase 1 on-disk atime changed: $p1_disk_atime"
fi
if (( p1_disk_mtime < last_mtime_sentinel )); then
	log_fail "phase 1 on-disk mtime regressed: $p1_disk_mtime <" \
	    "$last_mtime_sentinel"
fi
if (( p1_disk_ctime < last_post_sync_ctime )); then
	log_fail "phase 1 on-disk ctime regressed: $p1_disk_ctime <" \
	    "$last_post_sync_ctime"
fi
last_mtime_sentinel=$p1_disk_mtime
last_post_sync_ctime=$p1_disk_ctime

log_note "phase 2: concurrent reader, writer, mmap and xattr workers"
phase2_start_sec=$(LC_ALL=C date +%s)
start_worker reader
start_worker writer
start_worker mmap
start_worker xattr
if ! wait_workers_ready; then
	log_fail "workers did not reach ready barrier"
fi
log_must touch "$workdir/go"
sleep 3

phase2_sample=$(get_inode_ns "$file") ||
    log_fail "failed to read in-memory times during phase 2"
read -r p2_atime_ns p2_mtime_ns p2_ctime_ns <<< "$phase2_sample"
phase2_now_sec=$(LC_ALL=C date +%s)
((p2_atime_sec = p2_atime_ns / 1000000000))
if (( p2_atime_ns < p1_atime_ns )); then
	log_fail "phase 2 atime regressed: $p2_atime_ns ns" \
	    "< $p1_atime_ns ns"
fi
if (( p2_atime_sec == sentinel_atime )); then
	log_fail "phase 2 reader did not advance atime from sentinel"
fi
if (( p2_atime_sec < phase2_start_sec )); then
	log_fail "phase 2 atime $p2_atime_sec predates phase start" \
	    "$phase2_start_sec"
fi
if (( p2_atime_sec > phase2_now_sec + 1 )); then
	log_fail "phase 2 atime $p2_atime_sec is ahead of clock" \
	    "$phase2_now_sec"
fi
if (( p2_mtime_ns < p1_mtime_ns )); then
	log_fail "phase 2 mtime regressed: $p2_mtime_ns ns" \
	    "< $p1_mtime_ns ns"
fi
if (( p2_ctime_ns < p1_ctime_ns )); then
	log_fail "phase 2 ctime regressed: $p2_ctime_ns ns" \
	    "< $p1_ctime_ns ns"
fi

stop_all_workers
for role in reader writer mmap xattr; do
	if ! ops=$(worker_ops "$role"); then
		logtext=$(cat "$workdir/$role.log" 2>/dev/null)
		log_fail "missing operations count for $role: $logtext"
	fi
	if (( ops <= 0 )); then
		log_fail "$role worker ran no operations"
	fi
	log_note "$role worker operations: $ops"
done

p2_end=$(get_inode_ns "$file") ||
    log_fail "failed to read in-memory times after phase 2"
read -r p2_end_atime_ns p2_end_mtime_ns p2_end_ctime_ns <<< "$p2_end"
if (( p2_end_atime_ns < p2_atime_ns )); then
	log_fail "phase 2 atime regressed after stop:" \
	    "$p2_end_atime_ns ns < $p2_atime_ns ns"
fi
if (( p2_end_mtime_ns < p2_mtime_ns )); then
	log_fail "phase 2 mtime regressed after stop:" \
	    "$p2_end_mtime_ns ns < $p2_mtime_ns ns"
fi
if (( p2_end_ctime_ns < p2_ctime_ns )); then
	log_fail "phase 2 ctime regressed after stop:" \
	    "$p2_end_ctime_ns ns < $p2_ctime_ns ns"
fi
if (( p2_end_atime_ns / 1000000000 == sentinel_atime )); then
	log_fail "phase 2 atime is still the sentinel after stop"
fi

log_must sync
sync_pool "$TESTPOOL" true
p2_disk=$(get_disk_times "$ds" "$obj") ||
    log_fail "failed to read phase 2 on-disk times"
read -r p2_disk_atime p2_disk_mtime p2_disk_ctime <<< "$p2_disk"
log_note "phase 2 on-disk times:" \
    "atime=$p2_disk_atime mtime=$p2_disk_mtime ctime=$p2_disk_ctime"
if (( p2_disk_atime != p2_end_atime_ns / 1000000000 )); then
	log_fail "phase 2 on-disk atime $p2_disk_atime !=" \
	    "live $((p2_end_atime_ns / 1000000000))"
fi
if (( p2_disk_mtime != p2_end_mtime_ns / 1000000000 )); then
	log_fail "phase 2 on-disk mtime $p2_disk_mtime !=" \
	    "live $((p2_end_mtime_ns / 1000000000))"
fi
if (( p2_disk_ctime != p2_end_ctime_ns / 1000000000 )); then
	log_fail "phase 2 on-disk ctime $p2_disk_ctime !=" \
	    "live $((p2_end_ctime_ns / 1000000000))"
fi
if (( p2_disk_mtime < last_mtime_sentinel )); then
	log_fail "phase 2 on-disk mtime regressed: $p2_disk_mtime <" \
	    "$last_mtime_sentinel"
fi
if (( p2_disk_ctime < last_post_sync_ctime )); then
	log_fail "phase 2 on-disk ctime regressed: $p2_disk_ctime <" \
	    "$last_post_sync_ctime"
fi
last_mtime_sentinel=$p2_disk_mtime
last_post_sync_ctime=$p2_disk_ctime

log_note "phase 3: explicit utime preserves atime"
now_sec=$(LC_ALL=C date +%s)
((utime_mtime1 = now_sec + 100))
((utime_mtime2 = utime_mtime1 + 10))

wait_next_second || log_fail "clock did not advance before utime 1"
cur_in=$(get_inode_ns "$file") ||
    log_fail "failed to read in-memory times before utime 1"
read -r old_atime_ns old_mtime_ns old_ctime_ns <<< "$cur_in"
if (( old_atime_ns != p2_end_atime_ns )); then
	log_fail "atime changed before utime 1: $old_atime_ns ns" \
	    "!= $p2_end_atime_ns ns"
fi
if (( old_mtime_ns != p2_end_mtime_ns )); then
	log_fail "mtime changed before utime 1: $old_mtime_ns ns" \
	    "!= $p2_end_mtime_ns ns"
fi
((mtime1_ns = utime_mtime1 * 1000000000))
log_must python3 "$worker" utime_once "$file" \
    "$old_atime_ns" "$mtime1_ns"

u1_in=$(get_inode_ns "$file") ||
    log_fail "failed to read in-memory times after utime 1"
read -r u1_atime_ns u1_mtime_ns u1_ctime_ns <<< "$u1_in"
if (( u1_atime_ns != old_atime_ns )); then
	log_fail "utime 1 changed atime: $u1_atime_ns ns" \
	    "!= $old_atime_ns ns"
fi
if (( u1_mtime_ns != mtime1_ns )); then
	log_fail "utime 1 mtime is $u1_mtime_ns ns," \
	    "expected $mtime1_ns ns"
fi
if (( u1_ctime_ns <= old_ctime_ns )); then
	log_fail "utime 1 ctime did not advance: $u1_ctime_ns ns" \
	    "<= $old_ctime_ns ns"
fi

sync_pool "$TESTPOOL" true
p3a_disk=$(get_disk_times "$ds" "$obj") ||
    log_fail "failed to read on-disk times after utime 1"
read -r p3a_atime p3a_mtime p3a_ctime <<< "$p3a_disk"
log_note "phase 3 utime 1 on-disk:" \
    "atime=$p3a_atime mtime=$p3a_mtime ctime=$p3a_ctime"
if (( p3a_atime != old_atime_ns / 1000000000 )); then
	log_fail "utime 1 on-disk atime $p3a_atime !=" \
	    "$((old_atime_ns / 1000000000))"
fi
if (( p3a_mtime != utime_mtime1 )); then
	log_fail "utime 1 on-disk mtime $p3a_mtime !=" \
	    "$utime_mtime1"
fi
if (( p3a_mtime < last_mtime_sentinel )); then
	log_fail "utime 1 on-disk mtime regressed: $p3a_mtime <" \
	    "$last_mtime_sentinel"
fi
if (( p3a_ctime <= last_post_sync_ctime )); then
	log_fail "utime 1 on-disk ctime did not advance:" \
	    "$p3a_ctime <= $last_post_sync_ctime"
fi
last_mtime_sentinel=$utime_mtime1
last_post_sync_ctime=$p3a_ctime

wait_next_second || log_fail "clock did not advance before utime 2"
cur_in=$(get_inode_ns "$file") ||
    log_fail "failed to read in-memory times before utime 2"
read -r old_atime_ns old_mtime_ns old_ctime_ns <<< "$cur_in"
if (( old_atime_ns != u1_atime_ns )); then
	log_fail "atime changed before utime 2: $old_atime_ns ns" \
	    "!= $u1_atime_ns ns"
fi
if (( old_mtime_ns != mtime1_ns )); then
	log_fail "mtime changed before utime 2: $old_mtime_ns ns" \
	    "!= $mtime1_ns ns"
fi
((mtime2_ns = utime_mtime2 * 1000000000))
if (( mtime2_ns <= mtime1_ns )); then
	log_fail "utime sentinels are not increasing"
fi
log_must python3 "$worker" utime_once "$file" \
    "$old_atime_ns" "$mtime2_ns"

u2_in=$(get_inode_ns "$file") ||
    log_fail "failed to read in-memory times after utime 2"
read -r u2_atime_ns u2_mtime_ns u2_ctime_ns <<< "$u2_in"
if (( u2_atime_ns != old_atime_ns )); then
	log_fail "utime 2 changed atime: $u2_atime_ns ns" \
	    "!= $old_atime_ns ns"
fi
if (( u2_mtime_ns != mtime2_ns )); then
	log_fail "utime 2 mtime is $u2_mtime_ns ns," \
	    "expected $mtime2_ns ns"
fi
if (( u2_ctime_ns <= old_ctime_ns )); then
	log_fail "utime 2 ctime did not advance: $u2_ctime_ns ns" \
	    "<= $old_ctime_ns ns"
fi

sync_pool "$TESTPOOL" true
p3b_disk=$(get_disk_times "$ds" "$obj") ||
    log_fail "failed to read on-disk times after utime 2"
read -r p3b_atime p3b_mtime p3b_ctime <<< "$p3b_disk"
log_note "phase 3 utime 2 on-disk:" \
    "atime=$p3b_atime mtime=$p3b_mtime ctime=$p3b_ctime"
if (( p3b_atime != old_atime_ns / 1000000000 )); then
	log_fail "utime 2 on-disk atime $p3b_atime !=" \
	    "$((old_atime_ns / 1000000000))"
fi
if (( p3b_mtime != utime_mtime2 )); then
	log_fail "utime 2 on-disk mtime $p3b_mtime !=" \
	    "$utime_mtime2"
fi
if (( p3b_mtime < last_mtime_sentinel )); then
	log_fail "utime 2 on-disk mtime regressed: $p3b_mtime <" \
	    "$last_mtime_sentinel"
fi
if (( p3b_ctime <= last_post_sync_ctime )); then
	log_fail "utime 2 on-disk ctime did not advance:" \
	    "$p3b_ctime <= $last_post_sync_ctime"
fi
last_mtime_sentinel=$utime_mtime2
last_post_sync_ctime=$p3b_ctime

log_note "phase 4: quiesce, sync and export/import verify"
if [[ -n $worker_pids ]]; then
	log_fail "workers are still tracked during phase 4"
fi
log_must sync
sync_pool "$TESTPOOL" true
final_in=$(get_inode_ns "$file") ||
    log_fail "failed to read final in-memory times"
read -r final_atime_ns final_mtime_ns final_ctime_ns <<< "$final_in"
if (( final_atime_ns != u2_atime_ns )); then
	log_fail "final atime changed: $final_atime_ns ns" \
	    "!= $u2_atime_ns ns"
fi
if (( final_mtime_ns != u2_mtime_ns )); then
	log_fail "final mtime changed: $final_mtime_ns ns" \
	    "!= $u2_mtime_ns ns"
fi
if (( final_ctime_ns != u2_ctime_ns )); then
	log_fail "final ctime changed: $final_ctime_ns ns" \
	    "!= $u2_ctime_ns ns"
fi

final_disk=$(get_disk_times "$ds" "$obj") ||
    log_fail "failed to read final on-disk times"
read -r final_disk_atime final_disk_mtime final_disk_ctime \
    <<< "$final_disk"
log_note "final on-disk times:" \
    "atime=$final_disk_atime mtime=$final_disk_mtime" \
    "ctime=$final_disk_ctime"
if (( final_disk_atime != final_atime_ns / 1000000000 )); then
	log_fail "final on-disk atime $final_disk_atime !=" \
	    "$((final_atime_ns / 1000000000))"
fi
if (( final_disk_mtime != utime_mtime2 )); then
	log_fail "final on-disk mtime $final_disk_mtime !=" \
	    "$utime_mtime2"
fi
if (( final_disk_ctime < last_post_sync_ctime )); then
	log_fail "final on-disk ctime regressed: $final_disk_ctime <" \
	    "$last_post_sync_ctime"
fi
if (( final_disk_ctime != final_ctime_ns / 1000000000 )); then
	log_fail "final on-disk ctime $final_disk_ctime !=" \
	    "$((final_ctime_ns / 1000000000))"
fi
last_mtime_sentinel=$utime_mtime2
last_post_sync_ctime=$final_disk_ctime

pool_exported=1
log_must zpool export "$TESTPOOL"
import_testpool
pool_exported=0
if ! ismounted "$mtpt" zfs; then
	log_must zfs mount "$ds"
fi
if [[ ! -e $file ]]; then
	log_fail "$file is missing after export/import"
fi

post_in=$(get_inode_ns "$file") ||
    log_fail "failed to read in-memory times after import"
read -r post_atime_ns post_mtime_ns post_ctime_ns <<< "$post_in"
log_note "post-import in-memory times:" \
    "atime=$post_atime_ns mtime=$post_mtime_ns ctime=$post_ctime_ns"
if (( post_atime_ns != final_atime_ns )); then
	log_fail "post-import atime $post_atime_ns ns !=" \
	    "$final_atime_ns ns"
fi
if (( post_mtime_ns != final_mtime_ns )); then
	log_fail "post-import mtime $post_mtime_ns ns !=" \
	    "$final_mtime_ns ns"
fi
if (( post_ctime_ns != final_ctime_ns )); then
	log_fail "post-import ctime $post_ctime_ns ns !=" \
	    "$final_ctime_ns ns"
fi

post_disk=$(get_disk_times "$ds" "$obj") ||
    log_fail "failed to read on-disk times after import"
read -r post_disk_atime post_disk_mtime post_disk_ctime \
    <<< "$post_disk"
log_note "post-import on-disk times:" \
    "atime=$post_disk_atime mtime=$post_disk_mtime" \
    "ctime=$post_disk_ctime"
if (( post_disk_atime != final_disk_atime )); then
	log_fail "post-import on-disk atime $post_disk_atime !=" \
	    "$final_disk_atime"
fi
if (( post_disk_mtime != utime_mtime2 )); then
	log_fail "post-import on-disk mtime $post_disk_mtime !=" \
	    "$utime_mtime2"
fi
if (( post_disk_mtime < last_mtime_sentinel )); then
	log_fail "post-import on-disk mtime regressed:" \
	    "$post_disk_mtime < $last_mtime_sentinel"
fi
if (( post_disk_ctime < last_post_sync_ctime )); then
	log_fail "post-import on-disk ctime regressed:" \
	    "$post_disk_ctime < $last_post_sync_ctime"
fi

log_pass "concurrent timestamp field isolation stress passes."
