#!/usr/bin/env bash
# First-boot provisioning of the deploy host (Rocky Linux).
# Progress: tail -f /var/log/training-provision.log
#
# Deliberately minimal: the accounts and Python come from cloud-init, and everything that makes this a
# deploy server is installed by the Ansible project (see cloud-init/deploy.yaml.tftpl).
set -euo pipefail

exec > >(tee -a /var/log/training-provision.log) 2>&1
log() { echo "[provision $(date -u +%H:%M:%S)] $*"; }

# shellcheck disable=SC1091
source /etc/training/env

log "SELinux: $(getenforce 2>/dev/null || echo unknown)"

log "moving host sshd to port ${SSH_PORT}"
/usr/local/sbin/training-move-sshd

log "done, waiting for the Ansible pipeline"
