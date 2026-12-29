# Stateless profile: Hyperscan compiled-cache backend in Redis.
# Included inside worker "hs_helper" (upstream worker-hs_helper.conf merges
# local.d/worker-hs_helper.inc). The hs_helper process remains part of Rspamd;
# only its cache is stored in Redis, keeping /var/lib/rspamd ephemeral.
# - Servers and password are inherited from the global `redis { ... }` section
#   when the `redis` subsection has no servers (lua_hs_cache.lua fallback).
# - Key namespace: podman_rspamd_zhs:<platform_id>:<cache_key> (zstd payload).
# - TTL: 30 days (2592000 s), refreshed on reads; stale/corrupt entries are
#   discarded and recompiled by hs_helper on the next start.
cache_backend = "redis";
redis {
  prefix = "podman_rspamd_zhs";
  ttl = 2592000;
  refresh_ttl = true;
  compression = true;
}
