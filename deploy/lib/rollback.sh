#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# deploy/lib/rollback.sh — atomic update primitives: snapshot/restore .env+compose+image tags.
# Sourced, never executed directly.
# Requires: common.sh sourced. INSTALL_DIR must be set.
# Optional: RUNTIME (docker|podman) for image-tag retagging; verify_rollback_images
# requires it.
# Optional: health.sh sourced + COMPOSE_CMD/COMPOSE_FILE set, for the pre-update
# container health baseline snapshot_state records (#1211).
#
# Snapshot files: _SNAPSHOT_FILES below (plus the _SNAPSHOT_TREES directories).
# Image retag: localhost/<image>:latest -> localhost/<image>:rollback-from-<tag>.
# Apps retagged: assetatlas-api, assetatlas-ui, assetatlas-mcp, assetatlas-scheduler.

: "${INSTALL_DIR:=/opt/assetatlas}"
: "${SNAPSHOT_DIR:=$INSTALL_DIR/snapshots}"

# Files captured by snapshot_state and restored by restore_snapshot.
# Paths are relative to INSTALL_DIR and are preserved inside the snapshot.
#
# docker/nginx/nginx.conf and conf.d/ are here because they are deployed
# CONFIGURATION that docker-compose.yml bind-mounts, not build artifacts.
# Restoring one without the other pairs an old compose file with a new conf —
# and since the conf now carries ${HTTPS_PORT} for the image's envsubst
# entrypoint, an old compose mounts it straight into conf.d/ with no
# substitution and nginx refuses to start (`unknown "https_port" variable`).
# The post-rollback health check runs THROUGH nginx, so that failure makes the
# rollback itself unrecoverable — a failed update would become an outage.
#
# docker-compose.monitoring.yml is the opted-in overlay (#1212): update.sh's
# refresh_compose_files rewrites it on every update, so restoring only the base
# compose pairs the OLD base with the NEW overlay — a combination neither
# release was tested with. A non-monitoring install has no such file, which
# both loops below tolerate — the entry costs nothing there.
_SNAPSHOT_FILES=(.env docker-compose.yml .install-state docker/nginx/nginx.conf docker-compose.monitoring.yml)

# Directory trees captured alongside the files above, same relative-path rule.
# ssl/ is deliberately NOT snapshotted: the certificate is a per-install
# artifact rather than shipped config, and reinstating an older one on rollback
# would be actively wrong.
_SNAPSHOT_TREES=(docker/nginx/conf.d)

# App images that get retagged for rollback. Vendor images (db, redis, nginx) are
# version-pinned in compose so we don't retag them — restoring the compose file is enough.
_ROLLBACK_IMAGES=(assetatlas-api assetatlas-ui assetatlas-mcp assetatlas-scheduler)

# One-way database step (see db_extension.sh). Both files live INSIDE the snapshot
# dir, so prune_snapshots retires them with the snapshot they describe and a
# snapshot taken by an older release simply has neither.
#   db-extension-updated  written by timescaledb_update_extensions before its first
#                         ALTER EXTENSION: from then on the pre-update DB image can
#                         no longer open the data directory.
#   db-image              line 1 image id, line 2 image ref of the DB container as
#                         it ran BEFORE the update — what a rollback must bring back.
DB_EXT_MARKER_NAME=db-extension-updated
DB_IMAGE_RECORD_NAME=db-image

# snapshot_state <tag> : capture current state under $SNAPSHOT_DIR/<tag>/
snapshot_state() {
    local tag=$1
    local dst="$SNAPSHOT_DIR/$tag"
    log_info "Snapshotting state to $dst"
    mkdir -p "$dst"
    local f d
    for f in "${_SNAPSHOT_FILES[@]}"; do
        if [ -f "$INSTALL_DIR/$f" ]; then
            # Path-preserving. For the top-level entries this is byte-identical
            # to the previous `cp … "$dst/"`, so snapshots written by older
            # versions still restore correctly.
            mkdir -p "$dst/$(dirname "$f")"
            cp "$INSTALL_DIR/$f" "$dst/$f"
        fi
    done
    for d in "${_SNAPSHOT_TREES[@]}"; do
        if [ -d "$INSTALL_DIR/$d" ]; then
            mkdir -p "$dst/$d"
            cp -R "$INSTALL_DIR/$d/." "$dst/$d/"
        fi
    done
    # Retag current images (best effort; missing tags are silently skipped)
    if [ -n "${RUNTIME:-}" ]; then
        local img
        for img in "${_ROLLBACK_IMAGES[@]}"; do
            $RUNTIME tag "localhost/$img:latest" "localhost/$img:rollback-from-$tag" 2>/dev/null || true
        done
    fi
    # The DB image as it runs NOW, for a rollback that has to bring it back after the
    # extension update (see rollback_db_image_preflight). Vendor images are not
    # retagged above, so without this record the id is not recoverable.
    if [ -n "${RUNTIME:-}" ]; then
        record_db_image "$dst"
    fi
    # Pre-update container health baseline (#1211). It belongs in the snapshot
    # because it IS pre-update state: it is what the update's health window AND the
    # rollback's own verification compare against, and prune_snapshots retires it
    # with the snapshot it describes. Deliberately NOT in _SNAPSHOT_FILES — that list
    # means "copied out of INSTALL_DIR, copied back on restore", and this one is
    # generated here and must never be written into the install tree.
    #
    # Guarded exactly like the retag above: health.sh owns the definition of "not
    # healthy" and is not sourced by every caller of this library, and
    # COMPOSE_CMD/COMPOSE_FILE belong to the update path. Without them the snapshot
    # simply carries no baseline, and a health check that finds none holds every
    # container to a healthy result — the behaviour before #1211.
    if declare -F capture_container_baseline >/dev/null 2>&1 \
        && [ -n "${COMPOSE_CMD:-}" ] && [ -n "${COMPOSE_FILE:-}" ]; then
        capture_container_baseline "$dst/$HEALTH_BASELINE_NAME"
    fi
    log_ok "Snapshot saved as '$tag'."
}

# restore_snapshot <tag> : restore snapshot files into INSTALL_DIR; retag images back to :latest
restore_snapshot() {
    local tag=$1
    local src="$SNAPSHOT_DIR/$tag"
    [ -d "$src" ] || die "Snapshot $tag not found at $src"
    log_warn "Restoring snapshot $tag"
    local f d
    for f in "${_SNAPSHOT_FILES[@]}"; do
        if [ -f "$src/$f" ]; then
            mkdir -p "$INSTALL_DIR/$(dirname "$f")"
            cp -f "$src/$f" "$INSTALL_DIR/$f"
        fi
    done
    for d in "${_SNAPSHOT_TREES[@]}"; do
        if [ -d "$src/$d" ]; then
            mkdir -p "$INSTALL_DIR/$d"
            cp -Rf "$src/$d/." "$INSTALL_DIR/$d/"
        fi
    done
    if [ -n "${RUNTIME:-}" ]; then
        local img
        for img in "${_ROLLBACK_IMAGES[@]}"; do
            $RUNTIME tag "localhost/$img:rollback-from-$tag" "localhost/$img:latest" 2>/dev/null || true
        done
    fi
    log_ok "Snapshot $tag restored."
}

# verify_rollback_images <tag>
# Confirm that restore_snapshot's retag actually took: for every app image that HAS a
# localhost/<img>:rollback-from-<tag> tag, localhost/<img>:latest must resolve to the
# SAME image id. Without this, "rolled back successfully" is claimed from an HTTP probe
# that cannot see which image is behind it (#1198).
#
# An image with NO rollback-from-<tag> tag is SKIPPED, not failed. snapshot_state only
# ever retags localhost/*, so against the online ghcr.io/* pins there was nothing to
# retag, the image half of a rollback is a documented no-op, and reporting failure would
# blame the rollback for something it never promised (.claude/rules/deploy.md,
# Backup / restore). The counts are logged either way so "0 checked" is visible rather
# than reading as a verified restore.
#
# Reports EVERY mismatch (not just the first) so one log line covers the whole stack.
# Returns 0 when every checked image matches — including when none was checkable —
# and 1 when at least one image is still on the post-update id.
verify_rollback_images() {
    local tag=$1
    : "${RUNTIME:?verify_rollback_images: RUNTIME must be set}"
    [ -n "$tag" ] || { log_error "verify_rollback_images: tag required"; return 1; }
    local img live saved checked=0 skipped=0 rc=0
    for img in "${_ROLLBACK_IMAGES[@]}"; do
        # `|| saved=""`, not a bare assignment: a missing tag is the expected case on
        # an online install and must not take the caller down under `set -e`.
        saved=$($RUNTIME image inspect --format '{{.Id}}' "localhost/$img:rollback-from-$tag" 2>/dev/null) || saved=""
        if [ -z "$saved" ]; then
            skipped=$((skipped + 1))
            continue
        fi
        live=$($RUNTIME image inspect --format '{{.Id}}' "localhost/$img:latest" 2>/dev/null) || live=""
        checked=$((checked + 1))
        if [ "$live" != "$saved" ]; then
            log_error "  localhost/$img:latest is '${live:-<missing>}', expected the pre-update $saved"
            rc=1
        fi
    done
    if [ "$rc" = "0" ]; then
        log_ok "App image tags match snapshot $tag ($checked verified, $skipped not retagged at snapshot time)."
    else
        log_error "App image tags were NOT restored to their pre-update ids ($checked checked against snapshot $tag)."
    fi
    return "$rc"
}

# record_db_image <snapshot_dir>
# Writes <snapshot_dir>/db-image (id, then ref) from the running DB container.
# Best effort like the retag above: a host with no running DB container simply gets
# no record, and rollback_db_image_preflight says so rather than guessing.
record_db_image() {
    local dst=$1 id="" ref=""
    id=$($RUNTIME inspect assetatlas-db --format '{{.Image}}' 2>/dev/null) || id=""
    ref=$($RUNTIME inspect assetatlas-db --format '{{.Config.Image}}' 2>/dev/null) || ref=""
    if [ -n "$id" ] && [ -n "$ref" ]; then
        printf '%s\n%s\n' "$id" "$ref" > "$dst/$DB_IMAGE_RECORD_NAME" || true
    fi
    return 0
}

# rollback_db_needs_fresh_cluster <tag>
# True when the update that took snapshot <tag> ran the one-way extension update.
# Only then is the data directory unusable by the pre-update DB image; every other
# failure rolls back exactly as it always did.
rollback_db_needs_fresh_cluster() {
    [ -f "$SNAPSHOT_DIR/$1/$DB_EXT_MARKER_NAME" ]
}

# rollback_db_image_preflight <tag>
# Run BEFORE the stack is torn down or anything is moved: the fresh-cluster
# rollback needs the pre-update DB image, and finding out it is gone after the
# data directory was set aside would leave a stack that cannot start. Returns 1
# with nothing touched when the image can be neither found nor pulled. A snapshot
# with no record cannot be checked — that is warned about, not failed on.
rollback_db_image_preflight() {
    local tag=$1 rec="$SNAPSHOT_DIR/$1/$DB_IMAGE_RECORD_NAME" id ref
    : "${RUNTIME:?rollback_db_image_preflight: RUNTIME must be set}"
    if [ ! -f "$rec" ]; then
        log_warn "Snapshot $tag recorded no DB image, so its presence cannot be checked before the rollback starts."
        return 0
    fi
    id=$(sed -n 1p "$rec")
    ref=$(sed -n 2p "$rec")
    if $RUNTIME image inspect "$id" >/dev/null 2>&1; then
        return 0
    fi
    log_warn "The pre-update DB image $ref ($id) is not in local storage; trying to pull it..."
    if timeout 120 $RUNTIME pull "$ref" >/dev/null 2>&1 && $RUNTIME image inspect "$ref" >/dev/null 2>&1; then
        log_ok "Pulled $ref."
        return 0
    fi
    log_error "The rollback cannot proceed: the pre-update database image $ref is not on this host and could not be pulled. NOTHING was changed. The update upgraded the database's TimescaleDB extension, which the new image only can open — restore that image (docker/podman load, or a registry reachable from this host) and re-run the rollback."
    return 1
}

# rollback_db_set_aside_datadir
# Moves $DATA_DIR/postgres to postgres.pre-rollback-<UTC timestamp> so the
# pre-update image initialises a fresh cluster the pre-update dump can be loaded
# into. A same-filesystem rename: instant, and no second copy of the data. The old
# directory is KEPT (never deleted here) — it is the only copy of anything written
# since the dump, and of cluster-level state a per-database dump does not carry
# (extra roles, postgresql.auto.conf). Sets ROLLBACK_ASIDE_DIR ("" if there was
# nothing to move) so a later failure message can name it.
ROLLBACK_ASIDE_DIR=""
rollback_db_set_aside_datadir() {
    local pgdata="${DATA_DIR:-$INSTALL_DIR/data-volumes}/postgres" aside
    ROLLBACK_ASIDE_DIR=""
    if [ ! -d "$pgdata" ]; then
        log_warn "No database directory at $pgdata to set aside; the database will be initialised fresh."
        return 0
    fi
    aside="$pgdata.pre-rollback-$(date -u +%Y%m%dT%H%M%SZ)"
    if ! mv -- "$pgdata" "$aside"; then
        log_error "Could not move $pgdata aside to $aside."
        return 1
    fi
    # shellcheck disable=SC2034  # read by run_rollback in update.sh
    ROLLBACK_ASIDE_DIR=$aside
    log_warn "The database directory was set aside at $aside — the pre-update image cannot open it (its TimescaleDB extension was upgraded). Delete it once the rolled-back stack is confirmed good."
    return 0
}

# rollback_schema_stub_begin / rollback_schema_stub_end
# docker-compose.yml mounts ./database/schema-full.sql into the DB image's
# initdb.d, so an EMPTY data directory is bootstrapped from it. On the fresh-cluster
# rollback that file is the NEW release's (the bundle extracts over $INSTALL_DIR
# before the snapshot is taken, so there is no old copy to restore) and the image
# running it is the OLD one: a schema-full.sql using anything the old extension
# lacks would abort the container before restore_db ever ran. restore_db drops and
# reloads the whole public schema from the dump anyway, so the bootstrap is
# replaced by a comment for the duration of the init and put back straight after.
# _begin first undoes a stub an interrupted earlier run left behind.
rollback_schema_stub_begin() {
    local f="$INSTALL_DIR/database/schema-full.sql"
    rollback_schema_stub_end
    [ -f "$f" ] || return 0
    cp -p "$f" "$f.rollback-hold" || return 1
    printf -- '-- rollback: the schema is loaded from the pre-update dump, not from here\n' > "$f"
}
rollback_schema_stub_end() {
    local f="$INSTALL_DIR/database/schema-full.sql"
    if [ -f "$f.rollback-hold" ]; then
        mv -f "$f.rollback-hold" "$f"
    fi
    return 0
}

# list_snapshots : print snapshot tags one per line, oldest version first.
# Tags are YYYY.WW.N version strings, so the sort must be numeric per
# dot-field: plain alphabetical sort puts 2026.31.9 AFTER 2026.31.13, and
# `update.sh --rollback` (no tag) takes `tail -1` as "most recent" — with a
# double-digit N in the set that silently restored the OLDEST snapshot and
# then verified it against itself. (`sort -t. -kN,Nn` rather than `sort -V`:
# BSD sort on the macOS dev machines predates -V's guarantees.)
list_snapshots() {
    [ -d "$SNAPSHOT_DIR" ] || return 0
    local d
    for d in "$SNAPSHOT_DIR"/*/; do
        [ -d "$d" ] || continue
        basename "$d"
    done | sort -t. -k1,1n -k2,2n -k3,3n
}

# prune_snapshots [<keep_count=3>] : remove oldest snapshots past the Nth
prune_snapshots() {
    local keep=${1:-3}
    [ -d "$SNAPSHOT_DIR" ] || return 0
    local count=0 deleted=0
    # ls -1t sorts newest-first by mtime; we keep the first <keep> and delete the rest.
    local dirs
    if dirs=$(ls -1t "$SNAPSHOT_DIR" 2>/dev/null); then
        while IFS= read -r d; do
            [ -z "$d" ] && continue
            count=$((count + 1))
            if [ "$count" -gt "$keep" ]; then
                log_info "Pruning old snapshot: $d"
                rm -rf "${SNAPSHOT_DIR:?}/$d"
                deleted=$((deleted + 1))
            fi
        done <<<"$dirs"
    fi
    [ "$deleted" -gt 0 ] && log_ok "Pruned $deleted old snapshot(s); kept $keep."
    return 0
}
