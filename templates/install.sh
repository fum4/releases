#!/bin/sh
# Install @BINARY@ (@PKG@) from @BASE@/@PKG@, the release signature verified first.
#
#   curl -fsSL @BASE@/@PKG@/install.sh | sh                        # the latest release
#   curl -fsSL @BASE@/@PKG@/install.sh | sh -s -- --version vX.Y.Z  # a pinned release
#   install.sh --system            # /usr/local/bin, with sudo (root always installs there)
#   install.sh --binary ./@BINARY@-linux-amd64   # a local file: no download, no signature
#   install.sh --dry-run           # print what would happen, change nothing
#   install.sh --no-setup          # never offer the package's setup step (see below)
#   install.sh -- <args…>          # then run @BINARY@ <args…> (everything after --)
#
# A package with a setup step (fum4/releases packages, post_install) runs it once the
# install succeeded: `<installed path> <args>` on a terminal after a [Y/n] prompt, the
# answer and the step's stdin from /dev/tty (curl | sh has the script on stdin). No
# terminal, CI or NONINTERACTIVE set, or --no-setup: it prints the command instead. Args
# after -- skip it (that run is the next step). A failed step is reported and does not
# fail the install. NOMADWARE_RELEASES_TEST_TTY replaces /dev/tty in the tests only.
#
# A package with an upgrade step (post_upgrade, e.g. ephedra's `node restart`) gets it only
# when this run replaced an existing binary, never on a fresh install or a rerun of the
# same build: `<installed path> <args>`, no prompt, stdin closed, its output on stderr. A
# failed step is reported on one line and does not fail the install.
#
# Puts @BINARY@ in ~/.local/bin (HOME must be absolute), or /usr/local/bin as root or with
# --system. Releases are <base>/<tag>/@BINARY@-<os>-<arch>, SHA256SUMS and SHA256SUMS.sig,
# and <base>/latest; NOMADWARE_RELEASES_BASE replaces the base (a test serves file://).
# SHA256SUMS must carry a signature that ssh-keygen -Y verify accepts against
# ALLOWED_SIGNERS before any hash in it is read, and list a RELEASE file reading
# "@PKG@ <tag>" (so another package's or tag's signed files are refused). latest is not
# signed: it may not name a release older than the installed one (recorded in
# <prefix>/share/nomadware-releases/@PKG@.version); --version downgrades on purpose.
# No credential goes with a download.
#
# Rendered from fum4/releases templates/install.sh by bin/render-install: edit the template.
set -eu

PKG=@PKG@
BINARY=@BINARY@
RELEASE_BASE=@BASE@/@PKG@
ALLOWED_SIGNERS='@ALLOWED_SIGNERS@'
SIGN_IDENTITY=@SIGN_IDENTITY@
SIGN_NAMESPACE=@SIGN_NAMESPACE@
# Arguments for the installed binary once installed (empty: none); [a-z0-9 -] only.
POST_INSTALL='@POST_INSTALL@'
# Arguments for the installed binary after it replaced an existing one (empty: none); [a-z0-9 -] only.
POST_UPGRADE='@POST_UPGRADE@'

die() { echo "install.sh: $*" >&2; exit 1; }

usage() {
	die "usage: install.sh [--version vX.Y.Z | --binary PATH] [--system] [--dry-run] [--no-setup] [-- $BINARY args…]"
}

is_tag() {
	case $1 in
	v[0-9]*.[0-9]*.[0-9]*) ;;
	*) return 1 ;;
	esac
	case ${1#v} in
	*[!0-9.]* | *..* | *. | *.*.*.*) return 1 ;;
	esac
}

sha256() {
	if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}

# fetch url out. Real downloads are https only, redirects included; file:// is the tests' release home.
fetch() {
	case $1 in
	file://*) curl -fsSL -o "$2" "$1" ;;
	*) curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL -o "$2" "$1" ;;
	esac
}

# ver_gt a b: tag a is newer than tag b.
ver_gt() {
	[ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "${1#v}" "${2#v}" | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)" = "${1#v}" ]
}

# mktmp makes this run's temp dir; rm_tmp removes exactly that dir and nothing else.
mktmp() {
	tmp_root=${TMPDIR:-/tmp}
	tmp=$(mktemp -d "${tmp_root%/}/$PKG-install.XXXXXXXXXX") || die "cannot create a temp dir in $tmp_root"
	tmp_own=$tmp
	trap rm_tmp EXIT
	trap 'exit 130' INT TERM # through EXIT, so an interrupt still cleans up
}

rm_tmp() {
	[ -n "${tmp_own:-}" ] && [ "$tmp" = "$tmp_own" ] || return 0
	case $tmp in
	*..*) return 0 ;;
	"${tmp_root%/}/$PKG"-install.*) rm -rf "${tmp:?}" ;;
	esac
}

path_hint() {
	case :$PATH: in
	*:"$1":*) ;;
	*) echo "install.sh: $1 is not on PATH: add export PATH=\"$1:\$PATH\" to your shell profile" >&2 ;;
	esac
}

# old_openssh prints the OpenSSH version when it predates 8.1, the first with -Y verify.
old_openssh() {
	v=$(ssh -V 2>&1 | sed -n 's/^OpenSSH_\([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1.\2/p') || return 1
	[ -n "$v" ] || return 1
	major=${v%.*} minor=${v#*.}
	[ "$major" -lt 8 ] || { [ "$major" -eq 8 ] && [ "$minor" -lt 1 ]; } || return 1
	echo "$v"
}

verify_sums() {
	# One armored signature and nothing else: ssh-keygen ignores bytes after its END line.
	if [ "$(sed -n 1p "$1/SHA256SUMS.sig")" != '-----BEGIN SSH SIGNATURE-----' ] ||
		[ "$(sed -n '$p' "$1/SHA256SUMS.sig")" != '-----END SSH SIGNATURE-----' ]; then
		die "the release's signature does not verify: do not use it, report it"
	fi
	printf '%s\n' "$ALLOWED_SIGNERS" >"$1/allowed_signers" || die "cannot write $1/allowed_signers"
	if ! ssh-keygen -Y verify -f "$1/allowed_signers" -I "$SIGN_IDENTITY" -n "$SIGN_NAMESPACE" -s "$1/SHA256SUMS.sig" <"$1/SHA256SUMS" >/dev/null 2>&1; then
		if old=$(old_openssh); then
			die "this machine's OpenSSH is $old: verifying the release's signature needs OpenSSH 8.1 or later: upgrade openssh-client, then rerun"
		fi
		die "the release's signature does not verify: do not use it, report it"
	fi
}

# say prints a step on stderr; a dry run prefixes what it would do.
say() { if [ -n "$dry" ]; then echo "dry run: would $*" >&2; else echo "$*" >&2; fi; }

# should_prompt_setup: a person can answer the setup prompt — the terminal ($tty) opens
# for reading and for writing — and nobody opted out (--no-setup, CI, NONINTERACTIVE).
# true, not ':': a failed redirection on a special builtin exits a non-interactive dash.
# >> so the probe and the prompt never truncate the tests' answer file.
should_prompt_setup() {
	[ -z "$no_setup" ] && [ -z "${CI:-}" ] && [ -z "${NONINTERACTIVE:-}" ] || return 1
	{ true <"$tty"; } 2>/dev/null && { true >>"$tty"; } 2>/dev/null
}

# post_install runs the package's setup step from the binary just installed, after a
# prompt when should_prompt_setup, or prints it as the next step. Never fails the run:
# the install itself succeeded, and a failed step is reported with how to rerun it.
post_install() {
	[ -n "$POST_INSTALL" ] || return 0
	step="$dest $POST_INSTALL"
	if [ -n "$dry" ]; then
		say "offer to run $step"
		return 0
	fi
	if ! should_prompt_setup; then
		echo "Next: run '$step' to configure $PKG." >&2
		return 0
	fi
	printf 'Set up %s now? [Y/n] ' "$PKG" >>"$tty"
	answer=''
	read -r answer <"$tty" || answer=${answer:-n} # end of input with no answer: no
	case $answer in
	'' | [Yy] | [Yy][Ee][Ss]) ;;
	*)
		echo "Skipped. Next: run '$step' to configure $PKG." >&2
		return 0
		;;
	esac
	rc=0
	# shellcheck disable=SC2086 # split on purpose: words of [a-z0-9-] (bin/render-install checks)
	"$dest" $POST_INSTALL <"$tty" || rc=$?
	[ "$rc" = 0 ] ||
		echo "install.sh: '$step' failed (exit $rc); $dest is installed all the same: rerun '$step' to finish setting it up" >&2
	return 0
}

# post_upgrade runs the package's upgrade step from the binary just installed, only when
# it replaced an existing one ($replaced): no prompt, stdin closed, its output on stderr
# (stdout stays the caller's, for args after --). Never fails the run: a failure is one
# line saying how to rerun it.
post_upgrade() {
	[ -n "$POST_UPGRADE" ] && [ -n "$replaced" ] || return 0
	step="$dest $POST_UPGRADE"
	if [ -n "$dry" ]; then
		say "run $step"
		return 0
	fi
	rc=0
	# shellcheck disable=SC2086 # split on purpose: words of [a-z0-9-] (bin/render-install checks)
	"$dest" $POST_UPGRADE </dev/null >&2 || rc=$?
	[ "$rc" = 0 ] ||
		echo "install.sh: '$step' failed (exit $rc); $dest is upgraded all the same: rerun '$step'" >&2
	return 0
}

# The body is one function, called on the last line: a download cut short by curl | sh
# defines nothing runnable instead of running half a script.
main() {
	version='' binary='' system='' dry='' no_setup='' replaced=''
	tmp='' tmp_own='' tmp_root=''
	tty=${NOMADWARE_RELEASES_TEST_TTY:-/dev/tty}
	while [ $# -gt 0 ]; do
		case $1 in
		--version) [ $# -ge 2 ] || usage; version=$2; shift 2 ;;
		--binary) [ $# -ge 2 ] || usage; binary=$2; shift 2 ;;
		--system) system=1; shift ;;
		--dry-run) dry=1; shift ;;
		--no-setup) no_setup=1; shift ;;
		--) shift; break ;;
		*) usage ;;
		esac
	done
	if [ -n "$version" ] && [ -n "$binary" ]; then die "pass --version or --binary, not both"; fi
	# The version becomes a URL path: nothing but a tag gets that far.
	if [ -n "$version" ] && ! is_tag "$version"; then
		die "bad --version $version: want vMAJOR.MINOR.PATCH, e.g. v0.1.0"
	fi

	sudo=''
	if [ "$(id -u)" = 0 ]; then
		dir=/usr/local/bin
	elif [ -n "$system" ]; then
		dir=/usr/local/bin
		command -v sudo >/dev/null || die "--system installs to $dir with sudo, and there is no sudo: rerun as root, or drop --system for ~/.local/bin"
		sudo=sudo
	else
		case ${HOME:-} in
		/*) ;;
		*) die "HOME is '${HOME:-}', not an absolute path: $BINARY goes in \$HOME/.local/bin; set HOME (or pass --system) and rerun" ;;
		esac
		dir=$HOME/.local/bin
	fi
	dest=$dir/$BINARY
	# Which release is installed: the downgrade guard below reads it, a release install
	# writes it, a --binary install (version unknown) removes it.
	record=${dir%/bin}/share/nomadware-releases/$PKG.version
	installed=''
	if [ -f "$dest" ] && [ -f "$record" ]; then installed=$(sed -n 1p "$record"); fi
	is_tag "$installed" || installed=''

	if [ -z "$binary" ]; then
		os=$(uname -s | tr '[:upper:]' '[:lower:]')
		case $os in
		linux | darwin) ;;
		*) die "no $BINARY release for $os: releases are built for linux and darwin" ;;
		esac
		case $(uname -m) in
		x86_64 | amd64) arch=amd64 ;;
		aarch64 | arm64) arch=arm64 ;;
		*) die "no $BINARY release for $(uname -m): releases are built for amd64 and arm64" ;;
		esac
		asset=$BINARY-$os-$arch
		command -v ssh-keygen >/dev/null ||
			die "no ssh-keygen, which verifies the release's signature: install openssh-client, then rerun"
		mktmp
		site=${NOMADWARE_RELEASES_BASE:+${NOMADWARE_RELEASES_BASE%/}/$PKG}
		site=${site:-$RELEASE_BASE}
		if [ -z "$version" ]; then
			# Read once: the asset and SHA256SUMS below come from this one tag, so a
			# release published meanwhile can't mix two versions.
			fetch "$site/latest" "$tmp/latest" || die "download $site/latest failed: check the network, or pin a release with --version vX.Y.Z"
			version=$(sed -n 1p "$tmp/latest")
			if [ "$(awk 'END { print NR }' "$tmp/latest")" != 1 ] || ! is_tag "$version"; then
				die "$site/latest is not one vMAJOR.MINOR.PATCH line: refusing it; pin a release with --version vX.Y.Z"
			fi
			# latest is not signed: a latest older than what is installed is a downgrade nobody
			# asked for. Going back is an explicit --version.
			if [ -n "$installed" ] && ver_gt "$installed" "$version"; then
				die "$site/latest is $version, older than the installed $installed: refusing to downgrade; pass --version $version to do it on purpose, and report it if you did not expect it"
			fi
		fi
		base=$site/$version
		fetch "$base/SHA256SUMS" "$tmp/SHA256SUMS" ||
			die "download $base/SHA256SUMS failed: check the network, and that release $version exists"
		fetch "$base/SHA256SUMS.sig" "$tmp/SHA256SUMS.sig" ||
			die "download $base/SHA256SUMS.sig failed: a release without it is unsigned: do not use it, report it"
		# Before any hash is read: an unsigned SHA256SUMS vouches for nothing.
		verify_sums "$tmp"
		# The signed sums vouch for RELEASE, and RELEASE names the package and tag they
		# belong to: another package's or another tag's signed files are refused here.
		rel=$(awk '$2 == "RELEASE" || $2 == "*RELEASE" { print $1 }' "$tmp/SHA256SUMS")
		[ -n "$rel" ] || die "release $version has no signed RELEASE entry: do not use it, report it"
		fetch "$base/RELEASE" "$tmp/RELEASE" || die "download $base/RELEASE failed: check the network"
		[ "$(sha256 "$tmp/RELEASE")" = "$rel" ] || die "RELEASE does not match the signed SHA256SUMS: do not use it, report it"
		[ "$(cat "$tmp/RELEASE")" = "$PKG $version" ] ||
			die "$base is signed as '$(head -c 80 "$tmp/RELEASE")', not $PKG $version: do not use it, report it"
		want=$(awk -v a="$asset" '$2 == a || $2 == "*" a { print $1 }' "$tmp/SHA256SUMS")
		[ -n "$want" ] || die "release $version has no $asset (built for: $(awk '{ sub(/^\*/, "", $2); print $2 }' "$tmp/SHA256SUMS" | paste -sd' ' -))"
		fetch "$base/$asset" "$tmp/$asset" || die "download $base/$asset failed: check the network"
		[ "$(sha256 "$tmp/$asset")" = "$want" ] || die "checksum mismatch for $asset: refusing to install it"
		echo "install.sh: verified $PKG $version ($asset)" >&2
		binary=$tmp/$asset
	fi
	[ -f "$binary" ] || die "no such binary: $binary"

	if [ -f "$dest" ] && [ "$(sha256 "$binary")" = "$(sha256 "$dest")" ]; then
		echo "install.sh: $dest is already this build" >&2
	else
		if [ -f "$dest" ]; then replaced=1; fi
		say "install $dest"
		if [ -z "$dry" ]; then
			$sudo mkdir -p "$dir" || die "cannot create $dir"
			$sudo install -m 0755 "$binary" "$dest.new" || die "cannot write $dest.new"
			$sudo mv -f "$dest.new" "$dest" || die "cannot replace $dest"
		fi
	fi
	if [ -z "$dry" ]; then
		if [ -n "$version" ]; then
			$sudo mkdir -p "$(dirname "$record")" || die "cannot create $(dirname "$record")"
			printf '%s\n' "$version" | $sudo tee "$record" >/dev/null || die "cannot write $record"
		else
			$sudo rm -f "$record"
		fi
	fi
	path_hint "$dir"

	rm_tmp # exec replaces this shell, so the EXIT trap would never clean up
	post_upgrade
	if [ $# -eq 0 ]; then
		# Args after -- are the caller's own next step: no setup step on top of them.
		post_install
		exit 0
	fi
	if [ -n "$dry" ]; then
		say "run $dest $*"
		exit 0
	fi
	exec "$dest" "$@"
}

main "$@"
