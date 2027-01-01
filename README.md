# Termux Tailscale node setup

`install.sh` turns an Android phone into an SSH-accessible Tailscale node using native Termux. No root, chroot or proot. `remote-install.sh` can do the Android side for you from a computer.

> **Status:** version 2.6.0, checked with ShellCheck and dry runs against stand-in Termux and `adb` commands. It has not yet been run on a real phone.

## What it does

1. Asks for storage access (`termux-setup-storage`), if `~/storage` does not exist
2. Updates and upgrades all packages without prompting, keeping your existing config files
3. Installs `termux-services`, OpenSSH, tmux and jq, and enables `sshd` as a service
4. Sets up updates at boot (Termux:Boot) and once a day (the phone checks every 12 hours whether today's update happened), using `update.sh`
5. Installs Tailscale from [bropines/tailscale-termux-cli](https://github.com/bropines/tailscale-termux-cli) and asks you to sign in: the login link opens, and a **QR code** is shown for scanning with another device
6. Enables exit node advertising, accept-routes and a peer relay on port 40000
7. Cleans up and sets the SSH password to the default `localhost` (an existing password is never replaced). **Change it afterwards**, see [The SSH password](#the-ssh-password)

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

5. Sign in to Tailscale when the link opens, or scan the QR code shown under it with another device.
6. Change the default SSH password soon (see [The SSH password](#the-ssh-password)).

If the script stops partway, fix the problem and run it again.

**Optional: start Shizuku-Next at boot from Termux.** Shizuku-Next starts itself at boot on Android 11 or newer, on Android TV, or on a rooted device; current [rushiranpise](https://github.com/rushiranpise/Shizuku-Next) builds also do on an older phone whose ADB network port is still open after the restart. For older builds on such a phone, Termux can do it instead: it installs `android-tools` and writes `~/.termux/node/shizuku-start.sh` and `~/.termux/boot/10-shizuku`. At every boot the helper waits for the phone's own ADB-over-network port (default 5555) to come up, connects to it with `adb`, and runs Shizuku-Next's start script. It is not turned on by default. To add it:

```bash
bash install.sh --shizuku-boot
```

or, on a fresh install, `SHIZUKU_BOOT=yes SHIZUKU_ADB_PORT=5555 bash install.sh`. The first time, the phone shows an "Allow USB debugging?" box for itself: tick **Always allow** and accept. The helper logs to `~/autostart-logs/shizuku-start.log`.

This only works when ADB over network is available at boot. Many phones on Android 10 or older close that port after a restart unless it was made permanent (the `persist.adb.tcp.port` setting) or a rooted setup keeps it on. If it is closed, the helper waits for up to 15 minutes, gives up and logs it; start Shizuku-Next by hand or turn the port on again. To remove it, delete the two files above.

## Installing from a computer

`remote-install.sh` sets devices up for you over ADB. It runs on a computer (or another Termux phone) and, for each device you choose, installs the apps of one of two routes and sets them up. Use it only on devices you own.

| Route | Installs | Then |
|---|---|---|
| **Termux** | Termux, Termux:Boot, Droid-ify, Shizuku-Next | Shizuku-Next and Droid-ify are set up, then `install.sh` is typed into Termux |
| **TailSocks** | Droid-ify, Shizuku-Next, Obtainium, [TailSocks](https://github.com/bropines/tailsocks) (no Termux apps) | Shizuku-Next, Droid-ify and Obtainium are set up; you sign in to TailSocks; the script loads a small settings profile into it (exit node, accept routes, peer relay on port 40000, Web UI) and switches on start-on-boot |

**You need:**

- A host running Termux, Debian, Arch, Ubuntu, Fedora, Alpine or Void, on the same network as the devices
- The `.apk` files under one folder on the host (subfolders are searched too), for example:

  ```
  com.termux_1002.apk  com.termux.boot_1000.apk  Droid-ify.apk  obtainium.apk  shizuku-next.apk  tailsocks.apk
  ```

  File names can be anything that contains the app's name, in any case: `tailsocks` (or `tailscaled`), `obtainium`, `droid-ify`, `dhizuku`, `shizuku`, `termux`, and `termux` followed by `boot` for Termux:Boot. Hidden folders are skipped. Anything else (an old `F-Droid.apk`, say) is ignored, F-Droid is no longer installed. Required: Termux and Termux:Boot for the Termux route (both from the same source, F-Droid or GitHub), TailSocks for the TailSocks route. The rest are skipped when missing. When several builds of one app are there, the one for each device's CPU is used
- Any phone language the apps are translated into. The settings inside the apps are found by their labels, in English and in the phone's language; in a language none of the apps has, they are skipped and listed for you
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
2. The route (Termux or TailSocks; the one you used last is the default)
3. The APK folder. On Termux it enables storage access first, then maps `/sdcard/Download/apks` (or just `Download/apks`) to `~/storage/shared/Download/apks`; elsewhere that part is ignored
4. Which devices. It lists what announces Wireless debugging, plus anything answering on port 5555 on your network, and tells you what each still needs. If nothing shows up it offers a full network scan for ADB ports (slow). `m` types an address by hand
5. For each device that needs it:
   - **Android 11+:** the pairing port and six digit code from **Pair device with pairing code** (leave that dialog open)
   - **Old-style ADB:** no code. A dialog appears on the device's screen: tick **Always allow from this computer** and tap Allow, then answer the prompt in the terminal (case does not matter):
     - `y` / `yes`: I approved it, continue (asks again if the device has not accepted yet)
     - `n` / `no`: skip the permanent approval and carry on. Works if a plain Allow already went through; otherwise that device is skipped
     - `a` / `abort`: stop the whole run

     There is no timer; the script waits for your answer.

Then, for each device, in this order:

1. The APKs are installed (the Termux route also opens Termux:Boot for 10 seconds and goes Back)
2. **Shizuku-Next** gets its permissions and is started, then its **Start on boot** and **Watchdog** (Settings → Startup) and **TCP mode** (Settings → Wireless debugging) switches are turned on; its first-run setup is skipped
3. **Droid-ify**: **Auto-update apps** on, **Sync repositories automatically** = **Always** (every network), **Installer** = **Shizuku/Sui installer** (the Shizuku box that appears is answered with Allow all the time)
4. Termux route: Termux opens, waits for itself to unpack and `curl -fsSLO …/install.sh` and `bash install.sh` are typed. You still handle the prompts inside Termux (the storage permission and the Tailscale sign-in; the SSH password is set to `localhost` for you, so change it afterwards).
   TailSocks route: **Obtainium** gets **Installation method** = **Shizuku**. TailSocks opens and you sign in and finish its first-start setup on the phone, then answer in the terminal (case does not matter): `y` carries on and the script sets the rest (see below): **Accept subnet routes**, **Run as exit node**, **Act as a peer relay** with its **Relay UDP port** at `40000` (the same port `install.sh` uses), **Enable Web UI**, and **Auto-start on Boot**; `n` skips those settings (they are listed for you); `a` stops the run. The peer relay also needs a grant in your Tailscale admin console, and the exit node needs approving there

Keep each device unlocked and untouched until the summary appears. The summary lists anything the script could not do, with the steps to do it by hand.

**How the apps are driven.** Apps are opened by their launcher activity (`cmd package resolve-activity`, also trying the Android TV launcher, then `am start -n`; `monkey` if the device cannot answer). Shizuku-Next is looked up by its package name `moe.shizuku.privileged.api`; Droid-ify (`com.looker.droidify`), Obtainium (`dev.imranr.obtainium`) and TailSocks (`io.github.bropines.tailscaled`) the same way, and other builds by their name. TailSocks' settings pages are opened with its own `tailsocks://settings/...` links.

**TailSocks settings as a profile.** TailSocks can import a *profile*, a small JSON file (Settings > Backup > Import a profile): what is in its `settings` goes into the open profile, what is in `global` into the app-wide settings, and anything the file leaves out stays as it is. So instead of flipping four switches the script copies one file, `tailsocks-node-settings.json`, to the phone's Download folder, opens that Import row, picks the file in the file chooser (it steers the system's chooser by its labels: the file's name if shown, else the *Downloads* place, else the search box; phones without a chooser get TailSocks' own file browser, which opens in Downloads), and then restarts TailSocks once so the running service reads the new settings. The file holds only these five values and nothing else:

```json
{
  "settings": {
    "advertise_exit_node": true,
    "relay_server_enabled": true,
    "relay_server_port": "40000",
    "enable_webui": true
  },
  "global": {
    "accept_routes": true,
    "auto_start": true
  }
}
```

There is no device name in it, and none of the exit node kill switch / lockdown settings that stop traffic leaving outside the VPN; those stay off as they were. Web UI keeps its default address (127.0.0.1:8080, so reachable on the phone itself). The port in the file is `PEER_RELAY_PORT` (default `40000`), so a relay port you had set differently is replaced. Afterwards the script reads the switches back from TailSocks' own screens as a check, and any that is not on is switched on by tapping, as an earlier version of this script did for all of them. **Auto-start on Boot** is in the file too (`auto_start`), and is read back the same way. If the import cannot be driven (a chooser that behaves differently, an untranslated language, `--no-ui`), the file is left in Download and the summary tells you to import it by hand; it is deleted once the settings are confirmed.

Inside the apps nothing is tapped at fixed positions. The script reads the screen the way accessibility tools do (`uiautomator dump`): it finds a control by its label or id, taps the middle of it, scrolls when it is not in view, and reads the screen again to check that the switch or choice really changed. A switch is recognised as the control that is checkable and sits on the label, contains it or is on the same row, so it works for the different screen sizes and layouts that Android apps use. Each step has a time limit; one that fails is listed for you and the script carries on. It does not retry a switch more than once more, so it cannot flip one back and forth.

Limits: it needs the phone unlocked and awake, and the labels of the app versions it was written against (dates under Limitations). Translations are a table inside the script, generated from those apps' own translation files. TailSocks is only translated into Japanese, Korean, Russian and Chinese, and its **Act as a peer relay** and **Relay UDP port** are not translated at all, so those show English. Android's own dialogs are found by their button IDs, and the file chooser by searching for the file name. An app that changes its labels needs the script changed. `--no-ui` turns all of this off.

**Keeping the pairing.** On Android 11 and newer, pairing makes this computer a trusted one. By default Android forgets computers that have not connected for a week, so the script switches that off (the "Disable adb authorization timeout" developer option). On old-style ADB the **Always allow** tick is what makes the approval permanent. Both live on this computer's ADB key in `~/.android/`, so keep that folder. Wireless debugging may still switch itself off (for example after leaving the Wi-Fi network); switch it on again and the pairing is still valid.

**Shizuku-Next.** The script grants it `WRITE_SECURE_SETTINGS` (which it uses to switch Wireless debugging on at boot), the notification permission where Android asks for one, and exempts it from battery restrictions. It then opens the app once and starts the service with Shizuku's own start script. It also enables the boot receiver that the app's **Start on boot** setting uses (`moe.shizuku.privileged.api`, receiver `BootCompleteReceiver`, taken from the app's source), and then switches the settings on in the app's own screen, because they live in its private storage and cannot be set over ADB. The script is written for [rushiranpise/Shizuku-Next](https://github.com/rushiranpise/Shizuku-Next) and also handles the older `thedjchi` layout. At boot, its source starts Shizuku by itself on Android 11 or newer, on an Android TV, with root, or when ADB over network is already open on the phone.

**Android 9 TV boxes.** Start on boot does run on them, but over the classic ADB network port (5555), not Wireless debugging. Shizuku-Next only uses the paired kind of Wireless debugging on a TV from Android 13, and it decides by Android version, so a box whose maker added Wireless debugging to Android 9 is not treated differently. The port has to still be open after a restart. This comes from reading the source; it was not tried on a box.

On such a phone (Android 10 or older, not a TV, no `su`) the Termux route also offers the Termux boot script described under [Install](#install): it asks once per phone, with "yes" as the default only if the phone keeps ADB over network across restarts (`persist.adb.tcp.port`). Say yes and the script types `SHIZUKU_BOOT=yes SHIZUKU_ADB_PORT=<port> bash install.sh` instead of the plain command; `--shizuku-boot` answers yes for you and `--no-shizuku-boot` never asks. **Auto-disable USB debugging** is left off, since it would undo the rest.

**Droid-ify, Obtainium, TailSocks.** Droid-ify, Obtainium and TailSocks are also exempted from battery restrictions and given the notification permission where Android asks for one, so their automatic work is not held back.

**Android 9: who installs updates for Obtainium.** On an Android 9 phone or TV (TailSocks route) the script asks:

1. **Shizuku-Next**, as on other phones (the default). It has to be running, so it must come up after each restart.
2. **[Dhizuku](https://github.com/iamr0s/Dhizuku)** as Device Owner. Put its APK (name containing `dhizuku`) in the APK folder; it is installed only if you choose this.
3. **Shizuku-Next as Device Owner**, sharing it through its Dhizuku mode. No extra APK.

For 2 and 3 the script runs `dpm set-device-owner` over ADB and sets Obtainium's **Privileged installer backend** to **Dhizuku only**. Droid-ify has no Dhizuku support, so it keeps using Shizuku, and Shizuku-Next is set up in all three cases. The Termux route has no Obtainium, so it does not ask.

Before choosing 2 or 3:

- Android refuses while the phone has **accounts** or other users. Remove them, run the choice, add the accounts back. The script shows Android's answer and offers to try again.
- A Device Owner can manage the whole phone, and so can every app you allow through Dhizuku. Work profiles and second users are not possible meanwhile, and backup may be switched off.
- The owner app cannot be uninstalled until you remove the owner inside it (Shizuku-Next: **Dhizuku → Uninstall**), so `reg --uninstall` will tell you to do that first.

`--privilege shizuku|dhizuku|owner` answers in advance, on any Android version.

**The `reg` command.** The first run also adds a `reg` command to `~/.bashrc`, `~/.profile` and, if you use them, zsh, ksh, mksh and fish. Open a new terminal and run `reg` to repeat the whole thing for more devices, without the system, package and APK-folder questions. `bash remote-install.sh --uninstall-reg` removes it again.

| Option | Effect |
|---|---|
| `--scan` | Scan the network for ADB ports even if devices were found |
| `--target IP[:PORT]` | Use this device instead of searching (repeatable; port 5555 if left out) |
| `--no-type` | Print the commands instead of typing them into Termux (Termux route) |
| `--no-ui` | Do not change settings inside the apps; list them for you instead |
| `--privilege MODE` | `shizuku`, `dhizuku` or `owner`: who installs for Obtainium (see above). Default: ask on Android 9 |
| `--shizuku-boot` | On phones that cannot start Shizuku-Next at boot by itself, set up the Termux boot script for it without asking (Termux route) |
| `--no-shizuku-boot` | Never offer that boot script |
| `--uninstall` | Remove the route's apps from the phones you pick (see below); with `reg`: `reg --uninstall` |
| `--uninstall-reg` | Remove the `reg` command |

### Removing the apps from phones

`reg --uninstall` (or `bash remote-install.sh --uninstall` if you have not used `reg` yet) goes the other way. It asks which apps to remove, finds the phones the same way as an install, and uses the same pairing and approval steps (pairing code for Android 11+, the approval box on old-style ADB), so you can remove from every phone it finds, or pick some.

1. **Which apps:** the Termux route's four apps, the TailSocks route's four, or **everything** (all six). The saved route is the default.
2. **Which phones:** the same list as an install; `a` is all of them.
3. **One confirmation:** it shows the apps and the phones and wants you to type `yes`. Anything else cancels and nothing is removed.
4. Each app is removed with `adb uninstall`, in the reverse order of installing. An app that is not on a phone is reported as not installed. An app Android refuses to remove (a device-policy lock, say) is reported as FAILED and the exit status is 1; the others are still removed.

It does not need the APK folder and does not change your saved settings or `reg`.

Removing Termux deletes everything in it: its files, SSH keys and the Tailscale sign-in. The phone stays listed in the Tailscale admin console (<https://login.tailscale.com/admin/machines>) until you remove it there. Developer options on the phone (Wireless debugging, ADB over network) are left as they are.

Settings (the typed URL, waiting times) are at the top of the script. Your system, route and APK folder are saved in `~/.config/termux-remote-install/`.

**Notes**

- Termux:Boot is closed with the Back key, not force-stopped. As far as I know, Android does not deliver the boot broadcast to a force-stopped app, which would defeat opening it once.
- If a device already has Termux from another source, Android refuses the install. Uninstall it there first; the script never does that for you.
- Typing needs Termux in front and no dialog on top of it. If the text goes astray, run with `--no-type` and paste the two commands yourself.
- Some makers (Xiaomi and similar) block `pm grant` and installs over ADB until an extra "USB debugging (Security settings)" switch is on. The script says so when a step is refused.
- Android TVs have no touch screen: the apps open, and the script's taps are sent over ADB and work there too, but the prompts you handle yourself (Tailscale sign-in, TailSocks sign-in) need a remote or keyboard.

## Installing only TailSocks

`immutable-install.sh` installs and configures TailSocks and nothing else. It is self-contained, so one line is enough (bash 4 or newer):

```bash
curl -fsSL https://raw.githubusercontent.com/marcusehunter/tailscale-termux/main/immutable-install.sh | bash
```

It asks for a folder (Enter takes the current one) and uses any `.apk` below it with `tailsocks` or `tailscaled` in its name, in any case. With several, it picks the build for the device's CPU, then the highest version number in the file name (a name without a number counts as oldest).

It then looks for devices announcing Wireless debugging and for port 5555, and offers a full port scan only if nothing is found. On each chosen device it installs TailSocks, allows its VPN, imports a settings profile (exit node, accept routes, peer relay on port 40000, Web UI, ByeDPI, start on boot), sets it as always-on VPN and prints the sign-in link.

Options go after `bash -s --`:

| Option | Effect |
|---|---|
| `/path/to/apks` | Use this folder without asking |
| `--target IP[:PORT]` | Use this device and skip discovery; may be repeated; port 5555 if left out |
| `--scan` | Also run the full port scan |
| `-h`, `--help` | Show the usage line |

```bash
curl -fsSL https://raw.githubusercontent.com/marcusehunter/tailscale-termux/main/immutable-install.sh | bash -s -- ~/apks --target 192.168.1.30:37123
```

`PEER_RELAY_PORT` (default 40000) and `UI_WAIT` (seconds to wait for a screen, default 25) can be set in front of `bash`, as in `| UI_WAIT=60 bash`. There is no uninstall option and no `reg` command.

The script contains its own copy of `remote-install.sh`, so a fix in one has to be made in the other.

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

Running `bash install.sh` again on a finished install only updates. `--full` repeats the whole setup and applies the settings at the top of `install.sh` over the saved ones. It leaves an existing SSH password alone.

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

## Device names

Tailscale names a device after the name Android reports, which on many phones is `localhost`. Left like that, every phone would sign in under the same name. So `install.sh` names each phone after its model, read from the phone itself (the same model name ADB shows), followed by `-termux`: `pixel-7-termux`, `sm-g991b-termux`. If another device in your tailnet already has that name, a number is added at the end: `pixel-7-termux-2`, then `-3`, and so on.

The `termux` in the name is on purpose: `remoteupdatepatch.sh` finds phones by it.

| What you want | How |
|---|---|
| Another ending | Change `HOSTNAME_SUFFIX` at the top of `install.sh` |
| A name of your own | `NODE_HOSTNAME=livingroom-termux bash install.sh` |
| Rename a phone that is already set up | In Termux: `tailscale-cli set --hostname=livingroom-termux` |

The name is chosen once, when the phone first signs in. Rerunning `install.sh` does not rename it.

## The SSH password

`install.sh` sets the SSH password to **`localhost`** without asking, so that setup needs no typing and every phone starts the same way. That password is public knowledge, so anyone on the same Wi-Fi who tries it can log in to the phone. Change it as soon as the phone is set up.

| Where | How |
|---|---|
| One phone | Run `passwd` in Termux |
| Every phone, from your computer | `python3 fleet-password-change.py` |
| Check on a phone | `node-update status` says whether it is still the default |

To choose the password during setup instead, set `SSH_PASSWORD=""` at the top of `install.sh`; it then asks. A password that is already set is never overwritten by the default, not even by `install.sh --full`.

**Changing the password on every phone:** `fleet-password-change.py` works like `fleet-update.py` (it needs that file next to it): it finds your phones, asks for the new password twice (not shown), and sets it on each one. Run `python3 fleet-update.py setup-keys` first: a phone must accept your SSH key, and its current password is `localhost`. It refuses `localhost` as the new password and, with `--yes`, skips its questions; `--only NAME` changes just one phone. The password is sent over SSH on standard input, never on a command line. For scripts, set the environment variable `FLEET_NEW_PASSWORD`.

The password is stored the way Termux's own `passwd` does it, so `passwd` and this script are interchangeable.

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
python3 fleet-update.py setup-keys   # once per phone; asks for its SSH password ("localhost" unless you changed it)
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
| `~/.termux/node/shizuku-start.sh`, `~/.termux/boot/10-shizuku` | Only with `--shizuku-boot`: start Shizuku-Next at boot through adb |
| `$PREFIX/var/service/node-autoupdate/` | Update scheduler service |
| `$PREFIX/bin/node-update` | The update command |
| `~/autostart-logs/` | Autostart logs |
| `~/.termux_authinfo` | The SSH password, as a hash (written by `passwd` or `fleet-password-change.py`) |
| `~/.tailscale/` | Tailscale state and SOCKS5 credentials (keep private) |
| `~/.config/termux-remote-install/` | On the host: settings and a copy of `remote-install.sh` for `reg` |

## Limitations

- **`remote-install.sh` has not been run against a real device or a real copy of these apps.** It was tested against a stand-in `adb` and a simulated phone screen. The screens in that simulation were written from the apps' source code (Droid-ify at 2026-10-23, Shizuku-Next at 2026-12-30, Obtainium at 2026-12-23, TailSocks at 2026-12-30), not from the running apps, because no Android emulator could run where it was built. The Device Owner choice and the other-language support were tested the same way only; neither Dhizuku nor Shizuku-Next's Dhizuku mode was run. So the labels it looks for, how a list opens and whether a dialog appears are my reading of the code; a real app can differ, and then that step is listed for you instead of done. Android versions and makers also differ in how they handle ADB installs, wake-up, typing and permission grants. The Shizuku start step depends on files Shizuku-Next creates, which I could not check either. The file chooser steps for the TailSocks profile import are my reading of TailSocks' code and of how Android's chooser usually looks; makers' choosers differ, and a chooser I cannot steer ends in the by-tapping fallback or a line for you. The same goes for the Termux boot script for Shizuku-Next and for the removal (`--uninstall`): both were tested against the stand-in `adb` (and, for the boot script, a stand-in Termux), never on a phone.
- **The Termux boot script for Shizuku-Next needs ADB over network to be on at boot.** If the phone closes that port after a restart, the script cannot start Shizuku-Next and only logs that it gave up.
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
