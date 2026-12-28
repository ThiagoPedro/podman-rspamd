# Examples

| Path | Purpose |
| --- | --- |
| `standalone/README.md` | Run the derived `podman-rspamd` image alone for an image smoke test (no Redis/Unbound stack) |
| `quadlet-dropin/10-resource-limits.conf` | Optional systemd drop-in example for resource limits on the Rspamd unit |
| `mta-milter/README.md` | Generic MTA integration notes for the loopback Milter endpoint |
| `ci/validate.yml` | **Proposal only** for a validation-only GitHub Actions workflow. It is not active (not under `.github/workflows/`) and performs no publication. Enabling CI requires maintainer approval. |
| `ci/README.md` | How the proposed workflow is intended to be reviewed/enabled (validation only, no registry or release steps) |

All examples use synthetic values and loopback addresses. Never put real
credentials or real mail data in example files.
