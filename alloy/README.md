# Alloy

![Supports amd64 Architecture](https://img.shields.io/badge/amd64-yes-green.svg)
![Supports aarch64 Architecture](https://img.shields.io/badge/aarch64-yes-green.svg)

Ship Home Assistant OS systemd journal logs to Grafana Loki using Grafana Alloy.

Replaces the abandoned Promtail add-on, which fails on HAOS 11+ due to the systemd 252+ compact journal format.

Maintained fork of sporqist/ha-addon-alloy (itself based on ecohash-co/ha-addon-alloy): AppArmor on, images pre-built by CI and verified against Grafana's checksums, dependencies tracked by Renovate. The fork adds no log loss during a Loki outage, an end to crash loops, better level detection, new options (`host_label`, `strip_ansi`, `multiline_containers`, `self_metrics`) and a hardened HTTP server.

For full documentation, see the **Documentation** tab after installing.

---

The Grafana Labs Marks are trademarks of Grafana Labs. We are not affiliated with, endorsed or sponsored by Grafana Labs or its affiliates.
