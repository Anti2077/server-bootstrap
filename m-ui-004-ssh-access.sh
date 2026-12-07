#!/usr/bin/env bash
# Authorized by the user on 2026-12-07: two user keys and the Zephyr key for node 004.
# Install keys and repair SSH key login. Preserve passwords, ports and firewall rules.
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
for cmd in python3 ssh-keygen getent systemctl; do
  command -v "$cmd" >/dev/null || die "Missing command: $cmd. Install it and rerun."
done
getent passwd "$SSH_USER" >/dev/null || die 'The specified SSH user does not exist.'
SSHD_BIN=$(command -v sshd || true)
[[ -n $SSHD_BIN ]] || SSHD_BIN=/usr/sbin/sshd
[[ -x $SSHD_BIN ]] || die 'OpenSSH server was not found.'
"$SSHD_BIN" -t || die 'Existing SSH configuration is invalid; authorized keys were not modified.'
SSH_SERVICE=
for unit in ssh.service sshd.service; do
  if systemctl is-active --quiet "$unit"; then
    SSH_SERVICE=$unit
    break
  fi
done
[[ -n $SSH_SERVICE ]] || die 'No active OpenSSH service found; no changes made.'
SERVICE_COMMAND=$(systemctl show "$SSH_SERVICE" --property=ExecStart --value)
if [[ $SERVICE_COMMAND =~ [[:space:]]-(f|o)[[:space:]] ]]; then
  die 'OpenSSH uses custom -f/-o options; no changes made.'
fi
SOURCE_ADDR=127.0.0.1
if [[ -n ${SSH_CONNECTION:-} ]]; then
  read -r SOURCE_ADDR _ _ _ <<< "$SSH_CONNECTION"
fi
EFFECTIVE=$("$SSHD_BIN" -T -C "user=$SSH_USER,host=$(hostname),addr=$SOURCE_ADDR")
# Back up and append keys; the repair below makes SSH read this file.
python3 - "$SSH_USER" "$EFFECTIVE" <<'PY'
import datetime, os, pathlib, pwd, shlex, shutil, subprocess, sys, tempfile
user = pwd.getpwnam(sys.argv[1])
home = pathlib.Path(user.pw_dir)
directory = home / '.ssh'
target = directory / 'authorized_keys'
if home.is_symlink() or directory.is_symlink() or target.is_symlink():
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
        if i == 0 and fields[i].startswith(('ssh-', 'ecdsa-', 'sk-')):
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
# Reload only: established SSH connections stay open. Roll back on failure.
python3 - "$SSH_USER" "$SSHD_BIN" "$SSH_SERVICE" "$SOURCE_ADDR" <<'REPAIR_PY'
import datetime, glob, os, pathlib, shlex, shutil, subprocess, sys, tempfile
BEGIN = '# BEGIN ZEPHYR NODE 004 KEY ACCESS'
END = '# END ZEPHYR NODE 004 KEY ACCESS'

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
        if config.get('authenticationmethods') not in ('any', 'publickey'):
            raise RuntimeError('Effective AuthenticationMethods still requires another factor.')
        if user == 'root' and config.get('permitrootlogin') not in ('yes', 'without-password', 'prohibit-password'):
            raise RuntimeError('Effective root key login is still blocked.')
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
    policy = 'yes' if before.get('permitrootlogin') == 'yes' else 'prohibit-password'
    lines = [BEGIN, 'Match User ' + user, '    PubkeyAuthentication yes',
             '    AuthenticationMethods any',
             '    AuthorizedKeysFile ' + ' '.join('"' + p + '"' for p in paths)]
    if user == 'root':
        lines.append('    PermitRootLogin ' + policy)
    algorithms = before.get('pubkeyacceptedalgorithms', '')
    if algorithms and 'ssh-ed25519' not in algorithms.split(','):
        lines.append('    PubkeyAcceptedAlgorithms ' + algorithms + ',ssh-ed25519')
    lines.append(END)
    if first:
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
        for option in ('passwordauthentication', 'kbdinteractiveauthentication'):
            if before.get(option) != after.get(option):
                raise RuntimeError('Unexpected change to ' + option)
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
    username, sshd, service, addr = sys.argv[1:]
    user = pwd.getpwnam(username)
    config_path = pathlib.Path('/etc/ssh/sshd_config')
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%S%fZ')
    backup_dir = pathlib.Path('/etc/ssh/zephyr-backups') / stamp
    def reload_service():
        subprocess.run(['systemctl', 'reload', service], check=True)
        subprocess.run(['systemctl', 'is-active', '--quiet', service], check=True)
    repair(sshd, config_path, username, addr, pathlib.Path(user.pw_dir) / '.ssh/authorized_keys',
           backup_dir, reload_service)

if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        print('ERROR: ' + str(error), file=sys.stderr)
        sys.exit(1)
REPAIR_PY
EFFECTIVE=$("$SSHD_BIN" -T -C "user=$SSH_USER,host=$(hostname),addr=$SOURCE_ADDR")

"$SSHD_BIN" -t
printf '\n%s\n' '=== SEND BACK THIS VERIFICATION OUTPUT; NO PASSWORDS OR PRIVATE KEYS ==='
printf 'SSH_USER=%s\n' "$SSH_USER"
printf 'SSH_CONFIG_PORTS=%s\n' "$(awk '$1=="port" {print $2}' <<< "$EFFECTIVE" | paste -sd, -)"
printf '%s\n' "$EFFECTIVE" | awk '$1 ~ /^(pubkeyauthentication|permitrootlogin|authenticationmethods|passwordauthentication)$/ {print toupper($1) "=" $2}'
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
printf '%s\n' 'KEY_ACCESS_CONFIGURED: Zephyr login has NOT been verified. Keep this connection open until a separate key login succeeds.'
printf '%s\n' 'NEXT: Zephyr will verify SSH login, then configure Tailscale, m-ui, self-signed TLS and brute-force protection.'
