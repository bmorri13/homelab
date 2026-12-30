#!/usr/bin/env bash
# Bring up Splunk and Cribl, sync the repo-managed apps under apps/ into Splunk,
# issue the TLS certs, restrict port 8089, and seed Cribl's Worker Group config on
# first deploy.
# Safe to re-run: restarts splunkd only when an app or its cert actually changed, and
# never overwrites Cribl config after the first deploy (the Cribl UI owns it from then
# on).
# Run on security-tooling-01 as root from this directory's checkout.
set -euo pipefail

cd "$(dirname "$0")/.."

[[ -f .env ]] || { echo "missing .env (copy .env-example)" >&2; exit 1; }
set -a; . ./.env; set +a
DATA_DIR="${SPLUNK_DATA_DIR:-/srv/splunk}"
ARCHIVE_DIR="${SPLUNK_ARCHIVE_HOST_DIR:-/mnt/unraid-splunk}"
CRIBL_DIR="${CRIBL_DATA_DIR:-/srv/cribl}"
CRIBL_WORKER_DIR="${CRIBL_WORKER_DATA_DIR:-/srv/cribl-worker}"
CRIBL_GROUP=default

# A saved search must not start with the search command: the scheduler adds its own,
# so "search = search index=..." runs as "search search index=..." and the second
# "search" becomes a term that matches almost nothing. Ad hoc runs of the same text
# work, which is how three ops alerts went quiet unnoticed until 2026-11-15.
if grep -n '^search = search ' apps/*/default/savedsearches.conf >&2; then
    echo "saved searches above start with 'search '; drop it" >&2
    exit 1
fi

wait_healthy() {
    local status
    for _ in $(seq 1 90); do
        status=$(docker inspect -f '{{.State.Health.Status}}' splunk 2>/dev/null || echo missing)
        if [[ "$status" == healthy ]]; then return 0; fi
        sleep 10
    done
    echo "splunk not healthy after 15 minutes (last status: $status)" >&2
    docker logs --tail 50 splunk >&2 || true
    return 1
}

mkdir -p "$DATA_DIR/etc" "$DATA_DIR/var" "$ARCHIVE_DIR" "$CRIBL_DIR" "$CRIBL_WORKER_DIR"

# Only k3s-01 may reach the published Splunk management port. Applied before any
# container starts, and on every boot by the systemd unit.
install -m 644 systemd/splunk-mgmt-firewall.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable splunk-mgmt-firewall.service >/dev/null 2>&1
./scripts/mgmt-firewall.sh

# Per-process disk I/O to the journal, for tracing IOWait (scripts/io-top.sh).
install -m 644 systemd/splunk-io-top.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable splunk-io-top.service >/dev/null 2>&1
systemctl restart splunk-io-top.service

# Threat-intel feed lookups for 85_detections (scripts/threat-feeds.py), every 6 hours.
# They live in the app's lookups/ on the host only; sync_apps leaves them alone (the
# hl_ti_feed_* exclude). Fetched once here, before the searches that read them are
# synced, and again below on a first deploy. A failed feed keeps its last good rows
# and only warns.
install -m 644 systemd/hl-threat-feeds.service systemd/hl-threat-feeds.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now hl-threat-feeds.timer >/dev/null 2>&1
fetch_feeds() {
    systemctl start hl-threat-feeds.service \
        || echo "WARNING: a threat feed failed; see journalctl -u hl-threat-feeds" >&2
}
if [[ -d "$DATA_DIR/etc/apps/85_detections/lookups" ]]; then fetch_feeds; fi

# Cloudflare account logs to Splunk through Cribl's HEC input (scripts/cloudflare-logs.py),
# every 10 minutes. Only enabled once .env has the API token; the first run is left
# to the timer, since Cribl may not be up yet.
install -m 644 systemd/hl-cloudflare-logs.service systemd/hl-cloudflare-logs.timer /etc/systemd/system/
systemctl daemon-reload
if grep -q '^CLOUDFLARE_LOGS_API_TOKEN=.' .env; then
    systemctl enable --now hl-cloudflare-logs.timer >/dev/null 2>&1
else
    echo "WARNING: no CLOUDFLARE_LOGS_API_TOKEN in .env; hl-cloudflare-logs.timer not enabled" >&2
fi

# Tailscale configuration changes and GitHub repository activity, the same way
# (scripts/audit-logs.py). Always enabled: GitHub needs no token for a public repository,
# and Tailscale logs status=skip until .env has its OAuth client.
install -m 644 systemd/hl-audit-logs.service systemd/hl-audit-logs.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now hl-audit-logs.timer >/dev/null 2>&1

# TLS certs for Splunk's management port, the Cribl Leader API and the Worker's HEC
# input. Sets $certs_changed to the services whose cert was (re)issued; check it
# with cert_changed <service>.
issue_certs() { certs_changed+=" $(./scripts/tls-certs.sh | sed -n 's/^changed: //p' | tr '\n' ' ')"; }
cert_changed() { [[ " $certs_changed " == *" $1 "* ]]; }
certs_changed=""
issue_certs

# Sync every app under apps/ into Splunk. local/ and local.meta hold changes made
# in Splunk Web; never overwrite them. Apps removed from the repo are not deleted
# from Splunk; remove those by hand. Sets $changes.
sync_apps() {
    local owner app name
    owner=$(stat -c '%u:%g' "$DATA_DIR/etc")
    changes=""
    for app in apps/*/; do
        name=$(basename "$app")
        # Compare content only (no -t), and set ownership in the copy itself, so an
        # unchanged app reports nothing and does not trigger a splunkd restart.
        # ._* are macOS AppleDouble files from copying off a Mac; splunkd tries to
        # parse ._*.conf as config. build_*.py generate files under default/ and only
        # run in the repo, never in Splunk. lookups/hl_ti_feed_* are written on the host
        # by hl-threat-feeds.service, and are not in the repo.
        changes+=$(rsync -rlp --chown="$owner" --delete --checksum --itemize-changes \
            --exclude 'local/' --exclude 'metadata/local.meta' --exclude 'CLAUDE.md' --exclude '/lookups/hl_ti_feed_*' \
            --exclude '._*' --exclude '/build_*.py' --exclude '/.gitignore' --exclude '__pycache__/' \
            "$app" "$DATA_DIR/etc/apps/$name/")
        # Until 2026-11-10 the generators and .gitignore were copied in too, and rsync
        # never deletes excluded files; remove those copies.
        for f in "$app"build_*.py "$app".gitignore; do
            if [[ -e "$DATA_DIR/etc/apps/$name/$(basename "$f")" ]]; then
                rm -f "$DATA_DIR/etc/apps/$name/$(basename "$f")"
                echo "removed $name/$(basename "$f")"
            fi
        done
    done
    if [[ -n "$changes" ]]; then echo "apps changed:"; echo "$changes"; else echo "apps unchanged"; fi
}

# Authentik's SAML signing cert (public), which Splunk checks Splunk Web logins
# against (apps/00_homelab_auth). Appends to $changes when it changes.
install_idp_cert() {
    local owner dir="$DATA_DIR/etc/auth/idpCerts"
    owner=$(stat -c '%u:%g' "$DATA_DIR/etc")
    install -d -o "${owner%:*}" -g "${owner#*:}" -m 700 "$dir"
    if ! cmp -s auth/authentik-saml.crt "$dir/authentik-saml.crt"; then
        install -o "${owner%:*}" -g "${owner#*:}" -m 644 auth/authentik-saml.crt "$dir/authentik-saml.crt"
        changes+=" idpCerts/authentik-saml.crt"
        echo "SAML IdP cert updated"
    fi
}

if [[ -d "$DATA_DIR/etc/system" ]]; then
    # Splunk has started before: sync first, so a fix to an app that stops splunkd
    # from starting can still be deployed.
    sync_apps
    install_idp_cert
    docker compose up -d --remove-orphans
    if [[ -n "$changes" ]] || cert_changed splunk || cert_changed splunk-web; then docker compose restart splunk; fi
    echo "waiting for splunk to become healthy..."
    wait_healthy
else
    # First start: the image populates etc/ (including the CA bundle tls-certs.sh
    # builds on) on startup, so the cert and apps go in afterwards.
    docker compose up -d --remove-orphans
    echo "waiting for splunk to become healthy (first start takes several minutes)..."
    wait_healthy
    issue_certs
    sync_apps
    install_idp_cert
    if [[ -n "$changes" ]]; then
        docker compose restart splunk
        wait_healthy
    fi
fi

if [[ ! -f "$DATA_DIR/etc/apps/85_detections/lookups/hl_ti_feed_indicators.csv" \
      || ! -f "$DATA_DIR/etc/apps/85_detections/lookups/hl_ti_feed_lowrisk.csv" ]]; then fetch_feeds; fi

# The Leader reads its cert at startup. A brand-new Leader is still on HTTP and gets
# switched to HTTPS by cribl-bootstrap.sh.
if cert_changed cribl && [[ -f "$CRIBL_DIR/groups/$CRIBL_GROUP/local/cribl/inputs.yml" ]]; then
    docker compose restart cribl
fi
# The Worker's HEC input reads its cert when it starts.
if cert_changed cribl-worker; then
    docker compose restart cribl-worker
fi

# Seed the Worker Group config once. The Leader creates the empty default group on
# its first start in master mode; the inputs, outputs, pipelines and routes are then
# copied in from the repo seed in cribl/local/cribl while it is stopped.
# cribl-bootstrap.sh then sets the HEC token and deploys the config to the Worker.
# After that the Cribl UI owns the config; export changes back to cribl/ in the repo
# to keep them.
seed_cribl_group() {
    local group_dir="$CRIBL_DIR/groups/$CRIBL_GROUP/local/cribl" src=cribl/local/cribl
    [[ -f "$group_dir/inputs.yml" ]] && return 0
    for _ in $(seq 1 60); do
        [[ -f "$group_dir/auth/cribl.secret" ]] && break
        sleep 5
    done
    [[ -f "$group_dir/auth/cribl.secret" ]] || { echo "cribl: Leader did not create group $CRIBL_GROUP" >&2; return 1; }
    docker compose stop cribl
    cp "$src/inputs.yml" "$src/outputs.yml" "$src/cribl.yml" "$group_dir/"
    rsync -a --exclude 'CLAUDE.md' "$src/pipelines/" "$group_dir/pipelines/"
    touch "$CRIBL_DIR/.group-seeded"
    docker compose start cribl
    echo "cribl: seeded group $CRIBL_GROUP from $src"
}
seed_cribl_group

./scripts/cribl-bootstrap.sh
./scripts/cribl-packs.sh

# Installing a pack has made the Cribl server exit right afterwards, with no error,
# while the container stays up. Make sure the API is answering before finishing.
cribl_up() { curl -sf --cacert "$CRIBL_DIR/local/cribl/auth/homelab-tls/ca.crt" https://127.0.0.1:9000/api/v1/health >/dev/null; }
sleep 10
if ! cribl_up; then
    echo "cribl: API not answering after setup, restarting the container" >&2
    docker compose restart cribl
    for _ in $(seq 1 30); do cribl_up && break; sleep 5; done
    cribl_up || { echo "cribl: still not answering after restart" >&2; exit 1; }
fi
echo "cribl: healthy"

if [[ ! -f "$ARCHIVE_DIR/.splunk-archive" ]]; then
    echo "WARNING: $ARCHIVE_DIR/.splunk-archive not found - nightly config backups and frozen-bucket archiving will fail until the Unraid share is mounted" >&2
fi
echo "done: Splunk https://splunk.bmosan.com  Cribl https://cribl.bmosan.com"
