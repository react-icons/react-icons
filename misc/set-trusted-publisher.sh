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
# modified. Requires a local npm session (`npm login`).
#
# 2FA: the registry can demand a one-time password for trust reads. npm only
# prompts interactively when its stdin AND stdout are terminals, which this
# script's output capture prevents, so the code is collected here instead:
# interactively (from /dev/tty), or non-interactively via NPM_OTP=<code>.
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

# 2FA code cache. Kept in the main shell so it survives across packages.
otp_code=""
otp_source=""

collect_otp() {
  local reply
  if [[ -n "${NPM_OTP:-}" ]]; then
    otp_code="$NPM_OTP"
    otp_source="env"
  else
    if [[ -w /dev/tty ]] && { printf 'npm needs a 2FA one-time password. Enter OTP: ' > /dev/tty; } \
        && IFS= read -r reply < /dev/tty && [[ -n "$reply" ]]; then
      otp_code="$reply"
      otp_source="tty"
    else
      echo "A 2FA one-time password is required but could not be collected." >&2
      echo "Run the script from an interactive terminal, or set NPM_OTP=<code> in the environment." >&2
      return 1
    fi
  fi
  if [[ -n "${NPM_OTP_LOG:-}" ]]; then
    printf 'collected from %s\n' "$otp_source" >> "$NPM_OTP_LOG"
  fi
  return 0
}

# Writes the trusted publisher configurations of a package (JSON array) to
# the file given as the second argument, or the literal "not-registered" when
# npm reports the package as missing. Returns non-zero on other errors.
# NOTE: must be called WITHOUT command substitution — the 2FA code cache
# (otp_code/otp_source) only persists when the function runs in this shell.
read_trust_configs() {
  local package_name=$1 configs_out=$2
  local trust_out trust_err exit_code npm_code attempts

  trust_err=$(mktemp)
  trust_out=$(npm trust list "$package_name" --json 2> "$trust_err") && exit_code=0 || exit_code=$?
  npm_code=$(sed -n 's/^npm error code \(E[0-9A-Z]*\).*/\1/p' "$trust_err" | head -1)

  # The registry can demand a 2FA code for trust reads. npm only prompts on a
  # real terminal (stdin and stdout must both be TTYs) and this script
  # captures stdout, so collect the code here and retry with --otp. A cached
  # code is reused across packages while it stays valid (TOTP windows are
  # ~30s); it is only re-requested when the registry rejects it. A rejected
  # NPM_OTP is never retried.
  attempts=0
  while [[ $exit_code -ne 0 && "$npm_code" == "EOTP" && $attempts -lt 3 ]]; do
    attempts=$((attempts + 1))
    if [[ -z "$otp_code" ]]; then
      if ! collect_otp; then
        break
      fi
    elif [[ "$otp_source" == "env" && $attempts -gt 1 ]]; then
      break
    elif [[ "$otp_source" == "tty" && $attempts -gt 1 ]]; then
      otp_code=""
      if ! collect_otp; then
        break
      fi
    fi
    rm -f "$trust_err"
    trust_err=$(mktemp)
    # `--otp=<code>` (equals syntax) is required: the trust commands' argument
    # parser does not consume a space-separated `--otp <code>` value and
    # reports the code as an unknown positional argument.
    trust_out=$(npm trust list "$package_name" --json --otp="$otp_code" 2> "$trust_err") && exit_code=0 || exit_code=$?
    npm_code=$(sed -n 's/^npm error code \(E[0-9A-Z]*\).*/\1/p' "$trust_err" | head -1)
  done

  if [[ $exit_code -ne 0 ]]; then
    case "$npm_code" in
      E404)
        rm -f "$trust_err"
        printf 'not-registered\n' > "$configs_out"
        return 0
        ;;
      E401 | E403 | ENEEDAUTH)
        rm -f "$trust_err"
        echo "npm trust list for $package_name failed: not authenticated (run \`npm login\`)" >&2
        return 1
        ;;
      *)
        echo "npm trust list for $package_name failed (exit $exit_code${npm_code:+, $npm_code}):" >&2
        cat "$trust_err" >&2
        rm -f "$trust_err"
        if [[ "$npm_code" == "EOTP" ]]; then
          echo "The 2FA code was rejected or could not be collected. Re-run with a fresh NPM_OTP, or run \`npm trust list $package_name\` interactively." >&2
        fi
        return 1
        ;;
    esac
  fi
  rm -f "$trust_err"

  if [[ -z "$trust_out" ]]; then
    printf '[]\n' > "$configs_out"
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
  ' <(printf '%s\n' "$trust_out") > "$configs_out"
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
    const pick = (...values) => values.find((v) => v !== undefined && v !== null);
    // The registry response shape is not formally documented; read the
    // claims from every shape observed in npm CLI code and registry
    // responses so a correctly configured package is never misreported.
    const readClaims = (config) => {
      const claims = config.claims ?? {};
      return {
        repository: pick(claims.repository, config.repository),
        file: pick(claims.workflow_ref?.file, claims.file, config.workflow_ref?.file, config.file),
        environment: pick(claims.environment, config.environment),
      };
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
        ...readClaims(config),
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
      const actual = readClaims(config);
      console.log(`  existing: id=${config.id ?? `(no id)`} repository=${actual.repository} file=${actual.file} environment=${actual.environment ?? `(none)`} permissions=${formatPermissions(config.permissions)}`);
      console.log(`  raw: ${JSON.stringify(config)}`);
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
  local status configs_file verdict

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

  # Called without command substitution so the 2FA code cache survives
  # across packages; the configs are exchanged via a temp file instead.
  configs_file=$(mktemp)
  if ! read_trust_configs "$package_name" "$configs_file"; then
    rm -f "$configs_file"
    attention_notes+=("$package_name: could not read trusted publisher configuration")
    needs_attention=$((needs_attention + 1))
    return
  fi

  if grep --quiet '^not-registered$' "$configs_file"; then
    rm -f "$configs_file"
    echo "$package_name: not registered on npm yet (run misc/bootstrap-npm-package.sh first)"
    attention_notes+=("$package_name: not registered on npm")
    needs_attention=$((needs_attention + 1))
    return
  fi

  if ! verdict=$(evaluate_configs < "$configs_file"); then
    rm -f "$configs_file"
    echo "Could not evaluate the trusted publisher configuration of $package_name." >&2
    attention_notes+=("$package_name: could not evaluate trusted publisher configuration")
    needs_attention=$((needs_attention + 1))
    return
  fi
  rm -f "$configs_file"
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
