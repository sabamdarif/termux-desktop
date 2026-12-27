#!/bin/bash -e

GREEN='\033[0;32m'
RED='\033[0;31m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
NC='\033[0m'

WORKDIR="$(pwd)/mesa_freedreno_workdir"

MESA_GIT_URL="https://github.com/lfdevs/mesa-for-android-container.git"
# Separate prefix avoids overwriting distro Mesa files.
INSTALL_PREFIX="/opt/mesa-freedreno"

# cross: native arm-linux-gnueabihf build; qemu: Docker fallback (arm64 CI can't run arm32).
ARM32_BUILD_MODE="${MESA_FREEDRENO_ARM32_MODE:-cross}"
ARM32_CROSS_TRIPLE="arm-linux-gnueabihf"

# Shared across all build paths. llvmpipe is skipped so we don't pin libLLVM.
# shellcheck disable=SC2054
MESON_OPTIONS=(
	"--prefix=$INSTALL_PREFIX"
	--libdir=lib
	-Dplatforms=x11,wayland
	-Dgallium-drivers=freedreno,zink,virgl
	-Dgallium-va=disabled
	-Dgallium-mediafoundation=disabled
	-Dvulkan-drivers=freedreno
	-Dvulkan-layers=
	-Dfreedreno-kmds=kgsl
	-Degl=enabled
	-Dgles1=disabled
	-Dgles2=enabled
	-Dglx=dri
	-Dglvnd=disabled
	-Dllvm=disabled
	-Dintel-rt=disabled
	-Dmicrosoft-clc=disabled
	-Dvalgrind=disabled
	-Dbuild-tests=false
	-Dlibunwind=disabled
	-Dlmsensors=disabled
	-Dandroid-libbacktrace=disabled
	-Dbuildtype=release
	# Skip unused optional wraps (libarchive, libxml2).
	--wrap-mode=nofallback
)

log_info() {
	echo -e "${BLUE}[INFO]${NC} $1"
}

log_success() {
	echo -e "${GREEN}[SUCCESS]${NC} $1"
}

log_warning() {
	echo -e "${YELLOW}[WARNING]${NC} $1"
}

log_error() {
	echo -e "${RED}[ERROR]${NC} $1"
}

SCRIPT_DIR="$(dirname "$(realpath "$0")")"

if [ -z "${MESA_FREEDRENO_TAG}" ]; then
	log_error "MESA_FREEDRENO_TAG environment variable is required but not provided"
	log_error "Please set MESA_FREEDRENO_TAG before running this script"
	echo ""
	echo "Example usage:"
	echo "  MESA_FREEDRENO_TAG=mesa-26.3.0-devel-20260824 $0 aarch64"
	exit 1
fi

MESA_FREEDRENO_VERSION="${MESA_FREEDRENO_TAG#mesa-}"

case "$ARM32_BUILD_MODE" in
cross | qemu) ;;
*)
	log_error "Invalid MESA_FREEDRENO_ARM32_MODE: $ARM32_BUILD_MODE"
	log_error "Valid options: cross, qemu"
	exit 1
	;;
esac

BUILD_ARCHITECTURES=()

show_usage() {
	echo "Usage: MESA_FREEDRENO_TAG=mesa-x.x.x-devel-xxxxxxxx $0 [architecture]"
	echo ""
	echo "Arguments:"
	echo "  aarch64    Build only for ARM64 (64-bit) - native build"
	echo "  arm        Build only for ARM (32-bit) - cross compiled by default"
	echo "  <none>     Build for aarch64 only (default)"
	echo ""
	echo "Environment Variables:"
	echo "  MESA_FREEDRENO_TAG    Tag of lfdevs/mesa-for-android-container to build"
	echo "                     (REQUIRED - no default). Use a mesa-* tag, the"
	echo "                     turnip-* tags don't carry the KGSL gallium driver."
	echo "  MESA_FREEDRENO_ARM32_MODE"
	echo "                     cross (default) or qemu, only read by the arm"
	echo "                     build. cross need an ${ARM32_CROSS_TRIPLE}"
	echo "                     toolchain and the armhf dev packages:"
	echo "                       sudo dpkg --add-architecture armhf && sudo apt update"
	echo "                       sudo apt install crossbuild-essential-armhf \\"
	echo "                            pkgconf qemu-user-static"
	echo "                       sudo apt build-dep -a armhf mesa"
	echo "                     qemu only need docker with binfmt set up for arm."
	echo ""
	echo "Examples:"
	echo "  MESA_FREEDRENO_TAG=mesa-26.3.0-devel-20260824 $0 aarch64"
	echo "  MESA_FREEDRENO_TAG=mesa-26.3.0-devel-20260824 $0 arm"
	echo ""
	echo "Output:"
	echo "  mesa-freedreno-<version>-<arch>.zip, it carry both the native adreno"
	echo "  vulkan driver (Turnip) and the native adreno opengl driver"
	echo "  (Fryzek's KGSL) installed under ${INSTALL_PREFIX}"
	exit 1
}

parse_arguments() {
	log_info "Using tag: $MESA_FREEDRENO_TAG (version $MESA_FREEDRENO_VERSION)"

	if [ $# -eq 0 ]; then
		BUILD_ARCHITECTURES=(aarch64)
		log_info "No architecture specified - building for aarch64"
	elif [ $# -eq 1 ]; then
		case "$1" in
		aarch64)
			BUILD_ARCHITECTURES=(aarch64)
			log_info "Building for ARM64 (aarch64) - native build"
			;;
		arm)
			BUILD_ARCHITECTURES=(arm)
			if [ "$ARM32_BUILD_MODE" = "cross" ]; then
				log_info "Building for ARM32 - cross compiled with ${ARM32_CROSS_TRIPLE}"
			else
				log_info "Building for ARM32 - inside a QEMU emulated container"
			fi
			;;
		--help | -h)
			show_usage
			;;
		*)
			log_error "Invalid architecture: $1"
			log_error "Valid options: aarch64, arm"
			show_usage
			;;
		esac
	else
		log_error "Too many arguments"
		show_usage
	fi
}

prepare_mesa() {
	log_info "Preparing Mesa source..."

	cd "$WORKDIR"

	if [ -d mesa ]; then
		log_warning "Removing existing Mesa directory"
		rm -rf mesa
	fi

	log_info "Cloning $MESA_GIT_URL at $MESA_FREEDRENO_TAG..."
	git clone --depth 1 --branch "$MESA_FREEDRENO_TAG" "$MESA_GIT_URL" mesa

	cd mesa

	# Fall back to Mesa's wrap only when system wayland-protocols is too old.
	local wl_req
	wl_req="$(sed -n "s/.*dependency('wayland-protocols', *version *: *'>= *\([0-9.]*\)'.*/\1/p" meson.build | head -1)"
	if [ -n "$wl_req" ] && command -v pkg-config >/dev/null 2>&1 && ! pkg-config --atleast-version="$wl_req" wayland-protocols 2>/dev/null; then
		log_info "System wayland-protocols is older than $wl_req; using bundled wrap"
		MESON_OPTIONS+=(--force-fallback-for=wayland-protocols)
	fi

	log_success "Mesa source prepared ($(git describe --tags --always))"
}

build_for_architecture() {
	local arch="$1"

	if [ "$arch" = "arm" ]; then
		build_arm32
	else
		build_aarch64
	fi
}

build_aarch64() {
	log_info "Building the adreno drivers for aarch64 (native)..."

	cd "$WORKDIR/mesa"

	local build_dir="build-aarch64"

	if [ -d "$build_dir" ]; then
		log_info "Cleaning existing build directory..."
		rm -rf "$build_dir"
	fi

	log_info "Configuring Mesa with meson..."

	if [ -n "${CCACHE_DIR}" ]; then
		export CCACHE_DIR
		log_info "Using ccache directory: $CCACHE_DIR"
	fi

	CC="ccache gcc" CXX="ccache g++" meson setup "$build_dir" "${MESON_OPTIONS[@]}" || return 1

	log_info "Building Mesa..."
	ninja -C "$build_dir" -j "$(nproc)" || return 1

	log_success "Build completed for aarch64"
}

build_arm32() {
	if [ "$ARM32_BUILD_MODE" = "cross" ]; then
		build_arm32_cross
	else
		build_arm32_qemu
	fi
}

write_arm32_cross_file() {
	local cross_file="$1"
	local c_compiler cpp_compiler pkgconfig_bin exe_wrapper_line=""

	if command -v ccache >/dev/null 2>&1; then
		c_compiler="['ccache', '${ARM32_CROSS_TRIPLE}-gcc']"
		cpp_compiler="['ccache', '${ARM32_CROSS_TRIPLE}-g++']"
	else
		log_warning "ccache not found, the build won't be cached"
		c_compiler="'${ARM32_CROSS_TRIPLE}-gcc'"
		cpp_compiler="'${ARM32_CROSS_TRIPLE}-g++'"
	fi

	# Ubuntu Noble lacks pkg-config-<triple>; pkg_config_libdir below isolates armhf.
	if command -v "${ARM32_CROSS_TRIPLE}-pkg-config" >/dev/null 2>&1; then
		pkgconfig_bin="${ARM32_CROSS_TRIPLE}-pkg-config"
	else
		pkgconfig_bin="pkg-config"
		log_info "${ARM32_CROSS_TRIPLE}-pkg-config not found, using pkg-config with pkg_config_libdir pinned to the armhf dirs"
	fi

	# Allows Meson to run arm32 helper binaries if needed.
	if command -v qemu-arm-static >/dev/null 2>&1; then
		exe_wrapper_line="exe_wrapper = '$(command -v qemu-arm-static)'"
	elif command -v qemu-arm >/dev/null 2>&1; then
		exe_wrapper_line="exe_wrapper = '$(command -v qemu-arm)'"
	else
		log_warning "qemu-arm not found, meson will fail if it need to run an arm32 binary"
	fi

	cat >"$cross_file" <<-EOF
		[binaries]
		c = $c_compiler
		cpp = $cpp_compiler
		ar = '${ARM32_CROSS_TRIPLE}-ar'
		strip = '${ARM32_CROSS_TRIPLE}-strip'
		pkg-config = '$pkgconfig_bin'
		${exe_wrapper_line}

		[properties]
		# Prevent pkg-config from picking native 64-bit libs.
		pkg_config_libdir = ['/usr/lib/${ARM32_CROSS_TRIPLE}/pkgconfig', '/usr/share/pkgconfig']

		[host_machine]
		system = 'linux'
		kernel = 'linux'
		cpu_family = 'arm'
		cpu = 'armv7l'
		endian = 'little'
	EOF
}

build_arm32_cross() {
	log_info "Building the adreno drivers for ARM32 (cross compiled, nothing emulated)..."

	if ! command -v "${ARM32_CROSS_TRIPLE}-gcc" >/dev/null 2>&1; then
		log_error "${ARM32_CROSS_TRIPLE}-gcc not found"
		log_error "install it with: sudo apt install crossbuild-essential-armhf"
		log_error "or set MESA_FREEDRENO_ARM32_MODE=qemu to build inside a container instead"
		return 1
	fi

	cd "$WORKDIR/mesa"

	local build_dir="build-arm"

	if [ -d "$build_dir" ]; then
		log_info "Cleaning existing build directory..."
		rm -rf "$build_dir"
	fi

	if [ -n "${CCACHE_DIR}" ]; then
		export CCACHE_DIR
		log_info "Using ccache directory: $CCACHE_DIR"
	fi

	local cross_file="$WORKDIR/mesa-freedreno-arm32-cross.ini"
	write_arm32_cross_file "$cross_file"
	log_info "Meson cross file:"
	cat "$cross_file"

	log_info "Configuring Mesa with meson..."
	meson setup "$build_dir" --cross-file "$cross_file" "${MESON_OPTIONS[@]}" || return 1

	log_info "Building Mesa..."
	ninja -C "$build_dir" -j "$(nproc)" || return 1

	log_success "Build completed for ARM32"
}

build_arm32_qemu() {
	log_info "Building the adreno drivers for ARM32 using QEMU..."

	cd "$WORKDIR"

	# Setup ccache directory for ARM32
	local ccache_dir="$SCRIPT_DIR/../.ccache-arm32"
	mkdir -p "$ccache_dir"

	log_info "Creating ARM32 build container..."

	cat >Dockerfile.arm32 <<'EOF'
FROM arm32v7/ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

RUN sed -i 's/^Types: deb$/Types: deb deb-src/' /etc/apt/sources.list.d/ubuntu.sources && \
    apt-get update && \
    apt-get build-dep -y mesa && \
    apt-get install -y \
        git ccache \
        clang llvm \
        ninja-build patchelf unzip curl \
        python3-pip python3-mako python3-lxml python3-rnc2rng flex bison \
        zip cmake glslang-tools && \
    apt-get remove -y meson || true && \
    pip3 install --upgrade meson --break-system-packages && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /build
EOF

	log_info "Building Docker image for ARM32..."
	docker build -f Dockerfile.arm32 -t mesa-freedreno-arm32-builder:latest .

	log_info "Running ARM32 build in Docker container..."
	docker run --rm \
		--platform linux/arm/v7 \
		-v "$WORKDIR/mesa:/build/mesa" \
		-v "$ccache_dir:/root/.ccache" \
		-e CCACHE_DIR=/root/.ccache \
		mesa-freedreno-arm32-builder:latest \
		bash -c "
			set -e
			cd /build/mesa

			ccache --max-size=2G
			ccache --zero-stats

			CC='ccache gcc' CXX='ccache g++' meson setup build-arm ${MESON_OPTIONS[*]}

			ninja -C build-arm -j \$(nproc)

			DESTDIR=/build/mesa/install-arm meson install -C build-arm

			ccache --show-stats

			chmod -R 777 /build/mesa/install-arm
		"

	log_success "ARM32 build completed successfully"

	rm -f Dockerfile.arm32
}

verify_package() {
	local arch="$1"
	local prefix="${2}${INSTALL_PREFIX}"
	local icd="$prefix/share/vulkan/icd.d/freedreno_icd.$arch.json"
	local driver machine expected

	for driver in libvulkan_freedreno.so libGL.so.1 dri/zink_dri.so dri/kgsl_dri.so; do
		if [ ! -f "$prefix/lib/$driver" ]; then
			log_error "Missing $INSTALL_PREFIX/lib/$driver in the $arch package"
			return 1
		fi
	done

	python3 - "$icd" "$INSTALL_PREFIX/lib/libvulkan_freedreno.so" <<'PY' || return 1
import json
import sys

manifest, expected = sys.argv[1:]
with open(manifest) as f:
    path = json.load(f)["ICD"]["library_path"]
if path != expected:
    sys.exit(f"{manifest}: expected library_path {expected}, found {path}")
PY

	if ! command -v readelf >/dev/null 2>&1; then
		log_warning "readelf not found, skipping the architecture check"
		return 0
	fi

	local probe="$prefix/lib/libvulkan_freedreno.so"
	machine="$(readelf -h "$probe" | awk -F: '/Machine:/ {gsub(/^[ \t]+/, "", $2); print $2}')"
	case "$arch" in
	arm) expected="ARM" ;;
	*) expected="AArch64" ;;
	esac

	if [ "$machine" != "$expected" ]; then
		log_error "$(basename "$probe") is built for '$machine' but '$expected' was expected for $arch"
		return 1
	fi

	log_success "$(basename "$probe") is $machine, as expected for $arch"
}

package_architecture() {
	local arch="$1"

	log_info "Packaging the adreno drivers for $arch..."

	local package_dir="$WORKDIR/mesa_freedreno_package_${arch}"
	mkdir -p "$package_dir"
	rm -rf "${package_dir:?}"/*

	cd "$WORKDIR/mesa"

	# QEMU builds already ran meson install inside Docker.
	if [ "$arch" = "arm" ] && [ "$ARM32_BUILD_MODE" = "qemu" ]; then
		log_info "Copying ARM32 installation from the Docker build..."
		if [ -d "$WORKDIR/mesa/install-arm" ]; then
			cp -r "$WORKDIR/mesa/install-arm"/* "$package_dir/" || return 1
			log_success "Packaged Mesa installation for $arch"
		else
			log_error "ARM32 installation directory not found"
			return 1
		fi
	else
		local build_dir="build-aarch64"
		[ "$arch" = "arm" ] && build_dir="build-arm"
		log_info "Installing Mesa to temporary directory..."
		DESTDIR="$package_dir" meson install -C "$build_dir" || return 1
		log_success "Packaged Mesa installation for $arch"
	fi

	# Alias Meson's CPU-named ICD (e.g. armv7l) to freedreno_icd.<arch>.json
	# so enable-hw-acceleration finds it.
	local icd_dir="${package_dir}${INSTALL_PREFIX}/share/vulkan/icd.d"
	local expected_icd="${icd_dir}/freedreno_icd.${arch}.json"
	if [ ! -f "$expected_icd" ]; then
		local found_icd
		found_icd="$(find "$icd_dir" -name 'freedreno_icd.*.json' -print -quit)"
		if [ -n "$found_icd" ]; then
			cp "$found_icd" "$expected_icd" || return 1
			log_info "Added ICD alias $(basename "$expected_icd") from $(basename "$found_icd")"
		else
			log_error "No freedreno ICD found in $icd_dir"
			return 1
		fi
	fi

	verify_package "$arch" "$package_dir"
}

create_package() {
	local arch="$1"

	log_info "Creating zip package for $arch..."

	local package_name="mesa-freedreno-${MESA_FREEDRENO_VERSION}-${arch}"
	local package_dir="$WORKDIR/mesa_freedreno_package_${arch}"

	cd "$package_dir"

	# Drop stale files when rebuilding the same version.
	zip -r -FS "$WORKDIR/${package_name}.zip" . || return 1

	if [ -f "$WORKDIR/${package_name}.zip" ]; then
		log_success "Package created: $WORKDIR/${package_name}.zip"
		log_info "Package size: $(du -h "$WORKDIR/${package_name}.zip" | cut -f1)"
		log_info "Package contents:"
		unzip -l "$WORKDIR/${package_name}.zip" | head -20
		echo ""
	else
		log_error "Package creation failed for $arch"
		return 1
	fi
}

main() {
	parse_arguments "$@"

	log_info "Starting the adreno driver builder for architectures: ${BUILD_ARCHITECTURES[*]}"
	log_info "Source: $MESA_GIT_URL @ $MESA_FREEDRENO_TAG"
	log_info "Install prefix: $INSTALL_PREFIX"
	if [ "$ARM32_BUILD_MODE" = "cross" ]; then
		log_info "Build mode: native for aarch64, ${ARM32_CROSS_TRIPLE} cross compile for arm"
	else
		log_info "Build mode: native for aarch64, QEMU emulated container for arm"
	fi

	mkdir -p "$WORKDIR"
	cd "$WORKDIR"

	prepare_mesa

	local successful_builds=()
	local failed_builds=()

	for arch in "${BUILD_ARCHITECTURES[@]}"; do
		log_info "Processing architecture: $arch"

		if build_for_architecture "$arch"; then
			log_success "Successfully built for $arch"

			if package_architecture "$arch"; then
				if create_package "$arch"; then
					successful_builds+=("$arch")
					log_success "Successfully packaged $arch"
				else
					failed_builds+=("$arch")
					log_error "Failed to create package for $arch"
				fi
			else
				failed_builds+=("$arch")
				log_error "Failed to package $arch"
			fi
		else
			failed_builds+=("$arch")
			log_error "Failed to build for $arch"
		fi
		echo ""
	done

	log_info "Build Summary:"
	if [ ${#successful_builds[@]} -gt 0 ]; then
		log_success "Successfully built and packaged: ${successful_builds[*]}"
		for arch in "${successful_builds[@]}"; do
			local package_name="mesa-freedreno-${MESA_FREEDRENO_VERSION}-${arch}.zip"
			log_info "  → $WORKDIR/$package_name"
		done
	fi

	if [ ${#failed_builds[@]} -gt 0 ]; then
		log_error "Failed builds: ${failed_builds[*]}"
		exit 1
	fi

	log_success "All operations completed successfully!"
	log_info "Output directory: $WORKDIR"
}

main "$@"
