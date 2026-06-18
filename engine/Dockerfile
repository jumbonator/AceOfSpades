# syntax=docker/dockerfile:1
# Minimal AceStream engine image for AceOpener.
#
# The engine is a closed-source x86_64 Linux binary (Python 3.8) — there is no
# arm64 build upstream — so this image is ALWAYS linux/amd64 and runs on Apple
# Silicon via Rosetta (`container run --arch amd64 ...`). Based on blaise-io/acelink
# but stripped to engine-only: no player.html override, apt caches cleaned.
FROM --platform=linux/amd64 ubuntu:focal

ENV LC_ALL="C.UTF-8" \
    LANG="C.UTF-8" \
    DOWNLOAD_URL="https://download.acestream.media/linux/acestream_3.2.3_ubuntu_18.04_x86_64_py3.8.tar.gz" \
    CHECKSUM="bf45376f1f28aaff7d9849ff991bf34a6b9a65542460a2344a8826126c33727d"

RUN set -ex; \
    apt-get update; \
    apt-get install -yq --no-install-recommends \
        ca-certificates python3.8 libpython3.8 python3-pip wget; \
    mkdir -p /opt/acestream; \
    wget --no-verbose --output-document /opt/acestream/acestream.tgz "$DOWNLOAD_URL"; \
    echo "$CHECKSUM  /opt/acestream/acestream.tgz" | sha256sum --check; \
    tar --extract --gzip --directory /opt/acestream --file /opt/acestream/acestream.tgz; \
    rm /opt/acestream/acestream.tgz; \
    python3 -m pip install --no-cache-dir -r /opt/acestream/requirements.txt; \
    /opt/acestream/start-engine --version; \
    apt-get clean; \
    rm -rf /var/lib/apt/lists/*

COPY acestream.conf /opt/acestream/acestream.conf

EXPOSE 6878
ENTRYPOINT ["/opt/acestream/start-engine", "@/opt/acestream/acestream.conf"]
HEALTHCHECK CMD wget -q -t1 -O- 'http://127.0.0.1:6878/webui/api/service?method=get_version' | grep '"error": null'
