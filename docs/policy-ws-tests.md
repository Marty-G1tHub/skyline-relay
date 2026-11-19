# Policy / WS change verification

Local verification on 2026-11-19 (Asia/Shanghai). No production server, SSH session,
public test tunnel, account registration, domain purchase or host service installation
was used in this code task.

- `scripts/test-local.sh`: PASS=326, FAIL=0, SKIP=0. Existing primary-stack render,
  syntax, client, Google/WARP, optional-feature and secret-scanner regressions.
- `scripts/test-ws.sh`: passed. Real installer dry-run confirms new defaults
  (HY2 primary, temporary WS selected, REALITY off); old state keeps REALITY and
  disabled hop/fallback settings. Standalone WS config check and route parity;
  client JSON/YAML checks; mocked systemd InvocationID change rejects stale
  subscriptions; domain/temporary modes; render-only causes no primary state writes.
- `python3 scripts/test-ws-auth.py`: passed. Actual local TLS terminator, WS backend
  and sing-box client; correct UUID succeeds, wrong UUID fails, wrong TLS hostname
  fails. A fixture-only allow rule permits exactly the dummy local HTTP target;
  production private-address protections are not relaxed.
- Xray 26.10.21 and sing-box 1.14.4 binaries verified against repository SHA256 pins;
  Mihomo v1.19.33 used for client validation. Cloudflared 2026.11.1 official asset
  checksum and CLI flags verified, without creating a tunnel.
- No systemd-container integration run: current execution is non-root and lacks
  debootstrap/systemd-nspawn. Do not interpret the local PASS count as a fresh-VPS
  installation acceptance result.
- No real CDN/domain data plane, real Quick Tunnel, production AI/WARP egress,
  fail-closed fault injection, old live HY2 regression, or mobile-network test here.
  Those require separate deployment authorization and acceptance.

## Deliberate limits

The root README/AGENTS and new public entry points use project-independent wording.
Installed internal paths, service/table identifiers and legacy entry points remain
compatible; a repository-wide runtime rename is NOT completed by this PR. Historical
source/provenance references remain in maintenance/config material rather than being
silently erased. No license, NOTICE, copyright or attribution statement was removed.
A broad cleanup/migration needs a separately reviewed compatibility and provenance
plan, not blind replacement.

The main installer dry-run renders the existing primary-stack phase; inspect the new
independent WS phase separately with `tools/ws-backup.sh --mode quick --render-dir
./out/ws`. Domain mode does not provision a domain, certificate, CDN account or named
tunnel. Neither mode enables boot startup or automatic restart. A cached ready flag
is not a stability guarantee: generation also checks the active service invocation.
