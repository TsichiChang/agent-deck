#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

usage() {
  cat <<'EOF'
Usage: ./scripts/release.sh <version> [options]

Build, verify, sign, package, tag, and publish a macOS GitHub Release for AgentDeck.
Injects --version and --build at build time without mutating or committing Info.plist
after tests, so the release tag and candidate ZIP always point to the exact tested commit.

Arguments:
  <version>                    SemVer version, e.g. 0.2.0 or v0.2.0 (supports -rc.1 prerelease)

Options:
  --build <num>                Override CFBundleVersion (default: git commit count)
  --notes-file <path>          Use custom release notes file instead of --generate-notes
  --prerelease                 Mark GitHub Release as prerelease (auto-set if version has '-')
  --draft                      Create GitHub Release as a draft
  --install                    Install the built release into /Applications/AgentDeck.app
  --drill                      Run full formal-release verification drill without pushing tags or publishing
  --dry-run                    Local trial build/package/verify without pushing tags or publishing
  --allow-dirty                Allow uncommitted changes (only permitted with --dry-run or --drill)
  --allow-branch               Allow releasing from a branch other than main
  --skip-tests                 Skip test & acceptance gates (ONLY permitted with --dry-run)
  --release-task-id <id>       Override release task identifier bound across verification reports
  --acceptance-report <path>   Reuse a local multi-agent real acceptance report matching this exact candidate ZIP
  --allow-real-models          Explicit opt-in for live AI model calls during --drill / --dry-run acceptance
  --verdict-out <path>         Write structured local release eligibility verdict JSON to <path>
  -h, --help                   Show this help message
EOF
}

if [ "$#" -lt 1 ]; then
  usage >&2
  exit 1
fi

RAW_VERSION=""
BUILD_NUMBER=""
NOTES_FILE=""
PRERELEASE=0
DRAFT=0
INSTALL_LOCAL=0
DRY_RUN=0
DRILL=0
ALLOW_DIRTY=0
ALLOW_BRANCH=0
SKIP_TESTS=0
ALLOW_REAL_MODELS=0
RELEASE_TASK_ID=""
ACCEPTANCE_REPORT_OVERRIDE=""
VERDICT_OUT=""
MANUAL_SKIP_REQUESTED=""

if [ -n "${AGENTDECK_MANUAL_SKIP_APPROVAL:-}" ] || [ -n "${GITHUB_MANUAL_SKIP_APPROVAL:-}" ]; then
  MANUAL_SKIP_REQUESTED="${AGENTDECK_MANUAL_SKIP_APPROVAL:-${GITHUB_MANUAL_SKIP_APPROVAL:-}}"
fi

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --build)
      BUILD_NUMBER="${2:-}"
      shift 2
      ;;
    --notes-file)
      NOTES_FILE="${2:-}"
      shift 2
      ;;
    --prerelease)
      PRERELEASE=1
      shift
      ;;
    --draft)
      DRAFT=1
      shift
      ;;
    --install)
      INSTALL_LOCAL=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --drill)
      DRILL=1
      shift
      ;;
    --allow-dirty)
      ALLOW_DIRTY=1
      shift
      ;;
    --allow-branch)
      ALLOW_BRANCH=1
      shift
      ;;
    --skip-tests)
      SKIP_TESTS=1
      shift
      ;;
    --allow-real-models)
      ALLOW_REAL_MODELS=1
      shift
      ;;
    --release-task-id)
      RELEASE_TASK_ID="${2:-}"
      shift 2
      ;;
    --acceptance-report)
      ACCEPTANCE_REPORT_OVERRIDE="${2:-}"
      shift 2
      ;;
    --verdict-out)
      VERDICT_OUT="${2:-}"
      shift 2
      ;;
    --manual-skip|--skip-acceptance|--github-approval|--approve-skip)
      MANUAL_SKIP_REQUESTED="$1"
      shift
      ;;
    --manual-skip-approval)
      MANUAL_SKIP_REQUESTED="${2:-manual-skip}"
      shift 2
      ;;
    -*)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
    *)
      if [ -n "$RAW_VERSION" ]; then
        echo "Unexpected extra argument: $1" >&2
        usage >&2
        exit 1
      fi
      RAW_VERSION="$1"
      shift
      ;;
  esac
done

if [ -z "$RAW_VERSION" ]; then
  echo "Missing required <version> argument." >&2
  usage >&2
  exit 1
fi

if [ "$DRY_RUN" -eq 1 ] && [ "$DRILL" -eq 1 ]; then
  echo "Cannot combine --dry-run and --drill; choose one mode." >&2
  exit 2
fi

if [ "$DRILL" -eq 1 ]; then
  RELEASE_MODE="drill"
elif [ "$DRY_RUN" -eq 1 ]; then
  RELEASE_MODE="dry-run"
else
  RELEASE_MODE="formal"
fi

# Policy enforcement BEFORE touching git, building, tagging, or publishing:
# 1. --skip-tests is ONLY permitted for --dry-run local trial builds.
# 2. GitHub human-skip / manual-skip approvals are NEVER permitted for local releases.
if [ "$SKIP_TESTS" -eq 1 ] && [ "$RELEASE_MODE" != "dry-run" ]; then
  echo "Error [skip_tests_forbidden_for_formal_release]: --skip-tests is only permitted with --dry-run (local trial builds); rejected for ${RELEASE_MODE} release." >&2
  exit 2
fi

if [ -n "$MANUAL_SKIP_REQUESTED" ]; then
  echo "Error [github_manual_skip_forbidden_locally]: GitHub human-skip approval (${MANUAL_SKIP_REQUESTED}) cannot unlock local formal releases; local multi-agent real acceptance must pass completely." >&2
  exit 2
fi

if [ "$RELEASE_MODE" = "formal" ] && [ "$ALLOW_DIRTY" -eq 1 ]; then
  echo "Error: --allow-dirty is only permitted with --dry-run or --drill; formal releases require a clean working tree on the exact tested commit." >&2
  exit 2
fi

# Also validate policy via the canonical local-release-gate module.
POLICY_ARGS=(--check-policy-only --mode "$RELEASE_MODE")
if [ "$SKIP_TESTS" -eq 1 ]; then
  POLICY_ARGS+=(--skip-tests)
fi
if [ -n "$MANUAL_SKIP_REQUESTED" ]; then
  POLICY_ARGS+=(--manual-skip-approval "$MANUAL_SKIP_REQUESTED")
fi
node scripts/testing/local-release-gate.mjs "${POLICY_ARGS[@]}"

VERSION="${RAW_VERSION#v}"
if ! printf '%s' "$VERSION" | /usr/bin/grep -qE '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'; then
  echo "Invalid version '$RAW_VERSION'. Expected SemVer such as 0.2.0 or v0.2.0-rc.1." >&2
  exit 1
fi
TAG="v${VERSION}"
if printf '%s' "$VERSION" | /usr/bin/grep -q '-'; then
  PRERELEASE=1
fi

if [ -n "$NOTES_FILE" ] && [ ! -f "$NOTES_FILE" ]; then
  echo "Release notes file not found: $NOTES_FILE" >&2
  exit 1
fi

BUILD_CMD="${AGENTDECK_BUILD_CMD:-./build.sh}"
CODESIGN_BIN="${AGENTDECK_CODESIGN_BIN:-/usr/bin/codesign}"
GH_BIN="${AGENTDECK_GH_BIN:-gh}"
PR_GATE_SCRIPT="${AGENTDECK_PR_GATE_SCRIPT:-scripts/testing/run-pr-gate.mjs}"
L4_GATE_SCRIPT="${AGENTDECK_L4_GATE_SCRIPT:-scripts/testing/run-l4-release-gate.mjs}"
PACKAGE_VERIFY_SCRIPT="${AGENTDECK_PACKAGE_VERIFY_SCRIPT:-scripts/testing/verify-release-package.mjs}"
ACCEPTANCE_SCRIPT="${AGENTDECK_ACCEPTANCE_SCRIPT:-scripts/testing/run-multi-agent-acceptance.mjs}"

if [ "$RELEASE_MODE" != "dry-run" ] && [ "$ALLOW_DIRTY" -eq 0 ]; then
  if [ -n "$(git status --porcelain)" ]; then
    echo "Working tree is not clean. Commit or stash changes first (or pass --dry-run)." >&2
    git status -sb >&2
    exit 1
  fi
fi

if [ "$RELEASE_MODE" = "formal" ]; then
  BRANCH="$(git rev-parse --abbrev-ref HEAD)"
  if [ "$ALLOW_BRANCH" -eq 0 ] && [ "$BRANCH" != "main" ]; then
    echo "Releases must run from the 'main' branch (current: ${BRANCH}). Switch to main or pass --allow-branch." >&2
    exit 1
  fi
  echo "==> Checking remote ${BRANCH} sync"
  git fetch origin "$BRANCH"
  if git rev-parse -q --verify "refs/remotes/origin/${BRANCH}" >/dev/null 2>&1; then
    if ! git merge-base --is-ancestor "origin/${BRANCH}" HEAD; then
      echo "Local ${BRANCH} is behind origin/${BRANCH}. Pull/rebase first so main stays up to date." >&2
      exit 1
    fi
  fi
  if git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null 2>&1; then
    echo "Git tag ${TAG} already exists locally." >&2
    exit 1
  fi
  if git ls-remote --exit-code --tags origin "refs/tags/${TAG}" >/dev/null 2>&1; then
    echo "Git tag ${TAG} already exists on origin." >&2
    exit 1
  fi
  if ! command -v "$GH_BIN" >/dev/null 2>&1; then
    echo "GitHub CLI (${GH_BIN}) is required to publish a release." >&2
    exit 1
  fi
  "$GH_BIN" auth status >/dev/null
fi

TESTED_COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short=7 HEAD)"
COMMIT_COUNT="$(git rev-list --count HEAD)"

if [ -z "$BUILD_NUMBER" ]; then
  # No post-test Info.plist commit is ever created; build number matches exact tested commit count.
  BUILD_NUMBER="$COMMIT_COUNT"
fi
if ! printf '%s' "$BUILD_NUMBER" | /usr/bin/grep -qE '^[0-9]+$'; then
  echo "Invalid build number '$BUILD_NUMBER'. Expected an integer." >&2
  exit 1
fi

if [ -z "$RELEASE_TASK_ID" ]; then
  UTC_STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
  RELEASE_TASK_ID="local-release-${TAG}-${SHORT_COMMIT}-${UTC_STAMP}"
fi

RELEASE_DIR="$ROOT_DIR/dist/release/${TAG}"
REPORT_DIR="$RELEASE_DIR/reports"
rm -rf "$RELEASE_DIR"
mkdir -p "$REPORT_DIR"

if [ -z "$VERDICT_OUT" ]; then
  VERDICT_OUT="$RELEASE_DIR/local-release-verdict.json"
fi

PR_GATE_REPORT="$REPORT_DIR/pr-gate.json"
PR_GATE_HTML="$REPORT_DIR/pr-gate.html"
L4_GATE_REPORT="$REPORT_DIR/l4-release-gate.json"
L4_GATE_HTML="$REPORT_DIR/l4-release-gate.html"
PACKAGE_VERIFY_REPORT="$REPORT_DIR/release-package-verify.json"
ACCEPTANCE_REPORT="$REPORT_DIR/multi-agent-acceptance.json"
ACCEPTANCE_HTML="$REPORT_DIR/multi-agent-acceptance.html"

if [ -n "$ACCEPTANCE_REPORT_OVERRIDE" ]; then
  ACCEPTANCE_REPORT="$ACCEPTANCE_REPORT_OVERRIDE"
fi

if [ "$RELEASE_MODE" = "formal" ]; then
  RELEASE_SOURCE="local-release"
elif [ "$RELEASE_MODE" = "drill" ]; then
  RELEASE_SOURCE="local-release-drill"
else
  RELEASE_SOURCE="local-dry-run"
fi

# Step 1: Full L1-L3 + core P0 L4 gates MUST pass BEFORE packaging (unless --dry-run --skip-tests).
if [ "$SKIP_TESTS" -eq 0 ]; then
  echo "==> Running full L1-L3 + Node PR gate on commit ${SHORT_COMMIT}"
  node "$PR_GATE_SCRIPT" \
    --out-dir "$REPORT_DIR/pr-gate" \
    --json-out "$PR_GATE_REPORT" \
    --html-out "$PR_GATE_HTML"

  echo "==> Running core P0 L4 release gate on commit ${SHORT_COMMIT}"
  node "$L4_GATE_SCRIPT" \
    --runner-kind local \
    --commit "$TESTED_COMMIT" \
    --report-out "$L4_GATE_REPORT" \
    --html-out "$L4_GATE_HTML"
fi

# Verify HEAD has not moved and Info.plist was never mutated/committed.
HEAD_BEFORE_BUILD="$(git rev-parse HEAD)"
if [ "$HEAD_BEFORE_BUILD" != "$TESTED_COMMIT" ]; then
  echo "Git HEAD changed from tested commit ${TESTED_COMMIT} to ${HEAD_BEFORE_BUILD}. Aborting." >&2
  exit 1
fi

# Step 2: Build ONCE with build-time --version and --build injection (zero Info.plist mutation/commit).
echo "==> Building AgentDeck ${TAG} (build ${BUILD_NUMBER}) from exact tested commit ${SHORT_COMMIT}"
"$BUILD_CMD" --version "$VERSION" --build "$BUILD_NUMBER"

APP_PATH="$ROOT_DIR/dist/AgentDeck.app"
"$CODESIGN_BIN" --verify --deep --strict "$APP_PATH"

BUILT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PATH/Contents/Info.plist")"
BUILT_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_PATH/Contents/Info.plist")"
if [ "$BUILT_VERSION" != "$VERSION" ] || [ "$BUILT_BUILD" != "$BUILD_NUMBER" ]; then
  echo "Version mismatch in built app: expected ${VERSION} (${BUILD_NUMBER}), got ${BUILT_VERSION} (${BUILT_BUILD})." >&2
  exit 1
fi

ARCHS="$(/usr/bin/lipo -archs "$APP_PATH/Contents/MacOS/AgentDeck" 2>/dev/null || uname -m)"
if printf '%s' "$ARCHS" | /usr/bin/grep -q 'arm64' && printf '%s' "$ARCHS" | /usr/bin/grep -q 'x86_64'; then
  ARCH_LABEL="universal"
elif printf '%s' "$ARCHS" | /usr/bin/grep -q 'arm64'; then
  ARCH_LABEL="arm64"
elif printf '%s' "$ARCHS" | /usr/bin/grep -q 'x86_64'; then
  ARCH_LABEL="x86_64"
else
  ARCH_LABEL="$(uname -m)"
fi

ZIP_NAME="AgentDeck-${TAG}-macos-${ARCH_LABEL}.zip"
ZIP_PATH="$RELEASE_DIR/$ZIP_NAME"
SHA_PATH="$RELEASE_DIR/SHA256SUMS.txt"

# Step 3: Package candidate ZIP ONCE and record SHA-256. Never rebuild after this point.
echo "==> Packaging ${ZIP_NAME}"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_PATH"

echo "==> Generating SHA256SUMS.txt"
(cd "$RELEASE_DIR" && /usr/bin/shasum -a 256 "$ZIP_NAME" > SHA256SUMS.txt)
ZIP_SHA256="$(awk '{print $1}' "$SHA_PATH")"
cat "$SHA_PATH"

BUILD_COUNT_AFTER_VERIFY=0
INSPECT_DIR=""
cleanup_inspect() {
  if [ -n "$INSPECT_DIR" ] && [ -d "$INSPECT_DIR" ]; then
    rm -rf "$INSPECT_DIR"
  fi
}
trap cleanup_inspect EXIT

if [ "$SKIP_TESTS" -eq 0 ]; then
  # Step 4: Inspect bundled Node inside the candidate ZIP and select a matching Node runtime.
  INSPECT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/agentdeck-release-node.XXXXXX")"
  /usr/bin/ditto -x -k "$ZIP_PATH" "$INSPECT_DIR"
  ZIP_BUNDLED_NODE="$INSPECT_DIR/AgentDeck.app/Contents/Resources/agent-monitor/runtime/bin/node"
  if [ ! -x "$ZIP_BUNDLED_NODE" ]; then
    echo "Bundled Node binary missing or not executable inside candidate ZIP: ${ZIP_PATH}" >&2
    exit 1
  fi
  BUNDLED_NODE_VERSION_RAW="$("$ZIP_BUNDLED_NODE" --version)"
  BUNDLED_NODE_VERSION="${BUNDLED_NODE_VERSION_RAW#v}"

  if [ -n "${AGENTDECK_RELEASE_NODE:-}" ]; then
    RELEASE_NODE_BIN="$AGENTDECK_RELEASE_NODE"
    RUNNER_NODE_VERSION_RAW="$("$RELEASE_NODE_BIN" --version)"
    RUNNER_NODE_VERSION="${RUNNER_NODE_VERSION_RAW#v}"
    if [ "$RUNNER_NODE_VERSION" != "$BUNDLED_NODE_VERSION" ]; then
      echo "Node version mismatch: AGENTDECK_RELEASE_NODE is v${RUNNER_NODE_VERSION}, but candidate ZIP bundles Node v${BUNDLED_NODE_VERSION}." >&2
      exit 1
    fi
  else
    PATH_NODE_BIN="$(command -v node || true)"
    PATH_NODE_VERSION=""
    if [ -n "$PATH_NODE_BIN" ] && [ -x "$PATH_NODE_BIN" ]; then
      PATH_NODE_VERSION="$("$PATH_NODE_BIN" --version 2>/dev/null || true)"
      PATH_NODE_VERSION="${PATH_NODE_VERSION#v}"
    fi
    if [ "$PATH_NODE_VERSION" = "$BUNDLED_NODE_VERSION" ]; then
      RELEASE_NODE_BIN="$PATH_NODE_BIN"
    else
      RELEASE_NODE_BIN="$ZIP_BUNDLED_NODE"
    fi
  fi

  echo "==> Verifying candidate ZIP using bundled-matching Node v${BUNDLED_NODE_VERSION} (${RELEASE_NODE_BIN})"
  PKG_VERIFY_RC=0
  "$RELEASE_NODE_BIN" "$PACKAGE_VERIFY_SCRIPT" \
    --zip "$ZIP_PATH" \
    --commit "$TESTED_COMMIT" \
    --source "$RELEASE_SOURCE" \
    --expected-version "$VERSION" \
    --expected-build "$BUILD_NUMBER" \
    --expected-sha256 "$ZIP_SHA256" \
    --sha256-file "$SHA_PATH" \
    --expected-node-version "$BUNDLED_NODE_VERSION" \
    --report-out "$PACKAGE_VERIFY_REPORT" || PKG_VERIFY_RC=$?

  ACC_RC=0
  if [ "$PKG_VERIFY_RC" -eq 0 ]; then
    if [ -n "$ACCEPTANCE_REPORT_OVERRIDE" ]; then
      echo "==> Using pre-collected local real-Agent acceptance report: ${ACCEPTANCE_REPORT}"
    else
      echo "==> Running local multi-Agent real acceptance against candidate ZIP using Node v${BUNDLED_NODE_VERSION}"
      ACC_ARGS=(
        "$ACCEPTANCE_SCRIPT"
        --zip "$ZIP_PATH"
        --release-task-id "$RELEASE_TASK_ID"
        --commit "$TESTED_COMMIT"
        --source "$RELEASE_SOURCE"
        --expected-version "$VERSION"
        --expected-build "$BUILD_NUMBER"
        --expected-sha256 "$ZIP_SHA256"
        --sha256-file "$SHA_PATH"
        --expected-node-version "$BUNDLED_NODE_VERSION"
        --report-out "$ACCEPTANCE_REPORT"
        --html-out "$ACCEPTANCE_HTML"
      )
      if [ "$RELEASE_MODE" = "formal" ] || [ "$ALLOW_REAL_MODELS" -eq 1 ]; then
        ACC_ARGS+=(--allow-real-models)
      fi
      "$RELEASE_NODE_BIN" "${ACC_ARGS[@]}" || ACC_RC=$?
    fi
  fi

  # Step 5: Final strict pre-publish eligibility re-verification (binds task, commit, HEAD, version, build,
  # live upload ZIP SHA-256, SHA256SUMS.txt, bundled Node, and all 4 gates). NEVER rebuilds.
  echo "==> Re-verifying complete local release eligibility before publishing"
  LIVE_HEAD_COMMIT="$(git rev-parse HEAD)"
  GATE_RC=0
  "$RELEASE_NODE_BIN" scripts/testing/local-release-gate.mjs \
    --mode "$RELEASE_MODE" \
    --release-task-id "$RELEASE_TASK_ID" \
    --commit "$TESTED_COMMIT" \
    --git-head "$LIVE_HEAD_COMMIT" \
    --version "$VERSION" \
    --build "$BUILD_NUMBER" \
    --zip "$ZIP_PATH" \
    --expected-sha256 "$ZIP_SHA256" \
    --sha256-file "$SHA_PATH" \
    --build-count-after-verify "$BUILD_COUNT_AFTER_VERIFY" \
    --pr-report "$PR_GATE_REPORT" \
    --l4-report "$L4_GATE_REPORT" \
    --package-report "$PACKAGE_VERIFY_REPORT" \
    --acceptance-report "$ACCEPTANCE_REPORT" \
    --verdict-out "$VERDICT_OUT" || GATE_RC=$?

  if [ "$PKG_VERIFY_RC" -ne 0 ] || [ "$ACC_RC" -ne 0 ] || [ "$GATE_RC" -ne 0 ]; then
    echo "Local release blocked (packageVerify=${PKG_VERIFY_RC}, acceptance=${ACC_RC}, eligibilityGate=${GATE_RC}). No tag was pushed and no release was published." >&2
    echo "Verdict: ${VERDICT_OUT}" >&2
    exit 1
  fi
fi

# Step 6: Publish ONLY on formal release after eligibility gate passes; NEVER rebuild before uploading.
if [ "$RELEASE_MODE" = "formal" ]; then
  BRANCH="$(git rev-parse --abbrev-ref HEAD)"
  FINAL_HEAD="$(git rev-parse HEAD)"
  if [ "$FINAL_HEAD" != "$TESTED_COMMIT" ]; then
    echo "HEAD (${FINAL_HEAD}) drifted from tested commit (${TESTED_COMMIT}). Aborting before push/tag." >&2
    exit 1
  fi
  FINAL_UPLOAD_SHA256="$(/usr/bin/shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"
  if [ "$FINAL_UPLOAD_SHA256" != "$ZIP_SHA256" ]; then
    echo "Upload ZIP SHA-256 (${FINAL_UPLOAD_SHA256}) drifted from verified SHA-256 (${ZIP_SHA256}). Aborting." >&2
    exit 1
  fi

  echo "==> Pushing ${BRANCH} first so remote matches exact tested commit ${SHORT_COMMIT}"
  git push origin "$BRANCH"
  LOCAL_HEAD="$(git rev-parse HEAD)"
  REMOTE_HEAD="$(git ls-remote --exit-code origin "refs/heads/${BRANCH}" | cut -f1)"
  if [ "$LOCAL_HEAD" != "$REMOTE_HEAD" ]; then
    echo "Remote ${BRANCH} (${REMOTE_HEAD}) does not match local HEAD (${LOCAL_HEAD}). Aborting before tagging/publishing." >&2
    exit 1
  fi

  echo "==> Tagging exact tested commit ${SHORT_COMMIT} as ${TAG} and pushing tag"
  git tag -a "$TAG" "$TESTED_COMMIT" -m "AgentDeck ${TAG}"
  git push origin "$TAG"

  echo "==> Publishing GitHub Release ${TAG} with verified ZIP (${ZIP_SHA256})"
  GH_ARGS=(release create "$TAG" "$ZIP_PATH" "$SHA_PATH" --title "AgentDeck ${TAG}")
  if [ -n "$NOTES_FILE" ]; then
    GH_ARGS+=(--notes-file "$NOTES_FILE")
  else
    GH_ARGS+=(--generate-notes)
  fi
  if [ "$PRERELEASE" -eq 1 ]; then
    GH_ARGS+=(--prerelease)
  fi
  if [ "$DRAFT" -eq 1 ]; then
    GH_ARGS+=(--draft)
  fi
  RELEASE_URL="$("$GH_BIN" "${GH_ARGS[@]}")"
  echo "Published: ${RELEASE_URL}"
elif [ "$RELEASE_MODE" = "drill" ]; then
  echo "==> Local release drill PASSED (not tagged, pushed, or published)"
  echo "Tested commit: ${TESTED_COMMIT}"
  echo "Verified upload ZIP: ${ZIP_PATH}"
  echo "Verified SHA-256: ${ZIP_SHA256}"
  echo "Verdict: ${VERDICT_OUT}"
else
  echo "==> Dry run complete (not committed, tagged, pushed, or published)"
  echo "Tested commit: ${TESTED_COMMIT}"
  echo "Archive: ${ZIP_PATH}"
  echo "Checksums: ${SHA_PATH}"
  if [ "$SKIP_TESTS" -eq 0 ]; then
    echo "Verdict: ${VERDICT_OUT}"
  fi
fi

if [ "$INSTALL_LOCAL" -eq 1 ]; then
  echo "==> Installing to /Applications/AgentDeck.app"
  if pgrep -x AgentDeck >/dev/null 2>&1; then
    /usr/bin/osascript -e 'tell application "AgentDeck" to quit' >/dev/null 2>&1 || true
    for _ in $(seq 1 40); do
      pgrep -x AgentDeck >/dev/null 2>&1 || break
      sleep 0.1
    done
  fi
  rm -rf /Applications/AgentDeck.app
  /usr/bin/ditto "$APP_PATH" /Applications/AgentDeck.app
  "$CODESIGN_BIN" --verify --deep --strict /Applications/AgentDeck.app
  /usr/bin/open -a /Applications/AgentDeck.app
  echo "Installed and launched /Applications/AgentDeck.app (${VERSION}, build ${BUILD_NUMBER})"
fi
