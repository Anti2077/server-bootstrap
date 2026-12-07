# m-ui node initialization

`m-ui-node-bootstrap.sh` supports Ubuntu 22.04/24.04 with systemd. It installs the supplied ED25519 public keys, Tailscale, fail2ban, m-ui v0.8.3, a self-signed panel certificate, m-ui node mode and key-only SSH authentication. SSH ports and existing authorized keys are preserved. It does not upgrade an existing unmanaged m-ui installation.

Run `bash m-ui-node-bootstrap.sh --help` or omit `--apply` for argument inspection without changes.

## Interactive installation

Download the fixed, reviewed version to a local file, then run:

```bash
sudo bash m-ui-node-bootstrap.sh --apply
```

Enter the m-ui password at the hidden terminal prompt. With no Tailscale auth-key file, authorize the device URL in your existing tailnet account, then press Enter. No password or Tailscale auth key belongs in the public script, command arguments, shell history or repository.

Node 004 defaults to the user's anti_macbook_m4 and everest keys and the dedicated node-004 Zephyr public key. Other node names require an explicit public-key file:

```bash
sudo bash m-ui-node-bootstrap.sh --apply --name m-ui-node-us-005 --keys-file /root/approved-public-keys.pub
```

A Tailscale auth key can optionally be supplied with `--tailscale-auth-file /secure/path`. The path is passed using Tailscale's `file:` mechanism. Existing running Tailscale configuration is preserved; this script does not enable Tailscale SSH, exit-node service, subnet routes or received DNS settings.

## Prove the new key login

Keep the original terminal open. Key-only settings have a 10-minute systemd rollback timer. Open a separate connection using an authorized private key and strict server-host-key checking. In that new connection run:

```bash
sudo bash /var/lib/zephyr-bootstrap/bootstrap.sh --confirm-key-login
```

This validates key-only policy and cancels the timer. For a different account also pass `--ssh-user ACCOUNT`. If access fails or no one confirms, the timer restores the previous SSH configuration. A restored configuration can allow password login again: it must not be reported as key-only completion.

The timer applies to SSH configuration only. Package installations and Tailscale's standard network rules remain. The script snapshots existing firewall rules in `/var/lib/zephyr-bootstrap/network-before` before installing services, preserves existing firewall policy, and lets m-ui manage its own required ports. No system reboot is requested.

## Automation and resuming

After independently verifying the SSH host fingerprint and public-key connection, an operator can send the m-ui password through encrypted SSH standard input and use `--apply --password-stdin --non-interactive`. Do not put the password itself in arguments or environment command text. The script passes it to the installer through the child process environment only, suppresses the installer output, and unsets its shell variable afterward.

Exit 20 means Tailscale login or independent key-login confirmation is still pending. Other nonzero exits indicate failure. After authorization and key-login confirmation, rerun the installed script with `--apply --non-interactive`; managed installations are checked without reinstalling m-ui. An unmanaged or partial m-ui install stops for inspection instead of overwriting it.

The new m-ui database is backed up before node mode is set. The initial HTTPS certificate is pinned locally and checked on subsequent runs. Basic initialization verifies local m-ui HTTPS, the SSH fail2ban jail, effective key-only policy and actual Tailscale state. Main-panel pairing, production lines, plans, user entitlements and proxy traffic are subsequent operations and are not claimed by the initialization-complete marker.
