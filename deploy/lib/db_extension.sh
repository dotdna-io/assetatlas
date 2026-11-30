#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# deploy/lib/db_extension.sh — the TimescaleDB extension update an image bump needs.
#
# A new timescale/timescaledb image brings new extension BINARIES, but every
# existing database keeps its old extension version in its catalog until
# `ALTER EXTENSION timescaledb UPDATE` runs in it. Nothing used to run it.
#
# Facts this file is built on (measured, 2.17.2-pg16 -> 2.32.1-pg16):
#   - The update must be the ONLY statement of a fresh `psql -X` session — the
#     loader recognises it as the first command and loads the NEW library; any
#     earlier statement in the session pins the old one. -X keeps ~/.psqlrc out.
#   - It must run in EVERY database that has the extension, not just the app's:
#     `postgres` and `template1` carry it too (template1 is what a later
#     CREATE DATABASE copies from).
#   - It is ONE-WAY. Once a catalog says 2.32.1 the OLD image cannot run any
#     query at all — including restore_db's first statement — so the old image
#     can only come back on a fresh cluster. The marker this file writes is how
#     run_rollback (update.sh) knows to build one; see rollback.sh.
#   - The new image still ships the .so of every older version, so a database
#     whose extension has NOT been updated yet boots and answers fine. A failed
#     update is a rollback trigger, never a boot blocker.
#
# Requires: common.sh sourced; RUNTIME, DB_USER, DB_NAME set by the caller.

# _ts_psql <db> <psql args...>
# ONE fresh psql session against <db> inside the DB container. Every extension
# statement goes through here so none of them can share a session by accident.
_ts_psql() {
    local db=$1
    shift
    # </dev/null: `exec -i` forwards stdin, and the callers loop over a here-string —
    # without it the first call swallows every database name after the first.
    $RUNTIME exec -i assetatlas-db psql -X -At -v ON_ERROR_STOP=1 -U "$DB_USER" -d "$db" "$@" </dev/null
}

# timescaledb_update_extensions <marker_file>
#
# Brings the extension to the image's version in every connectable database that
# has it behind. Idempotent: a database already current is skipped, so an update
# whose image did not change touches nothing and writes no marker.
#
# <marker_file> is created BEFORE the first ALTER, and only if one is about to
# run. "Touched" is the right meaning even for a partial run (the app database
# updated, a later one failed): from that point the old image cannot open that
# data directory. A marker written when nothing changed would instead send every
# future rollback down the fresh-cluster path for no reason.
#
# RETURNS non-zero instead of dying — the caller routes it into the shared
# auto-rollback, exactly like a failed `compose up -d` (#1197).
timescaledb_update_extensions() {
    local marker=${1:?timescaledb_update_extensions: marker file required}
    : "${RUNTIME:?timescaledb_update_extensions: RUNTIME must be set}"
    : "${DB_USER:?timescaledb_update_extensions: DB_USER must be set}"
    : "${DB_NAME:?timescaledb_update_extensions: DB_NAME must be set}"

    local listing="" db ordered row installed available out marked=0 updated=0

    # `|| rc` capture, never a bare failing command: update.sh runs under
    # `set -euo pipefail` (#1440).
    local list_rc=0
    listing=$(_ts_psql "$DB_NAME" -c "SELECT datname FROM pg_database WHERE datallowconn ORDER BY datname") || list_rc=$?
    if [ "$list_rc" -ne 0 ] || [ -z "$listing" ]; then
        log_error "Could not list the databases to update the TimescaleDB extension in (psql exit $list_rc)."
        return 1
    fi

    # The app database first: it is the one whose failure matters most, so it
    # should fail before anything else has been touched.
    ordered="$DB_NAME"
    while IFS= read -r db; do
        if [ -n "$db" ] && [ "$db" != "$DB_NAME" ]; then
            ordered+=$'\n'"$db"
        fi
    done <<<"$listing"

    while IFS= read -r db; do
        # installed|available in one round trip. A row with no extension is the
        # empty string; a query that FAILS (the shape of a database whose old
        # library is missing from the image) is "unknown" and is attempted — the
        # ALTER is the one statement the loader lets through in that state.
        row=""
        local row_rc=0
        row=$(_ts_psql "$db" -c "SELECT e.extversion || '|' || coalesce((SELECT default_version FROM pg_available_extensions WHERE name = 'timescaledb'), '') FROM pg_extension e WHERE e.extname = 'timescaledb'" 2>/dev/null) || row_rc=$?
        if [ "$row_rc" -eq 0 ]; then
            if [ -z "$row" ]; then
                log_info "TimescaleDB extension: not installed in '$db'; skipping."
                continue
            fi
            installed=${row%%|*}
            available=${row#*|}
            if [ "$installed" = "$available" ]; then
                log_info "TimescaleDB extension: '$db' already at $installed."
                continue
            fi
            log_info "TimescaleDB extension: updating '$db' from $installed to $available ..."
        else
            log_warn "TimescaleDB extension: could not read the version in '$db'; attempting the update anyway."
        fi

        if [ "$marked" -eq 0 ]; then
            if ! { mkdir -p "$(dirname "$marker")" && date -u +%Y-%m-%dT%H:%M:%SZ > "$marker"; }; then
                log_error "Could not write the extension-update marker $marker; not updating (a rollback could not tell the old image can no longer open this database)."
                return 1
            fi
            marked=1
        fi

        local alter_rc=0
        out=$(_ts_psql "$db" -c "ALTER EXTENSION timescaledb UPDATE" 2>&1) || alter_rc=$?
        if [ "$alter_rc" -ne 0 ]; then
            log_error "ALTER EXTENSION timescaledb UPDATE failed in database '$db' (psql exit $alter_rc): $out"
            return 1
        fi
        updated=$((updated + 1))
    done <<<"$ordered"

    if [ "$updated" -gt 0 ]; then
        log_ok "TimescaleDB extension updated in $updated database(s)."
    else
        log_ok "TimescaleDB extension already current everywhere; nothing to update."
    fi
}

# wait_for_db_final_server [<timeout_seconds=120>]
# Like wait_for_db, but over TCP. The postgres image's entrypoint initialises an
# EMPTY data directory under a temporary server that listens on the unix socket
# only, so socket-based pg_isready (wait_for_db) goes green while init scripts are
# still running and about to be shut down — a restore started then dies with the
# server. The real server is the first thing listening on 127.0.0.1. A rollback
# onto a fresh cluster needs this; an ordinary start does not.
wait_for_db_final_server() {
    local timeout=${1:-120}
    : "${RUNTIME:?wait_for_db_final_server: RUNTIME must be set}"
    : "${DB_USER:?wait_for_db_final_server: DB_USER must be set}"
    : "${DB_NAME:?wait_for_db_final_server: DB_NAME must be set}"
    log_info "Waiting up to ${timeout}s for the database server to finish initialising..."
    local start now
    start=$(date +%s)
    while true; do
        if $RUNTIME exec -i assetatlas-db pg_isready -h 127.0.0.1 -U "$DB_USER" -d "$DB_NAME" >/dev/null 2>&1; then
            log_ok "Database server is up."
            return 0
        fi
        now=$(date +%s)
        if [ "$((now - start))" -ge "$timeout" ]; then
            log_error "Database server did not finish initialising within ${timeout}s."
            return 1
        fi
        sleep 2
    done
}

# warn_if_db_image_pinned <compose_file>
# The compose default is what ships the new image. A host whose .env pins
# DB_IMAGE to something else keeps running it, and silently skips the bump.
warn_if_db_image_pinned() {
    local compose=${1:?warn_if_db_image_pinned: compose file required} default
    [ -n "${DB_IMAGE:-}" ] || return 0
    [ -f "$compose" ] || return 0
    default=$(sed -n '/image:[[:space:]]*\${DB_IMAGE:-/{s/^[[:space:]]*image:[[:space:]]*\${DB_IMAGE:-\([^}]*\)}.*/\1/p;q;}' "$compose")
    [ -n "$default" ] || return 0
    if [ "$DB_IMAGE" != "$default" ]; then
        log_warn ".env pins DB_IMAGE=$DB_IMAGE, which overrides this release's database image ($default). The database will NOT move to the new TimescaleDB until that line is removed from .env."
    fi
    return 0
}
