#!/bin/bash
set -ouex pipefail

# Copy system_files/ from the repo into /
cp -avf /ctx/system_files/. /

### ----------------------------------------------------------------------------
### Retry helper for transient network and HTTP 429 errors
### ----------------------------------------------------------------------------

retry() {
    local n=0
    until "$@"; do
        n=$((n+1))
        if [ "$n" -ge 3 ]; then
            echo "ERROR: failed after $n attempts: $*" >&2
            return 1
        fi
        echo "Attempt $n failed, retrying in $((n*30))s..."
        sleep $((n*30))
    done
}

### ----------------------------------------------------------------------------
### /opt is a symlink to /var/opt on ostree. Use a real /opt for the RPM
### installs, then move the files into the image and restore the link.
### ----------------------------------------------------------------------------

if [ -L /opt ]; then
    rm -f /opt
    mkdir /opt
fi

### ----------------------------------------------------------------------------
### System packages (CLI tools, libraries, services)
### ----------------------------------------------------------------------------

dnf5 install -y \
  pam-u2f \
  rclone \
  hardinfo2 \
  net-tools \
  plocate \
  tpm2-tools \
  fuse-libs \
  v4l-utils \
  pcsc-lite \
  bzip2 \
  gcc \
  make
dnf5 clean all

systemctl enable pcscd.socket
systemctl enable plocate-updatedb.timer

### ----------------------------------------------------------------------------
### Cisco Secure Client (RPMs from /ctx/rpms, copied in by the Containerfile)
### Posture RPM is downloaded from the GitHub release (too big for rpms/)
### Asset is found via the public release page (the API returns 403 on shared runners)
### vpn-cli is excluded: it conflicts with the core vpn package
### vpn must install first: iseposture's pre-install check requires it
### ----------------------------------------------------------------------------

POSTURE_REPO="https://github.com/nsaldanh6327/aurora-corp-poc"
POSTURE_TAG="posture-5.1.20.333"
# sed -n '1p' reads all input (unlike head -1), so grep never gets SIGPIPE under pipefail
POSTURE_PATH="$(curl -fsSL --retry 3 --retry-delay 30 "$POSTURE_REPO/releases/expanded_assets/$POSTURE_TAG" \
    | grep -o "href=\"/nsaldanh6327/aurora-corp-poc/releases/download/$POSTURE_TAG/[^\"]*\.rpm\"" \
    | sed -E 's/^href="//; s/"$//' \
    | sed -n '1p')"
[ -n "$POSTURE_PATH" ] || { echo "ERROR: no .rpm asset found in release $POSTURE_TAG" >&2; exit 1; }
POSTURE_URL="https://github.com$POSTURE_PATH"
echo "Posture RPM: $POSTURE_URL"

POSTURE_DIR=/tmp/posture
mkdir -p "$POSTURE_DIR"
retry curl -fL --retry 3 -o "$POSTURE_DIR/cisco-secure-client-posture.rpm" "$POSTURE_URL"

shopt -s nullglob
VPN_RPMS=()
OTHER_RPMS=()
for rpm in /ctx/rpms/*.rpm "$POSTURE_DIR"/*.rpm; do
    name="$(basename "$rpm")"
    case "$name" in
        cisco-secure-client-vpn-cli-*) echo "Skipping $name (conflicts with vpn)" ;;
        cisco-secure-client-vpn-[0-9]*) VPN_RPMS+=("$rpm") ;;
        cisco-secure-client-*) OTHER_RPMS+=("$rpm") ;;
    esac
done
shopt -u nullglob

if [ "${#VPN_RPMS[@]}" -ne 1 ]; then
    echo "ERROR: expected exactly one cisco-secure-client-vpn RPM, found ${#VPN_RPMS[@]}" >&2
    exit 1
fi

# WebKitGTK and AppIndicator libraries for Cisco SSO/posture UI
dnf5 install -y webkit2gtk4.1 libappindicator-gtk3

dnf5 install -y "${VPN_RPMS[@]}"
if [ "${#OTHER_RPMS[@]}" -gt 0 ]; then
    dnf5 install -y "${OTHER_RPMS[@]}"
fi
rm -rf "$POSTURE_DIR"

rpm -qa | grep -i cisco
systemctl enable vpnagentd.service

### ----------------------------------------------------------------------------
### Cisco Secure Client Posture Daemon (ciscod.service) systemd override
### ----------------------------------------------------------------------------

systemctl enable ciscod.service

mkdir -p /usr/lib/systemd/system/ciscod.service.d
cat > /usr/lib/systemd/system/ciscod.service.d/override.conf <<'EOF'
[Unit]
After=systemd-tmpfiles-setup.service vpnagentd.service
Wants=systemd-tmpfiles-setup.service vpnagentd.service

[Service]
Type=simple
ExecStart=
ExecStart=/usr/bin/script -q -c "/opt/cisco/secureclient/securefirewallposture/bin/ciscod -d" /dev/null
PIDFile=
EOF

### ----------------------------------------------------------------------------
### Move everything under /opt into the image and restore /opt -> /var/opt
### ----------------------------------------------------------------------------

echo "Contents of /opt before move:"
ls -la /opt

mkdir -p /usr/lib/opt
shopt -s dotglob nullglob
for item in /opt/*; do
    mv "$item" /usr/lib/opt/
done
shopt -u dotglob nullglob

rmdir /opt
ln -s var/opt /opt

mkdir -p /usr/lib/tmpfiles.d
{
    echo "d /var/opt 0755 root root -"
    for item in /usr/lib/opt/*; do
        [ -e "$item" ] || continue
        name="$(basename "$item")"
        if [ "$name" = "cisco" ]; then
            echo "C+ /var/opt/cisco - - - - /usr/lib/opt/cisco"
            echo "Z /var/opt/cisco - root root -"
        else
            echo "L /var/opt/$name - - - - /usr/lib/opt/$name"
        fi
    done
} > /usr/lib/tmpfiles.d/corp-browsers.conf

### ----------------------------------------------------------------------------
### Cisco Secure Client trusted CA certificates
### Must come after the /opt move section (creates /usr/lib/opt/.cisco)
### ----------------------------------------------------------------------------

DIGICERT_CS_CA_URL="https://cacerts.digicert.com/DigiCertTrustedG4CodeSigningRSA4096SHA3842021CA1.crt"
DIGICERT_ROOT_G4_URL="https://cacerts.digicert.com/DigiCertTrustedRootG4.crt"

CISCO_CA_DIR=/usr/lib/opt/.cisco/certificates/ca
mkdir -p "$CISCO_CA_DIR" /etc/pki/ca-trust/source/anchors

retry bash -c "curl -fsSL '$DIGICERT_CS_CA_URL' | openssl x509 -inform DER -out '$CISCO_CA_DIR/DigiCertTrustedG4CodeSigningRSA4096SHA3842021CA1.pem'"
retry bash -c "curl -fsSL '$DIGICERT_ROOT_G4_URL' | openssl x509 -inform DER -out '$CISCO_CA_DIR/DigiCertTrustedRootG4.pem'"

openssl rehash "$CISCO_CA_DIR"
cp "$CISCO_CA_DIR"/*.pem /etc/pki/ca-trust/source/anchors/
update-ca-trust extract

# Dotfiles aren't covered by the glob above, so give /var/opt/.cisco its own tmpfiles entry
printf 'C+ /var/opt/.cisco - - - - /usr/lib/opt/.cisco\nZ /var/opt/.cisco - root root -\n' > /usr/lib/tmpfiles.d/cisco-secureclient.conf

restorecon -RF /usr/lib/opt/.cisco /usr/lib/tmpfiles.d/cisco-secureclient.conf || true

### ----------------------------------------------------------------------------
### Flatpaks: Aurora standard suite + Custom Workstation Apps
### ----------------------------------------------------------------------------

mkdir -p /usr/share/flatpak/remotes.d /usr/share/flatpak/preinstall.d

# 1. Fetch official Flathub repo config
curl -fsSL "https://dl.flathub.org/repo/flathub.flatpakrepo" -o /usr/share/flatpak/remotes.d/flathub.flatpakrepo

# 2. Custom applications (Chrome for general use, Edge for M365 PWAs)
#    Bazaar's app ID is io.github.kolunmi.Bazaar (verify on Flathub if the ID changes)
CUSTOM_FLATPAKS=(
  "io.github.kolunmi.Bazaar"
  "com.google.Chrome"
  "com.microsoft.Edge"
  "org.onlyoffice.desktopeditors"
  "com.mikrotik.WinBox"
  "com.mattjakeman.ExtensionManager"
  "org.fedoraproject.MediaWriter"
  "org.mozilla.firefox"
  "org.gnome.Firmware"
  "com.github.tchx84.Flatseal"
  "org.kde.gwenview"
  "org.gnome.meld"
  "io.missioncenter.MissionCenter"
  "com.github.dail8859.NotepadNext"
  "org.kde.okular"
  "io.podman_desktop.PodmanDesktop"
  "org.kde.qrca"
  "org.kde.skanpage"
  "io.github.flattool.Warehouse"
  "com.yubico.yubioath"
  "org.remmina.Remmina"
  "org.filezillaproject.Filezilla"
)

# 3. Convert Aurora's built-in flatpak lists into .preinstall entries
mapfile -t AURORA_LISTS < <(find /usr/share/ublue-os /etc/ublue-os -type f -name '*flatpak*.list' 2>/dev/null)

if [ "${#AURORA_LISTS[@]}" -eq 0 ]; then
  echo "WARNING: no Aurora flatpak lists found" >&2
fi

declare -A SEEN
for list_file in "${AURORA_LISTS[@]}"; do
  while IFS= read -r line; do
    app_id=$(echo "$line" | sed 's/#.*//' | xargs | sed 's|^app/||')
    if [[ -n "$app_id" ]]; then
      SEEN["$app_id"]=1
    fi
  done < "$list_file"
done

for app_id in "${CUSTOM_FLATPAKS[@]}"; do
  SEEN["$app_id"]=1
done

for app_id in "${!SEEN[@]}"; do
  cat > "/usr/share/flatpak/preinstall.d/${app_id}.preinstall" <<EOF
[Flatpak Preinstall ${app_id}]
Branch=stable
EOF
done

# 4. Run flatpak preinstall on boot (unit lives in /usr so it ships with the image)
mkdir -p /usr/lib/systemd/system
cat > /usr/lib/systemd/system/custom-flatpak-preinstall.service <<'EOF'
[Unit]
Description=Install preconfigured Flatpaks
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/bin/flatpak preinstall -y
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl enable custom-flatpak-preinstall.service

### ----------------------------------------------------------------------------
### Dock favorites: pin Bazaar, Chrome, Edge via dconf system defaults
### Flatpak IDs must match the exported .desktop filenames exactly.
### Add your Aurora defaults to the list below, or the dock will show only these.
### ----------------------------------------------------------------------------

mkdir -p /etc/dconf/profile /etc/dconf/db/local.d
if [ ! -f /etc/dconf/profile/user ]; then
    printf 'user-db:user\nsystem-db:local\n' > /etc/dconf/profile/user
fi

cat > /etc/dconf/db/local.d/00-rexel-favorites <<'EOF'
[org/gnome/shell]
favorite-apps=['io.github.kolunmi.Bazaar.desktop', 'com.google.Chrome.desktop', 'com.microsoft.Edge.desktop']
EOF

dconf update

### ----------------------------------------------------------------------------
### Flatpak overrides: expose host paths read-only to the sandboxes
### ----------------------------------------------------------------------------

mkdir -p /etc/flatpak/overrides

cat > /etc/flatpak/overrides/com.microsoft.Edge <<'EOF'
[Context]
filesystems=/etc/opt/edge:ro;/usr/share/rexel-icons:ro
EOF

cat > /etc/flatpak/overrides/com.google.Chrome <<'EOF'
[Context]
filesystems=/usr/share/rexel-icons:ro
EOF

### ----------------------------------------------------------------------------
### Edge managed policies: M365 PWAs force-installed
### ----------------------------------------------------------------------------

OUTLOOK_URL=$(printf '%s://%s.%s.%s/%s/' 'https' 'outlook' 'office' 'com' 'mail')
TEAMS_URL=$(printf '%s://%s.%s.%s/' 'https' 'teams' 'microsoft' 'com')
ONEDRIVE_URL=$(printf '%s://%s.%s.%s/%s/%s' 'https' 'www' 'office' 'com' 'launch' 'onedrive')
WORD_URL=$(printf '%s://%s.%s.%s/' 'https' 'word' 'cloud' 'microsoft')
EXCEL_URL=$(printf '%s://%s.%s.%s/' 'https' 'excel' 'cloud' 'microsoft')
POWERPOINT_URL=$(printf '%s://%s.%s.%s/' 'https' 'powerpoint' 'cloud' 'microsoft')

M365_POLICY=/tmp/m365_pwas.json
cat > "$M365_POLICY" <<EOF
{
  "WebAppInstallForceList": [
    {"url": "${OUTLOOK_URL}", "fallback_app_name": "Outlook", "default_launch_container": "window", "create_desktop_shortcut": false},
    {"url": "${TEAMS_URL}", "fallback_app_name": "Teams", "default_launch_container": "window", "create_desktop_shortcut": false},
    {"url": "${ONEDRIVE_URL}", "fallback_app_name": "OneDrive", "default_launch_container": "window", "create_desktop_shortcut": false},
    {"url": "${WORD_URL}", "fallback_app_name": "Word", "default_launch_container": "window", "create_desktop_shortcut": false},
    {"url": "${EXCEL_URL}", "fallback_app_name": "Excel", "default_launch_container": "window", "create_desktop_shortcut": false},
    {"url": "${POWERPOINT_URL}", "fallback_app_name": "PowerPoint", "default_launch_container": "window", "create_desktop_shortcut": false}
  ]
}
EOF

python3 -m json.tool "$M365_POLICY" > /dev/null

mkdir -p /etc/opt/edge/policies/managed
install -m 0644 "$M365_POLICY" /etc/opt/edge/policies/managed/m365_pwas.json
rm -f "$M365_POLICY"

### ----------------------------------------------------------------------------
### Office web app launchers (Edge Flatpak)
### ----------------------------------------------------------------------------

mkdir -p /usr/share/icons/hicolor/256x256/apps

APPS=(
  "outlook|Outlook|${OUTLOOK_URL}"
  "teams|Teams|${TEAMS_URL}"
  "onedrive|OneDrive|${ONEDRIVE_URL}"
  "word|Word|${WORD_URL}"
  "excel|Excel|${EXCEL_URL}"
  "powerpoint|PowerPoint|${POWERPOINT_URL}"
)

for entry in "${APPS[@]}"; do
    IFS='|' read -r id name url <<< "$entry"
    if [ -f "/usr/share/rexel-icons/${id}.png" ]; then
        install -m 0644 "/usr/share/rexel-icons/${id}.png" "/usr/share/icons/hicolor/256x256/apps/rexel-${id}.png"
    else
        echo "WARNING: missing icon /usr/share/rexel-icons/${id}.png" >&2
    fi
    cat > "/usr/share/applications/rexel-${id}.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=${name}
Exec=flatpak run com.microsoft.Edge --app=${url}
Icon=rexel-${id}
Terminal=false
Categories=Office;Network;
EOF
    desktop-file-validate "/usr/share/applications/rexel-${id}.desktop"
done

gtk-update-icon-cache -f -t /usr/share/icons/hicolor
update-desktop-database /usr/share/applications

### ----------------------------------------------------------------------------
### Auto-hide Flatpak Chrome and Edge duplicate flextop .desktop files at login
### ----------------------------------------------------------------------------

mkdir -p /usr/libexec /etc/xdg/autostart

cat > /usr/libexec/hide-chrome-flextop-pwas.sh <<'EOF'
#!/bin/bash
APPS_DIR="$HOME/.local/share/applications"
[ -d "$APPS_DIR" ] || exit 0
changed=0
for f in "$APPS_DIR"/com.google.Chrome.flextop.chrome-*-Default.desktop \
         "$APPS_DIR"/com.microsoft.Edge.flextop.*.desktop; do
    [ -f "$f" ] || continue
    if ! grep -q '^NoDisplay=true' "$f"; then
        echo 'NoDisplay=true' >> "$f"
        changed=1
    fi
done
[ "$changed" -eq 1 ] && update-desktop-database "$APPS_DIR" || true
EOF
chmod 0755 /usr/libexec/hide-chrome-flextop-pwas.sh

cat > /etc/xdg/autostart/hide-chrome-flextop-pwas.desktop <<'EOF'
[Desktop Entry]
Type=Application
Name=Hide Duplicate Browser PWA Launchers
Exec=/usr/libexec/hide-chrome-flextop-pwas.sh
NoDisplay=true
X-GNOME-Autostart-enabled=true
EOF
