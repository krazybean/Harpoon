# Harpoon

**From repository to running app. All on your Mac.**

Harpoon is a native macOS workspace for Docker-compatible containers and **attended, local source deployments**. Run containers and Compose projects, or build an application from a Git repository and manage its releases on the same Mac—without requiring Docker Desktop, Kubernetes, or a cloud account. Apple's `Virtualization.framework` runs the lightweight Linux guest; Docker Engine remains responsible for containers, images, networks, volumes, and builds.

**[Download Harpoon 2.0.0-rc.5 for macOS (testing prerelease)](https://github.com/krazybean/Harpoon/releases/download/v2.0.0-rc.5/Harpoon-2.0.0-rc.5-universal.dmg)** · [Latest stable v0.1.1 (Apple Silicon)](https://github.com/krazybean/Harpoon/releases/tag/v0.1.1) · [Release notes](https://github.com/krazybean/Harpoon/releases/tag/v2.0.0-rc.5) · [Screenshots](assets/screenshots/README.md)

**Which should I download?** v0.1.1 is the latest **stable** desktop release (Apple Silicon). v2.0.0-rc.5 is the **testing prerelease** and the only build with the new source-deployment and storage-cleanup experience; it is not a stable 2.0 release.

> **Before you install:** rc.5 is a **testing prerelease**, not a stable 2.0 release. **Apple Silicon is the only tested platform**; Intel binaries and a guest are included, but Intel boot has not been verified. macOS 12 or later is required. The shipped desktop has not yet passed installed first-launch acceptance, and the two-Mac reliability campaign has not been run; back up existing Harpoon data and use disposable workloads. [What was actually tested, and what is still open](docs/releases/v2.0.0-rc.5.md#acceptance-state).

![Harpoon Deployments Overview showing a locally running app, its preview, address and recorded deployment stages](assets/screenshots/deployments-overview.png)

*Deployments Overview, captured from a development build with local applications—not a separately accepted screenshot of the shipped rc.5 desktop. [See all screenshots and their provenance](assets/screenshots/README.md).*

[Watch the 15-second Harpoon 2.0 teaser](https://github.com/krazybean/Harpoon/releases/download/v2.0.0-rc.1/Harpoon-2.0-teaser-v2-15s.mp4): an **older rc.1 preview** video that does not show the shipped rc.4 desktop.

## Install and try Harpoon

**1. Download and verify the DMG.** The released, notarized and stapled `Harpoon-2.0.0-rc.5-universal.dmg` has SHA-256:

```text
36f98939b6804562631686961654db4038d6d18d8419a69f7655d146c99a825f
```

In Terminal, from the folder containing the downloaded DMG:

```sh
shasum -a 256 Harpoon-2.0.0-rc.5-universal.dmg
```

Compare the output with the value above or the attached [`SHA256SUMS`](https://github.com/krazybean/Harpoon/releases/download/v2.0.0-rc.5/SHA256SUMS). If it differs, **do not install**.

**2. Install the app.** Open the DMG and drag **Harpoon.app** to **Applications**. The release is Developer ID signed and Apple-notarized; you should not have to disable Gatekeeper. When launched from Applications, Harpoon offers to register its bundled `harpoon` and `docker` commands for new Terminal windows; that optional step requires an administrator password. You do **not** need to install Docker Desktop, Node.js, Rust, or Xcode to run the packaged app.

**3. Start the local runtime and try Docker.** Start Harpoon from its desktop window. If you accepted the CLI registration, open a **new** Terminal window and run:

```sh
harpoon status
harpoon doctor
docker --context harpoon version
docker --context harpoon run --rm hello-world
```

The `harpoon` context uses Harpoon's local socket; using `--context harpoon` does not change your existing default Docker context. The first image pull needs network access. The desktop can manage containers even if you decline optional Terminal-path registration. If CLI discovery or context setup fails, see [installation and troubleshooting](docs/installation.md).

**Compose:** `harpoon doctor` checks Docker Compose v2 as a separate item. Compose is required only for Compose workflows, not for basic Docker container operations. [Details](docs/installation.md).

**4. Try a source deployment (optional).** In the desktop, open **Deployments** and register a Git repository or local checkout. A Dockerfile project uses its Dockerfile; a supported npm or Python (pip/uv) project without one can use a generated build recipe. Configure the install, build and start settings, variables and Keychain secrets, review the local port and health check, then explicitly confirm the deployment. When the final check passes, the Overview shows the running release and its local address. This path has **not** been run through the packaged rc.4 desktop in acceptance; use a disposable project. [Full walkthrough and limits](docs/installation.md#a-local-source-deployment).

**Already using Harpoon?** Back up `~/Library/Application Support/Harpoon` **and** `~/Library/Application Support/com.harpoon.desktop` before trying rc.5. Upgrading and rolling back this prerelease have not yet been accepted as safe workflows. [Backups, data locations and removal](docs/installation.md#data-upgrades-and-removal).

## What you can do

### Containers and Compose

- Run Docker-compatible workloads through Docker Engine in an Alpine Linux VM; use the standard Docker context, CLI, image and volume workflows.
- Inspect containers, images, networks and volumes in the desktop. Manage Compose projects and view network topology and diagnostics.
- Check the root disk, expand it **only with confirmation**, and reclaim unused guest disk blocks without deleting Docker data. A new disk defaults to 4 GiB logical (sparse); existing disks are preserved.

### Local application deployments

- Register a Git source or local checkout. Deploy a Dockerfile project or use a generated build recipe for supported **npm** and **Python (pip/uv)** projects.
- Configure build and start behavior, environment variables and macOS Keychain-backed secrets. Build secrets use BuildKit secret mounts on supported generated builds.
- Confirm each live deployment or replacement; review the recorded build, preliminary check, cutover and final health evidence.
- If a replacement fails after cutover begins, Harpoon makes **one bounded attempt** to restore the previously serving release and records the outcome. Retrying and rollback remain decisions you make.
- View history and the serving container's Docker metrics, and use explicit rollback or Rebuild & Restore operations when applicable. Cleanup of old release artifacts requires confirmation.

**Boundaries matter:** Harpoon deploys to **this Mac**, not Vercel or a remote server. It does not auto-deploy on push, provide public cloud hosting, guarantee zero downtime, or create per-branch preview environments. Development/Preview environment cards in example screenshots are not promises of available environments. All live deployment actions are attended. [Deployment requirements and limits](docs/deployment-control-plane-requirements.md).

## Why Harpoon?

- **A native macOS Docker-compatible runtime.** Docker Engine runs in a lightweight Linux VM built on Apple's Virtualization.framework, so you use the standard Docker CLI and context without Docker Desktop.
- **From a repository to a running app on the same Mac.** Register a Git repository or local checkout, build it and run it locally, next to your other containers.
- **You stay in control.** Deployments, replacements, rollback, disk growth and cleanup are explicit, attended decisions, and Harpoon records what happened.

Harpoon is for one Mac. It is not a replacement for production orchestration or managed hosting, and it makes no claim of Docker Desktop, Vercel or Kubernetes feature parity.

## Screenshots

| Deployments metrics | Network topology |
|---|---|
| ![Docker-reported metrics for a serving app container](assets/screenshots/deployments-metrics.png) | ![Docker container and network topology view](assets/screenshots/networks-topology.png) |
| Docker-reported CPU, memory, network and uptime for a serving release, with session-only history. | Container-to-network attachment; animated links do not represent measured traffic. |

[View the full screenshot gallery, including capture context](assets/screenshots/README.md)

## Compatibility, safety and known limitations

| Platform | Current status |
|---|---|
| Apple Silicon Mac, macOS 12+ | Target platform; packaged runtime smoke-tested on Apple Silicon. |
| Intel Mac, macOS 12+ | Universal binaries included, but **Intel guest boot not verified**; experimental, not supported. |
| Windows / Linux hosts | Not supported. |

The rc.5 DMG is Developer ID signed, notarized, stapled and Gatekeeper-checked. The rc.4 package's **Apple Silicon runtime** booted in an isolated test, ran an Alpine container and recovered Docker after three engine hard kills; the rc.5 runtime has had no such isolated acceptance. The **shipping desktop app was not installed or launched for acceptance**. A clean install on a second Mac, Intel boot, two-Mac/60-cycle reliability, upgrade/rollback, and a deployed app running through the packaged desktop remain unverified. Intermittent guest faults and `VZErrorDomain 1` startup failures remain known risks; the available evidence does **not** establish their cause or eliminate them.

Applications deployed before the restart-policy fix will **not** restart automatically after Harpoon or its VM restarts. Upgrading does not change them; the owner must apply the policy update deliberately, after reading its effects, using the procedure in [application recovery](docs/deployment-recovery.md). Removing Harpoon.app does not automatically remove your persistent Docker disk, deployment journal or Keychain secrets. Read [installation, backups and troubleshooting](docs/installation.md) before upgrading, removing or troubleshooting an installation.

Security issues should be reported privately via the [security policy](SECURITY.md), not as public issues. [Read release acceptance details](docs/releases/v2.0.0-rc.5.md) and [compatibility notes](docs/compatibility.md).

## Releases and development

| Release | Status |
|---|---|
| [v2.0.0-rc.5 universal DMG](https://github.com/krazybean/Harpoon/releases/tag/v2.0.0-rc.5) | **Current testing prerelease**, signed and notarized; acceptance gates open (see the notes); Intel experimental. |
| [v2.0.0-rc.4 universal DMG](https://github.com/krazybean/Harpoon/releases/tag/v2.0.0-rc.4) | Previous testing prerelease. |
| [v0.1.1 arm64 DMG](https://github.com/krazybean/Harpoon/releases/tag/v0.1.1) | **Latest stable** desktop release. |
| [All releases](https://github.com/krazybean/Harpoon/releases) | Historical prereleases and their actual attached assets; rc.2 has no downloadable DMG. |

To **build or contribute** rather than install the DMG: [Building](docs/building.md) · [Contributing](CONTRIBUTING.md) · [Architecture](docs/architecture.md) · [Roadmap](docs/roadmap.md) · [Measurements](docs/performance.md) · [Validation evidence](docs/results/) · [License](LICENSE). Technical measurements are observations from documented setups, **not** general performance guarantees.

Documentation presentation decisions and intentional deferrals are recorded in [README presentation decisions](docs/readme-presentation-decisions.md).
