# Termux Tailscale node setup

`install.sh` turns an Android phone into an SSH-accessible Tailscale node using native Termux. No root, chroot or proot. `remote-install.sh` can do the Android side for you from a computer.

> **Status:** version 2.5.0, checked with ShellCheck and dry runs against stand-in Termux and `adb` commands. It has not yet been run on a real phone.

## What it does

1. Asks for storage access (`termux-setup-storage`), if `~/storage` does not exist
2. Updates and upgrades all packages without prompting, keeping your existing config files
3. Installs `termux-services`, OpenSSH and tmux, and enables `sshd` as a service
4. Sets up updates at boot (Termux:Boot) and once a day (the phone checks every 12 hours whether today's update happened), using `update.sh`
5. Installs Tailscale from [bropines/tailscale-termux-cli](https://github.com/bropines/tailscale-termux-cli) and asks you to sign in
6. Enables exit node advertising, accept-routes and a peer relay on port 40000
7. Cleans up and asks you to set the SSH password (if one is already set, it asks whether to change it)

## Requirements

- Termux (the default apt-based build) and Termux:Boot, **both from the same source**: F-Droid or GitHub
- Android 11 or newer (what the Tailscale package targets)
- A Tailscale account
- An internet connection

## Install

1. Install Termux and Termux:Boot.
2. Open Termux:Boot once, so Android lets it run at boot.
3. In Android settings, set battery use to **Unrestricted** for both apps.
4. Run in Termux:

   ```bash
   curl -fsSLO https://raw.githubusercontent.com/marcusehunter/tailscale-termux/main/install.sh
   bash install.sh
   ```

   `install.sh` downloads `update.sh` by itself.

5. Sign in to Tailscale when the link opens.
6. Set your SSH password when asked.

If the script stops partway, fix the problem and run it again.

## Installing from a computer

`remote-install.sh` sets devices up for you over ADB. It runs on a computer (or another Termux phone) and, for each device you choose, installs Termux, Termux:Boot, F-Droid, Droid-ify and Shizuku-Next, opens them in the right order and types the `install.sh` commands into Termux. Use it only on devices you own.

**You need:**

- A host running Termux, Debian, Arch, Ubuntu, Fedora, Alpine or Void, on the same network as the devices
- The `.apk` files in one folder on the host, for example `com.termux_1002.apk`, `com.termux.boot_1000.apk`, `F-Droid.apk`, `Droid-ify.apk` and a `Shizuku-Next*.apk`. Files are recognised by the words `termux`, `boot`, `f-droid`/`fdroid`, `droid-ify` and `shizuku`. Termux and Termux:Boot are required and must come from the same source (both F-Droid or both GitHub); the rest are skipped when missing. When several builds of one app are there, the one for each device's CPU is used
- On each device, one of:
  - **Android 11 or newer:** Settings → Developer options → **Wireless debugging** on
  - **Older Android, such as Android 9 TVs:** the old-style **ADB over network** / network debugging switch (port 5555). Wireless debugging as such does not exist there

```bash
curl -fsSLO https://raw.githubusercontent.com/marcusehunter/tailscale-termux/main/remote-install.sh
bash remote-install.sh
```

On Alpine, install bash first: `apk add bash curl`.

**What it asks, in order:**

1. Your system. It then installs `adb` (plus `curl`, `nmap` and, where available, Avahi) with the system's package manager
2. The APK folder. On Termux it enables storage access first, then maps `/sdcard/Download/apks` (or just `Download/apks`) to `~/storage/shared/Download/apks`; elsewhere that part is ignored
3. Which devices. It lists what announces Wireless debugging, plus anything answering on port 5555 on your network, and tells you what each still needs. If nothing shows up it offers a full network scan for ADB ports (slow). `m` types an address by hand
4. For each device that needs it:
   - **Android 11+:** the pairing port and six digit code from **Pair device with pairing code** (leave that dialog open)
   - **Old-style ADB:** no code. A dialog appears on the device's screen: tick **Always allow from this computer** and tap Allow, then answer the prompt in the terminal (case does not matter):
     - `y` / `yes`: I approved it, continue (asks again if the device has not accepted yet)
     - `n` / `no`: skip the permanent approval and carry on. Works if a plain Allow already went through; otherwise that device is skipped
     - `a` / `abort`: stop the whole run

     There is no timer; the script waits for your answer.

Then, for each device, it installs the APKs, opens Termux:Boot for 10 seconds and goes Back, gives Shizuku-Next its permissions and starts it, opens Termux, waits for it to unpack itself and types `curl -fsSLO …/install.sh` and `bash install.sh`. Keep each device unlocked and untouched until the summary appears. You still handle the prompts inside Termux (storage permission, Tailscale sign-in, SSH password).

**How apps are opened.** Nothing taps the screen. For each app the script asks the device for its launcher activity (`cmd package resolve-activity`, also trying the Android TV launcher) and starts it by name with `am start -n`. If the device cannot answer, it falls back to `monkey`. The only input sent to the device is key presses (wake up, Back, Enter) and the typed text. Shizuku-Next is looked up by its package name, `moe.shizuku.privileged.api`, and other builds by anything with `shizuku` in the package name.

**Keeping the pairing.** On Android 11 and newer, pairing makes this computer a trusted one. By default Android forgets computers that have not connected for a week, so the script switches that off (the "Disable adb authorization timeout" developer option). On old-style ADB the **Always allow** tick is what makes the approval permanent. Both live on this computer's ADB key in `~/.android/`, so keep that folder. Wireless debugging may still switch itself off (for example after leaving the Wi-Fi network); switch it on again and the pairing is still valid.

**Shizuku-Next.** The script grants it `WRITE_SECURE_SETTINGS` (which it uses to switch Wireless debugging on at boot), the notification permission where Android asks for one, and exempts it from battery restrictions. It then opens the app once and starts the service with Shizuku's own start script. It also enables the boot receiver that the app's **Start on boot** setting uses (`moe.shizuku.privileged.api`, receiver `BootCompleteReceiver`, taken from the app's source). The setting itself lives in the app's private storage and cannot be switched over ADB, so turn **Start on boot** on once in Shizuku-Next. Without it, Shizuku probably stops when the device restarts.

**The `reg` command.** The first run also adds a `reg` command to `~/.bashrc`, `~/.profile` and, if you use them, zsh, ksh, mksh and fish. Open a new terminal and run `reg` to repeat the whole thing for more devices, without the system, package and APK-folder questions. `bash remote-install.sh --uninstall-reg` removes it again.

| Option | Effect |
|---|---|
| `--scan` | Scan the network for ADB ports even if devices were found |
| `--target IP[:PORT]` | Use this device instead of searching (repeatable; port 5555 if left out) |
| `--no-type` | Print the commands instead of typing them into Termux |
| `--uninstall-reg` | Remove the `reg` command |

Settings (the typed URL, waiting times) are at the top of the script. Your system and APK folder are saved in `~/.config/termux-remote-install/`.

**Notes**

- Termux:Boot is closed with the Back key, not force-stopped. As far as I know, Android does not deliver the boot broadcast to a force-stopped app, which would defeat opening it once.
- If a device already has Termux from another source, Android refuses the install. Uninstall it there first; the script never does that for you.
- Typing needs Termux in front and no dialog on top of it. If the text goes astray, run with `--no-type` and paste the two commands yourself.
- Some makers (Xiaomi and similar) block `pm grant` and installs over ADB until an extra "USB debugging (Security settings)" switch is on. The script says so when a step is refused.
- Android TVs have no touch screen: Termux and Shizuku-Next open, but the on-screen prompts later need a remote or keyboard.

## Upgrading from version 1

You do not need to reinstall. Download the new `install.sh` as above and run it. It sees that setup already finished, downloads `update.sh` and upgrades in place:

- your Tailscale sign-in, node settings and SSH password are left alone
- your choice of whether to update Tailscale is carried over
- the old boot files are backed up to `~/.termux/node/backup-v1/`

If setup never finished, it runs the full setup instead.

## Updating

| Task | Command |
|---|---|
| Update everything now | `node-update` |
| Show version, last successful update and services | `node-update status` |
| Run the full setup again | `bash install.sh --full` |

Running `bash install.sh` again on a finished install only updates. `--full` repeats the whole setup, applies the settings at the top of `install.sh` over the saved ones, and asks whether to change the SSH password.

An update covers all Termux packages, Tailscale, and `update.sh` itself.

### If the connection drops

An update never depends on the connection it was started from. `node-update` runs the update in the background and only watches it, so a dropped SSH session or closed terminal changes nothing; the log is in `~/autostart-logs/`. The commands that `fleet-update.py` and `remoteupdatepatch.sh` send (`start`, `patch`) ignore the hang-up too, and keep their output in a file instead of a pipe that no longer exists, so they finish what they began.

If an update is stopped for real (the phone restarts, Android kills Termux), the next run starts cleanly: it clears the stale lock and repairs half-installed packages first. `node-update status` and `fleet-update.py` report such a run as `interrupted`.

## After setup

### Approve in the Tailscale admin console

In the [admin console](https://login.tailscale.com/admin):

- **Exit node:** Machines → your phone → Edit route settings → allow **Use as exit node**.
- **Peer relay:** add this under `grants` in Access controls, using your phone's Tailscale IP:

  ```json
  {
    "src": ["autogroup:member"],
    "dst": ["100.x.y.z"],
    "app": { "tailscale.com/cap/relay": [] }
  }
  ```

### Connect over SSH

SSH listens on port **8022**, not 22. Run `whoami` in Termux to get the username.

```bash
ssh -p 8022 <user>@<phone-tailscale-ip>
```

`sshd` also listens on your local network, so use a strong password or switch to SSH keys.

## Adding automatic updates to older installs from one computer

`remoteupdatepatch.sh` runs on your computer (the "host") and brings older installs up to the version that updates itself at boot and once a day. It does this without touching the phone by hand.

```bash
bash remoteupdatepatch.sh --check    # only look; change nothing
bash remoteupdatepatch.sh            # patch every phone that needs it
```

It needs the OpenSSH client and Tailscale, signed in to the same tailnet, plus `jq` or `python3`. Keep `update.sh` in the same folder (it is downloaded if missing).

**How it finds phones:** every device in `tailscale status` whose name contains `termux`, in any capitals and in any position (`Pixel-TERMUX`, `termux-tab`, `mytermuxphone`). Both the device name and its Tailscale DNS name count. Devices shared in from other people are ignored. Then it asks each online one over SSH (port 8022):

| Result | Meaning |
|---|---|
| needs the patch | Version 1 or an older updater; will be patched |
| already patched | Has the current updater; left alone (`--force` patches anyway) |
| skipped | Termux, but not set up by `install.sh`; use `fleet-update.py --adopt` for those |
| offline / unreachable | Not connected, no `sshd`, or no SSH access (see below) |

**What the patch does:** installs `update.sh`, moves a version 1 install over in place (the old boot files are backed up to `~/.termux/node/backup-v1/`, and the Tailscale sign-in, node settings, SSH password and update choices are kept), and adds the boot update, the update scheduler and `node-update`. It does **not** update any packages, so nothing restarts. The first scheduled update comes hours later; run `fleet-update.py` if you want packages updated now.

**Dropped connections:** the patch carries on on the device even if the connection is lost halfway. If a device does not answer, the script tries again up to three times; when the first try had already finished, it says so.

**SSH access:** it uses `~/.ssh/termux_fleet_ed25519` (made by `fleet-update.py setup-keys`) when it exists. Otherwise it asks for the phone's SSH password, once per phone, in a terminal.

| Option | Effect |
|---|---|
| `--check` | Report only |
| `--force` | Patch even if already current |
| `--only TEXT` | Just devices whose name contains TEXT (repeatable) |
| `--match TEXT` | Use TEXT instead of `termux` to find phones |
| `--script FILE` | Use this `update.sh` (must be 2.5.0 or newer) |
| `--key FILE`, `--port N`, `--user NAME` | SSH settings |

The difference from `fleet-update.py`: that one picks Android devices and updates their packages; this one picks devices by name and only adds the updater.

## Updating every phone from one computer

`fleet-update.py` runs on your computer (the "host") and updates all your phones: Termux packages, Tailscale and `update.sh`.

It needs Python 3.8 or newer, the OpenSSH client and Tailscale, signed in to the same tailnet. Keep `update.sh` in the same folder. A phone running the official Tailscale build may not report itself as Android; if `list` misses it, add `--all-os`.

```bash
python3 fleet-update.py list         # what was found
python3 fleet-update.py setup-keys   # once per phone; asks for its SSH password
python3 fleet-update.py              # update everything
```

On Windows, use `py` instead of `python3`.

**Dropped connections:** the update runs on the phone, so the computer only has to ask now and then how it is going. If a phone cannot be reached (it is asleep, or Tailscale restarts while it upgrades), `fleet-update.py` says so, waits longer between tries and carries on when the phone is back. If the update was stopped on the phone, it starts it again, up to `--retries` times.

**How it finds phones:** it takes the Android devices from `tailscale status`, then asks each online one over SSH (port 8022) whether `install.sh` set it up. Devices shared into your tailnet by other people are ignored.

| State in `list` | Meaning |
|---|---|
| `managed` | Set up by `install.sh`; will be updated |
| `unmanaged` | Termux with Tailscale, set up by hand; updated only with `--adopt` |
| `needs-key` | Run `setup-keys` |
| `no-ssh` | Nothing usable on port 8022 (not Termux, `sshd` stopped or phone asleep) |
| `offline` | Not connected to Tailscale |

| Option | Effect |
|---|---|
| `--only NAME` | Just this phone (repeatable) |
| `--tag tag:termux` | Just devices with this Tailscale tag |
| `--all-os` | Do not filter on OS (also lists non-Android devices) |
| `--adopt` | Also install the updater on `unmanaged` phones, which adds boot and scheduled updates |
| `--jobs N` | How many phones at once (default 4) |
| `--retries N` | Tries to reach a phone, and restarts of an update that stopped early (default 3) |

`setup-keys` creates `~/.ssh/termux_fleet_ed25519` **without a passphrase**. Anyone who gets that file and can reach your tailnet can log in to every phone, so keep it private.

## Automatic updates

Updates run **at every boot** and **once a day**. A scheduler wakes up **every 12 hours** and starts an update if none has completed yet today (a boot update counts). A phone that was off catches up at the next check. A failed or interrupted run is not retried sooner than 3 hours later, which in practice means at the next check.

At boot, Termux:Boot takes a wake lock, starts the service handler (`sshd`, `tailscaled`, `node-autoupdate`) and opens a tmux session called `Autostart`, where the update runs. Scheduled runs use a new window in the same session.

| Task | Command |
|---|---|
| Watch or read the session | `tmux attach -t Autostart` (detach: Ctrl+B, then D) |
| List saved logs | `ls ~/autostart-logs/` |
| Pause scheduled updates | `sv-disable node-autoupdate` |
| Resume scheduled updates | `sv-enable node-autoupdate` |

The 30 most recent logs are kept. Pausing scheduled updates does not stop the update at boot.

A new Tailscale release restarts `tailscaled` while it installs, which briefly drops connections made over Tailscale.

## Settings

Before the first setup, edit the top of `install.sh` (`RELAY_PORT`, `UPDATE_TAILSCALE_ON_BOOT`, `TS_INSTALLER_URL`, `UPDATE_URL`, `SELF_UPDATE`).

After setup, edit `~/.termux/node/config`. Updates keep your values.

| Setting | Default | Meaning |
|---|---|---|
| `UPDATE_TAILSCALE` | `yes` | Include Tailscale in updates |
| `SELF_UPDATE` | `yes` | Let `update.sh` replace itself with a newer published version |
| `UPDATE_URL` | this repository's `update.sh` | Where newer versions come from |

**Security note:** with the defaults, the phone downloads and runs new code from GitHub unattended: the Tailscale package from its project, and `update.sh` from this repository. Anyone who can push to either can run code on your phone. Set `SELF_UPDATE=no` and `UPDATE_TAILSCALE=no` to turn that off; Termux packages still update.

## Publishing a new version

Edit `update.sh`, raise `UPDATER_VERSION` and push to `main`. Phones only take a higher version number. Leave the last line of the file unchanged, because downloads are checked against it.

## Files created

| Path | Purpose |
|---|---|
| `~/.termux/boot/00-autostart` | Run by Termux:Boot |
| `~/.termux/node/` | The updater, its settings and state |
| `$PREFIX/var/service/node-autoupdate/` | Update scheduler service |
| `$PREFIX/bin/node-update` | The update command |
| `~/autostart-logs/` | Autostart logs |
| `~/.tailscale/` | Tailscale state and SOCKS5 credentials (keep private) |
| `~/.config/termux-remote-install/` | On the host: settings and a copy of `remote-install.sh` for `reg` |

## Limitations

- **`remote-install.sh` has not been run against a real device.** It was tested against a stand-in `adb`; Android versions and makers differ in how they handle ADB installs, wake-up, typing and permission grants. The Shizuku start step in particular depends on files Shizuku-Next creates, which I could not check.
- **Peer relay may not work.** Tailscale [does not support Android as a relay](https://tailscale.com/docs/features/peer-relay). Other devices must also be able to reach the UDP port, which is unlikely on mobile data. From another device, check with `tailscale status | grep peer-relay`; a relayed connection only appears while there is traffic that needs it.
- **No system network interface.** Without root, apps on the phone reach your tailnet and accepted routes only through the SOCKS5 proxy. Run `tailscale-socks5` for the address and password.
- **SSH from Termux to other devices** can go through Tailscale like this:

  ```bash
  ssh -o ProxyCommand='tailscale-cli nc %h %p' user@other-device
  ```

- **Android may kill background processes.** On Android 12 and newer, "signal 9" errors come from the system's process limit.
- **The Tailscale project is winding down.** Official Tailscale 1.104.0 and newer runs on Termux; this package mainly adds better network interface detection and service integration.

## Troubleshooting

| Problem | What to try |
|---|---|
| Services not running | `sv status sshd tailscaled`, then `sv up sshd` or `sv up tailscaled` |
| Tailscale not connecting | `tailscale-test`, then `tailscaled-log` |
| Scheduled updates not happening | `sv status node-autoupdate`, then `node-update status` |
| Package lists fail to refresh | `termux-change-repo` and pick another mirror |
| Nothing happens at boot | Open Termux:Boot once, check battery settings and any "autostart" permission your phone has, and confirm both apps came from the same source |

## Uninstall

```bash
sv-disable node-autoupdate
tmux kill-session -t Autostart
rm ~/.termux/boot/00-autostart
rm -r ~/.termux/node $PREFIX/var/service/node-autoupdate
rm $PREFIX/bin/node-update
tailscale-cli logout
sv-disable tailscaled
sv-disable sshd
apt remove tailscale-termux
termux-wake-unlock
```

This keeps your logs and `~/.tailscale/`. Delete them by hand if you no longer want them.
