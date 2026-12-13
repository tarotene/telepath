# Telepath — task runner
# Requires: https://github.com/casey/just

# Build all workspace members (host targets only)
build:
    cargo build --workspace

# Run all workspace tests
test:
    cargo test --workspace

# Check formatting (no changes written)
fmt-check:
    cargo fmt --all -- --check

# Apply formatting
fmt:
    cargo fmt --all

# Run clippy on workspace members only
clippy-workspace:
    cargo clippy --workspace -- -D warnings

# Run clippy on tools/telepath across all relevant feature combinations
clippy-tools:
    cargo clippy --manifest-path tools/telepath/Cargo.toml --all-targets -- -D warnings
    cargo clippy --manifest-path tools/telepath/Cargo.toml --no-default-features --features shell,serial --all-targets -- -D warnings
    cargo clippy --manifest-path tools/telepath/Cargo.toml --no-default-features --features mcp,serial --all-targets -- -D warnings

# Run clippy everywhere (workspace + tools); warnings are treated as errors
clippy: clippy-workspace clippy-tools

# Verify a single commit message file against Conventional Commits (used by .githooks/commit-msg)
# Requires: cargo install --locked cocogitto
commit-check MSG_FILE:
    cog verify --file '{{MSG_FILE}}'

# Build firmware example (cross-compile; requires thumbv7em-none-eabi target)
# Must cd into the example dir so .cargo/config.toml picks up target = "thumbv7em-none-eabi"
firmware-build:
    cd examples/nrf52840-ping && cargo build --release

# Flash firmware to nRF52840-DK and bring the core to run state.
# Two steps: `cargo run` flashes via probe-rs and releases the probe;
# `probe-rs reset` then exits reset-and-halt so the firmware starts and
# `rtt_init!` populates the RTT control block before any host attach.
firmware-flash:
    cd examples/nrf52840-ping && cargo run --release
    probe-rs reset --chip nRF52840_xxAA

# Build telepath CLI (default features: shell + mcp + rtt)
cli-build:
    cd tools/telepath && cargo build

# Run telepath shell with arguments (firmware must already be flashed)
cli *ARGS:
    cd tools/telepath && cargo run -- shell {{ARGS}}

# Local end-to-end smoke: rebuild FW, flash, run `ping` once, assert sentinel.
# Requires nRF52840-DK connected.  Catches wire-format skew between FW and host.
firmware-ping: firmware-flash
    #!/usr/bin/env bash
    set -euo pipefail
    cd tools/telepath && cargo run -- shell --exec ping | tee /dev/stderr | grep -qF "ping -> 0xDEADBEEF"

# Run telepath tests across feature matrices (codec, bridge, MCP server, serial PTY smoke)
mcp-test:
    cd tools/telepath && cargo test
    cd tools/telepath && cargo test --no-default-features --features mcp,serial

# Run telepath mcp server against a flashed nRF52840-DK (firmware must already be flashed)
mcp-run-rtt:
    cd tools/telepath && cargo run -- mcp

# Build everything: workspace + firmware + CLI
check-all: build firmware-build cli-build

# Smoke test host-pty-server end-to-end via serial telepath shell (no hardware required)
host-pty-smoke:
    #!/usr/bin/env bash
    set -euo pipefail
    cargo build -p host-pty-server
    cargo build --manifest-path tools/telepath/Cargo.toml --no-default-features --features shell,serial
    cargo run -p host-pty-server > /tmp/host-pty-server.out &
    SERVER_PID=$!
    trap 'kill "$SERVER_PID" 2>/dev/null || true; wait "$SERVER_PID" 2>/dev/null || true' EXIT
    for i in $(seq 1 15); do
        SLAVE=$(grep 'HOST_PTY_SERVER_PATH=' /tmp/host-pty-server.out 2>/dev/null | sed 's/HOST_PTY_SERVER_PATH=//' | head -1 || true)
        if [ -n "$SLAVE" ]; then break; fi
        sleep 1
    done
    if [ -z "$SLAVE" ]; then
        echo "ERROR: host-pty-server did not print PTY path"; exit 1
    fi
    tools/telepath/target/debug/telepath shell --transport serial --port "$SLAVE" --exec ping | tee /dev/stderr | grep -qF "ping -> 0xDEADBEEF"
    tools/telepath/target/debug/telepath shell --transport serial --port "$SLAVE" --exec "add 2 3" | tee /dev/stderr | grep -qF "add -> 5"
    tools/telepath/target/debug/telepath shell --transport serial --port "$SLAVE" --exec "add [2, 3]" | tee /dev/stderr | grep -qF "add -> 5"

# Benchmark framing overhead via a PTY pair (no hardware required).
# Requires profile feature; builds host-pty-server and telepath CLI with --features profile.
# Output: framing metrics summary on stderr.
# Usage: just bench-pty [DURATION]  (default 10s)
bench-pty DURATION="10s":
    #!/usr/bin/env bash
    set -euo pipefail
    cargo build -p host-pty-server --features profile
    cargo build --manifest-path tools/telepath/Cargo.toml \
        --no-default-features --features shell,serial,profile
    cargo run -p host-pty-server --features profile > /tmp/host-pty-server.out &
    SERVER_PID=$!
    trap 'kill "$SERVER_PID" 2>/dev/null || true; wait "$SERVER_PID" 2>/dev/null || true' EXIT
    for i in $(seq 1 15); do
        SLAVE=$(grep 'HOST_PTY_SERVER_PATH=' /tmp/host-pty-server.out 2>/dev/null \
                | sed 's/HOST_PTY_SERVER_PATH=//' | head -1 || true)
        if [ -n "$SLAVE" ]; then break; fi
        sleep 1
    done
    if [ -z "$SLAVE" ]; then
        echo "ERROR: host-pty-server did not print PTY path"; exit 1
    fi
    tools/telepath/target/debug/telepath shell \
        --transport serial --port "$SLAVE" \
        --ping-storm {{DURATION}}

# Benchmark framing overhead on a connected nRF52840-DK.
# Flashes firmware with profile feature, then runs a ping-storm via RTT.
# Requires nRF52840-DK connected. Output: DWT cycles/byte + host ns/byte on stderr.
# Usage: just firmware-bench [DURATION]  (default 30s)
firmware-bench DURATION="30s":
    cd examples/nrf52840-ping && cargo build --release --features profile
    probe-rs download --chip nRF52840_xxAA examples/nrf52840-ping/target/thumbv7em-none-eabi/release/nrf52840-ping
    probe-rs reset --chip nRF52840_xxAA
    cd tools/telepath && cargo run --features profile -- \
        shell --transport rtt --ping-storm {{DURATION}}

# Full CI gate: fmt-check + clippy + test + host-pty smoke + telepath tests
ci: fmt-check clippy test host-pty-smoke mcp-test

# Preview what the next release would update, then restore the working tree.
# Requires: cargo install --locked release-plz; gh auth login (for PR number lookup)
release-preview:
    #!/usr/bin/env bash
    set -euo pipefail
    GIT_TOKEN=$(gh auth token) release-plz update --allow-dirty
    git diff
    git restore .

# Bump excluded crates' versions to match the upcoming workspace release.
# Usage: just bump-excluded 0.1.1
# Run as the final commit on the release-plz PR before merge.
bump-excluded VERSION:
    #!/usr/bin/env bash
    set -euo pipefail
    for f in tools/telepath/Cargo.toml examples/nrf52840-ping/Cargo.toml; do
        sed 's/^version = "[^"]*"/version = "{{VERSION}}"/' "$f" > "$f.tmp" \
            && mv "$f.tmp" "$f"
    done
    # Sync each excluded crate's Cargo.lock to reflect the new version.
    # --precise pins the update to exactly the new version, leaving all registry
    # dependencies (smallvec, syn, etc.) untouched.
    (cd tools/telepath && cargo update -p telepath --precise "{{VERSION}}")
    (cd examples/nrf52840-ping && cargo update -p nrf52840-ping --precise "{{VERSION}}")

# Prepend the CHANGELOG section for an upcoming release, generated by git-cliff
# (cliff.toml) from every commit since the last vX.Y.Z tag, across all paths
# (workspace members and the excluded crates alike).
# Usage: just changelog 0.2.5
# Run by the release-plz PR job on the release PR branch; refuses to write a
# second section for the same version, so a duplicate cannot be produced.
# Requires: git-cliff
changelog VERSION:
    #!/usr/bin/env bash
    set -euo pipefail
    marker='<!-- BEGIN GENERATED: git-cliff (cliff.toml) -->'
    if ! grep -qxF "$marker" CHANGELOG.md; then
        echo "CHANGELOG.md has no '$marker' line" >&2
        exit 1
    fi
    if grep -qF "## [{{VERSION}}]" CHANGELOG.md; then
        echo "CHANGELOG.md already has a section for {{VERSION}}" >&2
        exit 1
    fi
    section=$(mktemp)
    trap 'rm -f "$section"' EXIT
    git cliff --config cliff.toml --unreleased --tag "v{{VERSION}}" --strip all > "$section"
    # git-cliff still prints a bare heading when no commit survives cliff.toml's
    # filters; require at least one entry so an empty section is never written.
    if ! grep -qF "## [{{VERSION}}]" "$section" || ! grep -q '^- ' "$section"; then
        echo "git-cliff produced no entries for {{VERSION}} (no changelog-worthy commits since the last tag?)" >&2
        exit 1
    fi
    # Insert below the marker: marker, blank line, new section (ends with a blank
    # line), then the previous sections — dropping the blank line that used to
    # follow the marker so the spacing stays one blank line everywhere.
    awk -v sec="$section" -v m="$marker" '
        skip && $0 == "" { skip = 0; next }
        { skip = 0; print }
        $0 == m { print ""; while ((getline l < sec) > 0) print l; skip = 1 }
    ' CHANGELOG.md > CHANGELOG.md.tmp
    mv CHANGELOG.md.tmp CHANGELOG.md

# Print the CHANGELOG section of VERSION without its heading — the GitHub
# Release body. Fails when the section is missing or empty, so a release is
# never published with empty notes.
# Usage: just release-notes 0.2.5
release-notes VERSION:
    #!/usr/bin/env bash
    set -euo pipefail
    notes=$(awk -v h="## [{{VERSION}}]" '
        index($0, h) == 1 { found = 1; next }
        found && (/^## \[/ || /^<!-- END GENERATED/) { exit }
        found { print }
    ' CHANGELOG.md | sed -e '/./,$!d' | sed -e ':a' -e '/^\n*$/{$d;N;ba' -e '}')
    if [ -z "$notes" ]; then
        echo "CHANGELOG.md has no (non-empty) section for {{VERSION}}" >&2
        exit 1
    fi
    printf '%s\n' "$notes"
