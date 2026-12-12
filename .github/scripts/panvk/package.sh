#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

tag=$1
target=$2
manifest=$3
driver=$4
sysroot=${5:-}
triple=${6:-}

case "$target" in
*-aarch64) elf_class=ELF64 machine=AArch64 bits=64 ;;
*-arm | *-armhf) elf_class=ELF32 machine=ARM bits=32 ;;
*) exit 2 ;;
esac

icd_path=icd.json
driver_path=lib/libvulkan_panfrost.so
library_path=./lib/libvulkan_panfrost.so
if [[ "$target" == termux-* ]]; then
	termux_prefix=${TERMUX_PREFIX:-/data/data/com.termux/files/usr}
	[[ "$termux_prefix" == /* ]]
	icd_cpu_arch=$([[ "$bits" == 64 ]] && echo aarch64 || echo armv7)
	icd_path="share/vulkan/icd.d/panfrost_icd.${icd_cpu_arch}.json"
	driver_path=lib/libvulkan_panfrost.so
	library_path="$termux_prefix/$driver_path"
fi

mkdir -p package/lib
mkdir -p "package/$(dirname "$icd_path")"
cp -R provenance/licenses package/
cp provenance/SOURCE.json package/
jq -e --arg bits "$bits" --arg library_path "$library_path" '
	select(.ICD.api_version | test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))
	| .file_format_version = "1.0.1"
	| .ICD.library_path = $library_path
	| .ICD.library_arch = $bits
' "$manifest" >"package/$icd_path"
cp "$driver" "package/$driver_path"
llvm-strip-21 --strip-unneeded "package/$driver_path"

function verify_elf() {
	local object=$1 headers
	headers=$(readelf -h "$object")
	[[ $(awk '/Class:/ { print $2 }' <<<"$headers") == "$elf_class" ]]
	[[ $(awk '/Machine:/ { print $2 }' <<<"$headers") == "$machine" ]]
	if [[ "$target" == linux-glibc-armhf ]]; then
		[[ "$headers" == *"hard-float ABI"* ]]
	fi
}

function bundle_linux_libraries() {
	local object soname library package_name copyright required needed index resolved
	local -a queue=(package/lib/libvulkan_panfrost.so)
	local -A seen=()
	local floor=2.36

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
		verify_elf "$object"
		required=$(readelf --version-info "$object" | awk '
			/Name: GLIBC_/ {
				for (i = 1; i <= NF; i++)
					if ($i ~ /^GLIBC_/) print substr($i, 7)
			}')
		for required in $required; do
			if [[ ! "$required" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ||
				$(printf '%s\n' "$required" "$floor" | sort -V | tail -n1) != "$floor" ]]; then
				echo "$object requires GLIBC_$required, beyond the GLIBC_$floor baseline" >&2
				return 1
			fi
		done
	done

	jq --argjson libraries "$(printf '%s\n' "${!seen[@]}" | sort | jq -R . | jq -s .)" \
		'. + {bundled_sonames: $libraries}' package/SOURCE.json >package/source.tmp
	mv package/source.tmp package/SOURCE.json
}

verify_elf "package/$driver_path"
symbols=$(readelf --dyn-syms --wide "package/$driver_path")
for symbol in vk_icdGetInstanceProcAddr vk_icdNegotiateLoaderICDInterfaceVersion; do
	awk -v symbol="$symbol" '$7 != "UND" && $8 == symbol { found=1 } END { exit !found }' <<<"$symbols"
done
case "$target" in
termux-*)
	needed=$(readelf -d "package/$driver_path")
	[[ "$needed" == *'[libc.so]'* && "$needed" != *'[libc.so.6]'* ]]
	;;
linux-*)
	needed=$(readelf -d "package/$driver_path")
	[[ "$needed" == *'[libc.so.6]'* ]]
	bundle_linux_libraries
	;;
esac

mkdir -p dist
(cd package && zip -q -r "../dist/$tag-$target.zip" .)
unzip -tq "dist/$tag-$target.zip"
