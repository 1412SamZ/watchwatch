#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKILL_REPO="$REPO_ROOT/vendor/jacobin"
SKILL_REMOTE="https://github.com/1412SamZ/jacobin.git"
SKILLS_CONFIG="$REPO_ROOT/.agents/skills.json"
LOCK_FILE="$REPO_ROOT/.agents/skills-lock.json"

MODE="apply"
SYNC_CODEX=0
SYNC_GLOBAL=0
FORCE_SYNC=0

usage() {
  cat <<'EOF'
Usage: ./scripts/update-skills.sh [--check] [--sync-codex] [--sync-global] [--force]

  --check        Fetch origin and inspect pending updates without pulling or modifying files.
  --sync-codex   Also safely sync skills into ${CODEX_HOME:-$HOME/.codex}/skills.
  --sync-global  Also safely sync skills into $HOME/.gemini/config/skills.
  --force        Allow overwriting differing existing files when used with --sync-*.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) MODE="check"; shift ;;
    --apply) MODE="apply"; shift ;;
    --sync-codex) SYNC_CODEX=1; shift ;;
    --sync-global) SYNC_GLOBAL=1; shift ;;
    --force) FORCE_SYNC=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ ! -d "$SKILL_REPO/.git" ]]; then
  echo "ERROR: Local jacobin git repo not found at $SKILL_REPO" >&2
  echo "Run: git clone $SKILL_REMOTE $SKILL_REPO" >&2
  exit 1
fi

REMOTE_URL="$(git -C "$SKILL_REPO" remote get-url origin)"
BRANCH="$(git -C "$SKILL_REPO" rev-parse --abbrev-ref HEAD)"
OLD_SHA="$(git -C "$SKILL_REPO" rev-parse HEAD)"

if [[ -n "$(git -C "$SKILL_REPO" status --porcelain)" ]]; then
  echo "ERROR: $SKILL_REPO has uncommitted local changes. Refusing to overwrite." >&2
  git -C "$SKILL_REPO" status --short >&2
  exit 1
fi

echo "Fetching origin for $SKILL_REPO ($REMOTE_URL, branch: $BRANCH)..."
git -C "$SKILL_REPO" fetch --prune origin

UPSTREAM="$(git -C "$SKILL_REPO" rev-parse --abbrev-ref '@{u}' 2>/dev/null || echo "origin/$BRANCH")"
REMOTE_SHA="$(git -C "$SKILL_REPO" rev-parse "$UPSTREAM")"

if [[ "$OLD_SHA" == "$REMOTE_SHA" ]]; then
  echo "Already up to date at ${OLD_SHA:0:7}."
else
  echo "Updates available: ${OLD_SHA:0:7} -> ${REMOTE_SHA:0:7}"
  git -C "$SKILL_REPO" log --oneline "$OLD_SHA..$REMOTE_SHA"
  if [[ "$MODE" == "check" ]]; then
    echo "Check-only mode: no files modified."
    exit 0
  fi
  echo "Pulling fast-forward..."
  git -C "$SKILL_REPO" pull --ff-only origin "$BRANCH"
fi

if [[ "$MODE" == "check" ]]; then
  exit 0
fi

NEW_SHA="$(git -C "$SKILL_REPO" rev-parse HEAD)"

# Validate project skills.json and skill directories + SKILL.md frontmatter
python3 - "$REPO_ROOT" "$SKILL_REPO" "$SKILLS_CONFIG" "$LOCK_FILE" "$REMOTE_URL" "$BRANCH" "$OLD_SHA" "$NEW_SHA" <<'PY'
import datetime
import json
import pathlib
import re
import sys

repo_root = pathlib.Path(sys.argv[1])
skill_repo = pathlib.Path(sys.argv[2])
skills_config_path = pathlib.Path(sys.argv[3])
lock_path = pathlib.Path(sys.argv[4])
remote_url, branch, old_sha, new_sha = sys.argv[5:9]

if not skills_config_path.exists():
    raise SystemExit(f"ERROR: Missing {skills_config_path}")

config = json.loads(skills_config_path.read_text(encoding="utf-8"))
entries = config.get("entries", [])
if not any(e.get("path") == "vendor/jacobin/skills" for e in entries):
    raise SystemExit(f"ERROR: {skills_config_path} does not register vendor/jacobin/skills")

skills_root = skill_repo / "skills"
skill_dirs = sorted(
    p for p in skills_root.iterdir()
    if p.is_dir() and (p.name == "jacobin" or p.name.startswith("jacobin-"))
)
if not skill_dirs:
    raise SystemExit(f"ERROR: No jacobin skill directories found under {skills_root}")

validated = []
for d in skill_dirs:
    skill_md = d / "SKILL.md"
    if not skill_md.is_file():
        raise SystemExit(f"ERROR: Missing SKILL.md in {d}")
    text = skill_md.read_text(encoding="utf-8")
    m = re.match(r"^---\n(.*?)\n---", text, re.DOTALL)
    if not m:
        raise SystemExit(f"ERROR: Invalid YAML frontmatter in {skill_md}")
    fm = m.group(1)
    if not re.search(r"^name:\s*\S+", fm, re.MULTILINE):
        raise SystemExit(f"ERROR: Missing frontmatter 'name' in {skill_md}")
    if not re.search(r"^description:\s*\S+", fm, re.MULTILINE):
        raise SystemExit(f"ERROR: Missing frontmatter 'description' in {skill_md}")
    validated.append(d.name)

packs_root = skill_repo / "packs"
packs = []
if packs_root.is_dir():
    for skill_md in sorted(packs_root.glob("*/*/SKILL.md")):
        packs.append(str(skill_md.parent.relative_to(skill_repo)))

manifest_version = "unknown"
manifest = skills_root / "jacobin" / "references" / "bundle-manifest.yaml"
if manifest.is_file():
    vm = re.search(r"^version:\s*(\S+)", manifest.read_text(encoding="utf-8"), re.MULTILINE)
    if vm:
        manifest_version = vm.group(1)

now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")
lock_data = {
    "name": "jacobin",
    "repository": remote_url,
    "branch": branch,
    "local_repo": "vendor/jacobin",
    "bundle_version": manifest_version,
    "commit": new_sha,
    "previous_commit": old_sha if old_sha != new_sha else (
        json.loads(lock_path.read_text(encoding="utf-8")).get("previous_commit", old_sha)
        if lock_path.is_file() else old_sha
    ),
    "skills_path": "vendor/jacobin/skills",
    "skills": validated,
    "packs": packs,
    "updated_at": now,
}
lock_path.write_text(json.dumps(lock_data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

print(f"Validated {len(validated)} skills (bundle v{manifest_version}): {', '.join(validated)}")
if packs:
    print(f"Detected optional packs: {', '.join(packs)}")
print(f"Updated lock file: {lock_path.relative_to(repo_root)} @ {new_sha[:7]}")
PY

if [[ -f "$SKILL_REPO/scripts/check_skills.py" ]]; then
  echo "Running upstream Jacobin G1 gate (scripts/check_skills.py)..."
  python3 "$SKILL_REPO/scripts/check_skills.py"
fi

sync_target() {
  local dest="$1"
  local label="$2"
  mkdir -p "$dest"
  for src in "$SKILL_REPO/skills/jacobin" "$SKILL_REPO/skills/jacobin-"*; do
    [[ -d "$src" ]] || continue
    local name
    name="$(basename "$src")"
    local dst="$dest/$name"
    if [[ -e "$dst" || -L "$dst" ]]; then
      if diff -rq "$src" "$dst" >/dev/null 2>&1; then
        continue
      fi
      if [[ "$FORCE_SYNC" -ne 1 ]]; then
        echo "SKIP ($label): $dst differs from upstream. Inspect diff or rerun with --force." >&2
        diff -rq "$src" "$dst" >&2 || true
        continue
      fi
      rm -rf "$dst"
    fi
    cp -R "$src" "$dst"
    echo "Synced ($label): $dst"
  done
  for existing in "$dest/jacobin" "$dest/jacobin-"*; do
    [[ -e "$existing" || -L "$existing" ]] || continue
    local name
    name="$(basename "$existing")"
    if [[ ! -d "$SKILL_REPO/skills/$name" ]]; then
      echo "WARN ($label): stale skill copy not in upstream skills/: $existing (may have moved to packs/; review and remove manually if unused)" >&2
    fi
  done
}

if [[ "$SYNC_CODEX" -eq 1 ]]; then
  sync_target "${CODEX_HOME:-$HOME/.codex}/skills" "codex"
fi

if [[ "$SYNC_GLOBAL" -eq 1 ]]; then
  sync_target "$HOME/.gemini/config/skills" "gemini-global"
fi

if [[ "$OLD_SHA" != "$NEW_SHA" ]]; then
  echo "Skill bundle updated: ${OLD_SHA:0:7} -> ${NEW_SHA:0:7}"
  git -C "$SKILL_REPO" diff --stat "$OLD_SHA" "$NEW_SHA"
fi
