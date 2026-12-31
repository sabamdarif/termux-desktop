# shellcheck shell=bash
# Shared build utilities for all driver pipelines under .github/scripts/drivers/.

function setup_meson_venv() {
	local venv="${RUNNER_TEMP:?}/driver-venv"
	if [[ ! -x "$venv/bin/meson" ]]; then
		python3 -m venv --system-site-packages "$venv"
		"$venv/bin/pip" install --upgrade meson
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
			mmdebstrap debian-archive-keyring qemu-user
			clang-21 lld-21
			bison flex ninja-build pkgconf
			python3-venv python3-mako python3-ply python3-yaml python3-packaging
		)
		if [[ "${DRIVER_NEEDS_WAYLAND_PROTOCOLS:-false}" == true ]]; then
			packages+=(libwayland-bin)
		fi
		if [[ "${DRIVER_NEEDS_HOST_TOOLS:-false}" == true ]]; then
			packages+=(
				llvm-21-dev libclang-21-dev libclang-cpp21-dev libclc-21
				libllvmspirvlib-21-dev spirv-tools-dev spirv-headers
				libdrm-dev zlib1g-dev
			)
		fi
		if ((${#DRIVER_LINUX_HOST_EXTRA_PKGS[@]} > 0)); then
			packages+=("${DRIVER_LINUX_HOST_EXTRA_PKGS[@]}")
		fi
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

function checkout_ref() {
	local directory=$1 remote=$2 ref=$3
	shift 3
	git init -q "$directory"
	git -C "$directory" remote add origin "$remote"
	git -C "$directory" fetch --depth=1 "$@" origin "$ref"
	git -C "$directory" checkout -q --detach FETCH_HEAD
}

function unpack_source() {
	tar -xzf mesa-source.tar.gz
	tar -xzf provenance.tar.gz
	local override
	override=$(jq -r '.mesa_driver_identity // .upstream_commit // empty' provenance/SOURCE.json)
	if [[ -n "$override" ]]; then
		export MESA_GIT_SHA1_OVERRIDE="$override"
	fi
}

function apply_compatibility_patch() {
	local patch="$1" report
	if ! report=$(git -C mesa apply --check --verbose "$patch" 2>&1) ||
		grep -qiE 'offset|fuzz' <<<"$report"; then
		printf 'Compatibility patch did not apply cleanly: %s\n%s\n' "$patch" "$report" >&2
		return 1
	fi
	git -C mesa apply "$patch"
}

function linux_target_spec() {
	local target=$1
	# Populated for callers in build.sh.
	# shellcheck disable=SC2034
	case "$target" in
	linux-glibc-aarch64 | aarch64)
		LINUX_TRIPLE=aarch64-linux-gnu
		LINUX_CPU=aarch64
		LINUX_DEBIAN_ARCH=arm64
		LINUX_COMPILE_ARGS="[]"
		;;
	linux-glibc-armhf | arm)
		LINUX_TRIPLE=arm-linux-gnueabihf
		LINUX_CPU=arm
		LINUX_DEBIAN_ARCH=armhf
		LINUX_COMPILE_ARGS="['-march=armv7-a', '-mfpu=neon', '-mfloat-abi=hard', '-D_FILE_OFFSET_BITS=64']"
		;;
	*)
		echo "Unsupported Linux target: $target" >&2
		return 2
		;;
	esac
}

function setup_debian_sysroot() {
	local arch=$1 triple=$2 sysroot=$3
	shift 3
	local -a packages=("$@")

	# Debian Bookworm keeps the target compiler runtime, headers, and shared
	# libraries within the glibc 2.36 baseline.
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
}

function install_wayland_protocols() {
	local sysroot=$1
	local wp_url="" wp_tar="" wp_sha="" wp_dir=""
	local wrap="mesa/subprojects/wayland-protocols.wrap"

	# Prefer the upstream Mesa tree's wayland-protocols wrap when present;
	# otherwise fetch the latest upstream release and its published sha256sum.
	if [[ -f "$wrap" ]]; then
		wp_url=$(sed -n 's/^source_url[[:space:]]*=[[:space:]]*//p' "$wrap" | head -n 1)
		wp_tar=$(sed -n 's/^source_filename[[:space:]]*=[[:space:]]*//p' "$wrap" | head -n 1)
		wp_sha=$(sed -n 's/^source_hash[[:space:]]*=[[:space:]]*//p' "$wrap" | head -n 1)
		wp_dir=$(sed -n 's/^directory[[:space:]]*=[[:space:]]*//p' "$wrap" | head -n 1)
	fi

	if [[ -z "$wp_url" || -z "$wp_tar" || -z "$wp_sha" || -z "$wp_dir" ]]; then
		local wp_ver
		wp_ver=$(curl -fsSL --retry 3 --retry-delay 2 \
			"https://gitlab.freedesktop.org/api/v4/projects/wayland%2Fwayland-protocols/releases?per_page=1" |
			jq -er '.[0].tag_name | select(test("^[0-9]+\\.[0-9]+(\\.[0-9]+)?$"))')
		wp_dir="wayland-protocols-${wp_ver}"
		wp_tar="${wp_dir}.tar.xz"
		local wp_base="https://gitlab.freedesktop.org/wayland/wayland-protocols/-/releases/${wp_ver}/downloads"
		wp_url="${wp_base}/${wp_tar}"
		wp_sha=$(curl -fsSL --retry 3 --retry-delay 2 "${wp_base}/${wp_tar}.sha256sum" | awk '{print $1}')
		[[ "$wp_sha" =~ ^[[:xdigit:]]{64}$ ]] || {
			echo "Invalid sha256sum for ${wp_tar}: ${wp_sha}" >&2
			return 1
		}
	fi

	local meson_bin
	meson_bin=$(command -v meson)
	curl -fsSL --retry 3 --retry-delay 2 -o "$wp_tar" "$wp_url"
	printf '%s  %s\n' "$wp_sha" "$wp_tar" | sha256sum --check --status
	rm -rf "$wp_dir" wp-build
	tar -xf "$wp_tar"
	"$meson_bin" setup wp-build "$wp_dir" --prefix=/usr -Dtests=false
	"$meson_bin" compile -C wp-build
	sudo DESTDIR="$sysroot" "$meson_bin" install -C wp-build --no-rebuild
	WAYLAND_PROTOCOLS_VERSION="${wp_dir#wayland-protocols-}"
	export WAYLAND_PROTOCOLS_VERSION
}

function write_linux_cross_file() {
	local triple=$1 cpu=$2 sysroot=$3 compile_args=$4
	local target_args="['--target=$triple', '--sysroot=$sysroot', '--gcc-toolchain=$sysroot/usr']"
	local wl_scanner_line=""
	if [[ -x /usr/bin/wayland-scanner ]]; then
		wl_scanner_line="wayland-scanner = '/usr/bin/wayland-scanner'"
	fi

	cat >linux.ini <<MESON
[binaries]
c = ['clang-21'] + $target_args
cpp = ['clang++-21'] + $target_args
ar = 'llvm-ar-21'
strip = 'llvm-strip-21'
pkg-config = 'pkg-config'
${wl_scanner_line}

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
}

function build_host_tools() {
	local -a extra_args=("$@")
	printf "[binaries]\nllvm-config = 'llvm-config-21'\n" >host.ini
	echo "Building native Mesa shader precomp tools for $(uname -m)"
	meson setup host-build mesa --native-file host.ini \
		--buildtype=release \
		-Dplatforms= -Dmesa-clc=enabled -Dprecomp-compiler=enabled \
		-Dllvm=enabled -Dspirv-tools=enabled \
		-Dopengl=false -Dgles1=disabled -Dgles2=disabled \
		-Degl=disabled -Dglx=disabled -Dgbm=disabled \
		-Dtools= -Dvideo-codecs= -Dzstd=disabled \
		"${extra_args[@]}"
	meson compile -C host-build mesa_clc vtn_bindgen2 panfrost_compile
	export PATH="$PWD/host-build/src/compiler/clc:$PWD/host-build/src/compiler/spirv:$PWD/host-build/src/panfrost/clc:$PATH"
}

function prepare_termux_package() {
	local driver_dir=$1 upstream_tag=$2 target=$3 termux_packages_dir=$4
	local arch=${target#termux-}
	[[ "$arch" == aarch64 || "$arch" == arm ]]
	[[ -n "${DRIVER_TERMUX_PACKAGE:-}" ]] || {
		echo "Driver does not define DRIVER_TERMUX_PACKAGE" >&2
		return 2
	}
	termux_packages_dir=$(realpath "$termux_packages_dir")
	unpack_source

	if declare -F driver_prepare_termux_tree >/dev/null; then
		driver_prepare_termux_tree "$driver_dir"
	fi

	local -a tar_args=()
	if [[ "${DRIVER_TERMUX_EXCLUDE_SUBPROJECTS:-false}" == true ]]; then
		tar_args+=(--exclude='mesa/subprojects')
	fi
	tar "${tar_args[@]}" -czf mesa-termux.tar.gz mesa

	local recipe="$termux_packages_dir/packages/$DRIVER_TERMUX_PACKAGE/build.sh"
	local version package_version checksum
	version=$(driver_tag_to_version "$upstream_tag")
	package_version=$(printf '%s' "$version" | tr '-' '~')
	checksum=$(sha256sum mesa-termux.tar.gz | cut -d' ' -f1)

	mkdir -p "$termux_packages_dir/packages/$DRIVER_TERMUX_PACKAGE"
	cp "$driver_dir/termux/build.sh" "$recipe"
	cp mesa-termux.tar.gz "$termux_packages_dir/"
	sed -i \
		-e "s/@DRIVER_VERSION@/$package_version/g" \
		-e "s/@DRIVER_MESA_SHA256@/$checksum/g" \
		-e "s/@DRIVER_MESA_GIT_SHA1@/${MESA_GIT_SHA1_OVERRIDE:-}/g" "$recipe"
}

function package_termux_deb() {
	local release_tag=$1 target=$2 termux_packages_dir=$3
	local arch=${target#termux-}
	[[ "$arch" == aarch64 || "$arch" == arm ]]
	termux_packages_dir=$(realpath "$termux_packages_dir")

	local deb=("$termux_packages_dir/output/${DRIVER_TERMUX_PACKAGE}_"*_"${arch}".deb)
	[[ ${#deb[@]} == 1 && -f "${deb[0]}" ]] || {
		echo "Expected one ${DRIVER_TERMUX_PACKAGE}_*_${arch}.deb in $termux_packages_dir/output" >&2
		return 1
	}
	rm -rf native
	dpkg-deb -x "${deb[0]}" native
	jq --arg commit "$(git -C "$termux_packages_dir" rev-parse HEAD)" \
		--arg target "$target" \
		--argjson api "${DRIVER_TERMUX_API_LEVEL:?}" \
		'. + {target: $target, termux_packages_commit: $commit, android_min_api: $api}' \
		provenance/SOURCE.json >provenance/native.json
	mv provenance/native.json provenance/SOURCE.json

	driver_package_termux "$release_tag" "$target" native/data/data/com.termux/files/usr
}
