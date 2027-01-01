# Alloy - Home Assistant apps for Grafana Loki

Ship the Home Assistant OS systemd journal to [Grafana Loki](https://grafana.com/oss/loki/) with [Grafana Alloy](https://grafana.com/docs/alloy/latest/), and optionally metrics to Prometheus. A replacement for the deprecated Promtail add-on, which cannot read the journal of HAOS 11 and later.

> **Written with AI assistance.** Most of this code was written with Claude Code, here and in dierochade's fork. Codex helped adapt the log options and write the pipeline tests. Read the code before you rely on it. Every release has to pass an automated test gate first (see *Build and updates* below).

## Which app?

Install only **one** of these, never both:

- **Alloy** - for most users. Ships the Home Assistant logs to Loki. Can also send Home Assistant's Prometheus metrics.
- **Alloy (host metrics)** - if you also want metrics of the Home Assistant machine itself in Prometheus: CPU, memory, load, disk I/O, filesystem usage, memory pressure, temperatures. Needs a Prometheus remote-write endpoint. Everything else is the same as **Alloy**.

## Installation

1. Open **Settings** > **Apps** > **Install app**
2. Select **Menu** > **Repositories** > **Add**
3. Enter `https://github.com/sporqist/ha-addon-alloy` and select **Add**
4. Install **Alloy** or **Alloy (host metrics)**
5. Set `loki_url` (**Alloy (host metrics)** also needs `metrics_remote_write_url`, or `host_metrics: false`), start the app, and turn on **Watchdog** on its Info tab

Switching from another Alloy app: install this one, copy the options over (⋮ > **Edit in YAML**), stop the old one, start this one.

## Configuration

The only required option of **Alloy** is your Loki push endpoint:

```yaml
loki_url: "http://xxx.xxx.xxx.xxx:3100/loki/api/v1/push"
```

**Alloy (host metrics)** ships host metrics by default, so it also needs a Prometheus remote-write endpoint (`metrics_remote_write_url`) and refuses to start without one. Set `host_metrics: false` to run it without.

All options: [alloy/DOCS.md](alloy/DOCS.md) and [alloy-host/DOCS.md](alloy-host/DOCS.md), or the app's **Documentation** tab.

## Features

**Logs**
- The whole HAOS journal: Core, Supervisor, every app, the host
- Basic auth, bearer token or tenant ID
- Labels: `job`, `hostname`, `unit`, `level`; optional `syslog_identifier`, `container_name`, `transport`, `priority`
- `host_label`: a fixed `host` label instead of `hostname`
- Rename the `container_name` label or metadata key with `container_label`
- Structured metadata
- Levels read from the message (`level_from_message`), with optional fallback to `info` for unmarked stderr from selected containers (`stderr_info_containers`)
- Colour codes removed (`strip_ansi`)
- Python tracebacks joined into one entry (`multiline_containers`)
- A Loki outage delays lines instead of losing them (`loki_max_retries`); limits: a restart during the outage loses what is in memory, and a start never reads back more than 7 hours of journal (see `DOCS.md`)
- Your own Grafana Alloy configuration (`additional_config`, `raw_config`)

**Metrics (optional)**
- Home Assistant's `/api/prometheus` to Prometheus remote write
- Grafana Alloy's own metrics (`self_metrics`)
- Host metrics (**Alloy (host metrics)**)

**Safety and operation**
- AppArmor in enforce mode
- Crash loops stop the app instead of repeating
- Debug UI on loopback only (`debug_ui` for debugging), no profiling endpoints, no support bundle
- Credentials in protected files and masked in the log
- Health check

**Build and updates**
- Pre-built images on GHCR, published once per version
- Grafana Alloy verified against Grafana's checksums
- CI test gate: the image under its AppArmor profile against a real journal, Loki and Prometheus
- Renovate updates Grafana Alloy and the base image automatically
- Version = Grafana Alloy version + app revision (`1.23.0.3`); see [CHANGELOG.md](alloy/CHANGELOG.md)

## Checking the log pipeline

Run `bash .github/scripts/test-pipeline.sh` from the repository root with the
base image pinned in `alloy-host/Dockerfile` already cached in Docker. The test
uses the local generator and the image's Grafana Alloy binary. Pass a local
image name to test the generator inside that image instead, as CI does.
Synthetic records travel over container loopback to an echo sink. No host
journal, published ports, external connections or registry pulls are needed.

## Credits

This add-on stands on the work of others. Thank you to:

- [ecohash-co/ha-addon-alloy](https://github.com/ecohash-co/ha-addon-alloy) by Jordan Miller, who created the add-on. This repository is a fork of it and added AppArmor, the CI test gate, pre-built images, Renovate and the host-metrics variant.
- [dierochade](https://github.com/dierochade), who fixed the test gate when it broke and wrote `host_label`, `strip_ansi`, `multiline_containers`, `loki_max_retries`, `self_metrics`, the crash-loop stop and a round of hardening in [their fork](https://github.com/dierochade/ha-addon-alloy). All of it is merged here.
- [jsmith432](https://github.com/jsmith432/ha-addon-alloy/blob/753336f0450b2f1406a9acb05a166586ff770d2f/tests/test-pipeline.sh) for the idea of feeding synthetic lines into the generated process with the real Alloy binary and checking the output in `loki.echo`.
- [Xaponeis](https://github.com/Xaponeis/ha-addon-alloy/pull/2) for the ideas of renaming the container field at the end of the pipeline and choosing a stderr fallback per container.

## License

MIT

---

The Grafana Labs Marks are trademarks of Grafana Labs. We are not affiliated with, endorsed or sponsored by Grafana Labs or its affiliates.
