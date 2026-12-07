#!/usr/bin/env bash
# Authorized by the user on 2026-12-07: two user keys and the Zephyr key for node 004.
# SSH access only. Preserve existing keys; do not change SSH, passwords, network or firewall.
set +x
set +v
set -euo pipefail
export LC_ALL=C
umask 077

die() { printf 'ERROR: %s\n' "$1" >&2; exit 1; }
SSH_USER=root
if [[ ${1:-} == --ssh-user && $# == 2 ]]; then
  SSH_USER=$2
elif [[ $# != 0 ]]; then
  die 'Usage: sudo bash m-ui-004-ssh-access.sh [--ssh-user existing_username]'
fi
[[ $EUID == 0 ]] || die 'Run as root or with sudo bash.'
[[ $SSH_USER =~ ^[a-z_][a-z0-9_-]*[$]?$ ]] || die 'Invalid username.'
for cmd in python3 ssh-keygen getent; do
  command -v "$cmd" >/dev/null || die "Missing command: $cmd. Install it and rerun."
done
getent passwd "$SSH_USER" >/dev/null || die 'The specified SSH user does not exist.'
SSHD_BIN=$(command -v sshd || true)
[[ -n $SSHD_BIN ]] || SSHD_BIN=/usr/sbin/sshd
[[ -x $SSHD_BIN ]] || die 'OpenSSH server was not found.'
"$SSHD_BIN" -t || die 'Existing SSH configuration is invalid; authorized keys were not modified.'
SOURCE_ADDR=127.0.0.1
if [[ -n ${SSH_CONNECTION:-} ]]; then
  read -r SOURCE_ADDR _ _ _ <<< "$SSH_CONNECTION"
fi
EFFECTIVE=$("$SSHD_BIN" -T -C "user=$SSH_USER,host=$(hostname),addr=$SOURCE_ADDR")
[[ $(awk '$1=="pubkeyauthentication" {print $2}' <<< "$EFFECTIVE") == yes ]] || die 'Public key authentication is disabled; inspect SSH configuration first.'
ROOT_POLICY=$(awk '$1=="permitrootlogin" {print $2}' <<< "$EFFECTIVE")
if [[ $SSH_USER == root ]]; then
  case "$ROOT_POLICY" in
    yes|prohibit-password|without-password) ;;
    *) die 'Ordinary root public key login is disabled; specify an existing SSH user.' ;;
  esac
fi

# Verify that SSH reads the default authorized_keys before appending keys.
python3 - "$SSH_USER" "$EFFECTIVE" <<'PY'
import datetime, os, pathlib, pwd, shlex, shutil, subprocess, sys, tempfile
user = pwd.getpwnam(sys.argv[1])
home = pathlib.Path(user.pw_dir)
directory = home / '.ssh'
target = directory / 'authorized_keys'
config = dict(line.split(None, 1) for line in sys.argv[2].splitlines() if ' ' in line)
paths = []
for raw in shlex.split(config.get('authorizedkeysfile', '')):
    expanded = raw.replace('%h', str(home)).replace('%u', user.pw_name).replace('%U', str(user.pw_uid))
    p = pathlib.Path(expanded)
    paths.append(p if p.is_absolute() else home / p)
if target not in paths:
    raise SystemExit('ERROR: SSH does not read the default authorized_keys; no changes made.')
if directory.is_symlink() or target.is_symlink():
    raise SystemExit('ERROR: SSH directory or authorized_keys is a symlink; no changes made.')
if not home.is_dir():
    raise SystemExit('ERROR: User home directory does not exist.')
keys = '''ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAKaTPDq09mQC0aXZ/XxwigX18FrAa3AXJVOBqOVqar5 anti_macbook_m4
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG4fxSdD8r7nqSLp+X9CfNi4mXPHJkElO3DCerp/LKJA everest
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIO6U8GcFXPwMsllZr3Wkgg2NX5hOCbxwFtKRQ2NHjOk+ zephyr-m-ui-004-20261207
'''
with tempfile.NamedTemporaryFile(mode='w', prefix='zephyr-public-keys-') as keyfile:
    keyfile.write(keys)
    keyfile.flush()
    subprocess.run(['ssh-keygen', '-lf', keyfile.name], check=True, stdout=subprocess.DEVNULL)
old = target.read_bytes() if target.exists() else b''
seen = set()
for line in old.decode().splitlines():
    if not line.strip() or line.lstrip().startswith('#'):
        continue
    try:
        fields = shlex.split(line)
    except ValueError:
        raise SystemExit('ERROR: Existing authorized_keys format is invalid; no changes made.')
    for i in range(len(fields) - 1):
        if fields[i].startswith(('ssh-', 'ecdsa-', 'sk-')):
            seen.add((fields[i], fields[i + 1]))
added = []
for line in keys.splitlines():
    identity = tuple(line.split()[:2])
    if identity not in seen:
        added.append(line)
        seen.add(identity)
directory.mkdir(mode=0o700, exist_ok=True)
if target.exists():
    backup = target.with_name('authorized_keys.before-zephyr-' + datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%S%fZ'))
    shutil.copy2(target, backup)
    os.chmod(backup, 0o600)
    print('AUTHORIZED_KEYS_BACKUP=' + str(backup))
os.chown(directory, user.pw_uid, user.pw_gid)
os.chmod(directory, 0o700)
with target.open('ab') as output:
    if added:
        output.write((b'\n' if old and not old.endswith(b'\n') else b'') + ('\n'.join(added) + '\n').encode())
os.chown(target, user.pw_uid, user.pw_gid)
os.chmod(target, 0o600)
print('ADDED_KEY_COUNT=' + str(len(added)) + ' (three specified keys must be present)')
PY
"$SSHD_BIN" -t
printf '\n%s\n' '=== SEND BACK THIS VERIFICATION OUTPUT; NO PASSWORDS OR PRIVATE KEYS ==='
printf 'SSH_USER=%s\n' "$SSH_USER"
printf 'SSH_CONFIG_PORTS=%s\n' "$(awk '$1=="port" {print $2}' <<< "$EFFECTIVE" | paste -sd, -)"
printf 'HOSTNAME=%s\n' "$(hostname)"
printf '%s\n' 'SERVER_ED25519_HOST_KEY_FINGERPRINT:'
HOST_KEY_FOUND=0
while IFS= read -r keypath; do
  if [[ -f ${keypath}.pub ]] && [[ $(head -c 11 "${keypath}.pub") == ssh-ed25519 ]]; then
    ssh-keygen -lf "${keypath}.pub"
    HOST_KEY_FOUND=1
  fi
done < <(awk '$1=="hostkey" {print $2}' <<< "$EFFECTIVE")
[[ $HOST_KEY_FOUND == 1 ]] || die 'Keys appended, but ED25519 host fingerprint was not found. Keep this connection open.'
printf '%s\n' 'KEYS_WRITTEN: Zephyr login has NOT been verified. Keep this connection open until a separate key login succeeds.'
printf '%s\n' 'NEXT: Zephyr will verify SSH login, then configure Tailscale, m-ui, self-signed TLS and brute-force protection.'
