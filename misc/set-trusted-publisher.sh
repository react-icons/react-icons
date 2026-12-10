#!/usr/bin/env bash
# Configures the npm OIDC trusted publisher (GitHub Actions, workflow
# nodejs.yml, stage-publish permission only) for every release-target package,
# or only for the packages named as arguments.
#
# Per package:
#   - not registered on npm          -> reported, skipped (register it with
#                                       misc/bootstrap-npm-package.sh first)
#   - no trusted publisher yet       -> created with `npm trust github`
#   - exact match already configured -> left untouched
#   - different configuration        -> the diff is reported; nothing is
#                                       overwritten or revoked automatically
#
# Re-running the script is safe: existing matching configurations are never
# modified. Requires a local npm session (`npm login`); 2FA may be prompted.
#
# Usage: set-trusted-publisher.sh [<package-name>...]
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

expected_repository="react-icons/react-icons"
expected_file="nodejs.yml"
expected_permissions="stage publish"
registry_base="${NPM_REGISTRY_BASE:-https://registry.npmjs.org}"

declare -a requested=()
declare -a available=()
declare -a targets=()
while [[ $# -gt 0 ]]; do
  case "$1" in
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

if ! user=$(npm whoami 2> /dev/null); then
  echo "Not logged in to npm. Run \`npm login\` first." >&2
  exit 1
fi
echo "Logged in to npm as $user"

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
      echo "Refusing to configure '$name': it is not a release-target package of this repository." >&2
      echo "Release targets (misc/list-release-targets.sh):" >&2
      printf ' - %s\n' "${available[@]}" >&2
      exit 1
    fi
    targets+=("$name")
  done
fi

# Prints the trusted publisher configurations of a package as a JSON array on
# stdout, or an empty array when none exist. Fails on registry/API errors.
read_trust_configs() {
  local package_name=$1
  local trust_out trust_err exit_code
  trust_err=$(mktemp)
  trust_out=$(npm trust list "$package_name" --json 2> "$trust_err") && exit_code=0 || exit_code=$?

  if [[ $exit_code -ne 0 ]]; then
    local npm_code
    npm_code=$(sed -n 's/^npm error code \(E[0-9A-Z]*\).*/\1/p' "$trust_err" | head -1)
    rm -f "$trust_err"
    case "$npm_code" in
      E404) echo "not-registered"; return 0 ;;
      E401 | E403 | ENEEDAUTH)
        echo "npm trust list for $package_name failed: not authenticated (run \`npm login\`)" >&2
        return 1
        ;;
      *)
        echo "npm trust list for $package_name failed (exit $exit_code${npm_code:+, $npm_code}):" >&2
        cat "$trust_err" >&2
        return 1
        ;;
    esac
  fi
  rm -f "$trust_err"

  if [[ -z "$trust_out" ]]; then
    echo "[]"
    return 0
  fi

  # `npm trust list --json` prints one pretty-printed JSON object per
  # configuration; extract them all into a proper JSON array.
  node -e '
    const fs = require(`node:fs`);
    const input = fs.readFileSync(process.argv[1], `utf8`);
    const objects = [];
    let depth = 0;
    let start = -1;
    let inString = false;
    let escaped = false;
    for (let i = 0; i < input.length; i++) {
      const ch = input[i];
      if (inString) {
        if (escaped) escaped = false;
        else if (ch === `\\`) escaped = true;
        else if (ch === `"`) inString = false;
        continue;
      }
      if (ch === `"`) {
        inString = true;
      } else if (ch === `{`) {
        if (depth === 0) start = i;
        depth++;
      } else if (ch === `}`) {
        depth--;
        if (depth === 0 && start >= 0) {
          objects.push(JSON.parse(input.slice(start, i + 1)));
          start = -1;
        }
      }
    }
    console.log(JSON.stringify(objects));
  ' <(printf '%s\n' "$trust_out")
}

# Reads the parsed configuration array on stdin and compares it with the
# expected trusted publisher. Prints "match", "missing" or diff lines.
evaluate_configs() {
  node -e '
    (() => {
    const fs = require(`node:fs`);
    const configs = JSON.parse(fs.readFileSync(0, `utf8`));
    const expected = {
      type: `github`,
      repository: process.argv[1],
      file: process.argv[2],
      permissions: process.argv[3],
    };
    const formatPermissions = (p) =>
      Array.isArray(p) ? p.map((x) => ({ createPackage: `publish`, createStagedPackage: `stage publish` })[x] || x).join(`, `) : p;
    const githubConfigs = configs.filter((c) => c.type === `github`);
    if (githubConfigs.length === 0) {
      console.log(configs.length > 0 ? `other-provider-only` : `missing`);
      return;
    }
    for (const config of githubConfigs) {
      const actual = {
        repository: config.claims?.repository,
        file: config.claims?.workflow_ref?.file,
        environment: config.claims?.environment,
        permissions: formatPermissions(config.permissions),
      };
      if (
        actual.repository === expected.repository &&
        actual.file === expected.file &&
        actual.environment === undefined &&
        actual.permissions === expected.permissions
      ) {
        console.log(`match`);
        return;
      }
    }
    console.log(`differs`);
    for (const config of githubConfigs) {
      console.log(`  existing: id=${config.id ?? `(no id)`} repository=${config.claims?.repository} file=${config.claims?.workflow_ref?.file} environment=${config.claims?.environment ?? `(none)`} permissions=${formatPermissions(config.permissions)}`);
    }
    console.log(`  expected: repository=${expected.repository} file=${expected.file} environment=(none) permissions=${expected.permissions}`);
    })();
  ' "$expected_repository" "$expected_file" "$expected_permissions"
}

matched=0
created=0
needs_attention=0
attention_notes=()

configure_package() {
  local package_name=$1
  local status configs verdict

  status=$(registry_status "$package_name")
  case "$status" in
    200) ;;
    404)
      echo "$package_name: not registered on npm yet (run misc/bootstrap-npm-package.sh first)"
      attention_notes+=("$package_name: not registered on npm")
      needs_attention=$((needs_attention + 1))
      return
      ;;
    000)
      echo "Could not reach $registry_base while checking $package_name (connection failure)." >&2
      exit 1
      ;;
    *)
      echo "Unexpected registry response for $package_name: HTTP $status" >&2
      exit 1
      ;;
  esac

  if ! configs=$(read_trust_configs "$package_name"); then
    attention_notes+=("$package_name: could not read trusted publisher configuration")
    needs_attention=$((needs_attention + 1))
    return
  fi

  if [[ "$configs" == "not-registered" ]]; then
    echo "$package_name: not registered on npm yet (run misc/bootstrap-npm-package.sh first)"
    attention_notes+=("$package_name: not registered on npm")
    needs_attention=$((needs_attention + 1))
    return
  fi

  if ! verdict=$(evaluate_configs <<< "$configs"); then
    echo "Could not evaluate the trusted publisher configuration of $package_name." >&2
    attention_notes+=("$package_name: could not evaluate trusted publisher configuration")
    needs_attention=$((needs_attention + 1))
    return
  fi
  case "$verdict" in
    match)
      echo "$package_name: trusted publisher already configured correctly"
      matched=$((matched + 1))
      ;;
    missing | other-provider-only)
      if [[ "$verdict" == "other-provider-only" ]]; then
        echo "$package_name: has trusted publisher configurations for other providers only; adding the GitHub Actions configuration"
      fi
      if npm trust github "$package_name" \
          --repo "$expected_repository" \
          --file "$expected_file" \
          --allow-stage-publish \
          --yes; then
        echo "$package_name: trusted publisher created (stage publish only)"
        created=$((created + 1))
      else
        echo "$package_name: failed to create the trusted publisher (see output above)" >&2
        attention_notes+=("$package_name: trusted publisher creation failed")
        needs_attention=$((needs_attention + 1))
      fi
      ;;
    *)
      echo "$package_name: existing trusted publisher differs from the expected configuration; not changing it:"
      echo "$verdict" | tail -n +2
      attention_notes+=("$package_name: existing trusted publisher differs; review and fix manually (npm trust list $package_name)")
      needs_attention=$((needs_attention + 1))
      ;;
  esac
}

echo "Configuring $expected_repository trusted publishers (workflow $expected_file, stage publish only)"
echo

for package_name in "${targets[@]}"; do
  configure_package "$package_name"
done

echo
echo "Matched:  $matched"
echo "Created:  $created"
echo "Attention: $needs_attention"
if [[ $needs_attention -gt 0 ]]; then
  printf ' - %s\n' "${attention_notes[@]}"
  exit 1
fi
