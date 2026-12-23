# Builds the GoCD server image (`gocd-server:latest`) from source.
#
# getsentry/devinfra-deployment-service's Cloud Build runs this with a registry layer cache, so:
# - unchanged source (most devinfra pushes) reuses every layer and skips the Gradle build;
# - changed source reuses the toolchain, Yarn, and gem layers, and the runtime base layer.
#
# The base image comes from getsentry/image-mirror (ghcr.io) instead of Docker Hub. mise.toml pins
# the JDK, the JRE, Node and Yarn, and mise.lock has their checksums.
#
# The runtime stage mirrors buildSrc/src/main/resources/gocd-docker-server/Dockerfile.server.ftl
# for Debian 13. Change both together.
#
# Local build: docker build -t gocd-server:latest \
#   --build-arg GOCD_GIT_REVISION=$(git rev-parse HEAD) .

ARG BASE_IMAGE=ghcr.io/getsentry/image-mirror-library-debian:13.7-slim

FROM ${BASE_IMAGE} AS toolchain
ARG TARGETARCH

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        build-essential ca-certificates curl git unzip \
    && rm -rf /var/lib/apt/lists/*

# At least min_version in mise.toml. The checksums are in the release's SHASUMS256.txt.
ARG MISE_VERSION=v2026.12.8
ARG MISE_SHA256_AMD64=c2857f0ac537563ddd883127d8f7f8278d9cce7bf3705559eb4bf19ff7116b1d
ARG MISE_SHA256_ARM64=75b611916d658173af128abce62c8b9ed1614e1e902d65b036098db0366f6b8b
RUN case "${TARGETARCH}" in \
        amd64) arch=x64; sha="${MISE_SHA256_AMD64}" ;; \
        arm64) arch=arm64; sha="${MISE_SHA256_ARM64}" ;; \
        *) echo "unsupported arch ${TARGETARCH}"; exit 1 ;; \
    esac \
    && curl -fsSL --retry 3 -o /usr/local/bin/mise \
        "https://github.com/jdx/mise/releases/download/${MISE_VERSION}/mise-${MISE_VERSION}-linux-${arch}" \
    && echo "${sha}  /usr/local/bin/mise" | sha256sum -c - \
    && chmod 0755 /usr/local/bin/mise

WORKDIR /src
COPY mise.toml mise.lock ./
# Fixed paths, so that the build runs the tools directly and not through mise.
ENV MISE_DATA_DIR=/mise MISE_TRUSTED_CONFIG_PATHS=/src
RUN mise install java node http:yarn \
    && mkdir /tools \
    && jdk="$(mise where java)" && ln -s "${jdk}" /tools/jdk \
    && jre="$(mise where java@temurin-jre-25)" && ln -s "${jre}" /tools/jre \
    && node="$(mise where node)" && ln -s "${node}" /tools/node \
    && yarn="$(mise where http:yarn)" && ln -s "${yarn}" /tools/yarn
ENV JAVA_HOME=/tools/jdk PATH=/tools/jdk/bin:/tools/node/bin:/tools/yarn:$PATH

COPY gradlew ./
COPY gradle/wrapper gradle/wrapper
RUN ./gradlew --no-daemon --version

# Warm Yarn's global cache, so the Gradle yarnInstall task only links packages.
FROM toolchain AS yarn-deps
ENV RAILS_DIR=server/src/main/webapp/WEB-INF/rails
WORKDIR /src/${RAILS_DIR}
COPY ${RAILS_DIR}/package.json ${RAILS_DIR}/yarn.lock ${RAILS_DIR}/.yarnrc.yml ./
COPY ${RAILS_DIR}/node-vendor node-vendor
RUN yarn install --immutable

# Install the bundled gems, so the Gradle initializeRailsGems task finds them already installed.
FROM yarn-deps AS gem-deps
COPY build.gradle /tmp/build.gradle
COPY ${RAILS_DIR}/Gemfile ${RAILS_DIR}/Gemfile.lock ./
COPY ${RAILS_DIR}/.bundle .bundle
RUN jruby_version="$(sed -n "s/.*'org\.jruby:jruby:\([^']*\)'.*/\1/p" /tmp/build.gradle)" \
    && test -n "${jruby_version}" \
    && curl -fsSL -o /tmp/jruby-complete.jar \
        "https://repo1.maven.org/maven2/org/jruby/jruby-complete/${jruby_version}/jruby-complete-${jruby_version}.jar" \
    && curl -fsSL "https://repo1.maven.org/maven2/org/jruby/jruby-complete/${jruby_version}/jruby-complete-${jruby_version}.jar.sha1" \
        | sed 's/$/  \/tmp\/jruby-complete.jar/' | sha1sum -c - \
    && java -Xmx1g -jar /tmp/jruby-complete.jar -S bundle install \
    && rm /tmp/jruby-complete.jar

FROM gem-deps AS build
ARG TARGETARCH
# .git is excluded from the build context so that identical source hits the layer cache, so
# build.gradle reads the revision from these instead.
ARG GOCD_GIT_REVISION
# A depth-1 clone, as Cloud Build makes, counts 1.
ARG GOCD_DIST_VERSION=1
WORKDIR /src
COPY . .
# One RUN, so that the layer the registry cache stores holds only /go-server, not the source tree,
# build outputs, and Gradle caches. The unzip mirrors the gocd-server-unzip stage of
# Dockerfile.server.ftl.
RUN ./gradlew --no-daemon :installers:serverGenericZip \
    && zip="$(ls installers/target/distributions/zip/go-server-*.zip)" \
    && unzip -q "${zip}" -d /tmp/unzip \
    && src="$(ls -d /tmp/unzip/go-server-*)" \
    && case "${TARGETARCH}" in \
        amd64) wrapperarch=x86-64 ;; \
        arm64) wrapperarch=arm-64 ;; \
        *) echo "unsupported arch ${TARGETARCH}"; exit 1 ;; \
    esac \
    && mkdir -p /go-server/wrapper /go-server/bin \
    && mv "${src}/LICENSE" /go-server/LICENSE \
    && mv "${src}/bin/go-server" /go-server/bin/go-server \
    && mv "${src}/lib" /go-server/lib \
    && mv "${src}/logs" /go-server/logs \
    && mv "${src}/run" /go-server/run \
    && mv "${src}/wrapper-config" /go-server/wrapper-config \
    && mv "${src}/wrapper/wrapper-linux-${wrapperarch}" /go-server/wrapper/ \
    && mv "${src}/wrapper/libwrapper-linux-${wrapperarch}.so" /go-server/wrapper/ \
    && mv "${src}/wrapper/wrapper.jar" /go-server/wrapper/ \
    && chown -R 1000:0 /go-server && chmod -R g=u /go-server \
    && cd / && rm -rf /src /tmp/unzip /root/.gradle

FROM ${BASE_IMAGE}
ARG UID=1000

# the ports that GoCD server runs on
EXPOSE 8153

# force encoding
ENV LANG=en_US.UTF-8 LANGUAGE=en_US:en LC_ALL=en_US.UTF-8
ENV GO_JAVA_HOME="/gocd-jre"

# Layers are cached, so `apt-get upgrade` reruns only when this changes. Cloud Build passes the
# ISO week, so the image picks up Debian updates at least weekly.
ARG APT_REFRESH=
RUN echo "apt refresh: ${APT_REFRESH}" \
    && DEBIAN_FRONTEND=noninteractive apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y \
    # add our user and group first to make sure their IDs get assigned consistently, regardless of whatever dependencies get added
    && useradd -l -u ${UID} -g root -d /home/go -m go \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y tini git-core openssh-client bash unzip curl ca-certificates locales procps coreutils \
    && DEBIAN_FRONTEND=noninteractive apt-get clean all \
    && rm -rf /var/lib/apt/lists/* \
    && echo 'en_US.UTF-8 UTF-8' > /etc/locale.gen && /usr/sbin/locale-gen \
    && mkdir -p /go-server /docker-entrypoint.d /go-working-dir /godata

COPY --from=toolchain /tools/jre/ /gocd-jre/
COPY buildSrc/src/main/resources/gocd-docker-server/docker-entrypoint.sh /
COPY --chown=go:root buildSrc/src/main/resources/gocd-docker-server/install-gocd-plugins buildSrc/src/main/resources/gocd-docker-server/git-clone-config /usr/local/sbin/

RUN chown -R go:root /docker-entrypoint.d /go-working-dir /godata /docker-entrypoint.sh \
    && chmod -R g=u /docker-entrypoint.d /go-working-dir /godata /docker-entrypoint.sh

COPY --from=build /go-server /go-server
# ensure that logs are printed to console output
COPY --chown=go:root buildSrc/src/main/resources/gocd-docker-server/logback-include.xml /go-server/config/logback-include.xml

ARG GOCD_GIT_REVISION
LABEL description="GoCD server based on debian:13-slim" \
  url="https://github.com/getsentry/gocd" \
  gocd.git.sha="${GOCD_GIT_REVISION}"

ENTRYPOINT ["tini-static", "-g", "--", "/docker-entrypoint.sh"]

USER go
