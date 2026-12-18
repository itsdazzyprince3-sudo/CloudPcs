# CloudPcs — self-hosted Android browser session

This project starts an Android 14 emulator on **your own Linux host** and makes its noVNC browser screen reachable through a Cloudflare Quick Tunnel protected by a generated username and password. GitHub stores the files; GitHub does not provide the running phone or its compute. **Tailscale and router port forwarding are not required.**

The launcher uses the third-party [`budtmo/docker-android`](https://github.com/budtmo/docker-android) Play Store image. It does not install bots, macros, anti-idle behavior, or game anti-cheat bypasses.

## Before starting

Your host needs Docker Engine, an x86_64 CPU, working hardware virtualization with `/dev/kvm`, internet access, and enough free RAM and disk. The upstream emulator project documents Ubuntu; other Linux distributions may work but are not verified here. 8 GiB RAM and 12 GiB or more free Docker storage are preferable. The launcher checks the essentials and warns when resources look low.

The launcher runs three containers: Android, a Caddy login proxy, and `cloudflared`. The proxy and emulator do not publish host ports. `cloudflared` makes an outbound connection to Cloudflare, so you do not need to open a router or VPS firewall port. OpenSSL is needed to generate the login.

## Start with one command

On the Linux host, paste:

```bash
git clone --depth 1 https://github.com/itsdazzyprince3-sudo/CloudPcs.git && cd CloudPcs && sudo bash ./cloud-phone.sh start
```

The first start downloads several container images and can take a while. The script prints a temporary `https://…trycloudflare.com` URL and a randomly generated login. Open the URL in your phone's browser and enter that login. The same credentials are stored in `/etc/cloud-phone/credentials` with root-only permissions. The password is shown only when generated; retrieve it later with `sudo bash ./cloud-phone.sh credentials`.

## Important internet-access warning

The tunnel URL is **publicly reachable**. The generated login protects the emulator screen, but anyone who obtains both the URL and credentials can control the Android session. Do not share them. Cloudflare is in the network path. The script does not expose port 6080 or any other host port directly.

Cloudflare Quick Tunnels are for testing/development, have no uptime guarantee, and their hostname changes when a new tunnel is created (including after stopping/restarting it). Keep the URL and login private. For a persistent hostname or stronger centralized access controls, set up a named Cloudflare Tunnel and an access policy with your own Cloudflare account/domain; that is not configured by this one-command project.

## Manage it

Run these from the cloned project directory:

```bash
sudo bash ./cloud-phone.sh status
sudo bash ./cloud-phone.sh stop
sudo bash ./cloud-phone.sh start
sudo bash ./cloud-phone.sh logs tunnel
sudo bash ./cloud-phone.sh logs android
sudo bash ./cloud-phone.sh logs auth
sudo bash ./cloud-phone.sh credentials
```

`stop` keeps the Android data and login. A later `start` reuses them but creates a new Quick Tunnel URL. Android data is stored in Docker volume `cloud-phone-data`.

The launcher uses upstream rolling image tags and downloads them when they are not already cached. To refresh the images manually, pull the tags and remove only the containers, then start again; the Android data volume and login files are retained:

```bash
sudo docker pull budtmo/docker-android:emulator_playstore_14.0
sudo docker pull caddy:2-alpine
sudo docker pull cloudflare/cloudflared:latest
sudo docker rm -f cloud-phone-tunnel cloud-phone-auth cloud-phone
sudo bash ./cloud-phone.sh start
```

To remove just the containers while retaining Android data and credentials, run:

```bash
sudo docker rm -f cloud-phone-tunnel cloud-phone-auth cloud-phone
```

To permanently erase everything, also remove Docker volume `cloud-phone-data`, network `cloud-phone-net`, and directory `/etc/cloud-phone`. This deletes the emulator's saved data and login.

## Important limitations

This is a generic Android emulator, not a physical or certified phone. Roblox may be unavailable, may refuse to sign in or run, may detect/block an emulator, or may disconnect an idle session. Roblox compatibility is untested and not promised. This project does not automate gameplay or defeat idle/anti-cheat systems.

A Linux VPS without nested virtualization or `/dev/kvm` will fail preflight. GitHub Actions and GitHub Pages cannot replace that missing hardware. Quick Tunnels are temporary development access, not a production hosting service.

## Troubleshooting

- **`/dev/kvm` missing:** enable virtualization in the host BIOS/provider settings. On a VM/VPS, the provider must expose nested virtualization. The upstream project suggests checking KVM with `kvm-ok` on Ubuntu.
- **Volume name already exists:** the launcher refuses to use an unrecognized `cloud-phone-data` volume and leaves it untouched. Inspect/backup it before renaming or removing anything.
- **No tunnel URL:** run `sudo bash ./cloud-phone.sh logs tunnel` and check that the host has outbound internet access.
- **Login prompt repeats or screen does not load:** confirm the credentials with `sudo bash ./cloud-phone.sh credentials`; inspect `sudo bash ./cloud-phone.sh logs auth` and `sudo bash ./cloud-phone.sh logs android`.
- **Slow or black screen:** check host RAM/CPU and GPU configuration. The launcher deliberately does not enable special host-GPU rendering because it can cause a black noVNC screen on some setups.

## Upstream references

- [Docker-Android](https://github.com/budtmo/docker-android)
- [Docker-Android Android 14 Play Store image and quick start](https://github.com/budtmo/docker-android#list-of-docker-images)
- [Docker-Android data persistence](https://github.com/budtmo/docker-android#persisting-data)
- [Cloudflare Quick Tunnels](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/do-more-with-tunnels/trycloudflare/)
- [Caddy `basic_auth`](https://caddyserver.com/docs/caddyfile/directives/basic_auth)
