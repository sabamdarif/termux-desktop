# shellcheck shell=bash
# Shared ELF/ABI verification and archive packaging helpers.

function target_elf_spec() {
	local target=$1
	# Populated for callers in driver descriptors and verify_elf.
	# shellcheck disable=SC2034
	case "$target" in
	*-aarch64 | aarch64)
		ELF_CLASS=ELF64
		ELF_MACHINE=AArch64
		ELF_BITS=64
		;;
	*-arm | *-armhf | arm)
		ELF_CLASS=ELF32
		ELF_MACHINE=ARM
		ELF_BITS=32
		;;
	*)
		echo "Unsupported target for ELF verification: $target" >&2
		return 2
		;;
	esac
}

function verify_elf() {
	local object=$1 target=$2 headers
	target_elf_spec "$target"
	headers=$(readelf -h "$object")
	[[ $(awk '/Class:/ { print $2 }' <<<"$headers") == "$ELF_CLASS" ]] || {
		echo "$object: expected ELF class $ELF_CLASS" >&2
		return 1
	}
	[[ $(awk '/Machine:/ { print $2 }' <<<"$headers") == "$ELF_MACHINE" ]] || {
		echo "$object: expected ELF machine $ELF_MACHINE" >&2
		return 1
	}
	case "$target" in
	linux-glibc-armhf | arm)
		[[ "$headers" == *"hard-float ABI"* ]] || {
			echo "$object: expected hard-float ABI for $target" >&2
			return 1
		}
		;;
	esac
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
	local object=$1
	shift
	local needed forbidden
	needed=$(readelf -d "$object")
	for forbidden in "$@"; do
		if [[ "$needed" == *"[$forbidden"* ]]; then
			echo "$object unexpectedly links against $forbidden" >&2
			return 1
		fi
	done
}

function verify_libc_linkage() {
	local object=$1 abi=$2 needed
	needed=$(readelf -d "$object")
	case "$abi" in
	termux)
		[[ "$needed" == *'[libc.so]'* && "$needed" != *'[libc.so.6]'* ]] || {
			echo "$object: expected Android Bionic libc.so linkage" >&2
			return 1
		}
		;;
	linux)
		[[ "$needed" == *'[libc.so.6]'* ]] || {
			echo "$object: expected glibc libc.so.6 linkage" >&2
			return 1
		}
		;;
	*)
		echo "Unknown ABI for libc verification: $abi" >&2
		return 2
		;;
	esac
}

function finalize_zip() {
	local package_dir=$1 output_zip=$2 preserve_symlinks=${3:-true}
	output_zip=$(realpath -m "$output_zip")
	mkdir -p "$(dirname "$output_zip")"
	rm -f "$output_zip"
	local -a zip_flags=(-q -r)
	if [[ "$preserve_symlinks" == true ]]; then
		zip_flags=(-y "${zip_flags[@]}")
	fi
	(cd "$package_dir" && zip "${zip_flags[@]}" "$output_zip" .)
	unzip -tq "$output_zip"
}
