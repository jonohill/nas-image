# The i5-3570K (Ivy Bridge) has no AVX2, so it needs the x86_64_v2 build,
# which the base's manifest list carries as linux/amd64/v2.
FROM --platform=linux/amd64/v2 ghcr.io/jonohill/bootc-base-image:15 AS base

# OpenZFS is built from source against this image's kernel, so zfs-builder
# must start from the same base as the final image. The prebuilt
# kmod-zfs packages target stock EL10, whose toolchain emits x86-64-v3
# instructions, and DKMS cannot run on a bootc host with a read-only /usr.
FROM base AS zfs-builder

# renovate: datasource=github-releases depName=openzfs/zfs extractVersion=^zfs-(?<version>.*)$
ARG ZFS_VERSION=2.4.5

RUN dnf install -y \
        "kernel-devel-$(rpm -q kernel-core --qf '%{VERSION}-%{RELEASE}')" \
        autoconf automake gcc libtool make rpm-build \
        kernel-rpm-macros systemd-rpm-macros \
        elfutils-libelf-devel libaio-devel libattr-devel libblkid-devel \
        libcurl-devel libffi-devel libtirpc-devel libuuid-devel \
        openssl-devel systemd-devel zlib-ng-compat-devel

WORKDIR /build
RUN curl -fsSL "https://github.com/openzfs/zfs/releases/download/zfs-${ZFS_VERSION}/zfs-${ZFS_VERSION}.tar.gz" \
        | tar xz --strip-components=1 && \
    ./configure --with-linux="/usr/src/kernels/$(ls /usr/src/kernels)" --enable-systemd --enable-pyzfs=no && \
    make -j"$(nproc)" rpm-utils rpm-kmod && \
    mkdir /rpms && \
    find . -maxdepth 1 -name '*.rpm' \
        ! -name '*-devel-*' ! -name '*-debuginfo-*' ! -name '*-debugsource-*' \
        ! -name 'zfs-test-*' ! -name 'zfs-dracut-*' ! -name '*.src.rpm' \
        -exec mv -t /rpms {} +

FROM base

COPY root/ /

# The base enables EPEL. On the v2 build it is AlmaLinux's own x86_64_v2 EPEL
# rebuild.
RUN dnf install -y \
        podman-compose \
        smartmontools \
    && dnf clean all

RUN chmod 0644 /etc/ssh/authorized_keys.d/jono

RUN dnf install -y gcc gcc-c++ make && dnf clean all && \
    chmod 0755 /usr/local/sbin/install-homebrew.sh && \
    systemctl enable install-homebrew.service

# Power tuning, see docs/power-tuning.md. tuned-adm needs the daemon, so the
# active profile is written directly.
RUN dnf install -y tuned powertop && dnf clean all && \
    chmod 0755 /etc/tuned/profiles/nas-powersave/pci-runtime-pm.sh && \
    printf 'nas-powersave\n' > /etc/tuned/active_profile && \
    printf 'manual\n' > /etc/tuned/profile_mode && \
    systemctl enable tuned.service

# ZFS, see docs/zfs.md. Root is not on ZFS, so zfs-dracut is left out and the
# shipped initramfs stays as is. sysstat is a hard dependency of the zfs
# package; its 10-minute collector timer is disabled to keep the box idle.
# The stock import and mount units run before sshd with no timeout, so a hung
# disk would block remote access. zfs-tank and zfs-ssd import their own pools.
COPY --from=zfs-builder /rpms /tmp/zfs-rpms
RUN dnf install -y /tmp/zfs-rpms/*.rpm && dnf clean all && rm -rf /tmp/zfs-rpms && \
    depmod -a "$(ls /usr/lib/modules)" && \
    systemctl enable zfs-hostid.service zfs-import.target zfs-zed.service zfs.target \
        zfs-tank.service zfs-ssd.service && \
    systemctl mask zfs-import-scan.service zfs-import-cache.service zfs-mount.service && \
    systemctl add-wants offpeak.target zfs-scrub@tank.service zfs-scrub@ssd.service && \
    systemctl disable sysstat.service sysstat-collect.timer sysstat-rotate.timer \
        sysstat-summary.timer

# The NAS boots with Secure Boot on, so the kernel refuses unsigned modules.
COPY --from=zfs-builder /usr/src/kernels/*/scripts/sign-file /tmp/sign-file
RUN --mount=type=secret,id=mok_key,required=true \
    for ko in /usr/lib/modules/*/extra/*/*.ko; do \
        /tmp/sign-file sha256 /run/secrets/mok_key /etc/pki/mok/nas-image.der "$ko" && \
        modinfo -F signer "$ko" | grep -q . || exit 1; \
    done && rm /tmp/sign-file

# Backups, see docs/backup-plan.md. Neither tool is packaged for EL10.
# renovate: datasource=github-releases depName=rustic-rs/rustic extractVersion=^v(?<version>.*)$
ARG RUSTIC_VERSION=0.12.0
# rclone reads every RCLONE_* environment variable as a flag, so the ARG
# must not be named RCLONE_VERSION.
# renovate: datasource=github-releases depName=rclone/rclone extractVersion=^v(?<version>.*)$
ARG RCLONE_RELEASE=1.76.1
RUN cd /tmp && \
    tarball="rustic-v${RUSTIC_VERSION}-x86_64-unknown-linux-gnu.tar.gz" && \
    curl -fsSLO "https://github.com/rustic-rs/rustic/releases/download/v${RUSTIC_VERSION}/${tarball}" && \
    curl -fsSL "https://github.com/rustic-rs/rustic/releases/download/v${RUSTIC_VERSION}/${tarball}.sha256" | sha256sum -c - && \
    tar xzf "$tarball" rustic && \
    install -m 0755 rustic /usr/local/bin/rustic && \
    rm -f rustic "$tarball" && \
    dnf install -y "https://github.com/rclone/rclone/releases/download/v${RCLONE_RELEASE}/rclone-v${RCLONE_RELEASE}-linux-amd64.rpm" && \
    dnf clean all

# rustic-maintain-jotta is not scheduled: in rustic 0.12.0 an interrupted prune
# can hide intact packs (rustic_core issue 697), and this one can still be
# running at the nightly reboot. Add it to offpeak.target from 0.12.1.
RUN chmod 0755 /usr/local/sbin/rustic-zfs-snap /usr/local/sbin/rustic-job \
        /usr/local/sbin/rustic-due /usr/local/sbin/rustic-idle \
        /usr/local/sbin/rustic-maintain-nas /usr/local/sbin/rustic-maintain-jotta \
        /usr/local/sbin/rustic-inventory && \
    systemctl enable rustic-serve.service rustic-ssd-data.timer rustic-copy.timer \
        rustic-jotta.timer rustic-inventory.timer && \
    systemctl add-wants offpeak.target rustic-maintain-nas.service

# Fails the build if a rustic update drops an option these scripts use. rustic
# rejects unknown options even with --help.
RUN rustic=/usr/local/bin/rustic week=1 month=1 && \
    grep -h '^"[$]rustic"' /usr/local/sbin/rustic-maintain-* | while read -r cmd; do \
        eval "$cmd --help" > /dev/null || exit 1; \
    done

# ZFS, SMART, failed unit and bootc metrics for the Server dashboard. The
# --help run fails the build if the image's python3 cannot load the script.
RUN chmod 0755 /usr/local/sbin/host-metrics && \
    /usr/local/sbin/host-metrics --help > /dev/null && \
    systemctl enable host-metrics.timer host-metrics-slow.timer

# Off-peak power window, see docs/offpeak.md.
RUN systemctl enable offpeak-start.timer offpeak-stop.timer

RUN systemctl enable dev-almalinux-swap.swap

# Router syslog into the journal, see docs/syslog.md. The image's
# /etc/rsyslog.conf predates the package, so rpm leaves it and writes .rpmnew.
RUN dnf install -y rsyslog && dnf clean all && \
    rm /etc/rsyslog.conf.rpmnew && \
    systemctl enable rsyslog.service

RUN chmod 0755 /etc/greenboot/check/required.d/*.sh

# These units depend on the data disks. A rollback cannot fix a failed disk, so
# the check must not wait for them or count their failures. The grep fails the
# build if the base check no longer has both lines.
RUN check=/etc/greenboot/check/required.d/00-system-running.sh && \
    units='(host-metrics(-slow)?|rustic-[a-z-]+|smartd|zfs-tank)\\.service' && \
    sed -i -e "s/^IGNORE='/&^$units\$|/" \
        -e "s#[$]2 != \"greenboot-healthcheck.service\"#& \&\& \$2 !~ /^$units\$/#" "$check" && \
    [ "$(grep -cF '|smartd|zfs-tank)' "$check")" = 2 ]

# Logically bound images: quadlet images are pulled with the host image.
RUN bind-quadlet-images

ARG IMAGE_REVISION=unknown
ARG IMAGE_BUILD=dev
LABEL org.opencontainers.image.source="https://github.com/jonohill/nas-image" \
      org.opencontainers.image.revision="$IMAGE_REVISION" \
      nz.jonohill.build="$IMAGE_BUILD"
