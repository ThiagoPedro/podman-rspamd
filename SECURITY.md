# Security Policy

## Supported versions

| Version | Supported |
| --- | --- |
| `4.3.5-r04` (this repository) | Yes |
| Older or unversioned snapshots | No |

Images are pinned by digest and never update automatically. Security fixes are
delivered as a new reviewed revision with new locks and digests.

## Reporting a vulnerability

Do **not** open a public issue for security vulnerabilities or include secrets,
real credentials, password hashes or production configuration in any report.

Use GitHub's private vulnerability reporting for this repository
(**Security → Report a vulnerability**). If private reporting is unavailable,
contact the repository maintainer through their GitHub profile and request a
private channel before sharing details.

Please include:

- the affected version/file and the exact deployment shape (Quadlet or
  standalone);
- reproduction steps against synthetic data only;
- impact and any mitigation you have verified;
- whether the issue also affects the upstream component (Rspamd, Redis, Unbound,
  Podman or Debian packages).

## Security model and default posture

- **Rootless Podman only.** Scripts refuse to run as root; Quadlets run in the
  user systemd manager (`systemd --user`). No Docker Engine or compatibility
  socket is used.
- **No predefined credentials.** `scripts/install.sh` generates random Redis
  and controller passwords locally under `~/podman-rspamd/secrets/` (directory
  `0700`, files `0600`) and delivers them through Podman secrets. The upstream
  default controller password is overridden and the controller does not trust
  loopback addresses (`secure_ip = "192.0.2.1"`).
- **Network exposure.** Rspamd workers are published only on `127.0.0.1`
  (`11332` Milter, `11333` normal/HTTP, `11334` controller). Unbound (`5335`)
  is reachable only on the private bridge `podman-rspamd-net`
  (`10.222.0.0/24`). Since R06, Redis (`6379`) is reachable only on
  the dedicated native internal bridge `podman-rspamd-redis-net`
  (`Internal=true`, `10.222.1.0/24`, Redis `10.222.1.2`); Redis is not attached
  to the original network, has no external default route/NAT and is never
  published on the host. Rspamd is dual-homed to reach Unbound/DNS/egress on the
  original network and Redis on the internal network. `Internal=true` is
  preventive hardening (not a CVE fix) and **not absolute isolation**: a
  privileged host/root, the rootless user/Podman socket, workloads on the
  internal network, or Rspamd acting as a proxy/forwarder can still move
  traffic. See [docs/NETWORK_ISOLATION.md](docs/NETWORK_ISOLATION.md).
- **Hardening.** Rspamd and Unbound drop all capabilities (`--cap-drop ALL`),
  run with `NoNewPrivileges=true`, and Unbound uses a read-only root filesystem.
  Redis runs with `NoNewPrivileges=true`. No container is privileged and no
  container uses host networking.
- **Integrity.** Every image is pinned by digest and verified against
  `images/*/image.lock` (including recipe/config hashes); `Pull=never` is set in
  Quadlets. OCI imports are validated statically against the lock and
  `--uncompressed` exports are required to preserve manifest identity.
- **Persistence.** Data lives in named Podman volumes on the native Linux
  filesystem; backups contain local secrets and must be stored with `0700`
  directory and `0600` file permissions.

## Known limitations and operator responsibilities

- **Loopback is not multi-tenant security.** Any local process or user that can
  reach `127.0.0.1:11332-11334` can talk to the workers. `/ping` is
  intentionally unauthenticated; `/ready` and `/stat` require the controller
  password. Do not change the published addresses to a non-loopback interface
  without adding TLS, firewall rules and authentication review.
- **No TLS in the default stack.** Milter, HTTP and controller traffic is
  plaintext on loopback or the private bridge. For remote MTA or browser access,
  use an authenticating TLS reverse proxy or SSH tunnel designed for the
  deployment.
- **Controller password strength and storage.** The controller password protects
  learning and administrative endpoints. Protect `~/podman-rspamd/secrets` and
  Podman secrets; rotate them by generating new values and recreating the
  affected Podman secrets and containers.
- **Upstream components.** You are responsible for tracking security advisories
  for Rspamd, Redis and Unbound. Updates require a reviewed image digest change
  and regression testing; this repository does not auto-update.
- **Redis licensing.** Redis 8.x is tri-licensed upstream (AGPLv3 / RSALv2 /
  SSPLv1). Confirm that your intended use complies with the applicable license.
- **Network isolation limits (R06).** `Internal=true` blocks direct external
  routing/NAT from the Redis network in the tested rootless Podman 5.4.2 setup;
  it does not prevent every exfiltration path (privileged host, Podman
  socket/rootless user, authorized workloads on the internal network, or
  Rspamd as a proxy). Project networks are IPv4-only (`ipv6_enabled=false`).
  Verify `10.222.1.0/24` against production host/VPN routes before deployment;
  no firewall/VPN/host changes are made by R06.
- **Backups.** `scripts/backup.sh` archives contain secrets and mailbox/Bayes
  state. Encrypt backups at rest and transfer them only over approved channels.
  R05.1/R06 keep the R05_1 backup format: `BACKUP_INFO.txt` and the profile
  marker are covered by `MANIFEST.sha256` and validated strictly before
  restore, but SHA-256 detects corruption/
  inconsistency when the manifest is trusted; it is not a signature/MAC or
  authenticity guarantee against deliberate tampering with both backup and
  manifest.
- **Readiness and stateless limits.** `/ready` reflects controller readiness
  only, not Redis availability or end-to-end readiness; during a Redis outage
  Rspamd can stay ready with cached state while Dynconf/history/Hyperscan
  refresh/Bayes writes fail. Monitor Redis separately. The stateless 64 MiB
  tmpfs, ephemeral RRD/local caches, history `subject_privacy=false`/TTL,
  unconfigured DKIM, single Redis instance/memory capacity and rollback
  limitations are documented in `docs/OPERATIONS.md`; no high-availability or
  production certification is claimed. Profile markers/backup metadata are
  validated strictly and unsafe/inconsistent states are refused.
- **Test fixtures.** All messages and data in `tests/` are synthetic
  (`.invalid` domains, documentation IP ranges). Never add real mail, real
  credentials or production captures to this repository.
- **No warranty.** This project is provided under the Apache License 2.0 on an
  "AS IS" basis; see [LICENSE](LICENSE).
