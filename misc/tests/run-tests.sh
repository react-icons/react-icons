#!/usr/bin/env bash
# Test suite for the misc release scripts. No real npm publishing happens:
# registry HTTP responses are served by mock-registry.cjs and the npm CLI is
# replaced by npm-shim.cjs, both driven by per-scenario configuration.
#
# Usage: run-tests.sh          (from anywhere)
set -euo pipefail

tests_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$tests_dir/../.." && pwd)

passed=0
failed=0
current_test=""

fail() {
  echo "FAIL [$current_test] $*"
  failed=$((failed + 1))
}

pass() {
  passed=$((passed + 1))
}

begin() {
  current_test=$1
}

assert_eq() {
  local actual=$1 expected=$2 label=$3
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected '$expected', got '$actual'"
  else
    pass
  fi
}

assert_contains() {
  local haystack=$1 needle=$2 label=$3
  if ! grep --fixed-strings --quiet -- "$needle" <<< "$haystack"; then
    fail "$label: output does not contain '$needle' (got: $(head -c 300 <<< "$haystack" | tr '\n' ' '))"
  else
    pass
  fi
}

assert_not_contains() {
  local haystack=$1 needle=$2 label=$3
  if grep --fixed-strings --quiet -- "$needle" <<< "$haystack"; then
    fail "$label: output unexpectedly contains '$needle'"
  else
    pass
  fi
}

call_count() {
  # number of shim invocations whose args JSON contains the given string
  local calls_log=$1 needle=$2
  grep --fixed-strings -c -- "$needle" "$calls_log" 2> /dev/null || true
}

# ---------------------------------------------------------------- fixtures

new_root() {
  local root
  root=$(mktemp -d "$work/XXXXXX")
  mkdir -p "$root/misc" "$root/bin" "$root/out"
  cp "$repo_root"/misc/*.sh "$root/misc/"
  cp "$tests_dir/npm-shim.cjs" "$root/bin/npm"
  chmod +x "$root/bin/npm" "$root"/misc/*.sh

  add_package "$root" generated-packages core '@react-icons/core'
  add_package "$root" generated-packages feather '@react-icons/feather'
  add_package "$root" generated-packages-files feather_files '@react-icons/feather_files'
  add_package "$root" packages _react-icons_all 'react-icons'
  printf '%s\n' "$root"
}

add_package() {
  # root, group dir, dir name, package name
  local dir="$1/$2/$3"
  mkdir -p "$dir"
  printf '{\n  "name": "%s",\n  "version": "6.0.0-beta.0"\n}\n' "$4" > "$dir/package.json"
  : > "$dir/react-icons-6.0.0-beta.0.tgz"
}

new_calls_log() {
  local root=$1
  : > "$root/calls.log"
  printf '%s\n' "$root/calls.log"
}

write_shim_config() {
  # root, then JSON on stdin
  local root=$1
  cat > "$root/shim-config.json"
  node -e '
    const fs = require("node:fs");
    const config = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
    config.log = process.argv[2];
    fs.writeFileSync(process.argv[1], JSON.stringify(config));
  ' "$root/shim-config.json" "$(cd "$root" && pwd)/calls.log"
}

start_registry() {
  # root, scenario JSON on stdin; sets registry_base and registry_pid
  local root=$1
  cat > "$root/scenario.json"
  local port
  port=$(node -e 'const s = require("node:net").createServer(); s.listen(0, () => { console.log(s.address().port); s.close(); })')
  node "$tests_dir/mock-registry.cjs" "$root/scenario.json" "$port" > "$root/registry.log" 2>&1 &
  registry_pid=$!
  local tries=0
  until grep --quiet '^ready$' "$root/registry.log" 2> /dev/null; do
    tries=$((tries + 1))
    if [[ $tries -gt 100 ]]; then
      echo "mock registry failed to start:" >&2
      cat "$root/registry.log" >&2
      exit 1
    fi
    sleep 0.05
  done
  registry_base="http://127.0.0.1:$port"
}

stop_registry() {
  if [[ -n "${registry_pid:-}" ]]; then
    kill "$registry_pid" 2> /dev/null || true
    wait "$registry_pid" 2> /dev/null || true
    registry_pid=""
  fi
}

# runs a misc script inside a fixture root; captures output and exit code
run_script() {
  local root=$1
  shift
  set +e
  (
    cd "$root"
    NPM_SHIM_CONFIG="$root/shim-config.json" \
      NPM_REGISTRY_BASE="$registry_base" \
      PATH="$root/bin:$PATH" \
      "$@" > "$root/out/stdout" 2> "$root/out/stderr"
  )
  run_exit=$?
  set -e
  run_stdout=$(cat "$root/out/stdout")
  run_stderr=$(cat "$root/out/stderr")
}

scenario_all_registered='{"packages":{"@react-icons/core":{},"@react-icons/feather":{},"@react-icons/feather_files":{},"react-icons":{}}}'

# ------------------------------------------------------------------- setup

work=$(mktemp -d)
registry_pid=""
if [[ -n "${KEEP_WORK:-}" ]]; then
  trap 'stop_registry; echo "work dir kept: $work"' EXIT
else
  trap 'stop_registry; rm -rf "$work"' EXIT
fi

echo "== syntax checks"
for script in "$repo_root"/misc/*.sh; do
  if bash -n "$script"; then
    pass
  else
    fail "bash -n $script"
  fi
done
if command -v actionlint > /dev/null 2>&1; then
  if actionlint "$repo_root"/.github/workflows/*.yml; then
    pass
  else
    fail "actionlint"
  fi
else
  echo "   (actionlint not installed; skipped)"
fi

echo
echo "== misc/check-packages-registered.sh"

begin "registered: all packages registered"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": null}'
start_registry "$root" <<< "$scenario_all_registered"
run_script "$root" misc/check-packages-registered.sh
assert_eq "$run_exit" 0 "exit code"
assert_contains "$run_stdout" "All release-target packages are registered" "message"
stop_registry

begin "registered: unregistered package fails the check"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": null}'
start_registry "$root" <<'EOF'
{"packages":{"@react-icons/core":{},"@react-icons/feather":{},"react-icons":{}}}
EOF
run_script "$root" misc/check-packages-registered.sh
assert_eq "$run_exit" 1 "exit code"
assert_contains "$run_stdout" "@react-icons/feather_files" "missing package listed"
assert_contains "$run_stdout" "bootstrap-npm-package.sh" "bootstrap hint shown"
stop_registry

begin "registered: registry 500 is reported, not treated as unregistered"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": null}'
start_registry "$root" <<'EOF'
{"packages":{"@react-icons/core":{},"@react-icons/feather":{},"@react-icons/feather_files":{},"react-icons":{}},"overrides":{"/%40react-icons%2Ffeather":500}}
EOF
run_script "$root" misc/check-packages-registered.sh
assert_eq "$run_exit" 1 "exit code"
assert_contains "$run_stdout" "returned HTTP 500" "error message"
assert_not_contains "$run_stdout" "bootstrap-npm-package.sh" "no bootstrap hint"
stop_registry

begin "registered: connection failure is distinct"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": null}'
registry_base="http://127.0.0.1:9"
run_script "$root" misc/check-packages-registered.sh
assert_eq "$run_exit" 1 "exit code"
assert_contains "$run_stdout" "unreachable" "error message"

echo
echo "== misc/stage-npm-packages.sh"

begin "stage: all versions already published -> skip everything"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": null}'
start_registry "$root" <<'EOF'
{"packages":{
  "@react-icons/core":{"versions":{"6.0.0-beta.0":true}},
  "@react-icons/feather":{"versions":{"6.0.0-beta.0":true}},
  "@react-icons/feather_files":{"versions":{"6.0.0-beta.0":true}},
  "react-icons":{"versions":{"6.0.0-beta.0":true}}}}
EOF
NPM_DIST_TAG=beta run_script "$root" misc/stage-npm-packages.sh
assert_eq "$run_exit" 0 "exit code"
assert_eq "$(call_count "$root/calls.log" '"stage","publish"')" 0 "no stage publish calls"
assert_contains "$run_stdout" "already published" "skip message"
assert_contains "$run_stdout" "Failed:    0" "no failures"
stop_registry

begin "stage: unpublished packages are staged in release order"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": null, "stagePublish": {"stageId": "11111111-1111-1111-1111-111111111111"}}'
start_registry "$root" <<< "$scenario_all_registered"
NPM_DIST_TAG=beta run_script "$root" misc/stage-npm-packages.sh
assert_eq "$run_exit" 0 "exit code"
assert_eq "$(call_count "$root/calls.log" '"stage","publish"')" 4 "stage publish calls"
assert_contains "$run_stdout" "Staged @react-icons/core@6.0.0-beta.0 (stage id: 11111111-1111-1111-1111-111111111111)" "core staged with id"
first_staged=$(grep '"stage","publish"' "$root/calls.log" | head -1)
assert_contains "$first_staged" "generated-packages/core/react-icons-6.0.0-beta.0.tgz" "core is staged first"
last_staged=$(grep '"stage","publish"' "$root/calls.log" | tail -1)
assert_contains "$last_staged" "packages/_react-icons_all/react-icons-6.0.0-beta.0.tgz" "react-icons is staged last"
assert_contains "$run_stdout" "Staged:    4" "summary count"
stop_registry

begin "stage: one failure does not stop the remaining packages"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<'EOF'
{"whoami": null, "stagePublish": {"fail": "E409", "message": "You cannot publish over the previously published versions"}}
EOF
start_registry "$root" <<< "$scenario_all_registered"
NPM_DIST_TAG=beta run_script "$root" misc/stage-npm-packages.sh
assert_eq "$run_exit" 1 "exit code"
assert_eq "$(call_count "$root/calls.log" '"stage","publish"')" 4 "all packages attempted"
assert_contains "$run_stdout" "Failed:    4" "all failures listed"
assert_contains "$run_stderr" "E409" "npm error surfaced"
stop_registry

begin "stage: missing tarball aborts"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": null}'
start_registry "$root" <<< "$scenario_all_registered"
rm "$root/generated-packages/feather/react-icons-6.0.0-beta.0.tgz"
NPM_DIST_TAG=beta run_script "$root" misc/stage-npm-packages.sh
assert_eq "$run_exit" 1 "exit code"
assert_contains "$run_stdout" "No tarball found for @react-icons/feather" "artifact error"
stop_registry

begin "stage: missing NPM_DIST_TAG aborts"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": null}'
start_registry "$root" <<< "$scenario_all_registered"
run_script "$root" misc/stage-npm-packages.sh
assert_eq "$run_exit" 1 "exit code"
assert_contains "$run_stderr" "NPM_DIST_TAG is required" "usage error"

begin "stage: step summary documents the approval flow"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": null, "stagePublish": {"stageId": "44444444-4444-4444-4444-444444444444"}}'
start_registry "$root" <<< "$scenario_all_registered"
export GITHUB_STEP_SUMMARY="$root/step-summary.md" RELEASE_TAG=v6.0.0-beta.0
NPM_DIST_TAG=beta run_script "$root" misc/stage-npm-packages.sh
unset GITHUB_STEP_SUMMARY RELEASE_TAG
assert_eq "$run_exit" 0 "exit code"
summary=$(cat "$root/step-summary.md")
assert_contains "$summary" "npm Staged Publishing" "summary heading"
assert_contains "$summary" "Release \`v6.0.0-beta.0\` staged with dist-tag \`beta\`" "release info"
assert_contains "$summary" "approve the staged versions" "approval guidance"
assert_contains "$summary" "Finalize npm release" "finalize guidance"
stop_registry

echo
echo "== misc/verify-npm-release.sh"

begin "verify: fully published release passes"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": null}'
start_registry "$root" <<'EOF'
{"packages":{
  "@react-icons/core":{"versions":{"6.0.0-beta.0":true},"distTags":{"beta":"6.0.0-beta.0","latest":"6.0.0-beta.0"}},
  "@react-icons/feather":{"versions":{"6.0.0-beta.0":true},"distTags":{"beta":"6.0.0-beta.0","latest":"6.0.0-beta.0"}},
  "@react-icons/feather_files":{"versions":{"6.0.0-beta.0":true},"distTags":{"beta":"6.0.0-beta.0","latest":"6.0.0-beta.0"}},
  "react-icons":{"versions":{"6.0.0-beta.0":true},"distTags":{"beta":"6.0.0-beta.0","latest":"6.0.0-beta.0"}}}}
EOF
run_script "$root" misc/verify-npm-release.sh v6.0.0-beta.0 beta
assert_eq "$run_exit" 0 "exit code"
assert_contains "$run_stdout" "published with consistent dist-tags" "success message"
stop_registry

begin "verify: unpublished version blocks finalization"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": null}'
start_registry "$root" <<'EOF'
{"packages":{
  "@react-icons/core":{"versions":{"6.0.0-beta.0":true},"distTags":{"beta":"6.0.0-beta.0","latest":"6.0.0-beta.0"}},
  "@react-icons/feather":{"versions":{},"distTags":{"beta":"5.6.3","latest":"5.6.3"}},
  "@react-icons/feather_files":{"versions":{"6.0.0-beta.0":true},"distTags":{"beta":"6.0.0-beta.0","latest":"6.0.0-beta.0"}},
  "react-icons":{"versions":{"6.0.0-beta.0":true},"distTags":{"beta":"6.0.0-beta.0","latest":"6.0.0-beta.0"}}}}
EOF
run_script "$root" misc/verify-npm-release.sh v6.0.0-beta.0 beta
assert_eq "$run_exit" 1 "exit code"
assert_contains "$run_stdout" "@react-icons/feather@6.0.0-beta.0" "unpublished package listed"
assert_contains "$run_stdout" "staged but unapproved, rejected, expired, or never staged" "state hint"
stop_registry

begin "verify: dist-tag pointing at an older version blocks finalization"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": null}'
start_registry "$root" <<'EOF'
{"packages":{
  "@react-icons/core":{"versions":{"6.0.0-beta.0":true},"distTags":{"beta":"6.0.0-beta.0","latest":"6.0.0-beta.0"}},
  "@react-icons/feather":{"versions":{"6.0.0-beta.0":true},"distTags":{"beta":"6.0.0-alpha.0","latest":"6.0.0-beta.0"}},
  "@react-icons/feather_files":{"versions":{"6.0.0-beta.0":true},"distTags":{"beta":"6.0.0-beta.0","latest":"6.0.0-beta.0"}},
  "react-icons":{"versions":{"6.0.0-beta.0":true},"distTags":{"beta":"6.0.0-beta.0","latest":"6.0.0-beta.0"}}}}
EOF
run_script "$root" misc/verify-npm-release.sh v6.0.0-beta.0 beta
assert_eq "$run_exit" 1 "exit code"
assert_contains "$run_stdout" "points at 6.0.0-alpha.0, expected 6.0.0-beta.0" "mismatch reported"
stop_registry

begin "verify: dist-tag moved by a newer release is tolerated"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": null}'
start_registry "$root" <<'EOF'
{"packages":{
  "@react-icons/core":{"versions":{"6.0.0-beta.0":true},"distTags":{"beta":"6.0.0-beta.0","latest":"6.0.0-beta.0"}},
  "@react-icons/feather":{"versions":{"6.0.0-beta.0":true},"distTags":{"beta":"6.0.0-beta.1","latest":"6.0.0-beta.1"}},
  "@react-icons/feather_files":{"versions":{"6.0.0-beta.0":true},"distTags":{"beta":"6.0.0-beta.0","latest":"6.0.0-beta.0"}},
  "react-icons":{"versions":{"6.0.0-beta.0":true},"distTags":{"beta":"6.0.0-beta.0","latest":"6.0.0-beta.0"}}}}
EOF
run_script "$root" misc/verify-npm-release.sh v6.0.0-beta.0 beta
assert_eq "$run_exit" 0 "exit code"
assert_contains "$run_stdout" "dist-tag beta has moved to 6.0.0-beta.1" "move note"
stop_registry

begin "verify: missing dist-tag blocks finalization"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": null}'
start_registry "$root" <<'EOF'
{"packages":{
  "@react-icons/core":{"versions":{"6.0.0-beta.0":true},"distTags":{"latest":"5.6.3"}},
  "@react-icons/feather":{"versions":{"6.0.0-beta.0":true},"distTags":{"beta":"6.0.0-beta.0","latest":"6.0.0-beta.0"}},
  "@react-icons/feather_files":{"versions":{"6.0.0-beta.0":true},"distTags":{"beta":"6.0.0-beta.0","latest":"6.0.0-beta.0"}},
  "react-icons":{"versions":{"6.0.0-beta.0":true},"distTags":{"beta":"6.0.0-beta.0","latest":"6.0.0-beta.0"}}}}
EOF
run_script "$root" misc/verify-npm-release.sh v6.0.0-beta.0 beta
assert_eq "$run_exit" 1 "exit code"
assert_contains "$run_stdout" "dist-tag beta is not set on npm" "missing tag reported"
stop_registry

echo
echo "== misc/validate-release-tag.sh"

begin "validate: prerelease tag passes and emits outputs"
root=$(new_root)
cat > "$root/lerna.json" <<'EOF'
{"packages": ["packages/*", "generated-packages/*", "generated-packages-files/*"], "version": "6.0.0-beta.0"}
EOF
out_file="$root/github-output"
run_script "$root" env GITHUB_OUTPUT="$out_file" misc/validate-release-tag.sh v6.0.0-beta.0
assert_eq "$run_exit" 0 "exit code"
assert_contains "$(cat "$out_file" 2> /dev/null || true)" "npm-tag=beta" "npm-tag output"
assert_contains "$(cat "$out_file" 2> /dev/null || true)" "prerelease=true" "prerelease output"

begin "validate: stable tag passes"
root=$(new_root)
cat > "$root/lerna.json" <<'EOF'
{"packages": ["packages/*"], "version": "6.0.0"}
EOF
find "$root/generated-packages" "$root/generated-packages-files" "$root/packages/_react-icons_all" -name package.json -exec sed -i 's/6.0.0-beta.0/6.0.0/' {} +
run_script "$root" misc/validate-release-tag.sh v6.0.0
assert_eq "$run_exit" 0 "exit code"
assert_contains "$run_stdout" "dist-tag: latest" "latest tag"

begin "validate: version mismatch fails"
root=$(new_root)
cat > "$root/lerna.json" <<'EOF'
{"packages": ["packages/*"], "version": "6.0.0-beta.0"}
EOF
run_script "$root" misc/validate-release-tag.sh v6.0.0-beta.1
assert_eq "$run_exit" 1 "exit code"
assert_contains "$run_stdout" "does not match lerna version" "mismatch message"

begin "validate: malformed tag fails"
root=$(new_root)
cat > "$root/lerna.json" <<'EOF'
{"packages": ["packages/*"], "version": "6.0.0-beta.0"}
EOF
run_script "$root" misc/validate-release-tag.sh not-a-tag
assert_eq "$run_exit" 1 "exit code"
assert_contains "$run_stdout" "Invalid release tag" "format message"

echo
echo "== misc/bootstrap-npm-package.sh"

begin "bootstrap: dry run changes nothing"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": "maintainer"}'
start_registry "$root" <<'EOF'
{"packages":{"@react-icons/core":{},"@react-icons/feather":{},"react-icons":{}}}
EOF
run_script "$root" misc/bootstrap-npm-package.sh --dry-run
assert_eq "$run_exit" 0 "exit code"
assert_contains "$run_stdout" "Dry run: no changes were made" "dry run message"
assert_contains "$run_stdout" "@react-icons/feather_files" "unregistered package listed"
assert_eq "$(call_count "$root/calls.log" 'publish')" 0 "no publish calls"
stop_registry

begin "bootstrap: unregistered packages are registered, trusted, and the stage is rejected"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": "maintainer", "stagePublish": {"stageId": "22222222-2222-2222-2222-222222222222"}}'
start_registry "$root" <<'EOF'
{"packages":{"@react-icons/core":{},"@react-icons/feather":{},"react-icons":{}}}
EOF
run_script "$root" misc/bootstrap-npm-package.sh
assert_eq "$run_exit" 0 "exit code"
stage_calls=$(grep -c '"stage","publish"' "$root/calls.log" || true)
assert_eq "$stage_calls" 1 "one stage publish"
stage_call=$(grep '"stage","publish"' "$root/calls.log")
assert_contains "$stage_call" "0.0.0-bootstrap.tgz" "bootstrap version staged"
assert_contains "$stage_call" '"--tag","bootstrap"' "bootstrap dist-tag"
assert_contains "$stage_call" '"--access","public"' "public access"
trust_calls=$(grep -c '"trust","github"' "$root/calls.log" || true)
assert_eq "$trust_calls" 1 "one trust github call"
trust_call=$(grep '"trust","github"' "$root/calls.log")
assert_contains "$trust_call" '"--allow-stage-publish"' "stage publish permission only"
assert_not_contains "$trust_call" '"--allow-publish"' "no direct publish permission"
reject_call=$(grep '"stage","reject"' "$root/calls.log" || true)
assert_contains "$reject_call" "22222222-2222-2222-2222-222222222222" "bootstrap stage rejected"
assert_contains "$run_stdout" "latest" "dist-tag reminder"
stop_registry

begin "bootstrap: re-run on fully registered packages is a no-op"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": "maintainer"}'
start_registry "$root" <<< "$scenario_all_registered"
run_script "$root" misc/bootstrap-npm-package.sh
assert_eq "$run_exit" 0 "exit code"
assert_contains "$run_stdout" "Nothing to bootstrap" "no-op message"
assert_eq "$(call_count "$root/calls.log" 'publish')" 0 "no publish calls"
stop_registry

begin "bootstrap: requires npm login"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": null}'
start_registry "$root" <<< "$scenario_all_registered"
run_script "$root" misc/bootstrap-npm-package.sh
assert_eq "$run_exit" 1 "exit code"
assert_contains "$run_stderr" "npm login" "login hint"
stop_registry

begin "bootstrap: refuses packages outside the release targets"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": "maintainer"}'
start_registry "$root" <<< "$scenario_all_registered"
run_script "$root" misc/bootstrap-npm-package.sh some-other-package
assert_eq "$run_exit" 1 "exit code"
assert_contains "$run_stderr" "Refusing to register" "refusal message"
assert_eq "$(call_count "$root/calls.log" 'publish')" 0 "no publish calls"
stop_registry

begin "bootstrap: failed stage rejection is reported for manual follow-up"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": "maintainer", "stagePublish": {"stageId": "33333333-3333-3333-3333-333333333333"}, "stageRejectFail": true}'
start_registry "$root" <<'EOF'
{"packages":{"@react-icons/core":{},"@react-icons/feather":{},"react-icons":{}}}
EOF
run_script "$root" misc/bootstrap-npm-package.sh
assert_eq "$run_exit" 1 "exit code"
assert_contains "$run_stderr" "npm stage reject" "manual reject hint"
assert_contains "$run_stdout" "Failed:       1" "failure summary"
stop_registry

echo
echo "== misc/set-trusted-publisher.sh"

tp_match='{"id":"t1","type":"github","permissions":["createStagedPackage"],"claims":{"repository":"react-icons/react-icons","workflow_ref":{"file":"nodejs.yml"}}}'
tp_match_flat='{"id":"t3","type":"github","permissions":["createStagedPackage"],"repository":"react-icons/react-icons","file":"nodejs.yml"}'
tp_differs='{"id":"t2","type":"github","permissions":["createPackage","createStagedPackage"],"claims":{"repository":"react-icons/react-icons","workflow_ref":{"file":"other.yml"}}}'

begin "trust: creates missing configurations"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": "maintainer"}'
start_registry "$root" <<< "$scenario_all_registered"
run_script "$root" misc/set-trusted-publisher.sh
assert_eq "$run_exit" 0 "exit code"
assert_eq "$(call_count "$root/calls.log" '"trust","github"')" 4 "one creation per package"
assert_contains "$run_stdout" "Created:  4" "creation summary"
stop_registry

begin "trust: matching configurations are left untouched"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< "{\"whoami\": \"maintainer\", \"trustList\": {\"@react-icons/core\": [$tp_match], \"@react-icons/feather\": [$tp_match], \"@react-icons/feather_files\": [$tp_match], \"react-icons\": [$tp_match]}}"
start_registry "$root" <<< "$scenario_all_registered"
run_script "$root" misc/set-trusted-publisher.sh
assert_eq "$run_exit" 0 "exit code"
assert_eq "$(call_count "$root/calls.log" '"trust","github"')" 0 "no creation calls"
assert_contains "$run_stdout" "already configured correctly" "match message"
stop_registry

begin "trust: flat response shapes are recognized as a match"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< "{\"whoami\": \"maintainer\", \"trustList\": {\"@react-icons/core\": [$tp_match_flat]}}"
start_registry "$root" <<< "$scenario_all_registered"
run_script "$root" misc/set-trusted-publisher.sh
assert_eq "$run_exit" 0 "exit code"
assert_contains "$run_stdout" "@react-icons/core: trusted publisher already configured correctly" "flat shape matched"
assert_eq "$(call_count "$root/calls.log" '"trust","github"')" 3 "core untouched, others created"
stop_registry

begin "trust: differing configurations are reported, not overwritten"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< "{\"whoami\": \"maintainer\", \"trustList\": {\"@react-icons/core\": [$tp_differs]}}"
start_registry "$root" <<< "$scenario_all_registered"
run_script "$root" misc/set-trusted-publisher.sh
assert_eq "$run_exit" 1 "exit code"
assert_contains "$run_stdout" "differs from the expected configuration; not changing it" "diff notice"
assert_contains "$run_stdout" "file=other.yml" "existing config shown"
assert_contains "$run_stdout" "raw: " "raw config JSON included"
assert_eq "$(call_count "$root/calls.log" '"trust","github"')" 3 "only the other packages are configured"
stop_registry

begin "trust: unregistered packages are reported"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": "maintainer"}'
start_registry "$root" <<'EOF'
{"packages":{"@react-icons/core":{},"@react-icons/feather":{},"react-icons":{}}}
EOF
run_script "$root" misc/set-trusted-publisher.sh
assert_eq "$run_exit" 1 "exit code"
assert_contains "$run_stdout" "not registered on npm yet" "unregistered notice"
assert_contains "$run_stdout" "bootstrap-npm-package.sh" "bootstrap hint"
stop_registry

begin "trust: single package can be targeted"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": "maintainer"}'
start_registry "$root" <<< "$scenario_all_registered"
run_script "$root" misc/set-trusted-publisher.sh @react-icons/feather
assert_eq "$run_exit" 0 "exit code"
assert_eq "$(call_count "$root/calls.log" '"trust","github"')" 1 "only the requested package"
stop_registry

begin "trust: refuses packages outside the release targets"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": "maintainer"}'
start_registry "$root" <<< "$scenario_all_registered"
run_script "$root" misc/set-trusted-publisher.sh evil-package
assert_eq "$run_exit" 1 "exit code"
assert_contains "$run_stderr" "Refusing to configure" "refusal message"
stop_registry

begin "trust: authentication errors are reported clearly"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": null}'
start_registry "$root" <<< "$scenario_all_registered"
run_script "$root" misc/set-trusted-publisher.sh
assert_eq "$run_exit" 1 "exit code"
assert_contains "$run_stderr" "npm login" "login hint"
stop_registry

begin "trust: EOTP is retried with the code from NPM_OTP"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": "maintainer", "trustListEotp": true, "acceptOtp": "123456"}'
start_registry "$root" <<< "$scenario_all_registered"
export NPM_OTP=123456
export NPM_OTP_LOG="$root/otp.log"
run_script "$root" misc/set-trusted-publisher.sh
unset NPM_OTP NPM_OTP_LOG
assert_eq "$run_exit" 0 "exit code"
assert_contains "$run_stdout" "Created:  4" "all configurations created"
otp_calls=$(grep -c -- "--otp=" "$root/calls.log" || true)
if [[ $otp_calls -lt 4 ]]; then
  fail "otp calls: expected at least 4 trust list calls with --otp, got $otp_calls"
else
  pass
fi
assert_eq "$(wc -l < "$root/otp.log")" 1 "code collected exactly once (cached across packages)"
stop_registry

begin "trust: a rejected NPM_OTP is reported, not retried"
root=$(new_root)
calls=$(new_calls_log "$root")
write_shim_config "$root" <<< '{"whoami": "maintainer", "trustListEotp": true, "acceptOtp": "123456"}'
start_registry "$root" <<< "$scenario_all_registered"
export NPM_OTP=000000
export NPM_OTP_LOG="$root/otp-rejected.log"
run_script "$root" misc/set-trusted-publisher.sh
unset NPM_OTP NPM_OTP_LOG
assert_eq "$run_exit" 1 "exit code"
assert_contains "$run_stderr" "2FA code was rejected" "rejection guidance"
assert_contains "$run_stderr" "npm error code EOTP" "npm error surfaced"
otp_calls=$(grep -c -- "--otp=" "$root/calls.log" || true)
if [[ $otp_calls -gt 8 ]]; then
  fail "otp calls: rejected code should not be retried repeatedly, got $otp_calls"
else
  pass
fi
assert_eq "$(wc -l < "$root/otp-rejected.log")" 1 "code collected exactly once"
stop_registry

echo
echo "== results: $passed passed, $failed failed"
if [[ $failed -gt 0 ]]; then
  exit 1
fi
