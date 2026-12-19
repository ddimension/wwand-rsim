# Build environment: Debian <DIST> + the build deps of debian/control.
#   docker build -f .github/ci/Dockerfile --build-arg DIST=trixie .
ARG DIST=trixie
FROM debian:${DIST}
ARG DIST
ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8
# debhelper-compat 14 is only in <dist>-backports; everything else from <dist>
RUN echo "deb http://deb.debian.org/debian ${DIST}-backports main" \
        > /etc/apt/sources.list.d/backports.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends -t ${DIST}-backports debhelper dh-strip-nondeterminism \
    && apt-get install -y --no-install-recommends \
        build-essential devscripts equivs quilt git ca-certificates \
        \
        xz-utils lintian fakeroot \
    && rm -rf /var/lib/apt/lists/*
COPY debian/control /tmp/deps/debian/control
RUN apt-get update && cd /tmp/deps \
    && mk-build-deps --install --remove --tool 'apt-get -y --no-install-recommends' debian/control \
    && rm -rf /var/lib/apt/lists/* /tmp/deps
