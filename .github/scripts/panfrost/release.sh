#!/usr/bin/env bash
set -euo pipefail

upstream=anZxKr/mali-panfrost
bootstrap=1.4.0
default_tag=v1.4.0-kbase-egl
tag_prefix=panfrost-kbase-
repo=${GITHUB_REPOSITORY:?}
targets=(termux-aarch64 termux-arm linux-glibc-aarch64 linux-glibc-armhf)

function normalize_upstream_tag() {
	printf '%s\n' "${1#"$tag_prefix"}"
}

function to_release_tag() {
	printf '%s%s\n' "$tag_prefix" "$(normalize_upstream_tag "$1")"
}

function current_pin() {
	local pin=""
	if [[ -f enable-hw-acceleration ]]; then
		pin=$(sed -n 's/^PANFROST_KBASE_VERSION="\([^"]*\)"$/\1/p' enable-hw-acceleration | head -n 1)
	fi
	if [[ -n "$pin" ]]; then
		printf '%s\n' "$pin"
	else
		printf '%s\n' "$default_tag"
	fi
}

function has_installer_pin() {
	[[ -f enable-hw-acceleration ]] && grep -q '^PANFROST_KBASE_VERSION=' enable-hw-acceleration
}

function zip_names() {
	local release_tag
	release_tag=$(to_release_tag "$1")
	printf '%s\n' "${targets[@]/#/$release_tag-}" | sed 's/$/.zip/'
}

function check_asset_names() {
	local release_tag=$1 expected
	expected=$({
		zip_names "$release_tag"
		echo SHA256SUMS
	} | jq -R . | jq -s .)
	jq -e --argjson expected "$expected" '
		[.assets[] | select(.size > 0) | .name] as $actual
		| ($expected - $actual | length) == 0
	' >/dev/null
}

function discover() (
	local listing pin has_pin=false
	listing=$(mktemp -d)
	trap 'rm -rf -- "$listing"' EXIT
	gh api --paginate "repos/$upstream/releases?per_page=100" \
		--jq '.[] | {tag_name, draft, prerelease, published_at}' | jq -s . >"$listing/upstream.json"
	gh api --paginate "repos/$repo/releases?per_page=100" \
		--jq '.[] | {tag_name, draft, assets: [.assets[] | {name, size, state}]}' | jq -s . >"$listing/local.json"
	pin=$(current_pin)
	if has_installer_pin; then
		has_pin=true
	fi
	jq -cn --slurpfile upstream "$listing/upstream.json" --slurpfile local "$listing/local.json" \
		--arg pin "$pin" --argjson has_pin "$has_pin" \
		--arg bootstrap "$bootstrap" --arg prefix "$tag_prefix" \
		--argjson targets "$(printf '%s\n' "${targets[@]}" | jq -R . | jq -s .)" '
		def version: ltrimstr("v") | split("-")[0] | split(".") | map(tonumber);
		def driver: test("^v[0-9]+\\.[0-9]+\\.[0-9]+(-[a-zA-Z0-9]+([.-][a-zA-Z0-9]+)*)?$");
		($local[0] | map(select(.draft | not))) as $ours
		| ($upstream[0]
			| map(select((.draft | not) and (.tag_name | driver)))
			| map(select((.tag_name | version) >= ($bootstrap | version)))
			| sort_by(.published_at)
			| map(. as $release
				| ($prefix + $release.tag_name) as $rel_tag
				| ([$targets[] | $rel_tag + "-" + . + ".zip"] + ["SHA256SUMS"]) as $expected
				| . + {complete: any($ours[];
					.tag_name == $rel_tag and
					($expected - [.assets[] | select(.state == "uploaded" and .size > 0) | .name] | length) == 0)})) as $releases
		| ($releases | map(select(.complete and (.prerelease | not))) | max_by(.tag_name | version)) as $promotion
		| [$releases[] | select(.complete | not) | .tag_name]
			+ [ $promotion | select($has_pin and . != null and (.tag_name | version) > ($pin | version)) | .tag_name ]
	'
)

function resolve() {
	local upstream_tag release_tag publish=$2 replace=$3 upstream_release local_release complete=false prerelease
	upstream_tag=$(normalize_upstream_tag "$1")
	[[ "$upstream_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9]+([.-][a-zA-Z0-9]+)*)?$ ]]
	release_tag=$(to_release_tag "$upstream_tag")
	upstream_release=$(gh api "repos/$upstream/releases/tags/$upstream_tag")
	prerelease=$(jq -er 'select(.draft | not) | .prerelease | tostring' <<<"$upstream_release")
	if [[ "$publish" == true && "$replace" != true ]] &&
		local_release=$(gh release view "$release_tag" --repo "$repo" --json isDraft,assets 2>/dev/null) &&
		jq -e '.isDraft | not' >/dev/null <<<"$local_release" &&
		check_asset_names "$release_tag" <<<"$local_release"; then
		complete=true
	fi
	printf 'tag=%s\nrelease_tag=%s\nprerelease=%s\ncomplete=%s\npublish=%s\n' \
		"$upstream_tag" "$release_tag" "$prerelease" "$complete" "$publish"
}

function verify_assets() (
	local release_tag check
	local -a assets
	release_tag=$(to_release_tag "$1")
	check=$(mktemp -d)
	trap 'rm -rf -- "$check"' EXIT
	gh release download "$release_tag" --repo "$repo" --dir "$check" --pattern "$release_tag-*.zip" --pattern SHA256SUMS
	cd "$check"
	mapfile -t assets < <(zip_names "$release_tag" | sort)
	diff -u <(printf '%s\n' "${assets[@]}") <(awk '{print $2}' SHA256SUMS | sort)
	sha256sum --strict --check SHA256SUMS
)

function release_notes() {
	local upstream_tag=$1
	cat <<EOF
Built from [$upstream_tag](https://github.com/$upstream/releases/tag/$upstream_tag).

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

function publish_release() (
	local upstream_tag release_tag prerelease=$2 artifact_dir=$3 replace=$4 release_json asset existing latest=true
	local -a release_flags=() assets uploads=()
	upstream_tag=$(normalize_upstream_tag "$1")
	release_tag=$(to_release_tag "$upstream_tag")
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
			"${release_flags[@]}" --title "Panfrost-kbase ${upstream_tag#v}" \
			--notes "$(release_notes "$upstream_tag")"
		uploads=("${assets[@]}")
	elif [[ "$replace" == true ]]; then
		uploads=("${assets[@]}")
	else
		# Routine release checks only repair missing files, keeping existing builds.
		if jq -e '.isDraft | not' >/dev/null <<<"$release_json" && check_asset_names "$release_tag" <<<"$release_json"; then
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
			echo "Missing or empty driver: $asset" >&2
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
	local upstream_tag release_tag branch=$2 pin attempt
	upstream_tag=$(normalize_upstream_tag "$1")
	release_tag=$(to_release_tag "$upstream_tag")
	has_installer_pin || return 0
	verify_assets "$release_tag"
	git config user.name 'github-actions[bot]'
	git config user.email '41898282+github-actions[bot]@users.noreply.github.com'
	for attempt in 1 2 3; do
		git fetch --no-tags origin "$branch"
		git checkout --detach FETCH_HEAD
		has_installer_pin || return 0
		pin=$(current_pin)
		if [[ "$upstream_tag" == "$pin" ]] ||
			printf '%s\n' "${upstream_tag#v}" "${pin#v}" | sed 's/-.*//' | sort -V -C; then
			return 0
		fi
		sed -i "s/^PANFROST_KBASE_VERSION=\"[^\"]*\"$/PANFROST_KBASE_VERSION=\"$upstream_tag\"/" enable-hw-acceleration
		git add enable-hw-acceleration
		git commit -m "bump(panfrost-kbase): ${upstream_tag#v}"
		if git push origin "HEAD:refs/heads/$branch"; then
			return 0
		fi
		echo "Panfrost pin push attempt $attempt failed. Checking the remote branch again." >&2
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
