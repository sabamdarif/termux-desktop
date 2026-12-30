#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
mode=$1

function setup_meson_venv() {
	local venv="${RUNNER_TEMP:?}/panfrost-venv"
	if [[ ! -x "$venv/bin/meson" ]]; then
		python3 -m venv --system-site-packages "$venv"
		"$venv/bin/pip" install 'meson==1.10.1'
	fi
	echo "$venv/bin" >>"${GITHUB_PATH:?}"
}

function install_ci_dependencies() {
	local abi="$1"
	local -a packages=()
	case "$abi" in
	source)
		packages=(python3-venv curl)
		;;
	termux)
		packages=(llvm-21 patchelf zip unzip)
		;;
	linux)
		packages=(
			llvm-21 patchelf zip unzip curl
			mmdebstrap debian-archive-keyring qemu-user libwayland-bin
			clang-21 lld-21 llvm-21-dev libclang-21-dev libclang-cpp21-dev libclc-21
			libllvmspirvlib-21-dev spirv-tools-dev spirv-headers libdrm-dev zlib1g-dev
			bison flex ninja-build pkgconf python3-venv python3-mako python3-ply python3-yaml python3-packaging
		)
		;;
	*)
		echo "Unsupported CI dependency target: $abi" >&2
		return 2
		;;
	esac
	sudo apt-get update
	sudo apt-get install -y "${packages[@]}"
	if [[ "$abi" == source || "$abi" == linux ]]; then
		setup_meson_venv
	fi
}

if [[ "$mode" == install-ci-dependencies ]]; then
	install_ci_dependencies "$2"
	exit
fi

tag=$2
work=$(realpath -m "$3")
target=${4:-}
tag=${tag#panfrost-kbase-}
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9]+([.-][a-zA-Z0-9]+)*)?$ ]] || {
	echo "Invalid upstream mali-panfrost tag: $tag" >&2
	exit 2
}
version=${tag#v}
release_tag="panfrost-kbase-$tag"
mkdir -p "$work"
cd "$work"

function checkout_ref() {
	local directory=$1 remote=$2 ref=$3
	shift 3
	git init -q "$directory"
	git -C "$directory" remote add origin "$remote"
	git -C "$directory" fetch --depth=1 "$@" origin "$ref"
	git -C "$directory" checkout -q --detach FETCH_HEAD
}

function prepare_source() {
	local upstream_repo="https://github.com/anZxKr/mali-panfrost.git"
	checkout_ref mesa "$upstream_repo" "refs/tags/$tag"

	local upstream_commit mesa_tree mesa_version
	upstream_commit=$(git -C mesa rev-parse HEAD)
	mesa_tree=$(git -C mesa rev-parse 'HEAD^{tree}')
	mesa_version=$(tr -d '[:space:]' <mesa/VERSION)
	[[ -n "$mesa_version" ]]

	# Pre-fetch and unpack static wrap dependencies once so the Linux target builds
	# use identical verified archives offline.
	meson subprojects download --sourcedir mesa expat libdrm zlib

	mkdir -p provenance/licenses
	if [[ -d mesa/LICENSES ]]; then
		cp -R mesa/LICENSES/. provenance/licenses/
	fi
	if [[ -f mesa/LICENSE ]]; then
		cp mesa/LICENSE provenance/licenses/Panfrost-LICENSE.txt
	fi
	if [[ -f mesa/THIRD_PARTY_NOTICES.md ]]; then
		cp mesa/THIRD_PARTY_NOTICES.md provenance/licenses/THIRD_PARTY_NOTICES.md
	fi
	if [[ -f mesa/android/NOTICE.txt ]]; then
		cp mesa/android/NOTICE.txt provenance/licenses/NOTICE.txt
	fi
	if [[ -f mesa/docs/license.rst ]]; then
		cp mesa/docs/license.rst provenance/licenses/Mesa-license.rst
	fi

	jq -n --arg repo "anZxKr/mali-panfrost" --arg tag "$tag" --arg release_tag "$release_tag" \
		--arg commit "$upstream_commit" --arg tree "$mesa_tree" --arg mesa_version "$mesa_version" \
		'{upstream_repo: $repo, upstream_tag: $tag, release_tag: $release_tag,
		  upstream_commit: $commit, mesa_tree: $tree, mesa_version: $mesa_version}' \
		>provenance/SOURCE.json

	tar --exclude='mesa/.git' -czf mesa-source.tar.gz mesa
	tar -czf provenance.tar.gz provenance
}

function unpack_source() {
	tar -xzf mesa-source.tar.gz
	tar -xzf provenance.tar.gz
	MESA_GIT_SHA1_OVERRIDE=$(jq -er '.upstream_commit' provenance/SOURCE.json)
	export MESA_GIT_SHA1_OVERRIDE
}

function prepare_termux() {
	local arch=${target#termux-}
	[[ "$arch" == aarch64 || "$arch" == arm ]]
	local termux_packages_dir
	termux_packages_dir=$(realpath "$1")
	unpack_source

	# Termux builds link against Termux's own libdrm and zlib packages.
	tar --exclude='mesa/subprojects' -czf mesa-termux.tar.gz mesa

	local package=panfrost-kbase
	local recipe="$termux_packages_dir/packages/$package/build.sh"
	local package_version checksum
	package_version=$(printf '%s' "$version" | tr '-' '~')
	checksum=$(sha256sum mesa-termux.tar.gz | cut -d' ' -f1)
	mkdir -p "$termux_packages_dir/packages/$package"
	cp "$script_dir/termux/build.sh" "$recipe"
	cp mesa-termux.tar.gz "$termux_packages_dir/"
	sed -i \
		-e "s/@PANFROST_VERSION@/$package_version/g" \
		-e "s/@PANFROST_MESA_SHA256@/$checksum/g" \
		-e "s/@PANFROST_MESA_GIT_SHA1@/$MESA_GIT_SHA1_OVERRIDE/g" "$recipe"
}

function package_termux() {
	local arch=${target#termux-}
	[[ "$arch" == aarch64 || "$arch" == arm ]]
	local termux_packages_dir
	termux_packages_dir=$(realpath "$1")
	local deb=("$termux_packages_dir/output/panfrost-kbase_"*_"${arch}".deb)
	[[ ${#deb[@]} == 1 && -f "${deb[0]}" ]]
	rm -rf native
	dpkg-deb -x "${deb[0]}" native
	jq --arg commit "$(git -C "$termux_packages_dir" rev-parse HEAD)" --arg target "$target" \
		'. + {target: $target, termux_packages_commit: $commit, android_min_api: 29}' \
		provenance/SOURCE.json >provenance/native.json
	mv provenance/native.json provenance/SOURCE.json
	"$script_dir/package.sh" "$release_tag" "$target" native/data/data/com.termux/files/usr llvm-strip-21
}

function build_host_tools() {
	printf "[binaries]\nllvm-config = 'llvm-config-21'\n" >host.ini
	echo "Building native Mesa shader precomp tools for $(uname -m)"
	meson setup host-build mesa --native-file host.ini \
		--buildtype=release --wrap-mode=nodownload \
		-Dmesa-clc=enabled -Dprecomp-compiler=enabled \
		-Dgallium-drivers=panfrost -Dvulkan-drivers= -Dplatforms= \
		-Dllvm=enabled -Dspirv-tools=enabled \
		-Dopengl=false -Dgles1=disabled -Dgles2=disabled \
		-Degl=disabled -Dglx=disabled -Dgbm=disabled \
		-Dtools= -Dvideo-codecs= -Dzstd=disabled \
		-Dallow-fallback-for=libdrm --force-fallback-for=libdrm,expat,zlib \
		-Dlibdrm:default_library=static -Dexpat:default_library=static -Dzlib:default_library=static
	meson compile -C host-build mesa_clc vtn_bindgen2 panfrost_compile
	export PATH="$work/host-build/src/compiler/clc:$work/host-build/src/compiler/spirv:$work/host-build/src/panfrost/clc:$PATH"
}

function install_wayland_protocols() {
	local sysroot=$1
	local wp_ver=1.44
	local wp_sha=3df1107ecf8bfd6ee878aeca5d3b7afd81248a48031e14caf6ae01f14eebb50e
	local wp_tar="wayland-protocols-${wp_ver}.tar.xz"
	local meson_bin
	meson_bin=$(command -v meson)

	curl -fsSL --retry 3 --retry-delay 2 -o "$wp_tar" \
		"https://gitlab.freedesktop.org/wayland/wayland-protocols/-/releases/${wp_ver}/downloads/${wp_tar}"
	printf '%s  %s\n' "$wp_sha" "$wp_tar" | sha256sum --check --status
	tar -xJf "$wp_tar"
	"$meson_bin" setup wp-build "wayland-protocols-${wp_ver}" --prefix=/usr -Dtests=false
	"$meson_bin" compile -C wp-build
	sudo DESTDIR="$sysroot" "$meson_bin" install -C wp-build --no-rebuild
}

function build_linux() {
	local triple cpu arch compile_args="[]"
	case "$target" in
	linux-glibc-aarch64)
		triple=aarch64-linux-gnu cpu=aarch64 arch=arm64
		;;
	linux-glibc-armhf)
		triple=arm-linux-gnueabihf cpu=arm arch=armhf
		compile_args="['-march=armv7-a', '-mfpu=neon', '-mfloat-abi=hard', '-D_FILE_OFFSET_BITS=64']"
		;;
	*) return 2 ;;
	esac

	unpack_source

	# Debian Bookworm keeps the target compiler runtime, headers, and shared
	# libraries within the glibc 2.36 baseline.
	local sysroot="$work/sysroot"
	local packages=(
		g++ libglvnd-dev
		libx11-dev libx11-xcb-dev libxcb1-dev
		libxcb-dri2-0-dev libxcb-dri3-dev libxcb-glx0-dev libxcb-present-dev
		libxcb-randr0-dev libxcb-shm0-dev libxcb-sync-dev libxcb-xfixes0-dev
		libxshmfence-dev libxxf86vm-dev libxext-dev libxfixes-dev libxdamage-dev
		libxrandr-dev x11proto-dev
		libwayland-dev libwayland-egl-backend-dev
	)
	sudo mmdebstrap --mode=root --variant=minbase --architectures="$arch" \
		--keyring=/usr/share/keyrings/debian-archive-keyring.gpg \
		--aptopt='Acquire::Retries "3"' \
		--include="$(
			IFS=,
			echo "${packages[*]}"
		)" bookworm "$sysroot" \
		"deb https://deb.debian.org/debian bookworm main" \
		"deb https://deb.debian.org/debian bookworm-updates main" \
		"deb https://deb.debian.org/debian bookworm-backports main"

	# Debian's absolute libm.so symlink escapes the sysroot during linking.
	# Falling back to libm.a pulls in errno@GLIBC_PRIVATE.
	sudo ln -srfT "$sysroot/lib/$triple/libm.so.6" "$sysroot/usr/lib/$triple/libm.so"

	# Mesa 26.3 requires wayland-protocols >= 1.41 (pure XML/pc data, no ABI impact).
	install_wayland_protocols "$sysroot"

	local target_args="['--target=$triple', '--sysroot=$sysroot', '--gcc-toolchain=$sysroot/usr']"
	cat >linux.ini <<MESON
[binaries]
c = ['clang-21'] + $target_args
cpp = ['clang++-21'] + $target_args
ar = 'llvm-ar-21'
strip = 'llvm-strip-21'
pkg-config = 'pkg-config'
wayland-scanner = '/usr/bin/wayland-scanner'

[properties]
sys_root = '$sysroot'
pkg_config_libdir = ['$sysroot/usr/lib/$triple/pkgconfig', '$sysroot/usr/share/pkgconfig']
needs_exe_wrapper = true

[built-in options]
c_args = $compile_args
cpp_args = $compile_args
c_link_args = ['--ld-path=/usr/bin/ld.lld-21', '-Wl,--undefined-version']
cpp_link_args = ['--ld-path=/usr/bin/ld.lld-21', '-Wl,--undefined-version']

[host_machine]
system = 'linux'
cpu_family = '$cpu'
cpu = '$([[ "$cpu" == arm ]] && echo armv7 || echo aarch64)'
endian = 'little'
MESON

	build_host_tools

	echo "Cross-compiling Panfrost-kbase for $arch ($triple)"
	meson setup linux-build mesa --cross-file linux.ini \
		--prefix=/opt/panfrost-kbase --libdir=lib \
		--buildtype=release --wrap-mode=nodownload \
		-Dplatforms=x11,wayland \
		-Degl=enabled -Dglvnd=enabled -Dglvnd-vendor-name=mesa \
		-Dgles2=enabled -Dopengl=true -Dgles1=disabled \
		-Dglx=dri -Dgbm=enabled -Dlibgbm-external=false \
		-Dgbm-backends-path=/opt/panfrost-kbase/lib/gbm \
		-Dgallium-drivers=panfrost -Dvulkan-drivers= -Dvulkan-layers= -Dtools= -Dvideo-codecs= \
		-Dxlib-lease=disabled \
		-Dmesa-clc=system -Dprecomp-compiler=system \
		-Dllvm=disabled -Dzstd=disabled -Dlmsensors=disabled -Dperfetto=false \
		-Dallow-fallback-for=libdrm,perfetto --force-fallback-for=expat,libdrm,zlib \
		-Dlibdrm:default_library=static -Dexpat:default_library=static -Dzlib:default_library=static
	meson compile -C linux-build

	rm -rf "$work/stage"
	DESTDIR="$work/stage" meson install -C linux-build --no-rebuild >/dev/null

	jq --arg target "$target" \
		'. + {target: $target, debian_suite: "bookworm", glibc_min: "2.36", glibcxx_min: "3.4.30", wayland_protocols: "1.44"}' \
		provenance/SOURCE.json >provenance/linux.json
	mv provenance/linux.json provenance/SOURCE.json

	"$script_dir/package.sh" "$release_tag" "$target" "$work/stage/opt/panfrost-kbase" llvm-strip-21
}

case "$mode" in
prepare) prepare_source ;;
prepare-termux) prepare_termux "${5:?Termux packages checkout is required}" ;;
package-termux) package_termux "${5:?Termux packages checkout is required}" ;;
linux) build_linux ;;
*)
	echo "Usage: $0 {install-ci-dependencies|prepare|prepare-termux|package-termux|linux} ..." >&2
	exit 2
	;;
esac
