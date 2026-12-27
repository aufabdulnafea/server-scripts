#!/usr/bin/env bash
# Harden a fresh Ubuntu server (22.04 or newer). Asks for its settings, then applies them.
#
# Usage: sudo ./setup.sh [PORT[/tcp|/udp]]...
#   The SSH port is always opened. List any other inbound ports; the protocol defaults to tcp.
#   Example: sudo ./setup.sh 80 443 51820/udp
#   Selecting Traefik without the Cloudflare tunnel opens 80 and 443 for you.
set -euo pipefail

arcane_image=ghcr.io/getarcaneapp/manager:v3.5.0
traefik_image=traefik:v3.8.3
cloudflared_image=cloudflare/cloudflared:2026.12.2
socket_proxy_image=tecnativa/docker-socket-proxy:v0.5.0

die() { echo "ERROR: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }
warnings=()
warn() { warnings+=("$*"); }

# whiptail draws on stdout and answers on stderr, so swap the two.
ask() { whiptail --title "Server setup" "$@" 3>&1 1>&2 2>&3 || die "Cancelled. Nothing was changed."; }
say() { whiptail --title "Server setup" --msgbox "$1" 10 70; }

apt_get() { DEBIAN_FRONTEND=noninteractive apt-get -y -o DPkg::Lock::Timeout=300 "$@"; }

# --- Checks ------------------------------------------------------------------

[[ ${1:-} == -h || ${1:-} == --help ]] && { sed -n '2,7s/^# \{0,1\}//p' "$0"; exit 0; }

ports=()
for arg in "$@"; do
  if [[ ! $arg =~ ^([1-9][0-9]{0,4})(/(tcp|udp))?$ ]] || ((BASH_REMATCH[1] > 65535)); then
    die "Invalid port '$arg'. Use for example 443 or 51820/udp."
  fi
  ports+=("${BASH_REMATCH[1]}/${BASH_REMATCH[3]:-tcp}")
done

((EUID == 0)) || die "Run this script as root, for example with sudo."
[[ -t 0 && -t 1 ]] || die "This script asks questions, so run it in a terminal and not through a pipe."
# shellcheck source=/dev/null
. /etc/os-release
[[ $ID == ubuntu ]] || die "This script supports Ubuntu only."
dpkg --compare-versions "$VERSION_ID" ge 22.04 || die "Ubuntu 22.04 or newer is required."

if ! command -v whiptail >/dev/null || ! command -v ssh-keygen >/dev/null; then
  apt_get update
  apt_get install whiptail openssh-client
fi

# --- Questions ---------------------------------------------------------------

# Only plain key lines: cloud images put a forced command that blocks login on root's keys.
plain_keys() { grep -E '^(ssh-|ecdsa-|sk-)' "$1" 2>/dev/null || true; }
valid_keys() { [[ -n $1 ]] && ssh-keygen -lf - <<<"$1" >/dev/null 2>&1; }

while :; do
  admin=$(ask --inputbox "Name of the admin user (created if missing):" 9 70 "${admin:-admin}")
  if [[ ! $admin =~ ^[a-z][a-z0-9_-]{0,31}$ ]]; then
    say "Use lowercase letters, digits, - and _, starting with a letter."
  elif uid=$(id -u "$admin" 2>/dev/null) && ((uid < 1000)); then
    say "'$admin' is a system account. Choose another name."
  elif ! id "$admin" >/dev/null 2>&1 && getent group "$admin" >/dev/null; then
    say "A group named '$admin' already exists. Choose another name."
  else
    break
  fi
done

password=
if [[ $(passwd -S "$admin" 2>/dev/null | awk '{print $2}') != P ]]; then
  while :; do
    password=$(ask --passwordbox "Password for '$admin' (used for sudo, at least 12 characters):" 9 70)
    ((${#password} >= 12)) || { say "The password needs at least 12 characters."; continue; }
    repeat=$(ask --passwordbox "Repeat the password:" 9 70)
    [[ $password == "$repeat" ]] && break
    say "The passwords do not match."
  done
fi

keys=$(plain_keys /root/.ssh/authorized_keys)
key_source="copied from root"
if ! valid_keys "$keys"; then
  key_source="pasted"
  while :; do
    keys=$(ask --inputbox "Root has no usable SSH key. Paste the public key for '$admin':" 10 78)
    [[ $keys == "$(plain_keys <(echo "$keys"))" ]] && valid_keys "$keys" && break
    say "That is not a valid SSH public key. It should start with, for example, ssh-ed25519."
  done
fi

upgrades=$(ask --default-item 1 --menu "Automatic upgrades:" 12 74 3 \
  1 "Security updates, reboot at 04:00 when needed (default)" \
  2 "Security updates, never reboot" \
  3 "All updates, reboot at 04:00 when needed")

extras=$(ask --separate-output --checklist "Extras (space toggles, enter confirms):" 16 74 7 \
  fail2ban "Ban IPs after repeated failed SSH logins" ON \
  sysctl "Kernel and network hardening" ON \
  docker "Docker Engine from Docker's repository" OFF \
  swap "Swap file (you choose the size)" OFF \
  arcane "Arcane, reachable only through Tailscale" OFF \
  traefik "Traefik reverse proxy with HTTPS for your apps" OFF \
  tunnel "Cloudflare tunnel to Traefik, no open web ports" OFF)
wants() { grep -qx "$1" <<<"$extras"; }
if wants tunnel && ! wants traefik; then extras+=$'\ntraefik'; fi
if { wants arcane || wants traefik; } && ! wants docker; then extras+=$'\ndocker'; fi
if { wants arcane || wants traefik; } && command -v docker >/dev/null && ! docker compose version >/dev/null 2>&1; then
  die "Docker is installed without the compose plugin, which Arcane and Traefik need. Nothing was changed."
fi

tunnel_token=
acme_email=
if wants tunnel; then
  while :; do
    # The dashboard shows the token inside an install command, so accept the whole command.
    answer=$(ask --passwordbox "Cloudflare tunnel token (Zero Trust dashboard, Networks, Tunnels, Create a tunnel):" 10 74)
    [[ $answer =~ eyJ[A-Za-z0-9+/=_-]{50,} ]] && { tunnel_token=${BASH_REMATCH[0]}; break; }
    say "That does not contain a tunnel token. It is a long text that starts with eyJ."
  done
elif wants traefik; then
  while :; do
    acme_email=$(ask --inputbox "Email address for the Let's Encrypt account:" 9 70 "$acme_email")
    [[ $acme_email =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] && break
    say "That is not a valid email address."
  done
  ports+=(80/tcp 443/tcp)
fi

swap_gb=
if wants swap; then
  if [[ -n $(swapon --show --noheadings) || -e /swapfile ]]; then
    warn "Swap or /swapfile already exists, so no swap file was created."
  else
    free_gb=$(df --output=avail -BG / | tail -n 1 | tr -dc 0-9)
    while :; do
      swap_gb=$(ask --inputbox "Swap file size in GB ($free_gb GB free on disk):" 9 70 "${swap_gb:-2}")
      [[ $swap_gb =~ ^[1-9][0-9]{0,3}$ ]] && ((swap_gb < free_gb)) && break
      say "Enter a whole number of GB that is smaller than the free space ($free_gb GB)."
    done
  fi
fi

upgrade_names=([1]="security, reboot at 04:00" [2]="security, no reboot" [3]="all, reboot at 04:00")
whiptail --title "Server setup" --yesno "Apply these settings?

Admin user:  $admin
SSH key:     $key_source
SSH:         key login only, no root login
Open ports:  SSH ${ports[*]}
Upgrades:    ${upgrade_names[$upgrades]}
Extras:      $(tr '\n' ' ' <<<"$extras")${swap_gb:+(swap: $swap_gb GB)}" 18 74 || die "Cancelled. Nothing was changed."

# --- Apply -------------------------------------------------------------------

trap 'echo "ERROR: setup stopped at line $LINENO. Keep this session open, fix the cause and run it again." >&2' ERR

step "Installing packages"
if command -v cloud-init >/dev/null; then
  cloud-init status --wait >/dev/null || true # first-boot setup may still hold the apt lock
fi
packages=(openssh-server sudo ufw unattended-upgrades ca-certificates curl)
if wants fail2ban; then packages+=(fail2ban python3-systemd); fi
apt_get update
apt_get install "${packages[@]}"

step "Creating admin user $admin"
id "$admin" >/dev/null 2>&1 || adduser --disabled-password --gecos "" "$admin"
[[ -z $password ]] || chpasswd <<<"$admin:$password"
usermod -aG sudo "$admin"
home=$(getent passwd "$admin" | cut -d: -f6)
group=$(id -gn "$admin")
install -d -m 700 -o "$admin" -g "$group" "$home/.ssh"
auth_keys=$home/.ssh/authorized_keys
touch "$auth_keys"
while read -r key; do
  grep -qxF -- "$key" "$auth_keys" || printf '\n%s\n' "$key" >>"$auth_keys"
done <<<"$keys"
chown "$admin:$group" "$auth_keys"
chmod 600 "$auth_keys"
if grep -q NOPASSWD <<<"$(sudo -l -U "$admin")"; then
  warn "'$admin' can use sudo without a password because of an existing rule in /etc/sudoers.d."
fi

step "Hardening SSH"
# sshd keeps the first value it reads, so 00- wins over cloud-init's 50- file.
sshd_conf=/etc/ssh/sshd_config.d/00-hardening.conf
cat >"$sshd_conf" <<'EOF'
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
X11Forwarding no
LoginGraceTime 30
EOF
mkdir -p /run/sshd # missing until sshd first starts, and sshd -T needs it
effective=$(sshd -T -C user=root,host=localhost,addr=127.0.0.1) || { rm "$sshd_conf"; die "The sshd configuration is invalid."; }
for setting in "permitrootlogin no" "passwordauthentication no" "kbdinteractiveauthentication no" "pubkeyauthentication yes"; do
  grep -qx "$setting" <<<"$effective" || { rm "$sshd_conf"; die "/etc/ssh/sshd_config overrides '$setting'. Remove that line first."; }
done
mapfile -t ssh_ports < <(awk '$1 == "port" {print $2}' <<<"$effective")

step "Configuring the firewall"
ufw default deny incoming
ufw default allow outgoing
for port in "${ssh_ports[@]/%//tcp}" "${ports[@]}"; do ufw allow "$port"; done
ufw --force enable
systemctl enable ufw
# Does nothing if socket activation has not started sshd yet; the next login reads the new file.
systemctl try-reload-or-restart ssh

if wants sysctl; then
  step "Hardening the kernel"
  # IP forwarding is left alone because Docker needs it.
  cat >/etc/sysctl.d/99-hardening.conf <<'EOF'
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0
net.ipv4.tcp_syncookies = 1
net.core.bpf_jit_harden = 2
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.yama.ptrace_scope = 1
fs.protected_fifos = 2
fs.protected_regular = 2
EOF
  sysctl -e -p /etc/sysctl.d/99-hardening.conf
fi

if wants fail2ban; then
  step "Configuring fail2ban"
  cat >/etc/fail2ban/jail.d/sshd.local <<EOF
[sshd]
enabled = true
backend = systemd
journalmatch = _SYSTEMD_UNIT=ssh.service
port = $(IFS=,; echo "${ssh_ports[*]}")
maxretry = 5
findtime = 10m
bantime = 1h
EOF
  systemctl enable fail2ban
  systemctl restart fail2ban
fi

if [[ -n $swap_gb ]]; then
  step "Creating a $swap_gb GB swap file"
  install -m 600 /dev/null /swapfile
  if fallocate -l "${swap_gb}G" /swapfile && mkswap /swapfile && swapon /swapfile; then
    echo '/swapfile none swap sw 0 0' >>/etc/fstab
  else
    rm /swapfile
    warn "The swap file could not be enabled and was removed. Container-based servers often do not allow swap."
  fi
fi

if wants docker; then
  if command -v docker >/dev/null; then
    warn "Docker was already installed, so it and its configuration were left alone."
  else
    step "Installing Docker"
    install -d -m 755 /etc/apt/keyrings /etc/docker
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod 644 /etc/apt/keyrings/docker.asc
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $VERSION_CODENAME stable" \
      >/etc/apt/sources.list.d/docker.list
    # Published ports bypass ufw. "ip" covers the default bridge, the other option covers new networks.
    if [[ -e /etc/docker/daemon.json ]]; then
      warn "/etc/docker/daemon.json already existed and was kept. Published ports may be public."
    else
      cat >/etc/docker/daemon.json <<'EOF'
{
  "ip": "127.0.0.1",
  "default-network-opts": {
    "bridge": { "com.docker.network.bridge.host_binding_ipv4": "127.0.0.1" }
  }
}
EOF
    fi
    apt_get update
    apt_get install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    warn "Docker ports listen on 127.0.0.1 by default. Publishing with an explicit address such as 0.0.0.0:80:80 bypasses the firewall."
    warn "Docker itself is not upgraded automatically. Upgrade it with apt."
  fi
fi

step "Configuring automatic upgrades and installing the first batch"
cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
# Ubuntu's own 50unattended-upgrades already allows the security updates.
{
  if ((upgrades == 3)); then
    # shellcheck disable=SC2016 # apt expands these, not the shell
    echo 'Unattended-Upgrade::Allowed-Origins { "${distro_id}:${distro_codename}-updates"; };'
  fi
  if ((upgrades == 2)); then
    echo 'Unattended-Upgrade::Automatic-Reboot "false";'
  else
    echo 'Unattended-Upgrade::Automatic-Reboot "true";'
    echo 'Unattended-Upgrade::Automatic-Reboot-Time "04:00";'
  fi
} >/etc/apt/apt.conf.d/52unattended-upgrades-local
systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
unattended-upgrade || warn "The first upgrade run failed. See /var/log/unattended-upgrades/."
if ((upgrades == 2)) && [[ -e /var/run/reboot-required ]]; then
  warn "A reboot is needed to finish the upgrades."
fi

# Keeps a copy of a compose file that you may have edited since the last run.
backup() { [[ ! -e $1 ]] || cp -p "$1" "$1.bak"; }

if wants traefik; then
  step "Starting Traefik"
  install -d -m 700 /opt/traefik
  backup /opt/traefik/compose.yaml
  {
    cat <<EOF
name: traefik
services:
  # Lets Traefik read container information without control over Docker.
  socket-proxy:
    image: $socket_proxy_image
    restart: unless-stopped
    security_opt: ["no-new-privileges:true"]
    environment:
      CONTAINERS: 1
    volumes: ["/var/run/docker.sock:/var/run/docker.sock:ro"]
    networks: [socket]
  traefik:
    image: $traefik_image
    restart: unless-stopped
    security_opt: ["no-new-privileges:true"]
    depends_on: [socket-proxy]
    command:
      - --providers.docker.endpoint=tcp://socket-proxy:2375
      - --providers.docker.exposedbydefault=false
      - --providers.docker.network=traefik
      - --entrypoints.web.address=:80
EOF
    if wants tunnel; then
      cat <<EOF
      # Keeps the https scheme that cloudflared reports. Port 80 is reachable from containers only.
      - --entrypoints.web.forwardedheaders.insecure=true
    networks: [socket, traefik, tunnel]
  cloudflared:
    image: $cloudflared_image
    restart: unless-stopped
    security_opt: ["no-new-privileges:true"]
    command: tunnel --no-autoupdate run
    environment:
      TUNNEL_TOKEN: \${TUNNEL_TOKEN}
    networks: [tunnel]
networks:
  tunnel:
EOF
    else
      cat <<EOF
      - --entrypoints.web.http.redirections.entrypoint.to=websecure
      - --entrypoints.websecure.address=:443
      - --entrypoints.websecure.asdefault=true
      - --entrypoints.websecure.http.tls.certresolver=letsencrypt
      - --certificatesresolvers.letsencrypt.acme.httpchallenge.entrypoint=web
      - --certificatesresolvers.letsencrypt.acme.email=$acme_email
      - --certificatesresolvers.letsencrypt.acme.storage=/acme/acme.json
    volumes: ["acme:/acme"]
    networks: [socket, traefik]
    ports:
      - "0.0.0.0:80:80"
      - "0.0.0.0:443:443"
EOF
      if [[ -e /proc/net/if_inet6 ]]; then
        printf '      - "[::]:%s:%s"\n' 80 80 443 443
      fi
      cat <<EOF
volumes:
  acme:
networks:
EOF
    fi
    cat <<EOF
  socket:
    internal: true
  traefik:
    name: traefik
EOF
  } >/opt/traefik/compose.yaml
  install -m 600 /dev/null /opt/traefik/.env
  if wants tunnel; then
    echo "TUNNEL_TOKEN=$tunnel_token" >/opt/traefik/.env
    warn "In the Cloudflare dashboard, check that the tunnel is healthy and point each hostname to http://traefik:80."
  else
    warn "Point each app's domain to this server before you start the app, or Let's Encrypt cannot issue its certificate."
  fi
  docker compose --project-directory /opt/traefik up -d --remove-orphans
  warn "To publish an app, attach it to the external network 'traefik' and add the labels traefik.enable=true and traefik.http.routers.NAME.rule=Host(\`app.example.com\`)."
fi

if wants arcane; then
  step "Connecting Tailscale"
  curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/$VERSION_CODENAME.noarmor.gpg" -o /usr/share/keyrings/tailscale-archive-keyring.gpg
  curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/$VERSION_CODENAME.tailscale-keyring.list" -o /etc/apt/sources.list.d/tailscale.list
  apt_get update
  apt_get install tailscale
  if ! tailscale status >/dev/null 2>&1; then
    echo "Open the link below in your browser and approve this server. Setup continues after that."
    tailscale up
  fi
  ts_name=$(tailscale status --json | python3 -c 'import json, sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')
  [[ -n $ts_name ]] || die "This server has no Tailscale DNS name. Enable MagicDNS in the Tailscale admin console and run setup again."
  # Not 443: Docker would send that to Traefik when Traefik publishes it on all addresses.
  arcane_url=https://$ts_name:8443

  step "Starting Arcane"
  install -d -m 700 /opt/arcane
  # 65532 is Arcane's built-in user. Sharing the admin's UID would give that account root without a password.
  install -d -m 750 -o 65532 -g 65532 /opt/docker
  # Never replaced: Arcane cannot read its stored secrets without the original key.
  [[ -s /opt/arcane/.env ]] || (umask 077; echo "ARCANE_ENCRYPTION_KEY=$(openssl rand -hex 32)" >/opt/arcane/.env)
  backup /opt/arcane/compose.yaml
  cat >/opt/arcane/compose.yaml <<EOF
name: arcane
services:
  arcane:
    image: $arcane_image
    container_name: arcane
    restart: unless-stopped
    cgroup: host
    ports: ["127.0.0.1:3552:3552"]
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - arcane-data:/app/data
      - /opt/docker:/opt/docker
    environment:
      ARCANE_APP_URL: $arcane_url
      ARCANE_ENCRYPTION_KEY: \${ARCANE_ENCRYPTION_KEY}
      ARCANE_PROJECTS_DIRECTORY: /opt/docker
    healthcheck:
      test: ["CMD", "./arcane", "health", "--timeout", "2s"]
      interval: 10s
      timeout: 3s
      retries: 5
      start_period: 15s
volumes:
  arcane-data:
EOF
  docker compose --project-directory /opt/arcane up -d --wait
  echo "If Tailscale prints a link now, open it to enable HTTPS for your network."
  tailscale serve --bg --https=8443 http://127.0.0.1:3552
  warn "Arcane: $arcane_url (Tailscale only). User 'arcane', first password: sudo docker cp arcane:/app/data/initial-admin-password - | tar xO"
  warn "Tailscale lets every device that your tailnet policy allows reach all ports on this server, regardless of the firewall."
  warn "Tailscale is not upgraded automatically. Upgrade it with apt."
fi

step "Done"
for warning in "${warnings[@]}"; do echo "NOTE: $warning"; done
echo "Keep this session open. In a second terminal, check that this works: ssh -p ${ssh_ports[0]} $admin@SERVER, then sudo -v"
