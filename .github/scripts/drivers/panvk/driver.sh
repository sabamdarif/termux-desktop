# shellcheck shell=bash
# PanVK-kbase driver descriptor (zenithblue-oss/panvk-kbase-android).

# shellcheck disable=SC2034
{
	DRIVER_UPSTREAM="zenithblue-oss/panvk-kbase-android"
	DRIVER_UPSTREAM_KIND="releases"
	DRIVER_BOOTSTRAP="26.3.1"
	DRIVER_DEFAULT_TAG="panvk-kbase-v26.3.1"
	DRIVER_TAG_REGEX='^panvk-kbase-v[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9]+([.-][a-zA-Z0-9]+)*)?$'
	DRIVER_STABLE_PROMOTE_REGEX='^panvk-kbase-v[0-9]+\.[0-9]+\.[0-9]+$'
	DRIVER_VERSION_STRIP_PREFIX="panvk-kbase-v"
	DRIVER_RELEASE_TAG_PREFIX=""
	DRIVER_PIN_VAR="PANVK_KBASE_VERSION"
	DRIVER_BUMP_SCOPE="panvk-kbase"
	DRIVER_TARGETS=(termux-aarch64 termux-arm linux-glibc-aarch64 linux-glibc-armhf)
	DRIVER_TERMUX_PACKAGE="zenithblue-vulkan-icd-panfrost"
	DRIVER_TERMUX_API_LEVEL=28
	DRIVER_TERMUX_EXCLUDE_SUBPROJECTS=false
	DRIVER_NEEDS_SOURCE_MESON=false
	DRIVER_NEEDS_HOST_TOOLS=true
	DRIVER_NEEDS_WAYLAND_PROTOCOLS=false
	DRIVER_LINUX_HOST_EXTRA_PKGS=()
	DRIVER_LINUX_SYSROOT_PKGS=(
		g++ libdrm-dev libdisplay-info-dev zlib1g-dev
		libx11-dev libx11-xcb-dev
		libxcb-dri2-0-dev libxcb-dri3-dev libxcb-present-dev libxcb-randr0-dev
		libxcb-shm0-dev libxcb-sync-dev libxcb-xfixes0-dev libxshmfence-dev
		libxrandr-dev
	)
}

function driver_normalize_tag() {
	printf '%s\n' "$1"
}

function driver_release_tag() {
	printf '%s\n' "$1"
}

function driver_tag_to_version() {
	printf '%s\n' "${1#panvk-kbase-v}"
}

function driver_pin_to_tag() {
	printf 'panvk-kbase-v%s\n' "$1"
}

function driver_pin_value() {
	driver_tag_to_version "$1"
}

function driver_can_promote() {
	local version
	version=$(driver_tag_to_version "$1")
	[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

function driver_release_title() {
	printf 'PanVK-kbase %s\n' "$(driver_tag_to_version "$1")"
}

function driver_release_notes() {
	local upstream_tag=$1
	printf 'Built from [%s](https://github.com/%s/releases/tag/%s). Linux guests require glibc 2.36 or newer. AArch64 and ARM32 builds are provided.\n' \
		"$upstream_tag" "$DRIVER_UPSTREAM" "$upstream_tag"
}

function driver_prepare_source() {
	local upstream_tag=$1 version
	version=$(driver_tag_to_version "$upstream_tag")

	git init -q upstream
	git -C upstream remote add origin "https://github.com/${DRIVER_UPSTREAM}.git"
	git -C upstream sparse-checkout set --no-cone '/scripts/' '/patches/' '/sources.lock' '/NOTICE.md' '/LICENSES/'
	git -C upstream fetch --filter=blob:none --depth=1 origin "refs/tags/$upstream_tag"
	git -C upstream checkout -q --detach FETCH_HEAD

	local mesa_commit mesa_repo patch_level patch_file build_commit mesa_build
	mesa_commit=$(jq -er '.mesaCommit | select(test("^[0-9a-f]{40}$"))' upstream/sources.lock)
	mesa_repo=$(jq -er '.mesaRepo | select(. == "https://gitlab.freedesktop.org/mesa/mesa.git")' upstream/sources.lock)
	checkout_ref mesa "$mesa_repo" "$mesa_commit"
	[[ $(git -C mesa rev-parse HEAD) == "$mesa_commit" ]]
	git -C mesa config user.name 'PanVK builder'
	git -C mesa config user.email 'github-actions[bot]@users.noreply.github.com'

	# Universal release builder, including JM v7 work.
	sh upstream/scripts/prepare-rc5-tree.sh --mesa "$PWD/mesa"
	patch_level=$(cat mesa/.panvk-patchlevel)
	[[ "$patch_level" =~ ^p[0-9]+$ ]]
	if [[ "$version" == 26.3.1 && "$patch_level" != p0175 ]]; then
		echo "Unexpected PanVK 26.3.1 patch level: $patch_level" >&2
		return 1
	fi
	patch_file=(upstream/patches/jm-v7-wip/"${patch_level#p}"-*.patch)
	[[ ${#patch_file[@]} == 1 && -f "${patch_file[0]}" ]]
	read -r _ build_commit _ <"${patch_file[0]}"
	[[ "$build_commit" =~ ^[a-f0-9]{40}$ ]]
	mesa_build=$(git -C mesa rev-parse 'HEAD^{tree}')

	mkdir -p provenance/licenses
	cp -R upstream/LICENSES/. provenance/licenses/
	cp upstream/NOTICE.md provenance/licenses/PanVK-NOTICE.md
	cp mesa/docs/license.rst provenance/licenses/Mesa-license.rst
	jq -n --arg tag "$upstream_tag" --arg upstream "$(git -C upstream rev-parse HEAD)" \
		--arg mesa "$mesa_commit" --arg tree "$mesa_build" --arg patch "$patch_level" \
		--arg identity "$build_commit" \
		--arg compatibility "https://github.com/termux/termux-packages/pull/33780/commits/59bb604b8f31652e818492762852ca198b437b7f" \
		'{upstream_tag: $tag, upstream_commit: $upstream, mesa_commit: $mesa,
		  mesa_patched_tree: $tree, patch_level: $patch, mesa_driver_identity: $identity,
		  compatibility_patches: $compatibility}' >provenance/SOURCE.json

	tar --exclude='mesa/.git' -czf mesa-source.tar.gz mesa
	tar -czf provenance.tar.gz provenance
}

function driver_prepare_termux_tree() {
	local driver_dir=$1 patch
	for patch in "$driver_dir"/termux/*.patch; do
		apply_compatibility_patch "$patch"
	done
}

function driver_prepare_linux_tree() {
	local driver_dir=$1
	# The printf corrections apply to both ARM ABIs and to either libc.
	apply_compatibility_patch "$driver_dir/termux/0003-fix-kbase-dmabuf-log-format.patch"
}

function driver_build_linux() {
	local target=$1 triple=$2 arch=$3
	local -a mesa_options=(
		--wrap-mode=nofallback
		-Dgallium-drivers= -Dvulkan-drivers=panfrost -Dpanfrost-kmds=kbase
		-Dexpat=disabled -Dxmlconfig=disabled
		-Dxlib-lease=disabled -Dlibunwind=disabled
	)

	build_host_tools "${mesa_options[@]}"

	echo "Cross-compiling the PanVK ICD for $arch ($triple)"
	meson setup linux-build mesa --cross-file linux.ini --buildtype=release --strip \
		"${mesa_options[@]}" \
		-Dglx=disabled -Degl=disabled -Dgbm=disabled -Dopengl=false \
		-Dgles1=disabled -Dgles2=disabled -Dzstd=disabled \
		-Dplatforms=x11 -Dmesa-clc=system -Dprecomp-compiler=system \
		-Dllvm=disabled -Dspirv-tools=disabled
	meson compile -C linux-build

	jq --arg target "$target" '. + {target: $target, debian_suite: "bookworm", glibc_min: "2.36"}' \
		provenance/SOURCE.json >provenance/linux.json
	mv provenance/linux.json provenance/SOURCE.json
}

function panvk_bundle_linux_libraries() {
	local target=$1 sysroot=$2 triple=$3
	local object soname library package_name copyright needed index resolved
	local -a queue=(package/lib/libvulkan_panfrost.so)
	local -A seen=()

	for ((index = 0; index < ${#queue[@]}; index++)); do
		object=${queue[index]}
		needed=$(patchelf --print-needed "$object")
		for soname in $needed; do
			case "$soname" in
			libc.so.6 | libm.so.6 | libdl.so.2 | libpthread.so.0 | librt.so.1 | libresolv.so.2 | libutil.so.1 | ld-linux-aarch64.so.1 | ld-linux-armhf.so.3)
				continue
				;;
			esac
			[[ "$soname" =~ ^[[:alnum:]_.+-]+\.so(\.[[:alnum:]_.+-]+)?$ ]]
			[[ ! -v 'seen[$soname]' ]] || continue
			seen["$soname"]=1

			library="$sysroot/usr/lib/$triple/$soname"
			[[ -f "$library" ]] || library="$sysroot/lib/$triple/$soname"
			resolved=$(realpath -e "$library")
			[[ "$resolved" == "$sysroot/"* ]]
			cp "$resolved" "package/lib/$soname"
			chmod u+w "package/lib/$soname"
			queue+=("package/lib/$soname")

			package_name=$(
				dpkg-query --admindir="$sysroot/var/lib/dpkg" -S \
					"/usr/lib/$triple/$soname" "/lib/$triple/$soname" "${resolved#"$sysroot"}" 2>/dev/null |
					awk -F ': ' 'NR == 1 { sub(/:.*/, "", $1); print $1 }'
			) || [[ -n "$package_name" ]]
			copyright="$sysroot/usr/share/doc/$package_name/copyright"
			[[ -n "$package_name" && -f "$copyright" ]]
			cp -L "$copyright" "package/licenses/$package_name"
		done
		# The dynamic linker expands $ORIGIN when loading the packaged library.
		# shellcheck disable=SC2016
		patchelf --set-rpath '$ORIGIN' "$object"
		verify_elf "$object" "$target"
		verify_version_ceiling "$object" GLIBC_ 2.36
	done

	jq --argjson libraries "$(printf '%s\n' "${!seen[@]}" | sort | jq -R . | jq -s .)" \
		'. + {bundled_sonames: $libraries}' package/SOURCE.json >package/source.tmp
	mv package/source.tmp package/SOURCE.json
}

function panvk_package_icd() {
	local release_tag=$1 target=$2 manifest=$3 driver=$4 sysroot=${5:-} triple=${6:-}
	target_elf_spec "$target"

	local icd_path=icd.json
	local driver_path=lib/libvulkan_panfrost.so
	local library_path=./lib/libvulkan_panfrost.so
	if [[ "$target" == termux-* ]]; then
		local termux_prefix=${TERMUX_PREFIX:-/data/data/com.termux/files/usr}
		[[ "$termux_prefix" == /* ]]
		local icd_cpu_arch
		icd_cpu_arch=$([[ "$ELF_BITS" == 64 ]] && echo aarch64 || echo armv7)
		icd_path="share/vulkan/icd.d/panfrost_icd.${icd_cpu_arch}.json"
		library_path="$termux_prefix/$driver_path"
	fi

	rm -rf package
	mkdir -p package/lib "package/$(dirname "$icd_path")"
	cp -R provenance/licenses package/
	cp provenance/SOURCE.json package/
	jq -e --arg bits "$ELF_BITS" --arg library_path "$library_path" '
		select(.ICD.api_version | test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))
		| .file_format_version = "1.0.1"
		| .ICD.library_path = $library_path
		| .ICD.library_arch = $bits
	' "$manifest" >"package/$icd_path"
	cp "$driver" "package/$driver_path"
	llvm-strip-21 --strip-unneeded "package/$driver_path"

	verify_elf "package/$driver_path" "$target"
	require_exported_symbol "package/$driver_path" vk_icdGetInstanceProcAddr
	require_exported_symbol "package/$driver_path" vk_icdNegotiateLoaderICDInterfaceVersion

	if [[ "$target" == termux-* ]]; then
		verify_libc_linkage "package/$driver_path" termux
	else
		verify_libc_linkage "package/$driver_path" linux
		panvk_bundle_linux_libraries "$target" "$sysroot" "$triple"
	fi

	finalize_zip package "dist/$release_tag-$target.zip" false
}

function driver_package_termux() {
	local release_tag=$1 target=$2 install_root=$3
	local icd=("$install_root"/share/vulkan/icd.d/panfrost_icd.*.json)
	[[ ${#icd[@]} == 1 && -f "${icd[0]}" ]]
	panvk_package_icd "$release_tag" "$target" "${icd[0]}" "$install_root/lib/libvulkan_panfrost.so"
}

function driver_package_linux() {
	local release_tag=$1 target=$2 sysroot=$3 triple=$4
	local icd=(linux-build/src/panfrost/vulkan/panfrost_icd.*.json)
	[[ ${#icd[@]} == 1 && -f "${icd[0]}" ]]
	panvk_package_icd "$release_tag" "$target" "${icd[0]}" \
		linux-build/src/panfrost/vulkan/libvulkan_panfrost.so "$sysroot" "$triple"
}
