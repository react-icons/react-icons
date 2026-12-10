#!/usr/bin/env bash
# Registers brand-new release-target packages on npm from a maintainer's
# local machine, so that CI can later stage real releases with OIDC trusted
# publishing. Granular access tokens are not used and not required.
#
# For every unregistered target package this script:
#   1. packs a minimal `0.0.0-bootstrap` manifest from a temporary directory
#   2. creates the package with `npm stage publish`
#      (npm publishes a public `0.0.0-stage` placeholder and keeps the
#      bootstrap version staged but hidden)
#   3. configures the OIDC trusted publisher with `npm trust github`
#      (stage publish permission only; 2FA prompt)
#   4. rejects the staged `0.0.0-bootstrap` version so it can never be
#      approved by accident (the package and placeholder remain)
#
# Already-registered packages are skipped, so the script can be re-run safely.
# A newly created trusted publisher configuration must complete its first
# successful publish within 2 days or it expires: push the release tag soon
# after bootstrapping, see docs/releasing.md.
#
# Usage: bootstrap-npm-package.sh [--dry-run] [<package-name>...]
# Requires: npm 11.15.0+, an interactive terminal for 2FA prompts.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

registry_base="${NPM_REGISTRY_BASE:-https://registry.npmjs.org}"
bootstrap_version="0.0.0-bootstrap"
dry_run=false
declare -a requested=()
declare -a available=()
declare -a targets=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      dry_run=true
      shift
      ;;
    -h | --help)
      grep '^#' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    -*)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
    *)
      requested+=("$1")
      shift
      ;;
  esac
done

require_npm_version() {
  local npm_version major minor
  npm_version=$(npm --version)
  major=${npm_version%%.*}
  minor=$(node -e 'const v = process.argv[1].split(`.`); console.log(v[1])' "$npm_version")
  if [[ $major -lt 11 || ($major -eq 11 && $minor -lt 15) ]]; then
    echo "npm $npm_version is too old; staged publishing and trusted publishers need npm 11.15.0+" >&2
    exit 1
  fi
}

check_authentication() {
  local user
  if ! user=$(npm whoami 2> /dev/null); then
    echo "Not logged in to npm. Run \`npm login\` first (a browser session is enough; no access token is needed)." >&2
    exit 1
  fi
  echo "Logged in to npm as $user"
}

registry_status() {
  local encoded_name response
  encoded_name=$(node -e 'process.stdout.write(encodeURIComponent(process.argv[1]))' "$1")
  # (Status is the last output line: --retry + -o /dev/null + --write-out
  # loses the code on retried 5xx responses; `|| response=...` covers
  # transport-level failures under set -e.)
  response=$(curl --silent --show-error --location --retry 3 --retry-delay 1 --write-out '\n%{http_code}' \
    "$registry_base/$encoded_name") || response=$'\n000'
  printf '%s\n' "${response##*$'\n'}"
}

while IFS=$'\t' read -r name _; do
  available+=("$name")
done < <(misc/list-release-targets.sh)

if [[ ${#requested[@]} -eq 0 ]]; then
  targets=("${available[@]}")
else
  for name in "${requested[@]}"; do
    found=false
    for candidate in "${available[@]}"; do
      if [[ "$name" == "$candidate" ]]; then
        found=true
        break
      fi
    done
    if [[ "$found" != true ]]; then
      echo "Refusing to register '$name': it is not a release-target package of this repository." >&2
      echo "Release targets (misc/list-release-targets.sh):" >&2
      printf ' - %s\n' "${available[@]}" >&2
      exit 1
    fi
    targets+=("$name")
  done
fi

require_npm_version
check_authentication

unregistered=()
for package_name in "${targets[@]}"; do
  status=$(registry_status "$package_name")
  case "$status" in
    200) echo "Already registered: $package_name" ;;
    404) unregistered+=("$package_name") ;;
    000)
      echo "Could not reach $registry_base while checking $package_name (connection failure)." >&2
      exit 1
      ;;
    *)
      echo "Unexpected registry response for $package_name: HTTP $status" >&2
      exit 1
      ;;
  esac
done

if [[ ${#unregistered[@]} -eq 0 ]]; then
  echo "Nothing to bootstrap: every release-target package is already registered."
  exit 0
fi

echo
echo "Packages to bootstrap:"
printf ' - %s\n' "${unregistered[@]}"
echo
echo "For each package: stage a $bootstrap_version manifest, configure the GitHub"
echo "Actions trusted publisher (stage publish only), then reject the bootstrap"
echo "stage. You may be prompted for your 2FA code."
echo

if [[ "$dry_run" == true ]]; then
  echo "Dry run: no changes were made."
  exit 0
fi

bootstrap_package() {
  # NOTE: this function runs in a condition context (`if bootstrap_package`),
  # which suspends `set -e`; every fallible step must be handled explicitly.
  local package_name=$1
  local temp_dir tarball_json tarball stage_json stage_id

  echo "== Bootstrapping $package_name"

  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN

  if ! node -e '
    const fs = require(`node:fs`);
    fs.writeFileSync(process.argv[1], JSON.stringify({
      name: process.argv[2],
      version: process.argv[3],
    }, null, 2) + `\n`);
  ' "$temp_dir/package.json" "$package_name" "$bootstrap_version"; then
    echo "Could not create the bootstrap manifest for $package_name." >&2
    return 1
  fi

  if ! tarball_json=$(npm pack --json --pack-destination "$temp_dir" "$temp_dir"); then
    echo "npm pack failed for $package_name (see output above)." >&2
    return 1
  fi
  tarball=$(printf '%s\n' "$tarball_json" | node -e '
    let input = ``;
    process.stdin.on(`data`, chunk => input += chunk);
    process.stdin.on(`end`, () => {
      let parsed;
      try {
        parsed = JSON.parse(input);
      } catch {}
      if (!Array.isArray(parsed) || !parsed[0] || typeof parsed[0].filename !== `string`) {
        console.error(`Failed to parse npm pack output`);
        process.exit(1);
      }
      console.log(parsed[0].filename);
    });
  ') || {
    echo "Could not read the tarball name produced by npm pack for $package_name." >&2
    return 1
  }

  if ! stage_json=$(npm stage publish "$temp_dir/$tarball" --access public --tag bootstrap --json); then
    echo "npm stage publish failed for $package_name (see output above)." >&2
    echo "If the version was staged before, reject it with: npm stage list $package_name" >&2
    return 1
  fi
  stage_id=$(printf '%s\n' "$stage_json" | node -e '
    let input = ``;
    process.stdin.on(`data`, chunk => input += chunk);
    process.stdin.on(`end`, () => {
      let parsed;
      try {
        parsed = JSON.parse(input);
      } catch {}
      if (parsed && typeof parsed.stageId === `string` && parsed.stageId) {
        console.log(parsed.stageId);
        return;
      }
      console.error(`Failed to parse npm stage publish output`);
      process.exit(1);
    });
  ') || {
    echo "Could not read the stage id for $package_name (the stage may still exist on npm; check it with npm stage list $package_name)." >&2
    return 1
  }
  echo "Staged $package_name@$bootstrap_version (stage id: $stage_id)"

  echo "Configuring trusted publisher for $package_name"
  if ! npm trust github "$package_name" \
      --repo react-icons/react-icons \
      --file nodejs.yml \
      --allow-stage-publish \
      --yes; then
    echo "Trusted publisher setup failed for $package_name (see output above)." >&2
    echo "Configure it manually with:" >&2
    echo "  npm trust github $package_name --repo react-icons/react-icons --file nodejs.yml --allow-stage-publish --yes" >&2
    return 1
  fi

  echo "Rejecting bootstrap stage $stage_id (the package and its 0.0.0-stage placeholder remain)"
  if ! npm stage reject "$stage_id"; then
    echo "Could not reject stage $stage_id automatically." >&2
    echo "Reject it later with: npm stage list $package_name && npm stage reject $stage_id" >&2
    echo "It must never be approved; see docs/releasing.md." >&2
    return 1
  fi

  echo "Bootstrapped $package_name:"
  echo "  - trusted publisher: stage publish only, expires if no successful publish happens within 2 days"
  echo "  - push the release tag within 2 days to validate the configuration"
  echo "  - after the first approved release, check that the 'latest' dist-tag does not point at 0.0.0-stage"
  return 0
}

succeeded=()
failed=()
for package_name in "${unregistered[@]}"; do
  if bootstrap_package "$package_name"; then
    succeeded+=("$package_name")
  else
    failed+=("$package_name")
  fi
  echo
done

echo "Bootstrapped: ${#succeeded[@]}"
echo "Failed:       ${#failed[@]}"
if [[ ${#failed[@]} -gt 0 ]]; then
  printf ' - %s\n' "${failed[@]}"
  echo "Re-run this script (or misc/set-trusted-publisher.sh) after fixing the failures."
  exit 1
fi
