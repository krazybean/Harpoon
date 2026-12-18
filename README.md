# Harpoon

**From repository to running app. All on your Mac.**

Harpoon is a macOS app that runs Docker containers and Compose projects on your Mac and deploys applications from a local Git repository. It needs no Docker Desktop, Kubernetes or cloud account. Docker Engine runs in a small Linux VM built on Apple's Virtualization.framework, so the standard Docker CLI works against it.

**[Download Harpoon 2.0.0-rc.6 for macOS (testing prerelease)](https://github.com/krazybean/Harpoon/releases/download/v2.0.0-rc.6/Harpoon-2.0.0-rc.6-universal.dmg)** · [Release notes](https://github.com/krazybean/Harpoon/releases/tag/v2.0.0-rc.6) · [Latest stable: v0.1.1](https://github.com/krazybean/Harpoon/releases/tag/v0.1.1) · [Report a problem](https://github.com/krazybean/Harpoon/issues/new/choose)

> **This is a testing prerelease, not a stable 2.0 release.** Apple Silicon is the only tested platform (macOS 12 or later). Intel is experimental and unverified. The packaged desktop app has not yet been through independent clean-install acceptance, and the two-Mac reliability campaign has not been run. Use disposable workloads and back up existing Harpoon data first. **Quit Docker Desktop before using Harpoon:** its background build service can cause intermittent connection failures to Harpoon's Docker socket (see the [rc.6 notes](docs/releases/v2.0.0-rc.6.md#known-issues-and-limitations)). [What was tested and what is still open](docs/releases/v2.0.0-rc.6.md#acceptance-and-limitations).

![Harpoon Deployments Overview: a locally running app, its address, and the recorded stages of its latest deployment](assets/screenshots/deployments-overview.png)

*Deployments Overview, captured from a **development build** with local applications, not a separately accepted screenshot of the shipped rc.6 desktop. [All screenshots and their provenance](assets/screenshots/README.md).*

[Watch the 15-second teaser](https://github.com/krazybean/Harpoon/releases/download/v2.0.0-rc.1/Harpoon-2.0-teaser-v2-15s.mp4): an **older rc.1 preview** that predates source deployments and storage management. It is **not** a demonstration of rc.5.

## What you can do

- **Run containers and Compose projects.** Use `docker --context harpoon ...` or the desktop to inspect containers, images, volumes and networks and see how containers connect. Your default Docker context is not changed.
- **Deploy an app from a local Git repository.** Register a Git repository or a local checkout. Harpoon builds it from your Dockerfile, or from a generated recipe for supported npm and Python projects, and runs it on this Mac with a stable local address.
- **See what happened and recover.** Each deployment records its build, health checks and cutover. If a replacement fails after cutover begins, Harpoon makes one bounded attempt to restore the previous release and records the result. Rollback and Rebuild & Restore are explicit actions.
- **See and clean up disk usage.** A disk meter, a breakdown of what Docker holds and which parts Harpoon created, and a Clean Up that shows exactly what it will remove before you apply it. Disk expansion needs your confirmation.

Everything runs on one Mac and is attended: every deployment, replacement and cleanup needs your confirmation. Harpoon does not deploy on push, host apps in the cloud, promise zero downtime, or create per-branch preview environments.

## Get started

1. **Download and verify.** Get the DMG above, then in Terminal: `shasum -a 256 Harpoon-2.0.0-rc.6-universal.dmg`. It must print `d5af6b648d8652df24b5ee4e289e132cdf8286fca6aaa683e6bb2bdbb4125f7a` (also in the release's [`SHA256SUMS`](https://github.com/krazybean/Harpoon/releases/download/v2.0.0-rc.6/SHA256SUMS)). If it differs, do not install.
2. **Install.** Open the DMG and drag **Harpoon.app** to **Applications**. It is Developer ID signed and notarized, so Gatekeeper should open it normally. On first launch Harpoon can add its `harpoon` and `docker` commands to new Terminal windows; this is optional and asks for an administrator password.
3. **Start the runtime** from the desktop window, then try it in a new Terminal window:
   ```sh
   harpoon status
   harpoon doctor
   docker --context harpoon run --rm hello-world
   ```
   The first image pull needs network access. If something does not work, see [installation and troubleshooting](docs/installation.md).
4. **Optional: deploy an app.** In **Deployments**, register a Git repository or local checkout, review the settings, and confirm. Use a disposable project first: this path has not been accepted through the packaged desktop yet. [Walkthrough and limits](docs/installation.md#a-local-source-deployment).

Already using Harpoon? Back up `~/Library/Application Support/Harpoon` and `~/Library/Application Support/com.harpoon.desktop` first. Upgrade and rollback have not been tested for this prerelease.

## Screenshots

| Metrics for a serving app | Network topology |
|---|---|
| ![Docker-reported metrics for a serving app container](assets/screenshots/deployments-metrics.png) | ![Docker container and network topology](assets/screenshots/networks-topology.png) |

[All screenshots and how they were captured](assets/screenshots/README.md). These are **development-build** captures made before the rc.5 storage screens existed (the disk meter, Storage Breakdown and Clean Up are not shown); the shipped desktop was not launched in acceptance.

## Known limits

- **Testing prerelease.** See the box above and the [rc.6 notes](docs/releases/v2.0.0-rc.6.md#acceptance-and-limitations).
- **Startup.** Intermittent `VZErrorDomain 1` start failures and rare guest faults are known Virtualization.framework risks. Their cause is not established.
- **Existing apps.** Applications deployed before the restart-policy fix do not restart automatically after Harpoon restarts until you apply the policy change ([application recovery](docs/deployment-recovery.md)).
- **Removal.** Deleting Harpoon.app does not remove your Docker disk, deployment journal or Keychain secrets ([data and removal](docs/installation.md#data-upgrades-and-removal)).
- **Sign-in with Google through the local alias.** A development attempt failed at the callback; start sign-in at the same address as the registered callback. See the [release notes](https://github.com/krazybean/Harpoon/releases/tag/v2.0.0-rc.6).

## Report a problem or ask for a feature

Use [GitHub Issues](https://github.com/krazybean/Harpoon/issues/new/choose). A good bug report has your Harpoon version (`harpoon --version`), macOS version, Mac type (Apple Silicon or Intel), the steps to reproduce, what you expected and what happened. **Never paste passwords, tokens, API keys, `.env` contents or private application logs, and review any `harpoon doctor` or diagnostics output for paths, names and secrets before sharing it.** For a security vulnerability, do not open an issue: follow the [security policy](SECURITY.md).

## More

[Installation](docs/installation.md) · [Configuration](docs/configuration.md) · [Compatibility](docs/compatibility.md) · [Deployment limits](docs/deployment-control-plane-requirements.md) · [Building](docs/building.md) · [Contributing](CONTRIBUTING.md) · [Architecture](docs/architecture.md) · [Roadmap](docs/roadmap.md) · [License (MIT)](LICENSE)

| Release | Status |
|---|---|
| [v2.0.0-rc.6](https://github.com/krazybean/Harpoon/releases/tag/v2.0.0-rc.6) | Current testing prerelease |
| [v2.0.0-rc.5](https://github.com/krazybean/Harpoon/releases/tag/v2.0.0-rc.5) | Previous testing prerelease |
| [v2.0.0-rc.4](https://github.com/krazybean/Harpoon/releases/tag/v2.0.0-rc.4) | Older testing prerelease |
| [v0.1.1](https://github.com/krazybean/Harpoon/releases/tag/v0.1.1) | Latest stable (Apple Silicon) |
