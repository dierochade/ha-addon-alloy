# Alloy - a Home Assistant app

Ship Home Assistant OS logs to [Grafana Loki](https://grafana.com/oss/loki/) using [Grafana Alloy](https://grafana.com/docs/alloy/latest/) — the modern replacement for the deprecated Promtail add-on.

## Status

This is a maintained fork of [sporqist/ha-addon-alloy](https://github.com/sporqist/ha-addon-alloy) that builds and publishes its own images (`ghcr.io/dierochade/ha-addon-alloy`).

Upstream has merged nothing since 1.21.3 (2026-11-01), and its CI has been failing since 2026-11-13. This fork's fixes are offered upstream; open there are [#50](https://github.com/sporqist/ha-addon-alloy/pull/50) (the CI fix), [#51](https://github.com/sporqist/ha-addon-alloy/pull/51) (`host_label`) and upstream's own [#38](https://github.com/sporqist/ha-addon-alloy/pull/38) (`openssl.cnf`), which this fork carries.

## Why?

The official Promtail add-on (v2.2.0) bundles Promtail 2.6.1, which cannot read the compact journal format introduced in systemd 252+ (HAOS 11+). This means **Promtail silently fails to ship logs on modern HAOS installations**.

Grafana Alloy is the official successor to Promtail, Grafana Agent, and Grafana Agent Flow. It uses a component-based pipeline architecture and has native systemd journal support that works with all journal formats.

## Installation

1. Open **Settings** > **Apps** > **Install app**
2. Select **Menu** (three dots, top-right) > **Repositories** > **Add**
3. Enter: `https://github.com/dierochade/ha-addon-alloy` and select **Add**
4. Find **Alloy** (or **Alloy (host metrics)**) in the store and click **Install**. Install one of them, not both.

Coming from upstream's app or a local build: this is a different app to Home Assistant. Install it, copy the options over (⋮ > **Edit in YAML**), stop the old one, start this one. On its first start it reads back up to 7 hours of journal.

## Configuration

Set `loki_url` to your Grafana Loki push endpoint:

```yaml
loki_url: "http://192.168.1.45:3100/loki/api/v1/push"
log_level: info
```

A Loki that needs authentication (Grafana Cloud, a reverse proxy, a multi-tenant setup) takes `loki_username`/`loki_password`, `loki_bearer_token` or `loki_tenant_id`. Every option is described in [DOCS.md](alloy/DOCS.md).

## What gets shipped

All systemd journal entries from HAOS, including:
- Home Assistant Core logs
- App container logs
- Supervisor logs
- Host system logs (kernel, networkd, etc.)

Stream labels by default: `job` (`systemd-journal`), `hostname`, `unit` and `level` (the journal priority). `host_label` replaces `hostname` with a fixed `host` label. `syslog_identifier`, `container_name`, `transport` and `priority` can be added as labels or carried as structured metadata; both are off by default, because every extra label multiplies the streams in your Loki.

Optionally, Home Assistant's Prometheus metrics (and with `self_metrics` Alloy's own) go to a Prometheus remote-write endpoint; **Alloy (host metrics)** adds the host's CPU, memory, load, disk, pressure and temperatures.

## Debug UI

Grafana Alloy's unauthenticated debug UI listens on loopback only by default. Turn on `debug_ui` and map `12345/tcp` in the app's Network settings only while debugging.

## What this fork changes

On top of upstream 1.21.3:

- **No log loss in a Loki outage.** `loki_max_retries` defaults to `0`, retry until Loki is back; the journal is the buffer. Alloy's own default dropped a batch after about 10 minutes.
- **Crash loops end.** Three Alloy crashes within 60 seconds stop the app instead of restarting it forever in place, so it shows as stopped, and the Watchdog (when on) restarts it.
- **Better levels.** `level_from_message` takes the leftmost level in a line, lowercase ones included (`info:`), so an app's stderr no longer arrives as `error`.
- **New options:** `host_label`, `strip_ansi` (terminal colour codes), `multiline_containers` (Python tracebacks as one entry), `self_metrics`, `debug_ui`.
- **Hardening.** Alloy's HTTP server on loopback, no `/debug/pprof`, no support bundle, no Supervisor token for Alloy; credentials masked in the log and a warning for credentials over `http://`; a narrower AppArmor profile.
- **Home Assistant OS fix.** AppArmor allows the healthcheck's read of `openssl.cnf`, which HAOS's AppArmor 3.1.7 denied every 30 seconds.
- **CI.** Works again with the runner's AppArmor-confined `runc`; compiles the profile against HAOS's AppArmor version; least-privilege jobs, no `tj-actions`, shellcheck.

Kept from upstream (sporqist), on top of the original [ecohash-co/ha-addon-alloy](https://github.com/ecohash-co/ha-addon-alloy):

- **AppArmor enabled** with a custom profile, in enforce mode.
- **Pre-built images** on GHCR from the `home-assistant/builder` actions; the HA host pulls and never builds. Each version is published once and its tag never changes, so one version is one image on every host.
- **An end-to-end gate in CI:** every change runs the image under its profile against a real journal and a real Loki, with zero AppArmor denials allowed.
- **Checksum-verified Grafana Alloy download** against Grafana's published `SHA256SUMS`.
- **Renovate** tracks Grafana Alloy releases, the base image and the actions; the app version is the Grafana Alloy version plus an app revision (`1.22.0.5`).

Full history: [CHANGELOG.md](alloy/CHANGELOG.md).

## License

MIT

---

The Grafana Labs Marks are trademarks of Grafana Labs. We are not affiliated with, endorsed or sponsored by Grafana Labs or its affiliates.
