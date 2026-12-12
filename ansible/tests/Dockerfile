# Tools image for linting and syntax-checking the playbook. No host install of
# Ansible is needed. Build context is the ansible/ directory:
#   docker build -f tests/Dockerfile \
#     --build-arg BASE_IMAGE=... --build-arg ANSIBLE_CORE_VERSION=... \
#     --build-arg ANSIBLE_LINT_VERSION=... -t ansible-test-tools .
ARG BASE_IMAGE=python:3.12-slim-bookworm
FROM ${BASE_IMAGE}

ARG ANSIBLE_CORE_VERSION
ARG ANSIBLE_LINT_VERSION

# git: ansible-lint uses it to find the project root.
RUN apt-get update \
 && apt-get install -y --no-install-recommends git \
 && rm -rf /var/lib/apt/lists/* \
 && pip install --no-cache-dir \
      "ansible-core==${ANSIBLE_CORE_VERSION}" \
      "ansible-lint==${ANSIBLE_LINT_VERSION}"

# Pinned collections, installed system-wide so lint works offline.
COPY requirements.yml /tmp/requirements.yml
RUN ansible-galaxy collection install -r /tmp/requirements.yml \
      -p /usr/share/ansible/collections \
 && rm /tmp/requirements.yml

# Not root inside the container: the checks only need to read the project.
RUN useradd --create-home tester
USER tester
