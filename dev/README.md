# Test MediaWiki 1.47 with PHP 8.4

Run these commands from the repository root in a fresh checkout of this branch.
Keep local credentials in the ignored files under `dev/`.

```sh
cp -R config/wiki/. dev/wiki/
cp config/nginx.conf dev/nginx.conf
cp -n dev/aws.example.env dev/aws.env
cp -n dev/secret.example.php dev/secret.php
docker compose up -d --build
docker compose logs -f fastcgi
```

Open [Special:Version](http://127.0.0.1:8080/wiki/Special:Version) after the
installer finishes. The Compose project `docker-mediawiki-147` uses separate
volumes. Leave the 1.43 database and Elasticsearch data in their original
project. Use `docker compose down` to stop this stack and keep its volumes.

OpenSearch runs without authentication on the internal test network. Keep
port 9200 private. The startup script creates the indices and populates them
from MediaWiki. Semantic MediaWiki still uses the SQL store and requires
the legacy parser for annotations and links updates.
