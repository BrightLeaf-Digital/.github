#!/usr/bin/env bash
set -uo pipefail

# Checks a built plugin zip against the source it was built from, before it ships.
#
# The deploy workflow and bundle-plugin.sh both zip the "ship" list in the plugin's
# release.json (older checkouts: the caller's zip_files allowlist and bundle-plugin.sh's
# rsync exclude list). A new top-level directory that a list does not name vanishes from
# the release. GravityKit added
# the same kind of check after a build target pointed at moved paths and built nothing for
# six months. This script asserts, against the unzipped artifact:
#
#   1. every file git tracks in the plugin (minus dev-only paths) is in the zip, with the
#      same bytes. PHP files may differ only by the Strauss namespace prefix, since Strauss
#      rewrites the plugin's own call sites (update_call_sites). Minified assets are
#      vendored, not built, so "matches its source" is this byte comparison; a plugin that
#      gains a build step should add an assets:check script and this will run it.
#   2. a plugin that requires gravityops/core ships exactly one prefixed copy of it with
#      vendor/autoload.php, its assets, and SuiteCore::VERSION equal to the pinned version.
#   3. that bundled core's src/ and assets/ match the pinned core tag file for file
#      (modulo the prefix): the same VERSION must always mean the same code.
#
# Usage: verify-release-zip.sh [--core-dir DIR] [--exclude GLOB ...] ZIP SOURCE_DIR
#
#   ZIP         Built zip: either one top-level folder (bundle-plugin.sh) or flat (CI).
#   SOURCE_DIR  The plugin's git checkout at the commit the zip was built from.
#   --core-dir  GravityOps core clone holding the pinned tag. Without it the bundled core
#               is still checked for presence and VERSION, but not compared file by file.
#   --exclude   Extra tracked paths the zip is allowed to omit (fnmatch, repeatable).
#
# A release.json in SOURCE_DIR adds its "dev" entries (and everything under them) to the
# paths the zip may omit; scripts/preflight.sh has already made sure every tracked
# top-level path is either shipped or listed there.
#
# Lives in the public .github repo so the deploy workflow can fetch it; scripts/
# verify-release-zip.sh runs this copy for local builds (bundle-plugin.sh).
#
# Exit codes: 0 the zip matches, 1 it does not, 2 the check could not run.

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
CORE_DIR=""
EXCLUDES=()
ARGS=()

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help)
      sed -n '3,38p' "$SCRIPT_PATH" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    --core-dir)
      [ -n "${2:-}" ] || { echo "❌ --core-dir needs a path." >&2; exit 2; }
      CORE_DIR="$2"; shift 2 ;;
    --exclude)
      [ -n "${2:-}" ] || { echo "❌ --exclude needs a pattern." >&2; exit 2; }
      EXCLUDES+=("$2"); shift 2 ;;
    -*)
      echo "❌ Unknown option: $1" >&2; exit 2 ;;
    *)
      ARGS+=("$1"); shift ;;
  esac
done

if [ ${#ARGS[@]} -ne 2 ]; then
  echo "Usage: $(basename "$0") [--core-dir DIR] [--exclude GLOB ...] ZIP SOURCE_DIR" >&2
  exit 2
fi
ZIP="$(readlink -f "${ARGS[0]}")"
SOURCE_DIR="$(readlink -f "${ARGS[1]}")"
[ -f "$ZIP" ] || { echo "❌ No zip at $ZIP" >&2; exit 2; }
[ -d "$SOURCE_DIR/.git" ] || [ -f "$SOURCE_DIR/.git" ] || { echo "❌ $SOURCE_DIR is not a git checkout" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "❌ python3 is required" >&2; exit 2; }
command -v unzip >/dev/null 2>&1 || { echo "❌ unzip is required" >&2; exit 2; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
if ! unzip -q "$ZIP" -d "$WORK/zip"; then
  echo "❌ Could not unzip $ZIP" >&2
  exit 2
fi

# Assets built from sources: a plugin opts in with an assets:check script (none does yet).
if [ -f "$SOURCE_DIR/package.json" ] && python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("scripts",{}).get("assets:check") else 1)' "$SOURCE_DIR/package.json"; then
  echo "🔧 Running the plugin's assets:check..."
  if ! (cd "$SOURCE_DIR" && npm run --silent assets:check); then
    echo "❌ assets:check failed: built assets do not match their sources."
    exit 1
  fi
fi

python3 - "$WORK/zip" "$SOURCE_DIR" "$CORE_DIR" ${EXCLUDES[@]+"${EXCLUDES[@]}"} <<'PY'
import fnmatch
import json
import os
import re
import subprocess
import sys

zip_dir, source, core_dir, *extra_excludes = sys.argv[1:]

# Paths bundle-plugin.sh does not copy (kept in step with its rsync excludes), git metadata,
# .wordpress-org/ (directory screenshots and banners, deployed to SVN assets, not the zip),
# and dev-only configuration (Plugin Check, extra PHPUnit configs, tools/). Everything else git tracks is expected in the release.
DEV_ONLY = [
    ".git*", ".github/*", ".wordpress-org/*", "node_modules/*", "vendor/*", "dist/*", "tests/*", "scripts/*",
    "phpunit.xml*", ".phpunit*", ".wp-env.json", "composer.lock", "*.sh", "*.zip", ".idea/*",
    "phpunit*.xml*", "pcp.json", "tools/*",
    "*/.gitignore", "*/.gitattributes",
]
# release.json's dev entries are deliberately not shipped.
manifest_path = os.path.join(source, "release.json")
if os.path.isfile(manifest_path):
    try:
        with open(manifest_path, encoding="utf-8") as handle:
            manifest_dev = json.load(handle).get("dev", [])
    except (json.JSONDecodeError, OSError, AttributeError) as error:
        print(f"   ❌ release.json could not be read: {error}")
        sys.exit(2)
    for entry in manifest_dev:
        if isinstance(entry, str) and entry.strip("/"):
            DEV_ONLY += [entry.strip("/"), entry.strip("/") + "/*"]

# Rewritten by the build on purpose, and optional in the zip (only Composer reads it).
REWRITTEN = {"composer.json"}

errors = []
plugin = os.path.basename(source.rstrip("/"))

entries = os.listdir(zip_dir)
root = zip_dir
if len(entries) == 1 and os.path.isdir(os.path.join(zip_dir, entries[0])):
    root = os.path.join(zip_dir, entries[0])
    if entries[0] != plugin and not plugin.startswith(entries[0]):
        print(f"   ⚠️  zip folder is {entries[0]}, source checkout is {plugin}")

composer = {}
if os.path.isfile(os.path.join(source, "composer.json")):
    with open(os.path.join(source, "composer.json"), encoding="utf-8") as handle:
        composer = json.load(handle)
strauss = composer.get("extra", {}).get("strauss", {})
prefixes = [p for p in {strauss.get("namespace_prefix", ""), strauss.get("classmap_prefix", ""), strauss.get("constant_prefix", "")} if p]


def normalize(data, path):
    """Drop the Strauss prefixes from PHP, the only rewrite a release may make."""
    if not path.endswith(".php"):
        return data
    text = data.decode("utf-8", "surrogateescape")
    for prefix in prefixes:
        for spelling in {prefix, prefix.replace("\\", "\\\\")}:
            text = text.replace(spelling, "")
    # Strauss also fully qualifies some names it rewrites (`use Foo\Bar;` inside a class
    # becomes `use \PREFIX\Foo\Bar;`), so compare names without a leading backslash.
    text = re.sub(r"(?<=[\s(,!=])\\(?=[A-Za-z_][A-Za-z0-9_]*\\)", "", text)
    return text.encode("utf-8", "surrogateescape")


def read(path):
    with open(path, "rb") as handle:
        return handle.read()


# 1. Tracked plugin files.
tracked = subprocess.run(["git", "-C", source, "ls-files", "-z"], capture_output=True, check=True).stdout.decode().split("\0")
checked = 0
for path in filter(None, tracked):
    if any(fnmatch.fnmatch(path, pattern) for pattern in DEV_ONLY + extra_excludes):
        continue
    shipped = os.path.join(root, path)
    if path in REWRITTEN and not os.path.isfile(shipped):
        continue
    if not os.path.isfile(shipped):
        errors.append(f"missing from zip: {path}")
        continue
    checked += 1
    if path in REWRITTEN:
        continue
    if normalize(read(shipped), path) != normalize(read(os.path.join(source, path)), path):
        errors.append(f"differs from source: {path}")
print(f"   {checked} tracked file(s) present")

# 2 + 3. Bundled GravityOps core.
# The CI build rewrites the pin with a stability flag (2.2.8@stable); compare the version.
pin = re.sub(r"@.*$", "", (composer.get("require") or {}).get("gravityops/core", "")).strip()
if pin:
    copies = []
    for directory, _, files in os.walk(os.path.join(root, "vendor")):
        if directory.replace("\\", "/").endswith("gravityops/core/src/SuiteCore") and "SuiteCore.php" in files:
            copies.append(os.path.dirname(os.path.dirname(directory)))
    if not os.path.isfile(os.path.join(root, "vendor", "autoload.php")):
        errors.append("missing from zip: vendor/autoload.php")
    if len(copies) != 1:
        errors.append(f"expected one bundled gravityops/core, found {len(copies)}")
    else:
        bundled = copies[0]
        rel = os.path.relpath(bundled, root)
        match = re.search(r"const VERSION = '([^']+)'", read(os.path.join(bundled, "src/SuiteCore/SuiteCore.php")).decode())
        version = match.group(1) if match else ""
        if version != pin.lstrip("v"):
            errors.append(f"{rel} reports SuiteCore::VERSION {version or '?'}, composer.json pins {pin}")
        if not os.path.isfile(os.path.join(bundled, "assets/js/admin.js")):
            errors.append(f"missing from zip: {rel}/assets/js/admin.js")
        if not core_dir or (not os.path.isdir(os.path.join(core_dir, ".git")) and not os.path.isfile(os.path.join(core_dir, ".git"))):
            print(f"   ⚠️  no core clone given (--core-dir); bundled core not compared with its tag")
        else:
            tag = next((t for t in (pin, "v" + pin.lstrip("v")) if subprocess.run(["git", "-C", core_dir, "rev-parse", "-q", "--verify", f"refs/tags/{t}"], capture_output=True).returncode == 0), "")
            if not tag:
                errors.append(f"gravityops/core tag {pin} not found in {core_dir}")
            else:
                listed = subprocess.run(["git", "-C", core_dir, "ls-tree", "-r", "--name-only", tag, "--", "src", "assets"], capture_output=True, check=True).stdout.decode().split("\n")
                compared = 0
                for path in filter(None, listed):
                    shipped = os.path.join(bundled, path)
                    if not os.path.isfile(shipped):
                        errors.append(f"bundled core {tag} is missing {path}")
                        continue
                    original = subprocess.run(["git", "-C", core_dir, "show", f"{tag}:{path}"], capture_output=True, check=True).stdout
                    compared += 1
                    if normalize(read(shipped), path) != normalize(original, path):
                        errors.append(f"bundled core differs from tag {tag}: {path}")
                print(f"   bundled core {rel}: VERSION {version}, {compared} file(s) compared with tag {tag}")

if errors:
    for error in errors:
        print(f"   ❌ {error}")
    sys.exit(1)
print("   ✅ zip matches its source")
PY
