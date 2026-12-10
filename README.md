# Local IB Gateway image

This image follows the useful parts of [gnzsnz/ib-gateway-docker](https://github.com/gnzsnz/ib-gateway-docker): IBC automates the Gateway UI, Xvfb supplies a display, x11vnc provides optional GUI access, and socat forwards the loopback-only IB API ports. The Gateway installer is downloaded directly from IBKR's official `download2.interactivebrokers.com` stable/latest endpoint during the image build. IBC is downloaded from its upstream GitHub release.

## Credentials

Create five files under `secrets/`:

```sh
mkdir -p secrets
umask 077
printf '%s' 'your-ibkr-username' > secrets/ib_username.txt
printf '%s' 'your-ibkr-password' > secrets/ib_password.txt
printf '%s' 'your-paper-username' > secrets/ib_paper_username.txt
printf '%s' 'your-paper-password' > secrets/ib_paper_password.txt
printf '%s' 'your-vnc-password' > secrets/vnc_password.txt
```

The paper files can hold the paper trading username IBKR issued for the account, or the same live credentials (IBC then selects the paper account at login). Both gateways share the VNC password.

Protect those files and never commit them. The VNC password file is mandatory; VNC will not start without it. x11vnc uses the VNC password file format, which supports at most eight password characters, so choose eight or fewer characters. The VNC listener is restricted to localhost on the host and within the container.

IBKR account credentials are supplied through Compose secret files and written only to a mode-0600 IBC configuration file inside the container at startup. IB Gateway's API socket does not authenticate clients with an API username or password. The API ports are therefore published only on host loopback (`127.0.0.1`); do not change those bindings to `0.0.0.0` or expose them to an untrusted network. Any local process that can reach the port can submit requests, including orders when `READ_ONLY_API=no`.

## Build and run

```sh
cp .env.example .env
docker compose up --build -d
docker compose logs -f ib-gateway
```

The old two-container layout is still available: `docker compose --profile split up -d ib-gateway-live ib-gateway-paper`.

The GitHub Actions workflow in this repository builds and publishes
`ghcr.io/nathan0000/ib-gateway-official:latest` on pushes to `develop` and on
manual workflow dispatch. The image labels its source repository so GitHub can
link the GHCR package. GHCR packages may default to private; make the package
public in GitHub Packages settings if it should be pullable without
authentication.

Live and paper run as two IB Gateway processes in ONE container
(`TRADING_MODE=both`, the default service `ib-gateway`). One Gateway process
can only be logged in to one trading mode, so there are two — but they must
share a device: IBKR shares the live user's market data with its paper
account only while both sessions run on the same device. Run as two
containers, whichever logs in second takes the data and the other gets IB
error 10197 "No market data during competing live session".

| Gateway | API | Settings |
| --- | --- | --- |
| live | `127.0.0.1:4001` | volume `gateway-settings-live` at `/data/live` |
| paper | `127.0.0.1:4002` | volume `gateway-settings-paper` at `/data/paper` |

VNC (`127.0.0.1:5900`) shows both Gateway windows on one display.

Each Gateway is supervised on its own: if one ends — a live login whose 2FA
was not approved, IBKR's weekly logoff, a crash — it logs in again after
`RELOGIN_DELAY` seconds while the other keeps running. `AUTO_RESTART_TIME`
(e.g. `11:00 AM`) makes the daily restart re-use the session, so the live
login needs 2FA only after the weekly logoff (`COLD_RESTART_TIME`, Sunday,
container time zone, after 01:00 US/Eastern).

`TRADING_MODE=paper` or `live` still runs a single Gateway exactly as before
(settings in `/data/settings`; the container exits when the Gateway ends).

Applications pick the mode by port. Set `LIVE_READ_ONLY_API=yes` or `PAPER_READ_ONLY_API=yes` in `.env` to block order submission on that gateway. Open a VNC client if you need to complete or inspect login/2FA; live logins typically require IBKR Mobile 2FA approval.

## What gets installed

The build downloads IBKR's **standalone IB Gateway** installer
(`ibgateway-<channel>-standalone-linux-<arch>.sh` from
`download2.interactivebrokers.com`) — not Trader Workstation and not the
Client Portal (web API) Gateway — and fails if the installed product is not
IB Gateway. The installed build (e.g. `10.52.1c`) is read from the installer
itself and logged at startup (`Starting IB Gateway <version> ...`).

What VNC shows is expected to change: before login it is the "IBKR Gateway"
window with *API Type: FIX CTCI / IB API* and *Live / Paper Trading*. Once IBC
logs in, that window is replaced by the Gateway status window (API
connections and log), and IBC may briefly open the *Configuration* dialog
(titled "... Trader Workstation Configuration", which IB Gateway reuses). Those
are all IB Gateway screens.

## Updating

IBKR only serves the current build of each channel and keeps no historical
installers. `IB_GATEWAY_CHANNEL` selects `latest` (default, newest features) or
`stable`. Rebuild without cache to pick up the newest build, because IBKR's
`version.json` can lag the installer:

```sh
docker compose build --no-cache --pull
docker compose up -d
```

Set `IB_GATEWAY_VERSION` (e.g. `10.52.1c`) to make the build fail if IBKR's
current build differs. `IBC_VERSION` is pinned separately; check
[IBC releases](https://github.com/IbcAlpha/IBC/releases) for updates.

This image has not been run against an IBKR account as part of its addition. Login, 2FA, and API settings can require a first manual VNC session.
