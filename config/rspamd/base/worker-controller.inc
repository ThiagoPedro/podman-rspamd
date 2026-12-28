# Included inside worker "controller" (local.d merges over upstream defaults).
# The password hash is supplied at runtime through the Podman secret
# podman-rspamd-controller-auth, mounted read-only at
# /run/secrets/podman-rspamd-controller-auth. No credential is stored here.
# try=false is intentional: if the secret is missing, startup fails closed.
.include(try=false; priority=1) "/run/secrets/podman-rspamd-controller-auth"

# Do not trust loopback/client addresses for password-less controller access.
# This replaces the upstream default secure_ip list (127.0.0.1/::1), so
# requests arriving through rootless port forwarding still require credentials.
# 192.0.2.1 (TEST-NET-1) is not assigned on the private network.
secure_ip = "192.0.2.1";

static_dir = "${WWWDIR}";
# Clients must not be able to ask Rspamd to read arbitrary container files.
allow_file_and_shm_inputs = false;
