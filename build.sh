#!/usr/bin/env bash
set -eu -o pipefail

source .build_config

# Show env
pwd
whoami
echo $PATH
echo $HOME

# Argument parser from https://stackoverflow.com/questions/192249/how-do-i-parse-command-line-arguments-in-bash/29754866#29754866
! getopt --test > /dev/null
if [[ ${PIPESTATUS[0]} -ne 4 ]]; then
    echo 'I’m sorry, `getopt --test` failed in this environment.'
    exit 1
fi

OPTIONS=dlipra:t:
LONGOPTS=debug,local-sdk,install-deps,prepare-only,resume,arch:,target:

! PARSED=$(getopt --options=$OPTIONS --longoptions=$LONGOPTS --name "$0" -- "$@")
if [[ ${PIPESTATUS[0]} -ne 0 ]]; then
    exit 2
fi
eval set -- "$PARSED"

ARCH=- TARGET=- DEBUG=n LOCAL_SDK=n INSTALL_DEPS=n PREPARE_ONLY=n RESUME=n

while true; do
    case "$1" in
        -d|--debug)
            DEBUG=y
            shift
            ;;
        -l|--local-sdk)
            LOCAL_SDK=y
            shift
            ;;
        -i|--install-deps)
            INSTALL_DEPS=y
            shift
            ;;
        -p|--prepare-only)
            PREPARE_ONLY=y
            shift
            ;;
        -r|--resume)
            RESUME=y
            shift
            ;;
        -a|--arch)
            ARCH="$2"
            shift 2
            ;;
        -t|--target)
            TARGET="$2"
            shift 2
            ;;
        --)
            shift
            break
            ;;
        *)
            echo "Programming error"
            exit 3
            ;;
    esac
done

if [[ "$ARCH" != "arm64" ]] && [[ "$ARCH" != "arm" ]] && [[ "$ARCH" != "x86" ]]; then
    echo "Wrong architecture"
    exit 4
fi

if [[ "$TARGET" != "chrome_modern_target" ]] && [[ "$TARGET" != "chrome_public_apk_target" ]] && [[ "$TARGET" != "trichrome_chrome_apk_target" ]] && [[ "$TARGET" != "webview_target" ]] && [[ "$TARGET" != "trichrome_webview_target" ]] && [[ "$TARGET" != "all" ]]; then
    echo "Wrong target"
    exit 5
fi

# 64-bit TriChrome
if [[ "$ARCH" == "arm64" ]]; then
  if [[ "$TARGET" == "trichrome_chrome_apk_target" ]]; then
    TARGET_EXPANDED=${trichrome_chrome_64_apk_target}
  elif [[ "$TARGET" == "trichrome_webview_target" ]]; then
    TARGET_EXPANDED=${trichrome_webview_64_target}
  else
    TARGET_EXPANDED=${!TARGET}
  fi
else
  TARGET_EXPANDED=${!TARGET}
fi

echo "arch: $ARCH, target: $TARGET, target expanded: ${TARGET_EXPANDED}, debug: $DEBUG, local sdk: $LOCAL_SDK"

path_modified=false
# Absolute repo root. prepare_repos is retried up to 10 times and every
# path in it is relative, so each attempt must start here no matter
# where a failed attempt left the shell (a return from inside a pushd
# used to leak the directory, and the next attempt then cloned into
# src/third_party/src/... and died on the depot_tools symlink).
BUILD_ROOT="$(pwd -P)"
OLD_PATH="$PATH"
OLD_PYTHONPATH="${PYTHONPATH-}"
OLD_PYTHONPATH_SET="${PYTHONPATH+set}"

function prepare_repos {
  # Retry safety: drop any directory stack a failed attempt leaked,
  # go back to the repo root, and undo its PATH/PYTHONPATH changes.
  # Only called from the top-level retry loop, never inside a pushd.
  while popd >/dev/null 2>&1; do :; done
  cd "$BUILD_ROOT" || return $?
  reverse_change
  echo "prepare_repos: attempt starting in $PWD"

  git config --global http.lowSpeedLimit 1000
  git config --global http.lowSpeedTime 900

  declare -a arr=("depot_tools" "src" "ungoogled-chromium" ".cipd" ".gclient_entries")
  for dname in "${arr[@]}"
  do
    if [[ -e "$dname" || -L "$dname" ]]
    then
      echo "Removing $dname"
      rm -rf "$dname" || return $?
    fi
  done

  path_modified=false

  ## Clone ungoogled-chromium repo
  git clone https://github.com/ungoogled-software/ungoogled-chromium.git -b ${ungoogled_chromium_version}-${ungoogled_chromium_revision} \
   || return $?

  CHROMIUM_SOURCE="${CHROMIUM_SOURCE:-https://chromium.googlesource.com/chromium/src.git}"
  mkdir -p src || return $?
  pushd src || return $?
  git init -q || { popd; return 1; }
  git remote add origin "${CHROMIUM_SOURCE}" 2>/dev/null \
    || git remote set-url origin "${CHROMIUM_SOURCE}" \
    || { popd; return 1; }
  case "${CHROMIUM_SOURCE}" in
    *github.com*) _alt="https://chromium.googlesource.com/chromium/src.git" ;;
    *)            _alt="https://github.com/chromium/chromium.git" ;;
  esac
  git fetch --depth 1 --no-tags "${CHROMIUM_SOURCE}" \
      "+refs/tags/${chromium_version}:refs/tags/${chromium_version}" \
    || { echo "primary source failed, falling back to ${_alt}"
         git remote set-url origin "${_alt}"
         git fetch --depth 1 --no-tags "${_alt}" \
             "+refs/tags/${chromium_version}:refs/tags/${chromium_version}"; } \
    || { popd; return 1; }
  git checkout -q "${chromium_version}" || { popd; return 1; }
  popd || return $?

  ## Fetch depot-tools
  depot_tools_commit=$(grep 'depot_tools.git' src/DEPS | cut -d\' -f8)
  [ -n "${depot_tools_commit}" ] || { echo "FATAL: depot_tools commit not found in src/DEPS"; return 1; }
  mkdir -p depot_tools || return $?
  pushd depot_tools || return $?
  git init || { popd; return 1; }
  git remote add origin https://chromium.googlesource.com/chromium/tools/depot_tools.git 2>/dev/null \
    || git remote set-url origin https://chromium.googlesource.com/chromium/tools/depot_tools.git \
    || { popd; return 1; }
  git fetch --depth 1 --no-tags origin "${depot_tools_commit}" || { popd; return 1; }
  git reset --hard FETCH_HEAD || { popd; return 1; }
  popd || return $?
  # Save the pre-prepare environment once; a retry must not stack
  # depot_tools onto PATH/PYTHONPATH again or save the modified
  # PATH as the one reverse_change restores to.
  if [ "$path_modified" != true ]; then
    OLD_PATH="$PATH"
    OLD_PYTHONPATH="${PYTHONPATH-}"
    OLD_PYTHONPATH_SET="${PYTHONPATH+set}"
  fi
  case ":$PATH:" in
    *":$BUILD_ROOT/depot_tools:"*) ;;
    *) export PATH="$BUILD_ROOT/depot_tools:$PATH" ;;
  esac
  case ":${PYTHONPATH-}:" in
    *":$BUILD_ROOT/depot_tools:"*) ;;
    *) export PYTHONPATH="$BUILD_ROOT/depot_tools${PYTHONPATH:+:$PYTHONPATH}" ;;
  esac
  path_modified=true
  pushd src/third_party || return $?
  # Idempotent: replace a stale symlink from an earlier attempt.
  # A real file/dir here is unexpected (custom_deps disables the
  # gclient checkout), so let ln fail loudly on it -- but balance
  # the pushd either way so the retry starts from the repo root.
  if [ -L depot_tools ]; then
    rm -f depot_tools || { popd; return 1; }
  fi
  ln -s ../../depot_tools depot_tools || { popd; return 1; }
  popd || return $?
  cd "$BUILD_ROOT" || return $?

  git config --global http.lowSpeedTime 120
  DEPOT_TOOLS_UPDATE=0 gclient sync -D --no-history --nohooks --shallow
  _sync_rc=$?
  git config --global http.lowSpeedTime 900
  [ $_sync_rc -eq 0 ] || return $_sync_rc

  sed -i 's#http://airlock-proxy\.uplink\.goog:999/npm/artifact-foundry-prod/ah-3p-staging-npm/#https://registry.npmjs.org/#g' src/third_party/node/package-lock.json || return $?
  ( src/third_party/node/update_npm_deps ) || return $?
  # Chromium 159: devtools-frontend no longer uses rollup; node_modules
  # comes from a GCS archive expanded by gclient sync (recursedeps).
  # Assert it landed, using the same sentinel as upstream's
  # ensure_node_modules.py hook.
  [ -f "src/third_party/devtools-frontend/src/node_modules/typescript/package.json" ] \
    || { echo "FATAL: devtools-frontend node_modules archive missing"; return 1; }
  python3 src/build/util/lastchange.py -o src/build/util/LASTCHANGE || return $?
  vpython3 src/tools/download_optimization_profile.py --newest_state=src/chrome/android/profiles/newest.txt --local_state=src/chrome/android/profiles/local.txt --output_name=src/chrome/android/profiles/afdo.prof --gs_url_base=chromeos-prebuilt/afdo-job/llvm || return $?
  vpython3 src/tools/download_optimization_profile.py --newest_state=src/chrome/android/profiles/arm.newest.txt --local_state=src/chrome/android/profiles/arm.local.txt --output_name=src/chrome/android/profiles/arm.afdo.prof --gs_url_base=chromeos-prebuilt/afdo-job/llvm || return $?
  python3 src/build/util/lastchange.py -m GPU_LISTS_VERSION --revision-id-only --header src/gpu/config/gpu_lists_version.h || return $?
  python3 src/build/util/lastchange.py -m SKIA_COMMIT_HASH -s src/third_party/skia --header src/skia/ext/skia_commit_hash.h || return $?
  python3 src/build/util/lastchange.py -m DAWN_COMMIT_HASH -s src/third_party/dawn --revision src/gpu/webgpu/DAWN_VERSION --header src/gpu/webgpu/dawn_commit_hash.h || return $?
  python3 src/tools/clang/scripts/update.py || return $?
  python3 src/build/linux/sysroot_scripts/install-sysroot.py --arch=amd64 || return $?
  python3 src/build/linux/sysroot_scripts/install-sysroot.py --arch=i386 || return $?
  python3 src/v8/tools/builtins-pgo/download_profiles.py download --depot-tools "$(pwd -P)/depot_tools" --check-v8-revision --quiet || return $?
  # gclient sync already expands the current UnindexedRules from GCS;
  # only fall back to the bundled copy if it is missing (the bundled
  # one is older and would downgrade the ruleset).
  _unindexed="src/third_party/subresource-filter-ruleset/data/UnindexedRules"
  if [ ! -f "${_unindexed}" ]; then
    mkdir -p "$(dirname "${_unindexed}")" || return $?
    cp misc/UnindexedRules "${_unindexed}" || return $?
  fi
  [ -f "${_unindexed}" ] || { echo "FATAL: UnindexedRules missing"; return 1; }
}

function reverse_change {
  # Undo everything a prepare_repos attempt may have leaked: the
  # directory stack, the working directory, and PATH/PYTHONPATH.
  while popd >/dev/null 2>&1; do :; done
  cd "$BUILD_ROOT" 2>/dev/null || true
  if [ "$path_modified" = true ] ; then
    export PATH="$OLD_PATH"
    if [ -n "${OLD_PYTHONPATH_SET:-}" ]; then
      export PYTHONPATH="$OLD_PYTHONPATH"
    else
      unset PYTHONPATH
    fi
    path_modified=false
  fi
}

output_folder="out/Default"
uc_keystore="$PWD/../uc_keystore/uc-release-key.keystore"
stamp_file="src/${output_folder}/.build-stamp"

build_fingerprint() {
  printf '%s\n' "${chromium_version}-${ungoogled_chromium_android_revision}"
  ( cat patches/series; find patches -name '*.patch' -type f | sort | xargs cat ) | sha256sum | cut -d' ' -f1
  cat build.sh .build_config .gclient android_flags.gn android_flags.release.gn \
      android_flags.debug.gn lumo/branding/brand_pass.py \
      lumo/branding/lumo_flag_translations.json 2>/dev/null | sha256sum | cut -d' ' -f1
}

if [ "$RESUME" = y ]; then
    if [ ! -f "$stamp_file" ] || [ ! -f "src/out/Default/args.gn" ] || [ ! -d "src/third_party" ]; then
        echo "FATAL: --resume but the build tree is incomplete."
        echo "  stamp:      $([ -f "$stamp_file" ] && echo present || echo MISSING)"
        echo "  args.gn:    $([ -f src/out/Default/args.gn ] && echo present || echo MISSING)"
        echo "  src tree:   $([ -d src/third_party ] && echo present || echo MISSING)"
        echo "  If these vanished between runs, actions/checkout wiped them: its default"
        echo "  clean:true runs 'git clean -ffdx', and -x deletes gitignored paths like /src/."
        echo "  The workflow sets clean: false to prevent this. Start a clean build (resume: no)."
        exit 7
    fi
    want=$(build_fingerprint | sha256sum | cut -d' ' -f1)
    have=$(grep -m1 '^fingerprint ' "$stamp_file" | awk '{print $2}')
    if [ "$want" != "$have" ]; then
        echo "FATAL: inputs changed since this build was stamped - resuming would mix old and new objects."
        echo "  stamped:  $have"
        echo "  current:  $want"
        echo "  Start a clean build instead (resume: no)."
        exit 8
    fi
    echo "=== resuming verified build ==="
    cat "$stamp_file"
    printf 'session    %s  run %s  resumed at %s objects\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${GITHUB_RUN_NUMBER:-local}" \
        "$(find src/out/Default -name '*.o' 2>/dev/null | wc -l)" >> "$stamp_file"
else
    # Run preparation
    for i in $(seq 1 10); do prepare_repos && s=0 && break || s=$? && reverse_change && sleep 120; done; (exit $s)
fi

if [ "$INSTALL_DEPS" = y ]; then
    export DEBIAN_FRONTEND=noninteractive
    if ! command -v apt-get >/dev/null 2>&1; then
        echo "FATAL: --install-deps needs apt. Chromium's own build/install-build-deps.py"
        echo "  installs via apt-get and supports Debian/Ubuntu only, so there is nothing"
        echo "  to call on this system."
        echo "  Install the packages listed in README.md by hand (dnf/pacman lists are there),"
        echo "  then run again without --install-deps. Everything after this step is distro-agnostic."
        exit 9
    fi
    if [ "$(id -u)" -ne 0 ] && ! sudo -n true 2>/dev/null; then
        echo "FATAL: --install-deps needs root or passwordless sudo, or it will hang on a password prompt."
        echo "  run it by hand:  ( cd src && ./build/install-build-deps.sh --no-prompt --android --unsupported )"
        echo "  or allow apt:    echo 'USER ALL=(ALL) NOPASSWD: /usr/bin/apt-get, /usr/bin/dpkg' | sudo tee /etc/sudoers.d/chromium-deps"
        exit 6
    fi
    apt-get -qq install -y lsb-release file 2>/dev/null \
        || sudo -n apt-get -qq install -y lsb-release file
    ( cd src && ./build/install-build-deps.sh --no-prompt --android --unsupported ) || exit $?
fi

if [ "$RESUME" != y ]; then
  ## Lumo: ungoogled-chromium removal (build #10): the upstream patch set,
  ## pruning and domain substitution are no longer applied at all. The
  ## ungoogled-chromium clone above is kept only as a tools provider
  ## (utils/patches.py). patches/Other/ungoogled-main-repo-fix.patch only
  ## edited that repo's flags.gn/pruning.list, so it is gone too:
  #patch -p1 --ignore-whitespace -i patches/Other/ungoogled-main-repo-fix.patch --no-backup-if-mismatch
  # Remove the cache file if exists
  cache_file="domsubcache.tar.gz"
  if [[ -f ${cache_file} ]] ; then
      rm ${cache_file}
  fi

  # Lumo: binary pruning removed (build #10)
  #python3 ungoogled-chromium/utils/prune_binaries.py src ungoogled-chromium/pruning.list --keep-contingent-paths || true
# Lumo: upstream ungoogled patch application and domain substitution
# removed entirely (build #10). Previously this block disabled 7 core
# patches for microG, applied ungoogled-chromium/patches, filtered the
# substitution lists via _mg_desub and ran domain_substitution.py.
# With no substitution, Google URLs in the source stay intact, so the
# verification greps further below now assert the pristine state.

  # Additional Source Patches
  ## Extra fixes for Chromium source
  python3 ungoogled-chromium/utils/patches.py apply src patches
  ## Second pruning list -- Lumo: removed (build #10)
  #pruning_list_2="pruning_2.list"
  #python3 ungoogled-chromium/utils/prune_binaries.py src ${pruning_list_2} --keep-contingent-paths || true
  ## Second domain substitution list -- Lumo: removed (build #10)
  #substitution_list_2="domain_sub_2.list"
  # Remove the cache file if exists
  cache_file="domsubcache.tar.gz"
  if [[ -f ${cache_file} ]] ; then
      rm ${cache_file}
  fi
  #python3 ungoogled-chromium/utils/domain_substitution.py apply -r ungoogled-chromium/domain_regex.list -f ${substitution_list_2} -c ${cache_file} src

  # Chromium 159 removed components/privacy_sandbox entirely; only
  # recreate the (pruned) attestations file if its directory exists.
  psa_dat="src/components/privacy_sandbox/privacy_sandbox_attestations/preload/privacy-sandbox-attestations.dat"
  if [[ -d $(dirname "${psa_dat}") && ! -f ${psa_dat} ]]; then
    : > ${psa_dat}
  fi

  # Restore signin/safe_browsing files the series may have touched, so
  # the MicroG layer applies against pristine context. Per-file (a
  # multi-pathspec checkout is atomic and silently restores nothing if
  # one path moves). account_tracker_service.cc and
  # primary_account_manager.cc are intentionally NOT restored: the
  # series' [[maybe_unused]] src-fixes on them must survive.
  for _rf in \
      components/signin/public/base/signin_pref_names.h \
      components/signin/public/base/signin_pref_names.cc \
      components/safe_browsing/core/common/safe_browsing_prefs.h \
      components/safe_browsing/core/common/safe_browsing_prefs.cc \
      components/signin/internal/identity_manager/profile_oauth2_token_service.cc \
      components/signin/internal/identity_manager/primary_account_mutator_impl.cc \
      components/signin/public/base/signin_prefs.cc \
      components/signin/public/base/BUILD.gn; do
    ( cd src && git checkout HEAD -- "$_rf" ) \
      || { echo "FATAL: restore failed: $_rf"; exit 1; }
  done

while read -r _mp; do
  case "$_mp" in ''|'#'*) continue;; esac
  _f="patches/MicroG/$_mp"
  [ -f "$_f" ] || { echo "FATAL: missing microG patch: $_mp"; exit 1; }
  if   ( cd src && git apply --whitespace=nowarn "../$_f" ) 2>/dev/null; then echo "microG: applied $_mp"
  elif ( cd src && git apply --3way --whitespace=nowarn "../$_f" ) 2>/dev/null; then echo "microG: applied 3way $_mp"
  elif ( cd src && patch -p1 --forward --no-backup-if-mismatch -i "../$_f" >/tmp/mg.out 2>&1 ); then echo "microG: applied patch $_mp"
  else tail -40 /tmp/mg.out 2>/dev/null; echo "FATAL: microG patch failed: $_mp"; exit 1; fi
done < patches/MicroG/series

[ -f src/components/signin/public/android/java/src/org/chromium/components/signin/MicroGAccountManagerDelegate.java ] \
  || { echo "FATAL: microG delegate missing"; exit 1; }
grep -q "app.revanced.android.gms" src/chrome/android/java/AndroidManifest.xml \
  && grep -q "app.morphe.android.gms" src/chrome/android/java/AndroidManifest.xml \
  && grep -q "app.lumo.android.gms" src/chrome/android/java/AndroidManifest.xml \
  || { echo "FATAL: manifest spoofing missing (need Lumo MicroG, Morphe MicroG 8 and legacy names)"; exit 1; }
[ -f src/components/signin/public/android/java/src/org/chromium/components/signin/MicroGFlavor.java ] \
  || { echo "FATAL: MicroGFlavor missing"; exit 1; }
grep -q "is_signin_allowed = pref_service_->GetBoolean" \
  src/components/signin/internal/identity_manager/primary_account_mutator_impl.cc \
  || { echo "FATAL: signin gate hardcoded false"; exit 1; }
grep -q '"signin_pref_names.cc"' src/components/signin/public/base/BUILD.gn \
  || { echo "FATAL: signin_pref_names.cc not in BUILD"; exit 1; }
echo "microG: layer verified"

for _layer in Extensions Extensions/Ultimatum Extensions/misc Extensions/helium Own; do
  [ -d "patches/$_layer" ] && [ -f "patches/$_layer/series" ] || continue
  while read -r _ep; do
    case "$_ep" in ''|'#'*) continue;; esac
    _f="patches/$_layer/$_ep"
    [ -f "$_f" ] || { echo "FATAL: missing $_layer patch: $_ep"; exit 1; }
    if   ( cd src && git apply --whitespace=nowarn "../$_f" ) 2>/dev/null; then echo "$_layer: applied $_ep"
    elif ( cd src && git apply --3way --whitespace=nowarn "../$_f" ) 2>/dev/null; then echo "$_layer: applied 3way $_ep"
    elif ( cd src && patch -p1 --forward --no-backup-if-mismatch -i "../$_f" >/tmp/ext.out 2>&1 ); then echo "$_layer: applied patch $_ep"
    else tail -40 /tmp/ext.out 2>/dev/null; echo "FATAL: $_layer patch failed: $_ep"; exit 1; fi
  done < "patches/$_layer/series"
  echo "$_layer: layer applied"
done

# Lumo: Thorium ffmpeg decoders (HEVC parser/decoder, AC3/EAC3).
# These patches are rooted at src/third_party/ffmpeg, not src.
while read -r _ep; do
  case "$_ep" in ''|'#'*) continue;; esac
  _f="patches/ffmpeg/$_ep"
  [ -f "$_f" ] || { echo "FATAL: missing ffmpeg patch: $_ep"; exit 1; }
  if   ( cd src/third_party/ffmpeg && git apply --whitespace=nowarn "../../../$_f" ) 2>/dev/null; then echo "ffmpeg: applied $_ep"
  elif ( cd src/third_party/ffmpeg && git apply --3way --whitespace=nowarn "../../../$_f" ) 2>/dev/null; then echo "ffmpeg: applied 3way $_ep"
  elif ( cd src/third_party/ffmpeg && patch -p1 --forward --no-backup-if-mismatch -i "../../../$_f" >/tmp/ff.out 2>&1 ); then echo "ffmpeg: applied patch $_ep"
  else tail -40 /tmp/ff.out 2>/dev/null; echo "FATAL: ffmpeg patch failed: $_ep"; exit 1; fi
done < patches/ffmpeg/series
echo "ffmpeg: layer applied"

# Fail in prep, not hours later at link time, if the ffmpeg layer did
# not land (build #56 died on a missing hevc pred source this way).
for _ff_src in libavcodec/x86/hevc/pred_init.c \
               libavcodec/x86/hevc/pred.asm \
               libavcodec/riscv/hevcdsp_idct_rvv.S; do
  grep -q "\"$_ff_src\"" src/third_party/ffmpeg/ffmpeg_generated.gni \
    || { echo "FATAL: ffmpeg source missing from gni: $_ff_src"; exit 1; }
done
for _ff_cfg in android/arm64 linux/x64; do
  grep -q "#define CONFIG_HEVC_DECODER 1" \
    "src/third_party/ffmpeg/chromium/config/Chrome/$_ff_cfg/config_components.h" \
    || { echo "FATAL: HEVC decoder not enabled for $_ff_cfg"; exit 1; }
  grep -q "#define CONFIG_AC3_DECODER 1" \
    "src/third_party/ffmpeg/chromium/config/Chrome/$_ff_cfg/config_components.h" \
    || { echo "FATAL: AC3 decoder not enabled for $_ff_cfg"; exit 1; }
done
echo "ffmpeg: layer verified"

grep -q "is_desktop_android_thorium" src/build/config/chrome_build.gni \
  || { echo "FATAL: desktop-android buildflags missing"; exit 1; }
grep -q "base::FEATURE_ENABLED_BY_DEFAULT" \
  <(sed -n '/kEnableExtensionsAndroid/,/^#endif/p' src/extensions/common/extension_features.cc) \
  || { echo "FATAL: extensions not enabled by default"; exit 1; }
# Chromium 159 removed the "extension-mime-request-handling" switch this
# used to key off; enable-crx-install-by-default now allows off-store
# installs directly in IsOffstoreInstallAllowed.
grep -q 'allow off-store (CRX) installs by default' \
  src/chrome/browser/extensions/extension_management.cc \
  || { echo "FATAL: CRX install not enabled by default"; exit 1; }
grep -q "StartUpdateCheck(std::move(fetch))" src/extensions/browser/updater/extension_downloader.cc \
  || { echo "FATAL: extension downloader still disabled (disable-webstore-urls active?)"; exit 1; }
grep -q "clients2.google.com/service/update2/crx" src/extensions/common/extension_urls.cc \
  || { echo "FATAL: webstore update URL still domain-substituted"; exit 1; }
grep -q "http://www.google.com/update2/response" src/extensions/browser/updater/safe_manifest_parser.cc \
  || { echo "FATAL: update-manifest xmlns still domain-substituted (updates + store installs cannot parse responses)"; exit 1; }
grep -q 'CHROME_WEBSTORE_URL = "https://chromewebstore.google.com/"' \
  src/components/embedder_support/android/java/src/org/chromium/components/embedder_support/util/UrlConstants.java \
  || { echo "FATAL: Java-side webstore URL still domain-substituted (domain_sub_2.list not filtered?)"; exit 1; }
echo "extensions: layer verified"
grep -q "hbaibabencgllbiffdbomjkhpjkkdgbo" \
  src/chrome/browser/extensions/preinstalled_extensions.cc \
  || { echo "FATAL: GitHub Japanese preinstall missing"; exit 1; }
grep -q "AddLumoShieldExtension" \
  src/chrome/browser/extensions/component_loader.cc \
  && grep -q "mnjjemapfbdclbaicbfmiklhjmpmglmj" \
       src/chrome/common/extensions/extension_constants.h \
  && [ -f src/chrome/browser/resources/lumo_shield/manifest.json ] \
  || { echo "FATAL: Lumo shield companion missing"; exit 1; }
echo "lumo shield + github-ja: layer verified"
grep -rq "translate.googleapis.com" src/components/translate src/chrome/browser/translate \
  || { echo "FATAL: translate endpoint still domain-substituted"; exit 1; }
echo "translate: layer verified"
grep -q '"name": "Google"' src/third_party/search_engines_data/resources/definitions/prepopulated_engines.json \
  || { echo "FATAL: Google search engine still replaced by No Search"; exit 1; }
echo "search engine: Google present"
grep -q '"https://www.google.com/"' src/components/google/core/common/google_util.cc \
  || { echo "FATAL: Google base URL still domain-substituted (omnibox search would navigate to a qjz9zk host)"; exit 1; }
grep -q 'https://gemini.google.com/app' src/components/search_engines/template_url_starter_pack_data.cc \
  || { echo "FATAL: starter pack search URLs still domain-substituted"; exit 1; }
for _sf in components/google/core/common/google_util.cc \
           components/search_engines/template_url_starter_pack_data.cc \
           components/contextual_tasks/public/features.cc \
           components/lens/lens_features.cc; do
  [ -f "src/$_sf" ] || { echo "FATAL: search-related source missing: $_sf"; exit 1; }
  if grep -q 'qjz9zk' "src/$_sf"; then
    echo "FATAL: domain substitution leaked into search-related source: $_sf"; exit 1
  fi
done
echo "search URLs: intact"
# Lumo desktop-parity defaults (Own layer): tracking protection strict
# defaults, Safe Browsing extended-reporting opt-in off, DevTools ja.
grep -q "CookieControlsMode::kBlockThirdParty" \
  src/components/content_settings/core/browser/cookie_settings.cc \
  || { echo "FATAL: third-party cookies not blocked by default"; exit 1; }
grep -q "lumo_set_bool_if_default(prefs::kEnableDoNotTrack, true)" \
  src/chrome/browser/profiles/profile_impl.cc \
  || { echo "FATAL: tracking protection strict defaults missing"; exit 1; }
grep -q "kSafeBrowsingExtendedReportingOptInAllowed, false" \
  src/components/safe_browsing/core/common/safe_browsing_prefs.cc \
  || { echo "FATAL: Safe Browsing extended reporting opt-in not off by default"; exit 1; }
grep -q "defaultValue: 'ja'" \
  src/third_party/devtools-frontend/src/front_end/ui/settings/MainSettings.ts \
  || { echo "FATAL: DevTools default language is not ja"; exit 1; }
echo "lumo parity defaults: verified"

for _d in mdpi hdpi xhdpi xxhdpi xxxhdpi; do
  # Only the PNGs listed in chrome/android/BUILD.gn sources; the
  # monochrome PNG stays in misc/ (themed layer is wired below).
  cp "misc/app_icons/mipmap-${_d}/app_icon.png" \
     "misc/app_icons/mipmap-${_d}/layered_app_icon.png" \
     "misc/app_icons/mipmap-${_d}/layered_app_icon_background.png" \
     "src/chrome/android/java/res_chromium_base/mipmap-${_d}/"
done
# Themed (monochrome) icon: upstream themed_app_icon.xml is the Chromium
# shape.  Point it at the Lumo foreground bitmap instead; the launcher
# tints by alpha, so the L shape/placement matches the normal icon.
_themed="src/chrome/android/java/res_chromium_base/drawable/themed_app_icon.xml"
[ -f "$_themed" ] || { echo "FATAL: themed_app_icon.xml missing"; exit 1; }
cat > "$_themed" <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<bitmap xmlns:android="http://schemas.android.com/apk/res/android"
    android:src="@mipmap/layered_app_icon" />
EOF
# Foreground wrapper: upstream may inset the foreground; our PNG already
# carries the exact 2/3 placement, so make the wrapper a plain alias.
_fg="src/chrome/android/java/res_chromium_base/mipmap-nodpi/layered_app_icon_foreground.xml"
[ -f "$_fg" ] || { echo "FATAL: layered_app_icon_foreground.xml missing"; exit 1; }
cat > "$_fg" <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<bitmap xmlns:android="http://schemas.android.com/apk/res/android"
    android:src="@mipmap/layered_app_icon" />
EOF
# Round launcher icon: upstream puts the logo on a white background;
# Lumo matches the Windows icon (navy background) in both variants.
for _ic in src/chrome/android/java/res_base/drawable/ic_launcher.xml \
           src/chrome/android/java/res_base/drawable/ic_launcher_round.xml; do
  [ -f "$_ic" ] || { echo "FATAL: $_ic missing"; exit 1; }
  sed -i 's|android:drawable="@android:color/white"|android:drawable="@mipmap/layered_app_icon_background"|' "$_ic"
  grep -q 'layered_app_icon_background' "$_ic" \
    || { echo "FATAL: navy background not wired in $_ic"; exit 1; }
  grep -q '<monochrome' "$_ic" \
    || { echo "FATAL: monochrome layer missing in $_ic"; exit 1; }
done
# In-app product logos: upstream fre_product_logo / product_logo_name
# (first-run, sign-in, safety promo, autofill headers) and
# chromelogo16 (default favicon, custom-tab branding) are the
# Chromium orb; the notification small icon ic_chrome.xml is its
# silhouette; the quick-action widget preview image embeds it too.
for _d in mdpi hdpi xhdpi xxhdpi xxxhdpi; do
  cp "misc/brand_icons/drawable-${_d}/fre_product_logo.png" \
     "misc/brand_icons/drawable-${_d}/product_logo_name.png" \
     "src/components/browser_ui/styles/android/java/res_chromium/drawable-${_d}/"
  cp "misc/brand_icons/drawable-${_d}/chromelogo16.png" \
     "src/chrome/browser/ui/android/favicon/java/res/drawable-${_d}/"
done
cp misc/brand_icons/quick_action_search_widget_small_preview.png \
   src/chrome/browser/ui/android/quickactionsearchwidget/java/res/drawable-nodpi/
_ic_chrome="src/components/browser_ui/styles/android/java/res/drawable/ic_chrome.xml"
[ -f "$_ic_chrome" ] || { echo "FATAL: ic_chrome.xml missing"; exit 1; }
cat > "$_ic_chrome" <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="24dp"
    android:height="24dp"
    android:viewportWidth="24"
    android:viewportHeight="24"
    android:tint="@macro/default_icon_color">
  <path
      android:pathData="M6.75,4.5 L10.01,4.5 L10.01,16.16 L17.25,16.16 L17.25,19.5 L6.75,19.5 Z"
      android:fillColor="@android:color/white"/>
</vector>
EOF
echo "icons: applied"

# Lumo branding: replace the Chrome/Chromium product-name slot with
# Lumo in all user-visible strings (GRD messages, every locale's
# XTB translations re-keyed, Android values XML).  Runs after every
# patch layer so patch-added strings are covered too, and fails the
# build if an unprotected product-slot string survives.
python3 lumo/branding/brand_pass.py src \
  || { echo "FATAL: Lumo branding pass failed"; exit 1; }
echo "branding: applied"

  ## Configure output folder
  export PATH=$OLD_PATH  # remove depot_tools from PATH
  pushd src
  mkdir -p "${output_folder}"
  if [ "$DEBUG" = n ] ; then
      cat ../android_flags.gn ../android_flags.release.gn > "${output_folder}"/args.gn
      if [ -f ../../uc_keystore/keystore.gn ]; then
          cat ../../uc_keystore/keystore.gn >> "${output_folder}"/args.gn
      fi
  else
      cat ../android_flags.gn ../android_flags.debug.gn > "${output_folder}"/args.gn
  fi
  
if [ -n "${GOOGLE_DEFAULT_CLIENT_ID:-}" ] && [ -n "${GOOGLE_DEFAULT_CLIENT_SECRET:-}" ]; then
  # Secrets pasted into CI often carry a trailing newline, which
  # would break the generated args.gn ("Newline in string
  # constant"); these values never contain whitespace, so strip
  # all of it defensively.
  GOOGLE_DEFAULT_CLIENT_ID="$(printf '%s' "$GOOGLE_DEFAULT_CLIENT_ID" | tr -d '[:space:]')"
  GOOGLE_DEFAULT_CLIENT_SECRET="$(printf '%s' "$GOOGLE_DEFAULT_CLIENT_SECRET" | tr -d '[:space:]')"
  GOOGLE_API_KEY="$(printf '%s' "${GOOGLE_API_KEY:-}" | tr -d '[:space:]')"
  printf '\ngoogle_default_client_id = "%s"\n'     "$GOOGLE_DEFAULT_CLIENT_ID"     >> "${output_folder}"/args.gn
  printf 'google_default_client_secret = "%s"\n'    "$GOOGLE_DEFAULT_CLIENT_SECRET" >> "${output_folder}"/args.gn
  [ -n "${GOOGLE_API_KEY:-}" ] && printf 'google_api_key = "%s"\n' "$GOOGLE_API_KEY" >> "${output_folder}"/args.gn
  echo "microG: OAuth credentials injected from environment"
else
  echo "WARNING: no OAuth credentials in environment; google_default_client_id stays empty and microG sign-in will not work"
fi
printf '\ntarget_cpu="'"$ARCH"'"\n' >> "${output_folder}"/args.gn
  # android_override_version_name was removed in Chromium 159 (gn gen
  # --fail-on-unused-args rejects it); versionName now comes from
  # chrome/VERSION via chrome_version_name.

  buildtools/linux64/gn gen "${output_folder}" --fail-on-unused-args
  popd

  { echo "build      $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "version    ${chromium_version}-${ungoogled_chromium_android_revision}"
    echo "commit     $(git rev-parse HEAD 2>/dev/null || echo unknown)"
    echo "fingerprint $(build_fingerprint | sha256sum | cut -d' ' -f1)"
    echo "session    $(date -u +%Y-%m-%dT%H:%M:%SZ)  run ${GITHUB_RUN_NUMBER:-local}  clean start"
  } > "$stamp_file"
fi

if [ "$PREPARE_ONLY" = y ]; then
    cat "$stamp_file"
    echo "prepare complete, stopping before ninja"
    exit 0
fi

## Set compiler flags
export AR=${AR:=llvm-ar}
export NM=${NM:=llvm-nm}
export CC=${CC:=clang}
export CXX=${CXX:=clang++}
export CCACHE_CPP2=yes
export CCACHE_SLOPPINESS=time_macros

## Build
NINJA_JOBS="${NINJA_JOBS:-5}"
ninja_build() {
  _dir="$1"
  shift
  if [ -z "${NINJA_TIMEOUT:-}" ]; then
    "$ninja_bin" ${NINJA_JOBS:+-j ${NINJA_JOBS}} -C "$_dir" "$@"
    return
  fi
  _rc=0
  timeout -k 5m -s INT "$NINJA_TIMEOUT" \
    "$ninja_bin" ${NINJA_JOBS:+-j ${NINJA_JOBS}} -C "$_dir" "$@" || _rc=$?
  if [ "$_rc" = 124 ] || [ "$_rc" = 137 ]; then
    echo "ninja reached the ${NINJA_TIMEOUT} budget with work remaining"
    echo "status=running" >> "${GITHUB_OUTPUT:-/dev/null}"
    exit 0
  fi
  return $_rc
}
apk_out_folder="apk_out"
mkdir -p "${apk_out_folder}"
pushd src
ninja_bin="third_party/ninja/ninja"
if [[ "$TARGET" != "all" ]]; then
  if [ "${TARGET_EXPANDED}" = "${chrome_modern_target}" ]; then
    ninja_build "${output_folder}" "${TARGET_EXPANDED}" chrome_public_apk
  else
    ninja_build "${output_folder}" "${TARGET_EXPANDED}"
  fi
  if [[ "$TARGET" == "trichrome_chrome_bundle_target" ]] || [[ "$TARGET" == "chrome_modern_target" ]] || [[ "$TARGET" == "trichrome_chrome_apk_target" ]] || [[ "$TARGET" == "trichrome_webview_target" ]]; then
    if [ -f "$uc_keystore" ]; then
      bash ../bundle_generate_apk.sh -o "${output_folder}" -a "${ARCH}" -t "${TARGET_EXPANDED}"
    fi
  fi
  if [[ "$TARGET" != "webview_target" ]]; then
    _apk_src="${output_folder}/apks/release"
    [ -d "${_apk_src}" ] || _apk_src="${output_folder}/apks"
    find "${_apk_src}" -maxdepth 1 -iname "*.apk" -exec cp -f {} ../"${apk_out_folder}" \;
  else
    find ${output_folder}/apks -iname "*.apk" -exec cp -f {} ../"${apk_out_folder}" \;
  fi
else
  ninja_build "out/Default" "$chrome_modern_target"
  if [ -f "$uc_keystore" ]; then
    bash ../bundle_generate_apk.sh -o "${output_folder}" -a "${ARCH}" -t "$chrome_modern_target"
  fi
  ninja_build "out/Default" "$webview_target"
  ninja_build "out/Default" "$trichrome_webview_target"
  find ${output_folder}/apks/release -iname "*.apk" -exec cp -f {} ../"${apk_out_folder}" \;

  # arm64+TriChrome needs to be run separately, otherwise it will fail
  if [[ "$ARCH" != "arm64" ]]; then
    ninja_build "${output_folder}" "$trichrome_chrome_apk_target"
    find ${output_folder}/apks/release -iname "*.apk" -exec cp -f {} ../"${apk_out_folder}" \;
  fi
fi
popd

printf 'session    %s  run %s  BUILD COMPLETE\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${GITHUB_RUN_NUMBER:-local}" >> "$stamp_file"
echo "status=completed" >> "${GITHUB_OUTPUT:-/dev/null}"
echo "=== build provenance ==="
cat "$stamp_file"
