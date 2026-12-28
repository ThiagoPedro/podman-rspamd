# Shared base options (included inside the options { ... } block).
# DNS lookups used for scoring (RBL, SPF, DKIM, DMARC, URLs) go to the
# internal Unbound resolver on the private Podman network 10.222.0.0/24
# (static address 10.222.0.2:5335). Rspamd does not fall back to the host
# resolver for scoring lookups.
dns {
    nameserver = ["10.222.0.2:5335"];
    timeout = 2s;
    retransmits = 3;
    sockets = 8;
}

# Rspamd 4.3.5 warns when task_timeout is below the theoretical worst-case
# symbol cache timeout (14 s: ARC_CHECK/ARC_SIGNED 10 s and other top symbols).
# 15 s covers that bound with a small margin and keeps `rspamadm configtest`
# free of the warning. Recalibrate against your MTA/Milter timeouts.
task_timeout = 15s;
