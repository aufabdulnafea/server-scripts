# server-scripts

`setup.sh` hardens a fresh server and can install Docker, Traefik, a Cloudflare tunnel and Arcane. It asks for its settings first and changes nothing until you confirm the summary, apart from installing `curl` and `ssh-keygen` if they are missing.

## Requirements

- Debian 12+, Ubuntu 22.04+, Raspberry Pi OS, or a derivative of these, running systemd
- Root access and an interactive terminal
- An SSH public key: password logins are turned off
- For the Cloudflare tunnel: a 64-bit system (amd64 or arm64)

## Usage

```sh
curl -fsSLO https://raw.githubusercontent.com/aufabdulnafea/server-scripts/main/setup.sh
chmod +x setup.sh
sudo ./setup.sh
```

The SSH port is always opened. List any other inbound ports as arguments; the protocol defaults to tcp:

```sh
sudo ./setup.sh 8080 51820/udp
```

Traefik without the tunnel opens 80 and 443 by itself.

**Keep your session open when the setup finishes.** Check in a second terminal that you can log in as the admin user and that `sudo -v` works.

The log is in `/var/log/server-setup.log`.

## What it does

Always:

- Creates an admin user with sudo and your SSH key
- Allows SSH logins by key only, and none as root
- Enables the `ufw` firewall
- Configures automatic upgrades

Optional extras:

| Extra | Description |
| --- | --- |
| `fail2ban` | Bans IPs after repeated failed SSH logins (on by default) |
| `sysctl` | Kernel and network hardening (on by default) |
| `docker` | Docker Engine; published ports listen on `127.0.0.1` by default |
| `swap` | Swap file of the size you choose |
| `arcane` | Arcane, a Docker web interface reachable only through Tailscale |
| `traefik` | Reverse proxy with HTTPS for your apps |
| `tunnel` | Cloudflare tunnel to Traefik, without open web ports |

`arcane` and `traefik` also install Docker, and `tunnel` also installs Traefik.

## Publish an app with Traefik

[`examples/compose.yaml`](examples/compose.yaml) runs a small test app behind the Traefik that `setup.sh` installs. It works with and without the Cloudflare tunnel.

1. Point the hostname to the server:
   - **Without the tunnel:** create a DNS record to the server's IP address. Do this before you start the app, or Let's Encrypt cannot issue its certificate.
   - **With the tunnel:** in the Cloudflare dashboard, add the hostname to the tunnel with the service `http://traefik:80`.
2. Start the app on the server, with your own hostname:

   ```sh
   mkdir whoami && cd whoami
   curl -fsSLO https://raw.githubusercontent.com/aufabdulnafea/server-scripts/main/examples/compose.yaml
   echo "DOMAIN=app.example.com" > .env
   sudo docker compose up -d
   ```

3. Open `https://app.example.com`. The page shows the details of your request.

To publish your own app, change these parts of the example:

- `image`
- The router and service name `whoami` in the labels, which must be unique on the server
- `loadbalancer.server.port`, the port the app listens on inside the container

Do not add `ports`: Traefik reaches the app through the `traefik` network. If the app has a database, give the two a separate network and keep the database off the `traefik` network.

If the page does not load, check the Traefik log:

```sh
sudo docker compose --project-directory /opt/traefik logs traefik
```

### Build on push with Arcane

[`examples/build`](examples/build) has its own Dockerfile. Use it to test that Arcane builds and redeploys an app after a push:

1. Point a hostname to the server, as above.
2. In Arcane, add this repository (or your fork) as a Git repository, then add a Git sync:
   - **Compose File Path:** `examples/build/compose.yaml`
   - **Sync Files:** on. Without it, Arcane copies only the compose file and the build has no Dockerfile.
   - **Redeploy After Sync:** Always
   - **Auto Sync:** on, with a sync interval of 1 minute for the test
   - **Environment Variables:** `DOMAIN=build.example.com`, with your own hostname
3. Run the sync and open the hostname. The page shows when the image was built.
4. Change the heading in `index.html` and push. After the next sync, the page shows the new heading and build time.

Arcane checks the repository at the sync interval. A GitHub webhook cannot reach it, because Arcane is available only through Tailscale.

## Files on the server

| Path | Content |
| --- | --- |
| `/opt/traefik` | Compose file of Traefik and the tunnel, and the tunnel token in `.env` |
| `/opt/arcane` | Compose file of Arcane, and its encryption key in `.env` |
| `/opt/docker` | Projects managed by Arcane |

Running the setup again rewrites the Traefik and Arcane compose files if you select those extras. The previous version is kept as `compose.yaml.bak`.
