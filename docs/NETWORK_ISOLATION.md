# R06 — Redis network isolation

**Status:** homologated repository revision R06 (2026-12-30). **This is
preventive hardening, not a fix for a CVE** and does not claim that a
vulnerability was demonstrated. Publication remains a manual operator
decision.

## 1. Scope and non-goals

R06 removes unnecessary direct external connectivity from the local Redis
container by attaching it only to a native Podman/Quadlet internal bridge
network (`Internal=true`). Rspamd remains dual-homed so it keeps its existing
DNS/egress path while reaching Redis over a dedicated internal network.
Redis keeps TCP, `requirepass`, the same volume (`/data`, AOF/RDB), the same
Podman secret names and `servers = "podman-rspamd-redis:6379"` in Rspamd.

Out of scope (unchanged): Socket Activation, Unix sockets, `Network=none`,
new secrets/authentication changes, Lupa, `--lua-env`, `SetCredentialEncrypted=`,
pass/GPG credential drivers, systemd/Podman upgrades, images/Containerfile/
lock files, image version (`4.3.5-r04`), `PROJECT_REVISION=R04` bound to the
image lock, Unbound configuration, host firewall/VPN/DNS, high availability or
remote Redis. No image was rebuilt, relocked, retagged or upgraded for R06.

## 2. Topology

```text
                 Linux host — rootless user, systemd --user

  MTA/HTTP client ──► 127.0.0.1:11332-11334 ──► podman-rspamd-rspamd
                                                 10.222.0.4 (original net)
                                                 10.222.1.3 (internal net)
                                                        │
                    ┌───────────────────────────────────┴───────────────────────┐
                    │ podman-rspamd-net — bridge, 10.222.0.0/24, gw 10.222.0.1  │  NAT/default route
                    │  Rspamd 10.222.0.4                                        │──────────────► Internet DNS/RBL
                    │  Unbound 10.222.0.2:5335 (tcp/udp)                        │
                    └───────────────────────────────────────────────────────────┘
                    ┌───────────────────────────────────────────────────────────┐
                    │ podman-rspamd-redis-net — Internal=true, 10.222.1.0/24    │  no external default route
                    │  gw 10.222.1.1; only Rspamd 10.222.1.3 + Redis 10.222.1.2:6379 │
                    └───────────────────────────────────────────────────────────┘
```

- **Original network** `podman-rspamd-net` (`10.222.0.0/24`) is preserved for
  Unbound (`10.222.0.2`) and Rspamd (`10.222.0.4`). Unbound remains attached
  only to this network and its access control stays `10.222.0.0/24`.
- **Internal network** `podman-rspamd-redis-net` (`Internal=true`, bridge)
  carries only Rspamd (`10.222.1.3`) and Redis (`10.222.1.2`). Redis is
  attached **exclusively** to this network; the old `10.222.0.3` address is
  not reused.
- **Rspamd** keeps its existing loopback port publications
  (`127.0.0.1:11332-11334`). Redis and Unbound publish no host ports.
- **DNS alias** `podman-rspamd-redis` is preserved through `NetworkAlias=` and
  Aardvark DNS; `config/rspamd/base/redis.conf` remains
  `servers = "podman-rspamd-redis:6379"`.

## 3. Subnet selection and collision method

`10.222.1.0/24` (gateway `10.222.1.1`) was selected because it is adjacent to
the already-used project block, does not overlap `10.222.0.0/24`, and avoids
common Podman defaults (`10.88.0.0/16` etc.). Addresses: gateway
`10.222.1.1`, Redis `10.222.1.2`, Rspamd `10.222.1.3`.

Collision detection is fail-closed in `validate_project_networks_preflight`
(`scripts/common.sh`), called by `scripts/install.sh` and `scripts/start.sh`
before any mutation/start:

1. `podman network ls --format '{{.Name}}'` and `podman network inspect` for
   every existing Podman network (list/inspect errors refuse; they are not
   treated as absence). Any other network whose subnet overlaps
   `10.222.0.0/24` **or** `10.222.1.0/24` causes refusal.
2. `ip -j -4 route show table all` is parsed for host/IPv4 routes overlapping
   either project subnet (inspection/parse errors refuse).
3. Any pre-existing network with a project name must match the exact R06
   identity/config: name, `driver=bridge`, `internal` flag, one subnet and
   gateway, and project/revision labels
   (`io.github.thiagopedro.podman-rspamd.project=podman-rspamd`,
   `io.github.thiagopedro.podman-rspamd.revision=R04`). A same-name
   divergent/foreign network is never adopted or updated by Quadlet.

The laboratory check observed only loopback, the WSL eth0 route
`172.26.224.0/20` and the default Podman network `10.88.0.0/16`, none
overlapping the chosen subnets. **A laboratory-free subnet is not assumed free
in production:** verify host/VPN/container routes for both `10.222.0.0/24` and
`10.222.1.0/24` before deploying; the preflight refuses on observed overlap,
but an operator must still review site-specific VPN/routing policy. R06 does
not alter host routes, firewall or VPN.

## 4. Quadlet implementation notes (Podman 5.4.2)

- New `quadlet/podman-rspamd-redis-net.network` declares `NetworkName`,
  `Driver=bridge`, `Subnet=10.222.1.0/24`, `Gateway=10.222.1.1`,
  `Internal=true`, project/revision labels and `DefaultDependencies=false`.
- Podman 5.4.2 rejects a global `IP=` when a container joins more than one
  network (`--ip can only be used with a single network`). Quadlet supports
  the `podman run --network name:ip=...` syntax, so Rspamd uses, in this order:

  ```ini
  Network=podman-rspamd-net.network:ip=10.222.0.4
  Network=podman-rspamd-redis-net.network:ip=10.222.1.3
  NetworkAlias=podman-rspamd-rspamd
  ```

  The original network is listed first so the IPv4 default route/egress stays
  via `10.222.0.1`; the internal network is second (connected subnet route
  only). The real Quadlet generator emits both network service dependencies
  (`Requires=`/`After=`) for Rspamd. Redis uses
  `Network=podman-rspamd-redis-net.network:ip=10.222.1.2`; Unbound keeps
  `Network=podman-rspamd-net.network` + `IP=10.222.0.2`. The same dual-network
  lines are used by the deployment/lab and stateless Rspamd Quadlets.
- `tests/check_quadlets.sh` runs the real generator and verifies generated
  commands, dependency units and `systemd-analyze verify`; `systemctl --user
  cat` output from the disposable runtime is captured as evidence.

## 5. Lifecycle, ownership and migration/rollback

- **Install/start:** install runs the network preflight before images, state,
  secrets or Quadlets are touched; start repeats it before starting services.
  Quadlet network units use `--ignore` and do not update an existing network,
  so a divergent existing network must be resolved manually by the operator
  (never removed/overwritten automatically by install).
- **Uninstall:** each project network is removed only after (a) strict
  inspection proving expected project identity/config and (b) enumeration of
  all containers proving none (including foreign containers) is attached.
  List/inspect/container-inspect errors refuse removal and make uninstall exit
  non-zero; foreign/divergent networks are left untouched. Normal uninstall
  keeps volumes/state; `--purge` removes only the active profile's owned
  volumes and the state directory. No prune/reset/forced network removal.
- **Migration (no hot migration promise):** switching an existing R05.1 stack
  to R06 uses the stopped, verified sequence:

  ```bash
  bash scripts/stop.sh
  bash scripts/backup.sh --output /path/to/verified-backup
  python3 scripts/backup_manifest.py --from /path/to/verified-backup
  bash scripts/uninstall.sh            # no --purge: keeps volumes, state, secrets files
  # install the R06 tree, same profile marker:
  bash scripts/install.sh
  bash scripts/start.sh
  ```

  Containers/Quadlets/secrets/old network are removed by uninstall; data
  volumes, `~/podman-rspamd` config/marker and local secret files are kept and
  reused. Do not mix old/new containers.
- **Rollback R06 → R05.1:** symmetric: stop, optional verified backup,
  `uninstall.sh` (no purge), then install/start the preserved R05.1 tree with
  the same profile. R05.1 returns to single network `10.222.0.0/24` and Redis
  `10.222.0.3`; data/secrets/profile are preserved. R06 network is not part of
  backup data and backup format remains R05.1 (`backup_format=R05_1`); backups
  from R05.1 restore into R06 and R06 backups restore with R05.1 (network
  topology is recreated by the target revision's Quadlets).
- Functional profile differences from R05.1 remain unchanged (for example,
  rollback from `stateless` to `deployment` keeps Redis keys but deployment's
  local backend does not apply Redis dynconf/history/Hyperscan cache). Legacy
  `podman-rspamd-rspamd-data` volume is still never removed by stateless
  uninstall/purge.

## 6. Security limitation (not absolute isolation)

`Internal=true` removes the external default route/NAT from the Redis network
and blocks direct external connectivity from that network in the tested
rootless Podman 5.4.2 setup. It is **not absolute isolation**: a privileged
host/root, the rootless user controlling the Podman socket/storage, an
authorized container or workload attached to the same internal network, or
Rspamd itself acting as a proxy/forwarder (Rspamd is intentionally dual-homed
and keeps egress for DNS/RBL/maps) can still move traffic. R06 does not prevent
every exfiltration path and does not replace host hardening, least privilege,
monitoring or image patching. Project networks are IPv4-only
(`ipv6_enabled=false`); containers only get link-local IPv6 addresses with no
IPv6 default route.

## 7. Validation summary (disposable user)

All real tests ran as a dedicated disposable rootless user (not the operator's
own account) with fail-closed preflight. Summary of results:

- `tests/static_checks.sh` **46/0**; `tests/check_quadlets.sh` **145/0**
  (generated both networks/internal flag/dependencies/per-network IP/order);
  `tests/check_docs.py` internal and online links PASS.
- `tests/r06_network_tests.sh` **84/0** (stubs: non-internal homonym, wrong
  subnet/labels, overlapping Podman subnet, overlapping host route, list/
  inspect/ip failures, start refusal, uninstall foreign-container/divergent/
  inspect/list refusal, owned removal); `tests/stateless_preflight_tests.sh`
  **92/0**; `tests/profile_backup_tests.sh` **163/0**.
- `tests/redis_isolation_probe.sh` **35/0** against the real Quadlet stack:
  Redis only on `10.222.1.2`, no IPv4/IPv6 default route; direct external IP
  TCP (`1.1.1.1:443`, `8.8.8.8:53`) is `Network is unreachable` from Redis
  while positive controls from host/Rspamd succeed; Redis still reaches
  Rspamd on `10.222.1.3:11333`; Rspamd resolves alias `podman-rspamd-redis` to
  `10.222.1.2`; auth/no-auth/wrong-password and AOF persistence verified.
- `tests/standalone_smoke.sh` **33/0**;
  `tests/deployment_profile_e2e.sh` **92/0**; `tests/isolated_e2e.sh`
  **186/0**; `tests/stateless_e2e.sh` real Quadlet flow **197/0**.
- Retries/test-stability notes (no product/assert weakening): `stateless_e2e`
  had two earlier failures only on a date-dependent benign baseline score from
  `DATE_IN_PAST` (fixture >48 h old); `stateless_checks.py` refreshes the
  fixture `Date` header in memory at send time so the exact score 1.2 assert
  stands. `isolated_e2e` had three external-RBL failures (Spamhaus
  ZEN/PBL returned listing `127.0.0.10` for synthetic TEST-NET IPs
  `192.0.2.11/12/13`); the benign `learn-ham.eml` source IP was changed from
  `192.0.2.12` to `192.0.2.10` (still RFC 5737 documentation range; assertions
  unchanged), after which `isolated_e2e` passed 186/0.
- Real deployment/stateless migration R05.1 → R06 and rollback R06 → R05.1,
  backups/restores (R06 and R05.1 backup restored in R06), lab backup/restore
  and lifecycle passed **135/0** in the disposable user (including three
  running-stack `redis_isolation_probe.sh` 35/0 runs).

## 8. References

- Podman 5.4.2 Quadlet/Systemd unit documentation (Network, Internal):
  <https://docs.podman.io/en/v5.4.2/markdown/podman-systemd.unit.5.html>
- Podman 5.4.2 `network create` (`--internal`, bridge):
  <https://docs.podman.io/en/v5.4.2/markdown/podman-network-create.1.html>
- Podman 5.4.2 `run --network` per-network options (`ip=`, `alias=`):
  <https://docs.podman.io/en/v5.4.2/markdown/podman-run.1.html>
- Podman community discussion #30616 (suggestion to isolate Redis on an
  internal network; mentions Socket Activation and Unix sockets, not adopted
  here): <https://github.com/podman-container-tools/podman/discussions/30616>
  — credit to the participants; not an official endorsement.
