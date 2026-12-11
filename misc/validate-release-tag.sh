#!/usr/bin/env bash
# Validates a release tag (v?X.Y.Z or v?X.Y.Z-suffix) against lerna.json and
# every release-target package.json. Used by both the staging workflow and the
# finalize workflow. Emits npm-tag/prerelease outputs when GITHUB_OUTPUT is set.
set -euo pipefail

tag="${1:?Usage: validate-release-tag.sh <git-tag>}"
expected_version="${tag#v}"
semver_number='(0|[1-9][0-9]*)'
semver_identifier='(0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)'

if [[ "$tag" =~ ^v?${semver_number}\.${semver_number}\.${semver_number}-(${semver_identifier})(\.${semver_identifier})*$ ]]; then
  prerelease=true
  npm_tag=${BASH_REMATCH[4]}
elif [[ "$tag" =~ ^v?${semver_number}\.${semver_number}\.${semver_number}$ ]]; then
  prerelease=false
  npm_tag=latest
else
  echo "::error title=Invalid release tag::$tag must use the v?X.Y.Z or v?X.Y.Z-suffix format"
  exit 1
fi

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    echo "prerelease=$prerelease"
    echo "npm-tag=$npm_tag"
  } >> "$GITHUB_OUTPUT"
fi

lerna_version=$(node -e 'console.log(require("./lerna.json").version)')
if [[ "$lerna_version" != "$expected_version" ]]; then
  echo "::error title=Release version mismatch::Tag $tag does not match lerna version $lerna_version"
  exit 1
fi

for package_json in \
  generated-packages/*/package.json \
  generated-packages-files/*/package.json \
  packages/_react-icons_all/package.json; do
  package_name=$(node -e 'console.log(require(`./${process.argv[1]}`).name)' "$package_json")
  package_version=$(node -e 'console.log(require(`./${process.argv[1]}`).version)' "$package_json")
  if [[ "$package_version" != "$expected_version" ]]; then
    echo "::error title=Package version mismatch::$package_name is $package_version but tag $tag requires $expected_version"
    exit 1
  fi
done

printf 'Release tag %s (dist-tag: %s, prerelease: %s) matches all package versions\n' "$tag" "$npm_tag" "$prerelease"
