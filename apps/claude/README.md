# apps/claude: Claude Desktop and Claude Code

Anthropic's [Claude Desktop](https://code.claude.com/docs/en/desktop-linux)
(the Linux beta, arm64) and [Claude Code](https://code.claude.com/docs/en/setup)
(the CLI) on OpenDuo, from Anthropic's own apt repositories. Neither is in a
built image. They are Anthropic's software, added at the owner's choice:

```sh
apps/claude/install.sh            # from a computer, over SSH (local.env)
sudo duo2-claude-setup install    # or on the phone itself, once the tool is there
```

| Command | What it does |
|---|---|
| `duo2-claude-setup install` | adds both repositories, installs `claude-desktop` and `claude-code`, and adds the Claude Code launcher; run it again to update |
| `duo2-claude-setup remove` | removes the packages, the repositories, the key and the launcher |
| `duo2-claude-setup status` | shows the installed versions |

Neither package updates itself when installed from apt. Update with
`sudo apt update && sudo apt upgrade`, or `duo2-claude-setup install`.

## What it sets up

- **The key**: `downloads.claude.ai/claude-desktop/key.asc`, refused unless
  its only fingerprint is the published one
  (`31DD DE24 DDFA B679 F42D 7BD2 BAA9 29FF 1A7E CACE`). It is saved at both
  paths the docs use: `/usr/share/keyrings/claude-desktop-archive-keyring.asc`
  and `/etc/apt/keyrings/claude-code.asc`.
- **The repositories**: `/etc/apt/sources.list.d/claude-desktop.list` and
  `claude-code.list`, the stable channels, worded as in the docs. The desktop
  package registers the same entry, so nothing is added twice.
- **The packages**, without recommends, plus the recommends that work here:
  `bubblewrap` and `socat` (Claude Code's sandbox), `openssh-client`, sound,
  and `gnome-keyring`. Left out: QEMU, OVMF and virtiofsd. They are for
  Cowork's VM, which needs KVM, and the Duo 2 has none (Linux runs at EL1
  under the WOA UEFI). Installing them would cost 1.8 GB.
- **A wrapper**, `/usr/local/bin/claude-desktop` (first in PATH, so Claude's own
  launcher runs it; apt upgrades leave it alone): native Wayland
  (`--ozone-platform=wayland`, sharp at scale 2.5; `--enable-wayland-ime
  --wayland-text-input-version=3`, the on-screen keyboard types into it, as
  for Chromium in /etc/chromium.d/duo2) and the session's GNOME Keyring
  (`--password-store=gnome-libsecret`). Without it Electron picks X11 and, on
  a desktop it does not know, keeps secrets in plain text, so no sign-in is
  saved.
- **Launchers**: Claude Desktop brings `com.anthropic.Claude.desktop`
  ("Claude", plus New Chat and New Claude Code Session actions). The setup
  adds `/usr/local/share/applications/claude-code.desktop` ("Claude Code"):
  `foot` running `claude`.
- **Prerequisites**: `curl` (an OpenDuo image has `gpg` but not `curl`).

## On the phone

- **Sign-in** is kept in GNOME Keyring, which runs in duo-wc's session. On
  its first use the keyring asks for a password for its new "Default keyring",
  because there is no password login to unlock it. An empty password means
  no question after a reboot, but the stored sign-in is then unencrypted at
  rest. A password has to be typed once per boot. Until the question is
  answered Claude Desktop shows an empty gray window: it waits for the
  keyring before it loads. The question can hide behind other windows.
- **Missing in the Linux beta itself**: computer use, dictation, and Cowork
  (here: no KVM). The Quick Entry hotkey needs a GlobalShortcuts portal,
  which duo-wc does not have.

## Status

Tested on a Surface Duo 2 (OpenDuo 0.1.0-dev, Debian 13, kernel 7.3.4):
claude-desktop 18.35363.2 and claude-code 2.1.332 installed, and Claude
Desktop shows its sign-in page natively on Wayland with the keyring. Not
tested yet: everyday use on the panels (touch, the on-screen keyboard), and
the Claude Code launcher started by hand.

## Tests

```sh
nim r --hints:off apps/claude/tests/test_setup.nim   # the key check, the launcher, usage
scripts/lint-services apps/claude
```
