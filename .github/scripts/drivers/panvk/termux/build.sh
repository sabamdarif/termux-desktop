# shellcheck shell=bash disable=SC2034
# Adapted from lfdevs's package recipe in termux/termux-packages#33780.
# The builder supplies Mesa with the tagged PanVK patch series already applied.

TERMUX_PKG_HOMEPAGE="https://github.com/zenithblue-oss/panvk-kbase-android"
TERMUX_PKG_DESCRIPTION="Standalone open Mesa PanVK Vulkan driver communicating directly with Android proprietary mali_kbase"
TERMUX_PKG_LICENSE="MIT"
TERMUX_PKG_LICENSE_FILE="docs/license.rst"
TERMUX_PKG_MAINTAINER="@termux"
TERMUX_PKG_API_LEVEL=28
TERMUX_PKG_VERSION="@DRIVER_VERSION@"
TERMUX_PKG_SRCURL="file:///home/builder/termux-packages/mesa-termux.tar.gz"
TERMUX_PKG_SHA256="@DRIVER_MESA_SHA256@"
export MESA_GIT_SHA1_OVERRIDE="@DRIVER_MESA_GIT_SHA1@"
TERMUX_PKG_AUTO_UPDATE=false
TERMUX_PKG_DEPENDS="libandroid-shmem, libc++, libdrm, libwayland, libx11, libxshmfence, vulkan-loader-generic, zlib"
TERMUX_PKG_BUILD_DEPENDS="libwayland-cross-scanner, libwayland-protocols, llvm, spirv-llvm-translator, spirv-tools, xorgproto"
TERMUX_PKG_EXCLUDED_ARCHES="i686, x86_64"

TERMUX_PKG_EXTRA_CONFIGURE_ARGS="
-Dplatforms=wayland,x11
-Dgallium-drivers=
-Dvulkan-drivers=panfrost
-Dpanfrost-kmds=kbase
-Dexpat=disabled
-Dxmlconfig=disabled
-Dxlib-lease=disabled
-Degl=disabled
-Dgles1=disabled
-Dgles2=disabled
-Dopengl=false
-Dglx=disabled
-Dgbm=disabled
-Dlibunwind=disabled
-Dzstd=disabled
"

TERMUX_PKG_HOSTBUILD=true
TERMUX_PKG_EXTRA_CONFIGURE_ARGS+="
-Dmesa-clc=system
-Dprecomp-compiler=system
-Dllvm=disabled
-Dspirv-tools=disabled
"

# Host compiler settings are scoped to this hook's subshell.
# shellcheck disable=SC2030
termux_step_host_build() (
	# PanVK's internal shaders need native code generators from this Mesa revision.
	local host_deps="$TERMUX_PKG_HOSTBUILD_DIR/ubuntu_packages"
	local host_lib
	host_lib="$host_deps/usr/lib/$(gcc -dumpmachine)"
	local llvm="$TERMUX_HOST_LLVM_MAJOR_VERSION"
	local tool

	TERMUX_PKG_TMPDIR="$TERMUX_PKG_CACHEDIR" termux_download_ubuntu_packages \
		"libllvmspirvlib-$llvm-dev" "libllvmspirvlib$llvm.1" \
		"libclang-$llvm-dev" "libclang-cpp$llvm-dev" libdrm-dev libdrm2 spirv-tools-dev spirv-tools-headers

	mkdir -p bin
	cat >bin/llvm-config <<-EOF
		#!/bin/sh
		case "\$1" in
			--libdir) printf '%s\n' '$host_deps/usr/lib/llvm-$llvm/lib' ;;
			*) exec /usr/bin/llvm-config-$llvm "\$@" ;;
		esac
	EOF
	chmod +x bin/llvm-config
	# Keep the image's LLVM libraries visible to llvm-config and the linker.
	local lib
	for lib in "$TERMUX_HOST_LLVM_BASE_DIR"/lib/*; do
		[[ -e "$host_deps/usr/lib/llvm-$llvm/lib/${lib##*/}" ]] ||
			ln -s "$lib" "$host_deps/usr/lib/llvm-$llvm/lib/"
	done

	unset AR CC CPPFLAGS CFLAGS CXX CXXFLAGS LD LDFLAGS PKG_CONFIG PKG_CONFIG_LIBDIR PKG_CONFIG_SYSROOT_DIR STRIP
	AR='' CC='' CPPFLAGS='' CFLAGS='' CXX='' CXXFLAGS='' LD='' LDFLAGS='' PKG_CONFIG='' STRIP='' termux_setup_meson
	export PATH="$TERMUX_PKG_HOSTBUILD_DIR/bin:$PATH"
	export PKG_CONFIG_PATH="$host_lib/pkgconfig:$host_deps/usr/share/pkgconfig"
	export PKG_CONFIG_SYSROOT_DIR="$host_deps"
	export CPPFLAGS="-I$host_deps/usr/include -I$host_deps/usr/lib/llvm-$llvm/include"
	export LDFLAGS="-L$host_lib -Wl,-rpath,$host_lib"

	$TERMUX_MESON setup build "$TERMUX_PKG_SRCDIR" \
		--buildtype=release \
		-Dgallium-drivers= \
		-Dvulkan-drivers=panfrost \
		-Dpanfrost-kmds=kbase \
		-Dplatforms= \
		-Dglx=disabled \
		-Degl=disabled \
		-Dgbm=disabled \
		-Dopengl=false \
		-Dgles1=disabled \
		-Dgles2=disabled \
		-Dmesa-clc=enabled \
		-Dprecomp-compiler=enabled \
		-Dllvm=enabled \
		-Dzstd=disabled
	$TERMUX_MESON compile -C build -j "$TERMUX_PKG_MAKE_PROCESSES" mesa_clc vtn_bindgen2 panfrost_compile
	for tool in src/compiler/clc/mesa_clc src/compiler/spirv/vtn_bindgen2 src/panfrost/clc/panfrost_compile; do
		ln -s "../build/$tool" "bin/${tool##*/}"
	done
)

# The Termux framework calls this hook with the target compiler environment.
# shellcheck disable=SC2031
termux_step_pre_configure() {
	termux_setup_wayland_cross_pkg_config_wrapper
	export PATH="$TERMUX_PKG_HOSTBUILD_DIR/bin:$PATH"
	LDFLAGS+=" -landroid-shmem"
}
