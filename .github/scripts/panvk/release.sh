#!/usr/bin/env bash
set -euo pipefail

upstream=zenithblue-oss/panvk-kbase-android
bootstrap=26.3.1
repo=${GITHUB_REPOSITORY:?}
targets=(termux-aarch64 termux-arm linux-glibc-aarch64 linux-glibc-armhf)

function current_pin() {
	sed -n 's/^PANVK_KBASE_VERSION="\([0-9.]*\)"$/\1/p' enable-hw-acceleration
}

function zip_names() {
	printf '%s\n' "${targets[@]/#/$1-}" | sed 's/$/.zip/'
}

function check_asset_names() {
	local tag=$1 expected
	expected=$({
		zip_names "$tag"
		echo SHA256SUMS
	} | jq -R . | jq -s .)
	jq -e --argjson expected "$expected" '
		[.assets[] | select(.size > 0) | .name] as $actual
		| ($expected - $actual | length) == 0
	' >/dev/null
}

function discover() (
	local listing pin
	listing=$(mktemp -d)
	trap 'rm -rf -- "$listing"' EXIT
	gh api --paginate "repos/$upstream/releases?per_page=100" \
		--jq '.[] | {tag_name, draft, prerelease, published_at}' | jq -s . >"$listing/upstream.json"
	gh api --paginate "repos/$repo/releases?per_page=100" \
		--jq '.[] | {tag_name, draft, assets: [.assets[] | {name, size, state}]}' | jq -s . >"$listing/local.json"
	pin=$(current_pin)
	jq -cn --slurpfile upstream "$listing/upstream.json" --slurpfile local "$listing/local.json" --arg pin "$pin" \
		--arg bootstrap "$bootstrap" --argjson targets "$(printf '%s\n' "${targets[@]}" | jq -R . | jq -s .)" '
		def version: ltrimstr("panvk-kbase-v") | split("-")[0] | split(".") | map(tonumber);
		def driver: test("^panvk-kbase-v[0-9]+\\.[0-9]+\\.[0-9]+(-[a-zA-Z0-9]+([.-][a-zA-Z0-9]+)*)?$");
		($local[0] | map(select(.draft | not))) as $ours
		| ($upstream[0]
			| map(select((.draft | not) and (.tag_name | driver)))
			| map(select((.tag_name | version) >= ($bootstrap | version)))
			| sort_by(.published_at)
			| map(. as $release
				| ([$targets[] | $release.tag_name + "-" + . + ".zip"] + ["SHA256SUMS"]) as $expected
				| . + {complete: any($ours[];
					.tag_name == $release.tag_name and
					($expected - [.assets[] | select(.state == "uploaded" and .size > 0) | .name] | length) == 0)})) as $releases
		| ($releases | map(select(.complete and (.prerelease | not) and
			(.tag_name | test("^panvk-kbase-v[0-9]+\\.[0-9]+\\.[0-9]+$"))))
			| max_by(.tag_name | version)) as $promotion
		| [$releases[] | select(.complete | not) | .tag_name]
			+ [ $promotion | select(. != null and (.tag_name | version) > ($pin | version)) | .tag_name ]
	'
)

function resolve() {
	local tag=$1 publish=$2 replace=$3 upstream_release local_release complete=false prerelease
	[[ "$tag" =~ ^panvk-kbase-v[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9]+([.-][a-zA-Z0-9]+)*)?$ ]]
	upstream_release=$(gh api "repos/$upstream/releases/tags/$tag")
	prerelease=$(jq -er 'select(.draft | not) | .prerelease | tostring' <<<"$upstream_release")
	if [[ "$publish" == true && "$replace" != true ]] &&
		local_release=$(gh release view "$tag" --repo "$repo" --json isDraft,assets 2>/dev/null) &&
		jq -e '.isDraft | not' >/dev/null <<<"$local_release" &&
		check_asset_names "$tag" <<<"$local_release"; then
		complete=true
	fi
	printf 'tag=%s\nprerelease=%s\ncomplete=%s\npublish=%s\n' "$tag" "$prerelease" "$complete" "$publish"
}

function verify_assets() (
	local tag=$1 check
	local -a assets
	check=$(mktemp -d)
	trap 'rm -rf -- "$check"' EXIT
	gh release download "$tag" --repo "$repo" --dir "$check" --pattern "$tag-*.zip" --pattern SHA256SUMS
	cd "$check"
	mapfile -t assets < <(zip_names "$tag" | sort)
	diff -u <(printf '%s\n' "${assets[@]}") <(awk '{print $2}' SHA256SUMS | sort)
	sha256sum --strict --check SHA256SUMS
)

function publish_release() (
	local tag=$1 prerelease=$2 artifact_dir=$3 replace=$4 release_json asset existing latest=true
	local -a release_flags=() assets uploads=()
	mapfile -t assets < <(zip_names "$tag")
	cd "$artifact_dir"
	existing=$(mktemp -d)
	trap 'rm -rf -- "$existing"' EXIT

	if [[ "$prerelease" == true ]]; then
		release_flags=(--prerelease)
		latest=false
	fi
	if ! release_json=$(gh release view "$tag" --repo "$repo" --json isDraft,assets 2>/dev/null); then
		gh release create "$tag" --repo "$repo" --target "$GITHUB_SHA" --draft \
			"${release_flags[@]}" --title "PanVK-kbase ${tag#panvk-kbase-v}" \
			--notes "Built from [$tag](https://github.com/$upstream/releases/tag/$tag). Linux guests require glibc 2.36 or newer. AArch64 and ARM32 builds are provided."
		uploads=("${assets[@]}")
	elif [[ "$replace" == true ]]; then
		uploads=("${assets[@]}")
	else
		# Routine release checks only repair missing files, keeping existing builds.
		if jq -e '.isDraft | not' >/dev/null <<<"$release_json" && check_asset_names "$tag" <<<"$release_json"; then
			verify_assets "$tag"
			return
		fi
		for asset in "${assets[@]}"; do
			if jq -e --arg name "$asset" '.assets | any(.name == $name and .size > 0)' >/dev/null <<<"$release_json"; then
				gh release download "$tag" --repo "$repo" --dir "$existing" --pattern "$asset"
				cp "$existing/$asset" "$asset"
			else
				uploads+=("$asset")
			fi
		done
	fi
	for asset in "${assets[@]}"; do
		[[ -s "$asset" ]] || {
			echo "Missing or empty driver: $asset" >&2; return 1
		}
	done
	sha256sum "${assets[@]}" >SHA256SUMS

	if ((${#uploads[@]} > 0)); then
		gh release upload "$tag" --repo "$repo" --clobber "${uploads[@]}"
	fi
	gh release upload "$tag" --repo "$repo" --clobber SHA256SUMS
	verify_assets "$tag"
	gh release edit "$tag" --repo "$repo" --draft=false --latest="$latest" --prerelease="$prerelease"
)

function promote() {
	local tag=$1 branch=$2 version=${1#panvk-kbase-v} pin attempt
	[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 0
	verify_assets "$tag"
	git config user.name 'github-actions[bot]'
	git config user.email '41898282+github-actions[bot]@users.noreply.github.com'
	for attempt in 1 2 3; do
		git fetch --no-tags origin "$branch"
		git checkout --detach FETCH_HEAD
		pin=$(current_pin)
		[[ "$pin" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
		if [[ "$version" == "$pin" ]] || printf '%s\n' "$version" "$pin" | sort -V -C; then
			return 0
		fi
		sed -i "s/^PANVK_KBASE_VERSION=\"[0-9.]*\"$/PANVK_KBASE_VERSION=\"$version\"/" enable-hw-acceleration
		git add enable-hw-acceleration
		git commit -m "bump(panvk-kbase): $version"
		if git push origin "HEAD:refs/heads/$branch"; then
			return 0
		fi
		echo "PanVK pin push attempt $attempt failed. Checking the remote branch again." >&2
	done
	return 1
}

case "$1" in
discover) discover ;;
resolve) resolve "$2" "$3" "${4:-false}" ;;
publish) publish_release "$2" "$3" "$4" "${5:-false}" ;;
verify) verify_assets "$2" ;;
promote) promote "$2" "$3" ;;
pin) current_pin ;;
*) exit 2 ;;
esac
