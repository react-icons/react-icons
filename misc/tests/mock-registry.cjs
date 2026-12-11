#!/usr/bin/env node
// Minimal mock of the npm registry endpoints used by misc/*.sh scripts.
//
// Usage: node mock-registry.js <scenario.json> <port>
// Prints "ready" once listening; exits non-zero on bind errors.
//
// Scenario JSON shape:
// {
//   "packages": {
//     "<name>": { "versions": { "<version>": true }, "distTags": { "<tag>": "<version>" } }
//   },
//   "overrides": { "<raw pathname>": 500 }   // force a status code for a path
// }
const http = require("node:http");
const fs = require("node:fs");

const scenarioPath = process.argv[2];
const port = Number(process.argv[3]);
if (!scenarioPath || !port) {
  console.error("Usage: mock-registry.js <scenario.json> <port>");
  process.exit(1);
}
const scenario = JSON.parse(fs.readFileSync(scenarioPath, "utf8"));

function send(res, status, body) {
  res.writeHead(status, { "content-type": "application/json" });
  res.end(JSON.stringify(body));
}

const server = http.createServer((req, res) => {
  const segments = req.url
    .split("?")[0]
    .split("/")
    .filter(Boolean)
    .map(decodeURIComponent);

  const override =
    scenario.overrides && scenario.overrides[req.url.split("?")[0]];
  if (override) {
    send(res, override, { error: "forced failure" });
    return;
  }

  // /<name>/<version>
  if (segments.length === 2 && segments[0] !== "-") {
    const pkg = scenario.packages[segments[0]];
    if (pkg && pkg.versions && pkg.versions[segments[1]]) {
      send(res, 200, {
        _id: `${segments[0]}@${segments[1]}`,
        name: segments[0],
        version: segments[1],
      });
    } else {
      send(res, 404, { error: "Not Found" });
    }
    return;
  }

  // /<name>
  if (segments.length === 1 && segments[0] !== "-") {
    if (scenario.packages[segments[0]]) {
      send(res, 200, { _id: segments[0], name: segments[0] });
    } else {
      send(res, 404, { error: "Not Found" });
    }
    return;
  }

  // /-/package/<name>/dist-tags
  if (
    segments.length === 4 &&
    segments[0] === "-" &&
    segments[1] === "package" &&
    segments[3] === "dist-tags"
  ) {
    const pkg = scenario.packages[segments[2]];
    if (pkg) {
      send(res, 200, pkg.distTags || {});
    } else {
      send(res, 404, { error: "Not Found" });
    }
    return;
  }

  send(res, 500, { error: "unexpected request", url: req.url });
});

server.on("error", (err) => {
  console.error(err.message);
  process.exit(1);
});
server.listen(port, "127.0.0.1", () => {
  console.log("ready");
});
