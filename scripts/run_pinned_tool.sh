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
# installed tool must report it.
expected=$(sed -n "s|^${package}@||p" Mintfile)
if [[ -z "$expected" ]]; then
	echo "Mintfile pins no $package" >&2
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
