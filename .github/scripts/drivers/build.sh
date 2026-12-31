#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
shopt -s nullglob

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
driver=${1:?Driver name is required}
mode=${2:?Build mode is required}
driver_dir="$script_dir/$driver"

[[ -f "$driver_dir/driver.sh" ]] || {
	echo "Unknown driver: $driver" >&2
	exit 2
}

# Defaults that driver.sh may override.
DRIVER_NEEDS_HOST_TOOLS=false
DRIVER_NEEDS_WAYLAND_PROTOCOLS=false
DRIVER_TERMUX_PACKAGE=""
DRIVER_TERMUX_EXCLUDE_SUBPROJECTS=false
DRIVER_LINUX_HOST_EXTRA_PKGS=()
DRIVER_LINUX_SYSROOT_PKGS=()

# shellcheck source=SCRIPTDIR/lib/common.sh
source "$script_dir/lib/common.sh"
# shellcheck source=SCRIPTDIR/lib/package.sh
source "$script_dir/lib/package.sh"
# shellcheck source=/dev/null
source "$driver_dir/driver.sh"

if [[ "$mode" == install-ci-dependencies ]]; then
	install_ci_dependencies "${3:?ABI target is required}"
	exit
fi

raw_tag=${3:?Upstream tag is required}
work=$(realpath -m "${4:?Work directory is required}")
target=${5:-}

upstream_tag=$(driver_normalize_tag "$raw_tag")
[[ "$upstream_tag" =~ $DRIVER_TAG_REGEX ]] || {
	echo "Invalid upstream tag for $driver: $upstream_tag" >&2
	exit 2
}
release_tag=$(driver_release_tag "$upstream_tag")

mkdir -p "$work"
cd "$work"

function run_linux_build() {
	linux_target_spec "$target"
	unpack_source

	if declare -F driver_prepare_linux_tree >/dev/null; then
		driver_prepare_linux_tree "$driver_dir"
	fi

	local sysroot="$work/sysroot"
	setup_debian_sysroot "$LINUX_DEBIAN_ARCH" "$LINUX_TRIPLE" "$sysroot" "${DRIVER_LINUX_SYSROOT_PKGS[@]}"

	if [[ "$DRIVER_NEEDS_WAYLAND_PROTOCOLS" == true ]]; then
		install_wayland_protocols "$sysroot"
	fi

	write_linux_cross_file "$LINUX_TRIPLE" "$LINUX_CPU" "$sysroot" "$LINUX_COMPILE_ARGS"

	driver_build_linux "$target" "$LINUX_TRIPLE" "$LINUX_DEBIAN_ARCH" "$sysroot"
	driver_package_linux "$release_tag" "$target" "$sysroot" "$LINUX_TRIPLE"
}

case "$mode" in
prepare)
	driver_prepare_source "$upstream_tag" "$release_tag"
	;;
prepare-termux)
	prepare_termux_package "$driver_dir" "$upstream_tag" "$target" "${6:?Termux packages checkout is required}"
	;;
package-termux)
	package_termux_deb "$release_tag" "$target" "${6:?Termux packages checkout is required}"
	;;
linux)
	run_linux_build
	;;
*)
	echo "Usage: $0 <driver> {install-ci-dependencies|prepare|prepare-termux|package-termux|linux} ..." >&2
	exit 2
	;;
esac
