# Unreleased changes (after v2.0.0-rc.4)

Changes merged to `main` after the [v2.0.0-rc.4 testing prerelease](v2.0.0-rc.4.md) (code commit `7e058b2`) that are not in any published release.

**They are collected in the [rc.5 notes](v2.0.0-rc.5.md), which is a draft: rc.5 has not been built, signed, tagged or published.** That page lists every merged pull request, what it changes, and its evidence class (automated, development environment, or packaged application; there is no packaged evidence yet). Do not describe any of it as released until a tagged release contains it.

In one line each:

- **Storage:** a persistent disk meter, a read-only Storage Breakdown, and one reviewed Clean Up operation with a conditional build-cache stage. Rollback retention now defaults to 0.
- **Deployment reliability:** serialized in-process journal access, a stopped run records itself, restoration and reconciliation fixes.
- **Desktop:** a local Git branch dropdown and a stable `http://localhost:7480` alias for one application.
- **Tooling:** a real-Docker acceptance harness, a newer front-end build toolchain, pinned CI actions.

When rc.5 is published, move these to its release notes and reset this page. Changes merged after the rc.5 source commit go below this line.

The detailed history of what shipped in rc.4 (everything merged after rc.3) is kept in [changes since rc.3](changes-since-rc.3.md). The baseline for the stable 2.0.0 draft is rc.4; see the [v2.0.0 draft notes](v2.0.0.md).
