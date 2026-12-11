#!/usr/bin/env bash
# Prints "name<TAB>package-dir" for every public release-target package:
# generated-packages/*, generated-packages-files/* and the react-icons
# meta package. Private packages and non-@react-icons packages are excluded.
# @react-icons/core is printed first and react-icons last; both matter for
# release ordering (core has no dependencies on other targets, react-icons
# depends on all of them).
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

exec node -e '
  const fs = require("node:fs");

  const isTarget = (pkg) =>
    !pkg.private && (pkg.name === "react-icons" || pkg.name.startsWith("@react-icons/"));

  const core = [];
  const rest = [];

  for (const group of ["generated-packages", "generated-packages-files"]) {
    for (const entry of fs.readdirSync(group, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
      if (!entry.isDirectory()) {
        continue;
      }
      const dir = `${group}/${entry.name}`;
      const pkg = JSON.parse(fs.readFileSync(`${dir}/package.json`, "utf8"));
      if (!isTarget(pkg)) {
        continue;
      }
      (pkg.name === "@react-icons/core" ? core : rest).push(`${pkg.name}\t${dir}`);
    }
  }

  const meta = JSON.parse(fs.readFileSync("packages/_react-icons_all/package.json", "utf8"));
  if (isTarget(meta)) {
    rest.push(`${meta.name}\tpackages/_react-icons_all`);
  }

  for (const line of [...core, ...rest]) {
    console.log(line);
  }
'
