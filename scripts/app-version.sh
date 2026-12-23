#!/bin/bash
# Each app's version, from project.yml's YOMU_VERSION, MIRU_VERSION, KIKU_VERSION and HIKU_VERSION
# (an app's watch app, widgets and extension take its version). Sourced by upload-dev.sh and release.sh.
#
#   app_version <App> < project.yml      prints the version, or nothing when it isn't there
#   app_version_key <App>                prints the setting's name (YOMU_VERSION)

app_version_key() { printf '%s_VERSION' "$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')"; }

app_version() {
  sed -nE "s/^[[:space:]]*$(app_version_key "$1"):[[:space:]]*\"?([0-9.]+)\"?.*/\1/p" | head -1
}
