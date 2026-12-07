FROM scratch AS ctx
COPY build_files /
COPY system_files /system_files
COPY rpms /rpms

FROM ghcr.io/ublue-os/bluefin-dx:stable



RUN --mount=type=bind,from=ctx,source=/,target=/ctx \
    --mount=type=cache,dst=/var/cache \
    --mount=type=cache,dst=/var/log \
    --mount=type=tmpfs,dst=/tmp \
    /ctx/build.sh

RUN dnf5 install -y libvirt libvirt-daemon-kvm qemu-kvm virt-manager && \
    dnf5 clean all && \
    systemctl enable libvirtd.service

# Packages: default NAT network XML is in its own subpackage
RUN dnf5 install -y \
      libvirt-daemon-config-network \
      swtpm \
      virtiofsd \
    && dnf5 clean all

# Network autostart: define/start the default network at boot
COPY libvirt-default-net.service /usr/lib/systemd/system/libvirt-default-net.service
RUN systemctl enable libvirt-default-net.service \
    && systemctl enable virtqemud.socket



RUN bootc container lint
