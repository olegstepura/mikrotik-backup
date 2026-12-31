#!/bin/bash

# Paths
SSH_DIR="/ssh"
KEY_FILE="${SSH_DIR}/id_ed25519"
PUB_KEY_FILE="${KEY_FILE}.pub"
RSA_KEY_FILE="${SSH_DIR}/id_rsa"
KNOWN_HOSTS="${SSH_DIR}/known_hosts"
BACKUP_ROOT="/backups"

# Read a <VAR>_FILE secret into <VAR>. Done here as well as in the entrypoint, so a manual
# `docker exec ... /app/backup.sh` (which does not inherit the entrypoint's exports) gets it too.
load_file_var() {
    local var="$1" file_var="${1}_FILE"
    [ -n "${!file_var}" ] || return 0
    if [ -f "${!file_var}" ] && [ -r "${!file_var}" ]; then
        export "$var"="$(cat "${!file_var}")"
    else
        echo "⚠️  ${file_var} is set, but ${!file_var} is missing or unreadable: ${var} not loaded"
    fi
}
load_file_var BACKUP_PASSWORD
load_file_var HC_PING_URL

# Config from ENV
R_USER="${BACKUP_USER:-backup}"
ZIP_PASS="${BACKUP_PASSWORD}"
IPS=($MIKROTIK_IPS)

# Retention
KEEP_LAST_N=${KEEP_LAST_N:-7}
KEEP_MONTHS=${KEEP_MONTHS:-6}

# Healthchecks.io (or self-hosted Healthchecks) ping. Optional; a failed ping never fails the
# backup. The URL is a secret (anyone with it can fake a success), so it is never printed.
# The suffix (/start, /fail) goes before any query string: a slug URL such as
# https://hc-ping.com/<key>/<slug>?create=1 must become .../<slug>/fail?create=1, not
# ...?create=1/fail, which Healthchecks takes as a success ping.
hc_ping() {
    [ -n "$HC_PING_URL" ] || return 0
    local suffix="$1" body="$2" base query
    base="${HC_PING_URL%%\?*}"
    query="${HC_PING_URL:${#base}}"
    curl -fsS -m 10 --retry 3 -o /dev/null --data-raw "$body" "${base%/}${suffix}${query}" ||
        echo "⚠️  Healthchecks ping${suffix:- (success)} failed"
}

fail_run() {
    echo "❌ ERROR: $1"
    hc_ping /fail "$1"
    exit 1
}

hc_ping /start ""

# Fail loudly if no IPs are configured
if [ ${#IPS[@]} -eq 0 ]; then
    fail_run "MIKROTIK_IPS is empty or not set. Please configure your target IP addresses."
fi

# SSH Key Check / Generation (before the password check: the first run only makes the key)
if [ ! -f "$KEY_FILE" ]; then
    echo "=================================================================="
    echo "🔑 INITIAL SETUP: SSH KEY GENERATION"
    echo "=================================================================="
    ssh-keygen -t ed25519 -f "$KEY_FILE" -N "" -q
    PUB_KEY=$(cat "$PUB_KEY_FILE")

    echo "✅ New SSH key generated!"
    echo ""
    echo "⚠️  RouterOS 6: do NOT use the commands below. It needs an RSA key and an explicit password,"
    echo "see \"RouterOS 6\" in the README."
    echo ""
    echo "⚠️  IMPORTANT: Copy and paste these commands LINE BY LINE into your MikroTik terminal."
    echo "When you run the second command, the router will prompt you to type a password."
    echo "------------------------------------------------------------------"
    echo "/user group add name=backup-group policy=ssh,read,write,ftp,sensitive,test,password,policy;"
    echo "/user add name=$R_USER group=backup-group comment=\"Backup Bot\";"
    echo "/user ssh-keys add user=$R_USER key=\"$PUB_KEY\";"
    echo "------------------------------------------------------------------"
    echo ""
    echo "=================================================================="
    # Setup step, not an error: exit 0 as before, but no backup was made
    hc_ping /fail "No SSH key yet: generated one, add it to the routers and run again."
    exit 0
fi

# Never write an archive without a password
if [ -z "$ZIP_PASS" ]; then
    fail_run "BACKUP_PASSWORD (or BACKUP_PASSWORD_FILE) is empty or not set. Refusing to create unencrypted archives."
fi

DATE=$(date +%Y-%m-%d_%H-%M-%S)
# No -q: it would also hide "Host key verification failed." and "Permission denied", the
# usual reasons a router stops backing up. LogLevel=ERROR still drops the warnings.
SSH_OPTS=(-o LogLevel=ERROR -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KNOWN_HOSTS" -i "$KEY_FILE")
# RouterOS 6 takes no Ed25519 user keys, so an optional RSA key is offered after the Ed25519 one.
# RouterOS 6 also does not announce rsa-sha2 signatures (no server-sig-algs), and OpenSSH then
# skips an RSA key unless ssh-rsa is allowed. Routers that announce rsa-sha2 still get that.
if [ -f "$RSA_KEY_FILE" ]; then
    SSH_OPTS+=(-i "$RSA_KEY_FILE" -o PubkeyAcceptedAlgorithms=+ssh-rsa)
fi

# Warn when a router lets the backup user in without a key (empty password): the backups work
# then, so nothing else shows it. Such a login passes either with no authentication at all or with
# an empty password, so the forced askpass (no output) answers the password prompt with "".
# Only a warning: the result of the run does not change. ConnectTimeout does not cover a router
# that goes silent later, so a time limit keeps this check from holding up the rest of the run.
check_open_login() {
    local out
    out=$(SSH_ASKPASS=/bin/true SSH_ASKPASS_REQUIRE=force timeout 30 ssh "${SSH_OPTS[@]}" \
        -o PubkeyAuthentication=no -o PreferredAuthentications=password -o NumberOfPasswordPrompts=1 \
        "${R_USER}@$1" ':put "KEYLESS_LOGIN"' 2>&1)
    if [[ "$out" == *KEYLESS_LOGIN* ]]; then
        echo "⚠️  SECURITY: $1 lets '${R_USER}' log in over SSH without a key. Set a password for this user on the router."
    elif [[ "$out" != *"Permission denied"* ]]; then
        echo "⚠️  Could not check if $1 refuses a login without a key: ${out:-no output}"
    fi
}

FAILED=()

# Process IP Array
for R_HOST in "${IPS[@]}"; do
echo "=================================================================="
    echo "🚀 Backing up: $R_HOST"

    DEST_DIR="${BACKUP_ROOT}/${R_HOST}"
    mkdir -p "$DEST_DIR"

    BKP_NAME="bkp_${DATE}"

    # Generate a temporary 16-char random password
    TEMP_MT_PASS=$(tr -dc A-Za-z0-9 </dev/urandom | head -c 16)
    echo "$TEMP_MT_PASS" > "${DEST_DIR}/${BKP_NAME}_router_pass.txt"

    # Generate the binary backup securely on the router. The output is kept: on failure it is
    # the only explanation (e.g. "Host key verification failed." after a router reset).
    SAVE_OUT=$(ssh "${SSH_OPTS[@]}" "${R_USER}@${R_HOST}" \
        "/system backup save name=${BKP_NAME} password=${TEMP_MT_PASS}" 2>&1)
    SAVE_RC=$?

    # Try RouterOS v7 export. Capture the output to check for v6 syntax errors.
    EXPORT_OUT=$(ssh "${SSH_OPTS[@]}" "${R_USER}@${R_HOST}" "/export show-sensitive file=${BKP_NAME}" 2>&1)

    # If the router complains about the syntax, it is likely v6. Run the v6 export fallback.
    if echo "$EXPORT_OUT" | grep -qi -E "expected end of command|bad command|syntax error"; then
        EXPORT_OUT=$(ssh "${SSH_OPTS[@]}" "${R_USER}@${R_HOST}" "/export file=${BKP_NAME}" 2>&1)
    fi

    sleep 5

    # Pull the files. A non-zero exit can leave a truncated file: then nothing that arrived counts.
    scp "${SSH_OPTS[@]}" "${R_USER}@${R_HOST}:${BKP_NAME}.*" "$DEST_DIR/"
    SCP_RC=$?
    DISCARDED=()
    if [ "$SCP_RC" -ne 0 ]; then
        for EXT in backup rsc; do
            [ -f "${DEST_DIR}/${BKP_NAME}.${EXT}" ] && DISCARDED+=(".${EXT}")
        done
        rm -f "${DEST_DIR}/${BKP_NAME}.backup" "${DEST_DIR}/${BKP_NAME}.rsc"
    fi

    # Pack whatever arrived (including the text file with the router-level backup password).
    # A run counts as good only with both the binary backup and the export. A half (say, the
    # export without the binary) is kept as <name>_partial.7z, outside the retention below,
    # and the run fails.
    PARTS=()
    MISSING=()
    for EXT in backup rsc; do
        if [ -f "${DEST_DIR}/${BKP_NAME}.${EXT}" ]; then
            PARTS+=("${DEST_DIR}/${BKP_NAME}.${EXT}")
        else
            MISSING+=(".${EXT}")
        fi
    done
    ARCHIVE="${DEST_DIR}/${BKP_NAME}.7z"
    [ ${#MISSING[@]} -eq 0 ] || ARCHIVE="${DEST_DIR}/${BKP_NAME}_partial.7z"
    PACKED=false
    if [ ${#PARTS[@]} -gt 0 ]; then
        if 7z a -p"${ZIP_PASS}" -mhe=on "$ARCHIVE" "${PARTS[@]}" "${DEST_DIR}/${BKP_NAME}_router_pass.txt" > /dev/null; then
            PACKED=true
        else
            rm -f "$ARCHIVE"
        fi
    fi

    # Cleanup local temp files and the router copies, also after a failure (else they pile up
    # on the router's flash night after night)
    rm -f "${DEST_DIR}/${BKP_NAME}.backup" "${DEST_DIR}/${BKP_NAME}.rsc" "${DEST_DIR}/${BKP_NAME}_router_pass.txt"
    ssh "${SSH_OPTS[@]}" "${R_USER}@${R_HOST}" "/file remove [find name~\"${BKP_NAME}\"]" >/dev/null 2>&1

    # After the backup, so the refused login cannot get in its way. Skipped only when both the save
    # (ssh exit 255) and the download failed: the router is then unreachable or refuses the login,
    # and the error below says so. 255 alone can also be a connection lost after the login.
    if [ "$SAVE_RC" -ne 255 ] || [ "$SCP_RC" -eq 0 ]; then
        check_open_login "$R_HOST"
    fi

    # Partial archives: only the newest KEEP_LAST_N stay, and at least one, so KEEP_LAST_N=0
    # never deletes the partial this run just wrote
    KEEP_PARTIALS=$(( KEEP_LAST_N > 0 ? KEEP_LAST_N : 1 ))
    ls -1t "$DEST_DIR"/*_partial.7z 2>/dev/null | tail -n +$((KEEP_PARTIALS + 1)) | while read -r FILE; do rm -f "$FILE"; done

    if [ "$PACKED" = true ] && [ ${#MISSING[@]} -eq 0 ]; then
        # GFS Retention over the complete archives only (partials never take their slots)
        cd "$DEST_DIR" || continue
        FILES=$(ls -1t *.7z 2>/dev/null | grep -v '_partial\.7z$')
        if [ -n "$FILES" ]; then
            COUNT=0; MONTHS_KEPT=0; declare -A KEPT_MONTHS_MAP
            for FILE in $FILES; do
                ((COUNT++))
                if [ "$COUNT" -le "$KEEP_LAST_N" ]; then continue; fi
                YYYY_MM=$(echo "$FILE" | grep -oE '[0-9]{4}-[0-9]{2}' | head -1)
                if [[ -z "${KEPT_MONTHS_MAP[$YYYY_MM]}" && "$MONTHS_KEPT" -lt "$KEEP_MONTHS" ]]; then
                    KEPT_MONTHS_MAP[$YYYY_MM]=1; ((MONTHS_KEPT++)); continue
                fi
                rm "$FILE"
            done
            unset KEPT_MONTHS_MAP
        fi
        echo "✅ Done: $R_HOST"
    else
        if [ "$PACKED" = true ]; then
            echo "❌ ERROR: Incomplete backup of $R_HOST: missing ${MISSING[*]} (kept what arrived in $(basename "$ARCHIVE"))."
        else
            echo "❌ ERROR: Failed to generate, download or pack files for $R_HOST."
        fi
        # What the router or ssh said. RouterOS may print an error and still exit 0.
        if [ "$SCP_RC" -ne 0 ]; then
            if [ ${#DISCARDED[@]} -gt 0 ]; then
                echo "   download: scp exit ${SCP_RC} (discarded what arrived: ${DISCARDED[*]})"
            else
                echo "   download: scp exit ${SCP_RC} (nothing arrived)"
            fi
        fi
        if [[ " ${MISSING[*]} " == *" .backup "* ]]; then
            echo "   backup save: ssh exit ${SAVE_RC}: ${SAVE_OUT:-no output}"
        fi
        if [[ " ${MISSING[*]} " == *" .rsc "* ]]; then
            echo "   export: ${EXPORT_OUT:-no output}"
        fi
        FAILED+=("$R_HOST")
    fi
done

echo "=================================================================="
if [ ${#FAILED[@]} -gt 0 ]; then
    # Non-zero exit: Supercronic logs the job as failed and reports it to Sentry
    fail_run "Backup failed for ${#FAILED[@]} of ${#IPS[@]} router(s): ${FAILED[*]}"
fi
echo "✅ All ${#IPS[@]} router(s) backed up."
hc_ping "" "All ${#IPS[@]} router(s) backed up."
