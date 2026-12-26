# monitor: ntfy health monitor (postfiat-monitor)

Install, configuration and the end-to-end test are described in the main [README](../README.md) (section
"Monitoring add-on (ntfy alerts)"). `install-monitor.sh` installs `/usr/local/bin/postfiat-monitor`, `postfiat-monitor.service` and the
5-minute `postfiat-monitor.timer`, creates `/etc/postfiat-monitor.env` (mode 600) if it is missing, and installs the
shared pager `pft-push` (`../quiet-alerts`) with its redaction module (`../ntfyaudit`) when they are not there yet.

## Uninstall

```bash
curl -fsSL https://raw.githubusercontent.com/darkmatter-sudo/postfiat-validator-installer/main/monitor/install-monitor.sh | sudo bash -s -- --uninstall
```

Removes the two units, `/usr/local/bin/postfiat-monitor` and `/var/lib/postfiat-monitor`. Kept:

- `/etc/postfiat-monitor.env` (the ntfy topic; other add-ons read the same file) and `/var/log/postfiat-monitor.log`;
- the shared pager: `/usr/local/bin/pft-push`, `/usr/local/lib/pft-ntfyaudit/redact_ntfyaudit.py` and its spool
  `/var/lib/pft-push`. Every add-on that pages goes through them; remove them by hand only when no add-on is left
  (`../ntfyaudit/install.sh --uninstall` refuses while the installed `pft-push` still uses the redactor).
