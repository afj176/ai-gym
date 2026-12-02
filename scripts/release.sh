#!/bin/bash
# The steps of a release that are more than a build; .github/workflows/release.yml runs them.
#
#   scripts/release.sh plan <commit> [auto|patch|minor|major]
#       Works out the next version from the merged pull requests since the last tag. Prints version=X.Y.Z, or
#       version= when there is nothing to release. Changes nothing.
#   scripts/release.sh verify <version> <folder>
#       Checks that every package is there and that each stable-named copy matches, and writes SHA256SUMS.txt.
#   scripts/release.sh publish <version> <folder> <commit>
#       Uploads to a draft, pushes the tag, then makes the release public.
set -euo pipefail
cd "$(dirname "$0")/.."
APP=AiGym
REPO="${GITHUB_REPOSITORY:-afj176/ai-gym}"

last_tag() { git tag --list 'v*' --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sed -n 1p || true; }
output() { echo "$1"; if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "$1" >> "$GITHUB_OUTPUT"; fi; }

# Numbers of the pull requests that brought in the commits of a range: GitHub's record of each commit, and the number in
# its message, because the record can appear late.
pulls() {
  local commit found
  for commit in $(git rev-list --first-parent "$1"); do
    found="$(gh api "repos/$REPO/commits/$commit/pulls" --jq '.[].number')" || return 1
    printf '%s\n' "$found"
    git log -1 --format=%s "$commit" | sed -nE 's/^Merge pull request #([0-9]+) .*/\1/p; s/.*\(#([0-9]+)\)$/\1/p'
  done | sed '/^$/d' | sort -un
}

# The move one pull request asks for: none, patch, minor or major.
move_of() {
  local labels
  labels="$(gh api "repos/$REPO/pulls/$1" --jq 'if .merged_at != null and .base.ref == "main" then ([.labels[].name] | join(",")) else "release: skip" end')" || return 1
  case ",$labels," in
    *",release: skip,"*) echo 0 ;;
    *",release: major,"*) echo 3 ;;
    *",release: minor,"*) echo 2 ;;
    *) echo 1 ;;
  esac
}

plan() {
  local commit="$1" part="${2:-auto}" last range numbers number move largest=0
  last="$(last_tag)"
  [ -n "$last" ] || { echo "No version tag was found; a full clone is needed." >&2; exit 1; }
  range="$last..$commit"
  if [ "$part" = auto ]; then
    if [ -z "$(git rev-list "$range")" ]; then echo "$commit is already in $last."; output "version="; return; fi
    numbers="$(pulls "$range")"
    for number in $numbers; do
      move="$(move_of "$number")"
      echo "#$number: $(echo "none patch minor major" | cut -d' ' -f$((move + 1)))"
      if [ "$move" -gt "$largest" ]; then largest="$move"; fi
    done
    if [ "$largest" = 0 ]; then echo "Nothing to release since $last."; output "version="; return; fi
    part="$(echo "patch minor major" | cut -d' ' -f"$largest")"
  fi
  output "version=$(bash scripts/version.sh next "${last#v}" "$part")"
}

verify() {
  local version="$1" folder="$2" kind missing=0
  for kind in Setup-x64.exe win-x64.zip macOS.zip linux.tar.gz macOS.dmg; do
    if [ "$kind" = macOS.dmg ] && [ ! -e "$folder/$APP-$kind" ] && [ ! -e "$folder/$APP-$version-$kind" ]; then
      echo "No disk image; the macOS zip is there." >&2; continue
    fi
    if [ ! -s "$folder/$APP-$version-$kind" ]; then echo "Missing: $APP-$version-$kind" >&2; missing=1; continue; fi
    cmp -s "$folder/$APP-$version-$kind" "$folder/$APP-$kind" || { echo "$APP-$kind is not the same file as $APP-$version-$kind" >&2; missing=1; }
  done
  [ "$missing" = 0 ] || exit 1
  (cd "$folder" && rm -f SHA256SUMS.txt && sha256sum -- * > ../SHA256SUMS.tmp && mv ../SHA256SUMS.tmp SHA256SUMS.txt && cat SHA256SUMS.txt)
}

publish() {
  local version="$1" folder="$2" commit="$3" tag="v$1" state
  (cd "$folder" && sha256sum --quiet -c SHA256SUMS.txt)
  state="$(gh api --paginate "repos/$REPO/releases" --jq ".[] | select(.tag_name == \"$tag\") | if .draft then \"draft\" else \"public\" end")"
  case "$state" in *public*) echo "$tag is already published." >&2; exit 1 ;; esac
  # A draft from an earlier attempt of this run is started again.
  if [ -n "$state" ]; then gh release delete "$tag" --repo "$REPO" --yes; fi

  # The tag holds exactly what was built: this commit with the version set.
  git switch -q --detach "$commit"
  bash scripts/version.sh set "$version" >/dev/null
  git config user.name "github-actions[bot]"
  git config user.email "41898283+github-actions[bot]@users.noreply.github.com"
  git diff --quiet || git commit -qam "Version $version" -m "Built from ${commit}."
  if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
    # Only a retry of this same release may find its tag there.
    git diff --quiet "$tag" HEAD || { echo "$tag already exists with other content." >&2; exit 1; }
  else
    git tag -a "$tag" -m "AI Gym $version"
  fi

  # The files go up while it is still a draft, so the website never links to a release without its downloads.
  gh release create "$tag" --repo "$REPO" --draft --title "$APP $version" --generate-notes --target "$commit" "$folder"/*
  git push origin "refs/tags/$tag"
  gh release edit "$tag" --repo "$REPO" --draft=false --latest --verify-tag
  echo "### AI Gym $version" >> "${GITHUB_STEP_SUMMARY:-/dev/stdout}"
}

case "${1:-}" in
  plan) plan "${2:?commit}" "${3:-auto}" ;;
  verify) verify "${2:?version}" "${3:?folder}" ;;
  publish) publish "${2:?version}" "${3:?folder}" "${4:?commit}" ;;
  *) sed -n '2,11p' "$0" >&2; exit 1 ;;
esac
