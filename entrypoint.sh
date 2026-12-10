#!/usr/bin/env bash
set -Eeuo pipefail

# TRADING_MODE:
#   paper | live  one IB Gateway in this container (the original layout).
#   both          live AND paper IB Gateways in ONE container. IBKR shares the
#                 live user's market data with its paper account only while
#                 both sessions run on the SAME device; two containers look like
#                 two devices, so the second login to arrive takes the data and
#                 the other gets IB error 10197 "No market data during competing
#                 live session". In this mode each Gateway is supervised and
#                 restarted on its own, so a live 2FA timeout never takes the
#                 paper Gateway down with it.

# Read Docker secrets without placing their contents in image layers or
# docker-compose environment configuration.
read_secret() {
    local name="$1" file_var="${1}_FILE"
    local file="${!file_var:-}"
    if [[ -n "$file" ]]; then
        [[ -r "$file" ]] || { echo "Secret file is not readable: $file" >&2; exit 1; }
        printf -v "$name" '%s' "$(<"$file")"
    fi
}

case "${TRADING_MODE:-paper}" in
    paper|live) TRADING_MODE="${TRADING_MODE:-paper}"; MODES=("$TRADING_MODE") ;;
    both) MODES=(live paper) ;;
    *) echo 'TRADING_MODE must be paper, live or both' >&2; exit 1 ;;
esac

read_secret TWS_USERID
read_secret TWS_PASSWORD
read_secret VNC_SERVER_PASSWORD
[[ -n "${TWS_USERID:-}" ]] || { echo 'TWS_USERID_FILE must provide an IBKR username' >&2; exit 1; }
[[ -n "${TWS_PASSWORD:-}" ]] || { echo 'TWS_PASSWORD_FILE must provide an IBKR password' >&2; exit 1; }
if [[ "$TRADING_MODE" == both ]]; then
    # TWS_USERID / TWS_PASSWORD are the LIVE login; the paper account has its
    # own username and password.
    read_secret TWS_USERID_PAPER
    read_secret TWS_PASSWORD_PAPER
    [[ -n "${TWS_USERID_PAPER:-}" ]] || { echo 'TRADING_MODE=both needs TWS_USERID_PAPER_FILE' >&2; exit 1; }
    [[ -n "${TWS_PASSWORD_PAPER:-}" ]] || { echo 'TRADING_MODE=both needs TWS_PASSWORD_PAPER_FILE' >&2; exit 1; }
fi
[[ -n "${VNC_SERVER_PASSWORD:-}" ]] || { echo 'VNC_SERVER_PASSWORD_FILE must provide a VNC password' >&2; exit 1; }
[[ ${#VNC_SERVER_PASSWORD} -le 8 ]] || { echo 'x11vnc supports VNC passwords up to 8 characters' >&2; exit 1; }

# IBC consumes its configuration file at startup. Keep the credential-bearing
# files in the container's writable layer with owner-only permissions.
umask 077
mkdir -p "$HOME/.ibc" "$HOME/.vnc"

# Single mode keeps its settings in /data/settings (unchanged); both mode keeps
# one settings tree per Gateway, /data/live/settings and /data/paper/settings,
# so each can be its own volume (e.g. the volumes of the two-container layout,
# mounted at /data/live and /data/paper).
settings_dir() {
    if [[ "$TRADING_MODE" == both ]]; then echo "/data/$1/settings"; else echo /data/settings; fi
}

# AutoRestartTime (e.g. "11:00 AM", container time zone) restarts the Gateway
# daily WITHOUT a new login, so a live account needs 2FA only after IBKR's
# weekly logoff. ColdRestartTime (hh:mm, container time zone, must fall after
# 01:00 US/Eastern on Sunday) is when that weekly full login happens.
write_ibc_config() {
    local mode="$1" user="$2" password="$3" read_only="$4"
    cat > "$HOME/.ibc/config-$mode.ini" <<EOF
IbLoginId=${user}
IbPassword=${password}
TradingMode=${mode}
ReadOnlyApi=${read_only}
AcceptNonBrokerageAccountWarning=yes
SecondFactorAuthenticationTimeout=${TWOFA_TIMEOUT:-180}
ExistingSessionDetectedAction=primary
CommandServerPort=0
AutoRestartTime=${AUTO_RESTART_TIME:-}
ColdRestartTime=${COLD_RESTART_TIME:-}
EOF
}

if [[ "$TRADING_MODE" == both ]]; then
    write_ibc_config live "$TWS_USERID" "$TWS_PASSWORD" "${LIVE_READ_ONLY_API:-${READ_ONLY_API:-no}}"
    write_ibc_config paper "$TWS_USERID_PAPER" "$TWS_PASSWORD_PAPER" "${PAPER_READ_ONLY_API:-${READ_ONLY_API:-no}}"
    unset TWS_USERID_PAPER TWS_PASSWORD_PAPER
else
    write_ibc_config "$TRADING_MODE" "$TWS_USERID" "$TWS_PASSWORD" "${READ_ONLY_API:-no}"
fi
unset TWS_USERID TWS_PASSWORD

for mode in "${MODES[@]}"; do
    dir="$(settings_dir "$mode")"
    mkdir -p "$dir"
    if [[ ! -f "$dir/jts.ini" ]]; then
        cp "$TWS_PATH/jts.ini.tmpl" "$dir/jts.ini"
        chmod 600 "$dir/jts.ini"
    fi
done

# x11vnc's password file avoids putting the VNC password in its process args.
x11vnc -storepasswd "$VNC_SERVER_PASSWORD" "$HOME/.vnc/passwd" >/dev/null
unset VNC_SERVER_PASSWORD

CHILD_PIDS=()
GATEWAY_PIDS=()
cleanup() {
    # Gateways first (IBC forwards TERM to Java), then the helpers.
    kill -TERM "${GATEWAY_PIDS[@]}" 2>/dev/null || true
    wait "${GATEWAY_PIDS[@]}" 2>/dev/null || true
    kill "${CHILD_PIDS[@]}" 2>/dev/null || true
    wait 2>/dev/null || true
    exit 0
}
trap cleanup TERM INT

Xvfb "$DISPLAY" -screen 0 "${SCREEN_SIZE:-1280x800x24}" -nolisten tcp &
CHILD_PIDS+=($!)

for _ in $(seq 1 50); do
    [[ -S /tmp/.X11-unix/X1 ]] && break
    sleep 0.1
done

x11vnc -display "$DISPLAY" -rfbauth "$HOME/.vnc/passwd" -forever -shared \
    -localhost -rfbport 5900 -noxdamage &
CHILD_PIDS+=($!)
socat TCP-LISTEN:5901,bind=0.0.0.0,reuseaddr,fork TCP:127.0.0.1:5900 &
CHILD_PIDS+=($!)

# IB Gateway listens on loopback inside the container (live 4001, paper 4002).
# Forward through socat so Docker can publish it: live on 4003, paper on 4004.
for mode in "${MODES[@]}"; do
    if [[ "$mode" == live ]]; then
        socat TCP-LISTEN:4003,bind=0.0.0.0,reuseaddr,fork TCP:127.0.0.1:4001 &
    else
        socat TCP-LISTEN:4004,bind=0.0.0.0,reuseaddr,fork TCP:127.0.0.1:4002 &
    fi
    CHILD_PIDS+=($!)
done

# The installed IB Gateway build is recorded at image build time; IBC locates
# the Gateway under $TWS_PATH/ibgateway/<version>.
IB_GATEWAY_VERSION="$(<"$TWS_PATH/VERSION")"

# Run one Gateway under IBC. IBC's own loop already handles the Gateway's daily
# auto-restart. In both mode, when IBC itself ends (2FA timeout, IBKR's weekly
# logoff, a crash) this loop starts it again after RELOGIN_DELAY seconds; in
# single mode the container exits as before and Docker's restart policy acts.
run_gateway() {
    local mode="$1" child="" rc
    trap '[[ -n "$child" ]] && kill -TERM "$child" 2>/dev/null; wait "$child" 2>/dev/null; exit 0' TERM INT
    while :; do
        echo "Starting IB Gateway ${IB_GATEWAY_VERSION} (${mode}) via IBC"
        /opt/ibc/scripts/ibcstart.sh "$IB_GATEWAY_VERSION" -g \
            "--tws-path=$TWS_PATH" \
            "--ibc-path=$IBC_PATH" \
            "--ibc-ini=$HOME/.ibc/config-$mode.ini" \
            "--on2fatimeout=${TWOFA_TIMEOUT_ACTION:-exit}" \
            "--tws-settings-path=$(settings_dir "$mode")" &
        child=$!
        rc=0
        wait "$child" || rc=$?
        child=""
        if [[ "$TRADING_MODE" != both ]]; then
            return "$rc"
        fi
        echo "IB Gateway (${mode}) exited with status ${rc}; starting it again in ${RELOGIN_DELAY:-60}s"
        sleep "${RELOGIN_DELAY:-60}" &
        child=$!
        wait "$child" || true
        child=""
    done
}

for mode in "${MODES[@]}"; do
    run_gateway "$mode" &
    GATEWAY_PIDS+=($!)
    # Let the first Gateway reach its login dialog before the second starts:
    # both share one X display and one install directory.
    if [[ ${#MODES[@]} -gt 1 ]]; then
        sleep "${SECOND_GATEWAY_DELAY:-20}"
    fi
done

rc=0
wait "${GATEWAY_PIDS[@]}" || rc=$?
exit "$rc"
