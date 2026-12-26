#!/bin/sh
set -eu

# Cached at start, not at build time: the image is the same for every
# environment and the settings come from the container.
php artisan config:cache

exec "$@"
