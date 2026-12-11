#!/usr/bin/env node
// Fake npm CLI used to test misc/*.sh scripts without touching the real
// registry or npm account. Behavior comes from the JSON file named by
// NPM_SHIM_CONFIG; every invocation is appended to the log file listed there.
//
// Config shape:
// {
//   "log": "/path/to/calls.log",
//   "whoami": "maintainer" | null                    (null -> fail like logged out)
//   "stagePublish": { "stageId": "uuid" }            (default success)
//                   | { "fail": "E409", "message": "conflict" }
//   "stageRejectFail": true
//   "trustGithubFail": true
//   "trustList": { "<pkg>": [config, ...] | "unauth" | "notregistered" }
//   "trustListEotp": true          (trust list fails with EOTP without --otp)
//   "acceptOtp": "123456"          (the one-time password accepted by the shim)
// }
const fs = require("node:fs");

const configPath = process.env.NPM_SHIM_CONFIG;
const args = process.argv.slice(2);
if (!configPath) {
  process.stderr.write("npm-shim: NPM_SHIM_CONFIG is not set\n");
  process.exit(1);
}
const config = JSON.parse(fs.readFileSync(configPath, "utf8"));
if (config.log) {
  fs.appendFileSync(config.log, `${JSON.stringify(args)}\n`);
}

function fail(code, message) {
  process.stderr.write(`npm error code ${code}\nnpm error ${message}\n`);
  process.exit(1);
}

if (args[0] === "--version") {
  process.stdout.write("11.21.3\n");
  return;
}

if (args[0] === "whoami") {
  if (config.whoami) {
    process.stdout.write(`${config.whoami}\n`);
    return;
  }
  fail("E401", "401 Unauthorized - GET https://registry.npmjs.org/-/whoami");
}

if (args[0] === "stage") {
  const sub = args[1];
  if (sub === "publish") {
    const wantsJson = args.includes("--json");
    if (config.stagePublish && config.stagePublish.fail) {
      fail(
        config.stagePublish.fail,
        config.stagePublish.message || "staged publish failed",
      );
    }
    if (wantsJson) {
      process.stdout.write(
        `${JSON.stringify({
          stageId:
            (config.stagePublish && config.stagePublish.stageId) ||
            "stage-id-0001",
          name: "shim",
          version: "0.0.0",
        })}\n`,
      );
    }
    return;
  }
  if (sub === "reject") {
    if (config.stageRejectFail) {
      fail("E500", "500 Internal Server Error - DELETE /-/stage/x");
    }
    process.stdout.write(`Staged package ${args[2]} has been rejected.\n`);
    return;
  }
  fail("EUSAGE", `npm-shim: unsupported stage subcommand ${sub}`);
}

if (args[0] === "trust") {
  const sub = args[1];
  if (sub === "list") {
    const pkg = args[2];
    const otpArg = args
      .find((a) => a.startsWith("--otp="))
      ?.slice("--otp=".length);
    const state = (config.trustList || {})[pkg];
    if (state === "unauth") {
      fail("E401", "401 Unauthorized - GET /-/package/x/trust");
    }
    if (state === "notregistered") {
      fail("E404", "404 Not Found - GET /-/package/x/trust");
    }
    // `trustListEotp: true` mimics a registry that demands a 2FA code for
    // trust reads; only calls carrying `acceptOtp` succeed.
    if (config.trustListEotp) {
      if (!otpArg) {
        fail("EOTP", "This operation requires a one-time password");
      }
      if (config.acceptOtp && otpArg !== config.acceptOtp) {
        fail("EOTP", "invalid one-time password");
      }
    }
    const configs = Array.isArray(state) ? state : [];
    for (const entry of configs) {
      process.stdout.write(`${JSON.stringify(entry, null, 2)}\n`);
    }
    return;
  }
  if (sub === "github") {
    if (config.trustGithubFail) {
      fail("E500", "500 Internal Server Error - POST /-/package/x/trust");
    }
    process.stdout.write("Trust configuration created successfully\n");
    return;
  }
  fail("EUSAGE", `npm-shim: unsupported trust subcommand ${sub}`);
}

if (args[0] === "pack") {
  const destIndex = args.indexOf("--pack-destination");
  const dest = destIndex >= 0 ? args[destIndex + 1] : process.cwd();
  const source = args[args.length - 1];
  const manifest = JSON.parse(
    fs.readFileSync(`${source}/package.json`, "utf8"),
  );
  const filename = `${manifest.name.replace(/^@/, "").replace("/", "-")}-${manifest.version}.tgz`;
  fs.writeFileSync(`${dest}/${filename}`, "not a real tarball");
  process.stdout.write(`${JSON.stringify([{ filename }])}\n`);
  return;
}

fail("EUSAGE", `npm-shim: unsupported command ${JSON.stringify(args)}`);
