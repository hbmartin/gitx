#!/bin/bash

set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

if (( $# == 0 )); then
	echo "Usage: $0 <swiftformat|swiftlint> [arguments...]" >&2
	exit 2
fi

tool=$1
shift

case "$tool" in
	swiftformat)
		package=nicklockwood/SwiftFormat
		version_arguments=(--version)
		;;
	swiftlint)
		package=realm/SwiftLint
		version_arguments=(version)
		;;
	*)
		echo "Unsupported pinned tool: $tool" >&2
		exit 2
		;;
esac

# Mintfile pins each version once: Mint installs it, and without Mint the
# installed tool must report it. Read it as Mint does, ignoring comments,
# surrounding whitespace and the package name's case, and refuse anything but
# one numeric version, which would leave Mint to choose a release.
expected=$(awk -v package="$package" '
	{ sub(/#.*/, ""); gsub(/^[[:space:]]+|[[:space:]]+$/, "") }
	$0 == "" { next }
	{ at = index($0, "@"); name = at ? substr($0, 1, at - 1) : $0 }
	tolower(name) == tolower(package) { print at ? substr($0, at + 1) : "" }
' Mintfile)
if [[ ! "$expected" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
	echo "Mintfile must pin one numeric version of $package, such as $package@1.2.3; it pins: ${expected:-nothing}" >&2
	exit 2
fi

if command -v mint >/dev/null 2>&1; then
	exec mint run --silent "$tool" "$@"
fi

if command -v "$tool" >/dev/null 2>&1; then
	actual=$($tool "${version_arguments[@]}")
	if [[ "$actual" == "$expected" ]]; then
		exec "$tool" "$@"
	fi
	echo "$tool $actual is installed, but GitX pins $expected" >&2
	exit 1
fi

echo "$tool $expected is required. Install Mint with 'brew install mint'; Mintfile will install the pinned tool." >&2
exit 1
