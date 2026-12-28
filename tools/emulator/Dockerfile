FROM debian:trixie-slim

ARG KOREADER_VERSION=2026.07.1
ARG TARGETARCH

RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl xz-utils novnc websockify tigervnc-standalone-server \
        libx11-6 libxcursor1 libxext6 libxfixes3 libxi6 libxkbcommon0 libxrandr2 libxss1 \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -m 1777 /tmp/.X11-unix

# Update the checksums together with the version, they are listed on the KOReader release page
RUN case "$TARGETARCH" in \
        arm64) arch=arm64; sum=68b399a99a88bf3f036f5e8b67d043215a28e11d375cf0823900aef7b1523a0b ;; \
        amd64) arch=x86_64; sum=299aadb28147a25e9432ced1214ea444a4184393b5ae97cf42402c8a61b1a1b0 ;; \
        *) echo "Unsupported architecture: $TARGETARCH" >&2; exit 1 ;; \
    esac \
    && curl -fsSL -o /tmp/koreader.tar.xz "https://github.com/koreader/koreader/releases/download/v$KOREADER_VERSION/koreader-linux-$arch-v$KOREADER_VERSION.tar.xz" \
    && echo "$sum  /tmp/koreader.tar.xz" | sha256sum -c \
    && mkdir /opt/koreader \
    && tar -xJf /tmp/koreader.tar.xz -C /opt/koreader --strip-components=2 lib/koreader \
    && rm /tmp/koreader.tar.xz

COPY start.sh /start.sh

# Screen of a 6-inch Kindle, KOReader keeps everything it writes in KO_HOME
ENV DISPLAY=:0 HOME=/data KO_HOME=/data \
    EMULATE_READER_W=1072 EMULATE_READER_H=1448 EMULATE_READER_DPI=300

CMD ["sh", "/start.sh"]
