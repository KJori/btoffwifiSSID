#!/usr/bin/env bash
# Adds the APK built by ./build.sh to the F-Droid repository kept on the "fdroid" branch, served at
#   https://raw.githubusercontent.com/KJori/btoffwifiSSID/fdroid/repo
# Env: FDROID_KEYSTORE_B64  repo signing key (PKCS12, base64). Without it: dry run with a throwaway key.
#      PUBLISH=yes          push the result (only with the real key).
#      ANDROID_HOME         Android SDK; fdroidserver must be on PATH.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
APP=local.btoffonwifi
VC=$(grep -o 'android:versionCode="[0-9]*"' app/AndroidManifest.xml | grep -o '[0-9]*')
PASS=fdroidrepo   # the key file is the secret; its password adds nothing once the file leaks
SITE="$ROOT/fdroid-site"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

rm -rf "$SITE"
git worktree prune
if git fetch -q --depth 1 origin fdroid 2>/dev/null; then
    git worktree add -q --detach "$SITE" FETCH_HEAD
else
    echo "No fdroid branch yet: starting the repository"
    git worktree add -q --orphan -b fdroid-start "$SITE"
fi
cd "$SITE"

# Inputs: the APK for this versionCode (added once), metadata and icons (kept in sync).
mkdir -p repo/icons "metadata/$APP/en-US"
[ -e "repo/${APP}_${VC}.apk" ] || cp "$ROOT/BtOffOnWifi.apk" "repo/${APP}_${VC}.apk"
cp "$ROOT/fdroid/$APP.yml" "metadata/$APP.yml"
cp "$ROOT/fdroid/icon.png" "metadata/$APP/en-US/icon.png"   # app icon
rm -rf "metadata/$APP/en-US/phoneScreenshots"                # screenshots, in file-name order
mkdir -p "metadata/$APP/en-US/phoneScreenshots"
cp "$ROOT"/fdroid/screenshots/*.png "metadata/$APP/en-US/phoneScreenshots/"
cp "$ROOT/fdroid/icon.png" repo/icons/icon.png               # repo icon

# Other apps (fdroid/apps.txt: "owner/repo package" per line), built here from the newest commit on
# their default branch and signed with this repository's app key (signing/release.jks), so they need
# no secrets of their own. A versionCode already in the repo is not rebuilt. Listing: fdroid/<package>.yml
# from the app repo, icon and screenshots from its "screenshots" branch (rendered by its own CI).
AAPT2="${ANDROID_HOME:-$ROOT/sdk}/build-tools/34.0.0/aapt2"
APPS="$APP"
while read -r repo pkg _; do
    case "$repo" in ''|'#'*) continue ;; esac
    src="$TMP/src-$pkg"
    git clone -q --depth 1 "https://github.com/$repo.git" "$src"
    vc=$(grep -o 'android:versionCode="[0-9]*"' "$src/app/AndroidManifest.xml" | grep -o '[0-9]*')
    if [ ! -e "repo/${pkg}_${vc}.apk" ]; then
        (cd "$src" && KEYSTORE="$ROOT/signing/release.jks" KEYSTORE_PASS="${KEYSTORE_PASS:-btoffonwifi}" \
            ANDROID_SDK_ROOT="${ANDROID_HOME:-$ROOT/sdk}" ./build.sh)
        apk=$(ls "$src"/*.apk | head -1)
        got=""
        read -r got _ < <("$AAPT2" dump badging "$apk" | sed -n "s/^package: name='\([^']*\)'.*/\1/p") || true
        if [ "$got" != "$pkg" ]; then
            echo "::error title=F-Droid: $repo::built APK is '$got', expected '$pkg'"
            exit 1
        fi
        cp "$apk" "repo/${pkg}_${vc}.apk"
    fi
    rm -rf "metadata/$pkg" && mkdir -p "metadata/$pkg/en-US/phoneScreenshots"
    cp "$src/fdroid/$pkg.yml" "metadata/$pkg.yml"
    if git clone -q --depth 1 -b screenshots "https://github.com/$repo.git" "$TMP/shots-$pkg" 2>/dev/null; then
        cp "$TMP/shots-$pkg/icon.png" "metadata/$pkg/en-US/icon.png" 2>/dev/null || true
        cp "$TMP/shots-$pkg"/[0-9]-*.png "metadata/$pkg/en-US/phoneScreenshots/" 2>/dev/null || true
    fi
    echo "$repo: $pkg versionCode $vc"
    APPS="$APPS $pkg"
done < "$ROOT/fdroid/apps.txt"

# fdroid update copies screenshots from metadata/ into repo/ but never deletes: drop ones that are gone.
for a in $APPS; do
    for f in "repo/$a/en-US/phoneScreenshots/"*.png; do
        [ -e "$f" ] || continue
        [ -e "metadata/$a/en-US/phoneScreenshots/${f##*/}" ] || rm "$f"
    done
done

if git rev-parse -q --verify HEAD > /dev/null \
        && [ -z "$(git status --porcelain -- repo/*.apk repo/icons/icon.png metadata $(printf 'repo/%s ' $APPS))" ]; then
    echo "F-Droid repo is up to date ($APPS: same APKs, metadata and icons)"
    exit 0
fi

if [ -n "${FDROID_KEYSTORE_B64:-}" ]; then
    echo "$FDROID_KEYSTORE_B64" | base64 -d > "$TMP/repo.p12"
else
    echo "::warning title=F-Droid dry run::No FDROID_KEYSTORE_B64 secret: index signed with a throwaway key, nothing published."
    keytool -genkeypair -keystore "$TMP/repo.p12" -storetype PKCS12 -alias fdroidrepo -keyalg RSA \
        -keysize 2048 -validity 1 -storepass "$PASS" -keypass "$PASS" -dname "CN=throwaway" 2>/dev/null
    PUBLISH=no
fi

cat > config.yml <<EOF
repo_url: https://raw.githubusercontent.com/KJori/btoffwifiSSID/fdroid/repo
repo_name: KJori apps
repo_description: >-
  Apps by KJori, built and signed by GitHub Actions in their GitHub repositories
  (btoffwifiSSID, rbk-app)
archive_older: 0
repo_icon: icon.png
keystore: $TMP/repo.p12
repo_keyalias: fdroidrepo
keystorepass: $PASS
keypass: $PASS
keydname: CN=KJori F-Droid repo
sdk_path: ${ANDROID_HOME:-$ROOT/sdk}
EOF
chmod 600 config.yml
# fdroidserver releases differ on where repo_icon is looked up: repo/icons/ or the working folder.
cp repo/icons/icon.png icon.png
echo "fdroidserver $(pip show fdroidserver 2>/dev/null | sed -n 's/^Version: //p')"
fdroid update --pretty
rm -f config.yml icon.png

echo "Repository contents:"
ls repo
for a in $APPS; do
    grep -q "\"$a\"" repo/index-v2.json || { echo "::error::$a missing from index-v2.json"; exit 1; }
done

git add -A repo metadata
git -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
    commit -q -m "F-Droid repo: $(ls repo/*.apk | xargs -n1 basename | tr '\n' ' ')"
if [ "${PUBLISH:-no}" = "yes" ]; then
    git push -q origin HEAD:refs/heads/fdroid
    echo "Published versionCode $VC to the fdroid branch"
else
    echo "Dry run: not pushed"
fi
