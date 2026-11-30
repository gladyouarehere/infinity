# One organism's world. Arch matches the host, so the host's claude binary (mounted read-only by the lab)
# and SBCL behave exactly as they do outside. The organism may use sudo: inside its container it has full control.
FROM archlinux:base
ARG UID=1000
ARG GID=1000
RUN pacman -Syu --noconfirm --needed sbcl socat sudo git curl procps-ng python \
    && pacman -Scc --noconfirm
RUN groupadd -g "$GID" organism \
    && useradd -m -u "$UID" -g "$GID" organism \
    && install -d -m 700 -o organism -g organism /home/organism/.claude \
    && mkdir /work \
    && echo 'organism ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/organism \
    && chmod 440 /etc/sudoers.d/organism
COPY organism-entry /usr/local/bin/organism-entry
COPY --chmod=755 grade-curl /usr/local/lib/infinity-grade/curl
USER organism
WORKDIR /organism
CMD ["/usr/local/bin/organism-entry"]
