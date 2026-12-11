#!/usr/bin/env bash
# Fails when any release-target package is not registered on the npm registry.
# New packages must be bootstrapped locally with misc/bootstrap-npm-package.sh
# before the release tag is pushed, because staged publishing via OIDC can only
# stage versions of packages that already exist on the registry.
#
# Environment:
#   NPM_REGISTRY_BASE  registry base URL to query (default: https://registry.npmjs.org)
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

registry_base="${NPM_REGISTRY_BASE:-https://registry.npmjs.org}"

unregistered=()
while IFS=$'\t' read -r package_name _; do
  encoded_name=$(node -e 'process.stdout.write(encodeURIComponent(process.argv[1]))' "$package_name")
  # The status code is captured as the last line of the output: combining
  # --retry with -o /dev/null + --write-out loses the code on retried 5xx
  # responses (curl exits 23). `|| response=...` keeps transport-level
  # failures (000) from killing the script under set -e.
  response=$(curl --silent --show-error --location --retry 3 --retry-delay 1 --write-out '\n%{http_code}' \
    "$registry_base/$encoded_name") || response=$'\n000'
  status=${response##*$'\n'}

  case "$status" in
    200) ;;
    404) unregistered+=("$package_name") ;;
    000)
      echo "::error title=npm registry unreachable::connection to $registry_base failed while checking $package_name"
      exit 1
      ;;
    *)
      echo "::error title=npm registry lookup failed::$package_name returned HTTP $status"
      exit 1
      ;;
  esac
done < <(misc/list-release-targets.sh)

if [[ ${#unregistered[@]} -gt 0 ]]; then
  echo "The following ${#unregistered[@]} package(s) are not registered on npm yet:"
  printf ' - %s\n' "${unregistered[@]}"
  echo
  echo "Register them locally before pushing the release tag:"
  echo "  npm login"
  echo "  ./misc/bootstrap-npm-package.sh"
  echo
  echo "See docs/releasing.md for details."
  echo "::error title=Unregistered npm packages::${#unregistered[@]} package(s) must be bootstrapped with misc/bootstrap-npm-package.sh (see job log)"
  exit 1
fi

echo "All release-target packages are registered on npm."
