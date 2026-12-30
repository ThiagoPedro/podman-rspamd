SHELL := /bin/bash
.DEFAULT_GOAL := help

.PHONY: help build image unbound-image verify verify-rspamd verify-unbound \
        quadlet-check static-check docs-links test-isolated test-deployment \
        test-standalone test-stateless test-safety test-r06-probe install start stop uninstall export-rspamd export-unbound

help:
	@echo "podman-rspamd targets"
	@echo "  make image            Build the derived podman-rspamd OCI image and verify images/rspamd/image.lock"
	@echo "  make unbound-image    Build the local Unbound image (reviewed relock only; fails if digest drifts)"
	@echo "  make verify           Verify the podman-rspamd and Unbound images against their locks"
	@echo "  make quadlet-check    Generate units from quadlet/ in a temp dir and validate them"
	@echo "  make static-check     Shell/Python syntax, Containerfile policy, docs links, public-tree audit"
	@echo "  make docs-links       Check documentation links (use --online via tests/check_docs.py for external URLs)"
	@echo "  make test-isolated    Full isolated E2E (lab profile); requires UNBOUND_OCI_ARCHIVE=/path/unbound_..._oci.tar"
	@echo "  make test-deployment  Isolated deployment-profile E2E; requires UNBOUND_OCI_ARCHIVE=/path/unbound_..._oci.tar"
	@echo "  make test-standalone  Isolated standalone smoke test of the documented command (port 11334)"
	@echo "  make test-stateless   Real Quadlet stateless/rollback E2E (disposable test user ONLY; set PODMAN_RSPAMD_ALLOW_HOME_QUADLET_TEST=1)"
	@echo "  make test-safety      Stubbed C1 preflight, C2/C3 profile/backup/restore and R06 two-network safety suites"
	@echo "  make test-r06-probe   Read-only R06 Redis isolation probe against a running deployment/lab/stateless stack"
	@echo "  make install          Install config/secrets/Quadlets in ~/podman-rspamd (does not start services)"
	@echo "  make start            Start and wait for health/readiness"
	@echo "  make stop             Stop services (data preserved)"
	@echo "  make uninstall        Remove units/containers/secrets/network (data volumes preserved)"
	@echo "  make export-rspamd    Export the locked podman-rspamd image to an OCI archive outside the repo"
	@echo "  make export-unbound   Export the locked Unbound image to an OCI archive outside the repo"

image build:
	bash scripts/build-rspamd-image.sh

unbound-image:
	bash scripts/build-unbound-image.sh

verify: verify-rspamd verify-unbound

verify-rspamd:
	bash scripts/verify-image.sh --image rspamd

verify-unbound:
	bash scripts/verify-image.sh --image unbound

quadlet-check:
	bash tests/check_quadlets.sh

static-check:
	bash tests/static_checks.sh

docs-links:
	python3 tests/check_docs.py --root .

test-isolated:
	@test -n "$$UNBOUND_OCI_ARCHIVE" || { echo "Set UNBOUND_OCI_ARCHIVE=/path/to/unbound_1.26.3-deb13u1-r02_oci.tar"; exit 2; }
	bash tests/isolated_e2e.sh --unbound-archive "$$UNBOUND_OCI_ARCHIVE"

test-deployment:
	@test -n "$$UNBOUND_OCI_ARCHIVE" || { echo "Set UNBOUND_OCI_ARCHIVE=/path/to/unbound_1.26.3-deb13u1-r02_oci.tar"; exit 2; }
	bash tests/deployment_profile_e2e.sh --unbound-archive "$$UNBOUND_OCI_ARCHIVE"

test-standalone:
	bash tests/standalone_smoke.sh

test-stateless:
	@test "$$PODMAN_RSPAMD_ALLOW_HOME_QUADLET_TEST" = "1" || { echo "Set PODMAN_RSPAMD_ALLOW_HOME_QUADLET_TEST=1 and run ONLY as a disposable test user"; exit 2; }
	bash tests/stateless_e2e.sh

test-safety:
	bash tests/stateless_preflight_tests.sh
	bash tests/profile_backup_tests.sh
	bash tests/r06_network_tests.sh

test-r06-probe:
	bash tests/redis_isolation_probe.sh

install:
	bash scripts/install.sh

start:
	bash scripts/start.sh

stop:
	bash scripts/stop.sh

uninstall:
	bash scripts/uninstall.sh

export-rspamd:
	bash scripts/export-image.sh --image rspamd

export-unbound:
	bash scripts/export-image.sh --image unbound
