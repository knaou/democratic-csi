#!/bin/sh
# ctld-wrapper.sh - Shell script for managing ctld configuration on FreeBSD
set -e

# Exclusive lock to prevent concurrent modifications
LOCKFILE="${CTLD_WRAPPER_LOCKFILE:-/var/run/ctld-wrapper.lock}"

if [ -z "$CTLD_WRAPPER_LOCKED" ]; then
    export CTLD_WRAPPER_LOCKED=1
    # FreeBSD lockf command: -s (silent), -t 30 (wait 30s)
    exec lockf -s -t 30 "$LOCKFILE" "$0" "$@"
fi

# Config file path
CTL_CONF="${CTLD_WRAPPER_CTL_CONF:-/etc/ctl.conf}"
CTL_CONF_DIR=$(dirname "$CTL_CONF")

# Ensure the config file exists
if [ ! -f "$CTL_CONF" ]; then
    touch "$CTL_CONF"
fi

# Usage helper
usage() {
    echo "Usage: $0 {create|delete|check} <iqn> [args...]" >&2
    exit 1
}

if [ $# -lt 2 ]; then
    usage
fi

CMD="$1"
IQN="$2"

target_exists_in_file() {
    conf_path="$1"
    target_iqn="$2"

    awk -v iqn="$target_iqn" '
        $1 == "target" && $2 == iqn {
            found = 1
        }
        END {
            exit found ? 0 : 1
        }
    ' "$conf_path"
}

managed_block_exists() {
    conf_path="$1"
    target_iqn="$2"

    grep -Fq "# DEMOCRATIC-CSI-BEGIN: $target_iqn" "$conf_path"
}

render_config_without_managed_block() {
    conf_path="$1"
    target_iqn="$2"
    output_path="$3"

    awk -v iqn="$target_iqn" '
        BEGIN { skip = 0 }
        $0 == "# DEMOCRATIC-CSI-BEGIN: " iqn { skip = 1; next }
        $0 == "# DEMOCRATIC-CSI-END: " iqn { skip = 0; next }
        !skip { print }
    ' "$conf_path" > "$output_path"
}

reload_ctld_with_rollback() {
    new_conf_path="$1"
    backup_conf_path="$2"

    if ! ctld -t -f "$new_conf_path" >/dev/null 2>&1; then
        echo "Error: Syntax check failed for the generated ctl.conf configuration." >&2
        ctld -t -f "$new_conf_path" >&2 || true
        return 1
    fi

    mv "$new_conf_path" "$CTL_CONF"

    if service ctld reload >/dev/null 2>&1; then
        return 0
    fi

    mv "$backup_conf_path" "$CTL_CONF"

    if ! service ctld reload >/dev/null 2>&1; then
        echo "Error: Failed to reload ctld service and failed to restore the previous configuration." >&2
        return 1
    fi

    echo "Error: Failed to reload ctld service. Restored previous configuration." >&2
    return 1
}

case "$CMD" in
    create)
        if [ $# -lt 3 ]; then
            echo "Usage: $0 create <iqn> <path> [portal-group] [auth-group]" >&2
            exit 1
        fi
        VOL_PATH="$3"
        PORTAL_GROUP="${4:-pg0}"
        AUTH_GROUP="${5:-no-authentication}"

        # Setup temp files alongside ctl.conf to keep mv atomic.
        TMP_CONF=$(mktemp "$CTL_CONF_DIR/ctl.conf.XXXXXX")
        BACKUP_CONF=$(mktemp "$CTL_CONF_DIR/ctl.conf.backup.XXXXXX")
        clean_tmp() {
            rm -f "$TMP_CONF" "$BACKUP_CONF"
        }
        trap clean_tmp EXIT INT TERM
        cp "$CTL_CONF" "$BACKUP_CONF"

        if target_exists_in_file "$CTL_CONF" "$IQN" && ! managed_block_exists "$CTL_CONF" "$IQN"; then
            echo "Target $IQN already exists outside CSI-managed blocks; leaving configuration unchanged."
            exit 0
        fi

        # 1. Strip any existing CSI-managed block for this IQN.
        render_config_without_managed_block "$CTL_CONF" "$IQN" "$TMP_CONF"

        # 2. Append the new block
        cat <<EOF >> "$TMP_CONF"
# DEMOCRATIC-CSI-BEGIN: $IQN
target $IQN {
    portal-group $PORTAL_GROUP
    auth-group $AUTH_GROUP
    lun 0 {
        path $VOL_PATH
    }
}
# DEMOCRATIC-CSI-END: $IQN
EOF

        # 3. Check if any changes were made compared to the current config
        if cmp -s "$CTL_CONF" "$TMP_CONF"; then
            # No changes, idempotent success
            exit 0
        fi

        # 4. Apply the change and restore the previous file if reload fails.
        if ! reload_ctld_with_rollback "$TMP_CONF" "$BACKUP_CONF"; then
            exit 1
        fi

        trap - EXIT INT TERM
        clean_tmp

        echo "Successfully created and loaded target $IQN"
        ;;

    delete)
        # Setup temp files alongside ctl.conf to keep mv atomic.
        TMP_CONF=$(mktemp "$CTL_CONF_DIR/ctl.conf.XXXXXX")
        BACKUP_CONF=$(mktemp "$CTL_CONF_DIR/ctl.conf.backup.XXXXXX")
        clean_tmp() {
            rm -f "$TMP_CONF" "$BACKUP_CONF"
        }
        trap clean_tmp EXIT INT TERM
        cp "$CTL_CONF" "$BACKUP_CONF"

        # 1. Remove the target block
        render_config_without_managed_block "$CTL_CONF" "$IQN" "$TMP_CONF"

        # 2. Check if the block was actually present
        if cmp -s "$CTL_CONF" "$TMP_CONF"; then
            # Not present, nothing to delete (idempotent success)
            exit 0
        fi

        # 3. Apply the change and restore the previous file if reload fails.
        if ! reload_ctld_with_rollback "$TMP_CONF" "$BACKUP_CONF"; then
            exit 1
        fi
        trap - EXIT INT TERM
        clean_tmp

        echo "Successfully deleted target $IQN"
        ;;

    check)
        if ! ctld -t -f "$CTL_CONF" >/dev/null 2>&1; then
            echo "Error: Current ctl.conf failed syntax validation." >&2
            exit 2
        fi

        if ! service ctld onestatus >/dev/null 2>&1; then
            echo "Error: ctld service is not running." >&2
            exit 2
        fi

        if target_exists_in_file "$CTL_CONF" "$IQN"; then
            echo "Target $IQN is configured."
            exit 0
        else
            echo "Target $IQN is not configured."
            exit 1
        fi
        ;;

    *)
        usage
        ;;
esac
