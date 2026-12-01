# Compatibility

## Docker API

- Target Docker Engine API version negotiated via Docker CLI; Harpoon proxies bytes unchanged. No filtering.
- Must work with Docker CLI ≥ 24, Compose v2, LazyDocker, Testcontainers (Java/Go/Node).
- BuildKit enabled by default in Docker Engine inside guest.

## Images / Build

- Standard Dockerfiles, no Harpoon modifications.
- `docker build` via BuildKit; `docker pull` from Docker Hub, private registries (credential helpers SHOULD work via host env passthrough experiment)
- ARM64 native; x86_64 images: require Rosetta or qemu — not MVP; error message must name arch mismatch.

## Filesystem

- See architecture.md VirtioFS correctness list (watchers, symlinks, permissions, UID/GID, Git, Node, case sensitivity, concurrency).
- APFS case-insensitive host → ext4 case-sensitive container: document behavior; prefer case-sensitive test dir for code.

## Network

- `VZNATNetworkDeviceAttachment` for VM NAT; `localhost` port-forward required (Spike 3).
- IPv4 MUST; IPv6 OPEN QUESTION; VPN/proxy POST-MVP; corporate CA bundles SHOULD be mountable.

## Host Requirements

- macOS 12+ (Monterey) minimum (`harpoon/MIN_MACOS`), set by `VZGenericPlatformConfiguration`; test on macOS 26.5 host in Spike.
- Apple Silicon hosts with an ARM64 guest are the 2.0 target and the only tested configuration.
  The v2.0.0-rc.5 DMG (like rc.4) is universal: it packages Intel (x86_64) binaries and an x86_64 guest.
  Both guest initramfs files contain the DNS and stale-containerd-PID fixes, but no Intel guest
  has been booted and no Intel Mac has been used for acceptance. Intel remains experimental,
  not a supported compatibility claim.
- Podman/rootless is experimental and not required for the 2.0 compatibility
  matrix; Docker Desktop and Harpoon are the relevant host contexts.
- Entitlement `com.apple.security.virtualization` required; binary must be ad-hoc or Developer-ID signed with entitlement. The rc.4 and rc.5 DMGs are Developer ID signed and notarized; source builds are ad-hoc signed.

## Tooling Matrix

| Client | Expected | Spike |
|---|---|---|
| docker CLI | MUST | 2 |
| compose | SHOULD | 2 |
| lazydocker | SHOULD | 2 |
| Testcontainers | SHOULD | 2 |
| IDE docker integrations | best-effort | 2 |

