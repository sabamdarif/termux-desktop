# shellcheck shell=bash
# Mesa Freedreno (Turnip + Fryzek's KGSL) driver descriptor (lfdevs/mesa-for-android-container).

# shellcheck disable=SC2034
{
	DRIVER_UPSTREAM="lfdevs/mesa-for-android-container"
	DRIVER_UPSTREAM_KIND="tags"
	DRIVER_BOOTSTRAP="26.3.0"
	DRIVER_DEFAULT_TAG="mesa-27.0.0-devel-20261129-r2"
	DRIVER_TAG_REGEX='^mesa-[0-9]+\.[0-9]+\.[0-9]+-devel-[0-9]{8}(-r[0-9]+)?$'
	DRIVER_VERSION_STRIP_PREFIX="mesa-"
	DRIVER_RELEASE_TAG_PREFIX="mesa-freedreno-"
	DRIVER_PIN_VAR="MESA_FREEDRENO_VERSION"
	DRIVER_BUMP_SCOPE="mesa-freedreno"
	DRIVER_TARGETS=(aarch64 arm)
	DRIVER_TERMUX_PACKAGE=""
	DRIVER_NEEDS_SOURCE_MESON=false
	DRIVER_NEEDS_HOST_TOOLS=false
	DRIVER_NEEDS_WAYLAND_PROTOCOLS=true
	DRIVER_LINUX_HOST_EXTRA_PKGS=(glslang-tools python3-lxml python3-rnc2rng)
	DRIVER_LINUX_SYSROOT_PKGS=(
		g++ libdrm-dev libdisplay-info-dev libexpat1-dev zlib1g-dev libzstd-dev libudev-dev
		libx11-dev libx11-xcb-dev libxcb1-dev
		libxcb-dri2-0-dev libxcb-dri3-dev libxcb-glx0-dev libxcb-present-dev
		libxcb-randr0-dev libxcb-shm0-dev libxcb-sync-dev libxcb-xfixes0-dev
		libxshmfence-dev libxxf86vm-dev libxext-dev libxfixes-dev libxdamage-dev
		libxrandr-dev x11proto-dev
		libwayland-dev libwayland-egl-backend-dev
	)
}

function driver_normalize_tag() {
	local tag=$1
	case "$tag" in
	mesa-freedreno-*)
		printf 'mesa-%s\n' "${tag#mesa-freedreno-}"
		;;
	turnip-*)
		echo "ERROR: turnip-* tags only carry Turnip without the KGSL gallium driver; use a mesa-* tag." >&2
		return 2
		;;
	*)
		printf '%s\n' "$tag"
		;;
	esac
}

function driver_release_tag() {
	printf 'mesa-freedreno-%s\n' "$(driver_tag_to_version "$1")"
}

function driver_tag_to_version() {
	printf '%s\n' "${1#mesa-}"
}

function driver_pin_to_tag() {
	printf 'mesa-%s\n' "$1"
}

function driver_pin_value() {
	driver_tag_to_version "$1"
}

function driver_release_title() {
	printf 'Mesa Freedreno %s\n' "$(driver_tag_to_version "$1")"
}

function driver_release_notes() {
	local upstream_tag=$1 version
	version=$(driver_tag_to_version "$upstream_tag")
	cat <<EOF
## Mesa Freedreno ${version} - Turnip + Fryzek's KGSL

Built from [$DRIVER_UPSTREAM](https://github.com/$DRIVER_UPSTREAM) at \`${upstream_tag}\`.

One build for the Linux container that carries both the native Adreno Vulkan driver (Turnip) and the native Adreno OpenGL driver (Fryzek's KGSL). It installs under \`/opt/mesa-freedreno\` so nothing the distro owns gets overwritten, and requires glibc 2.36 or newer (Debian 12 baseline).

Built for Android ARM64 (\`aarch64\`) and ARM32 (\`arm\`) Linux containers. Checksums are provided in \`SHA256SUMS\`.
EOF
}

function driver_prepare_source() {
	local upstream_tag=$1 release_tag=$2
	checkout_ref mesa "https://github.com/${DRIVER_UPSTREAM}.git" "refs/tags/$upstream_tag"

	local upstream_commit mesa_tree mesa_version
	upstream_commit=$(git -C mesa rev-parse HEAD)
	mesa_tree=$(git -C mesa rev-parse 'HEAD^{tree}')
	mesa_version=$(tr -d '[:space:]' <mesa/VERSION)
	[[ -n "$mesa_version" ]]

	mkdir -p provenance/licenses
	[[ -d mesa/licenses ]] && cp -R mesa/licenses/. provenance/licenses/
	[[ -f mesa/docs/license.rst ]] && cp mesa/docs/license.rst provenance/licenses/Mesa-license.rst

	jq -n --arg repo "$DRIVER_UPSTREAM" --arg tag "$upstream_tag" --arg release_tag "$release_tag" \
		--arg commit "$upstream_commit" --arg tree "$mesa_tree" --arg mesa_version "$mesa_version" \
		'{upstream_repo: $repo, upstream_tag: $tag, release_tag: $release_tag,
		  upstream_commit: $commit, mesa_tree: $tree, mesa_version: $mesa_version}' \
		>provenance/SOURCE.json

	tar --exclude='mesa/.git' -czf mesa-source.tar.gz mesa
	tar -czf provenance.tar.gz provenance
}

function driver_build_linux() {
	local target=$1 triple=$2 arch=$3
	local install_prefix=/opt/mesa-freedreno

	echo "Cross-compiling Mesa Freedreno (Turnip + KGSL) for $arch ($triple)"
	meson setup linux-build mesa --cross-file linux.ini \
		--prefix="$install_prefix" --libdir=lib \
		--buildtype=release --strip --wrap-mode=nofallback \
		-Dplatforms=x11,wayland \
		-Dgallium-drivers=freedreno,zink,virgl \
		-Dgallium-va=disabled \
		-Dgallium-mediafoundation=disabled \
		-Dvulkan-drivers=freedreno \
		-Dvulkan-layers= \
		-Dfreedreno-kmds=kgsl \
		-Degl=enabled \
		-Dgles1=disabled \
		-Dgles2=enabled \
		-Dglx=dri \
		-Dglvnd=disabled \
		-Dllvm=disabled \
		-Dintel-rt=disabled \
		-Dmicrosoft-clc=disabled \
		-Dvalgrind=disabled \
		-Dbuild-tests=false \
		-Dlibunwind=disabled \
		-Dlmsensors=disabled \
		-Dandroid-libbacktrace=disabled
	meson compile -C linux-build

	rm -rf package
	DESTDIR="$PWD/package" meson install -C linux-build --no-rebuild >/dev/null

	jq --arg target "$target" --arg wp "${WAYLAND_PROTOCOLS_VERSION:?}" \
		'. + {target: $target, debian_suite: "bookworm", glibc_min: "2.36", glibcxx_min: "3.4.30", wayland_protocols: $wp}' \
		provenance/SOURCE.json >provenance/linux.json
	mv provenance/linux.json provenance/SOURCE.json
}

function driver_package_linux() {
	local release_tag=$1 target=$2
	local install_prefix=/opt/mesa-freedreno
	local prefix="package${install_prefix}"

	# Alias Meson's CPU-named ICD (e.g. armv7) to freedreno_icd.<arch>.json
	# so enable-hw-acceleration finds it consistently.
	local icd_dir="$prefix/share/vulkan/icd.d"
	local expected_icd="$icd_dir/freedreno_icd.${target}.json"
	if [[ ! -f "$expected_icd" ]]; then
		local found_icd=("$icd_dir"/freedreno_icd.*.json)
		[[ ${#found_icd[@]} -ge 1 && -f "${found_icd[0]}" ]] || {
			echo "No freedreno ICD manifest found in $icd_dir" >&2
			return 1
		}
		cp "${found_icd[0]}" "$expected_icd"
	fi

	local driver_file
	for driver_file in libvulkan_freedreno.so libGL.so.1 dri/zink_dri.so dri/kgsl_dri.so; do
		[[ -f "$prefix/lib/$driver_file" ]] || {
			echo "Missing $install_prefix/lib/$driver_file in the $target package" >&2
			return 1
		}
	done

	jq -e --arg expected "$install_prefix/lib/libvulkan_freedreno.so" \
		'.ICD.library_path == $expected' "$expected_icd" >/dev/null || {
			echo "$expected_icd: unexpected ICD.library_path" >&2
			return 1
		}

	cp -R provenance/licenses "$prefix/"
	cp provenance/SOURCE.json "$prefix/"

	local object
	while IFS= read -r -d '' object; do
		verify_elf "$object" "$target"
		verify_no_forbidden_deps "$object" 'libc.so]' libLLVM
		verify_version_ceiling "$object" GLIBC_ 2.36
		verify_version_ceiling "$object" GLIBCXX_ 3.4.30
	done < <(find "$prefix/lib" -type f -name '*.so*' -print0)

	# libGLESv2 is a pure GLAPI dispatch stub that may omit libc.so.6 under
	# --as-needed; assert explicit glibc linkage on the core driver binaries.
	for driver_file in libvulkan_freedreno.so libGL.so.1 dri/zink_dri.so dri/kgsl_dri.so; do
		verify_libc_linkage "$prefix/lib/$driver_file" linux
	done

	require_exported_symbol "$prefix/lib/libvulkan_freedreno.so" vk_icdGetInstanceProcAddr
	require_exported_symbol "$prefix/lib/libvulkan_freedreno.so" vk_icdNegotiateLoaderICDInterfaceVersion

	finalize_zip package "dist/$release_tag-$target.zip" true
}
