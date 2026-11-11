#!/usr/bin/env bash
# Move the host's sshd to $SSH_PORT. On the GitLab VM this frees port 22 for the
# GitLab container (Git over SSH). The drop-in /etc/ssh/sshd_config.d/10-training.conf
# is written by cloud-init before this runs.
#
# Works on Debian/Ubuntu (ssh.service) and on the Red Hat family (sshd.service, where SELinux
# must label the new port as ssh_port_t first or sshd cannot bind it, and firewalld may be running).
set -euo pipefail

# shellcheck disable=SC1091
source /etc/training/env

# Refuse to continue with a broken configuration: a bad sshd_config + restart = locked out.
sshd -t

# SELinux (Red Hat family): without this label sshd fails to bind a non-standard port and the
# restart below would lock everybody out.
if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce)" != "Disabled" ]; then
  if ! command -v semanage >/dev/null 2>&1; then
    dnf install -y policycoreutils-python-utils
  fi
  semanage port -a -t ssh_port_t -p tcp "${SSH_PORT}" 2>/dev/null \
    || semanage port -m -t ssh_port_t -p tcp "${SSH_PORT}"
fi

# firewalld, when the image runs it (Hetzner's Cloud Firewall is separate and is set by Terraform).
if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
  firewall-cmd --permanent --add-port="${SSH_PORT}/tcp"
  firewall-cmd --reload
fi

# Debian calls the unit ssh.service, the Red Hat family sshd.service.
if systemctl list-unit-files ssh.service 2>/dev/null | grep -q '^ssh\.service'; then
  unit=ssh.service
else
  unit=sshd.service
fi

# Ubuntu starts sshd through socket activation, where "Port" in sshd_config is ignored.
# Switch to the plain service so the drop-in applies. (Debian and Rocky do not use ssh.socket.)
if systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
  systemctl disable --now ssh.socket
fi
systemctl enable "${unit}" >/dev/null 2>&1 || true
systemctl restart "${unit}"

# Verify before anything else depends on it.
for _ in $(seq 1 15); do
  if ss -ltn "sport = :${SSH_PORT}" | grep -q LISTEN; then
    echo "sshd listens on ${SSH_PORT}"
    if ss -ltn "sport = :22" | grep -q LISTEN; then
      echo "ERROR: something still listens on port 22" >&2
      exit 1
    fi
    exit 0
  fi
  sleep 1
done

echo "ERROR: sshd is not listening on ${SSH_PORT}" >&2
exit 1
