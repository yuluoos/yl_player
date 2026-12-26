#!/bin/sh

set -eu

YL_REPO_ROOT=$(git -C "$(dirname -- "$0")" rev-parse --show-toplevel)
cd "$YL_REPO_ROOT"

mode=${1:-all}
case "$mode" in
  all|--archives-only) ;;
  *)
    echo "usage: $0 [--archives-only]" >&2
    exit 64
    ;;
esac

core_release_version=0.3.0-dev.9
apple_release_version=0.3.0-dev.9
source_resolver_release_version=0.3.0-dev.9
package_names='yl_player_platform_interface yl_player_media_core yl_player_media_delivery yl_player_android yl_player_apple yl_player_source_resolver yl_player yl_player_cast yl_player_cast_player_adapter'
log_root=${YL_PUBLICATION_LOG_DIR:-}
cleanup_logs=0
if [ -z "$log_root" ]; then
  log_root=$(mktemp -d "${TMPDIR:-/tmp}/yl-player-publish.XXXXXX")
  cleanup_logs=1
fi
mkdir -p "$log_root"
if [ "$cleanup_logs" -eq 1 ]; then
  trap 'rm -rf "$log_root"' EXIT HUP INT TERM
fi

for package_name in $package_names; do
  package="packages/$package_name"
  case "$package_name" in
    yl_player_apple) expected_version=$apple_release_version ;;
    yl_player_source_resolver) expected_version=$source_resolver_release_version ;;
    *) expected_version=$core_release_version ;;
  esac
  actual_version=$(awk '$1 == "version:" { print $2; exit }' "$package/pubspec.yaml")
  if [ "$actual_version" != "$expected_version" ]; then
    echo "$package_name version is $actual_version; expected $expected_version" >&2
    exit 1
  fi
  for required in README.md CHANGELOG.md LICENSE; do
    if [ ! -s "$package/$required" ]; then
      echo "$package_name is missing nonempty $required" >&2
      exit 1
    fi
  done
done

if grep -nE '^[[:space:]]+path:' \
  packages/yl_player/pubspec.yaml \
  packages/yl_player_platform_interface/pubspec.yaml \
  packages/yl_player_android/pubspec.yaml \
  packages/yl_player_apple/pubspec.yaml \
  packages/yl_player_media_core/pubspec.yaml \
  packages/yl_player_media_delivery/pubspec.yaml \
  packages/yl_player_source_resolver/pubspec.yaml \
  packages/yl_player_cast/pubspec.yaml \
  packages/yl_player_cast_player_adapter/pubspec.yaml; then
  echo 'Publishable packages contain path dependencies.' >&2
  exit 1
fi

# Workspace resolution can mask missing runtime constraints. Check the
# direct dependencies section, excluding dev_dependencies and overrides.
require_runtime_dependencies() {
  owner=$1
  shift
  for dependency in "$@"; do
    case "$dependency" in
      yl_player_apple) version=$apple_release_version ;;
      *) version=$core_release_version ;;
    esac
    if ! awk -v key="$dependency:" -v constraint="^$version" '
      /^[^[:space:]#]/ { runtime = ($1 == "dependencies:") }
      runtime && $1 == key && $2 == constraint { found = 1 }
      END { exit !found }
    ' "packages/$owner/pubspec.yaml"; then
      echo "$owner must constrain $dependency to ^$version in dependencies" >&2
      exit 1
    fi
  done
}

require_runtime_dependencies yl_player yl_player_platform_interface yl_player_android yl_player_apple
require_runtime_dependencies yl_player_android yl_player_platform_interface
require_runtime_dependencies yl_player_apple yl_player_platform_interface yl_player_media_core
require_runtime_dependencies yl_player_media_delivery yl_player_platform_interface yl_player_media_core
require_runtime_dependencies yl_player_source_resolver yl_player_platform_interface
require_runtime_dependencies yl_player_cast yl_player_platform_interface
require_runtime_dependencies yl_player_cast_player_adapter yl_player_platform_interface yl_player yl_player_cast

for example in \
  packages/yl_player/example \
  packages/yl_player_android/example \
  packages/yl_player_source_resolver/example \
  packages/yl_player_cast/example; do
  publish_to=$(awk '$1 == "publish_to:" { value=$2; gsub(/[\047\"]/, "", value); print value; exit }' "$example/pubspec.yaml")
  if [ "$publish_to" != none ]; then
    echo "$example must remain publish_to: none." >&2
    exit 1
  fi
done

run_logged() {
  label=$1
  shift
  log="$log_root/$label.log"
  if "$@" >"$log" 2>&1; then
    status=0
  else
    status=$?
  fi
  cat "$log"
  echo "GATE_EXIT gate=$label exit=$status"
  [ "$status" -eq 0 ] || exit "$status"
}

if [ "$mode" = all ]; then
  run_logged android-pigeon sh packages/yl_player_android/tool/check_pigeon.sh
  run_logged apple-pigeon sh packages/yl_player_apple/tool/check_pigeon.sh
  run_logged apple-artifact \
    python3 packages/yl_player_media_core/tool/apple_ffmpeg/verify_artifact.py
fi

run_logged apple-swiftpm-archive \
  python3 packages/yl_player_media_core/tool/apple_ffmpeg/swiftpm_archive.py

for package_name in $package_names; do
  package="packages/$package_name"
  log="$log_root/$package_name-dry-run.log"
  echo "==> dart pub publish --dry-run ($package_name)"
  if (cd "$package" && dart pub publish --dry-run) >"$log" 2>&1; then
    status=0
  else
    status=$?
  fi
  cat "$log"
  echo "DRY_RUN_EXIT package=$package_name exit=$status"
  if [ "$status" -ne 0 ]; then
    exit "$status"
  fi
  if ! grep -Eq '^Package has 0 warnings( and [0-9]+ hints?)?\.$' "$log"; then
    echo "$package_name dry-run did not report zero warnings" >&2
    exit 1
  fi
  if grep -Eq '(^|[[:space:]│├└─])(\.dart_tool|build|\.gradle|\.swiftpm|DerivedData|Pods|\.symlinks|coverage)([[:space:]/(]|$)|\.xcresult([[:space:]/(]|$)|test_media([[:space:]/(]|$)|\.log([[:space:](]|$)|\.env([[:space:](]|$)' "$log"; then
    echo "$package_name archive contains a build/cache/test-media/secret-log path" >&2
    exit 1
  fi
  python3 -B tool/verify_pub_archive.py "$package_name" "$log"
done

python3 - <<'PY'
import json
from pathlib import Path

package = Path("packages/yl_player_media_core")
lock = json.loads((package / "tool/apple_ffmpeg/bridge-artifact.lock").read_text())
expected = {
    flag for flag in lock["configure_contract"]
    if flag.startswith("--enable-") and "=" in flag
}
notice = (package / "THIRD_PARTY_NOTICES.md").read_text()
documented = {line for line in notice.split() if line.startswith("--enable-")}
if documented != expected:
    raise SystemExit(
        f"FFmpeg notice differs from the artifact lock: missing={sorted(expected - documented)}, "
        f"unexpected={sorted(documented - expected)}"
    )
PY

echo "Publication gate passed for all publishable packages."
