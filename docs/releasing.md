# Releasing

This repository publishes npm packages without any stored access token.
Releases go through npm [staged publishing](https://docs.npmjs.com/staged-publishing/)
with [trusted publishing](https://docs.npmjs.com/trusted-publishers/) (OIDC):
GitHub Actions stages every package, a maintainer approves the staged
versions on npmjs.com, and a second workflow publishes the GitHub release
after everything is confirmed on npm.

There are two workflows:

| Workflow | Trigger | What it does |
| --- | --- | --- |
| Node.js CI (`.github/workflows/nodejs.yml`) | push / tag push | Builds, verifies the tag, **stages all packages on npm via OIDC**, creates a **draft** GitHub release |
| Finalize npm release (`.github/workflows/finalize-release.yml`) | `workflow_dispatch` | Verifies every package is published on npm with consistent dist-tags, then publishes the draft GitHub release |

The npm trusted publisher configured for every package is
`react-icons/react-icons` / workflow `nodejs.yml` with the **stage publish**
permission only — it can never publish directly.

## Release target packages

Release targets are derived dynamically from the repository, never hardcoded:

- `generated-packages/*/package.json`
- `generated-packages-files/*/package.json`
- `packages/_react-icons_all/package.json` (the `react-icons` meta package)

`misc/list-release-targets.sh` prints `name<TAB>dir` for every public
release-target package; it is the single source used by all release scripts.
`@react-icons/core` is processed first and `react-icons` last.

## Normal release

1. Bump versions with `yarn version-up` (lerna). This creates the release tag
   (`v6.0.0-beta.0` style for prereleases, `v6.0.0` for stable).
2. Push the tag. The **Node.js CI** workflow:
   - validates the tag against `lerna.json` and every package version
     (`misc/validate-release-tag.sh`),
   - checks that every target package already exists on npm
     (`misc/check-packages-registered.sh`) — the job fails with instructions
     when a new package has not been bootstrapped yet,
   - builds and packs all packages,
   - stages every package with
     `npm stage publish <tgz> --access public --provenance --tag <dist-tag>`
     using OIDC (`misc/stage-npm-packages.sh`), skipping versions that are
     already published,
   - creates a **draft** GitHub release with the tarballs and release notes,
   - writes the approval instructions to the job summary.
3. Sign in on [npmjs.com](https://www.npmjs.com) with a maintainer account and
   review the staged versions. Batch approval (one 2FA challenge for up to
   100 package versions) is available in the npm web UI.
4. When every package shows as published, run the **Finalize npm release**
   workflow with the release tag. It re-validates the tag, verifies every
   version is published and dist-tags are consistent
   (`misc/verify-npm-release.sh`), then publishes the draft GitHub release.
   The finalize workflow needs no npm credentials.

Dist-tags: stable tags (`v6.0.0`) are staged with `latest`; prerelease tags
(`v6.0.0-beta.0`) are staged with the first prerelease identifier (`beta`).
The finalize check tolerates dist-tags that were moved forward by a later
release, but never changes them automatically.

## Adding a new icon set

New packages must be registered on npm before the release tag is pushed,
because OIDC staging only works for packages that already exist.
Registration is done locally by a maintainer — no granular access token is
created or required.

1. Add the icon pack and generate the packages as usual.
2. Shortly before the release (see the 2-day window below), log in locally:

   ```bash
   npm login          # browser session; 2FA stays enabled
   ```

3. Preview what would be registered, then bootstrap:

   ```bash
   ./misc/bootstrap-npm-package.sh --dry-run
   ./misc/bootstrap-npm-package.sh                # all unregistered targets
   ./misc/bootstrap-npm-package.sh @react-icons/new-set   # one package
   ```

   For each unregistered package the script:

   1. stages a minimal `0.0.0-bootstrap` manifest, which creates the package
      (npm also publishes a public `0.0.0-stage` placeholder),
   2. configures the trusted publisher with
      `npm trust github <pkg> --repo react-icons/react-icons --file nodejs.yml --allow-stage-publish`,
   3. **rejects** the staged `0.0.0-bootstrap` version so it can never be
      approved. The package and the placeholder remain; the real release is
      never blocked by the placeholder.

   You will be prompted for your 2FA code for the trust setup (and the
   rejection, depending on account settings).
4. Verify the trusted publisher configuration:

   ```bash
   ./misc/set-trusted-publisher.sh @react-icons/new-set
   ```

5. Follow the normal release steps above.
6. After the first release of the new package is approved, check the
   package page on npmjs.com: if the `latest` dist-tag points at the
   `0.0.0-stage` placeholder, move it manually, e.g.
   `npm dist-tag add @react-icons/new-set@6.0.0-beta.0 latest` (or remove the
   placeholder tag) — dist-tags are never changed automatically.

### Trusted publisher validation window

A newly created trusted publisher configuration must complete its first
successful publish **within 2 days** or it expires and becomes unusable.
Push the release tag right after bootstrapping. If the window is missed,
delete the expired configuration on npmjs.com (or with
`npm trust revoke <pkg> --id=<trust-id>`) and re-run
`misc/set-trusted-publisher.sh` before releasing.

## Recovery

**Some packages failed to stage.** The stage workflow keeps going and fails
at the end with the list of failed packages; packages that were staged are
safe. Fix the cause and re-run the workflow — already published versions are
skipped, and staging the remaining versions is safe.

**A version is already staged but not approved (re-stage conflict).** Staged
versions share the semver index with published ones, so re-staging the same
version fails. Approve the existing staged version on npmjs.com (it was
meant to be released anyway) and re-run the stage workflow; or reject it
there first and re-run. CI cannot detect the staged state — `npm stage list`
/ `view` / `approve` / `reject` do not work with OIDC and require an
interactive login.

**Only some packages were approved.** Approve the rest on npmjs.com. Nothing
else needs to happen; the finalize workflow verifies the complete state.

**A staged version expired.** Staged versions that are not approved in time
are dropped by npm. Re-run the stage workflow to stage them again.

**The trusted publisher configuration expired** (see the 2-day window
above). Delete it and re-create it with `misc/set-trusted-publisher.sh`,
then release within the window.

**A bootstrap stage is still pending** (the automatic rejection failed).
It must never be approved. Reject it locally:

```bash
npm stage list @react-icons/new-set
npm stage reject <stage-id>
```

**The finalize workflow fails.** It prints every package that is not
published and every dist-tag inconsistency. After fixing (approve on
npmjs.com, or fix dist-tags manually with `npm dist-tag add`), re-run it.
A dist-tag pointing at a *newer* version (released later) is reported as a
note and does not block finalization of an older release.

**The stage workflow is re-run after finalization.** Avoid it: staging is a
no-op for published versions, but the workflow would recreate/update the
GitHub release draft. If it happened, just re-run finalize.

**Concurrent releases.** Both workflows use the concurrency group
`release-<tag>`, so staging and finalizing the same tag never overlap.
Different tags can release in parallel.

## Scripts

| Script | Purpose |
| --- | --- |
| `misc/list-release-targets.sh` | Print all release-target packages (core first, `react-icons` last) |
| `misc/validate-release-tag.sh` | Validate a release tag against `lerna.json` and package versions |
| `misc/check-packages-registered.sh` | CI check: fail when a target package is not registered on npm |
| `misc/stage-npm-packages.sh` | CI: stage all target packages with OIDC, skip published versions |
| `misc/verify-npm-release.sh` | Verify a release is fully published with consistent dist-tags |
| `misc/bootstrap-npm-package.sh` | Register new packages locally (staged placeholder + trusted publisher) |
| `misc/set-trusted-publisher.sh` | Audit/create the trusted publisher for all or selected packages |
| `misc/tests/run-tests.sh` | Mock-based test suite for the scripts above (no real publishing) |

## One-time migration clean-up (manual)

After the first tokenless release has been verified:

1. Delete the `NPM_TOKEN` secret from the repository (and organization, if
   present) on GitHub.
2. Revoke the previously used npm granular access token on npmjs.com.
3. On npmjs.com, check each package's *Publishing access*: disable publishing
   via granular tokens if the option is available, keeping trusted publishing
   and maintainer 2FA approvals working.
4. Confirm `misc/set-trusted-publisher.sh` reports *matched* for every
   release-target package. If npm asks for a 2FA one-time password (EOTP),
   the script prompts for it on the terminal; for non-interactive runs set
   `NPM_OTP=<code>` in the environment.
