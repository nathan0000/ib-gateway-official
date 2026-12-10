# Build an IB Gateway image from IBKR's official standalone IB Gateway
# installer (not TWS, not the Client Portal Gateway) and IBC for unattended
# startup. IBKR only serves the current build of each channel, so the installed
# version is read from IBKR's version.json for the chosen channel. Set
# IB_GATEWAY_VERSION to make the build fail if IBKR's current build differs.
FROM ubuntu:24.04 AS install

ARG DEBIAN_FRONTEND=noninteractive
ARG IB_GATEWAY_CHANNEL=latest
ARG IB_GATEWAY_VERSION=
ARG IBC_VERSION=3.24.2

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl unzip \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /tmp/install
# ADD of a remote URL is re-checked on every build, so a new IBKR release
# usually invalidates the cache for the install step below. version.json can lag
# the installer, so build with --no-cache to be certain of the newest build.
ADD https://download2.interactivebrokers.com/installers/ibgateway/${IB_GATEWAY_CHANNEL}-standalone/version.json version.json
RUN set -eux; \
    case "$IB_GATEWAY_CHANNEL" in stable|latest) ;; *) echo "IB_GATEWAY_CHANNEL must be stable or latest" >&2; exit 1 ;; esac; \
    case "$(dpkg --print-architecture)" in \
      amd64) IB_ARCH=x64 ;; \
      arm64) IB_ARCH=arm ;; \
      *) echo "Unsupported architecture: $(dpkg --print-architecture)" >&2; exit 1 ;; \
    esac; \
    IB_URL="https://download2.interactivebrokers.com/installers/ibgateway/${IB_GATEWAY_CHANNEL}-standalone/ibgateway-${IB_GATEWAY_CHANNEL}-standalone-linux-${IB_ARCH}.sh"; \
    curl --fail --location --silent --show-error "$IB_URL" -o ibgateway-installer.sh; \
    chmod 755 ibgateway-installer.sh; \
    ./ibgateway-installer.sh -q -dir /tmp/install/ibgateway; \
    test -x /tmp/install/ibgateway/ibgateway; \
    # Read the real build from the installer's response file, e.g. \
    # "# install4j response file for IB Gateway 10.52 (.1c) 20261102 ...". \
    IB_VERSION="$(sed -n '1s/.*for IB Gateway \([0-9][0-9]*\.[0-9][0-9]*\) (\(\.[0-9a-z]*\)).*/\1\2/p' /tmp/install/ibgateway/.install4j/response.varfile)"; \
    [ -n "$IB_VERSION" ] || { echo "Installer is not IB Gateway:" >&2; head -1 /tmp/install/ibgateway/.install4j/response.varfile >&2; exit 1; }; \
    echo "Installed IB Gateway ${IB_VERSION} from the ${IB_GATEWAY_CHANNEL} channel (version.json: $(cat version.json))"; \
    if [ -n "$IB_GATEWAY_VERSION" ] && [ "$IB_GATEWAY_VERSION" != "$IB_VERSION" ]; then \
      echo "IBKR ${IB_GATEWAY_CHANNEL} channel is ${IB_VERSION}, not pinned ${IB_GATEWAY_VERSION}" >&2; exit 1; \
    fi; \
    mkdir -p /opt/ibgateway/ibgateway; \
    mv /tmp/install/ibgateway "/opt/ibgateway/ibgateway/${IB_VERSION}"; \
    sed -i "s#^sys.installationDir=.*#sys.installationDir=/opt/ibgateway/ibgateway/${IB_VERSION}#" \
      "/opt/ibgateway/ibgateway/${IB_VERSION}/.install4j/response.varfile"; \
    printf '%s\n' "$IB_VERSION" > /opt/ibgateway/VERSION; \
    IBC_URL="https://github.com/IbcAlpha/IBC/releases/download/${IBC_VERSION}/IBCLinux-${IBC_VERSION}.zip"; \
    curl --fail --location --silent --show-error "$IBC_URL" -o ibc.zip; \
    mkdir -p /opt/ibc; \
    unzip -q ibc.zip -d /opt/ibc; \
    chmod -R a+x /opt/ibc/*.sh /opt/ibc/scripts/*.sh

FROM ubuntu:24.04

ARG DEBIAN_FRONTEND=noninteractive
ENV HOME=/home/ibgateway \
    DISPLAY=:1 \
    TWS_PATH=/opt/ibgateway \
    IBC_PATH=/opt/ibc

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates gettext-base socat xvfb x11vnc \
      libatk-bridge2.0-0 libatk1.0-0 libatspi2.0-0 libc6 libcairo2 libcups2 \
      libdbus-1-3 libdrm2 libexpat1 libgbm1 libglib2.0-0 libgtk-3-0 \
      libnspr4 libnss3 libpango-1.0-0 libx11-6 libxcb1 libxcomposite1 \
      libxdamage1 libxext6 libxfixes3 libxkbcommon0 libxrandr2 \
      fonts-liberation libasound2t64 libxtst6 xdg-utils \
    && rm -rf /var/lib/apt/lists/* \
    && (userdel --remove ubuntu 2>/dev/null || true) \
    && groupadd --gid 1000 ibgateway \
    && useradd --uid 1000 --gid 1000 --create-home --shell /bin/bash ibgateway \
    && mkdir -p /data/settings /tmp/.X11-unix \
    && chmod 1777 /tmp/.X11-unix

COPY --from=install --chown=1000:1000 /opt/ibgateway /opt/ibgateway
COPY --from=install --chown=1000:1000 /opt/ibc /opt/ibc
COPY --chown=1000:1000 entrypoint.sh /usr/local/bin/ibgateway-entrypoint
COPY --chown=1000:1000 jts.ini /opt/ibgateway/jts.ini.tmpl
RUN chmod 755 /usr/local/bin/ibgateway-entrypoint \
    && chown -R 1000:1000 /data

USER 1000:1000
WORKDIR /home/ibgateway
VOLUME ["/data"]
EXPOSE 4003 4004 5901
ENTRYPOINT ["/usr/local/bin/ibgateway-entrypoint"]

ARG IB_GATEWAY_CHANNEL=latest
LABEL org.opencontainers.image.title="IB Gateway" \
      com.interactivebrokers.ibgateway.channel="${IB_GATEWAY_CHANNEL}" \
      org.opencontainers.image.source="https://github.com/nathan0000/ib-gateway-official"
