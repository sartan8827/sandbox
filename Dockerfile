FROM registry.gitlab.com/gitlab-org/gitlab-runner/gitlab-runner-helper:x86_64-v19.5.4
USER root
COPY --from=ghcr.io/astral-sh/uv:latest /uv /usr/local/bin/uv
ENV UV_PYTHON_INSTALL_DIR=/opt/python
RUN uv python install 3.11.18 \
 && ln -s "$(uv python find 3.11.18)" /usr/local/bin/python3 \
 && ln -s python3 /usr/local/bin/python \
 && python --version
