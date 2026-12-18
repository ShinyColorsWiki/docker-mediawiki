ARG MEDIAWIKI_VERSION=1.47.1
ARG ALPINE_VERSION=3.25
ARG PHP_RELEASE=8.4.29
ARG PHP_VERSION=84

FROM alpine:$ALPINE_VERSION AS chart-renderer
ARG CHART_RENDERER_REVISION=543b8eec4fa9f56110f3fa3d6957c077e5dc4438
RUN apk add --no-cache nodejs npm curl tar
WORKDIR /opt/chart-renderer
RUN curl -fSL "https://gitlab.wikimedia.org/repos/mediawiki/services/chart-renderer/-/archive/${CHART_RENDERER_REVISION}/chart-renderer-${CHART_RENDERER_REVISION}.tar.gz" -o /tmp/chart-renderer.tar.gz \
    && tar -xzf /tmp/chart-renderer.tar.gz --strip-components=1 \
    && rm /tmp/chart-renderer.tar.gz \
    && npm install --no-audit --no-fund \
    && npm run build \
    && npm prune --omit=dev --no-audit --no-fund

# Alpine's PHP security packages can arrive at different times on amd64 and arm64.
# Build modules against the same patched PHP as CLI and FPM, keeping build tools out of the image.
FROM php:${PHP_RELEASE}-fpm-alpine${ALPINE_VERSION} AS php-build
RUN apk add --no-cache $PHPIZE_DEPS gd-dev icu-dev linux-headers lua5.1-dev lz4-dev zstd-dev pax-utils
COPY config/php-extensions.sha256 /tmp/
WORKDIR /tmp
RUN set -eu; \
    docker-php-source extract; \
    while read -r hash archive; do \
        curl -fsSL --retry 3 "https://pecl.php.net/get/$archive" -o "$archive"; \
        echo "$hash  $archive" | sha256sum -c -; \
        dir="/usr/src/php/ext/${archive%-*}"; \
        mkdir -p "$dir"; \
        tar -xzf "$archive" -C "$dir" --strip-components=1; \
    done < php-extensions.sha256; \
    docker-php-ext-configure gd --with-external-gd; \
    docker-php-ext-install -j"$(nproc)" calendar gd intl mysqli pcntl apcu igbinary msgpack LuaSandbox; \
    docker-php-ext-configure redis --enable-redis-igbinary --enable-redis-msgpack \
        --enable-redis-lzf --enable-redis-lz4 --with-liblz4 --enable-redis-zstd; \
    docker-php-ext-install -j"$(nproc)" redis
RUN scanelf --needed --nobanner --format '%n#p' --recursive \
        /usr/local/bin/php /usr/local/sbin/php-fpm /usr/local/lib/php/extensions \
    | tr ',' '\n' | sort -u | sed '/^$/d;s/^/so:/' > /tmp/php-deps

FROM alpine:${ALPINE_VERSION} AS php-runtime
ARG PHP_VERSION
ARG PHP_RELEASE
COPY --from=php-build /usr/local/bin/php /usr/bin/php${PHP_VERSION}
COPY --from=php-build /usr/local/sbin/php-fpm /usr/sbin/php-fpm${PHP_VERSION}
COPY --from=php-build /usr/local/lib/php/extensions/ /usr/local/lib/php/extensions/
COPY --from=php-build /usr/local/etc/php/conf.d/ /usr/local/etc/php/conf.d/
COPY --from=php-build /usr/local/etc/php/php.ini-production /usr/local/etc/php/php.ini
RUN --mount=from=php-build,source=/tmp/php-deps,target=/tmp/php-deps \
    apk add --no-cache $(cat /tmp/php-deps) \
    && ln -s php${PHP_VERSION} /usr/bin/php \
    && php -r 'exit(PHP_VERSION === $argv[1] ? 0 : 1);' "$PHP_RELEASE" \
    && php-fpm${PHP_VERSION} -v | grep -F "PHP $PHP_RELEASE " \
    && php -r 'foreach (array_slice($argv, 1) as $ext) { if (!extension_loaded($ext)) { fwrite(STDERR, "Missing $ext\n"); exit(1); } }' \
        apcu calendar curl dom gd igbinary intl luasandbox mbstring msgpack mysqli pcntl redis sodium "Zend OPcache"

# Download mediawiki
FROM php-runtime AS builder
ARG MEDIAWIKI_VERSION

RUN mkdir -p /tmp/composer /tmp/mediawiki
COPY --from=ghcr.io/shinycolorswiki/mediawiki-extension-downloader:46d7ceff974dfb5bc17c86d164c213e97ba3a159 /app /tmp/mediawiki-extension-downloader
COPY config/extension-list.json /tmp/mediawiki-extension-downloader.json

COPY --from=composer:2.11.4 /usr/bin/composer /usr/bin/composer.phar
RUN apk add --no-cache curl tar gzip unzip patch

ARG BUILD_VER=0

RUN MEDIAWIKI_MAJOR_VERSION="$(echo ${MEDIAWIKI_VERSION} | cut -d. -f-2)" MWREL="REL$(echo ${MEDIAWIKI_VERSION} | cut -d. -f-2 | sed 's/\./_/g')" \
    && curl -fSL "https://releases.wikimedia.org/mediawiki/${MEDIAWIKI_MAJOR_VERSION}/mediawiki-core-${MEDIAWIKI_VERSION}.tar.gz" -o mediawiki.tar.gz \
    && tar -xzf mediawiki.tar.gz --strip-components=1 --directory /tmp/mediawiki/ \
    && rm mediawiki.tar.gz

RUN /tmp/mediawiki-extension-downloader --config /tmp/mediawiki-extension-downloader.json --target /tmp/mediawiki --force-rm-target=true

# REL1_47 StopForumSpam can pass false to IPUtils during edit permission checks.
COPY patches/stopforumspam-ip.patch /tmp/
RUN patch -p1 -d /tmp/mediawiki < /tmp/stopforumspam-ip.patch

COPY config/wiki/composer.local.json /tmp/mediawiki/
WORKDIR /tmp/mediawiki

# 1.47.1 still pins Guzzle 7.17.0 despite the 7.18.0 update in its release notes.
# Drop this override once the release archive includes the fix.
RUN if [ "$MEDIAWIKI_VERSION" = "1.47.1" ]; then \
        php /usr/bin/composer.phar require --no-plugins --no-scripts --no-update guzzlehttp/guzzle:7.18.0; \
    fi

# Composer needs local user or set the flag for plugins. (that includes installer)
RUN COMPOSER_HOME=/tmp/composer COMPOSER_ALLOW_SUPERUSER=1 php /usr/bin/composer.phar update --no-dev --optimize-autoloader

FROM php-runtime
ENV PHP_VERSION=${PHP_VERSION}
RUN apk add --no-cache \
    # Basic utils
    curl imagemagick rsvg-convert diffutils ffmpeg sudo lua tar bzip2 zstd bash mariadb-client \
    nodejs python3 \
    # Web server
    nginx \
    # See https://github.com/krallin/tini.
    tini \
    # due to index eats cpu, need limit
    cpulimit

COPY config/php-fpm.conf /usr/local/etc/php-fpm.conf
RUN printf 'upload_max_filesize=128M\npost_max_size=128M\n' > /usr/local/etc/php/conf.d/uploads.ini \
    && php-fpm${PHP_VERSION} -t

# Make folder and copy mediawiki into here.
RUN mkdir /srv/wiki && chown nginx:www-data /srv/wiki && \
    sudo -u nginx -g www-data mkdir -p /srv/wiki/w/ /srv/wiki/sitemap
COPY --from=builder --chown=nginx:www-data /tmp/mediawiki /srv/wiki/w/
COPY --from=chart-renderer /opt/chart-renderer /opt/chart-renderer

# Set Permissions here.
# Widgets need permission to write compiled template.
RUN chmod o+w /srv/wiki/w/extensions/Widgets/compiled_templates

# Copy misc resources like robots.txt and favicon.ico
COPY --chown=nginx:www-data resources /srv/wiki/

# Copy settings to `/setting/wiki`. but still need `secret.php`
COPY --chown=nginx:www-data config/wiki/LocalSettings.php config/wiki/ExtensionSettings.php /setting/wiki/
VOLUME /setting

# Install S3 uploader and temporal environment.
COPY --from=ghcr.io/shinycolorswiki/s3-uploader /app /usr/local/bin/s3-uploader
COPY dev/aws.example.env /etc/aws.env

# Install Run script and crons
COPY run \
     cron/generate-backup \
     cron/generate-dumps \
     cron/generate-sitemap \
     cron/run-jobs \
     cron/run-transcode-jobs \
     cron/update-sfs \
     # Well just reduce stage...
     cron/crontab_config \
     /usr/local/bin/
RUN crontab /usr/local/bin/crontab_config && rm /usr/local/bin/crontab_config \
    && bash -c 'chmod +x /usr/local/bin/{run,generate-backup,generate-dumps,generate-sitemap,run-jobs,run-transcode-jobs,update-sfs}'

ENV XDG_CONFIG_HOME=/config
ENV XDG_DATA_HOME=/data

WORKDIR /srv/wiki

# tini, https://github.com/krallin/tini
ENTRYPOINT ["/sbin/tini", "--"]

EXPOSE 80
EXPOSE 443
EXPOSE 9000

# Thanks to https://stackoverflow.com/a/64041910
ENV HEALTHCHECK_URL="http://http:8080/w/api.php?action=query&meta=siteinfo&siprop=statistics&format=json"
HEALTHCHECK --interval=5m --timeout=2m --start-period=300s \
    CMD curl \
        -sf \
        -H 'Cache-Control: no-cache, no-store' \
        --connect-timeout 30 \
        --max-time 30 \
        --retry 3 \
        --retry-delay 20 \
        --retry-max-time 90 \
        "${HEALTHCHECK_URL}" || exit 1

CMD ["bash", "/usr/local/bin/run"]
