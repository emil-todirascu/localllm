#!/bin/bash
# box-sshd.sh: what a served box (codex-box --serve) runs instead of its agent.
# The launch hands it over in BOX_SSHD_SH (gzip'd, base64, as box-dind.sh) and
# it runs behind box-entry, so the volumes, hooks and relays are up as for a
# normal launch.
#
# sshd listens on the box's own 127.0.0.1 only. A socat on :22 relays to it,
# and accepts nothing but the host: BOX_SSHD_FROM, or by default the box's
# gateway, which is the host's own address on the box's network. A machine on
# the LAN that routes to the VM through the Mac comes from its own address, so
# it can't get as far as sshd. BOX_SSHD_FROM=any skips that (podman, where the
# port is published on the host's loopback instead).
#
# The host makes and keeps the host key, in the box home (BOX_SSHD_HOST_KEY),
# so reconnecting never meets a new one; BOX_SSHD_AUTHORIZED_KEY is the one
# public key that may log in, as root (the box's only user).
#
#   box-sshd                serve
#   box-sshd --print-env    print the environment file it would hand shells
#   box-sshd --print-from   print the address it would accept connections from
set -euo pipefail

key=${BOX_SSHD_HOST_KEY:-/root/.box-sshd/ssh_host_ed25519_key}
dir=/etc/ssh/box

# The environment the agent gets in a normal launch (PATH with mise's shims,
# CODEX_HOME, the box's --env values, the proxy's, pass-through keys), as
# shell code. Not the box's own plumbing, nor what each shell sets for itself.
# BOX_SERVE_ENV marks a shell that has it, so a shell started from one doesn't
# read it again over what its parent changed.
print_env() {
  /usr/bin/python3 -I - <<'EOF'
import os, re, shlex
skip = {"HOME", "PWD", "OLDPWD", "SHLVL", "_", "HOSTNAME", "TERM", "COLORTERM",
        "BOX_DIND_SH", "BOX_SSHD_SH", "BOX_SSHD_AUTHORIZED_KEY", "BOX_SSHD_FROM",
        "BOX_SSHD_HOST_KEY", "BOX_SSHD_ROUTE", "BOX_SERVE_ENV", "BOX_SERVE_DIR",
        "BOX_SERVE_CDONE"}
for k, v in sorted(os.environ.items()):
    if k not in skip and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", k):
        print(f"export {k}={shlex.quote(v)}")
print(f"export BOX_SERVE_DIR={shlex.quote(os.getcwd())} BOX_SERVE_ENV=1")
EOF
}

# BOX_SSHD_FROM, or the default route's gateway (the kernel's little-endian hex)
print_from() {
  local gw
  if [[ -n ${BOX_SSHD_FROM-} ]]; then
    printf '%s\n' "$BOX_SSHD_FROM"
    return
  fi
  gw=$(awk '$2 == "00000000" { print $3; exit }' "${BOX_SSHD_ROUTE:-/proc/net/route}")
  [[ ${#gw} -eq 8 ]] || { echo "box-sshd: no default gateway to accept the host from" >&2; return 1; }
  printf '%d.%d.%d.%d\n' "0x${gw:6:2}" "0x${gw:4:2}" "0x${gw:2:2}" "0x${gw:0:2}"
}

case ${1-} in
--print-env) print_env; exit ;;
--print-from) print_from; exit ;;
esac

[[ -r $key ]] || { echo "box-sshd: no host key at $key" >&2; exit 1; }
[[ -n ${BOX_SSHD_AUTHORIZED_KEY-} ]] || { echo "box-sshd: no BOX_SSHD_AUTHORIZED_KEY" >&2; exit 1; }
from=$(print_from)

# SSH sessions start with sshd's bare environment. Login shells (what the
# Codex app runs) read it back through /etc/profile.d; bash running a plain
# `ssh host cmd` reads /etc/bash.bashrc. /tmp is RAM, so the keys never reach
# a disk.
umask 077
print_env >/tmp/box-env
umask 022
# shellcheck disable=SC2016 # expanded by the shells that read it
load='[ -n "$BOX_SERVE_ENV" ] || { [ -r /tmp/box-env ] && . /tmp/box-env; }'
# The first login shell of a session starts in the project, as a normal launch
# does, unless it was sent elsewhere; the shells it starts (Codex runs each
# command in `bash -lc`) stay where they're put, /root included.
# shellcheck disable=SC2016
printf '%s\n' \
  '# agent-box: the environment the served box started with (see box-sshd)' \
  "$load" \
  '[ -n "$BOX_SERVE_CDONE" ] || { export BOX_SERVE_CDONE=1; [ "$PWD" != "$HOME" ] || cd "$BOX_SERVE_DIR" 2>/dev/null || :; }' \
  >/etc/profile.d/box-env.sh
# first, before the file's own early return for non-interactive shells
printf '%s  # agent-box: see box-sshd\n%s\n' "$load" "$(cat /etc/bash.bashrc)" >/etc/bash.bashrc.box
mv /etc/bash.bashrc.box /etc/bash.bashrc

mkdir -p "$dir" /run/sshd
chmod 700 "$dir"
chmod 755 /run/sshd
printf '%s\n' "$BOX_SSHD_AUTHORIZED_KEY" >"$dir/authorized_keys"
chmod 600 "$dir/authorized_keys"
# Remote forwards only: the Codex app asks for one (-R) so the remote Codex can
# reach the app's own tools on the Mac. Nothing may forward into the box's
# networks (-L), and no agent, X11 or tunnel. Every client reaches sshd from
# 127.0.0.1 (through the socat), so per-source penalties would shut out all of
# them at once: none for that address.
printf '%s\n' \
  "ListenAddress 127.0.0.1:2222" \
  "HostKey $key" \
  "PermitRootLogin prohibit-password" \
  "AllowUsers root" \
  "AuthenticationMethods publickey" \
  "PubkeyAuthentication yes" \
  "PasswordAuthentication no" \
  "KbdInteractiveAuthentication no" \
  "PermitEmptyPasswords no" \
  "UsePAM no" \
  "AuthorizedKeysFile $dir/authorized_keys" \
  "AllowAgentForwarding no" \
  "AllowTcpForwarding remote" \
  "AllowStreamLocalForwarding remote" \
  "GatewayPorts no" \
  "PermitTunnel no" \
  "X11Forwarding no" \
  "PermitUserEnvironment no" \
  "PerSourcePenaltyExemptList 127.0.0.1/32" \
  "PrintMotd no" \
  "PrintLastLog no" \
  "Subsystem sftp internal-sftp" \
  >"$dir/sshd_config"
/usr/sbin/sshd -t -f "$dir/sshd_config"

range=
[[ $from == any ]] || range=",range=$from/32"
socat "TCP-LISTEN:22,reuseaddr,fork$range" TCP:127.0.0.1:2222 2>>/tmp/box-sshd-socat.log &
echo "box-sshd: sshd for root, from ${from}" >&2
exec /usr/sbin/sshd -D -e -f "$dir/sshd_config"
