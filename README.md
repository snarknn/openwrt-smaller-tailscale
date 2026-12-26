# OpenWrt Smaller Tailscale

This project provides compact Tailscale builds for OpenWrt. The client and daemon
share a single executable to save space on the router.

> [!WARNING]
> Check that the build matches your router's architecture and that you have enough
> free space before installing. These builds come without warranty.

> [!NOTE]
> This project is not affiliated with Tailscale.

## Installation

### Quick install (recommended)

Before running the installer, ensure `curl` and CA certificates are installed using the command for your version.

OpenWRT 25.05+ (`apk`):

```sh
apk update && apk add curl ca-bundle ca-certificates
```

OpenWRT 24.10 and older (`opkg`):

```sh
opkg update && opkg install curl ca-bundle ca-certificates
```

Then install or update Tailscale:

```sh
sh <(curl -fsSL https://raw.githubusercontent.com/snarknn/openwrt-smaller-tailscale/main/install.sh)
```

This script will automatically:
- Download the latest compatible Tailscale build
- Install required dependencies
- Create the Tailscale interface and firewall zone if missing, enable forwarding between Tailscale and LAN in both directions, and allow Tailscale to forward traffic to WAN
- Start and enable Tailscale

Follow the prompts in the script to complete authentication.

### Keeping Tailscale across OpenWrt upgrades

The installer enables preservation by default, even when the installed version is current.
For an existing installation, run the following from the directory containing this script.
These commands work offline and leave the daemon running.

```sh
sh install.sh --enable-sysupgrade
sh install.sh --check-sysupgrade
```

The installer creates `/lib/upgrade/keep.d/openwrt-smaller-tailscale`. It includes itself,
the combined executable, both command links, the init script and boot links,
`/etc/config/tailscaled.state` and files in `/etc/tailscale`.
Keep settings enabled during sysupgrade. Treat backups as secrets because they contain node keys.
Allow room in RAM and the new overlay for the binary and settings. Check the actual backup
size on your device. Only reuse the binary on compatible firmware for the same architecture.

The local check inspects the current installation and `sysupgrade -l`. Once you have
a target image manifest from owut, check its package list too.

```sh
sh install.sh --check-sysupgrade firmware-manifest.json
```

The installer tries to install `kmod-tun` for the running kernel. The backup skips
the old kernel module because it may be incompatible with the new kernel.
When building with Attended Sysupgrade, include `kmod-tun` in the package list.
Without TUN support, the router may boot with working WAN but lose Tailscale access.
Run the manifest check manually before flashing. Neither LuCI nor owut invokes it automatically.

The target must include its own matching `kmod-tun` and must omit the conflicting
`tailscale` and `tailscaled` packages. The check expects an owut JSON response with a
`manifest` object. It cannot verify free space or prove connectivity after reboot.
Resolve any errors before flashing.

Run `sh install.sh --disable-sysupgrade` to remove only this project's keep list.
A normal installation recreates it. Use `sh install.sh --no-preserve` to install or
update and remove the list. OpenWrt may still preserve files under other backup rules.

### Updating the client

Downloads must match the SHA-256 digest in GitHub release metadata.
When replacing an existing working installation, the script keeps a temporary copy
for rollback until validation finishes. This does not undo package or UCI changes
or recover from a power loss. Validation requires a running client with a Tailscale IPv4 address.

With saved state and no explicit overrides, the installer skips `tailscale up` to
retain the current Headscale server and preferences, even after binary loss.

Run offline tests on Linux with `python3 -B -m unittest discover -s tests -v`.

### Custom login server

For initial enrollment with Headscale, set `TAILSCALE_LOGIN_SERVER` when running
the downloaded installer. Omit it on subsequent updates to keep existing preferences.

```sh
TAILSCALE_LOGIN_SERVER="https://headscale.example.com" sh install.sh
```

---

### Manual installation (advanced)

1. Update packages & Install required dependencies:

   > [!NOTE]
   > OpenWRT **25.05 and newer** use the `apk` package manager instead of `opkg`.
   > Use the commands for your version below.
   >
   > On 25.05+ the `iptables-nft` package may be unavailable (the default firewall
   > is `fw4`/nftables and user-space `iptables` was dropped). It is not required
   > here because Tailscale runs with `--netfilter-mode=off`; if `apk add` reports
   > it as unknown, you can omit it.

   **OpenWRT 25.05+ (apk):**

   ```sh
   apk update
   apk add kmod-tun iptables-nft
   ```

   **OpenWRT 24.10 and older (opkg):**

   ```sh
   opkg update
   opkg install kmod-tun iptables-nft
   ```

2. From your local machine, download the appropriate tarball from
   [Releases](https://github.com/snarknn/openwrt-smaller-tailscale/releases), then copy it to `/tmp` on the router.

   ```sh
   scp -O tailscale_<version>_<arch>.tar.gz root@192.168.1.1:/tmp/tailscale.tar.gz
   ```

3. On the router, extract it to root:

   ```sh
   tar x -zvC / -f /tmp/tailscale.tar.gz
   ```

4. Start Tailscale:

   ```sh
   /etc/init.d/tailscale start
   tailscale up --accept-dns=false --netfilter-mode=off

   # For headscale, add your control server URL:
   # tailscale up --accept-dns=false --netfilter-mode=off --login-server=https://headscale.example.com
   ```

5. Enable on boot:

   ```sh
   /etc/init.d/tailscale enable
   ls /etc/rc.d/S*tailscale*  # should show an entry
   ```

#### Configure the interface and firewall in LuCI

Skip this section if you used the quick installer. For a manual installation,
follow these steps to reproduce the installer's default network settings.

1. Open **Network > Interfaces > Add new interface**. Name the interface
   `tailscale`, choose **Unmanaged** as the protocol and select `tailscale0`
   as the device. Save the interface.

2. Open **Network > Firewall > Zones** and click **Add**. Use these settings.

   | Setting | Value |
   | --- | --- |
   | Name | `tailscale` |
   | Covered networks | `tailscale` |
   | Input, Output, Forward | `ACCEPT` |
   | Masquerading | Enabled |
   | MSS clamping | Enabled |
   | Allow forward to destination zones | `lan`, `wan` |
   | Allow forward from source zones | `lan` |

3. Review the forwarding rules and click **Save & Apply**. Leave the source zones
   empty if LAN devices should not initiate connections to Tailscale devices.
   The installer enables WAN forwarding by default. Exit node advertising is a separate step.

See the [OpenWrt Tailscale guide](https://openwrt.org/docs/guide-user/services/vpn/tailscale/start#initial_setup)
for more details.

## Optional route advertising after installation

The installer ignores the former `TAILSCALE_ADVERTISE_ROUTE` variable. If you used it
in automation, run `tailscale set` after enrollment. Skip this step to keep existing routes.
Supply the complete list of subnets you want to advertise, replacing the example ranges.

```sh
tailscale set --advertise-routes=192.168.77.0/24,10.0.0.0/24
```

To advertise the router as an exit node, run this separately.

```sh
tailscale set --advertise-exit-node
```

Check IP forwarding and approve the advertised routes on the control server if required.
