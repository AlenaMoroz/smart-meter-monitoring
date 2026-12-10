#!/bin/sh
# Builds the password file from Docker secrets, then starts the broker.
set -eu

AUTH_DIR=/mosquitto/auth
PASSWD="$AUTH_DIR/passwd"

umask 077
: > "$PASSWD"

add_user() {
    user="$1"
    file="$2"
    password="$(tr -d '\r\n' < "$file")"
    case "$password" in
        '' | *:*)
            echo "mosquitto: password of user '$user' is empty or contains ':'" >&2
            exit 1
            ;;
    esac
    printf '%s:%s\n' "$user" "$password" >> "$PASSWD"
}

add_user n8n       /run/secrets/mqtt_n8n_password
add_user simulator /run/secrets/mqtt_sim_password
add_user tests     /run/secrets/mqtt_test_password

# hashes the plain text file in place, so no password appears in a command line
mosquitto_passwd -U "$PASSWD"

cp /mosquitto-init/acl "$AUTH_DIR/acl"
chmod 0600 "$AUTH_DIR/acl" "$PASSWD"
chown mosquitto:mosquitto "$PASSWD" "$AUTH_DIR/acl" "$AUTH_DIR"

exec /usr/sbin/mosquitto -c /mosquitto-init/mosquitto.conf
