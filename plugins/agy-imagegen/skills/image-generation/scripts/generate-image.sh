#!/usr/bin/env bash
# Generate images with Gemini (Antigravity CLI or Gemini API), OpenAI (Images API),
# Pollinations (free, no key) or a local OpenAI-compatible image server, and save them.
#
# This is the macOS and Linux counterpart of generate-image.ps1. Same flags, same
# stdout/stderr contract, same backends. Windows keeps the PowerShell script (DPAPI
# and System.Drawing). One script covers both Unix platforms; uname selects the
# few places they differ.
#
# Run it with bash, even if your interactive shell is zsh:
#   bash generate-image.sh -Check
#   ./generate-image.sh -Description "a red fox"          # shebang is bash
#
# Platform notes (why the branches exist):
#   base64   Darwin: base64 -i file -b 0 / base64 -D -i file -o file
#            Linux:  base64 -w 0 file / base64 -d file
#   stat     Darwin: stat -f %m    Linux: stat -c %Y
#            (BSD find has no -newermt, so mtimes are compared in the shell.)
#   sed -i   not used. BSD sed needs "sed -i ''"; GNU sed needs "sed -i".
#            Replacements go through a new file, or sed writes to stdout.
#   open     this script does not open the image (neither does the PowerShell one).
#            View it with: macOS `open <path>`, Linux `xdg-open <path>`.
#   keys     macOS Keychain (`security`), Linux Secret Service (`secret-tool`),
#            else a mode-0600 file under the platform config dir.
#   pixels   macOS `sips` (built in), else ImageMagick, else ffmpeg.
#   agy      PATH, else ~/.local/bin/agy (the official install.sh location).
#   brain    ~/.gemini/antigravity-cli/brain  (override with AGY_BRAIN_DIR)
#   line endings  this file is LF. See .gitattributes.
#
# Bash 3.2 (the bash that ships with macOS) is enough. Do not use bash 4 features.
#
# Flags match generate-image.ps1. GNU-style long options are accepted too.

set -euo pipefail

# --- small utilities -----------------------------------------------------------------

say() { printf '%s\n' "$*" >&2; }

die() {
  printf '%s\n' "$*" >&2
  exit 1
}

# Record a per-image error and return failure. Callers in the batch loop print it.
# Must be a function: several paths run inside $(...) and need the text in a file.
fail() {
  printf '%s\n' "$*" > "${work_dir}/last-error.txt"
  return 1
}

have_cmd() { command -v "$1" >/dev/null 2>&1; }

os_name() { uname -s; }

is_darwin() { [ "$(os_name)" = "Darwin" ]; }

uuid_short() {
  local id=""
  if have_cmd uuidgen; then
    id=$(uuidgen | tr -d '-' | tr '[:upper:]' '[:lower:]')
    printf '%s\n' "${id:0:8}"
    return 0
  fi
  if have_cmd python3; then
    python3 -c 'import uuid; print(uuid.uuid4().hex[:8])'
    return 0
  fi
  if have_cmd node; then
    node -e 'console.log(require("crypto").randomBytes(4).toString("hex"))'
    return 0
  fi
  od -An -tx1 -N 4 /dev/urandom | tr -d ' \n'
}

trim() {
  local s="$1"
  s=${s%$'\r'}
  # shellcheck disable=SC2001
  printf '%s' "$s" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

# --- base64 (BSD vs GNU) -------------------------------------------------------------

b64_decode_file() {
  local src="$1" dest="$2"
  rm -f "$dest"
  if is_darwin; then
    base64 -D -i "$src" -o "$dest"
  else
    base64 -d "$src" > "$dest"
  fi
}

# Encode is used when jq has to embed a reference image. Python and Node encode
# internally (same result on every OS); the CLI flags differ, so keep them here.
b64_encode_file() {
  if is_darwin; then
    base64 -i "$1" -b 0
  else
    base64 -w 0 "$1"
  fi
}

# --- mtime (BSD vs GNU stat) ---------------------------------------------------------

file_mtime() {
  if is_darwin; then
    stat -f %m "$1"
  else
    stat -c %Y "$1"
  fi
}

# --- paths ---------------------------------------------------------------------------

abspath() {
  local input="$1"
  case "$input" in
    \~) input="$HOME" ;;
    \~/*) input="$HOME/${input#\~/}" ;;
  esac
  if [ -d "$input" ]; then
    (cd "$input" && pwd)
    return 0
  fi
  local dir base
  dir=$(dirname -- "$input")
  base=$(basename -- "$input")
  if [ -d "$dir" ]; then
    printf '%s/%s\n' "$(cd -- "$dir" && pwd)" "$base"
    return 0
  fi
  case "$input" in
    /*) ;;
    *) input="$PWD/$input" ;;
  esac
  local noglob=0
  case $- in
    *f*) ;;
    *) set -f; noglob=1 ;;
  esac
  local IFS='/'
  local seg
  local parts=()
  for seg in $input; do
    case "$seg" in
      ""|.) ;;
      ..)
        if [ "${#parts[@]}" -gt 0 ]; then
          unset 'parts[${#parts[@]}-1]'
        fi
        ;;
      *) parts+=("$seg") ;;
    esac
  done
  if [ "$noglob" -eq 1 ]; then set +f; fi
  if [ "${#parts[@]}" -eq 0 ]; then
    printf '/\n'
    return 0
  fi
  local out="" p
  for p in "${parts[@]}"; do
    out="$out/$p"
  done
  printf '%s\n' "$out"
}

ext_of() {
  local base="${1##*/}"
  local ext="${base##*.}"
  if [ "$ext" = "$base" ] || [ -z "$ext" ]; then
    printf ''
    return 0
  fi
  printf '%s' "$ext" | tr '[:upper:]' '[:lower:]'
}

make_slug() {
  local s
  s=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]/-/g; s/-\{1,\}/-/g; s/^-//; s/-$//')
  s=${s:0:40}
  s=$(printf '%s' "$s" | sed 's/-$//')
  if [ -z "$s" ]; then s="image"; fi
  printf '%s\n' "$s"
}

mime_type() {
  case "$(ext_of "$1")" in
    jpg|jpeg) printf 'image/jpeg' ;;
    webp) printf 'image/webp' ;;
    *) printf 'image/png' ;;
  esac
}

default_image_dir() {
  if [ -n "${AGY_IMAGE_DIR:-}" ]; then
    printf '%s\n' "$AGY_IMAGE_DIR"
    return 0
  fi
  local pics=""
  if is_darwin; then
    pics="$HOME/Pictures"
  else
    if [ -n "${XDG_PICTURES_DIR:-}" ] && [ "$XDG_PICTURES_DIR" != "$HOME" ]; then
      pics="$XDG_PICTURES_DIR"
    fi
    if [ -z "$pics" ] && have_cmd xdg-user-dir; then
      pics=$(xdg-user-dir PICTURES 2>/dev/null || true)
      if [ -z "$pics" ] || [ "$pics" = "$HOME" ]; then pics=""; fi
    fi
    if [ -z "$pics" ]; then
      local f="${XDG_CONFIG_HOME:-$HOME/.config}/user-dirs.dirs"
      if [ -f "$f" ]; then
        pics=$(sed -n 's/^XDG_PICTURES_DIR="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$f" | head -n 1)
        # Match the literal $HOME token written by xdg-user-dirs, not this shell's HOME.
        # shellcheck disable=SC2016
        case "$pics" in
          '$HOME'/*) pics="$HOME/${pics#\$HOME/}" ;;
          '$HOME') pics="" ;;
        esac
      fi
    fi
    if [ -z "$pics" ] || [ "$pics" = "$HOME" ]; then
      pics="$HOME/Pictures"
    fi
  fi
  printf '%s/Generated\n' "${pics%/}"
}

config_dir() {
  if is_darwin; then
    printf '%s\n' "$HOME/Library/Application Support/agy-imagegen"
  else
    printf '%s\n' "${XDG_CONFIG_HOME:-$HOME/.config}/agy-imagegen"
  fi
}

key_file() { printf '%s/%s.key\n' "$(config_dir)" "$1"; }

# --- locating agy --------------------------------------------------------------------

find_agy() {
  if [ -n "${AGY_EXE:-}" ]; then
    if [ -e "$AGY_EXE" ]; then
      printf '%s\n' "$AGY_EXE"
      return 0
    fi
    return 1
  fi
  if have_cmd agy; then
    command -v agy
    return 0
  fi
  local c
  for c in "$HOME/.local/bin/agy" "/usr/local/bin/agy" "$HOME/.config/Antigravity/bin/agy"; do
    if [ -x "$c" ]; then
      printf '%s\n' "$c"
      return 0
    fi
  done
  return 1
}

agy_brain_dir() {
  if [ -n "${AGY_BRAIN_DIR:-}" ]; then
    printf '%s\n' "$AGY_BRAIN_DIR"
  else
    printf '%s\n' "$HOME/.gemini/antigravity-cli/brain"
  fi
}

# --- API keys ------------------------------------------------------------------------
# Order matches Windows: environment variable, then a saved sign-in.
# macOS saved keys live in the login Keychain. Linux uses Secret Service when
# secret-tool answers quickly, otherwise a 0600 file. The file is not encrypted;
# the message at -Login says so.

get_env_key() {
  case "$1" in
    openai) printf '%s' "${OPENAI_API_KEY:-}" ;;
    *)
      if [ -n "${GEMINI_API_KEY:-}" ]; then
        printf '%s' "$GEMINI_API_KEY"
      else
        printf '%s' "${GOOGLE_API_KEY:-}"
      fi
      ;;
  esac
}

# Cap a command so a keyring daemon that wants a GUI prompt cannot stall -Check.
run_with_timeout() {
  local secs="$1"
  shift
  local out err pid ec i
  out=$(mktemp "${work_dir}/tout.XXXXXX")
  err=$(mktemp "${work_dir}/terr.XXXXXX")
  "$@" >"$out" 2>"$err" &
  pid=$!
  i=0
  while [ "$i" -lt "$secs" ]; do
    if ! kill -0 "$pid" 2>/dev/null; then
      ec=0
      wait "$pid" || ec=$?
      cat "$out"
      rm -f "$out" "$err"
      return "$ec"
    fi
    sleep 1
    i=$((i + 1))
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -f "$out" "$err"
  return 124
}

keyring_get() {
  local provider="$1"
  if is_darwin; then
    have_cmd security || return 1
    security find-generic-password -s "agy-imagegen" -a "$provider" -w 2>/dev/null || return 1
    return 0
  fi
  have_cmd secret-tool || return 1
  run_with_timeout 3 secret-tool lookup service agy-imagegen username "$provider" || return 1
}

keyring_set() {
  local provider="$1" key="$2"
  if is_darwin; then
    have_cmd security || return 1
    # -w puts the key in the process list for a moment; that is how `security` takes it.
    # -A lets later headless `security -w` reads succeed without a GUI prompt.
    # -U replaces an existing item. The login keychain still encrypts it for this user.
    security add-generic-password -U -A -s "agy-imagegen" -a "$provider" -w "$key" >/dev/null || return 1
    return 0
  fi
  have_cmd secret-tool || return 1
  printf '%s' "$key" | run_with_timeout 5 secret-tool store --label="agy-imagegen ${provider}" service agy-imagegen username "$provider" || return 1
  return 0
}

keyring_del() {
  local provider="$1"
  if is_darwin; then
    have_cmd security || return 1
    security delete-generic-password -s "agy-imagegen" -a "$provider" >/dev/null 2>&1 || return 1
    return 0
  fi
  have_cmd secret-tool || return 1
  secret-tool clear service agy-imagegen username "$provider" >/dev/null 2>&1 || return 1
  return 0
}

read_key_file() {
  local f
  f=$(key_file "$1")
  [ -f "$f" ] || return 1
  local k=""
  IFS= read -r k < "$f" || true
  k=$(trim "$k")
  [ -n "$k" ] || return 1
  printf '%s' "$k"
}

get_api_key() {
  local provider="$1" k
  k=$(get_env_key "$provider")
  if [ -n "$k" ]; then
    printf '%s' "$k"
    return 0
  fi
  if k=$(keyring_get "$provider" 2>/dev/null); then
    k=$(printf '%s' "$k" | tr -d '\r\n')
    if [ -n "$k" ]; then
      printf '%s' "$k"
      return 0
    fi
  fi
  read_key_file "$provider"
}

get_key_source() {
  local provider="$1"
  if [ -n "$(get_env_key "$provider")" ]; then
    printf 'environment variable'
    return 0
  fi
  if get_api_key "$provider" >/dev/null 2>&1; then
    printf 'saved sign-in'
    return 0
  fi
  return 1
}

write_key_file() {
  local provider="$1" key="$2" f dir
  f=$(key_file "$provider")
  dir=$(dirname -- "$f")
  mkdir -p "$dir"
  chmod 700 "$dir" || true
  (
    umask 077
    printf '%s\n' "$key" > "$f"
  )
  chmod 600 "$f"
}

# --- JSON helper: python3, node, or jq ----------------------------------------------

json_runtime() {
  if [ -n "${IMAGEGEN_JSON_TOOL:-}" ]; then
    case "${IMAGEGEN_JSON_TOOL}" in
      python3|node|jq) ;;
      *)
        printf '%s\n' "IMAGEGEN_JSON_TOOL must be python3, node, or jq." >&2
        return 1
        ;;
    esac
    if ! have_cmd "$IMAGEGEN_JSON_TOOL"; then
      printf '%s\n' "IMAGEGEN_JSON_TOOL=${IMAGEGEN_JSON_TOOL} was not found on PATH." >&2
      return 1
    fi
    printf '%s\n' "$IMAGEGEN_JSON_TOOL"
    return 0
  fi
  if have_cmd python3; then printf 'python3\n'; return 0; fi
  if have_cmd node; then printf 'node\n'; return 0; fi
  if have_cmd jq; then printf 'jq\n'; return 0; fi
  printf '%s\n' "Need python3, Node.js, or jq to handle JSON." >&2
  return 1
}

run_py() {
  python3 - "$@" <<'PY'
import base64, json, sys
from pathlib import Path

argv = sys.argv[1:]
if not argv:
    sys.exit(2)
cmd, args = argv[0], argv[1:]

def mime(p):
    pl = p.lower()
    if pl.endswith(".jpg") or pl.endswith(".jpeg"):
        return "image/jpeg"
    if pl.endswith(".webp"):
        return "image/webp"
    return "image/png"

def load(path):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except Exception:
        sys.exit(2)

if cmd == "urlencode":
    import urllib.parse
    sys.stdout.write(urllib.parse.quote(args[0], safe=""))
elif cmd == "field":
    data = load(args[0])
    cur = data
    for part in args[1].split("."):
        if isinstance(cur, list):
            try:
                cur = cur[int(part)]
            except Exception:
                sys.exit(2)
        elif isinstance(cur, dict) and part in cur and cur[part] is not None:
            cur = cur[part]
        else:
            sys.exit(2)
    if isinstance(cur, str):
        sys.stdout.write(cur)
    elif isinstance(cur, (int, float)) and not isinstance(cur, bool):
        sys.stdout.write(str(cur))
    else:
        sys.stdout.write(json.dumps(cur, ensure_ascii=False))
elif cmd == "openai-body":
    payload = {"prompt": args[1], "n": 1}
    if args[2]:
        payload["model"] = args[2]
    Path(args[0]).write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
elif cmd == "gemini-body":
    out, desc, model, refs = args[0], args[1], args[2], args[3:]
    if model.lower().startswith("imagen"):
        body = {"instances": [{"prompt": desc}], "parameters": {"sampleCount": 1}}
    else:
        parts = [{"text": desc}]
        for r in refs:
            raw = base64.b64encode(Path(r).read_bytes()).decode("ascii")
            parts.append({"inline_data": {"mime_type": mime(r), "data": raw}})
        body = {
            "contents": [{"parts": parts}],
            "generationConfig": {"responseModalities": ["TEXT", "IMAGE"]},
        }
    Path(out).write_text(json.dumps(body, ensure_ascii=False), encoding="utf-8")
elif cmd == "openai-take":
    obj = load(args[0])
    data = obj.get("data") or []
    if not data:
        sys.stderr.write("OpenAI images API returned no image.\n")
        sys.exit(4)
    item = data[0] or {}
    if item.get("b64_json"):
        Path(args[1]).write_text(item["b64_json"], encoding="ascii")
        sys.stdout.write("b64")
    elif item.get("url"):
        sys.stdout.write("url " + item["url"])
    else:
        sys.stderr.write("OpenAI images API returned neither b64_json nor url.\n")
        sys.exit(4)
elif cmd == "gemini-take":
    obj = load(args[0])
    preds = obj.get("predictions") or []
    if preds and isinstance(preds[0], dict) and preds[0].get("bytesBase64Encoded"):
        Path(args[1]).write_text(preds[0]["bytesBase64Encoded"], encoding="ascii")
        sys.stdout.write("b64")
        sys.exit(0)
    parts = []
    try:
        parts = obj["candidates"][0]["content"].get("parts") or []
    except Exception:
        parts = []
    for p in parts:
        if isinstance(p, dict):
            inline = p.get("inlineData") or p.get("inline_data") or {}
            if inline.get("data"):
                Path(args[1]).write_text(inline["data"], encoding="ascii")
                sys.stdout.write("b64")
                sys.exit(0)
    texts = [p.get("text", "") for p in parts if isinstance(p, dict) and p.get("text")]
    sys.stdout.write(" ".join(texts))
    sys.exit(3)
else:
    sys.stderr.write("Unknown helper command\n")
    sys.exit(2)
PY
}

run_node() {
  node - "$@" <<'JS'
const fs = require("fs");
const args = process.argv.slice(2);
const cmd = args[0];
const rest = args.slice(1);

function mime(p) {
  const pl = p.toLowerCase();
  if (pl.endsWith(".jpg") || pl.endsWith(".jpeg")) return "image/jpeg";
  if (pl.endsWith(".webp")) return "image/webp";
  return "image/png";
}

function load(path) {
  try {
    return JSON.parse(fs.readFileSync(path, "utf8"));
  } catch (e) {
    process.exitCode = 2;
    return null;
  }
}

function urlencode(s) {
  return encodeURIComponent(s).replace(/[!'()*]/g, (c) =>
    "%" + c.charCodeAt(0).toString(16).toUpperCase()
  );
}

if (cmd === "urlencode") {
  process.stdout.write(urlencode(rest[0]));
} else if (cmd === "field") {
  const data = load(rest[0]);
  if (process.exitCode) {
    /* parsed nothing */
  } else {
    let cur = data;
    for (const part of rest[1].split(".")) {
      if (cur == null) {
        process.exitCode = 2;
        break;
      }
      if (Array.isArray(cur)) cur = cur[Number(part)];
      else if (Object.prototype.hasOwnProperty.call(cur, part) && cur[part] != null) cur = cur[part];
      else {
        process.exitCode = 2;
        break;
      }
    }
    if (!process.exitCode) {
      if (typeof cur === "string") process.stdout.write(cur);
      else if (typeof cur === "number") process.stdout.write(String(cur));
      else process.stdout.write(JSON.stringify(cur));
    }
  }
} else if (cmd === "openai-body") {
  const payload = { prompt: rest[1], n: 1 };
  if (rest[2]) payload.model = rest[2];
  fs.writeFileSync(rest[0], JSON.stringify(payload));
} else if (cmd === "gemini-body") {
  const out = rest[0];
  const desc = rest[1];
  const model = rest[2];
  const refs = rest.slice(3);
  let body;
  if (model.toLowerCase().startsWith("imagen")) {
    body = { instances: [{ prompt: desc }], parameters: { sampleCount: 1 } };
  } else {
    const parts = [{ text: desc }];
    for (const r of refs) {
      const raw = fs.readFileSync(r).toString("base64");
      parts.push({ inline_data: { mime_type: mime(r), data: raw } });
    }
    body = {
      contents: [{ parts }],
      generationConfig: { responseModalities: ["TEXT", "IMAGE"] },
    };
  }
  fs.writeFileSync(out, JSON.stringify(body));
} else if (cmd === "openai-take") {
  const obj = load(rest[0]);
  if (!process.exitCode) {
    const data = (obj && obj.data) || [];
    if (!data.length) {
      process.stderr.write("OpenAI images API returned no image.\n");
      process.exitCode = 4;
    } else {
      const item = data[0] || {};
      if (item.b64_json) {
        fs.writeFileSync(rest[1], item.b64_json);
        process.stdout.write("b64");
      } else if (item.url) {
        process.stdout.write("url " + item.url);
      } else {
        process.stderr.write("OpenAI images API returned neither b64_json nor url.\n");
        process.exitCode = 4;
      }
    }
  }
} else if (cmd === "gemini-take") {
  const obj = load(rest[0]);
  if (!process.exitCode) {
    const preds = (obj && obj.predictions) || [];
    if (preds[0] && preds[0].bytesBase64Encoded) {
      fs.writeFileSync(rest[1], preds[0].bytesBase64Encoded);
      process.stdout.write("b64");
    } else {
      let parts = [];
      try {
        parts = obj.candidates[0].content.parts || [];
      } catch (e) {
        parts = [];
      }
      let wrote = false;
      for (const p of parts) {
        const inline = (p && (p.inlineData || p.inline_data)) || {};
        if (inline.data) {
          fs.writeFileSync(rest[1], inline.data);
          process.stdout.write("b64");
          wrote = true;
          break;
        }
      }
      if (!wrote) {
        const texts = parts.filter((p) => p && p.text).map((p) => p.text);
        process.stdout.write(texts.join(" "));
        process.exitCode = 3;
      }
    }
  }
} else {
  process.stderr.write("Unknown helper command\n");
  process.exitCode = 2;
}
JS
}

run_jq() {
  local cmd="$1"
  shift
  case "$cmd" in
    urlencode)
      jq -nr --arg s "$1" '$s|@uri'
      ;;
    field)
      jq -er --arg k "$2" '.[$k] | if . == null then empty else . end' "$1"
      ;;
    openai-body)
      if [ -n "$3" ]; then
        jq -nc --arg p "$2" --arg m "$3" '{prompt:$p,n:1,model:$m}' > "$1"
      else
        jq -nc --arg p "$2" '{prompt:$p,n:1}' > "$1"
      fi
      ;;
    gemini-body)
      if [ "$#" -gt 3 ]; then
        # jq is not a good place to embed image bytes. The base64 CLI encodes modest
        # files; large refs need python3 or node (no ARG_MAX risk).
        local out="$1" desc="$2" model="$3" ref mime data mlow parts_json
        out="$1"; desc="$2"; model="$3"
        shift 3
        mlow=$(printf '%s' "$model" | tr '[:upper:]' '[:lower:]')
        case "$mlow" in
          imagen*)
            printf '%s\n' "Imagen reference images are not supported." >&2
            return 1
            ;;
        esac
        parts_json=$(jq -nc --arg p "$desc" '[{text:$p}]')
        for ref in "$@"; do
          data=$(b64_encode_file "$ref")
          if [ "${#data}" -gt 1000000 ]; then
            printf '%s\n' "Embedding reference images this large needs python3 or Node.js." >&2
            return 1
          fi
          mime=$(mime_type "$ref")
          parts_json=$(printf '%s' "$parts_json" | jq -c --arg m "$mime" --arg d "$data" '. + [{inline_data:{mime_type:$m,data:$d}}]')
        done
        printf '%s' "$parts_json" | jq -nc --argjson parts "$parts_json" '{contents:[{parts:$parts}],generationConfig:{responseModalities:["TEXT","IMAGE"]}}' > "$out"
        return 0
      fi
      local mlow
      mlow=$(printf '%s' "$3" | tr '[:upper:]' '[:lower:]')
      case "$mlow" in
        imagen*)
          jq -nc --arg p "$2" '{instances:[{prompt:$p}],parameters:{sampleCount:1}}' > "$1"
          ;;
        *)
          jq -nc --arg p "$2" '{contents:[{parts:[{text:$p}]}],generationConfig:{responseModalities:["TEXT","IMAGE"]}}' > "$1"
          ;;
      esac
      ;;
    openai-take)
      if jq -e '.data[0].b64_json != null' "$1" >/dev/null 2>&1; then
        jq -r '.data[0].b64_json' "$1" > "$2"
        printf 'b64'
        return 0
      fi
      if jq -e '.data[0].url != null' "$1" >/dev/null 2>&1; then
        printf 'url %s' "$(jq -r '.data[0].url' "$1")"
        return 0
      fi
      printf '%s\n' "OpenAI images API returned neither b64_json nor url." >&2
      return 4
      ;;
    gemini-take)
      if jq -e '.predictions[0].bytesBase64Encoded != null' "$1" >/dev/null 2>&1; then
        jq -r '.predictions[0].bytesBase64Encoded' "$1" > "$2"
        printf 'b64'
        return 0
      fi
      if jq -e '[.candidates[0].content.parts[]? | (.inlineData.data // .inline_data.data) // empty] | .[0] != null' "$1" >/dev/null 2>&1; then
        jq -r '[.candidates[0].content.parts[] | (.inlineData.data // .inline_data.data) // empty][0]' "$1" > "$2"
        printf 'b64'
        return 0
      fi
      jq -r '[.candidates[0].content.parts[]?.text // empty] | join(" ")' "$1" 2>/dev/null || true
      return 3
      ;;
    *)
      printf '%s\n' "Unknown helper command" >&2
      return 1
      ;;
  esac
}

helper() {
  local rt
  rt=$(json_runtime) || return 1
  case "$rt" in
    python3) run_py "$@" ;;
    node) run_node "$@" ;;
    jq) run_jq "$@" ;;
    *)
      printf '%s\n' "Unknown JSON tool: $rt" >&2
      return 1
      ;;
  esac
}

# --- images --------------------------------------------------------------------------

sniff_ext() {
  local sig size
  size=$(wc -c < "$1" | tr -d ' ')
  if [ "$size" -le 3 ]; then
    printf 'png'
    return 0
  fi
  sig=$(od -An -t x1 -N 12 "$1" | tr -d ' \n' | tr '[:upper:]' '[:lower:]')
  case "$sig" in
    ffd8*) printf 'jpg' ;;
    5249*) printf 'webp' ;;
    89504e47*) printf 'png' ;;
    *) printf 'unknown' ;;
  esac
}

save_bytes_as_image() {
  local src="$1" ext tmp
  ext=$(sniff_ext "$src")
  if [ "$ext" = "unknown" ]; then
    fail "The service returned data that is not an image."
    return 1
  fi
  tmp="${work_dir}/api-$(uuid_short).${ext}"
  cp -f "$src" "$tmp"
  printf '%s\n' "$tmp"
}

convert_with_sips() {
  local src="$1" dest="$2" fmt="$3" errf="$work_dir/convert-err.txt"
  if [ "$fmt" = "jpeg" ]; then
    sips -s format jpeg -s formatOptions 82 "$src" --out "$dest" >/dev/null 2>"$errf" || return 1
  else
    sips -s format "$fmt" "$src" --out "$dest" >/dev/null 2>"$errf" || return 1
  fi
}

convert_with_magick() {
  local bin="$1" src="$2" dest="$3" errf="$work_dir/convert-err.txt"
  "$bin" "$src" -background white -alpha remove -alpha off "$dest" >/dev/null 2>"$errf" || return 1
}

convert_with_ffmpeg() {
  local src="$1" dest="$2" errf="$work_dir/convert-err.txt"
  ffmpeg -y -loglevel error -i "$src" "$dest" >/dev/null 2>"$errf" || return 1
}

save_image() {
  local src="$1" dest="$2"
  local src_ext dst_ext same=0
  src_ext=$(ext_of "$src")
  dst_ext=$(ext_of "$dest")
  if [ "$src_ext" = "$dst_ext" ] || [ -z "$dst_ext" ]; then
    same=1
  fi
  case "$src_ext" in
    jpg|jpeg)
      case "$dst_ext" in
        jpg|jpeg) same=1 ;;
      esac
      ;;
  esac
  if [ "$same" -eq 1 ]; then
    cp -f "$src" "$dest"
    return 0
  fi
  case "$dst_ext" in
    png|bmp|gif|jpg|jpeg) ;;
    *)
      fail "Cannot convert to .${dst_ext} (webp is not a supported output). Source image kept at ${src}"
      return 1
      ;;
  esac
  local fmt="$dst_ext"
  case "$fmt" in
    jpg|jpeg) fmt="jpeg" ;;
  esac
  local errf="$work_dir/convert-err.txt"
  rm -f "$errf"
  if is_darwin && have_cmd sips; then
    if convert_with_sips "$src" "$dest" "$fmt"; then return 0; fi
    fail "Cannot convert to .${dst_ext}. sips failed: $(tr '\n' ' ' < "$errf"). Source image kept at ${src}"
    return 1
  fi
  if have_cmd magick; then
    if convert_with_magick magick "$src" "$dest"; then return 0; fi
    fail "Cannot convert to .${dst_ext}. magick failed: $(tr '\n' ' ' < "$errf"). Source image kept at ${src}"
    return 1
  fi
  if have_cmd convert && convert -version 2>/dev/null | grep -qi imagemagick; then
    if convert_with_magick convert "$src" "$dest"; then return 0; fi
    fail "Cannot convert to .${dst_ext}. convert failed: $(tr '\n' ' ' < "$errf"). Source image kept at ${src}"
    return 1
  fi
  if have_cmd ffmpeg; then
    if convert_with_ffmpeg "$src" "$dest"; then return 0; fi
    fail "Cannot convert to .${dst_ext}. ffmpeg failed: $(tr '\n' ' ' < "$errf"). Source image kept at ${src}"
    return 1
  fi
  fail "Cannot convert to .${dst_ext}. No image converter found (macOS uses sips; on Linux install ImageMagick or ffmpeg). Source image kept at ${src}"
  return 1
}

make_preview() {
  local src="$1" dest="$2" errf="$work_dir/convert-err.txt"
  rm -f "$errf" "$dest"
  if have_cmd magick; then
    if magick "$src" -background white -alpha remove -alpha off -resize '1024x1024>' -quality 82 "$dest" >/dev/null 2>"$errf"; then
      return 0
    fi
  fi
  if have_cmd convert && convert -version 2>/dev/null | grep -qi imagemagick; then
    if convert "$src" -background white -alpha remove -alpha off -resize '1024x1024>' -quality 82 "$dest" >/dev/null 2>"$errf"; then
      return 0
    fi
  fi
  if is_darwin && have_cmd sips; then
    if sips -s format jpeg -s formatOptions 82 --resampleHeightWidthMax 1024 "$src" --out "$dest" >/dev/null 2>"$errf"; then
      return 0
    fi
  fi
  if have_cmd ffmpeg; then
    # Flatten transparency onto white, then fit inside 1024x1024 without upscaling.
    if ffmpeg -y -loglevel error -i "$src" -filter_complex "color=white:size=2x2[c];[c][0]scale2ref[c][i];[c][i]overlay=shortest=1:format=auto,scale='if(gte(iw,ih),min(1024,iw),-2)':'if(gt(ih,iw),min(1024,ih),-2)'" -q:v 3 "$dest" >/dev/null 2>"$errf"; then
      return 0
    fi
    if ffmpeg -y -loglevel error -i "$src" -vf "scale='if(gte(iw,ih),min(1024,iw),-2)':'if(gt(ih,iw),min(1024,ih),-2)'" -q:v 3 "$dest" >/dev/null 2>"$errf"; then
      return 0
    fi
  fi
  return 1
}

resolve_out() {
  local label="$1" index="$2" total="$3"
  local out="$OutputPath" dir slug ts name
  local as_dir=0
  if [ -z "$out" ] || [ -d "$out" ]; then
    as_dir=1
  else
    if [ -z "$(ext_of "$out")" ]; then as_dir=1; fi
  fi
  if [ "$as_dir" -eq 1 ]; then
    if [ -n "$out" ]; then dir="$out"; else dir="$DefaultDir"; fi
    slug=$(make_slug "$label")
    ts=$(date +%Y%m%d-%H%M%S)
    name="${ts}-${slug}"
    if [ "$total" -gt 1 ]; then
      name="${name}-$(printf '%02d' "$index")"
    fi
    out="${dir%/}/${name}.png"
  elif [ "$total" -gt 1 ]; then
    local parent stem ext base
    parent=$(dirname -- "$out")
    base=$(basename -- "$out")
    stem=${base%.*}
    ext=${base##*.}
    out="${parent}/${stem}-$(printf '%02d' "$index").${ext}"
  fi
  out=$(abspath "$out")
  dir=$(dirname -- "$out")
  mkdir -p "$dir"
  printf '%s\n' "$out"
}

# --- backends ------------------------------------------------------------------------

response_is_failure() {
  # Here-string, not a pipe: grep -q under pipefail can turn a match into a failure
  # when the writer gets SIGPIPE.
  grep -E -i -q 'RESOURCE_EXHAUSTED|quota|capacity|rate.?limit|(^|[^0-9])429([^0-9]|$)|generation failed|could not (create|generate)|no image could be' <<< "$1"
}

find_new_image() {
  local dir="$1" since="$2" recurse="$3"
  [ -d "$dir" ] || return 1
  local files f base base_low mt best_m=0 best_f=""
  if [ "$recurse" = "1" ]; then
    files=$(find "$dir" -type f \( -iname '*.png' -o -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.webp' \) 2>/dev/null || true)
  else
    files=$(find "$dir" -maxdepth 1 -type f \( -iname '*.png' -o -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.webp' \) 2>/dev/null || true)
  fi
  [ -n "$files" ] || return 1
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    base=$(basename -- "$f")
    base_low=$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]')
    case "$base_low" in
      ref-*) continue ;;
    esac
    mt=$(file_mtime "$f") || continue
    if [ "$mt" -ge "$since" ] && [ "$mt" -ge "$best_m" ]; then
      best_m=$mt
      best_f=$f
    fi
  done <<EOF
$files
EOF
  [ -n "$best_f" ] || return 1
  printf '%s\n' "$best_f"
}

wait_for_image() {
  local dir="$1" since="$2" recurse="$3"
  local deadline found now
  deadline=$(( $(date +%s) + TimeoutSeconds ))
  while true; do
    now=$(date +%s)
    if [ "$now" -ge "$deadline" ]; then return 1; fi
    if found=$(find_new_image "$dir" "$since" "$recurse"); then
      sleep 0.5
      printf '%s\n' "$found"
      return 0
    fi
    now=$(date +%s)
    if [ $((now + 2)) -ge "$deadline" ]; then return 1; fi
    sleep 2
  done
}

invoke_agy() {
  local desc="$1"
  local exe brain stdout_file stderr_file prompt started since
  exe=$(find_agy) || { fail "agy not found. Install the Antigravity CLI or set AGY_EXE."; return 1; }
  if [ ! -x "$exe" ]; then
    fail "agy is not executable (${exe}). On macOS and Linux run: chmod +x \"${exe}\""
    return 1
  fi
  brain=$(agy_brain_dir)
  stdout_file="${work_dir}/agy-stdout.json"
  stderr_file="${work_dir}/agy-stderr.txt"
  rm -f "$stdout_file" "$stderr_file" "${work_dir}/agy-timed-out"

  if [ "$ref_count" -gt 0 ]; then
    local names="" r n i=0
    for r in "${refs[@]}"; do
      i=$((i + 1))
      n="ref-$(uuid_short)-${i}$(ext_dot "$r")"
      cp -f "$r" "${work_dir}/${n}"
      if [ -z "$names" ]; then names="$n"; else names="${names}, ${n}"; fi
    done
    prompt="Open and look at these reference image file(s) in the current folder: ${names}. Then call your built-in image generation tool right now to generate an image of ${desc}, using the reference image(s) as inspiration or as the thing to edit. Do not run any commands and do not read any other files or skills."
  else
    prompt="Call your built-in image generation tool right now to generate an image of ${desc}. Do not read any files or skills and do not run any commands. Just generate the image."
  fi

  started=$(date +%s)
  since=$((started - 5))
  # Redirect both background jobs. invoke_agy runs inside $(...), and a background
  # sleep that inherits that pipe keeps the substitution open for the whole timeout.
  (
    cd "$work_dir" || exit 1
    exec "$exe" --disable-slash-commands -p "$prompt" --output-format json
  ) >"$stdout_file" 2>"$stderr_file" &
  agy_pid=$!
  (
    sleep "$TimeoutSeconds"
    if kill -0 "$agy_pid" 2>/dev/null; then
      if kill "$agy_pid" 2>/dev/null; then
        printf '1\n' > "${work_dir}/agy-timed-out"
      fi
    fi
  ) >/dev/null 2>&1 &
  watch_pid=$!
  local ec=0
  wait "$agy_pid" || ec=$?
  agy_pid=""
  if have_cmd pkill; then pkill -P "$watch_pid" 2>/dev/null || true; fi
  kill "$watch_pid" 2>/dev/null || true
  wait "$watch_pid" 2>/dev/null || true
  watch_pid=""
  if [ -f "${work_dir}/agy-timed-out" ] && [ "$ec" -ne 0 ]; then
    fail "agy timed out after ${TimeoutSeconds} seconds."
    return 1
  fi

  local raw err cid response conv found
  raw=""
  err=""
  if [ -f "$stdout_file" ]; then raw=$(cat "$stdout_file"); fi
  if [ -f "$stderr_file" ]; then err=$(cat "$stderr_file"); fi
  cid=$(helper field "$stdout_file" conversation_id 2>/dev/null || true)
  if [ -z "$cid" ]; then
    fail "agy returned no usable JSON (exit ${ec}). stdout: ${raw} stderr: ${err}"
    return 1
  fi
  response=$(helper field "$stdout_file" response 2>/dev/null || true)
  conv="${brain%/}/${cid}"

  if response_is_failure "$response"; then
    if found=$(find_new_image "$conv" "$since" 1); then
      printf '%s\n' "$found"
      return 0
    fi
    fail "agy could not generate the image: ${response}"
    return 1
  fi

  if found=$(wait_for_image "$conv" "$since" 0); then
    printf '%s\n' "$found"
    return 0
  fi
  fail "No image appeared for agy conversation ${cid}. agy said: ${response}"
  return 1
}

ext_dot() {
  local e
  e=$(ext_of "$1")
  if [ -n "$e" ]; then printf '.%s' "$e"; fi
}

curl_code() {
  # curl_code OUTFILE [curl args...]  -> prints the HTTP code, returns curl's status
  local out="$1"
  shift
  local cerr="${work_dir}/curl-err.txt"
  local http ec=0
  http=$(curl -sS --max-time "$TimeoutSeconds" -o "$out" -w "%{http_code}" "$@" 2>"$cerr") || ec=$?
  printf '%s' "$http"
  return "$ec"
}

take_api_image() {
  local kind="$1" resp="$2" tag="$3"
  local b64file bin
  b64file="${work_dir}/api-$(uuid_short).b64"
  bin="${work_dir}/api-$(uuid_short).bin"
  local result ec=0
  result=$(helper "${kind}" "$resp" "$b64file" 2>"${work_dir}/helper-err.txt") || ec=$?
  if [ "$ec" -eq 3 ]; then
    fail "${tag} returned no image. It said: ${result}"
    return 1
  fi
  if [ "$ec" -ne 0 ]; then
    local extra=""
    if [ -f "${work_dir}/helper-err.txt" ]; then extra=$(cat "${work_dir}/helper-err.txt"); fi
    fail "${tag} images API returned no image. ${extra}"
    return 1
  fi
  case "$result" in
    b64)
      b64_decode_file "$b64file" "$bin" || { fail "Could not decode the image returned by ${tag}."; return 1; }
      save_bytes_as_image "$bin"
      ;;
    url\ *)
      local url="${result#url }"
      local http ec2=0
      http=$(curl_code "$bin" "$url") || ec2=$?
      if [ "$ec2" -ne 0 ] || [ "${http:-0}" -lt 200 ] || [ "${http:-0}" -ge 300 ]; then
        fail "${tag} image download failed (HTTP ${http})."
        return 1
      fi
      save_bytes_as_image "$bin"
      ;;
    *)
      fail "${tag} images API returned neither b64_json nor url."
      return 1
      ;;
  esac
}

invoke_images_api() {
  local desc="$1" base="$2" key="$3" model="$4" tag="$5"
  base=${base%/}
  have_cmd curl || { fail "curl is required for the ${tag} backend."; return 1; }
  local resp
  resp="${work_dir}/resp-$(uuid_short).json"
  local http ec=0 body
  if [ "$ref_count" -gt 0 ]; then
    local -a form=()
    # Read the prompt from a file so semicolons and quotes stay part of the text.
    # curl -F treats ";" in the argument as the start of form options.
    local pfile="${work_dir}/prompt.txt"
    printf '%s' "$desc" > "$pfile"
    if [ -n "$model" ]; then form+=(-F "model=${model}"); fi
    form+=(-F "prompt=<${pfile}")
    local r
    for r in "${refs[@]}"; do
      form+=(-F "image[]=@${r};type=$(mime_type "$r");filename=$(basename -- "$r")")
    done
    local -a hdr=()
    if [ -n "$key" ]; then hdr+=(-H "Authorization: Bearer ${key}"); fi
    if [ "${#hdr[@]}" -gt 0 ]; then
      http=$(curl_code "$resp" -X POST "${hdr[@]}" "${form[@]}" "${base}/images/edits") || ec=$?
    else
      http=$(curl_code "$resp" -X POST "${form[@]}" "${base}/images/edits") || ec=$?
    fi
  else
    body="${work_dir}/body-$(uuid_short).json"
    helper openai-body "$body" "$desc" "$model" || { fail "Could not build the ${tag} request. Install python3, Node.js, or jq."; return 1; }
    local -a hdr2=(-H "Content-Type: application/json; charset=utf-8")
    if [ -n "$key" ]; then hdr2+=(-H "Authorization: Bearer ${key}"); fi
    http=$(curl_code "$resp" -X POST "${hdr2[@]}" --data-binary "@${body}" "${base}/images/generations") || ec=$?
  fi
  if [ "$ec" -ne 0 ]; then
    fail "${tag} images API request failed (curl exit ${ec})."
    return 1
  fi
  if [ "${http:-0}" -lt 200 ] || [ "${http:-0}" -ge 300 ]; then
    local detail=""
    if [ -f "$resp" ]; then detail=$(cat "$resp"); fi
    fail "${tag} images API returned ${http}: ${detail}"
    return 1
  fi
  take_api_image openai-take "$resp" "$tag"
}

invoke_openai() {
  local desc="$1" key base model
  key=$(get_api_key openai || true)
  if [ -z "$key" ]; then
    fail "Not signed in to OpenAI. Run the script with -Login once (or set OPENAI_API_KEY)."
    return 1
  fi
  if [ -n "${OPENAI_BASE_URL:-}" ]; then base="$OPENAI_BASE_URL"; else base="https://api.openai.com/v1"; fi
  if [ -n "$Model" ]; then model="$Model"
  elif [ -n "${OPENAI_IMAGE_MODEL:-}" ]; then model="$OPENAI_IMAGE_MODEL"
  else model="gpt-image-2"; fi
  invoke_images_api "$desc" "$base" "$key" "$model" "OpenAI"
}

invoke_local() {
  local desc="$1" model=""
  if [ -z "${IMAGEGEN_LOCAL_URL:-}" ]; then
    fail "IMAGEGEN_LOCAL_URL is not set. Point it at a local OpenAI-compatible image server, e.g. http://127.0.0.1:8080/v1"
    return 1
  fi
  if [ -n "$Model" ]; then model="$Model"; else model="${IMAGEGEN_LOCAL_MODEL:-}"; fi
  invoke_images_api "$desc" "$IMAGEGEN_LOCAL_URL" "" "$model" "Local"
}

invoke_gemini() {
  local desc="$1" key model base url body resp http ec=0 mlow
  key=$(get_api_key gemini || true)
  if [ -z "$key" ]; then
    fail "Not signed in to Gemini. Run the script with -Login -Provider gemini once (or set GEMINI_API_KEY)."
    return 1
  fi
  if [ -n "$Model" ]; then model="$Model"
  elif [ -n "${GEMINI_IMAGE_MODEL:-}" ]; then model="$GEMINI_IMAGE_MODEL"
  else model="gemini-2.5-flash-image"; fi
  mlow=$(printf '%s' "$model" | tr '[:upper:]' '[:lower:]')
  case "$mlow" in
    imagen*)
      if [ "$ref_count" -gt 0 ]; then
        fail "Imagen models don't take reference images. Use a Gemini image model (e.g. gemini-2.5-flash-image) or drop -Reference."
        return 1
      fi
      ;;
  esac
  have_cmd curl || { fail "curl is required for the Gemini backend."; return 1; }
  body="${work_dir}/body-$(uuid_short).json"
  resp="${work_dir}/resp-$(uuid_short).json"
  if [ "$ref_count" -gt 0 ]; then
    helper gemini-body "$body" "$desc" "$model" "${refs[@]}" || { fail "Could not build the Gemini request. Install python3, Node.js, or jq."; return 1; }
  else
    helper gemini-body "$body" "$desc" "$model" || { fail "Could not build the Gemini request. Install python3, Node.js, or jq."; return 1; }
  fi
  if [ -n "${GEMINI_API_BASE:-}" ]; then
    base="${GEMINI_API_BASE%/}/v1beta/models/${model}"
  else
    base="https://generativelanguage.googleapis.com/v1beta/models/${model}"
  fi
  case "$mlow" in
    imagen*) url="${base}:predict" ;;
    *) url="${base}:generateContent" ;;
  esac
  http=$(curl_code "$resp" -X POST -H "x-goog-api-key: ${key}" -H "Content-Type: application/json; charset=utf-8" --data-binary "@${body}" "$url") || ec=$?
  if [ "$ec" -ne 0 ]; then
    local detail=""
    if [ -f "$resp" ]; then detail=$(cat "$resp"); fi
    fail "Gemini API error: curl exit ${ec} ${detail}"
    return 1
  fi
  if [ "${http:-0}" -lt 200 ] || [ "${http:-0}" -ge 300 ]; then
    local detail=""
    if [ -f "$resp" ]; then detail=$(cat "$resp"); fi
    fail "Gemini API error: HTTP ${http} ${detail}"
    return 1
  fi
  local kind_ec=0 result
  result=$(helper gemini-take "$resp" "${work_dir}/gem.b64" 2>"${work_dir}/helper-err.txt") || kind_ec=$?
  if [ "$kind_ec" -eq 3 ]; then
    case "$mlow" in
      imagen*)
        fail "Imagen returned no image (it may have been filtered). Response: $(cat "$resp")"
        ;;
      *)
        fail "Gemini returned no image. It said: ${result}"
        ;;
    esac
    return 1
  fi
  if [ "$kind_ec" -ne 0 ] || [ "$result" != "b64" ]; then
    fail "Gemini API error: $(cat "$resp" 2>/dev/null || true)"
    return 1
  fi
  local bin
  bin="${work_dir}/gem-$(uuid_short).bin"
  b64_decode_file "${work_dir}/gem.b64" "$bin" || { fail "Could not decode the image returned by Gemini."; return 1; }
  save_bytes_as_image "$bin"
}

invoke_pollinations() {
  local desc="$1" model url enc_d enc_m tmp http ec=0 seed hint
  if [ "$ref_count" -gt 0 ]; then
    fail "The pollinations backend doesn't take reference images. Use agy, gemini, openai or local."
    return 1
  fi
  have_cmd curl || { fail "curl is required for the pollinations backend."; return 1; }
  if [ -n "$Model" ]; then model="$Model"
  elif [ -n "${POLLINATIONS_MODEL:-}" ]; then model="$POLLINATIONS_MODEL"
  else model="flux"; fi
  enc_d=$(helper urlencode "$desc") || { fail "Need python3, Node.js, or jq to encode the prompt."; return 1; }
  enc_m=$(helper urlencode "$model") || { fail "Need python3, Node.js, or jq to encode the model name."; return 1; }
  seed=$(( (RANDOM * 32768 + RANDOM) % 999999 ))
  url="https://image.pollinations.ai/prompt/${enc_d}?model=${enc_m}&width=1024&height=1024&nologo=true&seed=${seed}"
  tmp="${work_dir}/poll-$(uuid_short).bin"
  http=$(curl_code "$tmp" "$url") || ec=$?
  hint=""
  if [ "${http:-0}" = "402" ] || [ "${http:-0}" = "429" ]; then
    hint=" The free anonymous tier has a usage limit and is rate-limited right now; wait a while or use another backend (agy, gemini, openai, local)."
  fi
  if [ "$ec" -ne 0 ]; then
    fail "Pollinations request failed: curl exit ${ec}.${hint}"
    return 1
  fi
  if [ "${http:-0}" -lt 200 ] || [ "${http:-0}" -ge 300 ]; then
    fail "Pollinations request failed: HTTP ${http}.${hint}"
    return 1
  fi
  save_bytes_as_image "$tmp"
}

word_in_list() {
  local needle="$1" list="$2"
  case " ${list} " in
    *" ${needle} "*) return 0 ;;
    *) return 1 ;;
  esac
}

load_enabled() {
  enabled=()
  local avail=()
  if find_agy >/dev/null 2>&1; then avail+=("agy"); fi
  if get_api_key gemini >/dev/null 2>&1; then avail+=("gemini"); fi
  if get_api_key openai >/dev/null 2>&1; then avail+=("openai"); fi
  if [ -n "${IMAGEGEN_LOCAL_URL:-}" ]; then avail+=("local"); fi

  if [ -z "${IMAGEGEN_BACKENDS:-}" ]; then
    if [ "${#avail[@]}" -gt 0 ]; then
      local a
      for a in "${avail[@]}"; do enabled+=("$a"); done
    fi
    return 0
  fi

  local want a
  want=$(printf '%s' "$IMAGEGEN_BACKENDS" | tr '[:upper:]' '[:lower:]' | tr ',;' '  ')
  if [ "${#avail[@]}" -gt 0 ]; then
    for a in "${avail[@]}"; do
      if word_in_list "$a" "$want"; then enabled+=("$a"); fi
    done
  fi
  if word_in_list "pollinations" "$want"; then enabled+=("pollinations"); fi
}

select_backend() {
  local desc="$1"
  load_enabled
  local n=${#enabled[@]}
  if [ "$n" -eq 0 ]; then
    fail "No image backend is available/enabled. Run with -Check to see what is detected."
    return 1
  fi
  if [ "$n" -eq 1 ]; then
    printf '%s\n' "${enabled[0]}"
    return 0
  fi
  local low precise=0 draft=0
  low=$(printf '%s' "$desc" | tr '[:upper:]' '[:lower:]')
  if [ "$ref_count" -gt 0 ] || grep -E -q '(^|[^a-z0-9])(text|logo|typograph|lettering|poster|sign|label|diagram|infographic|ui|screenshot|mockup|icon|slide|menu)([^a-z0-9]|$)' <<< "$low"; then
    precise=1
  fi
  if grep -E -q '(^|[^a-z0-9])(draft|sketch|rough|quick|placeholder)([^a-z0-9]|$)' <<< "$low"; then
    draft=1
  fi
  local order b
  if [ "$draft" -eq 1 ]; then
    order="local pollinations agy gemini openai"
  elif [ "$precise" -eq 1 ]; then
    order="openai gemini agy local pollinations"
  else
    order="agy gemini openai local pollinations"
  fi
  for b in $order; do
    if [ "$b" = "pollinations" ] && [ "$ref_count" -gt 0 ]; then continue; fi
    if word_in_list "$b" "${enabled[*]}"; then
      printf '%s\n' "$b"
      return 0
    fi
  done
  printf '%s\n' "${enabled[0]}"
}

new_one_image() {
  local desc="$1" chosen="$2"
  case "$chosen" in
    openai) invoke_openai "$desc" ;;
    gemini) invoke_gemini "$desc" ;;
    pollinations) invoke_pollinations "$desc" ;;
    local) invoke_local "$desc" ;;
    agy) invoke_agy "$desc" ;;
    *)
      fail "Unknown backend '${chosen}'. Use agy, gemini, openai, pollinations, local or auto."
      return 1
      ;;
  esac
}

# --- argument parsing ----------------------------------------------------------------

usage() {
  cat <<'EOF'
Usage: generate-image.sh [flags]

Flags (same names as generate-image.ps1; long options work too):

  -Description <text>     What the image should show
  -OutputPath <path>      File path or an existing folder
  -Backend <name>         agy | gemini | openai | pollinations | local | auto
  -Model <name>           Model for gemini, openai, pollinations, or local
  -Count <n>              Variations of -Description (1-10)
  -BatchFile <path>       One description per line (max 20)
  -Reference <a|b>        Reference images, separated by |
  -FromFile <path>        Save an existing image instead of generating
  -Check                  Print which backends are available
  -Login / -Logout        Save or remove an API key
  -Provider <name>        openai (default) or gemini, with -Login / -Logout
  -NoVerify               Save a key without calling the API
  -PreviewFor <path>      Write a small JPEG preview and print its path
  -TimeoutSeconds <n>     Give up after this many seconds (default 300)

The saved path is printed as the last line of stdout. Progress goes to stderr.
EOF
}

Description=""
OutputPath=""
Backend=""
Model=""
Count=1
BatchFile=""
Reference=""
FromFile=""
Check=0
Login=0
Logout=0
Provider="openai"
NoVerify=0
PreviewFor=""
TimeoutSeconds=300

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    -Description|--description|-description|--Description)
      [ $# -ge 2 ] || die "Missing value for $1"
      Description="$2"; shift 2 ;;
    --description=*|--Description=*) Description="${1#*=}"; shift ;;
    -OutputPath|--output-path|-outputpath|--OutputPath)
      [ $# -ge 2 ] || die "Missing value for $1"
      OutputPath="$2"; shift 2 ;;
    --output-path=*|--OutputPath=*) OutputPath="${1#*=}"; shift ;;
    -Backend|--backend|-backend|--Backend)
      [ $# -ge 2 ] || die "Missing value for $1"
      Backend="$2"; shift 2 ;;
    --backend=*|--Backend=*) Backend="${1#*=}"; shift ;;
    -Model|--model|-model|--Model)
      [ $# -ge 2 ] || die "Missing value for $1"
      Model="$2"; shift 2 ;;
    --model=*|--Model=*) Model="${1#*=}"; shift ;;
    -Count|--count|-count|--Count)
      [ $# -ge 2 ] || die "Missing value for $1"
      Count="$2"; shift 2 ;;
    --count=*|--Count=*) Count="${1#*=}"; shift ;;
    -BatchFile|--batch-file|-batchfile|--BatchFile)
      [ $# -ge 2 ] || die "Missing value for $1"
      BatchFile="$2"; shift 2 ;;
    --batch-file=*|--BatchFile=*) BatchFile="${1#*=}"; shift ;;
    -Reference|--reference|-reference|--Reference)
      [ $# -ge 2 ] || die "Missing value for $1"
      Reference="$2"; shift 2 ;;
    --reference=*|--Reference=*) Reference="${1#*=}"; shift ;;
    -FromFile|--from-file|-fromfile|--FromFile)
      [ $# -ge 2 ] || die "Missing value for $1"
      FromFile="$2"; shift 2 ;;
    --from-file=*|--FromFile=*) FromFile="${1#*=}"; shift ;;
    -Provider|--provider|-provider|--Provider)
      [ $# -ge 2 ] || die "Missing value for $1"
      Provider="$2"; shift 2 ;;
    --provider=*|--Provider=*) Provider="${1#*=}"; shift ;;
    -TimeoutSeconds|--timeout-seconds|-timeoutseconds|--TimeoutSeconds)
      [ $# -ge 2 ] || die "Missing value for $1"
      TimeoutSeconds="$2"; shift 2 ;;
    --timeout-seconds=*|--TimeoutSeconds=*) TimeoutSeconds="${1#*=}"; shift ;;
    -PreviewFor|--preview-for|-previewfor|--PreviewFor)
      [ $# -ge 2 ] || die "Missing value for $1"
      PreviewFor="$2"; shift 2 ;;
    --preview-for=*|--PreviewFor=*) PreviewFor="${1#*=}"; shift ;;
    -Check|--check|-check|--Check) Check=1; shift ;;
    -Login|--login|-login|--Login) Login=1; shift ;;
    -Logout|--logout|-logout|--Logout) Logout=1; shift ;;
    -NoVerify|--no-verify|-noverify|--NoVerify) NoVerify=1; shift ;;
    *) die "Unknown argument: $1" ;;
  esac
done

case "$(os_name)" in
  MINGW*|MSYS*|CYGWIN*)
    die "On Windows, run generate-image.ps1 with PowerShell. This shell script is for macOS and Linux."
    ;;
esac

Provider=$(printf '%s' "$Provider" | tr '[:upper:]' '[:lower:]')
case "$Provider" in
  openai|gemini) ;;
  *) die "Unknown provider '${Provider}'. Use openai or gemini." ;;
esac

case "$Count" in
  ''|*[!0-9]*) die "-Count must be an integer from 1 to 10." ;;
esac
if [ "$Count" -lt 1 ] || [ "$Count" -gt 10 ]; then
  die "-Count must be an integer from 1 to 10."
fi
case "$TimeoutSeconds" in
  ''|*[!0-9]*) die "-TimeoutSeconds must be a positive integer." ;;
esac
if [ "$TimeoutSeconds" -lt 1 ]; then
  die "-TimeoutSeconds must be a positive integer."
fi

base_tmp="${TMPDIR:-/tmp}"
base_tmp="${base_tmp%/}"
work_dir="${base_tmp}/agy-imagegen"
mkdir -p "$work_dir"

agy_pid=""
watch_pid=""
# Invoked by trap, so shellcheck cannot see a direct call.
# shellcheck disable=SC2317
cleanup() {
  if [ -n "${agy_pid}" ]; then kill "$agy_pid" 2>/dev/null || true; fi
  if [ -n "${watch_pid}" ]; then kill "$watch_pid" 2>/dev/null || true; fi
}
trap cleanup EXIT INT TERM

refs=()
ref_count=0
enabled=()
DefaultDir=$(default_image_dir)

# --- mode: preview -------------------------------------------------------------------

if [ -n "$PreviewFor" ]; then
  if [ ! -f "$PreviewFor" ]; then die "File not found: $PreviewFor"; fi
  prev_dir="${work_dir}/preview"
  mkdir -p "$prev_dir"
  prev_out="${prev_dir}/preview-$(uuid_short).jpg"
  if ! make_preview "$PreviewFor" "$prev_out"; then
    die "Could not make a JPEG preview of ${PreviewFor}. On macOS sips is used; on Linux install ImageMagick or ffmpeg."
  fi
  printf '%s\n' "$prev_out"
  exit 0
fi

# --- mode: logout / login ------------------------------------------------------------

if [ "$Logout" -eq 1 ]; then
  removed=0
  if keyring_del "$Provider"; then removed=1; fi
  f=$(key_file "$Provider")
  if [ -f "$f" ]; then rm -f "$f"; removed=1; fi
  if [ "$removed" -eq 1 ]; then
    printf 'Signed out: saved %s key removed.\n' "$Provider"
  else
    printf 'No saved %s sign-in found.\n' "$Provider"
  fi
  if [ -n "$(get_env_key "$Provider")" ]; then
    printf 'Note: the %s API key is still set in your environment.\n' "$Provider"
  fi
  exit 0
fi

if [ "$Login" -eq 1 ]; then
  if [ "$Provider" = "openai" ]; then key_url="https://platform.openai.com/api-keys"
  else key_url="https://aistudio.google.com/apikey"; fi
  printf 'Sign in to %s for image generation.\n' "$Provider" >&2
  printf 'Create or copy an API key at %s\n' "$key_url" >&2
  plain=""
  if [ -t 0 ]; then
    printf 'Paste your %s API key (input hidden): ' "$Provider" >&2
    IFS= read -r -s plain || true
    printf '\n' >&2
  else
    IFS= read -r plain || true
  fi
  plain=$(trim "$plain")
  if [ -z "$plain" ] || [ "${#plain}" -lt 20 ]; then
    die "That doesn't look like an API key."
  fi
  if [ "$NoVerify" -eq 0 ]; then
    have_cmd curl || die "curl is required to verify the key. Re-run with -NoVerify to save it anyway."
    vbody="${work_dir}/verify-$(uuid_short).json"
    verr="${work_dir}/verify-err.txt"
    http=""
    ec=0
    if [ "$Provider" = "openai" ]; then
      if [ -n "${OPENAI_BASE_URL:-}" ]; then vbase="${OPENAI_BASE_URL%/}"; else vbase="https://api.openai.com/v1"; fi
      http=$(curl -sS --max-time 30 -o "$vbody" -w "%{http_code}" -H "Authorization: Bearer ${plain}" "${vbase}/models" 2>"$verr") || ec=$?
    else
      if [ -n "${GEMINI_API_BASE:-}" ]; then gbase="${GEMINI_API_BASE%/}"; else gbase="https://generativelanguage.googleapis.com"; fi
      http=$(curl -sS --max-time 30 -o "$vbody" -w "%{http_code}" -H "x-goog-api-key: ${plain}" "${gbase}/v1beta/models" 2>"$verr") || ec=$?
    fi
    if [ "$ec" -ne 0 ]; then
      msg=$(tr '\n' ' ' < "$verr" 2>/dev/null || true)
      die "Could not verify the key (${msg}). Nothing was saved. Re-run with -NoVerify to save it anyway."
    fi
    case "$http" in
      400|401|403)
        die "${Provider} rejected that key (${http}). Nothing was saved."
        ;;
      2*) ;;
      *)
        die "Could not verify the key (HTTP ${http}). Nothing was saved. Re-run with -NoVerify to save it anyway."
        ;;
    esac
  fi
  where=""
  encrypted=0
  if keyring_set "$Provider" "$plain"; then
    encrypted=1
    if is_darwin; then
      where="macOS Keychain service agy-imagegen, account ${Provider}"
    else
      where="the system keyring (secret service: agy-imagegen / ${Provider})"
    fi
  else
    write_key_file "$Provider" "$plain"
    where="$(key_file "$Provider") (file mode 0600, readable only by this user"
    if is_darwin; then
      where="${where}; the Keychain tool was not available)"
    else
      where="${where}; install libsecret (secret-tool) and a keyring for encrypted storage)"
    fi
  fi
  plain=""
  if [ "$encrypted" -eq 1 ]; then
    printf 'Signed in to %s. Key saved encrypted for this user account (%s).\n' "$Provider" "$where"
  else
    printf 'Signed in to %s. Key saved for this user account at %s.\n' "$Provider" "$where"
  fi
  printf 'Use it with: -Backend %s   (sign out any time with -Logout -Provider %s)\n' "$Provider" "$Provider"
  exit 0
fi

# --- mode: check ---------------------------------------------------------------------

if [ "$Check" -eq 1 ]; then
  a=$(find_agy || true)
  key_line() {
    local p="$1" model="$2" src
    if get_api_key "$p" >/dev/null 2>&1; then
      src=$(get_key_source "$p")
      printf 'available (%s, model %s)' "$src" "$model"
    else
      printf 'not signed in (run -Login -Provider %s, or set the API key env var)' "$p"
    fi
  }
  if [ -n "$a" ]; then agy_status="available (${a})"; else agy_status="not found"; fi
  if [ -n "${GEMINI_IMAGE_MODEL:-}" ]; then gmodel="$GEMINI_IMAGE_MODEL"; else gmodel="gemini-2.5-flash-image"; fi
  if [ -n "${OPENAI_IMAGE_MODEL:-}" ]; then omodel="$OPENAI_IMAGE_MODEL"; else omodel="gpt-image-2"; fi
  if [ -n "${POLLINATIONS_MODEL:-}" ]; then pmodel="$POLLINATIONS_MODEL"; else pmodel="flux"; fi
  if [ -n "${IMAGEGEN_BACKEND:-}" ]; then def="$IMAGEGEN_BACKEND"; else def="agy"; fi
  printf 'agy:          %s\n' "$agy_status"
  printf 'gemini:       %s\n' "$(key_line gemini "$gmodel")"
  printf 'openai:       %s\n' "$(key_line openai "$omodel")"
  printf 'pollinations: free, no key (model %s); used by auto only if listed in IMAGEGEN_BACKENDS\n' "$pmodel"
  if [ -n "${IMAGEGEN_LOCAL_URL:-}" ]; then
    printf 'local:        available (%s)\n' "$IMAGEGEN_LOCAL_URL"
  else
    printf 'local:        not configured (set IMAGEGEN_LOCAL_URL)\n'
  fi
  printf 'default backend: %s\n' "$def"
  load_enabled
  joined=""
  if [ "${#enabled[@]}" -gt 0 ]; then
    local_e=""
    for local_e in "${enabled[@]}"; do
      if [ -z "$joined" ]; then joined="$local_e"; else joined="${joined}, ${local_e}"; fi
    done
  fi
  printf 'enabled for auto: %s\n' "$joined"
  exit 0
fi

# --- what to generate ----------------------------------------------------------------

jobs=()
if [ -n "$BatchFile" ]; then
  if [ ! -f "$BatchFile" ]; then die "Batch file not found: $BatchFile"; fi
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(trim "$line")
    case "$line" in
      ""|\#*) continue ;;
    esac
    jobs+=("$line")
  done < "$BatchFile"
  if [ "${#jobs[@]}" -eq 0 ]; then die "Batch file has no descriptions."; fi
  if [ "${#jobs[@]}" -gt 20 ]; then die "Batch file has ${#jobs[@]} lines; the maximum is 20."; fi
elif [ -n "$Description" ]; then
  i=0
  while [ "$i" -lt "$Count" ]; do
    jobs+=("$Description")
    i=$((i + 1))
  done
elif [ -z "$FromFile" ]; then
  die "Provide -Description (or -BatchFile, -FromFile, or -Check)."
fi

if [ -n "$Reference" ]; then
  old_ifs=$IFS
  IFS='|'
  set -f
  # shellcheck disable=SC2086
  for r in $Reference; do
    r=$(trim "$r")
    [ -n "$r" ] || continue
    if [ ! -f "$r" ]; then
      set +f
      IFS=$old_ifs
      die "Reference image not found: $r"
    fi
    refs+=("$(abspath "$r")")
  done
  set +f
  IFS=$old_ifs
fi
ref_count=${#refs[@]}

if [ -z "$Backend" ]; then
  if [ -n "${IMAGEGEN_BACKEND:-}" ]; then
    Backend=$(printf '%s' "$IMAGEGEN_BACKEND" | tr '[:upper:]' '[:lower:]')
  else
    Backend="agy"
  fi
else
  Backend=$(printf '%s' "$Backend" | tr '[:upper:]' '[:lower:]')
fi
case "$Backend" in
  agy|gemini|openai|pollinations|local|auto) ;;
  *) die "Unknown backend '${Backend}'. Use agy, gemini, openai, pollinations, local or auto." ;;
esac

if [ -n "$FromFile" ]; then
  if [ ! -f "$FromFile" ]; then die "File not found: $FromFile"; fi
  label="$Description"
  if [ -z "$label" ]; then
    base=$(basename -- "$FromFile")
    label=${base%.*}
  fi
  dest=$(resolve_out "$label" 1 1)
  if ! save_image "$(abspath "$FromFile")" "$dest"; then
    die "$(cat "${work_dir}/last-error.txt" 2>/dev/null || echo "Could not save the image.")"
  fi
  printf '%s\n' "$dest"
  exit 0
fi

# --- run -----------------------------------------------------------------------------

total=${#jobs[@]}
failed=0
i=0
while [ "$i" -lt "$total" ]; do
  desc="${jobs[$i]}"
  rm -f "${work_dir}/last-error.txt"
  chosen="$Backend"
  if [ "$Backend" = "auto" ]; then
    if ! chosen=$(select_backend "$desc"); then
      failed=$((failed + 1))
      msg=$(cat "${work_dir}/last-error.txt" 2>/dev/null || echo "could not choose a backend")
      say "[$((i + 1))/${total}] FAILED: ${msg}"
      i=$((i + 1))
      continue
    fi
  fi
  say "[$((i + 1))/${total}] backend: ${chosen}"
  image=""
  if image=$(new_one_image "$desc" "$chosen"); then
    dest=$(resolve_out "$desc" $((i + 1)) "$total")
    if save_image "$image" "$dest"; then
      printf '%s\n' "$dest"
    else
      failed=$((failed + 1))
      msg=$(cat "${work_dir}/last-error.txt" 2>/dev/null || echo "could not save the image")
      say "[$((i + 1))/${total}] FAILED: ${msg}"
    fi
  else
    failed=$((failed + 1))
    msg=$(cat "${work_dir}/last-error.txt" 2>/dev/null || echo "image generation failed")
    say "[$((i + 1))/${total}] FAILED: ${msg}"
  fi
  i=$((i + 1))
done

if [ "$failed" -gt 0 ]; then exit 1; fi
exit 0
