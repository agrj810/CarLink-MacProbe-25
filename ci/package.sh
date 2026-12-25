#!/usr/bin/env bash
# Package the xcodebuild product into an ldid-signed IPA (TrollStore-ready) and publish a GitHub Release.
set -euo pipefail

APP="$(ls -d build/dd/Build/Products/Release-iphoneos/*.app | head -1)"
echo "APP=$APP"
ls -la "$APP" | head -40

rm -rf dist
mkdir -p dist/Payload
ditto "$APP" dist/Payload/xylink.app
rm -rf dist/Payload/xylink.app/PlugIns
rm -f dist/Payload/xylink.app/embedded.mobileprovision

BIN=dist/Payload/xylink.app/xylink
if [ ! -f "$BIN" ]; then
  echo "xylink executable not found, listing app dir:"
  ls -la dist/Payload/xylink.app
  exit 1
fi
chmod 755 "$BIN"

for f in certificate.p7b leaf.cer private.x963; do
  if [ ! -f "dist/Payload/xylink.app/Identity/$f" ]; then
    echo "Missing bundled MFi identity resource: Identity/$f"
    exit 1
  fi
done

case "$(uname -m)" in
  arm64) LDID_ASSET=ldid_macosx_arm64 ;;
  *)     LDID_ASSET=ldid_macosx_x86_64 ;;
esac
curl -fsSL -o ldid "https://github.com/ProcursusTeam/ldid/releases/download/v2.1.5-procursus8/${LDID_ASSET}"
chmod +x ldid
./ldid -S"$(pwd)/ci/entitlements.plist" "$BIN"
echo "--- entitlements check ---"
./ldid -e "$BIN" | head -60

(cd dist && zip -qry ../XYLink-iOS16.ipa Payload)
ls -la XYLink-iOS16.ipa
shasum -a 256 XYLink-iOS16.ipa | tee ci/ipa-sha256.txt

echo "--- Info.plist ---"
plutil -p dist/Payload/xylink.app/Info.plist | grep -E "CFBundleIdentifier|CFBundleShortVersionString|CFBundleVersion|MinimumOSVersion|CFBundleExecutable" || true

{
  echo "== ipa =="
  ls -la XYLink-iOS16.ipa
  unzip -l XYLink-iOS16.ipa | head -20
  echo "== built Info.plist =="
  plutil -p dist/Payload/xylink.app/Info.plist
  echo "== binary =="
  lipo -info "$BIN"
  otool -l "$BIN" | grep -A4 LC_BUILD_VERSION
  echo "== entitlements after ldid =="
  ./ldid -e "$BIN"
  echo "== carlink (carmode_link ABI behind oxp-clink static lib) =="
  nm "$BIN" 2>/dev/null | grep -c "_cm_link_" || true
  nm "$BIN" 2>/dev/null | grep "_cm_link_" | sort -u || true
  echo "== app files =="
  find dist/Payload/xylink.app -maxdepth 3 | head -120
} > ci/verify.txt 2>&1
wc -c ci/verify.txt

TAG="xylink-1.0.0-build-${RUN_NUMBER:-local}"
if ! gh release create "$TAG" XYLink-iOS16.ipa \
  --title "星愿Link 1.0.0 CI build #${RUN_NUMBER:-local}" \
  --notes "Automatic CarLink-only build from commit ${COMMIT_SHA:-unknown}; includes bundled MFi identity resources."; then
  gh release upload "$TAG" XYLink-iOS16.ipa --clobber
fi
echo "https://github.com/${GITHUB_REPOSITORY:-agrj810/CarLink-MacProbe-25}/releases/tag/$TAG" | tee ci/release-url.txt

echo "--- upload IPA to Filebin for direct download ---"
if curl -fsSL -X POST -H "filename: XYLink-iOS16.ipa" --data-binary @XYLink-iOS16.ipa https://filebin.net -o ci/filebin-upload.json; then
  python3 - <<'PYFB'
import json
j=json.load(open("ci/filebin-upload.json"))
bid=j.get("bin",{}).get("id")
if bid:
    url=f"https://filebin.net/{bid}/XYLink-iOS16.ipa"
    open("ci/filebin-url.txt","w").write(url+"\n")
    print("FILEBIN_URL="+url)
else:
    print("filebin response:",j)
PYFB
else
  echo "warning: filebin upload failed"
fi

echo "--- upload IPA to Gofile for download ---"
if GOFILE_SERVER="$(curl -fsSL https://api.gofile.io/servers | python3 -c 'import sys,json; print(json.load(sys.stdin)["data"]["servers"][0]["name"])')"; then
  if curl -fsSL -F "file=@XYLink-iOS16.ipa" "https://${GOFILE_SERVER}.gofile.io/contents/uploadfile" -o ci/gofile-upload.json; then
    python3 - <<'PY2'
import json
j=json.load(open("ci/gofile-upload.json"))
url=j.get("data",{}).get("downloadPage","")
if url:
    open("ci/gofile-url.txt","w").write(url+"\n")
    print("GOFILE_URL="+url)
else:
    print("gofile response:",j)
PY2
  else
    echo "warning: gofile upload failed"
  fi
else
  echo "warning: gofile server lookup failed"
fi