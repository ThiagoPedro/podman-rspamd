# MTA integration notes (Milter)

The Rspamd proxy worker exposes a **Milter-only** endpoint on loopback:

| Endpoint | Protocol | Use |
| --- | --- | --- |
| `127.0.0.1:11332` | Sendmail Milter (v6) | MTA integration (Postfix, Sendmail, Exim, hMailServer and others with Milter support) |
| `127.0.0.1:11333` | HTTP `/checkv2` | Direct scan API |
| `127.0.0.1:11334` | HTTP controller | UI/API; `/ping` liveness, `/ready` and `/stat` authenticated |

The proxy worker keeps `milter = yes` and accepts synthetic sessions in the test
suite: benign messages are accepted, GTUBE is rejected with
`554 5.7.1 Gtube pattern`, and plain HTTP requests on port `11332` are refused.

## Postfix example (same host, loopback)

```ini
# /etc/postfix/main.cf
smtpd_milters = inet:127.0.0.1:11332
non_smtpd_milters = inet:127.0.0.1:11332
milter_protocol = 6
milter_default_action = tempfail
```

- Keep Rspamd on the same host (loopback) or tunnel securely; the Milter
  protocol is plaintext and must not be exposed to untrusted networks.
- `milter_default_action = tempfail` avoids accepting mail unchecked when the
  Milter is unavailable; choose the fail-open/fail-closed policy for your site.
- If your MTA runs on another host or in a container, do not publish
  `11332` on a public interface. Use a private tunnel or a reverse proxy with
  access controls designed for Milter traffic.
- After changing MTA settings, restart/reload the MTA and test with a synthetic
  message (`tests/fixtures/benign.eml` and `tests/fixtures/gtube.eml`).
