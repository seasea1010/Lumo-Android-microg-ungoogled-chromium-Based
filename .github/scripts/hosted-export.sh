#!/usr/bin/env bash
set -euo pipefail

_out="${GITHUB_WORKSPACE}/build-tree.tar.zst"
rm -f "$_out"

# The build-tree artifact of a public repository is downloadable by
# any authenticated GitHub user, and src/out/Default/args.gn carries
# the Google OAuth client id/secret and API key in plain text.
# Scrub those lines for the packed copy; hosted-import.sh re-injects
# them from the stage secrets after unpacking. The on-disk original
# is restored afterwards either way.
_args="${UGC_WORK}/src/out/Default/args.gn"
_args_bak=""
if [ -f "$_args" ]; then
    _args_bak="$(mktemp)"
    cp -a "$_args" "$_args_bak"
    sed -i -E '/^(google_default_client_id|google_default_client_secret|google_api_key|android_keystore_[a-z_]+)[[:space:]]*=/d' "$_args"
fi
_restore_args() {
    if [ -n "$_args_bak" ] && [ -f "$_args_bak" ]; then
        cp -a "$_args_bak" "$_args"
        rm -f "$_args_bak"
    fi
}
trap _restore_args EXIT

echo "::group::packing build tree"
( cd "${UGC_WORK}" && tar --format=posix -cf - --exclude='src/.git' \
      $(for d in src depot_tools ungoogled-chromium .cipd; do [ -e "$d" ] && printf '%s ' "$d"; done) ) \
  | zstd -T0 -3 -o "$_out"
ls -lh "$_out" | sed 's/^/  /'
echo "::endgroup::"

df -h / /mnt
