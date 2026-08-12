#!/usr/bin/env bash
set -euo pipefail

npm whoami

mapfile -t packages < <(
  for package_json in \
    generated-packages/*/package.json \
    generated-packages-files/*/package.json; do
    node -e '
      const pkg = require(`./${process.argv[1]}`);
      if (!pkg.private && pkg.name.startsWith("@react-icons/")) {
        console.log(pkg.name);
      }
    ' "$package_json"
  done | sort -u
)

printf 'Configuring %d packages\n' "${#packages[@]}"

for package_name in "${packages[@]}"; do
  echo "Configuring $package_name"
  npm trust github "$package_name" \
    --repo react-icons/react-icons \
    --file nodejs.yml \
    --allow-stage-publish \
    --yes
done
