#!/usr/bin/env bash
# Stages every release-target package on npm via OIDC trusted publishing
# (staged publishing). Intended for the CI release workflow.
#
# Per package:
#   - already published on the registry  -> skipped
#   - not published                      -> `npm stage publish` (OIDC)
#
# The script stages as many packages as possible before failing, then prints a
# summary and exits non-zero when any package could not be staged. Re-running
# is safe: published versions are always skipped. Versions that were staged
# but not approved yet are not visible through the public registry API; if
# re-staging them fails, approve (or reject) the existing stage in the npm web
# UI first, see docs/releasing.md.
#
# Environment:
#   NPM_DIST_TAG       required; dist-tag to stage with (e.g. latest / beta)
#   NPM_REGISTRY_BASE  registry base URL (default: https://registry.npmjs.org)
#   RELEASE_TAG        optional; release tag shown in the step summary
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

registry_base="${NPM_REGISTRY_BASE:-https://registry.npmjs.org}"
dist_tag="${NPM_DIST_TAG:?NPM_DIST_TAG is required (e.g. latest or the prerelease channel)}"

staged=()
published=()
failed=()

check_registry() {
  # GET <registry>/<name>/<version>; prints the HTTP status code.
  # (Status is the last output line: --retry + -o /dev/null + --write-out
  # loses the code on retried 5xx responses.)
  local encoded_name encoded_version response
  encoded_name=$(node -e 'process.stdout.write(encodeURIComponent(process.argv[1]))' "$1")
  encoded_version=$(node -e 'process.stdout.write(encodeURIComponent(process.argv[1]))' "$2")
  response=$(curl --silent --show-error --location --retry 3 --retry-delay 1 --write-out '\n%{http_code}' \
    "$registry_base/$encoded_name/$encoded_version") || response=$'\n000'
  printf '%s\n' "${response##*$'\n'}"
}

stage_package() {
  local package_dir=$1
  local package_json="$package_dir/package.json"
  local package_name package_version status package_tgz stage_out stage_id

  package_name=$(node -e 'console.log(require(`./${process.argv[1]}`).name)' "$package_json")
  package_version=$(node -e 'console.log(require(`./${process.argv[1]}`).version)' "$package_json")

  status=$(check_registry "$package_name" "$package_version")
  case "$status" in
    200)
      echo "Skipping $package_name@$package_version: already published"
      published+=("$package_name@$package_version")
      return
      ;;
    404) ;;
    000)
      echo "::error title=npm registry unreachable::connection to $registry_base failed while checking $package_name"
      exit 1
      ;;
    *)
      echo "::error title=npm registry lookup failed::$package_name@$package_version returned HTTP $status"
      exit 1
      ;;
  esac

  package_tgz=$(find "$package_dir" -maxdepth 1 -name '*.tgz' -print -quit)
  if [[ -z "$package_tgz" ]]; then
    echo "::error title=Package artifact missing::No tarball found for $package_name@$package_version"
    exit 1
  fi

  echo "Staging $package_name@$package_version with dist-tag $dist_tag"
  stage_out=$(mktemp)
  if ! env --unset=NODE_AUTH_TOKEN npm stage publish "$package_tgz" \
      --access public --provenance --tag "$dist_tag" --json > "$stage_out"; then
    cat "$stage_out" >&2
    rm -f "$stage_out"
    echo "::error title=npm stage publish failed::$package_name@$package_version was not staged (see log above; if the version is already staged, approve or reject it on npmjs.com and re-run)"
    failed+=("$package_name@$package_version")
    return
  fi

  stage_id=$(node -e '
    let input = ``;
    process.stdin.on(`data`, chunk => input += chunk);
    process.stdin.on(`end`, () => {
      try {
        const parsed = JSON.parse(input);
        if (typeof parsed.stageId === `string` && parsed.stageId) {
          console.log(parsed.stageId);
        }
      } catch {
        console.error(`Failed to parse npm stage publish JSON output`);
        process.exit(1);
      }
    });
  ' < "$stage_out") || {
    rm -f "$stage_out"
    echo "::error title=Unparseable npm output::could not read the stage id for $package_name@$package_version"
    failed+=("$package_name@$package_version")
    return
  }
  rm -f "$stage_out"

  if [[ -n "$stage_id" ]]; then
    echo "Staged $package_name@$package_version (stage id: $stage_id)"
    staged+=("$package_name@$package_version (stage id: $stage_id)")
  else
    echo "Staged $package_name@$package_version (no stage id returned)"
    staged+=("$package_name@$package_version")
  fi
}

while IFS=$'\t' read -r _ package_dir; do
  stage_package "$package_dir"
done < <(misc/list-release-targets.sh)

echo
echo "Staged:    ${#staged[@]}"
echo "Published: ${#published[@]} (skipped)"
echo "Failed:    ${#failed[@]}"
if [[ ${#failed[@]} -gt 0 ]]; then
  printf ' - %s\n' "${failed[@]}"
fi

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "## npm Staged Publishing"
    echo
    if [[ -n "${RELEASE_TAG:-}" ]]; then
      echo "Release \`$RELEASE_TAG\` staged with dist-tag \`$dist_tag\` via OIDC trusted publishing."
      echo
    fi
    echo "| Status | Packages |"
    echo "| --- | ---: |"
    echo "| Staged, awaiting approval | ${#staged[@]} |"
    echo "| Already published (skipped) | ${#published[@]} |"
    if [[ ${#failed[@]} -gt 0 ]]; then
      echo "| **Failed** | ${#failed[@]} |"
    fi
    echo
    if [[ ${#failed[@]} -gt 0 ]]; then
      echo "### Failed packages"
      echo
      printf ' - %s\n' "${failed[@]}"
      echo
      echo "Fix the cause, then re-run this workflow. Published versions are skipped on re-run."
      echo
    fi
    echo "### Next steps"
    echo
    echo "1. Sign in on [npmjs.com](https://www.npmjs.com) with a maintainer account and approve the staged versions (batch approval supports up to 100 versions per batch)."
    if [[ -n "${RELEASE_TAG:-}" && -n "${GITHUB_SERVER_URL:-}" && -n "${GITHUB_REPOSITORY:-}" ]]; then
      echo "2. Once every package is published, run the [Finalize npm release]($GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/workflows/finalize-release.yml) workflow with tag \`$RELEASE_TAG\` to publish the GitHub release."
    else
      echo "2. Once every package is published, run the **Finalize npm release** workflow with this release tag to publish the GitHub release."
    fi
    echo
    echo "The GitHub release stays a draft until the finalize workflow publishes it."
  } >> "$GITHUB_STEP_SUMMARY"
fi

if [[ ${#failed[@]} -gt 0 ]]; then
  exit 1
fi
