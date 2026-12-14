#!/bin/bash
set -e

# Allow users to pass custom commands (e.g., docker-compose run --rm mikrotik-backup /app/backup.sh)
# This is a Docker best practice and allows for easy isolated testing.
if [ "$#" -gt 0 ]; then
    exec "$@"
fi

# If a _FILE environment variable is provided and the file exists,
# read its contents and export it as the standard variable.
if [ -n "$BACKUP_PASSWORD_FILE" ] && [ -f "$BACKUP_PASSWORD_FILE" ]; then
    export BACKUP_PASSWORD=$(cat "$BACKUP_PASSWORD_FILE")
fi

if [ -n "$SENTRY_DSN_FILE" ] && [ -f "$SENTRY_DSN_FILE" ]; then
    export SENTRY_DSN=$(cat "$SENTRY_DSN_FILE")
fi

# Run immediately on startup if requested
if [ "${RUN_ON_STARTUP:-false}" = "true" ]; then
    echo "=> RUN_ON_STARTUP=true detected. Executing backup immediately..."
    # backup.sh exits 1 when a router failed; that must not stop the container (set -e).
    # The code is kept for run-once mode below.
    STARTUP_RC=0
    /app/backup.sh || STARTUP_RC=$?
    if [ "$STARTUP_RC" -eq 0 ]; then
        echo "=> Immediate run completed."
    else
        # Supercronic did not start this run, so Sentry does not hear about it (Healthchecks does)
        echo "=> Immediate run failed (see above). Not reported to Sentry. Continuing."
    fi
fi

# Schedule or Run-Once logic
if [ -n "$CRON_SCHEDULE" ]; then
    echo "=> CRON_SCHEDULE detected: '$CRON_SCHEDULE'"
    
    if [ -n "$SENTRY_DSN" ]; then
        echo "=> SENTRY_DSN detected: Job failures will be reported to Sentry"
    fi

    if [ -n "$HC_PING_URL" ] || { [ -n "$HC_PING_URL_FILE" ] && [ -f "$HC_PING_URL_FILE" ] && [ -r "$HC_PING_URL_FILE" ]; }; then
        echo "=> Healthchecks ping URL detected: each run pings start, success or fail"
    elif [ -n "$HC_PING_URL_FILE" ]; then
        echo "=> WARNING: HC_PING_URL_FILE is set, but $HC_PING_URL_FILE is missing or unreadable: no Healthchecks pings"
    fi

    echo "=> Starting in daemon mode using Supercronic..."
    
    # Generate the crontab dynamically in the runtime directory
    echo "$CRON_SCHEDULE /app/backup.sh" > /run/crontab
    
    # Use 'exec' to replace the entrypoint process with Supercronic for proper signal handling.
    exec supercronic /run/crontab

# Legacy Run-Once Mode (No Cron)
else
    # Prevent running twice if RUN_ON_STARTUP was already executed
    if [ "${RUN_ON_STARTUP:-false}" != "true" ]; then
        echo "=> No CRON_SCHEDULE detected. Running backup once and exiting..."
        exec /app/backup.sh
    else
        echo "=> Exiting with the immediate run's result."
        exit "${STARTUP_RC:-0}"
    fi
fi