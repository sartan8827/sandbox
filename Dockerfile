# syntax=docker/dockerfile:1
ARG HELPER_IMAGE=registry.gitlab.com/gitlab-org/gitlab-runner/gitlab-runner-helper:x86_64-v19.5.4
ARG PY_VER=3.11.18
ARG ALPINE_VER=3.24

FROM python:${PY_VER}-alpine${ALPINE_VER} AS python

FROM ${HELPER_IMAGE}
USER root

COPY --from=python /etc/alpine-release /tmp/python-alpine-release
RUN helper_ver="$(cut -d. -f1,2 /etc/alpine-release)" \
 && python_ver="$(cut -d. -f1,2 /tmp/python-alpine-release)" \
 && echo "helper: Alpine ${helper_ver} / python image: Alpine ${python_ver}" \
 && if [ "${helper_ver}" != "${python_ver}" ]; then \
      echo "ERROR: Alpine version mismatch. Set --build-arg ALPINE_VER=${helper_ver}" >&2; \
      exit 1; \
    fi \
 && rm -f /tmp/python-alpine-release

COPY --from=python /usr/local /usr/local
ENV LANG=C.UTF-8

RUN apk add --no-cache --virtual .scan-deps pax-utils \
 && runDeps="$( \
      scanelf --needed --nobanner --format '%n#p' --recursive /usr/local \
        | tr ',' '\n' \
        | sort -u \
        | awk 'system("[ -e /usr/local/lib/" $1 " ]") == 0 { next } { print "so:" $1 }' \
    )" \
 && echo "runtime deps: ${runDeps}" \
 && apk add --no-cache ${runDeps} ca-certificates \
 && apk del --no-network .scan-deps

RUN python --version \
 && pip --version \
 && python -c "import ssl, sqlite3, ctypes, zlib, bz2, lzma, uuid; print(ssl.OPENSSL_VERSION)"
