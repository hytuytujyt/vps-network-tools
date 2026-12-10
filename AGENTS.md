# AGENTS.md

This repository provides a single-file interactive VPS installer (`install_reality.sh`) for `sing-box` (VLESS Reality / Hysteria2) and low-memory `lean` cores (Xray / standalone Hysteria).

## Source of Truth & Build Rules

- **Do NOT edit `install_reality.sh` directly.** It is a generated bundle artifact.
- Edit source modules under `src/` and standalone runtime scripts under `tools/`.
- `src/*.sh` modules are concatenated in lexicographical order by `scripts/build.sh`, and lines matching `# @@EMBED:tools/...@@` inside heredocs are replaced verbatim with the corresponding file in `tools/`.
- Note: pushing changes in `src/` or `tools/` directly to `main` triggers `.github/workflows/build-and-check.yml`, which validates the code and automatically commits the rebuilt `install_reality.sh` if checks pass.
- When working locally in a Linux/macOS/WSL environment, run `bash scripts/build.sh` before committing so `install_reality.sh` stays in sync (`bash scripts/build.sh --check` verifies exact match).

## Repository Map

- `src/00_header.sh`: Bash guard, logging helpers, port/host/mode validators, `init_settings`, downloads, low-memory streaming.
- `src/10_lean_core.sh`: Low-memory `lean` core installation (Xray + standalone Hysteria), log policy, process ownership checks.
- `src/20_singbox_core.sh`: `sing-box` binary staging, Reality target probing, UUID/keypair generation.
- `src/25_tls_acme.sh`: TLS pair validation, `acme.sh` Cloudflare DNS-01 setup, Let's Encrypt & HY2 cert preparation.
- `src/30_config_service.sh`: Node config generation/merging/backups, systemd/OpenRC service management, transactional rollback.
- `src/35_firewall_logrotate.sh`: `ufw` / `firewalld` rules and `logrotate` configuration.
- `src/40_outputs.sh`: Client profile JSON/URI rendering, publication, `shownode` staging (embeds `tools/shownode.py`).
- `src/45_diagnostics_check.sh`: Install diagnostics export, HY2 UDP listener check, `SELF_CHECK=1` protocol verification.
- `src/50_ssh_tools.sh`: SSH pubkey/keypair helpers, aliases, `closepwd` and `sshkey` installation (embeds `tools/closepwd.sh`, `tools/sshkey.sh`).
- `src/55_hy2_hop.sh`: HY2 local `nftables` port hopping setup (embeds `tools/hy2-hop.sh`).
- `src/60_node_switches.sh`: Independent `vless`/`hy2` ingress switches via `nftables` (embeds `tools/node-switch.py`).
- `src/70_wizard.sh`: Installer lock, `jq` bootstrap, cleanup/daemonize on HUP, interactive wizard.
- `src/80_uninstall.sh`: Ownership-verified `--uninstall` flow (embeds `tools/uninstall-nft.py`).
- `src/90_memory_tx.sh`: Cgroup memory detection, transaction initialization, low-memory core pausing.
- `src/99_main.sh`: `main()` entrypoint and `INSTALLER_SOURCE_ONLY=1` guard for unit testing.
- `tools/`: Standalone Python and shell scripts (`shownode.py`, `node-switch.py`, `uninstall-nft.py`, `hy2-hop.sh`, `closepwd.sh`, `sshkey.sh`).
- `scripts/build.sh`: Bundles `src/` and `tools/` into `install_reality.sh` (supports `--check`).
- `tests/unit_tests.sh`: Unit tests sourcing `install_reality.sh` with `INSTALLER_SOURCE_ONLY=1`.

## Verification Checklist

After modifying `src/` or `tools/`, verify with:

```sh
bash scripts/build.sh
bash scripts/build.sh --check
bash -n install_reality.sh src/*.sh tools/*.sh scripts/*.sh tests/*.sh
shellcheck scripts/build.sh tests/unit_tests.sh
shellcheck -S error install_reality.sh tools/*.sh
python3 -m py_compile tools/*.py
bash tests/unit_tests.sh
```

## Key Invariants to Preserve

1. **Keep `INSTALLER_SOURCE_ONLY=1` safe**: Sourcing `install_reality.sh` with `INSTALLER_SOURCE_ONLY=1` must define functions without running `main` or mutating the system.
2. **Keep `src/*.sh` boundaries clean**: Each file in `src/` should remain syntactically self-contained (complete top-level functions) so `bash -n src/*.sh` passes.
3. **Preserve trailing newlines in `tools/`**: Every file referenced by `# @@EMBED:...@@` must end cleanly so heredoc closing tags remain on their own line.
4. **Dual-core paths & safety**: Changes affecting config, ports, or services must consider both `CORE_IMPL=singbox` and `CORE_IMPL=lean` (`Xray` / `Hysteria`), as well as low-memory (`LOW_MEMORY=1`) constraints, transactional rollback, and nftables ownership fingerprints.
