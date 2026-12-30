#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
shopt -s nullglob

release_tag=$1
target=$2
install_root=$3
strip_bin=$4

case "$target" in
*-aarch64) elf_class=ELF64 machine=AArch64 ;;
*-arm | *-armhf) elf_class=ELF32 machine=ARM ;;
*)
	echo "Unsupported target: $target" >&2
	exit 2
	;;
esac

src_lib="$install_root/lib"
gallium_matches=("$src_lib"/libgallium-*.so)
if [[ ${#gallium_matches[@]} != 1 || ! -f "${gallium_matches[0]}" ]]; then
	echo "Expected exactly one libgallium-*.so in $src_lib, found ${#gallium_matches[@]}" >&2
	exit 1
fi
gallium_so=$(basename "${gallium_matches[0]}")

rm -rf package
mkdir -p package/lib package/share/glvnd/egl_vendor.d
cp -R provenance/licenses package/
cp provenance/SOURCE.json package/

function verify_elf() {
	local object=$1 headers
	headers=$(readelf -h "$object")
	[[ $(awk '/Class:/ { print $2 }' <<<"$headers") == "$elf_class" ]] || {
		echo "$object: expected ELF class $elf_class" >&2
		return 1
	}
	[[ $(awk '/Machine:/ { print $2 }' <<<"$headers") == "$machine" ]] || {
		echo "$object: expected ELF machine $machine" >&2
		return 1
	}
	if [[ "$target" == linux-glibc-armhf ]]; then
		[[ "$headers" == *"hard-float ABI"* ]] || {
			echo "$object: expected hard-float ABI for $target" >&2
			return 1
		}
	fi
}

function require_exported_symbol() {
	local object=$1 symbol=$2 symbols
	symbols=$(readelf --dyn-syms --wide "$object")
	awk -v symbol="$symbol" '$7 != "UND" && ($8 == symbol || index($8, symbol "@") == 1) { found=1 } END { exit !found }' <<<"$symbols" || {
		echo "$object: missing exported symbol $symbol" >&2
		return 1
	}
}

function verify_version_ceiling() {
	local object=$1 prefix=$2 ceiling=$3 required
	required=$(readelf --version-info "$object" | awk -v p="$prefix" '
		$0 ~ ("Name: " p) {
			for (i = 1; i <= NF; i++)
				if (index($i, p) == 1) print substr($i, length(p) + 1)
		}')
	for required in $required; do
		if [[ ! "$required" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ||
			$(printf '%s\n' "$required" "$ceiling" | sort -V | tail -n1) != "$ceiling" ]]; then
			echo "$object requires ${prefix}${required}, beyond the ${prefix}${ceiling} baseline" >&2
			return 1
		fi
	done
}

function verify_no_forbidden_deps() {
	local object=$1 needed
	needed=$(readelf -d "$object")
	local forbidden
	for forbidden in libdrm.so libexpat.so libz.so libLLVM; do
		if [[ "$needed" == *"[$forbidden"* ]]; then
			echo "$object unexpectedly links against $forbidden" >&2
			return 1
		fi
	done
}

jq -n '{
	file_format_version: "1.0.0",
	ICD: {
		library_path: "libEGL_mesa.so.0"
	}
}' >package/share/glvnd/egl_vendor.d/50_mesa.json

declare -a real_objects=()

if [[ "$target" == termux-* ]]; then
	tprefix=/data/data/com.termux/files/usr
	for lib in libEGL_mesa.so libGLX_mesa.so "$gallium_so"; do
		[[ -f "$src_lib/$lib" ]] || {
			echo "Missing $src_lib/$lib" >&2
			exit 1
		}
		cp -L "$src_lib/$lib" "package/lib/$lib"
		chmod 0755 "package/lib/$lib"
		"$strip_bin" --strip-unneeded "package/lib/$lib"
		# The dynamic linker expands $ORIGIN when loading the packaged library.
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
		"$strip_bin" --strip-unneeded package/lib/dri/libdril_dri.so
		# shellcheck disable=SC2016
		patchelf --set-rpath "\$ORIGIN/..:$tprefix/lib" package/lib/dri/libdril_dri.so
		ln -sfn libdril_dri.so package/lib/dri/panfrost_dri.so
		real_objects+=(package/lib/dri/libdril_dri.so)
	fi

	require_exported_symbol package/lib/libEGL_mesa.so __egl_Main
	require_exported_symbol package/lib/libGLX_mesa.so __glx_Main

	for object in "${real_objects[@]}"; do
		verify_elf "$object"
		needed=$(readelf -d "$object")
		[[ "$needed" == *'[libc.so]'* && "$needed" != *'[libc.so.6]'* ]] || {
			echo "$object: expected Android Bionic libc.so linkage" >&2
			exit 1
		}
		[[ "$needed" != *'[libLLVM'* ]] || {
			echo "$object: unexpectedly links against libLLVM" >&2
			exit 1
		}
	done
else
	for lib in libEGL_mesa.so.0.0.0 libGLX_mesa.so.0.0.0 libgbm.so.1.0.0 "$gallium_so"; do
		[[ -f "$src_lib/$lib" ]] || {
			echo "Missing $src_lib/$lib" >&2
			exit 1
		}
		cp -L "$src_lib/$lib" "package/lib/$lib"
		chmod 0755 "package/lib/$lib"
		"$strip_bin" --strip-unneeded "package/lib/$lib"
		# The dynamic linker expands $ORIGIN when loading the packaged library.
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
		exit 1
	}
	mkdir -p package/lib/gbm
	cp -L "$src_lib/gbm/dri_gbm.so" package/lib/gbm/dri_gbm.so
	chmod 0755 package/lib/gbm/dri_gbm.so
	"$strip_bin" --strip-unneeded package/lib/gbm/dri_gbm.so
	# shellcheck disable=SC2016
	patchelf --set-rpath '$ORIGIN/..' package/lib/gbm/dri_gbm.so
	real_objects+=(package/lib/gbm/dri_gbm.so)

	[[ -f "$src_lib/dri/libdril_dri.so" ]] || {
		echo "Missing $src_lib/dri/libdril_dri.so" >&2
		exit 1
	}
	mkdir -p package/lib/dri
	cp -L "$src_lib/dri/libdril_dri.so" package/lib/dri/libdril_dri.so
	chmod 0755 package/lib/dri/libdril_dri.so
	"$strip_bin" --strip-unneeded package/lib/dri/libdril_dri.so
	# shellcheck disable=SC2016
	patchelf --set-rpath '$ORIGIN/..' package/lib/dri/libdril_dri.so
	ln -sfn libdril_dri.so package/lib/dri/panfrost_dri.so
	ln -sfn libdril_dri.so package/lib/dri/panthor_dri.so
	real_objects+=(package/lib/dri/libdril_dri.so)

	require_exported_symbol package/lib/libEGL_mesa.so.0.0.0 __egl_Main
	require_exported_symbol package/lib/libGLX_mesa.so.0.0.0 __glx_Main
	require_exported_symbol package/lib/libgbm.so.1.0.0 gbm_create_device

	for object in "${real_objects[@]}"; do
		verify_elf "$object"
		needed=$(readelf -d "$object")
		[[ "$needed" == *'[libc.so.6]'* ]] || {
			echo "$object: expected glibc libc.so.6 linkage" >&2
			exit 1
		}
		verify_no_forbidden_deps "$object"
		verify_version_ceiling "$object" GLIBC_ 2.36
		verify_version_ceiling "$object" GLIBCXX_ 3.4.30
	done
fi

mkdir -p dist
rm -f "dist/$release_tag-$target.zip"
(cd package && zip -y -q -r "../dist/$release_tag-$target.zip" .)
unzip -tq "dist/$release_tag-$target.zip"
