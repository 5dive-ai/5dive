# 5dive CLI — demo container for tire-kickers who don't want a root install
# on their host. The image runs systemd as PID 1 (the CLI provisions agents as
# systemd units), so `docker run` needs --privileged.
#
# Build (from the repo root, not from docker/):
#   docker build -f docker/Dockerfile -t 5dive .
#
# Run:
#   docker run -d --name 5dive-demo --privileged 5dive
#   docker exec -it 5dive-demo bash
#
# Teardown:
#   docker rm -f 5dive-demo
#
# To HOST it (a Mac mini, a home server) use docker/compose.yaml instead: it
# runs the published image with the state on named volumes and restarts it
# after a reboot (DIVE-6802, docker/README.md).
# DIVE-10815: BASE_IMAGE, CI only — the same move as APT_MIRROR below, for the base
# image. On 2026-12-16 GitHub's runners got `401 incorrect username or password` from
# auth.docker.io on every pull of ubuntu:22.04 (three runs, 13 min apart) while Docker
# Hub's own status read operational, which froze the release cut on a red main. CI
# passes --build-arg BASE_IMAGE=mirror.gcr.io/library/ubuntu:22.04 (Google's public
# Docker Hub mirror, the same image, no sign-in). The empty-handed default keeps the
# published image and every hand build exactly as before.
ARG BASE_IMAGE=ubuntu:22.04
FROM ${BASE_IMAGE}

# DIVE-7266: the package page on ghcr.io shows the description and links to the
# guide. The multi-arch tag ghcr shows is an index, which has no labels of its own,
# so docker-image.yml's publish job copies description and documentation onto it.
LABEL org.opencontainers.image.source="https://github.com/5dive-ai/5dive" \
      org.opencontainers.image.description="5dive: a team of AI agents on one box" \
      org.opencontainers.image.documentation="https://github.com/5dive-ai/5dive/blob/main/docker/README.md" \
      org.opencontainers.image.licenses="MIT"

ENV DEBIAN_FRONTEND=noninteractive \
    container=docker

# systemd + the apt deps install.sh installs on a host. ca-certificates and
# sudo are pulled in explicitly because the base image is minimal.
# sqlite3 (the task board) and cron (heartbeat, digest and disk drivers, which
# install.sh only writes when /etc/cron.d exists) are on every real host; a box
# someone hosts on needs them too (DIVE-6802).
# DIVE-8088: Acquire::Retries re-tries a dropped connection or a 5xx in place. A
# mirror 404 is not retried by apt; CI re-runs the whole build on that
# (scripts/net-retry.sh), and this layer's fresh `apt-get update` is what clears it.
#
# DIVE-9560: APT_MIRROR, CI only. Retries cannot clear an outage of Ubuntu's own
# archive (2026-11-29: archive.ubuntu.com and security.ubuntu.com timed out on
# every IP for runs in a row while azure.archive.ubuntu.com, the mirror GitHub's
# runners use for their own apt, answered in 0.3s). install-smoke passes
# --build-arg APT_MIRROR=http://azure.archive.ubuntu.com/ubuntu, which points both
# hosts at it for this layer AND for install.sh's apt below (sources.list stays
# rewritten in that image). EMPTY BY DEFAULT: docker-image.yml's publish and a
# customer's `docker build` skip the rewrite and get the same files as before.
ARG APT_MIRROR=
RUN if [ -n "$APT_MIRROR" ]; then \
      sed -i -e "s|http://archive.ubuntu.com/ubuntu|$APT_MIRROR|g" \
             -e "s|http://security.ubuntu.com/ubuntu|$APT_MIRROR|g" /etc/apt/sources.list \
   && echo "apt mirror (DIVE-9560): $APT_MIRROR" \
   && grep -E '^deb ' /etc/apt/sources.list; \
    fi \
 && apt-get -o Acquire::Retries=5 update -qq \
 && apt-get -o Acquire::Retries=5 install -y -qq --no-install-recommends \
      systemd systemd-sysv \
      sudo ca-certificates curl \
      jq tmux git python3-yaml \
      sqlite3 cron \
 && rm -rf /var/lib/apt/lists/*

# Mask units that fail noisily or are pointless in a container. The container
# boots faster and the journal stays readable.
RUN systemctl mask \
      systemd-udevd.service \
      systemd-udevd-kernel.socket \
      systemd-udevd-control.socket \
      systemd-firstboot.service \
      systemd-modules-load.service \
      sys-kernel-config.mount \
      sys-kernel-debug.mount \
      sys-kernel-tracing.mount \
      dev-hugepages.mount \
 && rm -f /lib/systemd/system/multi-user.target.wants/* \
          /etc/systemd/system/*.wants/* \
          /lib/systemd/system/local-fs.target.wants/* \
          /lib/systemd/system/sockets.target.wants/*udev* \
          /lib/systemd/system/sockets.target.wants/*initctl* \
          /lib/systemd/system/basic.target.wants/* \
          /lib/systemd/system/anaconda.target.wants/*

# Stage the working-tree as a file:// repo so install.sh's curl fetches
# resolve to local files. Keeps install.sh as the single source of truth for
# laying down binaries / units / hooks / skills — the Dockerfile doesn't
# duplicate that logic.
# Every file install.sh curls must be listed here or the build fails with
# `curl: (37) Couldn't open file` — this list and install.sh's fetches are two
# copies of one set, and only the docker-install job notices when they disagree.
# (DIVE-3269 added 5dive-stage-fork-plugins.sh and this line went red first.)
# DIVE-6849: the box-side scripts live in bin/ and the prompt files in prompts/,
# so both are COPYed whole. install.sh reads the layout off
# bin/host-scripts.manifest, so bin/ must keep that file.
COPY 5dive install.sh /opt/5dive-bundle/
COPY bin /opt/5dive-bundle/bin/
COPY prompts /opt/5dive-bundle/prompts/
COPY hooks /opt/5dive-bundle/hooks/
COPY systemd /opt/5dive-bundle/systemd/
# NOTHING template- or plugin-shaped is COPYed into the bundle any more.
#
# DIVE-4141 is why the comment is this long: team-templates was MISSING here
# while install.sh fetched it, and that fetch is fail-soft (`curl -f` on a
# file:// bundle that omits a path exits 37, and the installer only warns) — so
# every image built by this job shipped with only whatever the warn loop
# happened to find, and docker-install stayed green over it. The fix is not a
# COPY line: it is that neither artifact is bundled at all.
#
# DIVE-4202: plugins are published to 5dive-ai/5dive-plugins and `5dive plugin`
# registers that registry itself.
# DIVE-4196: team templates are published to <org>/5dive-marketplace under teams/
# and `5dive team` reads that index live.
#
# Do not restore a COPY for either: bundling is what made a fix reach a customer
# on a CLI release instead of on a publish.
# install.sh's curl fetches the unit at $REPO/systemd/5dive-agent%40.service
# (URL-encoded '@'). curl with file:// decodes %40 → @, so a symlink is enough
# to make both names resolve.
RUN ln -s 5dive-agent@.service /opt/5dive-bundle/systemd/'5dive-agent%40.service'

# install.sh's only systemctl call is `daemon-reload`, which can't succeed
# during a build (systemd isn't running as PID 1 yet). Stub it for the build,
# then drop the stub so the real /bin/systemctl takes over at boot.
RUN ln -sf /bin/true /usr/local/bin/systemctl \
 && REPO=file:///opt/5dive-bundle bash /opt/5dive-bundle/install.sh \
 && rm -f /usr/local/bin/systemctl

# DIVE-6802: record which CLI laid down this state. docker/entrypoint.sh
# compares it on every start and re-runs install.sh only when a newer image
# boots over saved volumes. A fresh named volume is seeded from the image, so
# it carries this marker and the first boot skips the re-run.
COPY docker/entrypoint.sh /usr/local/sbin/5dive-entrypoint
RUN /usr/local/bin/5dive --version | tr -d '\n' > /var/lib/5dive/image-cli-version \
 && echo >> /var/lib/5dive/image-cli-version

# systemd discovers /etc/systemd/system/5dive-agent@.service automatically
# on first boot, so no extra `daemon-reload` is needed.
STOPSIGNAL SIGRTMIN+3
ENTRYPOINT ["/usr/local/sbin/5dive-entrypoint"]
