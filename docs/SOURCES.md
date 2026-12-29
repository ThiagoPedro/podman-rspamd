# Sources and references

References consulted while preparing this repository (accessed 2026-12-28) and
how each influenced the project. No source code was copied from these projects;
their conventions and documentation were used as guidance.

| Reference | URL | Used for |
| --- | --- | --- |
| PodmanHello (`containers/PodmanHello`) | [https://github.com/containers/PodmanHello](https://github.com/containers/PodmanHello) | Repository layout for a Containerfile-based Podman image project: root `Containerfile`, `.containerignore`, `.gitignore`, `Makefile`, `README.md`, `SECURITY.md`, licenses |
| Podlet (`containers/podlet`) | [https://github.com/containers/podlet](https://github.com/containers/podlet) | Quadlet conventions and documentation references; confirmation that Quadlet files are generated from Podman commands; `CONTRIBUTING`/`SECURITY` structure patterns |
| Rspamd official image (`rspamd/rspamd-docker`) | [https://github.com/rspamd/rspamd-docker](https://github.com/rspamd/rspamd-docker) | Official image contract: Debian `trixie-slim` base, unprivileged `11333:11333`, worker layout/ports (proxy 11332, normal 11333, controller 11334), `RSPAMD_LOCAL_ADDR=*`, `RSPAMD_LOG_TYPE=console`, `/var/lib/rspamd` volume, controller default-password warning, `/ping` healthcheck endpoint, `local.d`/`override.d` configuration model, Apache-2.0 licensing and FastText model attribution |
| Rspamd documentation | [https://docs.rspamd.com/](https://docs.rspamd.com/) | Worker/controller behaviour, `local.d` merge semantics, configuration and Milter operation |
| OCI image-spec annotations | [https://github.com/opencontainers/image-spec/blob/main/annotations.md](https://github.com/opencontainers/image-spec/blob/main/annotations.md) | Pre-defined `org.opencontainers.image.*` annotation/label keys (title, description, version, revision, created, source, documentation, vendor, licenses, base.name, base.digest) and reverse-DNS custom label namespace |
| Podman Quadlet documentation (`podman-systemd.unit(5)`) | [https://docs.podman.io/en/latest/markdown/podman-systemd.unit.5.html](https://docs.podman.io/en/latest/markdown/podman-systemd.unit.5.html) | Quadlet sections/keys (`Container`, `Network`, `Volume`, `Quadlet`), `DefaultDependencies=false`, `QUADLET_UNIT_DIRS` and generator debugging with `--dryrun`, `systemd-analyze verify`, `PublishPort`, `Secret`, `Health*`, `Pull`, `Image` |
| Podman documentation | [https://docs.podman.io/](https://docs.podman.io/) | Rootless operation, `podman save/load` OCI archive formats, `podman run` security options (`--cap-drop`, `--security-opt no-new-privileges`, `--read-only`), secrets, volumes, healthchecks, `podman unshare` |
| GitHub Docs — Working with the Container registry | [https://docs.github.com/en/packages/working-with-a-github-packages-registry/working-with-the-container-registry](https://docs.github.com/en/packages/working-with-a-github-packages-registry/working-with-the-container-registry) | GitHub Container Registry concepts for future manual publication: OCI/Docker schema support, pull by digest, `org.opencontainers.image.source`/`.description`/`.licenses` package metadata labels, token scopes for future `podman push` (documented as future work only) |
| NLnet Labs Unbound | [https://nlnetlabs.nl/projects/unbound/about/](https://nlnetlabs.nl/projects/unbound/about/) | Recursive resolver, DNSSEC validation, root hints usage, hardening options |
| Debian root data (`dns-root-data`) | [https://packages.debian.org/trixie/dns-root-data](https://packages.debian.org/trixie/dns-root-data) | Root hints (`/usr/share/dns/root.hints`) and root trust anchor (`/usr/share/dns/root.key`) shipped by the Debian package used in the Unbound image |
| Redis | https://redis.io/ and https://github.com/redis/redis | Redis 8.x configuration (`requirepass`, `protected-mode`, AOF/RDB persistence) and upstream tri-license (AGPLv3/RSALv2/SSPLv1) |
| Docker Official Image for Redis | [https://hub.docker.com/_/redis](https://hub.docker.com/_/redis) | Debian-based `8.12.2-trixie` image and unprivileged `redis` user behaviour |
| Open Container Initiative image-spec | [https://github.com/opencontainers/image-spec](https://github.com/opencontainers/image-spec) | OCI image layout, manifests, configs, layers and digest semantics used by the archive validator |
| Rspamd 4.3.5 upstream source (tag `4.3.5`, source tarball SHA-256 `517f2b539679a016dac3b80b505f170eef8436f6fbf47ed7e90c6fe74095f668`) | [https://github.com/rspamd/rspamd/tree/4.3.5](https://github.com/rspamd/rspamd/tree/4.3.5) | `--lua-env` loading (`src/lua/lua_common.c`), Lupa filters `mandatory`/`pbkdf`, `lua_dynconf` Redis backend (`rspamd_dynconf`), `history_redis` plugin, `hs_helper`/`lua_hs_cache.lua` Redis backend, `worker-hs_helper.inc`, GTUBE passthrough and DBDIR state usage (read-only reference; no code copied) |
| Rspamd configuration templates, history_redis, migration and Redis docs (accessed 2026-12-28) | [templates](https://docs.rspamd.com/configuration/templates/), [history_redis](https://docs.rspamd.com/modules/history_redis/), [migration](https://docs.rspamd.com/tutorials/migration/), [redis](https://docs.rspamd.com/configuration/redis/) | Documented Lupa/`--lua-env`/`mandatory`/`pbkdf` guidance, history compression/TTL, 4.3.1 dynconf move and 4.3.5 migration notes |
| Podman 5.4.2 `podman-run(1)` / `podman-systemd.unit(5)` | [run](https://docs.podman.io/en/v5.4.2/markdown/podman-run.1.html), [quadlet](https://docs.podman.io/en/v5.4.2/markdown/podman-systemd.unit.5.html) | Podman secret `type=env`/file targets, `--mount type=tmpfs` options (`tmpfs-size`, `tmpfs-mode`, `chown=true`), Quadlet `Secret`/`PodmanArgs`/`Exec` semantics |

## Homologated baseline within this project

- Rspamd 4.3.5, Redis 8.12.2 and Unbound 1.26.3 identities were validated in
  the project's earlier internal baseline revisions (R01–R03) and are preserved
  here: the Unbound image and lock are byte-identical, and the official Rspamd
  base digest is reused as the `FROM` of the derived image.
- R03 established the OCI export/import mechanism reused here:
  `podman save --format oci-archive --uncompressed`, SHA-256 sidecar, static
  manifest/layer validation, isolated-storage import verification, fail-closed
  rejection of default (gzip) saves, and `ensure-image` accepting imported
  images without rebuild.

## Notes on mutable references

URLs and upstream documentation may change. Image identities in this repository
are protected by digest locks, not by URLs. External links in documentation are
checked by `python3 tests/check_docs.py --online`.
