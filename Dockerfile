ARG HELPER_IMAGE=registry.gitlab.com/gitlab-org/gitlab-runner/gitlab-runner-helper:x86_64-v19.5.4

# ---- build stage ----
FROM ${HELPER_IMAGE} AS build
ARG PY_VER=3.11.18
USER root
RUN apk add --no-cache build-base wget ca-certificates linux-headers \
      libffi-dev openssl-dev zlib-dev bzip2-dev xz-dev sqlite-dev \
      readline-dev ncurses-dev util-linux-dev gdbm-dev
WORKDIR /tmp
RUN wget -q https://www.python.org/ftp/python/${PY_VER}/Python-${PY_VER}.tar.xz \
 && tar xf Python-${PY_VER}.tar.xz \
 && cd Python-${PY_VER} \
 && ./configure --prefix=/opt/python --enable-optimizations --with-lto --with-ensurepip=install \
 && make -j"$(nproc)" \
 && make install \
 && rm -rf /opt/python/lib/python3.11/test \
 && find /opt/python -name '__pycache__' -prune -exec rm -rf {} +

# ---- runtime stage ----
FROM ${HELPER_IMAGE}
USER root
RUN apk add --no-cache ca-certificates libffi openssl zlib bzip2 xz-libs \
      sqlite-libs readline ncurses-libs libuuid gdbm
COPY --from=build /opt/python /opt/python
RUN ln -s python3 /opt/python/bin/python \
 && ln -s pip3 /opt/python/bin/pip
ENV PATH=/opt/python/bin:$PATH
RUN python --version && pip --version
