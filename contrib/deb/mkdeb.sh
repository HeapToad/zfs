#!/bin/sh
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
# mkdeb.sh -- the OpenZFS Debian packager.
#
# Commands:
#
#   check                 preflight: required tools, build-deps, stage
#   classify [--allow-unassigned]
#                         map every staged file to exactly one package
#   meta     <pkg>        build deb/build/<pkg> and its DEBIAN/ directory
#   dbgsym   <pkg>        build-id split -> deb/build/<pkg>-dbgsym
#   build    <pkg>        deb/out/<pkg>_<version>_<arch>.deb
#   list                  print the packages that have manifests
#
# Environment: DEB_TOP_SRCDIR, DEB_TOP_BUILDDIR, DEB_STAGE, DEB_DIST_SRC,
# DEB_MULTIARCH, DEB_KVERS, DEB_VERSION, DEB_SOURCE_NAME.  SOURCE_DATE_EPOCH
# is honoured for the changelog, mtimes and gzip.
#
# @KVERS@ and @MULTIARCH@ expand in file names and contents of manifests,
# control templates, scripts/ and tree/; @UPSTREAM@ and @VERSION@ in
# contents.

set -eu

PROG=mkdeb.sh

# --------------------------------------------------------------- diagnostics

# shellcheck disable=SC2317
die()
{
	printf '%s: error: %s\n' "$PROG" "$*" >&2
	exit 1
}

warn()
{
	printf '%s: warning: %s\n' "$PROG" "$*" >&2
}

note()
{
	printf '%s: %s\n' "$PROG" "$*" >&2
}

usage()
{
	cat >&2 <<'EOF'
usage: mkdeb.sh check
       mkdeb.sh classify [--allow-unassigned]
       mkdeb.sh meta <pkg>
       mkdeb.sh dbgsym <pkg>
       mkdeb.sh build <pkg>
       mkdeb.sh list          package names, with @KVERS@ expanded

<pkg> is the expanded name, e.g. openzfs-zfs-modules-6.1.0-53-amd64.
EOF
}

TMP=
cleanup()
{
	if [ -n "$TMP" ] && [ -d "$TMP" ]; then
		rm -rf "$TMP"
	fi
}

trap cleanup EXIT
trap 'exit 130' HUP INT TERM

tmpdir()
{
	if [ -z "$TMP" ]; then
		TMP=$(mktemp -d "${TMPDIR:-/tmp}/mkdeb.XXXXXX") ||
		    die "cannot create a temporary directory"
	fi
	printf '%s\n' "$TMP"
}

# ----------------------------------------------------------------- locations

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P) ||
    die "cannot determine the script directory"

: "${DEB_TOP_SRCDIR:=$(CDPATH='' cd -- "$script_dir/../.." && pwd -P)}"
: "${DEB_TOP_BUILDDIR:=$DEB_TOP_SRCDIR}"
: "${DEB_STAGE:=$DEB_TOP_BUILDDIR/deb/stage}"
: "${DEB_DIST_SRC:=$DEB_TOP_SRCDIR}"

MANIFEST_DIR=$DEB_TOP_SRCDIR/contrib/deb/manifest
CONTROL_DIR=$DEB_TOP_SRCDIR/contrib/deb/control
SCRIPT_DIR=$DEB_TOP_SRCDIR/contrib/deb/scripts
TREE_DIR=$DEB_TOP_SRCDIR/contrib/deb/tree
STAGE_ROOT=$DEB_STAGE/root
STAGE_KMOD=$DEB_STAGE/kmod
WORK=$DEB_TOP_BUILDDIR/deb/build
OUT=$DEB_TOP_BUILDDIR/deb/out

: "${DEB_SOURCE_NAME:=openzfs-upstream}"
SOURCE_NAME=$DEB_SOURCE_NAME

TAB=$(printf '\t')

# ------------------------------------------------------------------ metadata

meta_value()
{
	awk -v f="$1" '$1 == f { print $2; exit }' "$DEB_TOP_SRCDIR/META"
}

deb_git_sha()
{
	if [ -e "$DEB_TOP_SRCDIR/.git" ] &&
	    command -v git >/dev/null 2>&1; then
		git -C "$DEB_TOP_SRCDIR" rev-parse HEAD 2>/dev/null || :
	fi
}

# Version = META Version-Release, with ~g<sha> for a git build.
deb_version()
{
	if [ -n "${DEB_VERSION:-}" ]; then
		printf '%s\n' "$DEB_VERSION"
		return 0
	fi

	version=$(meta_value 'Version:')
	release=$(meta_value 'Release:')
	[ -n "$version" ] || die "META has no Version: field"
	[ -n "$release" ] || die "META has no Release: field"

	suffix=
	if [ -e "$DEB_TOP_SRCDIR/.git" ] &&
	    command -v git >/dev/null 2>&1; then
		sha=$(git -C "$DEB_TOP_SRCDIR" rev-parse --short=9 HEAD \
		    2>/dev/null) || sha=
		if [ -n "$sha" ]; then
			suffix="~g$sha"
		fi
	fi

	printf '%s-%s%s\n' "$version" "$release" "$suffix"
}

deb_multiarch()
{
	if [ -n "${DEB_MULTIARCH:-}" ]; then
		printf '%s\n' "$DEB_MULTIARCH"
		return 0
	fi

	ma=
	if command -v dpkg-architecture >/dev/null 2>&1; then
		ma=$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null) || ma=
	fi
	if [ -z "$ma" ] && command -v gcc >/dev/null 2>&1; then
		ma=$(gcc -print-multiarch 2>/dev/null) || ma=
	fi
	[ -n "$ma" ] || die "cannot determine the multiarch triplet;" \
	    "install dpkg-dev or gcc, or set DEB_MULTIARCH"
	printf '%s\n' "$ma"
}

# Kernel release for the modules package: `uname -r` with any leading epoch
# stripped.
KVERS=
deb_kvers()
{
	if [ -n "$KVERS" ]; then
		printf '%s\n' "$KVERS"
		return 0
	fi

	if [ -n "${DEB_KVERS:-}" ]; then
		KVERS=$DEB_KVERS
	else
		uname_r=$(uname -r 2>/dev/null) || uname_r=
		[ -n "$uname_r" ] || die "cannot determine the kernel release;" \
		    "set DEB_KVERS"
		KVERS=$(printf '%s\n' "$uname_r" | sed 's/^[0-9][0-9]*://')
	fi
	[ -n "$KVERS" ] || die "empty kernel release; set DEB_KVERS"
	printf '%s\n' "$KVERS"
}

# Debian-family host: /etc/debian_version readable, and dpkg installed when
# dpkg-query is available.
debian_host()
{
	[ -r /etc/debian_version ] || return 1
	if command -v dpkg-query >/dev/null 2>&1; then
		status=$(dpkg-query -W -f='${Status}' dpkg 2>/dev/null) ||
		    status=
		case $status in
		*"install ok installed"*) ;;
		*) return 1 ;;
		esac
	fi
	return 0
}

# Upstream component ("2.36" from "2.36-9+deb12u14") of an installed package,
# or empty.  Used to cap control-template floors at the build host's versions.
host_upstream_version()
{
	v=$(dpkg-query -W -f='${Version}' "$1" 2>/dev/null) || return 0
	v=${v#*:}
	v=${v%%-*}
	printf '%s\n' "$v" | sed 's/[^0-9.].*//'
}

# Expand the name and content tokens.  Used on manifest and control file names
# and on the contents of everything installed from scripts/ and tree/:
#
#   @KVERS@      epoch-stripped kernel release (a package name depends on it)
#   @MULTIARCH@  multiarch triplet
#   @UPSTREAM@   META Version, the DKMS tree's version
#   @VERSION@    the package version, including ~g<sha> for a git build
expand_tokens()
{
	sed -e "s|@KVERS@|$(deb_kvers)|g" \
	    -e "s|@MULTIARCH@|$(deb_multiarch)|g" \
	    -e "s|@UPSTREAM@|$(meta_value 'Version:')|g" \
	    -e "s|@VERSION@|$(deb_version)|g"
}

expand_tokens_file()
{
	expand_tokens <"$1"
}

# linux-any -> the host Debian architecture; anything else is passed through.
deb_arch()
{
	case $1 in
	all)
		printf 'all\n'
		;;
	linux-any)
		if command -v dpkg >/dev/null 2>&1; then
			dpkg --print-architecture
		elif command -v dpkg-architecture >/dev/null 2>&1; then
			dpkg-architecture -qDEB_HOST_ARCH
		else
			die "cannot determine the Debian architecture;" \
			    "need dpkg or dpkg-architecture"
		fi
		;;
	*)
		printf '%s\n' "$1"
		;;
	esac
}

# ------------------------------------------------------------ manifest engine

# The manifest file names, one per package.
manifest_files()
{
	set -- "$MANIFEST_DIR"/*
	if [ ! -e "$1" ]; then
		die "no manifests in $MANIFEST_DIR"
	fi
	for m in "$@"; do
		[ -f "$m" ] || continue
		printf '%s\n' "${m##*/}"
	done
}

# Package names as they will be built once the file names' tokens are
# expanded: manifest/openzfs-zfs-modules-@KVERS@ is one package per kernel.
manifest_packages()
{
	manifest_files | while IFS= read -r mp_name; do
		printf '%s\n' "$mp_name" | expand_tokens
	done
}

# Resolve one package name back to the file that describes it, expanding the
# token in the candidate names (there is at most one match by construction).
resolve_file()
{
	# $1 = directory, $2 = package name, $3 = suffix to strip (may be empty)
	rf_dir=$1
	rf_want=$2
	rf_suffix=$3
	for rf_f in "$rf_dir"/*; do
		[ -e "$rf_f" ] || continue
		rf_base=${rf_f##*/}
		rf_base=${rf_base%"$rf_suffix"}
		rf_name=$(printf '%s\n' "$rf_base" | expand_tokens)
		if [ "$rf_name" = "$rf_want" ]; then
			printf '%s\n' "$rf_f"
			return 0
		fi
	done
	die "no entry for '$rf_want' in $rf_dir"
}

manifest_file()
{
	resolve_file "$MANIFEST_DIR" "$1" ''
}

# Directories may carry the same token (scripts/openzfs-zfs-modules-@KVERS@).
# A miss returns the plain path, which the callers already treat as absent.
resolve_dir()
{
	for rd in "$1"/*; do
		[ -d "$rd" ] || continue
		rd_name=$(printf '%s\n' "${rd##*/}" | expand_tokens)
		if [ "$rd_name" = "$2" ]; then
			printf '%s\n' "$rd"
			return 0
		fi
	done
	printf '%s\n' "$1/$2"
}

control_file()
{
	resolve_file "$CONTROL_DIR" "$1" '.in'
}

manifest_arch()
{
	awk '$1 == "arch" { print $2; exit }' "$(manifest_file "$1")"
}

# The engine is written once per run.  It understands the manifest keywords
# (pkgname, arch, files, exclude, rename, symlink, conffile), the @MULTIARCH@
# token, glob "*", single-character "?", and a recursive "**".
write_engine()
{
	engine=$TMP/engine.awk
	if [ -f "$engine" ]; then
		printf '%s\n' "$engine"
		return 0
	fi

	cat >"$engine" <<'ENGINE'
function glob2re(g,    re, c, i, n)
{
	re = "^"
	n = length(g)
	i = 1
	while (i <= n) {
		c = substr(g, i, 1)
		if (c == "*") {
			if (substr(g, i, 2) == "**") {
				re = re ".*"
				i += 2
				continue
			}
			re = re "[^/]*"
			i++
			continue
		}
		if (c == "?") {
			re = re "[^/]"
			i++
			continue
		}
		if (index("\\.[]()+$^{}|", c) > 0)
			re = re "\\"
		re = re c
		i++
	}
	return re "$"
}

function glob_match(pat, path,    key)
{
	key = pat SUBSEP path
	if (key in MCACHE)
		return MCACHE[key]
	if (!(pat in REGEX))
		REGEX[pat] = glob2re(pat)
	MCACHE[key] = (path ~ REGEX[pat])
	return MCACHE[key]
}

function subst(s)
{
	if (multiarch != "")
		gsub(/@MULTIARCH@/, multiarch, s)
	if (kvers != "")
		gsub(/@KVERS@/, kvers, s)
	return s
}

function load_manifest(i,    file, line, n, w, key, src)
{
	file = manifest_dir "/" P[i]
	ninc[i] = 0; nexc[i] = 0; nren[i] = 0; nconf[i] = 0; nsym[i] = 0
	ndrop[i] = 0; ndoc[i] = 0
	while ((getline line < file) > 0) {
		sub(/[ \t]+$/, "", line)
		sub(/^[ \t]+/, "", line)
		gsub(/[ \t]+/, " ", line)
		if (line == "" || substr(line, 1, 1) == "#")
			continue
		n = split(line, w, " ")
		key = w[1]
		if (key == "pkgname") {
			PKGNAME[i] = subst(w[2])
		} else if (key == "arch") {
			ARCH[i] = w[2]
		} else if (key == "files") {
			INC[i, ++ninc[i]] = subst(w[2])
		} else if (key == "exclude") {
			EXC[i, ++nexc[i]] = subst(w[2])
		} else if (key == "drop") {
			DROP[i, ++ndrop[i]] = subst(w[2])
		} else if (key == "docs") {
			DOC[i, ++ndoc[i]] = w[2]
		} else if (key == "rename") {
			if (n < 3)
				fail(file ": rename needs a source and a destination")
			src = subst(w[2])
			REN[i, src] = subst(w[3])
			SRCREF[i, ++nren[i]] = src
			INC[i, ++ninc[i]] = src
		} else if (key == "symlink") {
			if (n < 3)
				fail(file ": symlink needs a path and a target")
			path = subst(w[2])
			SYM[i, ++nsym[i]] = path
			SYMTGT[i, path] = w[3]
		} else if (key == "conffile") {
			CONF[i, ++nconf[i]] = subst(w[2])
		} else {
			fail(file ": unknown keyword '" key "'")
		}
	}
	close(file)
	if (PKGNAME[i] != subst(P[i]))
		fail(file ": pkgname is '" PKGNAME[i] "', manifest is '" P[i] "'")
	if (ARCH[i] == "")
		fail(file ": no arch line")
}

function fail(msg)
{
	printf "engine: %s\n", msg > "/dev/stderr"
	exit 2
}

# A dropped path is staged but ships in no package; it is neither assigned nor
# reported as unassigned.
function is_dropped(path,    i, k)
{
	for (i = 1; i <= np; i++)
		for (k = 1; k <= ndrop[i]; k++)
			if (glob_match(DROP[i, k], path)) {
				DUSED[i, k] = 1
				return 1
			}
	return 0
}

# Assign every staged path to exactly one package.  *.la files are dropped
# and never reported as unassigned.
function assign(    j, i, k, path, typ, hits, hitstr, hitpkg, ok)
{
	for (j = 1; j <= ntot; j++) {
		path = FP[j]
		typ = FT[j]
		if (path ~ /\.la$/) {
			dropped++
			continue
		}
		if (is_dropped(path)) {
			dropped++
			continue
		}
		hits = 0
		hitstr = ""
		hitpkg = 0
		for (i = 1; i <= np; i++) {
			ok = 0
			for (k = 1; k <= ninc[i]; k++) {
				if (glob_match(INC[i, k], path)) {
					ok = 1
					PUSED[i, k] = 1
					break
				}
			}
			if (!ok)
				continue
			for (k = 1; k <= nexc[i]; k++) {
				if (glob_match(EXC[i, k], path)) {
					ok = 0
					XUSED[i, k] = 1
					break
				}
			}
			if (!ok)
				continue
			hits++
			hitstr = hitstr (hits > 1 ? "," : "") P[i]
			hitpkg = i
		}
		if (hits == 0) {
			if (typ == "f")
				UNASSIGNED[++nun] = path
			else
				UNASSIGNEDL[++nunl] = path
			continue
		}
		if (hits > 1) {
			CONFLICT[++ncf] = path " -> " hitstr
			continue
		}
		OWNER[path] = hitpkg
		nassigned[hitpkg]++
		if ((hitpkg, path) in REN) {
			DEST[path] = REN[hitpkg, path]
			SEEN[hitpkg, path] = 1
		} else {
			DEST[path] = path
		}
	}
}

BEGIN {
	np = split(manifest_list, P, " ")
	if (np < 1)
		fail("no manifests given")
	for (i = 1; i <= np; i++)
		load_manifest(i)

	ntot = 0
	while ((getline line < filelist) > 0) {
		if (line == "")
			continue
		ntot++
		FT[ntot] = substr(line, 1, 1)
		FP[ntot] = substr(line, 3)
	}
	close(filelist)

	assign()

	if (mode == "pkgfiles") {
		if (ncf > 0)
			fail("classification failed: " ncf " file(s) claimed by more than one package")
		for (i = 1; i <= np; i++)
			for (k = 1; k <= nren[i]; k++)
				if (!((i, SRCREF[i, k]) in SEEN))
					fail("classification failed: " P[i] ": rename source " SRCREF[i, k] " is not in the stage")
	}

	if (mode == "pkgfiles") {
		for (j = 1; j <= ntot; j++) {
			path = FP[j]
			if (!(path in OWNER))
				continue
			if (PKGNAME[OWNER[path]] != want)
				continue
			printf "@file\t%s\t%s\n", path, DEST[path]
		}
		for (i = 1; i <= np; i++) {
			if (PKGNAME[i] != want)
				continue
			printf "@pkgname\t%s\t\n", PKGNAME[i]
			printf "@arch\t%s\t\n", ARCH[i]
			for (k = 1; k <= ndoc[i]; k++)
				printf "@doc\t%s\t%s\n", DOC[i, k], \
				    "usr/share/doc/" PKGNAME[i] "/" DOC[i, k]
			for (k = 1; k <= nconf[i]; k++)
				printf "@conffile\t%s\t\n", CONF[i, k]
			for (k = 1; k <= nsym[i]; k++)
				printf "@symlink\t%s\t%s\n", SYM[i, k], SYMTGT[i, SYM[i, k]]
		}
		exit 0
	}

	if (mode == "diag") {
		printf "dropped\t%d\n", dropped
		for (i = 1; i <= nun; i++)
			printf "unassigned\t%s\n", UNASSIGNED[i]
		for (i = 1; i <= nunl; i++)
			printf "unassigned-symlink\t%s\n", UNASSIGNEDL[i]
		for (i = 1; i <= ncf; i++)
			printf "conflict\t%s\n", CONFLICT[i]
		for (i = 1; i <= np; i++) {
			for (k = 1; k <= ninc[i]; k++)
				if (!((i, k) in PUSED))
					printf "unused-pattern\t%s\t%s\n", P[i], INC[i, k]
			for (k = 1; k <= nexc[i]; k++)
				if (!((i, k) in XUSED))
					printf "unused-exclude\t%s\t%s\n", P[i], EXC[i, k]
			for (k = 1; k <= ndrop[i]; k++)
				if (!((i, k) in DUSED))
					printf "unused-drop\t%s\t%s\n", P[i], DROP[i, k]
			for (k = 1; k <= nren[i]; k++)
				if (!((i, SRCREF[i, k]) in SEEN))
					printf "missing-rename\t%s\t%s\n", P[i], SRCREF[i, k]
			printf "count\t%s\t%d\n", PKGNAME[i], nassigned[i] + 0
		}
		exit 0
	}

	fail("unknown mode '" mode "'")
}
ENGINE

	printf '%s\n' "$engine"
}

# Staged paths as "<type>\t<path>".  Root-stage paths are relative to
# deb/stage/root; kmod-stage paths carry a "kmod/" prefix so that a manifest
# can address them.
stage_list()
{
	list=$TMP/stage.list
	: >"$list"

	if [ -d "$STAGE_ROOT" ]; then
		(
			cd "$STAGE_ROOT" || exit 1
			find . -type f -print
		) | sed 's|^\./||' | LC_ALL=C sort |
		    awk '{ printf "f\t%s\n", $0 }' >>"$list"
		(
			cd "$STAGE_ROOT" || exit 1
			find . -type l -print
		) | sed 's|^\./||' | LC_ALL=C sort |
		    awk '{ printf "l\t%s\n", $0 }' >>"$list"
	else
		warn "no stage at $STAGE_ROOT (run 'make deb-stage')"
	fi

	if [ -d "$STAGE_KMOD" ]; then
		(
			cd "$STAGE_KMOD" || exit 1
			find . -type f -print
		) | sed 's|^\./||' | LC_ALL=C sort |
		    awk '{ printf "f\tkmod/%s\n", $0 }' >>"$list"
		(
			cd "$STAGE_KMOD" || exit 1
			find . -type l -print
		) | sed 's|^\./||' | LC_ALL=C sort |
		    awk '{ printf "l\tkmod/%s\n", $0 }' >>"$list"
	fi

	printf '%s\n' "$list"
}

run_engine()
{
	# $1 = mode, $2 = package (pkgfiles only)
	tmpdir >/dev/null
	engine=$(write_engine)
	list=$(stage_list)
	manifests=$(manifest_files | tr '\n' ' ')

	awk -f "$engine" \
	    -v mode="$1" \
	    -v want="${2:-}" \
	    -v manifest_dir="$MANIFEST_DIR" \
	    -v manifest_list="$manifests" \
	    -v filelist="$list" \
	    -v multiarch="$(deb_multiarch)" \
	    -v kvers="$(deb_kvers)"
}

# --------------------------------------------------------------- policy layer

# Every package ships /usr/share/doc/<pkg>/ with copyright and changelog.
gen_copyright()
{
	gc_pkg=$1
	gc_root=$2

	cat <<'EOF'
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: zfs
Upstream-Contact: ZFS on Linux specific mailing list <zfs-discuss@list.zfsonlinux.org>
Source: https://openzfs.org/
Comment:
 The original ZFS source code was obtained from OpenSolaris and is licensed
 under the CDDL 1.0.  Later changes come from OpenZFS and illumos and keep the
 same license.  Per-file attribution lives in the upstream git history and is
 summarised in COPYRIGHT.
 .
 This work was produced under the auspices of the U.S. Department of Energy by
 Lawrence Livermore National Laboratory under Contract DE-AC52-07NA27344; the
 full notice is in NOTICE in the source distribution.
 .
 CDDL-1.0 is the default.  Bundled third-party code keeps its own licence and
 is listed below.  The paths are source paths: the same copyright file ships in
 every binary package.  Where a subtree mixes licences the file's own
 SPDX-License-Identifier tag decides.  The verbatim third-party licence texts
 ship as THIRDPARTYLICENSE.* in the kernel source tree, which
 openzfs-zfs-dkms installs under /usr/src/zfs-<upstream version>/.

Files: *
Copyright: 2005-2025, OpenZFS contributors
License: CDDL-1.0
 This package is free software; you can redistribute it and/or modify it under
 the terms of the Common Development and Distribution License (CDDL) version
 1.0.
 .
 On Debian systems the complete text of the CDDL 1.0 is in
 /usr/share/common-licenses/CDDL-1.0.
EOF
	if [ -f "$gc_root/usr/share/doc/$gc_pkg/COPYRIGHT" ]; then
		cat <<'EOF'
 .
 The upstream copy is shipped in this directory as COPYRIGHT.
EOF
	fi
	if [ -f "$gc_root/usr/share/doc/$gc_pkg/LICENSE" ]; then
		cat <<'EOF'
 .
 The upstream copy is shipped in this directory as LICENSE.gz.
EOF
	fi
	cat <<'EOF'

Files: module/lua/* include/sys/lua/*
Copyright: the upstream authors, as stated in each file
License: MIT

Files: module/zstd/* include/sys/zstd/*
Copyright: the upstream authors, as stated in each file
License: BSD-3-Clause

Files: module/icp/asm-aarch64/sha2/* module/icp/asm-arm/sha2/*
 module/icp/asm-ppc64/sha2/* module/icp/asm-x86_64/sha2/*
Copyright: the upstream authors, as stated in each file
License: Apache-2.0

Files: module/icp/algs/skein/*
Copyright: the upstream authors, as stated in each file
License: public-domain

Files: module/os/linux/spl/* include/os/linux/spl/*
Copyright: the upstream authors, as stated in each file
License: GPL-2.0-or-later

Files: tests/zfs-tests/cmd/linux_dos_attributes/dos_attributes.h
Copyright: the upstream authors, as stated in each file
License: 0BSD

Files: contrib/icp/gcm-simd/boringssl/aes-gcm-avx2-x86_64-linux.S
 module/icp/asm-x86_64/modes/aesni-gcm-avx2-vaes.S
 module/icp/asm-x86_64/modes/aesni-gcm-x86_64.S
 module/icp/asm-x86_64/modes/ghash-x86_64.S
Copyright: the upstream authors, as stated in each file
License: Apache-2.0

Files: include/os/freebsd/linux/compiler.h include/os/freebsd/linux/types.h
 include/os/freebsd/spl/sys/atomic.h include/os/freebsd/spl/sys/ccompat.h
 include/os/freebsd/spl/sys/condvar.h include/os/freebsd/spl/sys/ctype.h
 include/os/freebsd/spl/sys/debug.h include/os/freebsd/spl/sys/dirent.h
 include/os/freebsd/spl/sys/disp.h include/os/freebsd/spl/sys/fcntl.h
 include/os/freebsd/spl/sys/file.h
 include/os/freebsd/spl/sys/freebsd_rwlock.h
 include/os/freebsd/spl/sys/kmem.h include/os/freebsd/spl/sys/kmem_cache.h
 include/os/freebsd/spl/sys/misc.h include/os/freebsd/spl/sys/mod.h
 include/os/freebsd/spl/sys/mount.h include/os/freebsd/spl/sys/mutex.h
 include/os/freebsd/spl/sys/param.h include/os/freebsd/spl/sys/policy.h
 include/os/freebsd/spl/sys/proc.h include/os/freebsd/spl/sys/random.h
 include/os/freebsd/spl/sys/rwlock.h include/os/freebsd/spl/sys/sid.h
 include/os/freebsd/spl/sys/sig.h include/os/freebsd/spl/sys/simd.h
 include/os/freebsd/spl/sys/simd_aarch64.h
 include/os/freebsd/spl/sys/simd_arm.h
 include/os/freebsd/spl/sys/simd_powerpc.h
 include/os/freebsd/spl/sys/simd_x86.h
 include/os/freebsd/spl/sys/spl_condvar.h
 include/os/freebsd/spl/sys/string.h include/os/freebsd/spl/sys/systeminfo.h
 include/os/freebsd/spl/sys/systm.h include/os/freebsd/spl/sys/thread.h
 include/os/freebsd/spl/sys/time.h include/os/freebsd/spl/sys/timer.h
 include/os/freebsd/spl/sys/tsd.h include/os/freebsd/spl/sys/types.h
 include/os/freebsd/spl/sys/types32.h include/os/freebsd/spl/sys/uio.h
 include/os/freebsd/spl/sys/vfs.h include/os/freebsd/spl/sys/vm.h
 include/os/freebsd/spl/sys/vmsystm.h include/os/freebsd/spl/sys/vnode.h
 include/os/freebsd/spl/sys/zone.h include/os/freebsd/zfs/sys/arc_os.h
 include/os/freebsd/zfs/sys/freebsd_crypto.h
 include/os/freebsd/zfs/sys/freebsd_event.h
 include/os/freebsd/zfs/sys/zfs_context_os.h
 include/os/freebsd/zfs/sys/zfs_debug_os.h
 include/os/freebsd/zfs/sys/zfs_vnops_os.h include/os/linux/spl/sys/debug.h
 lib/libspl/include/os/freebsd/fcntl.h
 lib/libspl/include/os/freebsd/sys/fcntl.h
 lib/libspl/include/os/freebsd/sys/vfs.h lib/libspl/os/freebsd/mnttab.c
 lib/libspl/os/freebsd/zone.c lib/libzfs/os/freebsd/libzfs_share_nfs.c
 lib/libzfs/os/freebsd/libzfs_zmount.c lib/libzpool/zfs_racct.c
 module/lua/setjmp/setjmp_aarch64.S module/lua/setjmp/setjmp_arm.S
 module/lua/setjmp/setjmp_loongarch64.S module/lua/setjmp/setjmp_rv64g.S
 module/os/freebsd/spl/spl_acl.c module/os/freebsd/spl/spl_atomic.c
 module/os/freebsd/spl/spl_dtrace.c module/os/freebsd/spl/spl_kmem.c
 module/os/freebsd/spl/spl_kstat.c module/os/freebsd/spl/spl_misc.c
 module/os/freebsd/spl/spl_policy.c module/os/freebsd/spl/spl_procfs_list.c
 module/os/freebsd/spl/spl_sunddi.c module/os/freebsd/spl/spl_sysevent.c
 module/os/freebsd/spl/spl_taskq.c module/os/freebsd/spl/spl_vfs.c
 module/os/freebsd/spl/spl_vm.c module/os/freebsd/spl/spl_zlib.c
 module/os/freebsd/spl/spl_zone.c module/os/freebsd/zfs/crypto_os.c
 module/os/freebsd/zfs/dmu_os.c module/os/freebsd/zfs/event_os.c
 module/os/freebsd/zfs/kmod_core.c module/os/freebsd/zfs/sysctl_os.c
 module/os/freebsd/zfs/zfs_file_os.c module/os/freebsd/zfs/zfs_ioctl_os.c
 module/os/freebsd/zfs/zfs_racct.c module/os/linux/spl/spl-zone.c
 module/os/linux/zfs/zfs_racct.c module/zfs/lz4.c module/zfs/lz4_zfs.c
 tests/zfs-tests/cmd/dosmode_readonly_write.c
Copyright: the upstream authors, as stated in each file
License: BSD-2-Clause

Files: module/zcommon/zfs_fletcher_aarch64_neon.c
 module/zcommon/zfs_fletcher_intel.c module/zcommon/zfs_fletcher_sse.c
 module/zcommon/zfs_fletcher_superscalar.c
 module/zcommon/zfs_fletcher_superscalar4.c
Copyright: the upstream authors, as stated in each file
License: BSD-2-Clause or GPL-2.0-only

Files: contrib/pam_zfs_key/pam_zfs_key.c lib/libzutil/os/linux/zutil_setproctitle.c
 module/lua/setjmp/setjmp_mips.S module/lua/setjmp/setjmp_sparc64.S
Copyright: the upstream authors, as stated in each file
License: BSD-3-Clause

Files: module/zstd/lib/common/allocations.h module/zstd/lib/common/bits.h
 module/zstd/lib/common/bitstream.h module/zstd/lib/common/compiler.h
 module/zstd/lib/common/cpu.h module/zstd/lib/common/debug.h
 module/zstd/lib/common/entropy_common.c
 module/zstd/lib/common/error_private.c
 module/zstd/lib/common/error_private.h module/zstd/lib/common/fse.h
 module/zstd/lib/common/fse_decompress.c module/zstd/lib/common/huf.h
 module/zstd/lib/common/mem.h module/zstd/lib/common/pool.c
 module/zstd/lib/common/pool.h module/zstd/lib/common/portability_macros.h
 module/zstd/lib/common/xxhash.h module/zstd/lib/common/zstd_common.c
 module/zstd/lib/common/zstd_deps.h module/zstd/lib/common/zstd_internal.h
 module/zstd/lib/common/zstd_trace.h module/zstd/lib/compress/clevels.h
 module/zstd/lib/compress/fse_compress.c module/zstd/lib/compress/hist.c
 module/zstd/lib/compress/hist.h module/zstd/lib/compress/huf_compress.c
 module/zstd/lib/compress/zstd_compress.c
 module/zstd/lib/compress/zstd_compress_internal.h
 module/zstd/lib/compress/zstd_compress_literals.c
 module/zstd/lib/compress/zstd_compress_literals.h
 module/zstd/lib/compress/zstd_compress_sequences.c
 module/zstd/lib/compress/zstd_compress_sequences.h
 module/zstd/lib/compress/zstd_compress_superblock.c
 module/zstd/lib/compress/zstd_compress_superblock.h
 module/zstd/lib/compress/zstd_cwksp.h
 module/zstd/lib/compress/zstd_double_fast.c
 module/zstd/lib/compress/zstd_double_fast.h
 module/zstd/lib/compress/zstd_fast.c module/zstd/lib/compress/zstd_fast.h
 module/zstd/lib/compress/zstd_lazy.c module/zstd/lib/compress/zstd_lazy.h
 module/zstd/lib/compress/zstd_ldm.c module/zstd/lib/compress/zstd_ldm.h
 module/zstd/lib/compress/zstd_ldm_geartab.h
 module/zstd/lib/compress/zstd_opt.c module/zstd/lib/compress/zstd_opt.h
 module/zstd/lib/compress/zstd_preSplit.c
 module/zstd/lib/compress/zstd_preSplit.h
 module/zstd/lib/decompress/huf_decompress.c
 module/zstd/lib/decompress/huf_decompress_amd64.S
 module/zstd/lib/decompress/zstd_ddict.c
 module/zstd/lib/decompress/zstd_ddict.h
 module/zstd/lib/decompress/zstd_decompress.c
 module/zstd/lib/decompress/zstd_decompress_block.c
 module/zstd/lib/decompress/zstd_decompress_block.h
 module/zstd/lib/decompress/zstd_decompress_internal.h
 module/zstd/lib/zstd.h module/zstd/lib/zstd_errors.h
Copyright: the upstream authors, as stated in each file
License: BSD-3-Clause or GPL-2.0-only

Files: module/icp/asm-x86_64/aes/aes_amd64.S module/icp/asm-x86_64/aes/aeskey.c
 module/icp/asm-x86_64/aes/aesopt.h module/icp/asm-x86_64/aes/aestab.h
Copyright: the upstream authors, as stated in each file
License: Brian-Gladman-3-Clause

Files: tests/zfs-tests/cmd/renameat2.c
Copyright: the upstream authors, as stated in each file
License: CDDL-1.0 or MPL-2.0

Files: include/os/freebsd/spl/sys/kstat.h include/os/freebsd/spl/sys/sunddi.h
Copyright: the upstream authors, as stated in each file
License: GPL-2.0-or-later

Files: etc/systemd/system-generators/zfs-mount-generator.c include/cityhash.h
 module/zcommon/cityhash.c tests/unit/munit.c tests/unit/munit.h
 tests/zfs-tests/cmd/clonefile.c tests/zfs-tests/cmd/crypto_test.c
 tests/zfs-tests/cmd/statx.c
 tests/zfs-tests/tests/functional/cp_files/seekflood.c
Copyright: the upstream authors, as stated in each file
License: MIT

Files: module/icp/asm-x86_64/aes/aes_aesni.S
Copyright: the upstream authors, as stated in each file
License: OpenSSL

Files: include/sys/skein.h module/zfs/vdev_draid_rand.c
Copyright: the upstream authors, as stated in each file
License: public-domain

Files: module/lua/setjmp/setjmp_i386.S module/lua/setjmp/setjmp_x86_64.S
 module/lua/README.zfs module/os/linux/spl/spl-procfs-list.c
 module/os/linux/spl/spl-trace.c
 include/os/linux/spl/sys/errno.h include/os/linux/spl/sys/ia32/asm_linkage.h
 include/os/linux/spl/sys/misc.h include/os/linux/spl/sys/procfs_list.h
 include/os/linux/spl/sys/trace.h include/os/linux/spl/sys/trace_taskq.h
 include/os/linux/spl/sys/wmsum.h
Copyright: the upstream authors, as stated in each file
License: CDDL-1.0

License: MIT
 The MIT licence text is in the header of each file and in the upstream
 COPYRIGHT files.

License: BSD-2-Clause
 The two-clause BSD licence text is in the header of each file.

License: BSD-3-Clause
 The three-clause BSD licence text is in the header of each file.

License: BSD-2-Clause or GPL-2.0-only
 These files are dual-licensed; either licence may be used.

License: BSD-3-Clause or GPL-2.0-only
 These files are dual-licensed; either licence may be used.

License: Apache-2.0
 On Debian systems the complete text is in
 /usr/share/common-licenses/Apache-2.0.

License: GPL-2.0-or-later
 On Debian systems the complete text of version 2 is in
 /usr/share/common-licenses/GPL-2.

License: GPL-2.0-only
 On Debian systems the complete text of version 2 is in
 /usr/share/common-licenses/GPL-2.

License: MPL-2.0
 On Debian systems the complete text is in
 /usr/share/common-licenses/MPL-2.0.

License: CDDL-1.0
 On Debian systems the complete text is in
 /usr/share/common-licenses/CDDL-1.0.

License: 0BSD
 The Zero-Clause BSD licence text is in the header of the file.

License: Brian-Gladman-3-Clause
 The verbatim text is in the file headers and THIRDPARTYLICENSE.gladman.

License: OpenSSL
 The verbatim text is in THIRDPARTYLICENSE.openssl.

License: public-domain
 The verbatim texts are in the file headers and THIRDPARTYLICENSE.*.
EOF
}

debian_date()
{
	if [ -n "${SOURCE_DATE_EPOCH:-}" ]; then
		if date -u -d "@$SOURCE_DATE_EPOCH" \
		    '+%a, %d %b %Y %H:%M:%S +0000' 2>/dev/null; then
			return 0
		fi
	fi
	date -u '+%a, %d %b %Y %H:%M:%S +0000'
}

# Generated from META and git at package time.
gen_changelog()
{
	maintainer=$1
	version=$2
	sha=$(deb_git_sha)

	printf '%s (%s) unstable; urgency=medium\n\n' "$SOURCE_NAME" "$version"
	printf '  * Generated at package time by contrib/deb/mkdeb.sh from META\n'
	printf '    and git; this changelog is not maintained by hand.\n'
	printf '  * Upstream OpenZFS %s, release %s.\n' \
	    "$(meta_value 'Version:')" "$(meta_value 'Release:')"
	if [ -n "$sha" ]; then
		printf '  * Source: commit %s.\n' "$sha"
	fi
	printf '\n -- %s  %s\n' "$maintainer" "$(debian_date)"
}

# gzip -9n in place: man pages always, doc files only above the 4 KiB
# threshold, never copyright, changelog or rendered HTML.
compress_tree()
{
	root=$1

	if [ -d "$root/usr/share/man" ]; then
		find "$root/usr/share/man" -type f | while IFS= read -r f; do
		case $f in
		*.gz) continue ;;
		*) ;;
		esac
			gzip -9n -f -- "$f" || die "cannot compress $f"
		done
	fi

	if [ -d "$root/usr/share/doc" ]; then
		find "$root/usr/share/doc" -type f -size +4095c |
		    while IFS= read -r f; do
			case $f in
			*.gz | */copyright | */changelog.* | */html/*) continue ;;
			*) ;;
			esac
			gzip -9n -f -- "$f" || die "cannot compress $f"
		    done
	fi
}

normalise_mtime()
{
	[ -n "${SOURCE_DATE_EPOCH:-}" ] || return 0
	find "$1" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} + 2>/dev/null ||
	    warn "cannot normalise mtimes to SOURCE_DATE_EPOCH"
}

installed_size()
{
	root=$1

	if du -sk --exclude=DEBIAN "$root" >/dev/null 2>&1; then
		du -sk --exclude=DEBIAN "$root" | awk '{ print $1; exit }'
		return 0
	fi

	find "$root" -path "$root/DEBIAN" -prune -o -type f -exec wc -c {} + |
	    awk '$1 != "total" { k += int(($1 + 1023) / 1024) }
		END { print k + 0 }'
}

write_md5sums()
{
	root=$1
	(
		cd "$root" || exit 1
		find . -path ./DEBIAN -prune -o -type f -print
	) | sed 's|^\./||' | LC_ALL=C sort | while IFS= read -r f; do
		printf '%s  %s\n' "$(md5sum <"$root/$f" | cut -d' ' -f1)" "$f"
	done
}

# The mode a shipped file gets; unclassified paths keep their installed mode.
shipped_mode()
{
	case $1 in
	*.so | *.so.* | *.a)
		printf '0644\n'
		;;
	usr/share/man/* | usr/share/doc/*)
		printf '0644\n'
		;;
	etc/init.d/*)
		printf '0755\n'
		;;
	etc/*)
		printf '0644\n'
		;;
	usr/lib/udev/rules.d/*)
		printf '0644\n'
		;;
	bin/* | sbin/* | usr/bin/* | usr/sbin/* | usr/lib/udev/* | \
	    usr/lib/zfs-linux/* | usr/lib/systemd/system-generators/*)
		printf '0755\n'
		;;
	*) ;;
	esac
}

# Rewrite one field of a generated control file in place.
set_control_field()
{
	file=$1
	field=$2
	value=$3

	awk -v field="$field" -v value="$value" '
		index($0, field ":") == 1 {
			print field ": " value
			found = 1
			next
		}
		{ print }
		END {
			if (!found)
				printf "%s: %s\n", field, value
		}
	' "$file" >"$file.new" || die "cannot rewrite $file"
	mv -f -- "$file.new" "$file"
}

# Files under tree/<pkg>/ are shipped verbatim at the package root.
overlay_tree()
{
	ot_pkg=$1
	ot_root=$2
	ot_src=$(resolve_dir "$TREE_DIR" "$ot_pkg")

	[ -d "$ot_src" ] || return 0

	(
		cd "$ot_src" || exit 1
		find . -type d -print
	) | sed 's|^\./||' | while IFS= read -r ot_d; do
		[ -n "$ot_d" ] || continue
		ot_d=$(printf '%s\n' "$ot_d" | expand_tokens)
		mkdir -p "$ot_root/$ot_d" ||
		    die "meta $ot_pkg: cannot create $ot_d"
	done

	(
		cd "$ot_src" || exit 1
		find . -type f -print
	) | sed 's|^\./||' | while IFS= read -r ot_f; do
		ot_dest=$ot_root/$(printf '%s\n' "$ot_f" | expand_tokens)
		if [ -e "$ot_dest" ] || [ -L "$ot_dest" ]; then
			die "meta $ot_pkg: tree/$ot_pkg/$ot_f would" \
			    "overwrite a staged file"
		fi
		mkdir -p "$(dirname -- "$ot_dest")"
		cp -a -- "$ot_src/$ot_f" "$ot_dest" ||
		    die "meta $ot_pkg: cannot copy tree/$ot_pkg/$ot_f"
		if LC_ALL=C grep -q -e '@KVERS@' -e '@MULTIARCH@' "$ot_dest" \
		    2>/dev/null; then
			cp -a -- "$ot_dest" "$ot_dest.tokens"
			expand_tokens_file "$ot_dest" >"$ot_dest.tokens"
			mv -f -- "$ot_dest.tokens" "$ot_dest"
		fi
	done

	(
		cd "$ot_src" || exit 1
		find . -type l -print
	) | sed 's|^\./||' | while IFS= read -r ot_l; do
		ot_dest=$ot_root/$(printf '%s\n' "$ot_l" | expand_tokens)
		if [ -e "$ot_dest" ] || [ -L "$ot_dest" ]; then
			die "meta $ot_pkg: tree/$ot_pkg/$ot_l would" \
			    "overwrite a staged file"
		fi
		mkdir -p "$(dirname -- "$ot_dest")"
		ln -sfn -- "$(readlink -- "$ot_src/$ot_l")" "$ot_dest" ||
		    die "meta $ot_pkg: cannot link $ot_l"
	done
}

# scripts/<pkg>/gen renders package payload at package time (e.g. sphinx HTML).
run_gen_hook()
{
	gh_gen=$(resolve_dir "$SCRIPT_DIR" "$1")/gen

	[ -f "$gh_gen" ] || return 0
	gh_version=$(deb_version)
	gh_upstream=$(meta_value 'Version:')
	gh_kvers=$(deb_kvers)
	DEB_PKG=$1 \
	DEB_PKG_ROOT=$2 \
	DEB_DIST_SRC="$DEB_DIST_SRC" \
	DEB_VERSION="$gh_version" \
	DEB_UPSTREAM="$gh_upstream" \
	DEB_KVERS="$gh_kvers" \
	sh -e "$gh_gen" || die "meta $1: gen hook failed"
}

# Maintainer scripts installed under DEBIAN/; gen is a build input, not shipped.
DEBIAN_SCRIPTS="preinst postinst prerm postrm config templates"

install_scripts()
{
	is_pkg=$1
	is_root=$2
	is_src=$(resolve_dir "$SCRIPT_DIR" "$is_pkg")

	[ -d "$is_src" ] || return 0

	mkdir -p "$is_root/DEBIAN"
	for is_name in $DEBIAN_SCRIPTS; do
		[ -f "$is_src/$is_name" ] || continue
		is_dest=$is_root/DEBIAN/$is_name
		expand_tokens_file "$is_src/$is_name" >"$is_dest.tmp"
		mv -f -- "$is_dest.tmp" "$is_dest"
		case $is_name in
		preinst | postinst | prerm | postrm | config)
			chmod 0755 -- "$is_dest"
			;;
		*)
			chmod 0644 -- "$is_dest"
			;;
		esac
	done
}

# Scan the package root for ELF files and derive Debian dependency floors from
# DT_NEEDED and .gnu.version_r.  Writes floor and need records to
# $TMP/elf-floors; an unmapped soname is an error.
collect_elf_floors()
{
	cef_pkg=$1
	cef_root=$2
	cef_pairs=$TMP/elf-pairs
	cef_need=$TMP/elf-need
	cef_floors=$TMP/elf-floors
	cef_unknown=$TMP/elf-unknown

	: >"$cef_pairs"
	: >"$cef_need"
	: >"$cef_floors"
	: >"$cef_unknown"

	find "$cef_root" -path "$cef_root/DEBIAN" -prune -o -type f -print |
	    LC_ALL=C sort | while IFS= read -r cef_f; do
		cef_magic=$(head -c 4 -- "$cef_f" 2>/dev/null | od -An -tx1 |
		    tr -d ' \n') || cef_magic=
		[ "$cef_magic" = "7f454c46" ] || continue
		readelf -d -- "$cef_f" 2>/dev/null | awk '
			/\(NEEDED\)/ {
				s = $0
				sub(/.*\[/, "", s)
				sub(/\].*/, "", s)
				print "need\t" s
			}
		' >>"$cef_need"
		readelf --version-info -- "$cef_f" 2>/dev/null | awk '
			/^Version needs section/ { inr = 1; next }
			/^Version (symbols|definition) section/ {
				inr = 0
				next
			}
			inr && /File:/ {
				for (i = 1; i <= NF; i++)
					if ($i == "File:")
						so = $(i + 1)
				sub(/:$/, "", so)
				file = so
				next
			}
			inr && /Name:/ {
				for (i = 1; i <= NF; i++)
					if ($i == "Name:")
						ver = $(i + 1)
				print "ver\t" file "\t" ver
			}
		' >>"$cef_pairs"
	done

	awk -v pkg="$cef_pkg" -v floors="$cef_floors" \
	    -v unknown="$cef_unknown" '
	function version_cmp(a, b,   x, y, na, nb, i)
	{
		sub(/^[0-9]+:/, "", a)
		sub(/^[0-9]+:/, "", b)
		na = split(a, x, ".")
		nb = split(b, y, ".")
		for (i = 1; i <= na || i <= nb; i++) {
			if ((x[i] + 0) < (y[i] + 0))
				return -1
			if ((x[i] + 0) > (y[i] + 0))
				return 1
		}
		return 0
	}
	# Symbol tags encode the package version for libc6, libssl3, zlib1g
	# and libudev1; other libraries keep the template floor.  libblkid1 is
	# not symbol-derived: BLKID_1.0 first appeared in libblkid1 2.16.
	function dep_pkg(so)
	{
		if (so in MAP)
			return MAP[so]
		if (so ~ /^ld-linux.*\.so\.[0-9]/)
			return "libc6"
		return ""
	}
	function derived(so, p, tag,   v)
	{
		v = ""
		if (p == "libc6" && tag ~ /^GLIBC_[0-9][0-9.]*$/) {
			v = tag
			sub(/^GLIBC_/, "", v)
		} else if (p == "libssl3" &&
		    tag ~ /^OPENSSL_[0-9][0-9._]*$/) {
			v = tag
			sub(/^OPENSSL_/, "", v)
			gsub(/_/, ".", v)
		} else if (p == "zlib1g" &&
		    tag ~ /^ZLIB_[0-9][0-9.]*$/) {
			v = tag
			sub(/^ZLIB_/, "", v)
			v = "1:" v
		} else if (p == "libudev1" &&
		    tag ~ /^LIBUDEV_[0-9][0-9.]*$/) {
			v = tag
			sub(/^LIBUDEV_/, "", v)
		}
		return v
	}
	BEGIN {
		MAP["libc.so.6"] = "libc6"
		MAP["libm.so.6"] = "libc6"
		MAP["libpthread.so.0"] = "libc6"
		MAP["libdl.so.2"] = "libc6"
		MAP["librt.so.1"] = "libc6"
		MAP["libresolv.so.2"] = "libc6"
		MAP["libssl.so.3"] = "libssl3"
		MAP["libcrypto.so.3"] = "libssl3"
		MAP["libz.so.1"] = "zlib1g"
		MAP["libudev.so.1"] = "libudev1"
		MAP["libblkid.so.1"] = "libblkid1"
		MAP["libuuid.so.1"] = "libuuid1"
		MAP["libtirpc.so.3"] = "libtirpc3"
		MAP["libunwind.so.8"] = "libunwind8"
		MAP["libaio.so.1"] = "libaio1"
		MAP["libpam.so.0"] = "libpam0g"
		MAP["libnvpair.so.3"] = "openzfs-libnvpair3"
		MAP["libzfs.so.7"] = "openzfs-libzfs7"
		MAP["libzfs_core.so.3"] = "openzfs-libzfs7"
		MAP["libzfsbootenv.so.1"] = "openzfs-libzfsbootenv1"
		MAP["libzpool.so.7"] = "openzfs-libzpool7"
	}
	$1 == "need" {
		p = dep_pkg($2)
		if (p == "") {
			UNKNOWN[$2] = 1
			next
		}
		NEEDED[p] = 1
	}
	$1 == "ver" {
		p = dep_pkg($2)
		if (p == "") {
			UNKNOWN[$2] = 1
			next
		}
		v = derived($2, p, $3)
		if (v != "" && (!(p in BEST) ||
		    version_cmp(v, BEST[p]) > 0))
			BEST[p] = v
	}
	END {
		for (so in UNKNOWN)
			print so > unknown
		for (p in NEEDED) {
			if (p == pkg)
				continue
			print "need\t" p > floors
		}
		for (p in BEST)
			print "floor\t" p "\t" BEST[p] > floors
	}
	' "$cef_need" "$cef_pairs"

	if [ -s "$cef_unknown" ]; then
		IFS= read -r cef_so <"$cef_unknown"
		die "meta $cef_pkg: unknown ELF dependency $cef_so"
	fi

	cef_note=$(LC_ALL=C sort "$cef_floors" |
	    awk -F'\t' '$1 == "floor" {
		printf "%s%s (>= %s)", (n++ ? " " : ""), $2, $3
	    }')
	[ -n "$cef_note" ] || cef_note=none
	note "meta $cef_pkg: ELF floors: $cef_note"
}

# Control template -> DEBIAN/control, in dpkg-gencontrol's field order.
write_control_awk()
{
	cat >"$TMP/control.awk" <<'CONTROL'
function version_cmp(a, b,   x, y, na, nb, i)
{
	na = split(a, x, ".")
	nb = split(b, y, ".")
	for (i = 1; i <= na || i <= nb; i++) {
		if ((x[i] + 0) < (y[i] + 0))
			return -1
		if ((x[i] + 0) > (y[i] + 0))
			return 1
	}
	return 0
}

function cap_host_floors(s,   n, a, i, ver, out)
{
	gsub(/[ \t]*\n[ \t]*/, " ", s)
	n = split(s, a, ",")
	out = ""
	for (i = 1; i <= n; i++) {
		sub(/^[ \t]+/, "", a[i])
		sub(/[ \t]+$/, "", a[i])
		if (a[i] ~ /^libjs-sphinxdoc \(>= [0-9][0-9.]*\)$/) {
			if (host_sphinx == "") {
				a[i] = "libjs-sphinxdoc"
			} else {
				ver = a[i]
				sub(/^libjs-sphinxdoc \(>= /, "", ver)
				sub(/\)$/, "", ver)
				if (version_cmp(ver, host_sphinx) > 0)
					a[i] = "libjs-sphinxdoc (>= " \
					    host_sphinx ")"
			}
		}
		out = (i == 1) ? a[i] : out ", " a[i]
	}
	return out
}

function trim(s)
{
	sub(/^[ \t]+/, "", s)
	sub(/[ \t]+$/, "", s)
	return s
}

function pkg_of_alt(alt,   s)
{
	s = trim(alt)
	if (match(s, /^[a-z0-9][a-z0-9+.-]*/))
		return substr(s, RSTART, RLENGTH)
	return ""
}

function load_elf_floors(file,   line, a)
{
	while ((getline line < file) > 0) {
		split(line, a, "\t")
		if (a[1] == "floor") {
			FLOOR[a[2]] = a[3]
		} else if (a[1] == "need" && !(a[2] in NEED)) {
			NEED[a[2]] = 1
			NEEDLIST[++nneed] = a[2]
		}
	}
	close(file)
}

function rewrite_depends(s,   n, atoms, i, na, alts, j, out, atom, alt,
    name, part, add, dep, k)
{
	gsub(/[ \t]*\n[ \t]*/, " ", s)
	n = split(s, atoms, ",")
	out = ""
	for (i = 1; i <= n; i++) {
		atom = trim(atoms[i])
		if (atom == "")
			continue
		na = split(atom, alts, "|")
		part = ""
		for (j = 1; j <= na; j++) {
			alt = trim(alts[j])
			name = pkg_of_alt(alt)
			if (name != "") {
				PRESENT[name] = 1
				if ((name in FLOOR) && name !~ /^openzfs-/) {
					alt = name " (>= " FLOOR[name] ")"
				}
			}
			part = (j == 1) ? alt : part " | " alt
		}
		out = (out == "") ? part : out ", " part
	}
	for (k = 1; k <= nneed; k++) {
		dep = NEEDLIST[k]
		if (dep == pkgname)
			continue
		if (dep ~ /^openzfs-/) {
			if (!(dep in PRESENT)) {
				printf "meta %s: internal dependency %s is not in Depends\n", \
				    pkgname, dep > "/dev/stderr"
				exit 1
			}
			continue
		}
		if (dep in PRESENT)
			continue
		if (dep in FLOOR)
			add = dep " (>= " FLOOR[dep] ")"
		else
			add = dep
		out = (out == "") ? add : out ", " add
	}
	return out
}

BEGIN {
	if (floorfile != "")
		load_elf_floors(floorfile)
	nord = 0
	order[++nord] = "Package"
	order[++nord] = "Source"
	order[++nord] = "Version"
	order[++nord] = "Architecture"
	order[++nord] = "Maintainer"
	order[++nord] = "Installed-Size"
	order[++nord] = "Pre-Depends"
	order[++nord] = "Depends"
	order[++nord] = "Recommends"
	order[++nord] = "Suggests"
	order[++nord] = "Enhances"
	order[++nord] = "Conflicts"
	order[++nord] = "Breaks"
	order[++nord] = "Replaces"
	order[++nord] = "Provides"
	order[++nord] = "Section"
	order[++nord] = "Priority"
	order[++nord] = "Homepage"
	order[++nord] = "Description"

	cur = ""
	while ((getline line < control) > 0) {
		if (cur != "" && line ~ /^[ \t]/) {
			F[cur] = F[cur] "\n" line
			continue
		}
		if (line ~ /^#/ || line ~ /^[ \t]*$/) {
			cur = ""
			continue
		}
		if (line ~ /^[A-Za-z][A-Za-z0-9-]*:/) {
			cur = line
			sub(/:.*/, "", cur)
			val = line
			sub(/^[^:]*:[ \t]*/, "", val)
			F[cur] = val
			continue
		}
		printf "control: unexpected line: %s\n", line > "/dev/stderr"
		exit 1
	}
	close(control)

	# Expand tokens before validating the package name.
	for (f in F)
		gsub(/@VERSION@/, version, F[f])
	for (f in F)
		gsub(/@UPSTREAM@/, upstream, F[f])
	for (f in F)
		gsub(/@KVERS@/, kvers, F[f])
	for (f in F)
		gsub(/@LINUX_MIN@/, linux_min, F[f])
	for (f in F)
		gsub(/@LINUX_NEXT@/, linux_next, F[f])

	# Cap template floors at the build host's versions; never raise one.
	if ("Depends" in F)
		F["Depends"] = cap_host_floors(F["Depends"])

	# Replace or add floors derived from the built ELF files.
	dep = ("Depends" in F) ? F["Depends"] : ""
	if (dep != "" || nneed > 0) {
		dep = rewrite_depends(dep)
		if (dep != "")
			F["Depends"] = dep
		else
			delete F["Depends"]
	}

	if (!("Package" in F) || F["Package"] != pkgname) {
		printf "control: Package must be %s\n", pkgname > "/dev/stderr"
		exit 1
	}
	if ("Architecture" in F) {
		printf "control: Architecture belongs in the manifest\n" \
		    > "/dev/stderr"
		exit 1
	}
	if (!("Description" in F)) {
		printf "control: no Description\n" > "/dev/stderr"
		exit 1
	}

	F["Source"] = source_name
	F["Version"] = version
	F["Architecture"] = architecture
	F["Installed-Size"] = installed_size
	if (!("Priority" in F))
		F["Priority"] = "optional"

	printf "" > out
	for (i = 1; i <= nord; i++) {
		f = order[i]
		if (!(f in F))
			continue
		printf "%s: %s\n", f, F[f] >> out
		delete F[f]
	}
	for (f in F)
		printf "%s: %s\n", f, F[f] >> out
	close(out)
}
CONTROL
}

# ---------------------------------------------------------------- subcommands

cmd_check()
{
	missing=
	for tool in awk cat cp cut date dirname find gzip head md5sum mkdir \
	    mktemp objcopy od readelf rm sed sort strip tr xargs; do
		if ! command -v "$tool" >/dev/null 2>&1; then
			missing="$missing $tool"
		fi
	done
	if ! command -v dpkg-deb >/dev/null 2>&1; then
		missing="$missing dpkg-deb"
	fi

	# sphinx-build renders openzfs-pyzfs-doc; `nodoc` in DEB_BUILD_OPTIONS
	# skips it.
	case " ${DEB_BUILD_OPTIONS:-} " in
	*nodoc*)
		note "nodoc in DEB_BUILD_OPTIONS: sphinx-build not required"
		;;
	*)
		if ! command -v sphinx-build >/dev/null 2>&1; then
			missing="$missing sphinx-build"
		fi
		;;
	esac

	if [ -n "$missing" ]; then
		die "missing required tools:$missing"
	fi

	# dwz is optional; relations come from the control templates, not
	# dpkg-shlibdeps.
	if ! command -v dwz >/dev/null 2>&1; then
		warn "dwz not found: debug symbols will not be compressed"
	fi

	if ! command -v dpkg-shlibdeps >/dev/null 2>&1; then
		note "dpkg-shlibdeps absent; relations come from the templates"
	fi

	# Build dependencies.
	# shellcheck disable=SC2310
	if ! debian_host; then
		note "non-Debian host: skipping build-dependency check"
		warn "non-Debian host: packages are build-only; dependency" \
		    "floors are derived from the built ELF where available and" \
		    "otherwise from the control templates, so they may not be" \
		    "installable on Debian"
	elif [ "${MKDEB_SKIP_BUILD_DEP_CHECK:-0}" != 1 ] &&
	    command -v dpkg-query >/dev/null 2>&1; then
		missing=
		for dep in libaio-dev libblkid-dev libcurl4-openssl-dev \
		    libelf-dev libpam0g-dev libssl-dev libtirpc-dev libtool \
		    libudev-dev po-debconf python3-all-dev python3-cffi \
		    python3-setuptools python3-sphinx uuid-dev zlib1g-dev; do
			status=$(dpkg-query -W -f='${Status}' "$dep" \
			    2>/dev/null) || status=
			case $status in
			*"install ok installed") ;;
			*) missing="$missing $dep" ;;
			esac
		done
		if [ -n "$missing" ]; then
			die "missing build dependencies:$missing" \
			    "(install them, or set MKDEB_SKIP_BUILD_DEP_CHECK=1)"
		fi
	fi

	note "tools ok; version $(deb_version)"
	note "multiarch $(deb_multiarch), arch $(deb_arch linux-any)"
	note "kernel release $(deb_kvers)"
	if [ ! -d "$STAGE_ROOT" ]; then
		warn "no stage at $STAGE_ROOT; run 'make deb-stage' first"
	fi
}

cmd_classify()
{
	tmpdir >/dev/null
	allow_unassigned=0
	for arg in "$@"; do
		case $arg in
		--allow-unassigned)
			allow_unassigned=1
			;;
		*)
			die "classify: unknown option '$arg'"
			;;
		esac
	done

	run_engine diag >"$TMP/diag"

	awk -F'\t' '
		$1 == "count" { printf "  %-26s %4d files\n", $2, $3 }
	' "$TMP/diag"

	awk -F'\t' '$1 == "conflict" || $1 == "missing-rename" {
		printf "  error: %s", $2
		if ($3 != "")
			printf " (%s)", $3
		printf "\n"
	}' "$TMP/diag" >&2
	awk -F'\t' '$1 == "unused-pattern" || $1 == "unused-exclude" || \
	    $1 == "unused-drop" {
		printf "  warning: %s: pattern matches nothing: %s\n", $2, $3
	}' "$TMP/diag" >&2

	nconflict=$(awk -F'\t' '$1 == "conflict"' "$TMP/diag" | wc -l)
	nrename=$(awk -F'\t' '$1 == "missing-rename"' "$TMP/diag" | wc -l)
	npending=$(awk -F'\t' '$1 == "unassigned"' "$TMP/diag" | wc -l)
	npendingl=$(awk -F'\t' '$1 == "unassigned-symlink"' "$TMP/diag" | wc -l)

	if [ "$nconflict" -ne 0 ] || [ "$nrename" -ne 0 ]; then
		die "classification failed: $nconflict conflict(s)," \
		    "$nrename missing rename source(s)"
	fi

	if [ "$npending" -ne 0 ]; then
		if [ "$allow_unassigned" -eq 0 ]; then
			awk -F'\t' '$1 == "unassigned" { print "  " $2 }' \
			    "$TMP/diag" >&2
			die "$npending staged file(s) belong to no package"
		fi
		note "$npending staged file(s) are not assigned to any package yet"
	fi
	if [ "$npendingl" -ne 0 ] && [ "$allow_unassigned" -eq 0 ]; then
		die "$npendingl staged symlink(s) belong to no package"
	fi
}

cmd_meta()
{
	[ $# -eq 1 ] || die "meta: exactly one package name is required"
	tmpdir >/dev/null
	pkg=$1
	manifest_file "$pkg" >/dev/null
	control=$(control_file "$pkg")
	[ -d "$STAGE_ROOT" ] ||
	    die "meta: no stage at $STAGE_ROOT (run 'make deb-stage')"

	root=$WORK/$pkg
	rm -rf "$root"
	rm -rf "$WORK/$pkg-dbgsym"
	mkdir -p "$root/DEBIAN"

	run_engine pkgfiles "$pkg" >"$TMP/pkgfiles"

	pkgname=
	arch=
	: >"$TMP/files"
	: >"$TMP/conffiles"
	: >"$TMP/symlinks"
	: >"$TMP/docs"
	while IFS=$TAB read -r tag a b; do
		case $tag in
		@pkgname) pkgname=$a ;;
		@arch) arch=$a ;;
		@conffile) printf '%s\n' "$a" >>"$TMP/conffiles" ;;
		@symlink) printf '%s\t%s\n' "$a" "$b" >>"$TMP/symlinks" ;;
		@doc) printf '%s\t%s\n' "$a" "$b" >>"$TMP/docs" ;;
		@file) printf '%s\t%s\n' "$a" "$b" >>"$TMP/files" ;;
		*) die "meta $pkg: unexpected engine record '$tag'" ;;
		esac
	done <"$TMP/pkgfiles"

	[ -n "$pkgname" ] || die "meta $pkg: the manifest has no pkgname"
	[ "$pkgname" = "$pkg" ] ||
	    die "meta $pkg: the manifest names '$pkgname'"
	[ -n "$arch" ] || die "meta $pkg: the manifest has no arch"

	if [ ! -s "$TMP/files" ] && [ ! -s "$TMP/symlinks" ]; then
		mp_gen=$(resolve_dir "$SCRIPT_DIR" "$pkg")
		if [ -f "$mp_gen/gen" ]; then
			note "meta $pkg: payload comes from the gen hook"
		else
			die "meta $pkg: the manifest matched no staged files"
		fi
	fi

	# Ship assigned files, honouring renames; the kmod/ prefix is not installed.
	while IFS=$TAB read -r src dest; do
		case $src in
		kmod/*) from=$STAGE_KMOD/${src#kmod/} ;;
		*) from=$STAGE_ROOT/$src ;;
		esac
		dest=${dest#kmod/}
		if [ ! -e "$from" ] && [ ! -L "$from" ]; then
			die "meta $pkg: $from is missing from the stage"
		fi
		mkdir -p "$(dirname -- "$root/$dest")"
		cp -a -- "$from" "$root/$dest" ||
		    die "meta $pkg: cannot copy $from"
	done <"$TMP/files"

	# Manifest symlinks.
	while IFS=$TAB read -r link target; do
		[ -n "$link" ] || continue
		mkdir -p "$(dirname -- "$root/$link")"
		ln -sfn -- "$target" "$root/$link"
	done <"$TMP/symlinks"

	# Strip static libraries in place; archives produce no debug files.
	find "$root" -type f -name '*.a' | while IFS= read -r a; do
		strip --strip-debug -- "$a" || die "meta $pkg: cannot strip $a"
	done

	# *.la never ships; etc/ files lose the exec bit in the mode pass below.
	find "$root" -type f -name '*.la' -delete

	# Ship rendered output and tree/<pkg>/ overlays.
	overlay_tree "$pkg" "$root"
	run_gen_hook "$pkg" "$root"

	collect_elf_floors "$pkg" "$root"

	# Doc directory: generated copyright and changelog plus manifest `docs`.
	docdir=$root/usr/share/doc/$pkg
	mkdir -p "$docdir"
	while IFS=$TAB read -r src name; do
		[ -n "$src" ] || continue
		[ -f "$DEB_DIST_SRC/$src" ] ||
		    die "meta $pkg: $DEB_DIST_SRC/$src is missing"
		mkdir -p "$(dirname -- "$root/$name")"
		cp -a -- "$DEB_DIST_SRC/$src" "$root/$name"
	done <"$TMP/docs"
	gen_copyright "$pkg" "$root" >"$docdir/copyright"

	maintainer=$(awk -F': ' '/^Maintainer:/ { print $2; exit }' "$control")
	[ -n "$maintainer" ] || die "meta $pkg: the control template has no" \
	    "Maintainer"

	version=$(deb_version)
	gen_changelog "$maintainer" "$version" | gzip -9n \
	    >"$docdir/changelog.Debian.gz"

	compress_tree "$root"

	# Fix modes after compression and before md5sums and Installed-Size.
	find "$root" -type f | LC_ALL=C sort | while IFS= read -r f; do
		mode=$(shipped_mode "${f#"$root"/}")
		if [ -n "$mode" ]; then
			chmod "$mode" -- "$f" ||
			    die "meta $pkg: cannot chmod $f"
		fi
	done

	# conffiles: every shipped file under etc/, cross-checked with the manifest.
	if [ -d "$root/etc" ]; then
		find "$root/etc" -type f | sed "s|^$root/||" |
		    LC_ALL=C sort >"$TMP/etc-files"
	else
		: >"$TMP/etc-files"
	fi
	LC_ALL=C sort -u -o "$TMP/conffiles" "$TMP/conffiles"
	if ! cmp -s "$TMP/etc-files" "$TMP/conffiles"; then
		warn "meta $pkg: manifest conffiles differ from the shipped" \
		    "etc/ files (the shipped set wins)"
		diff -u "$TMP/etc-files" "$TMP/conffiles" >&2 || true
	fi
	if [ -s "$TMP/etc-files" ]; then
		sed 's|^|/|' "$TMP/etc-files" >"$root/DEBIAN/conffiles"
	fi
	# Plus manifest-declared conffiles outside etc/.
	pkg_scripts=$(resolve_dir "$SCRIPT_DIR" "$pkg")
	if [ -f "$pkg_scripts/conffiles" ]; then
		{
			[ -f "$root/DEBIAN/conffiles" ] &&
			    cat "$root/DEBIAN/conffiles"
			sed -e 's|^/*|/|' "$pkg_scripts/conffiles"
		} >"$TMP/conffiles.all"
		awk 'NF && $0 !~ /^#/ && !seen[$0]++' "$TMP/conffiles.all" \
		    >"$root/DEBIAN/conffiles"
	fi

	# shlibs for shared objects in the library directory; the no-op case also
	# decides the ldconfig trigger.
	if [ -d "$root/usr/lib" ]; then
		find "$root/usr/lib" -type f -name '*.so.[0-9]*' | sed "s|^$root/||" |
		    LC_ALL=C sort | while IFS= read -r lib; do
		base=${lib##*/}
		soname=${base%%.so.*}
		major=${base#*.so.}
		major=${major%%.*}
		case $soname in
		'' | "$base") continue ;;
		*) ;;
		esac
		printf '%s %s %s (>= %s)\n' "$soname" "$major" "$pkg" "$version"
	    done >"$TMP/shlibs"
	else
		: >"$TMP/shlibs"
	fi
	: >"$TMP/triggers.gen"
	if [ -s "$TMP/shlibs" ]; then
		cp -- "$TMP/shlibs" "$root/DEBIAN/shlibs"
		printf 'activate-noawait ldconfig\n' >>"$TMP/triggers.gen"
	fi

	# initramfs content adds the update-initramfs trigger.
	if [ -d "$root/usr/share/initramfs-tools" ]; then
		printf 'activate-await update-initramfs\n' >>"$TMP/triggers.gen"
	fi

	# Package directives first, then generated ones not already present.
	if [ -f "$pkg_scripts/triggers" ]; then
		expand_tokens_file "$pkg_scripts/triggers" >"$TMP/triggers.pkg"
	else
		: >"$TMP/triggers.pkg"
	fi
	cat "$TMP/triggers.pkg" "$TMP/triggers.gen" |
	    awk 'NF && $0 !~ /^#/ && !seen[$0]++' >"$root/DEBIAN/triggers"
	[ -s "$root/DEBIAN/triggers" ] || rm -f "$root/DEBIAN/triggers"

	install_scripts "$pkg" "$root"

	write_md5sums "$root" >"$root/DEBIAN/md5sums"

	darch=$(deb_arch "$arch")
	size=$(installed_size "$root")
	upstream=$(meta_value 'Version:')
	kvers=$(deb_kvers)
	linux_min=$(meta_value 'Linux-Minimum:')
	linux_next=$(meta_value 'Linux-Maximum:' |
	    awk -F'[ .]' '{ print $1 "." $2 + 1 }')
	host_sphinx=$(host_upstream_version python3-sphinx)
	[ -n "$host_sphinx" ] ||
	    host_sphinx=$(host_upstream_version libjs-sphinxdoc)
	write_control_awk
	awk -f "$TMP/control.awk" \
	    -v control="$control" \
	    -v floorfile="$TMP/elf-floors" \
	    -v pkgname="$pkg" \
	    -v source_name="$SOURCE_NAME" \
	    -v version="$version" \
	    -v upstream="$upstream" \
	    -v kvers="$kvers" \
	    -v linux_min="$linux_min" \
	    -v linux_next="$linux_next" \
	    -v host_sphinx="$host_sphinx" \
	    -v architecture="$darch" \
	    -v installed_size="$size" \
	    -v out="$root/DEBIAN/control" || die "meta $pkg: cannot write control"

	if grep -q '[$]{' "$root/DEBIAN/control"; then
		die "meta $pkg: unresolved substvar in control"
	fi
	if grep -q '@[A-Z_][A-Z_]*@' "$root/DEBIAN/control"; then
		die "meta $pkg: unresolved placeholder in control"
	fi

	# Normalise mtimes last for reproducibility.
	normalise_mtime "$root"

	note "$pkg: $size KiB, $(wc -l <"$TMP/files") file(s) -> $root"
}

cmd_dbgsym()
{
	[ $# -eq 1 ] || die "dbgsym: exactly one package name is required"
	tmpdir >/dev/null
	pkg=$1
	src=$WORK/$pkg
	[ -f "$src/DEBIAN/control" ] || die "dbgsym: run 'meta $pkg' first"

	dst=$WORK/$pkg-dbgsym
	rm -rf "$dst"
	mkdir -p "$dst/usr/lib/debug/.build-id"

	: >"$TMP/ids"
	find "$src" -path "$src/DEBIAN" -prune -o -type f -print |
	    LC_ALL=C sort | while IFS= read -r f; do
		case $f in
		*.a) continue ;;
		*) ;;
		esac
		magic=$(head -c 4 -- "$f" 2>/dev/null | od -An -tx1 |
		    tr -d ' \n') || magic=
		[ "$magic" = "7f454c46" ] || continue

		id=$(readelf -n -- "$f" 2>/dev/null |
		    awk '/Build ID:/ { print $3; exit }') || id=
		if [ -z "$id" ]; then
			printf '%s: no build-id, not split\n' "$f" >&2
			continue
		fi

		prefix=$(printf '%s' "$id" | cut -c1-2)
		rest=$(printf '%s' "$id" | cut -c3-)
		debug=$dst/usr/lib/debug/.build-id/$prefix/$rest.debug
		mkdir -p "$dst/usr/lib/debug/.build-id/$prefix"

		objcopy --only-keep-debug -- "$f" "$debug" ||
		    die "dbgsym: cannot extract debug info from $f"
		chmod 0644 -- "$debug"

		case $f in
		*.so | *.so.*)
			strip --strip-unneeded -- "$f"
			;;
		*.ko)
			# Kernel modules keep debug info out of the module itself.
			strip --strip-debug -- "$f"
			;;
		*)
			strip --remove-section=.comment --remove-section=.note \
			    -- "$f"
			;;
		esac || die "dbgsym: cannot strip $f"

		objcopy --add-gnu-debuglink="$debug" -- "$f" ||
		    die "dbgsym: cannot add the debuglink to $f"
		printf '%s\n' "$id"
	    done >"$TMP/ids"

	if [ ! -s "$TMP/ids" ]; then
		warn "dbgsym: $pkg has no ELF with a build-id; skipping"
		rm -rf "$dst"
		return 0
	fi

	mkdir -p "$dst/DEBIAN" "$dst/usr/share/doc"
	ln -sfn "$pkg" "$dst/usr/share/doc/$pkg-dbgsym"

	# Compress each .debug file on its own, then build the multifile when there
	# is more than one.  dwz is optional.
	nDebug=$(find "$dst/usr/lib/debug/.build-id" -type f -name '*.debug' |
	    wc -l)
	if command -v dwz >/dev/null 2>&1; then
		if ! find "$dst/usr/lib/debug/.build-id" -type f -name '*.debug' \
		    -print0 | xargs -0 -r dwz; then
			warn "dbgsym: dwz failed for $pkg; debug info stays" \
			    "uncompressed"
		fi
		if [ "$nDebug" -gt 1 ]; then
			ma=$(deb_multiarch)
			dwzdir=$dst/usr/lib/debug/.dwz/$ma
			mkdir -p "$dwzdir"
			if find "$dst/usr/lib/debug/.build-id" -type f \
			    -name '*.debug' -print0 |
			    xargs -0 -r dwz -m "$dwzdir/$pkg.debug" &&
			    [ -s "$dwzdir/$pkg.debug" ]; then
				chmod 0644 -- "$dwzdir/$pkg.debug"
			else
				warn "dbgsym: no multifile for $pkg; removing" \
				    ".dwz/"
				rm -rf -- "$dst/usr/lib/debug/.dwz"
			fi
		fi
	else
		warn "dbgsym: dwz not found; debug info for $pkg stays" \
		    "uncompressed"
	fi

	# Refresh Installed-Size and md5sums after stripping.
	set_control_field "$src/DEBIAN/control" Installed-Size \
	    "$(installed_size "$src")"
	write_md5sums "$src" >"$src/DEBIAN/md5sums"

	normalise_mtime "$src"

	version=$(deb_version)
	darch=$(deb_arch "$(manifest_arch "$pkg")")
	maintainer=$(awk -F': ' '/^Maintainer:/ { print $2; exit }' \
	    "$(control_file "$pkg")")
	size=$(installed_size "$dst")
	nids=$(LC_ALL=C sort -u "$TMP/ids" | wc -l)
	ids=$(LC_ALL=C sort -u "$TMP/ids" | tr '\n' ' ')

	{
		printf 'Package: %s-dbgsym\n' "$pkg"
		printf 'Source: %s\n' "$SOURCE_NAME"
		printf 'Version: %s\n' "$version"
		printf 'Auto-Built-Package: debug-symbols\n'
		printf 'Architecture: %s\n' "$darch"
		printf 'Maintainer: %s\n' "$maintainer"
		printf 'Installed-Size: %s\n' "$size"
		printf 'Depends: %s (= %s)\n' "$pkg" "$version"
		printf 'Section: contrib/debug\n'
		printf 'Priority: optional\n'
		printf 'Description: debug symbols for %s\n' "$pkg"
		printf 'Build-Ids: %s\n' "${ids% }"
	} >"$dst/DEBIAN/control"

	write_md5sums "$dst" >"$dst/DEBIAN/md5sums"

	# Normalise mtimes last for reproducibility.
	normalise_mtime "$dst"

	note "$pkg-dbgsym: $nids debug file(s), $size KiB"
}

build_one()
{
	# $1 = package directory, $2 = package name, $3 = arch, $4 = version
	bo_root=$1
	bo_name=$2
	bo_arch=$3
	bo_version=$4
	bo_deb=$OUT/${bo_name}_${bo_version}_${bo_arch}.deb

	mkdir -p "$OUT"
	rm -f -- "$bo_deb"
	dpkg-deb --root-owner-group --build "$bo_root" "$bo_deb" >/dev/null ||
	    die "build: dpkg-deb failed for $bo_name"
	note "$bo_deb"
}

cmd_build()
{
	[ $# -eq 1 ] || die "build: exactly one package name is required"
	pkg=$1
	[ -f "$WORK/$pkg/DEBIAN/control" ] || die "build: run 'meta $pkg' first"

	version=$(deb_version)
	arch=$(deb_arch "$(manifest_arch "$pkg")")

	build_one "$WORK/$pkg" "$pkg" "$arch" "$version"
	if [ -f "$WORK/$pkg-dbgsym/DEBIAN/control" ]; then
		build_one "$WORK/$pkg-dbgsym" "$pkg-dbgsym" "$arch" "$version"
	fi
}

cmd_list()
{
	manifest_packages
}

# -------------------------------------------------------------------- dispatch

[ $# -ge 1 ] || {
	usage
	exit 2
}

command=$1
shift

case $command in
check) cmd_check "$@" ;;
classify) cmd_classify "$@" ;;
meta) cmd_meta "$@" ;;
dbgsym) cmd_dbgsym "$@" ;;
build) cmd_build "$@" ;;
list) cmd_list ;;
-h | --help | help) usage ;;
*)
	usage
	die "unknown command '$command'"
	;;
esac
