# shellcheck shell=bash
# Panfrost-kbase driver descriptor (anZxKr/mali-panfrost).

# shellcheck disable=SC2034
{
	DRIVER_UPSTREAM="anZxKr/mali-panfrost"
	DRIVER_UPSTREAM_KIND="releases"
	DRIVER_BOOTSTRAP="1.4.0"
	DRIVER_DEFAULT_TAG="v1.4.0-kbase-egl"
	DRIVER_TAG_REGEX='^v[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9]+([.-][a-zA-Z0-9]+)*)?$'
	DRIVER_STABLE_PROMOTE_REGEX="$DRIVER_TAG_REGEX"
	DRIVER_VERSION_STRIP_PREFIX="v"
	DRIVER_RELEASE_TAG_PREFIX="panfrost-kbase-"
	DRIVER_PIN_VAR="PANFROST_KBASE_VERSION"
	DRIVER_BUMP_SCOPE="panfrost-kbase"
	DRIVER_TARGETS=(termux-aarch64 termux-arm linux-glibc-aarch64 linux-glibc-armhf)
	DRIVER_TERMUX_PACKAGE="panfrost-kbase"
	DRIVER_TERMUX_API_LEVEL=29
	DRIVER_TERMUX_EXCLUDE_SUBPROJECTS=true
	DRIVER_NEEDS_SOURCE_MESON=true
	DRIVER_NEEDS_HOST_TOOLS=true
	DRIVER_NEEDS_WAYLAND_PROTOCOLS=true
	DRIVER_LINUX_HOST_EXTRA_PKGS=()
	DRIVER_LINUX_SYSROOT_PKGS=(
		g++ libglvnd-dev
		libx11-dev libx11-xcb-dev libxcb1-dev
		libxcb-dri2-0-dev libxcb-dri3-dev libxcb-glx0-dev libxcb-present-dev
		libxcb-randr0-dev libxcb-shm0-dev libxcb-sync-dev libxcb-xfixes0-dev
		libxshmfence-dev libxxf86vm-dev libxext-dev libxfixes-dev libxdamage-dev
		libxrandr-dev x11proto-dev
		libwayland-dev libwayland-egl-backend-dev
	)
}

function driver_normalize_tag() {
	printf '%s\n' "${1#panfrost-kbase-}"
}

function driver_release_tag() {
	printf 'panfrost-kbase-%s\n' "$1"
}

function driver_tag_to_version() {
	printf '%s\n' "${1#v}"
}

function driver_pin_to_tag() {
	printf '%s\n' "$1"
}

function driver_pin_value() {
	printf '%s\n' "$1"
}

function driver_release_title() {
	printf 'Panfrost-kbase %s\n' "$(driver_tag_to_version "$1")"
}

function driver_release_notes() {
	local upstream_tag=$1
	cat <<EOF
Built from [$upstream_tag](https://github.com/$DRIVER_UPSTREAM/releases/tag/$upstream_tag).

Native Mesa Panfrost OpenGL/EGL/GLX/GBM driver communicating directly with Android's \`mali_kbase\` (\`/dev/mali0\`) for Arm Mali Bifrost GPUs.

- **Termux native** (\`termux-aarch64\`, \`termux-arm\`): Android API 29+, X11 + Wayland EGL, GLX DRI3, and Surfaceless via GLVND (built with \`termux-packages\`).
- **Linux containers** (\`linux-glibc-aarch64\`, \`linux-glibc-armhf\`): X11 + Wayland EGL, GLX DRI3, GBM, and Surfaceless. Requires glibc 2.36 or newer (Debian 12 baseline).

### Quick container environment (when extracted under \`/opt/panfrost-kbase\`)

\`\`\`bash
export MESA_KBASE_NODE=/dev/mali0
export GALLIUM_DRIVER=panfrost
export LIBGL_DRIVERS_PATH=/opt/panfrost-kbase/lib/dri
export __EGL_VENDOR_LIBRARY_FILENAMES=/opt/panfrost-kbase/share/glvnd/egl_vendor.d/50_mesa.json
export GBM_BACKENDS_PATH=/opt/panfrost-kbase/lib/gbm
export LD_LIBRARY_PATH=/opt/panfrost-kbase/lib\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}
\`\`\`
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

	# Pre-fetch and unpack static wrap dependencies once so Linux target builds
	# use identical verified archives offline.
	meson subprojects download --sourcedir mesa expat libdrm zlib

	mkdir -p provenance/licenses
	[[ -d mesa/LICENSES ]] && cp -R mesa/LICENSES/. provenance/licenses/
	[[ -f mesa/LICENSE ]] && cp mesa/LICENSE provenance/licenses/Panfrost-LICENSE.txt
	[[ -f mesa/THIRD_PARTY_NOTICES.md ]] && cp mesa/THIRD_PARTY_NOTICES.md provenance/licenses/THIRD_PARTY_NOTICES.md
	[[ -f mesa/android/NOTICE.txt ]] && cp mesa/android/NOTICE.txt provenance/licenses/NOTICE.txt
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
	build_host_tools \
		--wrap-mode=nodownload \
		-Dgallium-drivers=panfrost -Dvulkan-drivers= \
		-Dallow-fallback-for=libdrm --force-fallback-for=libdrm,expat,zlib \
		-Dlibdrm:default_library=static -Dexpat:default_library=static -Dzlib:default_library=static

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

	rm -rf stage
	DESTDIR="$PWD/stage" meson install -C linux-build --no-rebuild >/dev/null

	jq --arg target "$target" --arg wp "${WAYLAND_PROTOCOLS_VERSION:?}" \
		'. + {target: $target, debian_suite: "bookworm", glibc_min: "2.36", glibcxx_min: "3.4.30", wayland_protocols: $wp}' \
		provenance/SOURCE.json >provenance/linux.json
	mv provenance/linux.json provenance/SOURCE.json
}

function panfrost_package_common() {
	local release_tag=$1 target=$2 install_root=$3
	local src_lib="$install_root/lib"
	local gallium_matches=("$src_lib"/libgallium-*.so)
	if [[ ${#gallium_matches[@]} != 1 || ! -f "${gallium_matches[0]}" ]]; then
		echo "Expected exactly one libgallium-*.so in $src_lib, found ${#gallium_matches[@]}" >&2
		return 1
	fi
	local gallium_so
	gallium_so=$(basename "${gallium_matches[0]}")

	rm -rf package
	mkdir -p package/lib package/share/glvnd/egl_vendor.d
	cp -R provenance/licenses package/
	cp provenance/SOURCE.json package/

	jq -n '{
		file_format_version: "1.0.0",
		ICD: {
			library_path: "libEGL_mesa.so.0"
		}
	}' >package/share/glvnd/egl_vendor.d/50_mesa.json

	local -a real_objects=()
	local lib object

	if [[ "$target" == termux-* ]]; then
		local tprefix=/data/data/com.termux/files/usr
		for lib in libEGL_mesa.so libGLX_mesa.so "$gallium_so"; do
			[[ -f "$src_lib/$lib" ]] || {
				echo "Missing $src_lib/$lib" >&2
				return 1
			}
			cp -L "$src_lib/$lib" "package/lib/$lib"
			chmod 0755 "package/lib/$lib"
			llvm-strip-21 --strip-unneeded "package/lib/$lib"
			# shellcheck disable=SC2016
			patchelf --set-rpath "\$ORIGIN:$tprefix/lib" "package/lib/$lib"
			real_objects+=("package/lib/$lib")
		done

		ln -sfn libEGL_mesa.so package/lib/libEGL_mesa.so.0
		ln -sfn libGLX_mesa.so package/lib/libGLX_mesa.so.0

		if [[ -f "$src_lib/dri/libdril_dri.so" ]]; then
			mkdir -p package/lib/dri
			cp -L "$src_lib/dri/libdril_dri.so" package/lib/dri/libdril_dri.so
			chmod 0755 package/lib/dri/libdril_dri.so
			llvm-strip-21 --strip-unneeded package/lib/dri/libdril_dri.so
			# shellcheck disable=SC2016
			patchelf --set-rpath "\$ORIGIN/..:$tprefix/lib" package/lib/dri/libdril_dri.so
			ln -sfn libdril_dri.so package/lib/dri/panfrost_dri.so
			real_objects+=(package/lib/dri/libdril_dri.so)
		fi

		require_exported_symbol package/lib/libEGL_mesa.so __egl_Main
		require_exported_symbol package/lib/libGLX_mesa.so __glx_Main

		for object in "${real_objects[@]}"; do
			verify_elf "$object" "$target"
			verify_libc_linkage "$object" termux
			verify_no_forbidden_deps "$object" libLLVM
		done
	else
		for lib in libEGL_mesa.so.0.0.0 libGLX_mesa.so.0.0.0 libgbm.so.1.0.0 "$gallium_so"; do
			[[ -f "$src_lib/$lib" ]] || {
				echo "Missing $src_lib/$lib" >&2
				return 1
			}
			cp -L "$src_lib/$lib" "package/lib/$lib"
			chmod 0755 "package/lib/$lib"
			llvm-strip-21 --strip-unneeded "package/lib/$lib"
			# shellcheck disable=SC2016
			patchelf --set-rpath '$ORIGIN' "package/lib/$lib"
			real_objects+=("package/lib/$lib")
		done

		ln -sfn libEGL_mesa.so.0.0.0 package/lib/libEGL_mesa.so.0
		ln -sfn libEGL_mesa.so.0 package/lib/libEGL_mesa.so
		ln -sfn libGLX_mesa.so.0.0.0 package/lib/libGLX_mesa.so.0
		ln -sfn libGLX_mesa.so.0 package/lib/libGLX_mesa.so
		ln -sfn libgbm.so.1.0.0 package/lib/libgbm.so.1
		ln -sfn libgbm.so.1 package/lib/libgbm.so

		[[ -f "$src_lib/gbm/dri_gbm.so" ]] || {
			echo "Missing $src_lib/gbm/dri_gbm.so" >&2
			return 1
		}
		mkdir -p package/lib/gbm
		cp -L "$src_lib/gbm/dri_gbm.so" package/lib/gbm/dri_gbm.so
		chmod 0755 package/lib/gbm/dri_gbm.so
		llvm-strip-21 --strip-unneeded package/lib/gbm/dri_gbm.so
		# shellcheck disable=SC2016
		patchelf --set-rpath '$ORIGIN/..' package/lib/gbm/dri_gbm.so
		real_objects+=(package/lib/gbm/dri_gbm.so)

		[[ -f "$src_lib/dri/libdril_dri.so" ]] || {
			echo "Missing $src_lib/dri/libdril_dri.so" >&2
			return 1
		}
		mkdir -p package/lib/dri
		cp -L "$src_lib/dri/libdril_dri.so" package/lib/dri/libdril_dri.so
		chmod 0755 package/lib/dri/libdril_dri.so
		llvm-strip-21 --strip-unneeded package/lib/dri/libdril_dri.so
		# shellcheck disable=SC2016
		patchelf --set-rpath '$ORIGIN/..' package/lib/dri/libdril_dri.so
		ln -sfn libdril_dri.so package/lib/dri/panfrost_dri.so
		ln -sfn libdril_dri.so package/lib/dri/panthor_dri.so
		real_objects+=(package/lib/dri/libdril_dri.so)

		require_exported_symbol package/lib/libEGL_mesa.so.0.0.0 __egl_Main
		require_exported_symbol package/lib/libGLX_mesa.so.0.0.0 __glx_Main
		require_exported_symbol package/lib/libgbm.so.1.0.0 gbm_create_device

		for object in "${real_objects[@]}"; do
			verify_elf "$object" "$target"
			verify_libc_linkage "$object" linux
			verify_no_forbidden_deps "$object" libdrm.so libexpat.so libz.so libLLVM
			verify_version_ceiling "$object" GLIBC_ 2.36
			verify_version_ceiling "$object" GLIBCXX_ 3.4.30
		done
	fi

	finalize_zip package "dist/$release_tag-$target.zip" true
}

function driver_package_termux() {
	panfrost_package_common "$1" "$2" "$3"
}

function driver_package_linux() {
	panfrost_package_common "$1" "$2" stage/opt/panfrost-kbase
}
