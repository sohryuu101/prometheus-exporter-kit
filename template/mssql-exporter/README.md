# MSSQL exporter offline package

Copy this whole directory to a Linux/amd64 server. It includes the binary
archive under `dist/`, the pinned upstream hash in `SHA256SUMS`, installer, SQL
config and service templates.

The SQL login must have `VIEW SERVER STATE` on each instance (upstream's
collector also asks for `VIEW ANY DEFINITION`); reading backup history also
needs access to `msdb.dbo.backupset`. Without these the install still succeeds,
but the DMV-based metrics (connections, performance counters, I/O stalls, backup
age) are silently missing while the rest scrape normally.

1. Run `sudo ./install.sh` from this directory. It verifies the archive, then
   prompts for the two database addresses (`TARGET_IP_MAIN`, `TARGET_IP_BACKUP`;
   `IP` or `IP:port`, default port 1433), the SQL username and the hidden
   password, checks the rendered config with `-config.check`, and writes it with
   owner-only permissions under `/etc/mssql_exporter/`. Pre-set `TARGET_IP_MAIN` /
   `TARGET_IP_BACKUP` / `MSSQL_SA_USER` in the environment to skip those prompts.
2. Prometheus job: after installing, run
   `template/prometheus-jobs/render-job.sh mssql` and paste the YAML into Prometheus.

Nothing site-specific or secret is saved in the package. Re-running the
installer offers the saved answers as defaults (Enter keeps them), so it is also
how the addresses or credentials are changed.

## Connection encryption

The DSNs use `encrypt=true`, so the SQL login and results travel over TLS.
`TrustServerCertificate=true` is the default because most SQL Servers present a
self-signed certificate; that stops passive sniffing but not an active
man-in-the-middle. Once the server has a certificate this host trusts, install
with `MSSQL_TRUST_CERT=false` to validate it. `MSSQL_ENCRYPT=disable` exists only
for servers that cannot do TLS 1.2, and prints a warning. Both choices are saved
with the other settings, and an upgrade keeps whatever the running config uses.

## Network exposure

The exporter has no authentication of its own and listens on `:9399`. The
installer asks for `PROMETHEUS_ALLOW` (comma-separated IPs/CIDRs of the
Prometheus server; pre-set it in the environment to skip the prompt) and writes
`/etc/systemd/system/<unit>.d/10-ip-allow.conf` with `IPAddressDeny=any` and
`IPAddressAllow=localhost <those addresses>` plus the two database addresses, which the exporter itself must reach. Leaving it empty keeps an
existing restriction, or leaves the port open with a warning.

systemd enforces this only from v235 with cgroup v2 (EL8 in its default cgroup
v1 mode and EL7 do not); the installer warns when it cannot, and the host
firewall must then do the job instead.

## Update, change config, roll back

| Task | Command |
|---|---|
| Change addresses, login, password or TLS | `sudo ./install.sh` (saved values are the defaults; Enter on the password keeps it) |
| Refresh queries / unit, upgrade the binary (new package) | `sudo ./install.sh --update` (no prompts) |
| Undo the last change | `sudo ./install.sh --rollback` |
| Preview any of these | add `--dry-run` |

- The answers are saved in `/etc/mssql_exporter/install.env` (root, mode 0600),
  so `--update` needs no prompts and can run without a terminal. The password is
  stored there in plain text, as it already is in `config.yml`.
- Every run stages `<file>.new` for the binary, `config.yml`, the reference
  `config.yml.tmpl`, the unit and `install.env`, checks the new config with
  `-config.check`, and only then moves the files that differ into place. A failed
  check changes nothing.
- Replaced files are kept as `<file>.bak`; files the run created are listed in
  `rollback-created.list`. `--rollback` restores exactly that run (after a first
  install it removes the exporter). Running it twice gives the same result.
- A run with no differences does not restart the service and keeps the previous
  backups. If the service does not stay up for about 12 seconds after a restart,
  the installer rolls back on its own and exits non-zero.
- Hosts installed before this change have no `install.env`. The installer then
  reads the values back from the existing install: the `sqlserver://` lines in
  `config.yml` (this installer), or `mssql_exporter.env` plus `config.yml` /
  `config.yml.tmpl` (the legacy kit). It saves them to `install.env` and says
  which ones it found. A value it cannot read cleanly (e.g. a raw password with
  `@` and no env file) is left out, and `--update` asks for a plain run.
- Moving a legacy-kit host to this package replaces its unit (no more
  `EnvironmentFile` / `envsubst`) and its config with this template. `--rollback`
  puts the old unit and config back.
