#!/bin/bash

# Upgrade regression check: does the app built from this checkout open the
# on-disk SwiftData store written by an older release without losing rows?
# Driven by .github/workflows/upgrade-test.yml; runs on a macOS host with Xcode.
#
# Usage:  ci_scripts/upgrade_test.sh <simulator-udid> <old.app> <new.app> <evidence-dir>
#
#   <old.app>  the baseline release (v0.1.2) with ci_scripts/upgrade_test_seed.swift
#              patched in; seeds rows when launched with `-UpgradeSeed`
#   <new.app>  the build under test, same bundle id
#
# Flow: install old -> seed -> terminate -> snapshot rows -> install new OVER it
# (no uninstall) -> snapshot again (harness sanity) -> launch new -> require it
# to hold the store open -> terminate -> snapshot -> compare.
#
# The store is only ever read from a COPY (db + -wal + -shm), so the check cannot
# change what it observes. Rows are compared column by column on the explicit
# column lists below; a benign additive column does not trip it, a lost or
# altered row does.
#
# Not named ci_post_clone / ci_pre_xcodebuild / ci_post_xcodebuild, so Xcode
# Cloud never runs it.

set -euo pipefail

if [ "$#" -ne 4 ]; then
    echo "usage: $0 <simulator-udid> <old.app> <new.app> <evidence-dir>" >&2
    exit 64
fi

udid="$1"
old_app="$2"
new_app="$3"
evidence="$4"

bundle_id="yves.vogl.pixelcurator"
store_rel="Library/Application Support/default.store"
seed_marker_rel="Documents/upgrade-seed.done"

mkdir -p "$evidence"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() {
    echo "::error title=Upgrade regression::$*"
    exit 1
}

data_dir() {
    xcrun simctl get_app_container "$udid" "$bundle_id" data
}

# Waits up to <seconds> for <command...> to succeed.
wait_for() {
    local seconds="$1"
    shift
    local i
    for ((i = 0; i < seconds; i++)); do
        if "$@"; then
            return 0
        fi
        sleep 1
    done
    return 1
}

seed_marker_exists() {
    [ -f "$(data_dir)/$seed_marker_rel" ]
}

# Writes every row of the three entity tables to <out>, one line per row,
# prefixed with the table so counts can be asserted. Reads a copy of the store.
dump_rows() {
    local out="$1"
    local store copy suffix
    store="$(data_dir)/$store_rel"
    [ -f "$store" ] || { echo "no store file at $store" >&2; return 1; }

    copy="$(mktemp -d "$work/store.XXXXXX")"
    for suffix in "" "-wal" "-shm"; do
        if [ -f "$store$suffix" ]; then
            cp "$store$suffix" "$copy/default.store$suffix"
        fi
    done

    # quote() renders NULL/TEXT/REAL/INTEGER unambiguously; hex() the blob.
    sqlite3 -bail "$copy/default.store" > "$out" <<'SQL'
SELECT 'AlbumCorrection', Z_PK, quote(ZKEY), quote(ZASSETID), quote(ZALBUMNAME), quote(ZMODELID), quote(ZCREATEDAT)
  FROM ZALBUMCORRECTION ORDER BY Z_PK;
SELECT 'PhotoEmbedding', Z_PK, quote(ZKEY), quote(ZASSETID), quote(ZMODELID), hex(ZVECTOR), quote(ZDIMENSION), quote(ZASSETMODIFICATIONDATE), quote(ZCREATEDAT)
  FROM ZPHOTOEMBEDDING ORDER BY Z_PK;
SELECT 'UnindexableAsset', Z_PK, quote(ZKEY), quote(ZMODELID), quote(ZASSETID), quote(ZMODIFICATIONDATE), quote(ZREASON), quote(ZCREATEDAT)
  FROM ZUNINDEXABLEASSET ORDER BY Z_PK;
SQL
}

count_rows() {
    # grep -c exits 1 on zero matches; the count itself is what we want.
    grep -c "^$2|" "$1" || true
}

echo "== 1. Install baseline and seed"
xcrun simctl bootstatus "$udid" -b >/dev/null
xcrun simctl install "$udid" "$old_app"
xcrun simctl launch "$udid" "$bundle_id" -UpgradeSeed
wait_for 90 seed_marker_exists \
    || fail "baseline build never reported that seeding finished (no $seed_marker_rel)"
xcrun simctl terminate "$udid" "$bundle_id" || true

dump_rows "$evidence/rows-before.txt" || fail "cannot read the baseline store"
cat "$evidence/rows-before.txt"

# The job must fail if seeding produced nothing; an empty comparison proves
# nothing. Expected counts are fixed by upgrade_test_seed.swift.
[ "$(count_rows "$evidence/rows-before.txt" AlbumCorrection)" -eq 2 ] \
    || fail "seeding produced $(count_rows "$evidence/rows-before.txt" AlbumCorrection) AlbumCorrection rows, expected 2"
[ "$(count_rows "$evidence/rows-before.txt" PhotoEmbedding)" -eq 1 ] \
    || fail "seeding produced $(count_rows "$evidence/rows-before.txt" PhotoEmbedding) PhotoEmbedding rows, expected 1"
[ "$(count_rows "$evidence/rows-before.txt" UnindexableAsset)" -eq 1 ] \
    || fail "seeding produced $(count_rows "$evidence/rows-before.txt" UnindexableAsset) UnindexableAsset rows, expected 1"

echo "== 2. Install the build under test over the baseline (no uninstall)"
xcrun simctl install "$udid" "$new_app"

# Harness sanity: installing must not by itself disturb the data container.
# A diff here is a simulator/harness problem, not an app problem.
dump_rows "$evidence/rows-after-install.txt" \
    || fail "store missing after installing over the baseline (data container was not preserved)"
diff -u "$evidence/rows-before.txt" "$evidence/rows-after-install.txt" \
    || fail "rows changed during install, before the new build ever launched"

echo "== 3. Launch the build under test"
launch_output="$(xcrun simctl launch "$udid" "$bundle_id")"
echo "$launch_output"
pid="${launch_output##*: }"
case "$pid" in
    ''|*[!0-9]*) fail "could not parse a pid from simctl launch output: $launch_output" ;;
esac

# Positive evidence that the new build really opened the store: the process
# holds default.store open. Without this, a build that dies (or never reaches
# the store) would leave the rows trivially "unchanged".
holds_store_open() {
    local files
    files="$(lsof -Fn -p "$pid" 2>/dev/null || true)"
    case "$files" in
        *"/$store_rel"*) return 0 ;;
        *) return 1 ;;
    esac
}
wait_for 60 holds_store_open \
    || fail "the new build (pid $pid) never opened $store_rel"

# Give it time to run its launch work (indexer boot, library hooks) and prove
# it stays up.
sleep 20
kill -0 "$pid" 2>/dev/null || fail "the new build (pid $pid) exited within 20s of launch"
holds_store_open || fail "the new build no longer holds the store open"

# AppStore logs only on its recovery paths (retry without migration plan,
# quarantine). A clean open is silent, so any line means the store did not open
# through the versioned schema + plan. -> fail even if the rows survived.
xcrun simctl spawn "$udid" log show --style compact --last 10m \
    --predicate 'subsystem == "yves.vogl.pixelcurator" AND category == "AppStore"' \
    > "$evidence/appstore-log.txt" 2>&1 || true
if grep -q "migration plan" "$evidence/appstore-log.txt"; then
    cat "$evidence/appstore-log.txt"
    fail "AppStore fell back from the versioned schema + migration plan (see appstore-log.txt)"
fi

xcrun simctl terminate "$udid" "$bundle_id" || true

echo "== 4. Assert"
quarantined="$(find "$(data_dir)" -name '*.quarantined-*' -print)"
if [ -n "$quarantined" ]; then
    echo "$quarantined"
    fail "the new build quarantined the store (*.quarantined-* present); user data was moved aside"
fi

dump_rows "$evidence/rows-after.txt" || fail "cannot read the store after the new build ran"
diff -u "$evidence/rows-before.txt" "$evidence/rows-after.txt" \
    || fail "rows differ after the new build opened the store (diff above)"

echo "OK: $(wc -l < "$evidence/rows-after.txt" | tr -d ' ') rows identical, no quarantined files, store held open by pid $pid"
