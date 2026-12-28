#!/usr/bin/env bash
set -euo pipefail

echo "=== microG smali patcher v5 (Lumo/Morphe/legacy MicroG packages) ==="
[ "$#" -ge 2 ] || { echo "Usage: $0 <input.apk> <output.apk> [keystore] [keystore_pass]"; exit 1; }
IN="$1"; OUT="$2"
KS="${3:-$HOME/.android/debug.keystore}"; KSPASS="${4:-android}"
NOSIGN=0; [ "${3:-}" = "--no-sign" ] && NOSIGN=1
GMS="com.google.android.gms"; MICROG_OLD="app.revanced.android.gms"

_sdk() {
  for _d in "src/third_party/android_sdk/public/build-tools" \
            "third_party/android_sdk/public/build-tools" \
            "${ANDROID_SDK_ROOT:-/nonexistent}/build-tools" \
            "${ANDROID_HOME:-/nonexistent}/build-tools"; do
    [ -d "$_d" ] || continue
    ls -d "$_d"/*/ 2>/dev/null | sort -V | tail -1
    return 0
  done
  return 0
}
_BT="$(_sdk || true)"
ZIPALIGN="${ZIPALIGN:-${_BT}zipalign}";  [ -x "$ZIPALIGN" ]  || ZIPALIGN=zipalign
APKSIGNER="${APKSIGNER:-${_BT}apksigner}"; [ -x "$APKSIGNER" ] || APKSIGNER=apksigner
echo "  build-tools: ${_BT:-<none found, using PATH>}"
command -v "$ZIPALIGN" >/dev/null 2>&1 || [ -x "$ZIPALIGN" ] \
  || { echo "FATAL: zipalign not found (looked in '${_BT:-}' and PATH)"; exit 1; }

SMALI_VER="${SMALI_VER:-3.0.9}"
SMALI_CACHE="${SMALI_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/microg-smali}"
_JAVA="$(command -v java 2>/dev/null || true)"   # `command -v` failing must not abort under set -e
[ -x "src/third_party/jdk/current/bin/java" ] && _JAVA="src/third_party/jdk/current/bin/java"
_fetch_jar() {
  _n="$1"; _j="$SMALI_CACHE/$_n-$SMALI_VER-fat.jar"
  [ -s "$_j" ] && { echo "$_j"; return 0; }
  mkdir -p "$SMALI_CACHE"
  curl -fsSL -o "$_j.tmp" \
    "https://github.com/baksmali/smali/releases/download/$SMALI_VER/$_n-$SMALI_VER-fat.jar" \
    && mv -f "$_j.tmp" "$_j" && { echo "$_j"; return 0; }
  rm -f "$_j.tmp"; return 1
}
if command -v baksmali >/dev/null 2>&1 && command -v smali >/dev/null 2>&1; then
  BAKSMALI="baksmali"; SMALI="smali"
else
  [ -n "$_JAVA" ] || { echo "FATAL: no java, cannot run smali"; exit 1; }
  _b=$(_fetch_jar baksmali) && _s=$(_fetch_jar smali) || {
    echo "FATAL: baksmali/smali unavailable and download failed"; exit 1; }
  BAKSMALI="$_JAVA -jar $_b"; SMALI="$_JAVA -jar $_s"
  echo "  using smali $SMALI_VER from $SMALI_CACHE"
fi
for _t in zip unzip; do
  command -v "$_t" >/dev/null 2>&1 || { echo "FATAL: $_t not found"; exit 1; }
done

[ -f "$IN" ] || { echo "no such archive: $IN"; exit 1; }
case "$IN" in *.aab|*.aab.microg) MODE=aab ;; *) MODE=apk ;; esac
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

echo "  in:  $IN"
echo "  out: $OUT"

echo "[1/5] extracting"
unzip -q "$IN" -d "$TMP/apk"
mapfile -t DEXES < <(cd "$TMP/apk" && find . -name 'classes*.dex' -printf '%P\n' 2>/dev/null | sort -V)
[ "${#DEXES[@]}" -gt 0 ] || { echo "  ERROR: no classes*.dex"; exit 1; }
echo "  mode: $MODE, dex files: ${#DEXES[@]}"

PATCHED_DEX=(); TOTAL=0; ALREADY=0

# GoogleAuthUtil (GMS auth-base AAR) keeps the GetToken ComponentName in one
# static field, initialized in <clinit> next to the account-type array that
# contains "cn.google". v3 rewrote that one package string to the legacy
# MicroG package. Morphe MicroG 8 renamed the package, so v4 instead rewrites
# the field's two reads (getToken and clearToken, both with a Context first
# argument) into a call to an injected helper that picks the package at
# runtime, using the same selection rule as MicroGFlavor in the Java code.
# v5 adds Lumo MicroG (app.lumo.android.gms) at the head of that rule: the
# first flavor holding an account wins in priority order Lumo MicroG, then
# Morphe MicroG 8, then legacy 7.x; with no account anywhere the
# highest-priority installed flavor wins; then stock GMS. The <clinit>
# string and the Play Services availability check are left untouched.
#
# R8 packs the primary dex to the 65536 method-reference limit, so adding a
# helper class (or even one new method reference) to it overflows smali
# reassembly ("Unsigned short value out of range: 65536", verified on the
# 2026-11-27 APK whose classes.dex sits exactly at the limit). When the
# target dex has no headroom, the GoogleAuthUtil class file is therefore
# moved to a sibling dex with headroom (same directory, so AAB splits stay
# intact) and the helper is injected there. GoogleAuthUtil is only reached
# on sign-in/token paths, after multidex is installed.
_write_helper() {
  mkdir -p "$1/app/lumo/microg"
  cat > "$1/app/lumo/microg/MicroGTokenResolver.smali" <<'SMALI_EOF'
.class public final Lapp/lumo/microg/MicroGTokenResolver;
.super Ljava/lang/Object;
.source "MicroGTokenResolver.java"

# Injected post-build by microg/apply_microg_smali_patch.sh. Implements the
# same MicroG selection rule as org.chromium.components.signin.MicroGFlavor:
# the first flavor holding an account wins in priority order Lumo MicroG
# (app.lumo.android.gms), Morphe MicroG 8 (app.morphe.android.gms), legacy
# 7.x (app.revanced.android.gms); with no account anywhere the
# highest-priority installed flavor wins; then stock GMS. Keep in sync.

.method private constructor <init>()V
    .registers 1
    invoke-direct {p0}, Ljava/lang/Object;-><init>()V
    return-void
.end method

.method public static resolveComponent(Landroid/content/Context;)Landroid/content/ComponentName;
    .registers 4
    invoke-static {p0}, Lapp/lumo/microg/MicroGTokenResolver;->selectPackage(Landroid/content/Context;)Ljava/lang/String;
    move-result-object v0
    new-instance v1, Landroid/content/ComponentName;
    const-string v2, "com.google.android.gms.auth.GetToken"
    invoke-direct {v1, v0, v2}, Landroid/content/ComponentName;-><init>(Ljava/lang/String;Ljava/lang/String;)V
    return-object v1
.end method

.method private static selectPackage(Landroid/content/Context;)Ljava/lang/String;
    .registers 7
    const-string v3, "app.lumo.android.gms"
    invoke-static {p0, v3}, Lapp/lumo/microg/MicroGTokenResolver;->isInstalled(Landroid/content/Context;Ljava/lang/String;)Z
    move-result v0
    const-string v3, "app.morphe.android.gms"
    invoke-static {p0, v3}, Lapp/lumo/microg/MicroGTokenResolver;->isInstalled(Landroid/content/Context;Ljava/lang/String;)Z
    move-result v1
    const-string v3, "app.revanced.android.gms"
    invoke-static {p0, v3}, Lapp/lumo/microg/MicroGTokenResolver;->isInstalled(Landroid/content/Context;Ljava/lang/String;)Z
    move-result v2
    if-eqz v0, :check_morphe_account
    const-string v3, "app.lumo"
    const-string v4, "content://app.lumo.android.gms.auth.accounts"
    invoke-static {p0, v3, v4}, Lapp/lumo/microg/MicroGTokenResolver;->hasAccounts(Landroid/content/Context;Ljava/lang/String;Ljava/lang/String;)Z
    move-result v3
    if-eqz v3, :check_morphe_account
    const-string v0, "app.lumo.android.gms"
    return-object v0
    :check_morphe_account
    if-eqz v1, :check_revanced_account
    const-string v3, "app.morphe"
    const-string v4, "content://app.morphe.android.gms.auth.accounts"
    invoke-static {p0, v3, v4}, Lapp/lumo/microg/MicroGTokenResolver;->hasAccounts(Landroid/content/Context;Ljava/lang/String;Ljava/lang/String;)Z
    move-result v3
    if-eqz v3, :check_revanced_account
    const-string v0, "app.morphe.android.gms"
    return-object v0
    :check_revanced_account
    if-eqz v2, :check_installed
    const-string v3, "app.revanced"
    const-string v4, "content://app.revanced.android.gms.auth.accounts"
    invoke-static {p0, v3, v4}, Lapp/lumo/microg/MicroGTokenResolver;->hasAccounts(Landroid/content/Context;Ljava/lang/String;Ljava/lang/String;)Z
    move-result v3
    if-eqz v3, :check_installed
    const-string v0, "app.revanced.android.gms"
    return-object v0
    :check_installed
    if-eqz v0, :check_morphe_installed
    const-string v0, "app.lumo.android.gms"
    return-object v0
    :check_morphe_installed
    if-eqz v1, :check_revanced_installed
    const-string v0, "app.morphe.android.gms"
    return-object v0
    :check_revanced_installed
    if-eqz v2, :stock_gms
    const-string v0, "app.revanced.android.gms"
    return-object v0
    :stock_gms
    const-string v0, "com.google.android.gms"
    return-object v0
.end method

.method private static isInstalled(Landroid/content/Context;Ljava/lang/String;)Z
    .registers 4
    :try_start
    invoke-virtual {p0}, Landroid/content/Context;->getPackageManager()Landroid/content/pm/PackageManager;
    move-result-object v0
    const/4 v1, 0x0
    invoke-virtual {v0, p1, v1}, Landroid/content/pm/PackageManager;->getPackageInfo(Ljava/lang/String;I)Landroid/content/pm/PackageInfo;
    move-result-object v0
    iget-object v0, v0, Landroid/content/pm/PackageInfo;->applicationInfo:Landroid/content/pm/ApplicationInfo;
    iget-boolean v0, v0, Landroid/content/pm/ApplicationInfo;->enabled:Z
    :try_end
    .catch Landroid/content/pm/PackageManager$NameNotFoundException; {:try_start .. :try_end} :catch
    return v0
    :catch
    const/4 v0, 0x0
    return v0
.end method

.method private static hasAccounts(Landroid/content/Context;Ljava/lang/String;Ljava/lang/String;)Z
    .registers 7
    :try_start
    invoke-static {p0}, Landroid/accounts/AccountManager;->get(Landroid/content/Context;)Landroid/accounts/AccountManager;
    move-result-object v0
    invoke-virtual {v0, p1}, Landroid/accounts/AccountManager;->getAccountsByType(Ljava/lang/String;)[Landroid/accounts/Account;
    move-result-object v0
    array-length v0, v0
    if-lez v0, :provider
    const/4 v0, 0x1
    goto :return
    :provider
    invoke-virtual {p0}, Landroid/content/Context;->getContentResolver()Landroid/content/ContentResolver;
    move-result-object v0
    invoke-static {p2}, Landroid/net/Uri;->parse(Ljava/lang/String;)Landroid/net/Uri;
    move-result-object v1
    const-string v2, "get_accounts"
    const/4 v3, 0x0
    invoke-virtual {v0, v1, v2, p1, v3}, Landroid/content/ContentResolver;->call(Landroid/net/Uri;Ljava/lang/String;Ljava/lang/String;Landroid/os/Bundle;)Landroid/os/Bundle;
    move-result-object v0
    if-eqz v0, :false
    const-string v1, "accounts"
    invoke-virtual {v0, v1}, Landroid/os/Bundle;->getParcelableArray(Ljava/lang/String;)[Landroid/os/Parcelable;
    move-result-object v0
    if-eqz v0, :false
    array-length v0, v0
    if-lez v0, :false
    const/4 v0, 0x1
    goto :return
    :false
    const/4 v0, 0x0
    :try_end
    .catch Ljava/lang/Exception; {:try_start .. :try_end} :catch
    :return
    return v0
    :catch
    const/4 v0, 0x0
    return v0
.end method
SMALI_EOF
}

# Reassemble PATCHED_DEX, repack and sign. Shared by the normal path and
# the helper-upgrade path below.
_finish() {
echo "[3/5] reassembling"
for dex in "${PATCHED_DEX[@]}"; do
  _flat="$(echo "${dex%.dex}" | tr / _)"
  if ! $SMALI a "$TMP/sm_$_flat" -o "$TMP/new_$_flat.dex" 2>"$TMP/smali.err"; then
    echo "  ERROR: smali failed on $dex"
    sed 's/^/    /' "$TMP/smali.err" | head -12
    exit 1
  fi
  cp "$TMP/new_$_flat.dex" "$TMP/apk/$dex"; echo "  rebuilt $dex"
done

echo "[4/5] repacking"
if [ "$MODE" = aab ]; then
  ( cd "$TMP/apk" && zip -r -q -9 "$TMP/patched.apk" . -x "META-INF/*" )
  cp -f "$TMP/patched.apk" "$OUT"
  echo "[5/5] bundle written (jarsigner signs it downstream)"
  echo "=== done ==="; echo "  $OUT ($(du -h "$OUT" | cut -f1))"
  exit 0
fi
rm -rf "$TMP/apk/META-INF"
( cd "$TMP/apk" && zip -r -q -0 "$TMP/patched.apk" resources.arsc assets/ lib/ 2>/dev/null || true
  cd "$TMP/apk" && zip -r -q -9 "$TMP/patched.apk" . -x resources.arsc -x "assets/*" -x "lib/*" -x "META-INF/*" )

if [ "$NOSIGN" = 1 ]; then
  echo "[5/5] aligning (no-sign: caller will sign)"
  "$ZIPALIGN" -f -p 4 "$TMP/patched.apk" "$OUT"
else
  echo "[5/5] aligning + signing"
  "$ZIPALIGN" -f -p 4 "$TMP/patched.apk" "$TMP/aligned.apk"
  "$APKSIGNER" sign --ks "$KS" --ks-pass "pass:$KSPASS" --out "$OUT" "$TMP/aligned.apk"
fi

echo "=== done ==="
echo "  $OUT ($(du -h "$OUT" | cut -f1))"
}

declare -A DEX_DIR=()
for dex in "${DEXES[@]}"; do
  d="$TMP/sm_$(echo "${dex%.dex}" | tr / _)"
  DEX_DIR["$dex"]="$d"
  $BAKSMALI d "$TMP/apk/$dex" -o "$d" >/dev/null 2>&1 || true
  if [ -d "$d" ] && grep -rlq 'Lapp/lumo/microg/MicroGTokenResolver;->resolveComponent' "$d" 2>/dev/null; then
    ALREADY=$((ALREADY+1))
  fi
done

if [ "$ALREADY" -gt 0 ]; then
  HELPER_DEX=""; HELPER_FILE=""
  for dex in "${DEXES[@]}"; do
    _hf="${DEX_DIR[$dex]}/app/lumo/microg/MicroGTokenResolver.smali"
    if [ -f "$_hf" ]; then HELPER_DEX="$dex"; HELPER_FILE="$_hf"; break; fi
  done
  if [ -n "$HELPER_FILE" ] && grep -q 'app\.lumo\.android\.gms' "$HELPER_FILE"; then
    echo "  already redirected (helper knows Lumo MicroG) -- nothing to do, passing input through"
    cp -f "$IN" "$OUT"
    echo "=== done (no-op) ==="
    exit 0
  fi
  if [ -n "$HELPER_FILE" ]; then
    # Redirected by v4 or earlier: the reads already point at the helper, but
    # the helper predates Lumo MicroG. Replace it in place and reassemble
    # just its dex; the new helper has the same class/method shape.
    echo "  already redirected, but helper predates Lumo MicroG -- upgrading it in $HELPER_DEX"
    _write_helper "${DEX_DIR[$HELPER_DEX]}"
    PATCHED_DEX=("$HELPER_DEX")
    _finish
    exit 0
  fi
  echo "!! ERROR: resolveComponent reads present but MicroGTokenResolver class not found."
  echo "   Refusing to guess; inspect the smali manually."
  exit 3
fi

# Locate the GoogleAuthUtil class and its ComponentName field. Class and
# field names are R8-obfuscated per build, so identify them structurally:
# a <clinit> that mentions "cn.google", loads the GMS (or, on an APK the v3
# patcher already ran on, the legacy MicroG) package string, and stores a
# ComponentName into a static field.
TARGET_DEX=""; TARGET_CLASS=""; TARGET_FIELD=""; TARGET_FILE=""
for dex in "${DEXES[@]}"; do
  d="${DEX_DIR[$dex]}"
  [ -d "$d" ] || continue
  target=$(python3 - "$d" "$GMS" "$MICROG_OLD" <<'PYEOF'
import os, re, sys
root, gms, old = sys.argv[1], sys.argv[2], sys.argv[3]
for dirpath, _, files in os.walk(root):
    for name in files:
        if not name.endswith('.smali'):
            continue
        path = os.path.join(dirpath, name)
        s = open(path, errors='replace').read()
        if '"cn.google"' not in s:
            continue
        m = re.search(r'\.method static constructor <clinit>\(\)V\n(.*?)\.end method', s, re.S)
        if not m:
            continue
        body = m.group(1)
        if ('"%s"' % gms) not in body and ('"%s"' % old) not in body:
            continue
        cls = re.search(r'^\.class .*?(L[^;]+;)', s, re.M)
        field = re.search(
            r'sput-object [vp][0-9]+, (L[^;]+;)->([A-Za-z0-9_$]+):Landroid/content/ComponentName;',
            body)
        if cls and field and cls.group(1) == field.group(1):
            print('%s %s %s' % (field.group(1), field.group(2),
                                os.path.relpath(path, root)))
            raise SystemExit
print('')
PYEOF
)
  if [ -n "$target" ]; then
    set -- $target
    TARGET_DEX="$dex"; TARGET_CLASS="$1"; TARGET_FIELD="$2"; TARGET_FILE="$3"
    break
  fi
done

if [ -z "$TARGET_DEX" ]; then
  echo "!! ERROR: GoogleAuthUtil target not found."
  echo "   Locate manually: grep -rl '\"cn.google\"' <smali_out>"
  exit 2
fi
echo "  [2/5] $TARGET_DEX: GoogleAuthUtil is $TARGET_CLASS, ComponentName field $TARGET_FIELD"

# Pick the destination dex: the target dex itself when it has method-ref
# headroom, otherwise the sibling dex (same directory) with the most.
DEST_DEX=$(python3 - "$TMP/apk" "$TARGET_DEX" "${DEXES[@]}" <<'PYEOF'
import os, struct, sys
apk, target, dexes = sys.argv[1], sys.argv[2], sys.argv[3:]
def headroom(dex):
    with open(os.path.join(apk, dex), 'rb') as f:
        header = f.read(0x64)
    return 65536 - struct.unpack_from('<I', header, 0x58)[0]
if headroom(target) > 128:
    print(target)
    raise SystemExit
prefix = os.path.dirname(target)
siblings = [d for d in dexes if os.path.dirname(d) == prefix]
best = max(siblings, key=headroom)
print(best if headroom(best) > 128 else '')
PYEOF
)
if [ -z "$DEST_DEX" ]; then
  echo "!! ERROR: no sibling dex with method-reference headroom for the helper."
  exit 3
fi

SRC_DIR="${DEX_DIR[$TARGET_DEX]}"
DEST_DIR="${DEX_DIR[$DEST_DEX]}"
if [ "$DEST_DEX" != "$TARGET_DEX" ]; then
  if [ -e "$DEST_DIR/$TARGET_FILE" ]; then
    echo "!! ERROR: $TARGET_FILE already exists in $DEST_DEX; refusing to move."
    exit 3
  fi
  echo "  [2/5] $TARGET_DEX is at the method-reference limit;"
  echo "        moving $TARGET_CLASS to $DEST_DEX with the helper"
  mkdir -p "$DEST_DIR/$(dirname "$TARGET_FILE")"
  mv "$SRC_DIR/$TARGET_FILE" "$DEST_DIR/$TARGET_FILE"
  PATCHED_DEX+=("$TARGET_DEX")
fi

n=$(python3 - "$DEST_DIR" "$TARGET_CLASS" "$TARGET_FIELD" <<'PYEOF'
import os, re, sys
root, cls, field = sys.argv[1], sys.argv[2], sys.argv[3]
sget = re.compile(
    r'^([ \t]*)sget-object ([vp][0-9]+), %s->%s:Landroid/content/ComponentName;[ \t]*$'
    % (re.escape(cls), re.escape(field)), re.M)
sites = []
for dirpath, _, files in os.walk(root):
    for name in files:
        if not name.endswith('.smali'):
            continue
        path = os.path.join(dirpath, name)
        s = open(path, errors='replace').read()
        for m in sget.finditer(s):
            # Enclosing method: last .method before the site.
            head = s.rfind('.method ', 0, m.start())
            decl = s[head:s.find('\n', head)] if head >= 0 else ''
            sig = re.search(r'([A-Za-z0-9_$<>]+)\(([^)]*)\)', decl)
            first_param = sig.group(2).split(';')[0] + ';' if sig and sig.group(2) else ''
            if first_param != 'Landroid/content/Context;':
                print('BADMETHOD %s %s' % (path, decl.strip()))
                raise SystemExit
            ctx_reg = 'p0' if ' static ' in decl else 'p1'
            sites.append((path, m, ctx_reg))
if len(sites) != 2:
    print('BADCOUNT %d' % len(sites))
    raise SystemExit
# Rewrite per file, last site first so offsets stay valid.
by_file = {}
for path, m, ctx_reg in sites:
    by_file.setdefault(path, []).append((m, ctx_reg))
for path, file_sites in by_file.items():
    s = open(path).read()
    for m, ctx_reg in sorted(file_sites, key=lambda t: -t[0].start()):
        indent, reg = m.group(1), m.group(2)
        replacement = (
            '%sinvoke-static {%s}, Lapp/lumo/microg/MicroGTokenResolver;'
            '->resolveComponent(Landroid/content/Context;)'
            'Landroid/content/ComponentName;\n'
            '%smove-result-object %s' % (indent, ctx_reg, indent, reg))
        s = s[:m.start()] + replacement + s[m.end():]
    open(path, 'w').write(s)
print(len(sites))
PYEOF
)
case "$n" in
  2)
    _write_helper "$DEST_DIR"
    echo "  [2/5] $DEST_DEX: redirected $n ComponentName reads to MicroGTokenResolver"
    TOTAL=$n
    case " ${PATCHED_DEX[*]:-} " in *" $DEST_DEX "*) ;; *) PATCHED_DEX+=("$DEST_DEX");; esac
    ;;
  BAD*)
    echo "!! ERROR: unexpected GoogleAuthUtil shape: $n"
    echo "   Refusing to guess; inspect the smali manually."
    exit 3
    ;;
  *)
    echo "!! ERROR: patcher returned unexpected result: $n"
    exit 3
    ;;
esac
echo "  redirected $TOTAL read(s) — availability checks left on real GMS (correct)"

_finish
