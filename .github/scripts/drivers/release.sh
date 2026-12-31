#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
driver=${1:?Driver name is required}
cmd=${2:?Release command is required}
driver_dir="$script_dir/$driver"

[[ -f "$driver_dir/driver.sh" ]] || {
	echo "Unknown driver: $driver" >&2
	exit 2
}

# Defaults that driver.sh may override.
DRIVER_NEEDS_SOURCE_MESON=false
DRIVER_TERMUX_PACKAGE=""
DRIVER_TARGETS=()

# shellcheck source=/dev/null
source "$driver_dir/driver.sh"

repo=${GITHUB_REPOSITORY:?}

function current_pin_raw() {
	if [[ -n "${DRIVER_PIN_VAR:-}" && -f enable-hw-acceleration ]]; then
		sed -n "s/^${DRIVER_PIN_VAR}=\"\([^\"]*\)\"\$/\1/p" enable-hw-acceleration | head -n 1
	fi
}

function has_installer_pin() {
	[[ -n "${DRIVER_PIN_VAR:-}" && -f enable-hw-acceleration ]] && grep -q "^${DRIVER_PIN_VAR}=" enable-hw-acceleration
}

function current_pin_tag() {
	local pin latest=""
	pin=$(current_pin_raw)
	if [[ -n "$pin" ]]; then
		driver_pin_to_tag "$pin"
		return 0
	fi
	if command -v gh >/dev/null 2>&1; then
		case "$DRIVER_UPSTREAM_KIND" in
		releases)
			latest=$(gh api --paginate "repos/$DRIVER_UPSTREAM/releases?per_page=100" \
				--jq '.[] | select((.draft | not) and (.prerelease | not)) | .tag_name' 2>/dev/null |
				grep -E "$DRIVER_TAG_REGEX" | head -n 1 || true)
			;;
		tags)
			latest=$(gh api --paginate "repos/$DRIVER_UPSTREAM/tags?per_page=100" \
				--jq '.[].name' 2>/dev/null |
				grep -E "$DRIVER_TAG_REGEX" | sort -Vr | head -n 1 || true)
			;;
		esac
	fi
	if [[ -n "$latest" ]]; then
		printf '%s\n' "$latest"
	else
		printf '%s\n' "$DRIVER_DEFAULT_TAG"
	fi
}

function zip_names() {
	local release_tag=$1
	printf '%s\n' "${DRIVER_TARGETS[@]/#/$release_tag-}" | sed 's/$/.zip/'
}

function matrix_json() {
	local release_tag=$1 target abi
	for target in "${DRIVER_TARGETS[@]}"; do
		if [[ "$target" == termux-* ]]; then
			abi=termux
		else
			abi=linux
		fi
		jq -cn --arg target "$target" --arg abi "$abi" --arg asset "$release_tag-$target.zip" \
			'{target: $target, abi: $abi, asset: $asset}'
	done | jq -cs .
}

function check_asset_names() {
	local release_tag=$1 require_sums=${2:-true} expected
	expected=$({
		zip_names "$release_tag"
		if [[ "$require_sums" == true ]]; then
			echo SHA256SUMS
		fi
	} | jq -R . | jq -s .)
	jq -e --argjson expected "$expected" '
		[.assets[] | select(.size > 0) | .name] as $actual
		| ($expected - $actual | length) == 0
	' >/dev/null
}

function discover_from_releases() (
	local listing pin_raw has_pin=false
	listing=$(mktemp -d)
	trap 'rm -rf -- "$listing"' EXIT
	gh api --paginate "repos/$DRIVER_UPSTREAM/releases?per_page=100" \
		--jq '.[] | {tag_name, draft, prerelease, published_at}' | jq -s . >"$listing/upstream.json"
	gh api --paginate "repos/$repo/releases?per_page=100" \
		--jq '.[] | {tag_name, draft, assets: [.assets[] | {name, size, state}]}' | jq -s . >"$listing/local.json"
	pin_raw=$(current_pin_raw)
	if has_installer_pin && [[ -n "$pin_raw" ]]; then
		has_pin=true
	fi
	jq -cn --slurpfile upstream "$listing/upstream.json" --slurpfile local "$listing/local.json" \
		--arg pin "${pin_raw:-$DRIVER_BOOTSTRAP}" --argjson has_pin "$has_pin" \
		--arg bootstrap "$DRIVER_BOOTSTRAP" \
		--arg tag_regex "$DRIVER_TAG_REGEX" \
		--arg stable_regex "${DRIVER_STABLE_PROMOTE_REGEX:-$DRIVER_TAG_REGEX}" \
		--arg version_strip "${DRIVER_VERSION_STRIP_PREFIX:-}" \
		--arg rel_prefix "${DRIVER_RELEASE_TAG_PREFIX:-}" \
		--argjson targets "$(printf '%s\n' "${DRIVER_TARGETS[@]}" | jq -R . | jq -s .)" '
		def version: ltrimstr($version_strip) | split("-")[0] | split(".") | map(tonumber);
		($local[0] | map(select(.draft | not))) as $ours
		| ($upstream[0]
			| map(select((.draft | not) and (.tag_name | test($tag_regex))))
			| map(select((.tag_name | version) >= ($bootstrap | version)))
			| sort_by(.published_at)
			| map(. as $release
				| ($rel_prefix + $release.tag_name) as $rel_tag
				| ([$targets[] | $rel_tag + "-" + . + ".zip"] + ["SHA256SUMS"]) as $expected
				| . + {complete: any($ours[];
					.tag_name == $rel_tag and
					($expected - [.assets[] | select(.state == "uploaded" and .size > 0) | .name] | length) == 0)})) as $releases
		| ($releases | map(select(.complete and (.prerelease | not) and (.tag_name | test($stable_regex))))
			| max_by(.tag_name | version)) as $promotion
		| [$releases[] | select(.complete | not) | .tag_name]
			+ [ $promotion | select($has_pin and . != null and (.tag_name | version) > ($pin | version)) | .tag_name ]
	'
)

function discover_from_tags() {
	local latest_tag latest_version pin_raw release_tag local_release
	latest_tag=$(gh api --paginate "repos/$DRIVER_UPSTREAM/tags?per_page=100" --jq '.[].name' |
		grep -E "$DRIVER_TAG_REGEX" | sort -Vr | head -n 1 || true)
	if [[ -z "$latest_tag" ]]; then
		echo '[]'
		return 0
	fi

	latest_version=$(driver_tag_to_version "$latest_tag")
	pin_raw=$(current_pin_raw)
	release_tag=$(driver_release_tag "$latest_tag")

	local has_local_zips=false
	if local_release=$(gh release view "$release_tag" --repo "$repo" --json isDraft,assets 2>/dev/null) &&
		jq -e '.isDraft | not' >/dev/null <<<"$local_release" &&
		check_asset_names "$release_tag" false <<<"$local_release"; then
		has_local_zips=true
	fi

	if [[ "$has_local_zips" == false ]]; then
		jq -cn --arg tag "$latest_tag" '[$tag]'
		return 0
	fi

	if has_installer_pin && [[ -n "$pin_raw" && "$pin_raw" != "$latest_version" ]] &&
		printf '%s\n%s\n' "$pin_raw" "$latest_version" | sort -V -C; then
		jq -cn --arg tag "$latest_tag" '[$tag]'
		return 0
	fi

	echo '[]'
}

function discover() {
	case "$DRIVER_UPSTREAM_KIND" in
	releases) discover_from_releases ;;
	tags) discover_from_tags ;;
	*)
		echo "Unsupported DRIVER_UPSTREAM_KIND: $DRIVER_UPSTREAM_KIND" >&2
		return 2
		;;
	esac
}

function resolve() {
	local raw_tag=$1 publish=$2 replace=$3
	local upstream_tag release_tag local_release complete=false prerelease=false

	upstream_tag=$(driver_normalize_tag "$raw_tag")
	[[ "$upstream_tag" =~ $DRIVER_TAG_REGEX ]] || {
		echo "Invalid upstream tag for $driver: $upstream_tag" >&2
		return 2
	}
	release_tag=$(driver_release_tag "$upstream_tag")

	case "$DRIVER_UPSTREAM_KIND" in
	releases)
		local upstream_release
		upstream_release=$(gh api "repos/$DRIVER_UPSTREAM/releases/tags/$upstream_tag")
		prerelease=$(jq -er 'select(.draft | not) | .prerelease | tostring' <<<"$upstream_release")
		;;
	tags)
		gh api "repos/$DRIVER_UPSTREAM/git/ref/tags/$upstream_tag" >/dev/null
		prerelease=false
		;;
	*)
		echo "Unsupported DRIVER_UPSTREAM_KIND: $DRIVER_UPSTREAM_KIND" >&2
		return 2
		;;
	esac

	if [[ "$publish" == true && "$replace" != true ]] &&
		local_release=$(gh release view "$release_tag" --repo "$repo" --json isDraft,assets 2>/dev/null) &&
		jq -e '.isDraft | not' >/dev/null <<<"$local_release" &&
		check_asset_names "$release_tag" true <<<"$local_release"; then
		complete=true
	fi

	printf 'tag=%s\nrelease_tag=%s\nprerelease=%s\ncomplete=%s\npublish=%s\nmatrix=%s\nneeds_source_deps=%s\ntermux_package=%s\n' \
		"$upstream_tag" "$release_tag" "$prerelease" "$complete" "$publish" \
		"$(matrix_json "$release_tag")" "$DRIVER_NEEDS_SOURCE_MESON" "$DRIVER_TERMUX_PACKAGE"
}

function verify_assets() (
	local release_tag check
	local -a assets
	release_tag=$(driver_release_tag "$(driver_normalize_tag "$1")")
	check=$(mktemp -d)
	trap 'rm -rf -- "$check"' EXIT
	gh release download "$release_tag" --repo "$repo" --dir "$check" --pattern "$release_tag-*.zip" --pattern SHA256SUMS
	cd "$check"
	mapfile -t assets < <(zip_names "$release_tag" | sort)
	diff -u <(printf '%s\n' "${assets[@]}") <(awk '{print $2}' SHA256SUMS | sort)
	sha256sum --strict --check SHA256SUMS
)

function publish_release() (
	local upstream_tag release_tag prerelease=$2 artifact_dir=$3 replace=$4 release_json asset existing latest=true
	local -a release_flags=() assets uploads=()
	upstream_tag=$(driver_normalize_tag "$1")
	release_tag=$(driver_release_tag "$upstream_tag")
	mapfile -t assets < <(zip_names "$release_tag")
	cd "$artifact_dir"
	existing=$(mktemp -d)
	trap 'rm -rf -- "$existing"' EXIT

	if [[ "$prerelease" == true ]]; then
		release_flags=(--prerelease)
		latest=false
	fi
	if ! release_json=$(gh release view "$release_tag" --repo "$repo" --json isDraft,assets 2>/dev/null); then
		gh release create "$release_tag" --repo "$repo" --target "$GITHUB_SHA" --draft \
			"${release_flags[@]}" --title "$(driver_release_title "$upstream_tag")" \
			--notes "$(driver_release_notes "$upstream_tag" "$release_tag")"
		uploads=("${assets[@]}")
	elif [[ "$replace" == true ]]; then
		uploads=("${assets[@]}")
	else
		# Routine release checks only repair missing files, keeping existing builds.
		if jq -e '.isDraft | not' >/dev/null <<<"$release_json" && check_asset_names "$release_tag" true <<<"$release_json"; then
			verify_assets "$release_tag"
			return
		fi
		for asset in "${assets[@]}"; do
			if jq -e --arg name "$asset" '.assets | any(.name == $name and .size > 0)' >/dev/null <<<"$release_json"; then
				gh release download "$release_tag" --repo "$repo" --dir "$existing" --pattern "$asset"
				cp "$existing/$asset" "$asset"
			else
				uploads+=("$asset")
			fi
		done
	fi

	for asset in "${assets[@]}"; do
		[[ -s "$asset" ]] || {
			echo "Missing or empty driver archive: $asset" >&2
			return 1
		}
	done
	sha256sum "${assets[@]}" >SHA256SUMS

	if ((${#uploads[@]} > 0)); then
		gh release upload "$release_tag" --repo "$repo" --clobber "${uploads[@]}"
	fi
	gh release upload "$release_tag" --repo "$repo" --clobber SHA256SUMS
	verify_assets "$release_tag"
	gh release edit "$release_tag" --repo "$repo" --draft=false --latest="$latest" --prerelease="$prerelease"
)

function promote() {
	local upstream_tag release_tag branch=$2 pin_value current_pin attempt
	upstream_tag=$(driver_normalize_tag "$1")
	release_tag=$(driver_release_tag "$upstream_tag")

	has_installer_pin || return 0
	if declare -F driver_can_promote >/dev/null; then
		driver_can_promote "$upstream_tag" || return 0
	fi

	pin_value=$(driver_pin_value "$upstream_tag")
	verify_assets "$release_tag"

	git config user.name 'github-actions[bot]'
	git config user.email '41898282+github-actions[bot]@users.noreply.github.com'
	for attempt in 1 2 3; do
		git fetch --no-tags origin "$branch"
		git checkout --detach FETCH_HEAD
		has_installer_pin || return 0
		current_pin=$(current_pin_raw)
		if [[ -n "$current_pin" ]] && {
			[[ "$pin_value" == "$current_pin" ]] ||
				printf '%s\n%s\n' "${pin_value#v}" "${current_pin#v}" | sort -V -C
		}; then
			return 0
		fi
		sed -i "s/^${DRIVER_PIN_VAR}=\"[^\"]*\"\$/${DRIVER_PIN_VAR}=\"${pin_value}\"/" enable-hw-acceleration
		git add enable-hw-acceleration
		git commit -m "bump(${DRIVER_BUMP_SCOPE}): ${pin_value#v}"
		if git push origin "HEAD:refs/heads/$branch"; then
			return 0
		fi
		echo "Pin push attempt $attempt failed for $driver. Checking remote branch again." >&2
	done
	return 1
}

case "$cmd" in
discover) discover ;;
resolve) resolve "$3" "$4" "${5:-false}" ;;
publish) publish_release "$3" "$4" "$5" "${6:-false}" ;;
verify) verify_assets "$3" ;;
promote) promote "$3" "$4" ;;
pin) current_pin_tag ;;
*) exit 2 ;;
esac
