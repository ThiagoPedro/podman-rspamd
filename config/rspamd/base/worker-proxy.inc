# Included inside worker "rspamd_proxy" (Milter/proxy on 11332/tcp).
# Milter mode stays enabled (upstream default) and the upstream remains the
# local normal worker; only unsafe client-named inputs are disabled.
milter = yes;
allow_file_and_shm_inputs = false;
