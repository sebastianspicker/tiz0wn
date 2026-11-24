#!/bin/sh
# tiz0wn setup - the one-shot. Arrives as root on stdin (`curl | /bin/sh`).
#
# Stage contract: every stage verifies before the next acts, and the block is
# never written unless the window hash at the computed offset matched. Any
# mismatch aborts *before* the write. Nothing here is interactive: no tty, no
# stdin reads, no stdout (the sink substitutes stdout back into its argument).
#
# Stages: S0 preflight, S1 fetch, S2 backup, S3 write, S4 flush+verify,
#         S5 install, S6 start agent, S7 optional ssh, S8 manifest/markers.
#
# Re-running is safe: an existing intact patch is detected and skipped, and an
# interrupted run resumes from its manifest.
set -u
exec 1>&2
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 022

# --- configuration, substituted by the builder/serve step --------------------
BASE=${TIZ0WN_BASE:-}
CURL=${TIZ0WN_CURL:-/usr/bin/curl}
D=${TIZ0WN_DIR:-/opt/usr/share/tvroot}
ACCOUNT=${TIZ0WN_ACCOUNT:-}
PWHASH_B64=${TIZ0WN_PWHASH_B64:-}
WANT_CARRIER=${TIZ0WN_CARRIER_SHA256:-}
WANT_PATCH=${TIZ0WN_PATCH_SHA256:-}
WANT_TAR=${TIZ0WN_TAR_SHA256:-}
ARM_SSH=${TIZ0WN_ARM_SSH:-}
# Baked in by serve --resume so the password never needs `;` or `=` (the
# password grammar is proven only for `$ ( ) > . / - :` and ${IFS}).
RESUME=${TIZ0WN_RESUME:-}
# -----------------------------------------------------------------------------

RUN=""
log() {
    if [ -n "$RUN" ] && [ -d "$RUN" ]; then
        printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo unknown)" "$*" \
            >>"$RUN/log" 2>/dev/null || true
    fi
    printf 'tiz0wn: %s\n' "$*"
}
die() { log "FAIL: $*"; failed="$*"; exit 1; }
stage() { printf '%s\n' "$*" >>"${RUN:-/dev/null}/stages" 2>/dev/null || true; log "stage $*"; }

# `failed` is only ever read by die(); keep it declared for the record.
# shellcheck disable=SC2034
failed=""
mkdir -p "$D" 2>/dev/null || die "cannot create $D (not writable?)"
chmod 0755 "$D" 2>/dev/null || true

# ---------------------------------------------------------------- S0 preflight
[ "$(id -u)" = 0 ] || die "not root"
[ -n "$BASE" ] || die "no base URL"
[ -n "$WANT_PATCH" ] || die "no patch pinned"
[ -n "$WANT_CARRIER" ] || die "no carrier pinned"
[ -n "$WANT_TAR" ] || die "no tar pinned"
command -v "$CURL" >/dev/null 2>&1 || die "curl not found at $CURL"
mkdir -p "$D/cmd/in" "$D/cmd/out" "$D/cmd/run" 2>/dev/null || die "cannot create the command dirs"
chmod 0777 "$D/cmd/in" 2>/dev/null || true

# Resume an interrupted run instead of starting a second one. The pointer is
# only honoured when it names an existing run under $D.
# A resume may pass a bare run name (baked TIZ0WN_RESUME) or a full path;
# normalise a bare name under $D. $F is the legacy form.
if [ -n "${F:-}" ] && [ -d "$D/$F" ]; then
    RESUME="$D/$F"
fi
case "$RESUME" in
    /*) : ;;
    ?*) if [ -d "$D/$RESUME" ]; then RESUME="$D/$RESUME"; fi ;;
esac
if [ -n "$RESUME" ] && [ -d "$RESUME" ] && [ -f "$RESUME/manifest.json" ]; then
    NEW=0
    RUN=$RESUME
    log "resuming $RUN"
    # jump point = last recorded stage
    last=$(tail -n 1 "$RUN/stages" 2>/dev/null || true)
    [ -n "$last" ] && log "last recorded stage: $last"
else
    NEW=1
    # Classify in a temporary workspace before deciding whether a run is new.
    RUN=$(mktemp -d "$D/.setup-XXXXXXXX") || die "cannot create temporary workspace"
fi
WORK=$RUN
mkdir -p "$RUN/backup" || die "cannot create $RUN"
chmod 0700 "$RUN"
touch "$RUN/stages"
stage S0-preflight
log "uid=$(id -u) label=$(cat /proc/self/attr/current 2>/dev/null || echo unknown) run=$RUN"

# ---------------------------------------------------------------------- S1 fetch
tar_file="$RUN/payload.tar"
stage S1-fetch
if [ -f "$tar_file" ] && [ "$(sha256sum "$tar_file" 2>/dev/null | cut -d' ' -f1)" = "$WANT_TAR" ]; then
    log "tar already present and valid; not re-fetching"
else
    # Flag ladder: the TV's curl build is only proven for a bare invocation,
    # so a flag failure retries with fewer flags before giving up. The hash
    # check below decides either way; a truncated fetch can never pass.
    rm -f "$tar_file" 2>/dev/null || true
    if "$CURL" -fsS -m 60 --proto '=http' -o "$tar_file" "$BASE/payload.tar" 2>>"$RUN/curl.err"; then
        :
    elif "$CURL" -fsS -m 60 -o "$tar_file" "$BASE/payload.tar" 2>>"$RUN/curl.err"; then
        log "curl retry without --proto"
    elif "$CURL" -o "$tar_file" "$BASE/payload.tar" 2>>"$RUN/curl.err"; then
        log "curl retry bare (no flags)"
    else
        die "fetch failed ($(head -c 120 "$RUN/curl.err" 2>/dev/null))"
    fi
fi
got=$(sha256sum "$tar_file" 2>/dev/null | cut -d' ' -f1)
[ "$got" = "$WANT_TAR" ] || die "tar hash mismatch (got $got)"
members=$(tar -t -f "$tar_file" 2>/dev/null) || die "tar list failed"
seen=""
while IFS= read -r member; do
    case "$member" in
        setup.sh|manifest.json|boot|agent|rollback|patch.bin|dropbear|authorized_keys) : ;;
        *) die "tar member not allowed" ;;
    esac
    case " $seen " in
        *" $member "*) die "tar member duplicate" ;;
    esac
    seen="$seen $member"
done <<EOF
$members
EOF
for f in setup.sh manifest.json boot agent rollback patch.bin; do
    case " $seen " in
        *" $f "*) : ;;
        *) die "tar member missing: $f" ;;
    esac
done
set -- setup.sh manifest.json boot agent rollback patch.bin
case " $seen " in *" dropbear "*) set -- "$@" dropbear ;; esac
case " $seen " in *" authorized_keys "*) set -- "$@" authorized_keys ;; esac
[ ! -L "$RUN/x/patch.bin" ] || die "tar member is a symlink"
if [ -f "$RUN/x/patch.bin" ]; then
    log "payload already extracted"
else
    mkdir -p "$RUN/x" || die "tar extract failed"
    tar -x -f "$tar_file" -C "$RUN/x" "$@" 2>/dev/null || die "tar extract failed"
fi
for f in "$@"; do
    [ ! -L "$RUN/x/$f" ] || die "tar member is a symlink"
done
for f in setup.sh manifest.json boot agent rollback patch.bin; do
    [ -e "$RUN/x/$f" ] || die "payload misses $f"
done
got=$(sha256sum "$RUN/x/patch.bin" 2>/dev/null | cut -d' ' -f1)
[ "$got" = "$WANT_PATCH" ] || die "patch hash mismatch (got $got)"
MAN="$RUN/x/manifest.json"
# The manifest is pretty-printed; keys are anchored and indentation ignored.
json_str() { sed -n "s/^ *\"$1\": *\"\([^\"]*\)\".*/\1/p" "$MAN" | head -n 1; }
json_num() { sed -n "s/^ *\"$1\": *\([^,}]*\).*/\1/p" "$MAN" | head -n 1 | sed 's/ *$//'; }
DEV=$(json_str device)
BLOCK=$(json_num carrier_block)
BLOCKS=$(json_num window_blocks)
CLEN=$(json_num carrier_len)
CSHA=$(json_str carrier_sha256)
WSHA=$(json_str window_sha256)
bad() { printf 'manifest: %s %s\n' "$1" "$2" >&2; exit 65; }
hash64() {
    case "$2" in *[!0123456789abcdef]*) bad "$1" 'must be 64 lowercase hex characters' ;; esac
    [ "${#2}" -eq 64 ] || bad "$1" 'must be 64 lowercase hex characters'
}
positive() {
    case "$2" in ''|*[!0-9]*) bad "$1" 'must be a positive decimal integer' ;; esac
    [ -n "$(printf '%s' "$2" | sed 's/^0*//')" ] || bad "$1" 'must be positive'
}
check_manifest() {
    case "$DEV" in
        /dev/mmcblk0p*)
            suffix=${DEV#/dev/mmcblk0p}
            case "$suffix" in ''|*[!0-9]*) bad device 'invalid path' ;; esac
            ;;
        /w/*.img)
            name=${DEV#/w/}
            name=${name%.img}
            case "$name" in ''|*[!A-Za-z0-9._-]*) bad device 'invalid path' ;; esac
            ;;
        *) bad device 'invalid path' ;;
    esac
    [ ! -L "$DEV" ] || bad device 'must not be a symlink'
    positive carrier_block "$BLOCK"
    positive window_blocks "$BLOCKS"
    positive carrier_len "$CLEN"
    BLOCK=$(printf '%s' "$BLOCK" | sed 's/^0*//')
    BLOCKS=$(printf '%s' "$BLOCKS" | sed 's/^0*//')
    CLEN=$(printf '%s' "$CLEN" | sed 's/^0*//')
    [ "${#BLOCK}" -le 10 ] && [ "$BLOCK" -le 2147483647 ] ||
        bad carrier_block 'must be 1..2147483647'
    case "$BLOCKS" in 1|2) : ;; *) bad window_blocks 'must be 1..2' ;; esac
    [ "${#CLEN}" -le 4 ] && [ "$CLEN" -le 1024 ] && [ "$CLEN" -le "$((BLOCKS * 512))" ] ||
        bad carrier_len 'must be 1..1024 and fit window_blocks'
    hash64 carrier_sha256 "$CSHA"
    grep -q '^ *"window_sha256":' "$MAN" || bad window_sha256 'missing'
    hash64 window_sha256 "$WSHA"
    [ "$CSHA" = "$WANT_CARRIER" ] || bad carrier_sha256 'disagrees with the pin'
}
check_manifest
cp "$MAN" "$RUN/manifest.json"

# ------------------------------------------------------------- S2 read + verify
stage S2-read
[ -e "$DEV" ] || die "carrier device $DEV absent"
# Root with full caps must at least read the device; the write itself is
# exercised (and verified) at S3, so no throwaway write probe happens here.
[ -r "$DEV" ] || die "cannot read $DEV (label?)"
[ -w "$DEV" ] || die "$DEV is not writable (label?) - S3 would fail"
window_blocks=$((BLOCKS))
if ! dd if="$DEV" bs=512 skip="$BLOCK" count="$window_blocks" of="$RUN/window.bin" 2>"$RUN/dd-read.err"; then
    die "cannot read blocks (check the label: $(head -c 120 "$RUN/dd-read.err"))"
fi
size=$(wc -c <"$RUN/window.bin" 2>/dev/null) || die "cannot size the window read"
[ "$size" -eq "$((BLOCKS * 512))" ] || die "short window read (got $size bytes)"
window_got=$(sha256sum "$RUN/window.bin" 2>/dev/null | cut -d' ' -f1)
head -c "$CLEN" "$RUN/window.bin" >"$RUN/current-carrier.bin"
got=$(sha256sum "$RUN/current-carrier.bin" 2>/dev/null | cut -d' ' -f1)
[ "$window_got" = "$WSHA" ] || [ "$got" = "$WANT_PATCH" ] ||
    die "window hash mismatch (got $window_got want $WSHA)"

PATCHED=0
if [ "$got" = "$WANT_PATCH" ]; then
    PATCHED=1
    log "already patched; skipping the write (current-carrier.bin is the patch)"
elif [ "$got" = "$WANT_CARRIER" ]; then
    cp "$RUN/current-carrier.bin" "$RUN/vendor-carrier.bin" 2>/dev/null || true
else
    die "window hash mismatch (got $got) - neither vendor nor our patch"
fi

# The fresh workspace is promoted only after S2 has classified the window.
# A patched window may reuse a successful direct child run with the same patch.
if [ "$NEW" -eq 1 ]; then
    previous=""
    if [ "$PATCHED" -eq 1 ] && [ -f "$D/last-run" ] && [ ! -L "$D/last-run" ]; then
        candidate=$(cat "$D/last-run" 2>/dev/null || true)
        case "$candidate" in
            "$D"/run-*)
                name=${candidate#"$D"/}
                case "$name" in
                    ''|*[!A-Za-z0-9_-]*) : ;;
                    *)
                        if [ -d "$candidate" ] && [ ! -L "$candidate" ] &&
                            [ -f "$candidate/stages" ] && [ ! -L "$candidate/stages" ] &&
                            [ -f "$candidate/log" ] && [ ! -L "$candidate/log" ] &&
                            [ -f "$candidate/patch.sha256" ] &&
                            [ ! -L "$candidate/patch.sha256" ] &&
                            [ "$(cat "$candidate/patch.sha256" 2>/dev/null)" = "$WANT_PATCH" ]; then
                            previous=$candidate
                        fi
                        ;;
                esac
                ;;
        esac
    fi
    if [ -n "$previous" ]; then
        RUN=$previous
        cat "$WORK/stages" >>"$RUN/stages" || die "cannot record reused stages"
        cat "$WORK/log" >>"$RUN/log" || die "cannot record reused log"
        log "reusing $RUN (already patched; patch.sha256 matches)"
    else
        RUN="$D/run-$(date -u '+%Y%m%dT%H%M%SZ' 2>/dev/null || echo run)-$$"
        mv "$WORK" "$RUN" || die "cannot create $RUN"
        WORK=$RUN
    fi
fi

# ------------------------------------------------------------------ S3 backup
if [ "$PATCHED" -eq 0 ]; then
    stage S3-backup
    i=0
    while [ "$i" -lt "$BLOCKS" ]; do
        n=$(printf '%03d' "$i")
        dd if="$DEV" bs=512 skip=$((BLOCK + i)) count=1 of="$RUN/backup/block-$n.bin" \
            2>/dev/null || die "backup read failed at block $((BLOCK + i))"
        i=$((i + 1))
    done
    # Verify the backup, not just that it exists: an unverified backup is not one.
    ( cd "$RUN/backup" && cat block-*.bin >"$RUN/backup.window" 2>/dev/null )
    got=$(head -c "$CLEN" "$RUN/backup.window" 2>/dev/null | sha256sum | cut -d' ' -f1)
    [ "$got" = "$WANT_CARRIER" ] || die "backup verification failed (got $got)"

    # ------------------------------------------------------------------- S3 write
    stage S3-write
    rm -f "$RUN/backup.window"
    # One full window write: the patch is padded to the carrier length, and the
    # tail block keeps its unchanged bytes because we wrote the whole window.
    cat "$RUN/x/patch.bin" >"$RUN/x/window.new" 2>/dev/null || die "cannot stage the patch"
    tail -c +"$((CLEN + 1))" "$RUN/window.bin" >>"$RUN/x/window.new" 2>/dev/null || true
    if ! dd if="$RUN/x/window.new" of="$DEV" bs=512 seek="$BLOCK" conv=notrunc \
            2>"$RUN/dd-write.err"; then
        die "write failed ($(head -c 120 "$RUN/dd-write.err"))"
    fi
    sync 2>/dev/null || true
    # Without this the fs serves the stale page and S4 lies.
    echo 3 >/proc/sys/vm/drop_caches 2>/dev/null || true

    # ----------------------------------------------------------------- S4 verify
    stage S4-verify
    dd if="$DEV" bs=512 skip="$BLOCK" count="$BLOCKS" of="$RUN/after.bin" 2>/dev/null \
        || die "cannot re-read after write"
    got=$(head -c "$CLEN" "$RUN/after.bin" 2>/dev/null | sha256sum | cut -d' ' -f1)
    [ "$got" = "$WANT_PATCH" ] || die "write verification failed (got $got)"
    log "block written and verified"
fi

# ------------------------------------------------------------------ S5 install
stage S5-install
for f in boot agent rollback; do
    cat "$WORK/x/$f" >"$D/$f" 2>/dev/null || die "cannot install $f"
    chmod 0755 "$D/$f" 2>/dev/null || true
done
cp "$WORK/manifest.json" "$D/manifest.json" 2>/dev/null || true

# Account material for the boot self-heal (only if one was requested).
rm -f "$D/account" "$D/pwhash" 2>/dev/null || true
if [ -n "$ACCOUNT" ] && [ -n "$PWHASH_B64" ]; then
    printf '%s\n' "$ACCOUNT" >"$D/account" 2>/dev/null || true
    printf '%s' "$PWHASH_B64" | base64 -d >"$D/pwhash" 2>/dev/null || true
    chmod 0600 "$D/pwhash" 2>/dev/null || true
    # Best effort now; the hook retries it at every boot if /etc is read-only.
    if [ -w /etc ] && ! grep -q "^${ACCOUNT}:" /etc/passwd 2>/dev/null; then
        tmp=/tmp/tiz0wn-p.$$
        { printf '%s:x:4001:0:tiz0wn:/home/%s:/bin/sh\n' "$ACCOUNT" "$ACCOUNT"
          cat /etc/passwd 2>/dev/null; } >"$tmp" 2>/dev/null &&
            cat "$tmp" >/etc/passwd 2>/dev/null && rm -f "$tmp"
        hash=$(cat "$D/pwhash" 2>/dev/null)
        grep -q "^${ACCOUNT}:" /etc/shadow 2>/dev/null ||
            printf '%s:%s:20000:0:99999:7:::\n' "$ACCOUNT" "$hash" >>/etc/shadow 2>/dev/null || true
        log "account created now"
    fi
fi

# ------------------------------------------------------------------- S6 agent
stage S6-agent
if [ -f "$D/agent" ]; then
    sh -c "$(cat "$D/agent")" >/dev/null 2>&1 &
    sleep 1
    if [ -s "$D/agent.pid" ] && kill -0 "$(cat "$D/agent.pid")" 2>/dev/null; then
        log "agent running (pid $(cat "$D/agent.pid"))"
    else
        log "agent did not start"
    fi
fi

# ---------------------------------------------------------------- S7 optional
# Dropbear is an unsigned binary: with UEP armed (our measured state) its
# execve is refused, so this stage is best-effort by design and only pays off
# on a build where UEP is down. Keys live under $D, never /etc (read-only).
if [ "$ARM_SSH" = 1 ]; then
    stage S7-ssh
    if [ -f "$WORK/x/dropbear" ]; then
        cat "$WORK/x/dropbear" >"$D/dropbear" 2>/dev/null &&
            chmod 0755 "$D/dropbear" 2>/dev/null || true
    fi
    if [ -f "$WORK/x/authorized_keys" ]; then
        mkdir -p "$D/dropbear" 2>/dev/null || true
        cat "$WORK/x/authorized_keys" >"$D/dropbear/authorized_keys" 2>/dev/null || true
    fi
    : >"$D/ssh-enabled"
    # Invoke the boot hook by content, as required while script-path UEP is armed.
    # A later job uses: sh -c "$(cat "$D/ssh-retry")".
    cat >"$D/ssh-retry" <<'EOF' || die "cannot install ssh-retry"
#!/bin/sh
D=${TIZ0WN_DIR:-/opt/usr/share/tvroot}
sh -c "$(cat "$D/boot")" sh ssh-retry
EOF
    chmod 0755 "$D/ssh-retry" 2>/dev/null || true
    sh -c "$(cat "$D/ssh-retry")" || die "ssh-retry failed"
    if [ -f "$D/ssh-ready" ]; then
        log "dropbear state=running"
    elif [ -f "$D/uep-armed" ]; then
        log "dropbear state=refused"
    elif [ -f "$D/ssh-missing" ]; then
        log "dropbear state=missing"
    else
        die "ssh-retry left no state marker"
    fi
fi

# ----------------------------------------------------------- S8 markers/report
stage S8-report
printf '%s\n' "$WANT_PATCH" >"$D/patch.sha256"
printf '%s\n' "$WANT_PATCH" >"$RUN/patch.sha256" || die "cannot record run patch hash"
: >"$D/enable"
printf '3\n' >"$D/tries"
rm -f "$D"/*.FAILED 2>/dev/null || true
printf '%s\n' "$RUN" >"$D/last-run.tmp-$$" || die "cannot record last-run"
mv -f "$D/last-run.tmp-$$" "$D/last-run" || die "cannot record last-run"
if [ "$WORK" != "$RUN" ]; then
    rm -rf "$WORK" || die "cannot remove temporary workspace"
fi
sync 2>/dev/null || true
log "OK; enable armed. Reboot to prove persistence; agent answers now."
exit 0
