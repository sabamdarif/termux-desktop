#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
mode=$1

function install_ci_dependencies() {
	local abi="$1"
	local -a packages=(llvm-21 patchelf zip unzip)
	if [[ "$abi" == linux ]]; then
		packages+=(
			mmdebstrap debian-archive-keyring qemu-user
			clang-21 lld-21 llvm-21-dev libclang-21-dev libclang-cpp21-dev libclc-21
			libllvmspirvlib-21-dev spirv-tools-dev spirv-headers libdrm-dev zlib1g-dev
			bison flex ninja-build pkgconf python3-venv python3-mako python3-ply python3-yaml
		)
	fi
	sudo apt-get update
	sudo apt-get install -y "${packages[@]}"
	if [[ "$abi" == linux ]]; then
		local venv="${RUNNER_TEMP:?}/panvk-venv"
		python3 -m venv --system-site-packages "$venv"
		"$venv/bin/pip" install 'meson==1.10.1'
		echo "$venv/bin" >>"${GITHUB_PATH:?}"
	fi
}

if [[ "$mode" == install-ci-dependencies ]]; then
	install_ci_dependencies "$2"
	exit
fi

tag=$2
work=$(realpath -m "$3")
target=${4:-}
version=${tag#panvk-kbase-v}
[[ "$tag" =~ ^panvk-kbase-v[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9]+([.-][a-zA-Z0-9]+)*)?$ ]] || exit 2
mkdir -p "$work"
cd "$work"

mesa_options=(
	--buildtype=release --wrap-mode=nofallback
	-Dgallium-drivers= -Dvulkan-drivers=panfrost -Dpanfrost-kmds=kbase
	-Dglx=disabled -Degl=disabled -Dgbm=disabled -Dopengl=false
	-Dgles1=disabled -Dgles2=disabled -Dexpat=disabled -Dxmlconfig=disabled
	-Dxlib-lease=disabled -Dlibunwind=disabled -Dzstd=disabled
)

function checkout_ref() {
	local directory=$1 remote=$2 ref=$3
	shift 3
	git init -q "$directory"
	git -C "$directory" remote add origin "$remote"
	git -C "$directory" fetch --depth=1 "$@" origin "$ref"
	git -C "$directory" checkout -q --detach FETCH_HEAD
}

function prepare_source() {
	git init -q upstream
	git -C upstream remote add origin https://github.com/zenithblue-oss/panvk-kbase-android.git
	git -C upstream sparse-checkout set --no-cone '/scripts/' '/patches/' '/sources.lock' '/NOTICE.md' '/LICENSES/'
	git -C upstream fetch --filter=blob:none --depth=1 origin "refs/tags/$tag"
	git -C upstream checkout -q --detach FETCH_HEAD

	local mesa_commit mesa_repo patch_level patch_file build_commit mesa_build
	mesa_commit=$(jq -er '.mesaCommit | select(test("^[0-9a-f]{40}$"))' upstream/sources.lock)
	mesa_repo=$(jq -er '.mesaRepo | select(. == "https://gitlab.freedesktop.org/mesa/mesa.git")' upstream/sources.lock)
	checkout_ref mesa "$mesa_repo" "$mesa_commit"
	[[ $(git -C mesa rev-parse HEAD) == "$mesa_commit" ]]
	git -C mesa config user.name 'PanVK builder'
	git -C mesa config user.email 'github-actions[bot]@users.noreply.github.com'

	# This is the universal release builder, including the JM v7 work. The
	# older apply-patches.sh profiles do not reconstruct the released driver.
	sh upstream/scripts/prepare-rc5-tree.sh --mesa "$work/mesa"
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
	jq -n --arg tag "$tag" --arg upstream "$(git -C upstream rev-parse HEAD)" \
		--arg mesa "$mesa_commit" --arg tree "$mesa_build" --arg patch "$patch_level" \
		--arg identity "$build_commit" --arg compatibility "https://github.com/termux/termux-packages/pull/33780/commits/59bb604b8f31652e818492762852ca198b437b7f" \
		'{upstream_tag: $tag, upstream_commit: $upstream, mesa_commit: $mesa,
		  mesa_patched_tree: $tree, patch_level: $patch, mesa_driver_identity: $identity,
		  compatibility_patches: $compatibility}' >provenance/SOURCE.json
	tar --exclude='mesa/.git' -czf mesa-source.tar.gz mesa
	tar -czf provenance.tar.gz provenance
}

function unpack_source() {
	tar -xzf mesa-source.tar.gz
	tar -xzf provenance.tar.gz
	MESA_GIT_SHA1_OVERRIDE=$(jq -er '.mesa_driver_identity' provenance/SOURCE.json)
	export MESA_GIT_SHA1_OVERRIDE
}

function apply_compatibility_patch() {
	local patch="$1" report
	if ! report=$(git -C mesa apply --check --verbose "$patch" 2>&1) ||
		grep -qiE 'offset|fuzz' <<<"$report"; then
		printf 'PanVK compatibility patch did not apply cleanly: %s\n%s\n' "$patch" "$report" >&2
		return 1
	fi
	git -C mesa apply "$patch"
}

function prepare_termux() {
	local arch=${target#termux-}
	[[ "$arch" == aarch64 || "$arch" == arm ]]
	local termux_packages_dir
	termux_packages_dir=$(realpath "$1")
	unpack_source
	local patch
	for patch in "$script_dir"/termux/*.patch; do
		apply_compatibility_patch "$patch"
	done
	tar -czf mesa-termux.tar.gz mesa

	local package=zenithblue-vulkan-icd-panfrost
	local recipe="$termux_packages_dir/packages/$package/build.sh"
	local package_version checksum
	package_version=$(printf '%s' "$version" | tr '-' '~')
	checksum=$(sha256sum mesa-termux.tar.gz | cut -d' ' -f1)
	mkdir -p "$termux_packages_dir/packages/$package"
	cp "$script_dir/termux/build.sh" "$recipe"
	cp mesa-termux.tar.gz "$termux_packages_dir/"
	sed -i \
		-e "s/@PANVK_VERSION@/$package_version/g" \
		-e "s/@PANVK_MESA_SHA256@/$checksum/g" \
		-e "s/@PANVK_MESA_GIT_SHA1@/$MESA_GIT_SHA1_OVERRIDE/g" "$recipe"
}

function package_termux() {
	local arch=${target#termux-}
	[[ "$arch" == aarch64 || "$arch" == arm ]]
	local termux_packages_dir
	termux_packages_dir=$(realpath "$1")
	local deb=("$termux_packages_dir/output/zenithblue-vulkan-icd-panfrost_"*_"${arch}".deb)
	[[ ${#deb[@]} == 1 && -f "${deb[0]}" ]]
	dpkg-deb -x "${deb[0]}" native
	local icd=(native/data/data/com.termux/files/usr/share/vulkan/icd.d/panfrost_icd.*.json)
	[[ ${#icd[@]} == 1 && -f "${icd[0]}" ]]
	jq --arg commit "$(git -C "$termux_packages_dir" rev-parse HEAD)" \
		'. + {termux_packages_commit: $commit, android_min_api: 28}' \
		provenance/SOURCE.json >provenance/native.json
	mv provenance/native.json provenance/SOURCE.json
	"$script_dir/package.sh" "$tag" "$target" "${icd[0]}" \
		native/data/data/com.termux/files/usr/lib/libvulkan_panfrost.so
}

function build_linux() {
	local triple cpu arch compile_args="[]"
	case "$target" in
	linux-glibc-aarch64)
		triple=aarch64-linux-gnu cpu=aarch64 arch=arm64
		;;
	linux-glibc-armhf)
		triple=arm-linux-gnueabihf cpu=arm arch=armhf
		compile_args="['-march=armv7-a', '-mfpu=neon', '-mfloat-abi=hard']"
		;;
	*) return 2 ;;
	esac
	unpack_source
	# The printf corrections apply to both ARM ABIs and to either libc.
	apply_compatibility_patch "$script_dir/termux/0003-fix-kbase-dmabuf-log-format.patch"

	# Signed, date-pinned Debian package indices keep the target compiler
	# runtime, headers, and shared libraries within the same glibc baseline.
	local snapshot=20260601T000000Z
	local sysroot="$work/sysroot"
	local packages=(
		g++ libdrm-dev libdisplay-info-dev zlib1g-dev libx11-dev libx11-xcb-dev
		libxcb-dri2-0-dev libxcb-dri3-dev libxcb-present-dev libxcb-randr0-dev
		libxcb-shm0-dev libxcb-sync-dev libxcb-xfixes0-dev libxshmfence-dev
		libxrandr-dev
	)
	sudo mmdebstrap --mode=root --variant=minbase --architectures="$arch" \
		--keyring=/usr/share/keyrings/debian-archive-keyring.gpg \
		--aptopt='Acquire::Retries "3"' \
		--include="$(
			IFS=,
			echo "${packages[*]}"
		)" bookworm "$sysroot" \
		"deb [check-valid-until=no] https://snapshot.debian.org/archive/debian/$snapshot/ bookworm main" \
		"deb [check-valid-until=no] https://snapshot.debian.org/archive/debian/$snapshot/ bookworm-backports main"

	# Debian's absolute libm.so symlink escapes the sysroot during linking.
	# Falling back to libm.a pulls in errno@GLIBC_PRIVATE.
	sudo ln -srfT "$sysroot/lib/$triple/libm.so.6" "$sysroot/usr/lib/$triple/libm.so"

	local target_args="['--target=$triple', '--sysroot=$sysroot', '--gcc-toolchain=$sysroot/usr']"
	cat >linux.ini <<MESON
[binaries]
c = ['clang-21'] + $target_args
cpp = ['clang++-21'] + $target_args
ar = 'llvm-ar-21'
strip = 'llvm-strip-21'
pkg-config = 'pkg-config'

[properties]
sys_root = '$sysroot'
pkg_config_libdir = ['$sysroot/usr/lib/$triple/pkgconfig', '$sysroot/usr/share/pkgconfig']
needs_exe_wrapper = true

[built-in options]
c_args = $compile_args
cpp_args = $compile_args
c_link_args = ['--ld-path=/usr/bin/ld.lld-21']
cpp_link_args = ['--ld-path=/usr/bin/ld.lld-21']

[host_machine]
system = 'linux'
cpu_family = '$cpu'
cpu = '$([[ "$cpu" == arm ]] && echo armv7 || echo aarch64)'
endian = 'little'
MESON
	printf "[binaries]\nllvm-config = 'llvm-config-21'\n" >host.ini
	echo "Building native Mesa shader tools for $(uname -m)"
	meson setup host-build mesa --native-file host.ini "${mesa_options[@]}" \
		-Dplatforms= -Dmesa-clc=enabled -Dprecomp-compiler=enabled -Dllvm=enabled -Dspirv-tools=enabled
	meson compile -C host-build mesa_clc vtn_bindgen2 panfrost_compile

	export PATH="$work/host-build/src/compiler/clc:$work/host-build/src/compiler/spirv:$work/host-build/src/panfrost/clc:$PATH"
	echo "Cross-compiling the PanVK ICD for $arch ($triple)"
	meson setup linux-build mesa --cross-file linux.ini "${mesa_options[@]}" --strip \
		-Dplatforms=x11 -Dmesa-clc=system -Dprecomp-compiler=system -Dllvm=disabled -Dspirv-tools=disabled
	meson compile -C linux-build
	local icd=(linux-build/src/panfrost/vulkan/panfrost_icd.*.json)
	[[ ${#icd[@]} == 1 && -f "${icd[0]}" ]]
	jq --arg snapshot "$snapshot" '. + {debian_snapshot: $snapshot, glibc_min: "2.36"}' \
		provenance/SOURCE.json >provenance/linux.json
	mv provenance/linux.json provenance/SOURCE.json
	"$script_dir/package.sh" "$tag" "$target" "${icd[0]}" \
		linux-build/src/panfrost/vulkan/libvulkan_panfrost.so "$sysroot" "$triple"
}

case "$mode" in
prepare) prepare_source ;;
prepare-termux) prepare_termux "${5:?Termux packages checkout is required}" ;;
package-termux) package_termux "${5:?Termux packages checkout is required}" ;;
linux) build_linux ;;
*)
	echo "Usage: $0 {prepare|prepare-termux|package-termux|linux} UPSTREAM_TAG WORKDIR [TARGET] [TERMUX_PACKAGES_DIR]" >&2
	exit 2
	;;
esac
