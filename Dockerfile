# Build the standalone Luan image from the LuaFan v2 release image.
# Web application runtime files are bundled in this repository.
FROM luafan/luafan2-ubuntu:latest AS native-builder
ARG TARGETARCH
RUN apt-get update \
    && apt-get install -y --no-install-recommends gcc wget tar lua5.3-dev libssl-dev libevent-dev \
    && rm -rf /var/lib/apt/lists/*
COPY native/luafan2/ /usr/local/include/luafan2/
COPY curl-impersonate/ /tmp/curl-impersonate/
RUN sh /tmp/curl-impersonate/build.sh "${TARGETARCH:-arm64}" /native-out

FROM luafan/luafan2-ubuntu:latest AS file-scan-builder
RUN apt-get update \
    && apt-get install -y --no-install-recommends gcc lua5.3-dev \
    && rm -rf /var/lib/apt/lists/*
COPY native/ /tmp/file-scan/
RUN sh /tmp/file-scan/build.sh /file-scan-out

FROM luafan/luafan2-ubuntu:latest

ENV DEBIAN_FRONTEND=noninteractive \
    MARIA_DATABASE_NAME=luan \
    SERVICE_PORT=8080 \
    WEBROOT=/root/web

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
       bash ca-certificates git gcc luarocks lua5.3 liblua5.3-dev libssl-dev zlib1g-dev \
       && LUA_INCDIR=/usr/include/lua5.3 luarocks --lua-version=5.3 install --tree=/usr/local luafilesystem \
       && LUA_INCDIR=/usr/include/lua5.3 luarocks --lua-version=5.3 install --tree=/usr/local md5 \
       && LUA_INCDIR=/usr/include/lua5.3 luarocks --lua-version=5.3 install --tree=/usr/local lua-zlib \
       && LUA_INCDIR=/usr/include/lua5.3 luarocks --lua-version=5.3 install --tree=/usr/local openssl \
       && LUA_INCDIR=/usr/include/lua5.3 luarocks --lua-version=5.3 install --tree=/usr/local lbase64 \
       && LUA_INCDIR=/usr/include/lua5.3 luarocks --lua-version=5.3 install --tree=/usr/local lua-iconv \
       && LUA_INCDIR=/usr/include/lua5.3 luarocks --lua-version=5.3 install --tree=/usr/local lpeg \
       && LUA_INCDIR=/usr/include/lua5.3 luarocks --lua-version=5.3 install --tree=/usr/local lua-protobuf \
       && (apt-get install -y --no-install-recommends gh || true) \
       && apt-get purge -y --auto-remove gcc liblua5.3-dev libssl-dev zlib1g-dev luarocks \
       && rm -rf /usr/local/include /var/lib/apt/lists/* /root/.cache /tmp/*

COPY --from=native-builder /native-out/ /usr/local/
COPY --from=file-scan-builder /file-scan-out/lib/lua/5.3/file_scan.so /usr/local/lib/lua/5.3/


COPY *.lua /root/
COPY tests/*.lua /root/unit/
COPY providers /root/providers
COPY handle /root/handle
COPY database /root/database
COPY service /root/service
COPY web /root/web
COPY scripts /root/scripts
RUN bash /root/scripts/hash_assets.sh /root/web

WORKDIR /root/
VOLUME ["/root/workspaces"]
ENTRYPOINT ["fan", "core.lua"]
