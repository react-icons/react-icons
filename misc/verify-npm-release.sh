#!/usr/bin/env bash
# Verifies that a release tag's packages are fully published on npm before the
# GitHub draft release may be published. Used by the finalize workflow.
#
# Checks, for every release-target package of the checked-out tag:
#   1. the target version exists on the registry (approved and published)
#   2. the release dist-tag points at the target version, or was moved to a
#      newer version by a subsequent release (reported as a warning)
#
# Exits non-zero listing every problem when either check fails. Never modifies
# dist-tags; a mismatch requires manual action by a maintainer.
#
# Usage: verify-npm-release.sh <git-tag> <npm-dist-tag>
# Environment:
#   NPM_REGISTRY_BASE  registry base URL (default: https://registry.npmjs.org)
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

tag="${1:?Usage: verify-npm-release.sh <git-tag> <npm-dist-tag>}"
dist_tag="${2:?Usage: verify-npm-release.sh <git-tag> <npm-dist-tag>}"
registry_base="${NPM_REGISTRY_BASE:-https://registry.npmjs.org}"

unpublished=()
mismatches=()

while IFS=$'\t' read -r package_name package_dir; do
  package_version=$(node -e 'console.log(require(`./${process.argv[1]}`).version)' "$package_dir/package.json")
  encoded_name=$(node -e 'process.stdout.write(encodeURIComponent(process.argv[1]))' "$package_name")
  encoded_version=$(node -e 'process.stdout.write(encodeURIComponent(process.argv[1]))' "$package_version")

  response=$(curl --silent --show-error --location --retry 3 --retry-delay 1 --write-out '\n%{http_code}' \
    "$registry_base/$encoded_name/$encoded_version") || response=$'\n000'
  status=${response##*$'\n'}
  case "$status" in
    200) ;;
    404)
      unpublished+=("$package_name@$package_version")
      continue
      ;;
    000)
      echo "::error title=npm registry unreachable::connection to $registry_base failed while checking $package_name"
      exit 1
      ;;
    *)
      echo "::error title=npm registry lookup failed::$package_name@$package_version returned HTTP $status"
      exit 1
      ;;
  esac

  # `--fail` turns HTTP errors into an empty response; combined with the
  # fallback below this also covers transport-level curl failures.
  dist_tags_json=$(curl --silent --show-error --location --retry 3 --retry-delay 1 --fail \
    "$registry_base/-/package/$encoded_name/dist-tags") || dist_tags_json=""
  if [[ -z "$dist_tags_json" ]]; then
    echo "::error title=dist-tags lookup failed::could not fetch dist-tags for $package_name@$package_version"
    exit 1
  fi
  verdict=$(node -e '
    // `node -e` puts the first user argument at process.argv[1]
    const [distTag, version] = process.argv.slice(1);
    let input = ``;
    process.stdin.on(`data`, chunk => input += chunk);
    process.stdin.on(`end`, () => {
      let distTags;
      try {
        distTags = JSON.parse(input);
      } catch {
        console.error(`Failed to parse dist-tags response`);
        process.exit(1);
      }
      const current = distTags[distTag];
      if (current === undefined) {
        console.log(`missing`);
        return;
      }
      if (current === version) {
        console.log(`ok`);
        return;
      }
      const parse = (v) => {
        const m = String(v).match(/^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$/);
        return m ? [Number(m[1]), Number(m[2]), Number(m[3]), m[4] ? m[4].split(`.`) : null] : null;
      };
      const compareIdentifiers = (a, b) => {
        const aNum = /^\d+$/.test(a);
        const bNum = /^\d+$/.test(b);
        if (aNum && bNum) {
          return Number(a) === Number(b) ? 0 : (Number(a) < Number(b) ? -1 : 1);
        }
        if (aNum) return -1;
        if (bNum) return 1;
        return a === b ? 0 : (a < b ? -1 : 1);
      };
      const compare = (a, b) => {
        const va = parse(a);
        const vb = parse(b);
        if (!va || !vb) return null;
        for (let i = 0; i < 3; i++) {
          if (va[i] !== vb[i]) return va[i] < vb[i] ? -1 : 1;
        }
        if (va[3] === null && vb[3] === null) return 0;
        if (va[3] === null) return 1;
        if (vb[3] === null) return -1;
        for (let i = 0; i < Math.max(va[3].length, vb[3].length); i++) {
          const ai = va[3][i];
          const bi = vb[3][i];
          if (ai === undefined) return -1;
          if (bi === undefined) return 1;
          const c = compareIdentifiers(ai, bi);
          if (c !== 0) return c;
        }
        return 0;
      };
      const order = compare(current, version);
      if (order === null) {
        console.log(`unparseable`);
      } else if (order > 0) {
        console.log(`moved ${current}`);
      } else {
        console.log(`mismatch ${current}`);
      }
    });
  ' "$dist_tag" "$package_version" <<< "$dist_tags_json")
  case "$verdict" in
    ok) ;;
    "moved "*) echo "Note: $package_name@$package_version is published but dist-tag $dist_tag has moved to ${verdict#moved } (released later; not an error)" ;;
    "mismatch "*) mismatches+=("$package_name@$package_version: dist-tag $dist_tag points at ${verdict#mismatch }, expected $package_version") ;;
    missing) mismatches+=("$package_name@$package_version: dist-tag $dist_tag is not set on npm") ;;
    *)
      echo "::error title=dist-tag check failed::could not evaluate dist-tag $dist_tag for $package_name@$package_version ($verdict)"
      exit 1
      ;;
  esac
done < <(misc/list-release-targets.sh)

if [[ ${#unpublished[@]} -gt 0 || ${#mismatches[@]} -gt 0 ]]; then
  echo
  echo "Release $tag cannot be finalized:"
  if [[ ${#unpublished[@]} -gt 0 ]]; then
    echo
    echo "Not published on npm (staged but unapproved, rejected, expired, or never staged):"
    printf ' - %s\n' "${unpublished[@]}"
  fi
  if [[ ${#mismatches[@]} -gt 0 ]]; then
    echo
    echo "Dist-tag inconsistencies (fix manually with npm dist-tag, do not re-run staging):"
    printf ' - %s\n' "${mismatches[@]}"
  fi
  exit 1
fi

echo "All release-target packages of $tag are published with consistent dist-tags."
