#!/usr/bin/env bash
# Adds HarborJava.framework (OpenJDK's interpreter and a Suwayomi server for iOS) to a device build of Harbor. The app
# loads it when it is there; simulator builds do not carry it. It is built on the probe/java-ios branch: change the run
# and the checksum together. GitHub keeps the file for 90 days.
set -euo pipefail
# Without an app it only fetches and checks the file, so that a missing one fails the build before the long part.
app=${1:-}
run=53340013848
checksum=9093236666c8ecd5a44647d883115370b8e3f736e73bc2ddc3ba85e3070607ac
[[ -f ios/build/java/HarborJava.framework.zip ]] || gh run download "$run" --repo "$GITHUB_REPOSITORY" --name harbor-java --dir ios/build/java
echo "$checksum  ios/build/java/HarborJava.framework.zip" | shasum -a 256 -c -
[[ -n "$app" ]] || exit 0
mkdir -p "$app/Frameworks"
unzip -q ios/build/java/HarborJava.framework.zip -d "$app/Frameworks"
