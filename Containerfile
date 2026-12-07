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


RUN bootc container lint
