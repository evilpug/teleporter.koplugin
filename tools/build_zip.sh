#!/bin/sh
# Builds teleporter.koplugin.zip from a tag: sh tools/build_zip.sh v1.0.0
# The files come from the tag, not from the working directory.
set -eu

tag=$1
version=$(git show "$tag:_meta.lua" | sed -n 's/^ *version = "\(.*\)",$/\1/p')
if [ "${tag%-rc*}" != "v$version" ]; then
    echo "Tag $tag does not match version $version in _meta.lua" >&2
    exit 1
fi

# No compression and a fixed time zone: the same tag always gives the same bytes
TZ=UTC git archive --format=zip -0 --prefix=teleporter.koplugin/ --output=teleporter.koplugin.zip \
    "$tag" -- ':(glob)*.lua' LICENSE README.md README.ru.md
