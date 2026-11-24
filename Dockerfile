# syntax=docker/dockerfile:1
#
# IaC ツールボックス (Ubuntu 24.04 ベース)
# すべて各ベンダーの公式配布手段でインストール (amd64 / arm64 対応)

FROM ubuntu:24.04

ARG DEBIAN_FRONTEND=noninteractive

RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
      ca-certificates curl gnupg lsb-release unzip \
      git jq openssh-client sshpass pipx; \
    install -d -m 0755 /etc/apt/keyrings; \
    # HashiCorp (terraform / packer)
    curl -fsSL https://apt.releases.hashicorp.com/gpg | gpg --dearmor -o /etc/apt/keyrings/hashicorp.gpg; \
    echo "deb [signed-by=/etc/apt/keyrings/hashicorp.gpg] https://apt.releases.hashicorp.com $(lsb_release -cs) main" \
      > /etc/apt/sources.list.d/hashicorp.list; \
    # Microsoft (azure-cli)
    curl -fsSL https://packages.microsoft.com/keys/microsoft.asc | gpg --dearmor -o /etc/apt/keyrings/microsoft.gpg; \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/microsoft.gpg] https://packages.microsoft.com/repos/azure-cli/ $(lsb_release -cs) main" \
      > /etc/apt/sources.list.d/azure-cli.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends terraform packer azure-cli; \
    # AWS CLI v2 (公式インストーラ)
    curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-$(uname -m).zip" -o /tmp/awscli.zip; \
    unzip -q /tmp/awscli.zip -d /tmp; \
    /tmp/aws/install; \
    rm -rf /tmp/aws /tmp/awscli.zip /var/lib/apt/lists/*

# Ansible (pipx で隔離インストール。apt 版は古いため)
ENV PIPX_HOME=/opt/pipx PIPX_BIN_DIR=/usr/local/bin
RUN pipx install --include-deps ansible

RUN terraform version && packer version && ansible --version && az version && aws --version

WORKDIR /work
CMD ["/bin/bash"]
