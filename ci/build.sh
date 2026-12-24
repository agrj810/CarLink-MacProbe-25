#!/usr/bin/env bash
# GitHub Actions macOS runner build for CarMode-Source (CarMode 5.0 reconstruction).
# Builds the Rust carmode_link static library, generates the Xcode project with XcodeGen,
# archives CarMode.app unsigned, then signs/packages/releases an ldid IPA.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

push_status() {
  local result="$1"
  mkdir -p ci
  {
    echo "run=${RUN_NUMBER:-local}"
    echo "result=${result}"
    echo "commit=${COMMIT_SHA:-unknown}"
    echo "branch=${GITHUB_REF_NAME:-local}"
    echo "date_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "runner=$(uname -a)"
    echo "xcode=$(xcodebuild -version 2>/dev/null | tr '\n' ' ')"
    if [ -f ci/ipa-sha256.txt ]; then echo "ipa_sha256=$(cat ci/ipa-sha256.txt)"; fi
    if [ -f ci/release-url.txt ]; then echo "release=$(cat ci/release-url.txt)"; fi
    if [ -f ci/gofile-url.txt ]; then echo "gofile=$(cat ci/gofile-url.txt)"; fi
    if [ -f ci/filebin-url.txt ]; then echo "filebin=$(cat ci/filebin-url.txt)"; fi
    if [ -f ci/errors.log ]; then echo "errors_head=$(head -3 ci/errors.log | tr '\n' '|')"; fi
  } > ci/status.txt
  if [ -f build.log ]; then
    grep -E "error:|fatal error:|FAILED|BUILD (SUCCEEDED|FAILED)|The following build commands failed|xcodebuild: error|ldid|warning: unable to" build.log \
      | sort -u | head -200 > ci/errors.log
    tail -c 40000 build.log > ci/last-build.log
  fi
  if [ "${GITHUB_ACTIONS:-}" != "true" ] || [ "${GITHUB_REF_TYPE:-}" != "branch" ]; then
    echo "status not pushed (not GitHub branch build): ${result}"
    return 0
  fi
  local branch="${BRANCH_NAME:-${GITHUB_REF_NAME:-main}}"
  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  git add -A ci >/dev/null 2>&1
  git commit -m "ci: build #${RUN_NUMBER:-local} ${result} [skip ci]" >/dev/null 2>&1 || true
  local i
  for i in 1 2 3 4 5 6 7 8; do
    git pull --rebase --autostash origin "$branch" >/dev/null 2>&1 || true
    if git push origin "HEAD:$branch" >/dev/null 2>&1; then
      echo "status pushed: ${result} -> ${branch}"
      return 0
    fi
    sleep 4
  done
  echo "warning: could not push status"
  return 0
}

echo "== phase 0: mark running"
push_status running

echo "== phase 1: build CarLink Direct Rust static library (OpenXPlay-Stream oxp-clink/oxp-core)"
if ! (
  export PATH="$HOME/.cargo/bin:$PATH"
  if ! command -v cargo >/dev/null 2>&1; then
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain stable
  fi
  export PATH="$HOME/.cargo/bin:$PATH"
  rustup target add aarch64-apple-ios
  bash Tools/build_carlink_direct.sh
); then
  push_status "carlink-rust-failed"; exit 1
fi
ls -la .local/carlink-direct/target/aarch64-apple-ios/release/libcarmode_link.a
nm -gU .local/carlink-direct/target/aarch64-apple-ios/release/libcarmode_link.a 2>/dev/null | grep " _cm_link_" | sort -u || true
cat .local/carlink-direct/output.xcconfig

echo "== phase 2: generate Xcode project with XcodeGen"
if ! command -v xcodegen >/dev/null 2>&1; then
  if ! brew install xcodegen; then
    push_status "xcodegen-install-failed"; exit 1
  fi
fi
if ! xcodegen generate; then
  push_status "project-gen-failed"; exit 1
fi

echo "== phase 3: xcodebuild"
( xcodebuild \
    -project CarMode.xcodeproj \
    -scheme CarMode \
    -configuration Release \
    -sdk iphoneos \
    -destination 'generic/platform=iOS' \
    -derivedDataPath build/dd \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
    DEVELOPMENT_TEAM="" \
    build ) > build.log 2>&1
BUILD_RC=$?
tail -5 build.log
if [ "$BUILD_RC" -ne 0 ]; then
  echo "xcodebuild failed rc=$BUILD_RC"
  push_status "build-failed"; exit 1
fi

echo "== phase 4: package + ldid sign + GitHub Release"
if ! bash ci/package.sh > package.log 2>&1; then
  cat package.log
  cp package.log ci/package.log
  push_status "package-failed"; exit 1
fi
cat package.log
push_status "success"
echo "== done"