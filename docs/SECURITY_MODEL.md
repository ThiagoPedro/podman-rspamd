# Security model

## 1. Assets and trust boundaries

| Asset | Protection |
| --- | --- |
| Controller password and Redis password | Generated locally with 192 bits of randomness (`secrets.token_hex(24)`), stored `0600` in `~/podman-rspamd/secrets`, delivered as Podman secrets (`0444` mount), never in repository/logs |
| Controller PBKDF2 hash | Generated inside the pinned podman-rspamd image via `rspamadm pw`; password passed by environment only; mounted via Podman secret; config include uses `try=false` |
| Bayes/history data and Redis AOF/RDB | Named volumes on native Linux filesystem; Redis authentication required; ports never published |
| Image integrity | Digest-pinned images, lock verification of digest/Image ID/size/Created/labels/recipe/rootfs, static OCI archive validation, `Pull=never` |
| Configuration | Versioned templates; bind mounts read-only; Unbound config locked into the image |
| Backups | `scripts/backup.sh` creates `0700` directory and `0600` files; must be stored encrypted/access-controlled because they contain secrets and message metadata |

Trust boundaries:

1. **Host user session (`systemd --user`)** — rootless Podman runs inside the
   user namespace; container root maps to the unprivileged host user. Root on
   the host/VM is outside this boundary.
2. **Private bridge network `10.222.0.0/24`** — only the three stack containers
   attach; Redis/Unbound are reachable only here, not from the host.
3. **Loopback published ports `127.0.0.1:11332-11334`** — reachable by any local
   process/user on the host; loopback is not a multi-tenant security boundary.
4. **External DNS/Internet** — Unbound recursion and RBL queries exit through
   Podman NAT; responses are validated by DNSSEC where signed.

## 2. Controls implemented

- **Rootless only:** scripts refuse `uid 0`; `require_rootless_podman` checks
  `rootless=true` and systemd cgroup v2 with the memory controller.
- **No privileged containers:** `Privileged=false` verified; no `--privileged`,
  no `--cap-add`, no host network, no host devices.
- **Capabilities:** Rspamd and Unbound use `DropCapability=ALL`; runtime
  `CapEff`/`CapBnd` for PID 1 are `0000000000000000` (verified in isolated
  tests). Redis is hardened with `NoNewPrivileges=true`; its official entrypoint
  drops to user `redis` (UID 999).
- **Read-only filesystems and secrets:** Unbound rootfs is read-only; Rspamd
  config and healthcheck scripts are read-only bind mounts; secrets are mounted
  read-only. `allow_file_and_shm_inputs = false` on all Rspamd TCP workers to
  prevent reading arbitrary container files on behalf of clients.
- **Controller authentication:** upstream default password (`q1`) is never
  loaded; `worker-controller.inc` includes the generated secret with `try=false`
  and sets `secure_ip = "192.0.2.1"` so loopback requests require the password.
  `/ping` is intentionally unauthenticated; `/ready`, `/stat` and learn endpoints
  require the password (verified 401 without/wrong password, 200 with correct
  password).
- **Network exposure:** only Rspamd workers are published, on `127.0.0.1`;
  Redis (`6379`) and Unbound (`5335`) have no published ports (verified).
  Unbound access-control allows only `10.222.0.0/24` and refuses the rest.
- **Redis authentication:** `requirepass` from Podman secret as first config
  file, `protected-mode yes`, bound only on the private network; no-auth and
  wrong-password requests are refused during tests.
- **Supply chain:** all executable image references are `@sha256:` digests with
  `Pull=never`; OCI archives are accepted only with byte-identical manifests and
  uncompressed layers; compressed archives are rejected fail-closed.
- **Secret-free tree:** public-tree audit checks for password hashes, tokens,
  private keys, internal identifiers and binary artifacts; CI proposal runs
  static checks only with read-only permissions.

## 3. Residual risks and operator responsibilities

| Risk | Mitigation / responsibility |
| --- | --- |
| Local users can reach loopback ports | Run on a single-user host or isolate with host firewall/netns; do not expose beyond loopback without TLS/reverse proxy and access control |
| No TLS on Milter/HTTP/controller | Use loopback or private tunnel/reverse proxy with authentication for remote access |
| Controller password stored on host (`0600`) | Protect user account/home directory; rotate credentials if exposed; use full-disk encryption where appropriate |
| Backups contain secrets and metadata | Encrypt at rest, restrict access, delete obsolete backups securely |
| Upstream vulnerabilities (Rspamd, Redis, Unbound, Debian, Podman) | Track advisories; perform reviewed image updates with new locks and regression tests |
| Third-party DNS/RBL policies and availability | Unbound recurses directly (no public forwarders); public RBL free tiers may change; production may need dedicated DNS/egress policy and list subscriptions |
| Logs contain recipient/domain metadata | Configure log retention/privacy per policy; Unbound query/reply logging is enabled in the image for observability and should be reviewed for production privacy |
| WSL not 24x7 | Use Debian VM for production; validate boot/autostart/network-online in that VM |
| Redis license | Redis 8.x tri-license (AGPLv3/RSALv2/SSPLv1); confirm compliance before use |

## 4. Validation evidence (isolated battery)

`tests/isolated_e2e.sh` verifies, using disposable isolated resources and
synthetic data only:

- rootless mode, container UIDs (`11333`, `100`), Redis process user;
- `privileged=false`, `CapAdd=[]`, `CapEff/CapBnd=0` for Rspamd/Unbound,
  read-only Unbound rootfs, `no-new-privileges`, private network attachment;
- loopback-only published ports and absent Redis/Unbound host ports;
- Redis auth success/failure paths; controller `/ping`, `/ready` (401/401/200)
  and `/stat` auth;
- DNSSEC valid/bogus and RBL test points through Unbound;
- Milter/HTTP/GTUBE behaviour, persistence and backup/restore with restored
  `0600` secret mode;
- OCI export/import identity preservation, compressed-archive rejection and
  refusal to write archives inside the project tree;
- default Podman storage/containers/volumes/secrets/networks/routes unchanged.
