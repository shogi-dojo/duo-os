# The Debian ARM64 compiler for native Duo OS phone components.
FROM debian:trixie AS base
RUN apt-get update \
    && apt-get install -y --no-install-recommends build-essential ca-certificates curl libsqlite3-dev xz-utils \
    && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL https://nim-lang.org/download/nim-2.4.2-linux_arm64.tar.xz -o /tmp/nim.tar.xz \
    && echo '58e86d84e679d003ec04320b2411cd10aefd942132f9eaf6c583012b22be3595  /tmp/nim.tar.xz' | sha256sum -c - \
    && tar -xJf /tmp/nim.tar.xz -C /opt \
    && rm /tmp/nim.tar.xz
ENV PATH="/opt/nim-2.4.2/bin:$PATH"

FROM base AS gtk
RUN apt-get update \
    && apt-get install -y --no-install-recommends libadwaita-1-dev pkg-config \
    && rm -rf /var/lib/apt/lists/*

FROM base AS headless
