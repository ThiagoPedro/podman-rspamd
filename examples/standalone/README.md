# Standalone image smoke test

The **standalone** mode runs only the derived `podman-rspamd` image, without
Redis or Unbound. It is intended to verify that the image starts and that the
controller liveness endpoint answers. It is **not** the full filtering stack:
Bayes storage, Redis authentication and the internal Unbound resolver are only
configured by the full Quadlet installation (`scripts/install.sh` +
`scripts/start.sh`).

## 1. Build and verify the image

```bash
bash scripts/build-rspamd-image.sh
bash scripts/verify-image.sh --image rspamd
```

This builds `localhost/podman-rspamd:4.3.5-r04` from the digest-pinned official
Rspamd image and verifies it against `images/rspamd/image.lock`.

## 2. Run the container alone

Do **not** expose the controller beyond loopback. The upstream image ships a
default controller password (`q1`); this standalone quick look is for local
smoke testing only.

`--network none` is intentionally **not** used here: Podman cannot publish a
port (`-p`/`--publish`) in that network mode. Podman 5.4.2 starts the container
but discards the port mapping with a warning, so `127.0.0.1:11334` is never
published and the host `/ping` check below fails. Standalone uses the default
rootless Podman network only to publish the loopback port; it is not attached
to the stack's private network and has no Redis or Unbound. Capabilities stay
dropped and `no-new-privileges` is enforced.

```bash
podman run --rm -d --name podman-rspamd-standalone \
  --cap-drop ALL --security-opt no-new-privileges \
  -p 127.0.0.1:11334:11334 \
  localhost/podman-rspamd@sha256:7699a5bbf801e08688bce75d5de26a7017d1c8309ad0d81b68ef1f4ecd7fe186

# Liveness endpoint (unauthenticated by design)
python3 - <<'PY'
import urllib.request
print(urllib.request.urlopen("http://127.0.0.1:11334/ping", timeout=5).read().decode())
PY

podman rm -f podman-rspamd-standalone
```

The documented command is validated by `tests/standalone_smoke.sh` (isolated
Podman storage, loopback port `11334`). For a real deployment, use the Quadlet
installation described in the main README; it replaces the default controller
password with a generated secret, removes loopback trust and wires Redis and
Unbound on the private network.
