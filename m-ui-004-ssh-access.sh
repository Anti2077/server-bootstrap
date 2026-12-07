#!/usr/bin/env bash
# 来源：用户2026-12-07授权，为004安装两把用户公钥及Zephyr专用公钥。
# 只建立SSH接管入口。保留现有密钥，不修改SSH配置、密码、网络或防火墙。
set +x
set +v
set -euo pipefail
umask 077

die() { printf '未完成：%s\n' "$1" >&2; exit 1; }
SSH_USER=root
if [[ ${1:-} == --ssh-user && $# == 2 ]]; then
  SSH_USER=$2
elif [[ $# != 0 ]]; then
  die '用法：sudo bash m-ui-004接管.sh [--ssh-user 现有用户名]'
fi
[[ $EUID == 0 ]] || die '请以root运行，或使用sudo bash执行。'
[[ $SSH_USER =~ ^[a-z_][a-z0-9_-]*[$]?$ ]] || die '用户名格式错误。'
for cmd in python3 ssh-keygen getent; do
  command -v "$cmd" >/dev/null || die "缺少$cmd，请先安装后重跑。"
done
getent passwd "$SSH_USER" >/dev/null || die '指定的SSH用户不存在。'
SSHD_BIN=$(command -v sshd || true)
[[ -n $SSHD_BIN ]] || SSHD_BIN=/usr/sbin/sshd
[[ -x $SSHD_BIN ]] || die '未找到OpenSSH服务端。'
"$SSHD_BIN" -t || die '现有SSH配置无效；未修改授权密钥。'
SOURCE_ADDR=127.0.0.1
if [[ -n ${SSH_CONNECTION:-} ]]; then
  read -r SOURCE_ADDR _ _ _ <<< "$SSH_CONNECTION"
fi
EFFECTIVE=$("$SSHD_BIN" -T -C "user=$SSH_USER,host=$(hostname),addr=$SOURCE_ADDR")
[[ $(awk '$1=="pubkeyauthentication" {print $2}' <<< "$EFFECTIVE") == yes ]] || die '当前配置未允许公钥登录，需先单独检查。'
ROOT_POLICY=$(awk '$1=="permitrootlogin" {print $2}' <<< "$EFFECTIVE")
if [[ $SSH_USER == root ]]; then
  case "$ROOT_POLICY" in
    yes|prohibit-password|without-password) ;;
    *) die '当前配置未允许root普通公钥登录；请指定现有SSH用户。' ;;
  esac
fi

# 确认默认授权文件确实是当前SSH配置的读取位置，再追加密钥。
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
    raise SystemExit('未完成：SSH不读取默认authorized_keys；未自动改动。')
if directory.is_symlink() or target.is_symlink():
    raise SystemExit('未完成：SSH目录或授权文件是符号链接；未自动改动。')
if not home.is_dir():
    raise SystemExit('未完成：用户主目录不存在。')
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
        raise SystemExit('未完成：原授权文件格式不明；未修改。')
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
    print('原密钥备份：' + str(backup))
os.chown(directory, user.pw_uid, user.pw_gid)
os.chmod(directory, 0o700)
with target.open('ab') as output:
    if added:
        output.write((b'\n' if old and not old.endswith(b'\n') else b'') + ('\n'.join(added) + '\n').encode())
os.chown(target, user.pw_uid, user.pw_gid)
os.chmod(target, 0o600)
print('本次新增公钥数量：' + str(len(added)) + '（预期共保留三把指定公钥）')
PY
"$SSHD_BIN" -t
printf '\n%s\n' '=== 请把以下接管核对信息发回；不包含密码或私钥 ==='
printf 'SSH用户：%s\n' "$SSH_USER"
printf 'SSH配置端口：%s\n' "$(awk '$1=="port" {print $2}' <<< "$EFFECTIVE" | paste -sd, -)"
printf '主机名：%s\n' "$(hostname)"
printf '%s\n' '服务器ED25519主机公钥指纹：'
HOST_KEY_FOUND=0
while IFS= read -r keypath; do
  if [[ -f ${keypath}.pub ]] && [[ $(head -c 11 "${keypath}.pub") == ssh-ed25519 ]]; then
    ssh-keygen -lf "${keypath}.pub"
    HOST_KEY_FOUND=1
  fi
done < <(awk '$1=="hostkey" {print $2}' <<< "$EFFECTIVE")
[[ $HOST_KEY_FOUND == 1 ]] || die '公钥已追加，但未找到ED25519主机指纹；请保留连接等待核查。'
printf '%s\n' '公钥已写入；尚未验证Zephyr能登录。请保留当前连接，直到独立密钥登录验证成功。'
printf '%s\n' '接下来由Zephyr登录后继续Tailscale、m-ui、自签证书及防爆破配置。'
