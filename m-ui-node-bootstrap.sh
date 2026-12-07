#!/usr/bin/env bash
# Ubuntu node initialization: SSH keys only, Tailscale, fail2ban, m-ui and TLS.
# No passwords, private keys or Tailscale credentials are embedded in this file.
set +x
set +v
set -euo pipefail
export LC_ALL=C
umask 077
APPLY=0
CONFIRM=0
NONINTERACTIVE=0
PASSWORD_STDIN=0
NODE_NAME=m-ui-node-us-004
SSH_USER=root
KEY_FILE=
TS_AUTH_FILE=
STATE=/var/lib/zephyr-bootstrap
MUI_VERSION=v0.8.3
INSTALL_SHA=104197bb9a80cb3347f3cacca983da9a3c71270024f6ec2b619edb46eb7f911d
INSTALL_URL=https://raw.githubusercontent.com/Maoyangui/m-ui/v0.8.3/deploy/install.sh
die() { printf 'ERROR: %s\n' "$1" >&2; exit 1; }
value() { [[ $# -ge 2 && -n $2 ]] || die "Missing value for $1"; }
usage() {
cat <<'EOF'
Usage: sudo bash m-ui-node-bootstrap.sh --apply [options]
  --name NAME                 Tailscale hostname (default m-ui-node-us-004)
  --ssh-user USER             Existing SSH account (default root)
  --keys-file FILE            Public keys; required for nodes other than 004
  --tailscale-auth-file FILE  Optional secure auth-key file; never printed
  --password-stdin           Read the m-ui password from standard input
  --non-interactive          Report pending login instead of prompting
  --confirm-key-login        Run from a NEW key-only SSH login to commit SSH changes
  --help                     Show this help
Without --apply: inspect arguments only, without downloads or system changes.
Interactive mode reads the password from /dev/tty with echo disabled.
Tailscale uses a device authorization link when no auth-key file is supplied.
SSH changes have a 10-minute rollback until a NEW key login confirms access.
Keep your original terminal open. Existing installations are never upgraded.
Exit 20 means a real authorization or verification step is still pending.
EOF
}
while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply) APPLY=1; shift;;
    --confirm-key-login) CONFIRM=1; shift;;
    --non-interactive) NONINTERACTIVE=1; shift;;
    --password-stdin) PASSWORD_STDIN=1; shift;;
    --name) value "$@"; NODE_NAME=$2; shift 2;;
    --ssh-user) value "$@"; SSH_USER=$2; shift 2;;
    --keys-file) value "$@"; KEY_FILE=$2; shift 2;;
    --tailscale-auth-file) value "$@"; TS_AUTH_FILE=$2; shift 2;;
    --help|-h) usage; exit 0;;
    *) die "Unknown option: $1";;
  esac
done
[[ $NODE_NAME =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die 'Invalid node name.'
[[ $SSH_USER =~ ^[a-z_][a-z0-9_-]*[$]?$ ]] || die 'Invalid SSH account.'
[[ -z $KEY_FILE || -r $KEY_FILE ]] || die 'Public-key file is not readable.'
[[ -z $TS_AUTH_FILE || -r $TS_AUTH_FILE ]] || die 'Tailscale auth-key file is not readable.'
[[ $CONFIRM == 1 || $NODE_NAME == m-ui-node-us-004 || -n $KEY_FILE ]] || die 'Other nodes require an explicit --keys-file.'
if [[ $APPLY == 0 && $CONFIRM == 0 ]]; then
  printf 'CHECK_ONLY: name=%s user=%s version=%s\n' "$NODE_NAME" "$SSH_USER" "$MUI_VERSION"
  printf '%s\n' 'PLAN: public keys, Tailscale login, fail2ban, m-ui self-signed TLS, key-only SSH and rollback.'
  exit 0
fi
[[ $EUID == 0 ]] || die 'Run with root or sudo.'
[[ ! -L $STATE ]] || die 'State directory must not be a symlink.'
install -d -m 0700 "$STATE"
SSHD_BIN=$(command -v sshd || true)
[[ -n $SSHD_BIN ]] || SSHD_BIN=/usr/sbin/sshd
[[ -x $SSHD_BIN ]] || die 'OpenSSH server not installed.'
"$SSHD_BIN" -t
SSH_SERVICE=
for unit in ssh.service sshd.service; do
  if systemctl is-active --quiet "$unit"; then SSH_SERVICE=$unit; break; fi
done
[[ -n $SSH_SERVICE ]] || die 'No active OpenSSH systemd service.'
if [[ $CONFIRM == 1 ]]; then
  [[ -n ${SSH_CONNECTION:-} ]] || die 'Confirm from a NEW key-authenticated SSH connection.'
  read -r SOURCE_ADDR _ _ _ <<< "$SSH_CONNECTION"
  EFFECTIVE=$("$SSHD_BIN" -T -C "user=$SSH_USER,host=$(hostname),addr=$SOURCE_ADDR")
  for option in passwordauthentication kbdinteractiveauthentication; do
    [[ $(awk -v k="$option" '$1==k {print $2}' <<< "$EFFECTIVE") == no ]] || die 'SSH password authentication is still enabled.'
  done
  [[ $(awk '$1=="authenticationmethods" {print $2}' <<< "$EFFECTIVE") == publickey ]] || die 'SSH is not key-only.'
  systemctl stop zephyr-ssh-rollback.timer
  date -u +%FT%TZ > "$STATE/key-only-verified"
  printf '%s\n' 'KEY_ONLY_LOGIN_CONFIRMED: rollback timer stopped.'
  exit 0
fi
. /etc/os-release
[[ $ID == ubuntu && ( $VERSION_ID == 22.04 || $VERSION_ID == 24.04 ) ]] || die 'Supported: Ubuntu 22.04 or 24.04.'
[[ $(ps -p 1 -o comm=) == systemd ]] || die 'systemd is required.'
case $(uname -m) in x86_64|aarch64) ;; *) die 'Unsupported CPU architecture.';; esac
getent passwd "$SSH_USER" >/dev/null || die 'SSH account does not exist.'
SERVICE_COMMAND=$(systemctl show "$SSH_SERVICE" --property=ExecStart --value)
[[ ! $SERVICE_COMMAND =~ [[:space:]]-(f|o)[[:space:]] ]] || die 'Custom sshd -f/-o service options require review.'
if [[ -e /etc/m-ui/m-ui.db || -e /usr/local/bin/m-ui ]]; then
  [[ -f $STATE/m-ui-installed ]] || die 'Unmanaged existing m-ui found; refusing to overwrite or upgrade.'
fi
TMPDIR_BOOT=$(mktemp -d)
cleanup() { unset MUI_ADMIN_PASS; rm -rf -- "$TMPDIR_BOOT"; }
trap cleanup EXIT
if [[ ! -f $STATE/m-ui-installed ]]; then
  if [[ $PASSWORD_STDIN == 1 ]]; then
    MUI_ADMIN_PASS=$(cat)
  elif [[ $NONINTERACTIVE == 0 && -r /dev/tty ]]; then
    IFS= read -r -s -p 'm-ui admin password (hidden): ' MUI_ADMIN_PASS </dev/tty
    printf '\n' >/dev/tty
  else
    die 'Supply the password through --password-stdin or an interactive terminal.'
  fi
  [[ ${#MUI_ADMIN_PASS} -ge 6 && $MUI_ADMIN_PASS != admin && $MUI_ADMIN_PASS != *$'\n'* && $MUI_ADMIN_PASS != *$'\r'* ]] || die 'Invalid m-ui password.'
  export -n MUI_ADMIN_PASS
fi
if [[ -n $KEY_FILE ]]; then
  cp -- "$KEY_FILE" "$TMPDIR_BOOT/keys.pub"
else
  cat > "$TMPDIR_BOOT/keys.pub" <<'DEFAULT_KEYS'
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAKaTPDq09mQC0aXZ/XxwigX18FrAa3AXJVOBqOVqar5 anti_macbook_m4
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG4fxSdD8r7nqSLp+X9CfNi4mXPHJkElO3DCerp/LKJA everest
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIO6U8GcFXPwMsllZr3Wkgg2NX5hOCbxwFtKRQ2NHjOk+ zephyr-m-ui-004-20261207
DEFAULT_KEYS
fi
python3 - "$SSH_USER" "$TMPDIR_BOOT/keys.pub" <<'KEYS_PY'
import base64, datetime, os, pathlib, pwd, shlex, shutil, struct, sys
user = pwd.getpwnam(sys.argv[1])
home = pathlib.Path(user.pw_dir)
directory, target = home / '.ssh', home / '.ssh/authorized_keys'
if any(p.is_symlink() for p in (home, directory, target)):
    raise SystemExit('ERROR: Unsafe symlink in SSH key path.')
if not home.is_dir():
    raise SystemExit('ERROR: SSH home directory does not exist.')
keys = []
for line in pathlib.Path(sys.argv[2]).read_text().splitlines():
    if not line.strip() or line.lstrip().startswith('#'): continue
    fields = line.split()
    if len(fields) < 2 or fields[0] != 'ssh-ed25519':
        raise SystemExit('ERROR: Expected plain ED25519 public keys.')
    raw = base64.b64decode(fields[1], validate=True)
    if len(raw) != 51 or not raw.startswith(struct.pack('>I',11) + b'ssh-ed25519' + struct.pack('>I',32)):
        raise SystemExit('ERROR: Invalid ED25519 key.')
    keys.append(line)
if not keys: raise SystemExit('ERROR: No public keys supplied.')
old = target.read_bytes() if target.exists() else b''
seen = {tuple(line.split()[:2]) for line in old.decode().splitlines() if line.startswith('ssh-ed25519 ')}
added = []
for line in keys:
    material = tuple(line.split()[:2])
    if material not in seen: added.append(line); seen.add(material)
directory.mkdir(mode=0o700, exist_ok=True)
if target.exists():
    backup = target.with_name('authorized_keys.before-bootstrap-' + datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%S%fZ'))
    shutil.copy2(target, backup)
    os.chmod(backup, 0o600)
with target.open('ab') as output:
    if added:
        output.write((b'\n' if old and not old.endswith(b'\n') else b'') + ('\n'.join(added)+'\n').encode())
for path, mode in ((directory,0o700),(target,0o600)):
    os.chown(path, user.pw_uid, user.pw_gid); os.chmod(path,mode)
print('PUBLIC_KEYS_READY=' + str(len(keys)))
KEYS_PY
# Preserve the initial network rules before either installer adds its rules.
if [[ ! -d $STATE/network-before ]]; then
  install -d -m 0700 "$STATE/network-before"
  command -v iptables-save >/dev/null && iptables-save > "$STATE/network-before/iptables.rules" || true
  command -v ip6tables-save >/dev/null && ip6tables-save > "$STATE/network-before/ip6tables.rules" || true
  command -v nft >/dev/null && nft list ruleset > "$STATE/network-before/nft.rules" || true
fi
printf '%s\n' 'STAGE=packages' 
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=l
apt-get -o DPkg::Lock::Timeout=60 update -qq
apt-get -o DPkg::Lock::Timeout=60 install -y -qq ca-certificates curl openssl fail2ban python3-systemd
if ! command -v tailscale >/dev/null; then
  curl --proto '=https' --tlsv1.2 -fsSL --connect-timeout 10 --max-time 60 "https://pkgs.tailscale.com/stable/ubuntu/${VERSION_CODENAME}.noarmor.gpg" -o "$TMPDIR_BOOT/tailscale.gpg"
  install -m 0644 "$TMPDIR_BOOT/tailscale.gpg" /usr/share/keyrings/tailscale-archive-keyring.gpg
  printf 'deb [signed-by=/usr/share/keyrings/tailscale-archive-keyring.gpg] https://pkgs.tailscale.com/stable/ubuntu %s main\n' "$VERSION_CODENAME" > /etc/apt/sources.list.d/tailscale.list
  chmod 0644 /etc/apt/sources.list.d/tailscale.list
  apt-get -o DPkg::Lock::Timeout=60 update -qq
  apt-get -o DPkg::Lock::Timeout=60 install -y -qq tailscale
fi
systemctl enable --now tailscaled
printf '%s\n' 'STAGE=m-ui'
if [[ ! -f $STATE/m-ui-installed ]]; then
  curl --proto '=https' --tlsv1.2 -fsSL --connect-timeout 10 --max-time 60 "$INSTALL_URL" -o "$TMPDIR_BOOT/install.sh"
  printf '%s  %s\n' "$INSTALL_SHA" "$TMPDIR_BOOT/install.sh" | sha256sum -c - >/dev/null || die 'Pinned installer SHA256 mismatch.'
  # Upstream verifies signed release checksums. Suppress credential-bearing output.
  if ! M_UI_REPO=Maoyangui/m-ui MUI_ADMIN_USER=admin MUI_ADMIN_PASS="$MUI_ADMIN_PASS" timeout 600 bash "$TMPDIR_BOOT/install.sh" "$MUI_VERSION" --yes --self-signed --keep-firewall >/dev/null 2>&1; then
    die 'm-ui installation failed; credentials were not logged. Inspect service before resuming.'
  fi
  date -u +%FT%TZ > "$STATE/m-ui-installed"
fi
unset MUI_ADMIN_PASS
if [[ ! -f $STATE/node-mode-configured ]]; then
  /usr/local/bin/m-ui backup -db /etc/m-ui/m-ui.db -out "$STATE/pre-node-mode.zip" >/dev/null 2>&1 || die 'Pre-node-mode backup failed.'
  /usr/local/bin/m-ui set -db /etc/m-ui/m-ui.db nodeMode=true >/dev/null 2>&1 || die 'Could not configure node mode.'
  systemctl restart m-ui
  date -u +%FT%TZ > "$STATE/node-mode-configured"
fi
systemctl is-active --quiet m-ui || die 'm-ui is not active.'
printf '%s\n' 'STAGE=brute-force-protection'
SSH_PORTS=$("$SSHD_BIN" -T | awk '$1=="port" {print $2}' | paste -sd, -)
[[ $SSH_PORTS =~ ^[0-9]+(,[0-9]+)*$ ]] || die 'Invalid SSH port list.'
JAIL=/etc/fail2ban/jail.d/zephyr-sshd.local
[[ ! -e $JAIL ]] || cp -p "$JAIL" "$STATE/jail-$(date -u +%Y%m%dT%H%M%SZ).backup"
printf '[sshd]\nenabled = true\nbackend = systemd\nport = %s\nfindtime = 600\nmaxretry = 5\nbantime = 3600\n' "$SSH_PORTS" > "$JAIL"
fail2ban-client -t >/dev/null 2>&1 || die 'fail2ban configuration test failed.'
systemctl enable --now fail2ban
fail2ban-client reload >/dev/null
fail2ban-client status sshd >/dev/null || die 'sshd jail is not active.'
printf '%s\n' 'STAGE=key-only-ssh'
SOURCE_ADDR=127.0.0.1
if [[ -n ${SSH_CONNECTION:-} ]]; then read -r SOURCE_ADDR _ _ _ <<< "$SSH_CONNECTION"; fi
python3 - "$SSH_USER" "$SSHD_BIN" "$SSH_SERVICE" "$SOURCE_ADDR" "$STATE" <<'HARDEN_PY'
import datetime, glob, os, pathlib, shlex, shutil, subprocess, sys, tempfile
BEGIN = '# BEGIN ZEPHYR KEY ONLY'
END = '# END ZEPHYR KEY ONLY'

def run(args):
    return subprocess.check_output(args, text=True)

def effective(sshd, main, user, addr):
    text = run([sshd, '-T', '-f', str(main), '-C',
                'user=' + user + ',host=' + os.uname().nodename + ',addr=' + addr])
    return dict(line.split(None, 1) for line in text.splitlines() if ' ' in line)

def atomic(path, data):
    info = path.stat()
    fd, name = tempfile.mkstemp(prefix='.zephyr-', dir=str(path.parent))
    try:
        with os.fdopen(fd, 'wb') as out:
            out.write(data)
            out.flush()
            os.fsync(out.fileno())
            os.fchown(out.fileno(), info.st_uid, info.st_gid)
            os.fchmod(out.fileno(), info.st_mode & 0o777)
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)

def config_tree(main):
    # OpenSSH visits Include globs in lexical order, relative to /etc/ssh.
    files, visiting, first_match = {}, set(), None
    def visit(path, depth=0):
        nonlocal first_match
        path = path.absolute()
        if path.is_symlink() or depth > 16 or path in visiting:
            raise RuntimeError('Unsafe or recursive SSH Include: ' + str(path))
        data = path.read_bytes()
        if path in files:
            return
        files[path] = data
        visiting.add(path)
        for index, line in enumerate(data.decode().splitlines(keepends=True)):
            words = shlex.split(line, comments=True)
            if not words:
                continue
            if words[0].lower() == 'match' and first_match is None:
                first_match = (path, index)
            if words[0].lower() == 'include':
                for pattern in words[1:]:
                    if not os.path.isabs(pattern):
                        pattern = str(main.parent / pattern)
                    for child in sorted(glob.glob(pattern)):
                        visit(pathlib.Path(child), depth + 1)
        visiting.remove(path)
    visit(main)
    return files, first_match

def verify(sshd, main, user, addr, target):
    for source in dict.fromkeys([addr, '127.0.0.1', '198.51.100.10']):
        config = effective(sshd, main, user, source)
        if config.get('pubkeyauthentication') != 'yes':
            raise RuntimeError('Effective public key authentication is still disabled.')
        if config.get('authenticationmethods') not in ('publickey',):
            raise RuntimeError('Effective AuthenticationMethods still requires another factor.')
        if user == 'root' and config.get('permitrootlogin') not in ('yes', 'without-password', 'prohibit-password'):
            raise RuntimeError('Effective root key login is still blocked.')
        if any(config.get(k) != 'no' for k in ('passwordauthentication', 'kbdinteractiveauthentication')):
            raise RuntimeError('Password or keyboard-interactive authentication is still enabled.')
        if str(target) not in shlex.split(config.get('authorizedkeysfile', '')):
            raise RuntimeError('Effective authorized key file is incorrect.')

def repair(sshd, main, user, addr, target, backup_dir, reload_service):
    before = effective(sshd, main, user, addr)
    files, first = config_tree(main)
    for data in files.values():
        if BEGIN.encode() in data:
            verify(sshd, main, user, addr, target)
            reload_service()
            print('SSH_CONFIG_ALREADY_REPAIRED=yes', flush=True)
            return
    paths = [p for p in shlex.split(before.get('authorizedkeysfile', '')) if p != 'none']
    paths = list(dict.fromkeys([str(target)] + paths))
    policy = 'prohibit-password'
    lines = [BEGIN, 'Match User ' + user, '    PubkeyAuthentication yes',
             '    AuthenticationMethods publickey', '    PasswordAuthentication no',
             '    KbdInteractiveAuthentication no',
             '    AuthorizedKeysFile ' + ' '.join('"' + p + '"' for p in paths)]
    if user == 'root':
        lines.append('    PermitRootLogin ' + policy)
    algorithms = before.get('pubkeyacceptedalgorithms', '')
    if algorithms and 'ssh-ed25519' not in algorithms.split(','):
        lines.append('    PubkeyAcceptedAlgorithms ' + algorithms + ',ssh-ed25519')
    lines.append(END)
    legacy = [(p, d) for p, d in files.items()
              if b'# BEGIN ZEPHYR NODE 004 KEY ACCESS' in d]
    if legacy:
        # OpenSSH 9.6 rejects overlapping matched AuthenticationMethods any.
        # Replace our earlier managed block rather than stacking another Match.
        path, original = legacy[0]
        start = original.index(b'# BEGIN ZEPHYR NODE 004 KEY ACCESS')
        finish = original.index(b'# END ZEPHYR NODE 004 KEY ACCESS', start)
        finish += len(b'# END ZEPHYR NODE 004 KEY ACCESS')
        updated = original[:start] + '\n'.join(lines).encode() + original[finish:]
    elif first:
        path, index = first
        old_lines = files[path].decode().splitlines(keepends=True)
        old_lines.insert(index, '\n'.join(lines) + '\n')
        updated = ''.join(old_lines).encode()
    else:
        path = main
        updated = files[path].rstrip(b'\n') + b'\n\n' + ('\n'.join(lines) + '\nMatch all\n').encode()
    backup_dir.mkdir(mode=0o700, parents=True, exist_ok=False)
    backup = backup_dir / 'sshd_config.original'
    shutil.copy2(path, backup)
    os.chmod(backup, 0o600)
    restore = backup_dir / 'restore.sh'
    restore.write_text('#!/usr/bin/env bash\nset -euo pipefail\ncat ' +
                       shlex.quote(str(backup)) + ' > ' + shlex.quote(str(path)) + '\n' +
                       shlex.quote(sshd) + ' -t\nsystemctl reload ssh.service || systemctl reload sshd.service\n')
    os.chmod(restore, 0o700)
    print('SSH_CONFIG_BACKUP=' + str(backup), flush=True)
    print('ROLLBACK_COMMAND=sudo bash ' + shlex.quote(str(restore)), flush=True)
    try:
        atomic(path, updated)
        run([sshd, '-t', '-f', str(main)])
        verify(sshd, main, user, addr, target)
        after = effective(sshd, main, user, addr)
        reload_service()
    except BaseException:
        atomic(path, files[path])
        run([sshd, '-t', '-f', str(main)])
        reload_service()
        print('SSH_CONFIG_ROLLED_BACK=yes', flush=True)
        raise
    print('SSH_CONFIG_REPAIRED=yes', flush=True)


def main():
    import pwd
    username, sshd, service, addr, state = sys.argv[1:]
    state = pathlib.Path(state)
    user = pwd.getpwnam(username)
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%S%fZ')
    backup = state / ('ssh-' + stamp)
    def reload_service():
        config = effective(sshd, pathlib.Path('/etc/ssh/sshd_config'), username, addr)
        if config.get('passwordauthentication') == 'no' and not (state / 'key-only-verified').exists():
            timers = subprocess.run(['systemctl', 'is-active', '--quiet', 'zephyr-ssh-rollback.timer'])
            if timers.returncode != 0:
                restore = backup / 'restore.sh'
                if not restore.exists():
                    candidates = sorted(state.glob('ssh-*/restore.sh'))
                    if not candidates:
                        raise RuntimeError('No SSH rollback script available.')
                    restore = candidates[-1]
                subprocess.run(['systemd-run', '--quiet', '--collect', '--unit=zephyr-ssh-rollback',
                                '--on-active=10m', '--timer-property=AccuracySec=1s',
                                '/bin/bash', str(restore)], check=True)
        subprocess.run(['systemctl', 'reload', service], check=True)
        subprocess.run(['systemctl', 'is-active', '--quiet', service], check=True)
    repair(sshd, pathlib.Path('/etc/ssh/sshd_config'), username, addr,
           pathlib.Path(user.pw_dir) / '.ssh/authorized_keys', backup, reload_service)

if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        print('ERROR: ' + str(error), file=sys.stderr)
        sys.exit(1)
HARDEN_PY
# Install the same reviewed script for resuming and new-key-login confirmation.
if [[ -f ${BASH_SOURCE[0]} ]]; then
  if [[ $(readlink -f "${BASH_SOURCE[0]}") != "$STATE/bootstrap.sh" ]]; then
    install -m 0700 "${BASH_SOURCE[0]}" "$STATE/bootstrap.sh"
  fi
else
  printf '%s\n' 'NOTE: Save this script locally to use the confirmation command.'
fi
# Pin the local TLS certificate after self-signed initialization, then verify TLS.
python3 - <<'HEALTH_PY'
import hashlib, pathlib, socket, ssl, urllib.request
ctx=ssl._create_unverified_context()
with socket.create_connection(('127.0.0.1',2053),timeout=5) as sock:
    with ctx.wrap_socket(sock,server_hostname='localhost') as tls:
        cert=tls.getpeercert(binary_form=True)
path=pathlib.Path('/var/lib/zephyr-bootstrap/panel-ca.pem')
existing=path.read_text() if path.exists() else None
pem=ssl.DER_cert_to_PEM_cert(cert)
if existing is not None and existing != pem:
    raise SystemExit('ERROR: Panel certificate changed; manual review required.')
path.write_text(pem)
path.chmod(0o600)
ctx=ssl.create_default_context(cafile=str(path));ctx.check_hostname=False
with urllib.request.urlopen('https://127.0.0.1:2053/app/', context=ctx,timeout=5) as response:
    if response.status != 200: raise SystemExit('ERROR: Panel HTTP health check failed.')
with urllib.request.urlopen('https://127.0.0.1:2053/app/api/health', context=ctx,timeout=5) as response:
    import json
    health=json.load(response)
    if health.get('role') != 'node': raise SystemExit('ERROR: m-ui is not in node mode.')
print('MUI_ROLE=node')
print('MUI_HTTPS_HEALTH=200')
print('MUI_TLS_SHA256='+hashlib.sha256(cert).hexdigest())
HEALTH_PY
printf '%s\n' 'STAGE=tailscale-login'
ts_state() { tailscale status --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("BackendState","Unknown"))'; }
TS_STATE=$(ts_state) || TS_STATE=Unknown
if [[ $TS_STATE != Running ]]; then
  if [[ -n $TS_AUTH_FILE ]]; then
    tailscale up --hostname="$NODE_NAME" --auth-key="file:$TS_AUTH_FILE" --accept-dns=false --accept-routes=false --ssh=false --timeout=15s >/dev/null 2>&1 || true
  else
    TS_AUTH_URL=$(tailscale status --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("AuthURL",""))') || TS_AUTH_URL=
    if [[ -n $TS_AUTH_URL ]]; then
      printf 'TAILSCALE_AUTHORIZE=%s\n' "$TS_AUTH_URL"
    else
      tailscale up --hostname="$NODE_NAME" --accept-dns=false --accept-routes=false --ssh=false --timeout=5s || true
    fi
  fi
  TS_STATE=$(ts_state) || TS_STATE=Unknown
  if [[ $TS_STATE != Running && $NONINTERACTIVE == 0 && -r /dev/tty ]]; then
    IFS= read -r -p 'Authorize the Tailscale device link, then press Enter: ' _ </dev/tty
    TS_STATE=$(ts_state) || TS_STATE=Unknown
  fi
fi
printf '\n%s\n' '=== INITIALIZATION STATUS ==='
printf 'SSH_USER=%s\nSSH_PORTS=%s\nTAILSCALE_STATE=%s\n' "$SSH_USER" "$SSH_PORTS" "$TS_STATE"
printf 'MUI_VERSION=%s\nMUI_ADMIN_USER=admin\n' "$MUI_VERSION"
printf '%s\n' 'MUI_SERVICE=active' 'FAIL2BAN_SSHD=active'
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
if [[ $TS_STATE == Running ]]; then
  tailscale ip -4
  printf '%s\n' 'TAILSCALE_LOGIN=verified'
else
  printf '%s\n' 'PENDING: Tailscale login is not complete. Rerun this script after authorization.'
fi
if [[ ! -f $STATE/key-only-verified ]]; then
  printf '%s\n' 'PENDING: Open a NEW key-only SSH login within 10 minutes, then run:'
  printf 'sudo bash %s/bootstrap.sh --confirm-key-login --ssh-user %s\n' "$STATE" "$SSH_USER"
  printf '%s\n' 'Otherwise SSH settings automatically roll back. Keep the original terminal open.'
fi
[[ $TS_STATE == Running && -f $STATE/key-only-verified ]] || exit 20
printf '%s\n' 'BASIC_INITIALIZATION_COMPLETE: Ready for Zephyr handoff and main-panel pairing.'
