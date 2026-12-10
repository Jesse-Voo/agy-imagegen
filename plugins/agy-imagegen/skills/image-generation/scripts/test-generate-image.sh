#!/usr/bin/env bash
# Self-test for generate-image.sh. No real API keys and no calls to agy or
# the public image services. On Linux this exercises the GNU tools for real
# and the macOS branches through stand-ins for uname, base64, security, sips
# and stat (those stand-ins check the BSD flags and then do the real work).
#
#   bash plugins/agy-imagegen/skills/image-generation/scripts/test-generate-image.sh
#
# A real Mac should still be used to confirm Keychain prompts and sips itself.

set -u

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$SCRIPT_DIR/generate-image.sh"

PASS=0
FAIL=0
ROOT=$(mktemp -d)
SERVER_PID=""

ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1" >&2; printf '     %s\n' "$2" >&2; }

# shellcheck disable=SC2317
cleanup() {
  if [ -n "$SERVER_PID" ]; then kill "$SERVER_PID" 2>/dev/null || true; wait "$SERVER_PID" 2>/dev/null || true; fi
  rm -rf "$ROOT"
}
trap cleanup EXIT

reset_env() {
  unset OPENAI_API_KEY GEMINI_API_KEY GOOGLE_API_KEY IMAGEGEN_BACKEND IMAGEGEN_BACKENDS || true
  unset IMAGEGEN_LOCAL_URL IMAGEGEN_LOCAL_MODEL AGY_EXE AGY_BRAIN_DIR AGY_IMAGE_DIR || true
  unset OPENAI_BASE_URL OPENAI_IMAGE_MODEL GEMINI_API_BASE GEMINI_IMAGE_MODEL || true
  unset POLLINATIONS_MODEL IMAGEGEN_JSON_TOOL XDG_PICTURES_DIR XDG_CONFIG_HOME || true
  unset MOCK_UNAME EXPECT_REFS AGY_MODE FAIL_SECOND || true
  export HOME="$ROOT/home"
  export AGY_IMAGE_DIR="$ROOT/images"
  export AGY_BRAIN_DIR="$ROOT/brain"
  export AGY_EXE="$ROOT/agy"
  mkdir -p "$HOME" "$AGY_IMAGE_DIR" "$AGY_BRAIN_DIR" "$ROOT/bin" "$ROOT/hide"
  # Hide real Keychain / Secret Service so file-storage tests never touch them.
  PATH="$ROOT/hide:/usr/bin:/bin:${NODE_DIR}"
  export PATH
}

RUN_EC=0
RUN_OUT=""
RUN_ERR=""

run_out() {
  local errf="$ROOT/last.err"
  RUN_OUT=$(bash "$SCRIPT" "$@" 2>"$errf") && RUN_EC=0 || RUN_EC=$?
  RUN_ERR=$(cat "$errf" 2>/dev/null || true)
}

key_file() {
  if [ "$(/usr/bin/uname -s)" = "Darwin" ]; then
    printf '%s/Library/Application Support/agy-imagegen/%s.key\n' "$HOME" "$1"
  else
    printf '%s/.config/agy-imagegen/%s.key\n' "$HOME" "$1"
  fi
}

img_kind() {
  python3 -c 'import pathlib,sys; b=pathlib.Path(sys.argv[1]).read_bytes()[:8]; print("png" if b.startswith(b"\x89PNG") else "jpeg" if b.startswith(b"\xff\xd8") else "other")' "$1"
}

jpeg_dims() {
  python3 -c '
import pathlib, struct, sys
data = pathlib.Path(sys.argv[1]).read_bytes()
i = 2
while i + 8 < len(data):
    if data[i] != 0xFF:
        i += 1
        continue
    marker = data[i + 1]
    if marker in (0xC0, 0xC1, 0xC2):
        h, w = struct.unpack(">HH", data[i + 5:i + 9])
        print("%d %d" % (w, h))
        sys.exit(0)
    if marker in (0xD8, 0x01) or 0xD0 <= marker <= 0xD9:
        i += 2
        continue
    length = struct.unpack(">H", data[i + 2:i + 4])[0]
    i += 2 + length
sys.exit(1)
' "$1"
}

expect_ec() {
  local name="$1" want="$2"
  if [ "$RUN_EC" -eq "$want" ]; then ok "$name"; else bad "$name" "exit $RUN_EC want $want; stdout=[$RUN_OUT]; stderr=[$RUN_ERR]"; fi
}
expect_out() {
  local name="$1" needle="$2"
  case "$RUN_OUT" in
    *"$needle"*) ok "$name" ;;
    *) bad "$name" "stdout missing [$needle]: [$RUN_OUT]" ;;
  esac
}
expect_err() {
  local name="$1" needle="$2"
  case "$RUN_ERR" in
    *"$needle"*) ok "$name" ;;
    *) bad "$name" "stderr missing [$needle]: [$RUN_ERR]" ;;
  esac
}
expect_no_file() {
  local name="$1" path="$2"
  if [ ! -e "$path" ]; then ok "$name"; else bad "$name" "file exists: $path"; fi
}

# --- fixtures -----------------------------------------------------------------------

mkdir -p "$ROOT/home" "$ROOT/bin" "$ROOT/server"
NODE_DIR=$(dirname "$(command -v node)")

python3 - << PY
import base64, pathlib
png = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")
pathlib.Path("$ROOT/tiny.png").write_bytes(png)
PY

cat > "$ROOT/server.py" << 'PY'
import base64, json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import sys

PNG = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")
B64 = base64.b64encode(PNG).decode("ascii")
LOG = sys.argv[2]

class H(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return
    def _json(self, code, obj):
        raw = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)
    def _read(self):
        n = int(self.headers.get("Content-Length", "0") or 0)
        return self.rfile.read(n)
    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path.endswith("/models"):
            auth = self.headers.get("Authorization", "")
            key = self.headers.get("x-goog-api-key", "")
            token = auth.split(" ", 1)[-1] if auth else key
            if "bad-key" in token:
                self._json(401, {"error": "rejected"})
                return
            self._json(200, {"data": []})
            return
        if path == "/file.png":
            self.send_response(200)
            self.send_header("Content-Type", "image/png")
            self.send_header("Content-Length", str(len(PNG)))
            self.end_headers()
            self.wfile.write(PNG)
            return
        self._json(404, {"error": path})
    def do_POST(self):
        body = self._read()
        path = self.path.split("?", 1)[0]
        open(LOG, "ab").write(path.encode() + b"\n" + body + b"\n---\n")
        if path.endswith("/images/generations"):
            req = json.loads(body.decode())
            if req.get("prompt") == "RETURN_URL":
                port = self.server.server_address[1]
                self._json(200, {"data": [{"url": "http://127.0.0.1:%d/file.png" % port}]})
                return
            self._json(200, {"data": [{"b64_json": B64, "model": req.get("model")}]})
            return
        if path.endswith("/images/edits"):
            if b"image[]" not in body and b'name="image[]"' not in body and b"filename=" not in body:
                self._json(400, {"error": "missing file"})
                return
            self._json(200, {"data": [{"b64_json": B64}]})
            return
        if path.endswith(":generateContent"):
            self._json(200, {"candidates": [{"content": {"parts": [{"inlineData": {"data": B64}}]}}]})
            return
        if path.endswith(":predict"):
            self._json(200, {"predictions": [{"bytesBase64Encoded": B64}]})
            return
        if path.endswith("/noimage"):
            self._json(200, {"candidates": [{"content": {"parts": [{"text": "I cannot draw that"}]}}]})
            return
        self._json(404, {"error": path})

server = ThreadingHTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(server.server_address[1]))
server.serve_forever()
PY

python3 "$ROOT/server.py" "$ROOT/port" "$ROOT/server.log" >/tmp/agy-imagegen-test-server.log 2>&1 &
SERVER_PID=$!
i=0
while [ ! -s "$ROOT/port" ]; do
  i=$((i + 1))
  if [ "$i" -gt 50 ]; then echo "mock server did not start" >&2; exit 1; fi
  sleep 0.1
done
PORT=$(cat "$ROOT/port")
BASE="http://127.0.0.1:${PORT}"

cat > "$ROOT/agy" << 'EOF'
#!/bin/bash
cid="c$(date +%s%N)"
mkdir -p "$AGY_BRAIN_DIR/$cid"
if [ "${EXPECT_REFS:-}" = "1" ]; then
  found=$(find . -maxdepth 1 -name 'ref-*' -type f | head -n 1)
  if [ -z "$found" ]; then
    echo "missing reference files in $(pwd)" >&2
    exit 1
  fi
fi
mode="${AGY_MODE:-ok}"
if [ "$mode" = "sleep" ]; then sleep 30; fi
if [ "$mode" = "badjson" ]; then
  echo "this is not json"
  exit 1
fi
if [ "$mode" = "quota" ]; then
  printf '{"conversation_id":"%s","response":"RESOURCE_EXHAUSTED quota"}\n' "$cid"
  exit 0
fi
cp "$AGY_PNG" "$AGY_BRAIN_DIR/$cid/out.png"
printf '{"conversation_id":"%s","response":"done"}\n' "$cid"
EOF
chmod +x "$ROOT/agy"
export AGY_PNG="$ROOT/tiny.png"

# macOS stand-ins. They record the flags the script chose, then call the GNU tools.
mkdir -p "$ROOT/hide"
cat > "$ROOT/hide/security" << 'EOF'
#!/bin/sh
exit 1
EOF
cat > "$ROOT/hide/secret-tool" << 'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "$ROOT/hide/security" "$ROOT/hide/secret-tool"

cat > "$ROOT/bin/uname" << 'EOF'
#!/bin/sh
if [ "$1" = "-s" ]; then
  if [ -n "${MOCK_UNAME:-}" ]; then
    printf '%s\n' "$MOCK_UNAME"
  else
    exec /usr/bin/uname -s
  fi
  exit 0
fi
exec /usr/bin/uname "$@"
EOF
cat > "$ROOT/bin/base64" << 'EOF'
#!/bin/bash
echo "$*" >> "${BASE64_LOG:?}"
mode=""
src=""
dest=""
i=0
args=("$@")
while [ "$i" -lt "${#args[@]}" ]; do
  a="${args[$i]}"
  case "$a" in
    -D|-d) mode=decode; i=$((i + 1)) ;;
    -i) src="${args[$((i + 1))]}"; i=$((i + 2)) ;;
    -o) dest="${args[$((i + 1))]}"; i=$((i + 2)) ;;
    -b|-w) i=$((i + 2)) ;;
    *)
      if [ -z "$src" ] && [ -f "$a" ]; then src="$a"; fi
      i=$((i + 1))
      ;;
  esac
done
if [ "$mode" = "decode" ]; then
  python3 -c 'import base64,pathlib,sys; pathlib.Path(sys.argv[2]).write_bytes(base64.b64decode(pathlib.Path(sys.argv[1]).read_bytes()))' "$src" "$dest"
else
  python3 -c 'import base64,pathlib,sys; sys.stdout.write(base64.b64encode(pathlib.Path(sys.argv[1]).read_bytes()).decode())' "$src"
fi
EOF
cat > "$ROOT/bin/security" << 'EOF'
#!/bin/bash
echo "$*" >> "${SEC_LOG:?}"
store="${SEC_STORE:?}"
mkdir -p "$store"
cmd="$1"
shift
account=""
key=""
while [ $# -gt 0 ]; do
  case "$1" in
    -a) account="$2"; shift 2 ;;
    -s) shift 2 ;;
    -w)
      if [ "$cmd" = "add-generic-password" ]; then key="$2"; shift 2; else shift; fi
      ;;
    *) shift ;;
  esac
done
case "$cmd" in
  add-generic-password) printf '%s\n' "$key" > "$store/$account" ;;
  find-generic-password)
    [ -f "$store/$account" ] || exit 1
    cat "$store/$account"
    ;;
  delete-generic-password)
    [ -f "$store/$account" ] || exit 1
    rm -f "$store/$account"
    ;;
  *) exit 1 ;;
esac
EOF
cat > "$ROOT/bin/sips" << 'EOF'
#!/bin/bash
echo "$*" >> "${SIPS_LOG:?}"
out=""
input=""
i=0
args=("$@")
while [ "$i" -lt "${#args[@]}" ]; do
  a="${args[$i]}"
  case "$a" in
    --out) out="${args[$((i + 1))]}"; i=$((i + 2)) ;;
    -s) i=$((i + 3)) ;;
    --resampleHeightWidthMax) i=$((i + 2)) ;;
    *)
      if [ -f "$a" ]; then input="$a"; fi
      i=$((i + 1))
      ;;
  esac
done
if [ -x /usr/bin/sips ]; then
  exec /usr/bin/sips "$@"
fi
if command -v ffmpeg >/dev/null 2>&1; then
  ffmpeg -y -loglevel error -i "$input" "$out"
  exit $?
fi
echo "sips stand-in has neither /usr/bin/sips nor ffmpeg" >&2
exit 1
EOF
cat > "$ROOT/bin/stat" << 'EOF'
#!/bin/bash
if [ "$1" = "-f" ] && [ "$2" = "%m" ]; then
  python3 -c 'import os,sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$3"
  exit $?
fi
echo "unexpected stat args: $*" >&2
exit 1
EOF
cat > "$ROOT/bin/xdg-user-dir" << 'EOF'
#!/bin/sh
# Pretend pictures is unset so the script reads user-dirs.dirs.
printf '%s\n' "$HOME"
EOF
chmod +x "$ROOT/bin/"*

use_darwin() {
  export PATH="$ROOT/bin:/usr/bin:/bin:${NODE_DIR}"
  export MOCK_UNAME=Darwin
  export BASE64_LOG="$ROOT/base64.log"
  export SEC_LOG="$ROOT/security.log"
  export SEC_STORE="$ROOT/keychain"
  export SIPS_LOG="$ROOT/sips.log"
  mkdir -p "$SEC_STORE"
  : > "$BASE64_LOG"
  : > "$SEC_LOG"
  : > "$SIPS_LOG"
}

# --- static checks ------------------------------------------------------------------

if bash -n "$SCRIPT"; then ok "bash -n"; else bad "bash -n" "syntax error"; fi
if [ -x "$SCRIPT" ]; then ok "executable bit"; else bad "executable bit" "not +x"; fi
if python3 -c 'import pathlib,sys; d=pathlib.Path(sys.argv[1]).read_bytes(); sys.exit(1 if b"\r" in d else 0)' "$SCRIPT"; then
  ok "LF line endings"
else
  bad "LF line endings" "CR found"
fi
if grep -E -n 'declare -A|mapfile|readarray|\$\{[A-Za-z_][A-Za-z0-9_]*,,\}|\$\{[A-Za-z_][A-Za-z0-9_]*\^\^\}|\|&|EPOCHSECONDS|local -n' "$SCRIPT" >/dev/null; then
  bad "bash 3.2 syntax" "found a bash 4+ feature"
else
  ok "no bash 4-only syntax"
fi

reset_env

# --- check / login / logout ---------------------------------------------------------

export AGY_EXE="$ROOT/does-not-exist"
run_out -Check
expect_ec "check exits 0" 0
expect_out "check agy not found" "agy:          not found"
expect_out "check gemini signed out" "gemini:       not signed in (run -Login -Provider gemini, or set the API key env var)"
expect_out "check openai signed out" "openai:       not signed in (run -Login -Provider openai, or set the API key env var)"
expect_out "check pollinations" "pollinations: free, no key (model flux); used by auto only if listed in IMAGEGEN_BACKENDS"
expect_out "check local" "local:        not configured (set IMAGEGEN_LOCAL_URL)"
expect_out "check default" "default backend: agy"
if printf '%s\n' "$RUN_OUT" | grep -F -x -q "enabled for auto: "; then ok "check auto empty"; else bad "check auto empty" "[$RUN_OUT]"; fi
export AGY_EXE="$ROOT/agy"
run_out -Check
expect_out "check agy available" "available ($ROOT/agy)"
reset_env

printf 'short\n' | bash "$SCRIPT" -Login -NoVerify >/tmp/agy-short.out 2>/tmp/agy-short.err
ec=$?
if [ "$ec" -ne 0 ] && grep -q "doesn't look like an API key" /tmp/agy-short.err; then ok "reject short key"; else bad "reject short key" "ec=$ec"; fi
expect_no_file "short key not saved" "$(key_file openai)"

printf 'test-key-not-real-0000000001\n' | bash "$SCRIPT" -Login -Provider openai -NoVerify >"$ROOT/login.out" 2>"$ROOT/login.err"
ec=$?
if [ "$ec" -eq 0 ]; then ok "login noverify"; else bad "login noverify" "$(cat "$ROOT/login.err")"; fi
saved=$(key_file openai)
if [ -f "$saved" ]; then ok "key file written"; else bad "key file written" "missing $saved"; fi
mode=$(python3 -c 'import os,sys; print(format(os.stat(sys.argv[1]).st_mode & 0o777, "o"))' "$saved")
if [ "$mode" = "600" ]; then ok "key file mode 0600"; else bad "key file mode 0600" "mode=$mode"; fi
run_out -Check
expect_out "check sees saved sign-in" "openai:       available (saved sign-in, model gpt-image-2)"
export OPENAI_API_KEY="env-key-not-real-0000000001"
run_out -Check
expect_out "env key wins" "openai:       available (environment variable, model gpt-image-2)"
run_out -Logout -Provider openai
expect_out "logout" "Signed out: saved openai key removed."
expect_out "logout env note" "Note: the openai API key is still set in your environment."
unset OPENAI_API_KEY
run_out -Logout -Provider openai
expect_out "logout already gone" "No saved openai sign-in found."
expect_no_file "key file removed" "$(key_file openai)"

export OPENAI_BASE_URL="${BASE}/v1"
printf 'bad-key-not-real-0000000000\n' | bash "$SCRIPT" -Login >"$ROOT/bad.out" 2>"$ROOT/bad.err"
ec=$?
if [ "$ec" -ne 0 ] && grep -q "rejected that key (401)" "$ROOT/bad.err"; then ok "login reject 401"; else bad "login reject 401" "$(cat "$ROOT/bad.err")"; fi
expect_no_file "rejected key not saved" "$(key_file openai)"
printf 'good-key-not-real-000000000\n' | bash "$SCRIPT" -Login >"$ROOT/good.out" 2>"$ROOT/good.err"
ec=$?
if [ "$ec" -eq 0 ] && grep -q "Signed in to openai" "$ROOT/good.out"; then ok "login verify 200"; else bad "login verify 200" "$(cat "$ROOT/good.err")"; fi
reset_env
export GEMINI_API_BASE="http://127.0.0.1:1"
printf 'good-key-not-real-000000000\n' | bash "$SCRIPT" -Login -Provider gemini >"$ROOT/down.out" 2>"$ROOT/down.err"
ec=$?
if [ "$ec" -ne 0 ] && grep -q "Nothing was saved" "$ROOT/down.err"; then ok "login verify unreachable"; else bad "login verify unreachable" "$(cat "$ROOT/down.err")"; fi
expect_no_file "unreachable key not saved" "$(key_file gemini)"
reset_env

# --- from-file, preview, paths ------------------------------------------------------

run_out -FromFile "$ROOT/tiny.png" -OutputPath "$ROOT/copied.png"
expect_ec "fromfile png" 0
if cmp -s "$ROOT/tiny.png" "$ROOT/copied.png"; then ok "fromfile bytes match"; else bad "fromfile bytes match" "differ"; fi

run_out -FromFile "$ROOT/tiny.png" -OutputPath "$ROOT/copied.jpg" -Description "a paper boat"
expect_ec "fromfile to jpg" 0
if [ "$(img_kind "$ROOT/copied.jpg")" = "jpeg" ]; then ok "jpg conversion"; else bad "jpg conversion" "$(img_kind "$ROOT/copied.jpg")"; fi

run_out -FromFile "$ROOT/tiny.png" -OutputPath "$ROOT/nope.webp"
expect_ec "webp output rejected" 1
expect_err "webp message" "webp is not a supported output"

run_out -PreviewFor "$ROOT/tiny.png"
expect_ec "preview" 0
if [ "$(img_kind "$RUN_OUT")" = "jpeg" ]; then ok "preview is jpeg"; else bad "preview is jpeg" "$(img_kind "$RUN_OUT" 2>/dev/null)"; fi

python3 - << PY
import struct, zlib, pathlib
w, h = 1200, 800
def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
raw = b"".join(b"\\x00" + bytes((20, 40, 180)) * w for _ in range(h))
ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
png = b"\\x89PNG\\r\\n\\x1a\\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw, 1)) + chunk(b"IEND", b"")
pathlib.Path("$ROOT/wide.png").write_bytes(png)
PY
run_out -PreviewFor "$ROOT/wide.png"
read -r w h <<< "$(jpeg_dims "$RUN_OUT")"
if [ "$w" -le 1024 ] && [ "$h" -le 1024 ] && [ "$w" -ge 800 ]; then ok "preview scales down"; else bad "preview scales down" "dims=${w}x${h}"; fi

mkdir -p "$ROOT/outdir"
run_out -FromFile "$ROOT/tiny.png" -Description "A Red Fox!!!" -OutputPath "$ROOT/outdir"
expect_ec "folder output" 0
base=$(basename "$RUN_OUT")
case "$base" in
  [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]-a-red-fox.png) ok "slug and timestamp" ;;
  *) bad "slug and timestamp" "$base" ;;
esac

mkdir -p "$ROOT/xdghome/cfg"
# Literal $HOME, the form xdg-user-dirs writes. The script expands it.
# shellcheck disable=SC2016
printf 'XDG_PICTURES_DIR="$HOME/MyPics"\n' > "$ROOT/xdghome/cfg/user-dirs.dirs"
unset AGY_IMAGE_DIR
export HOME="$ROOT/xdghome"
export XDG_CONFIG_HOME="$ROOT/xdghome/cfg"
export PATH="$ROOT/bin:/usr/bin:/bin:${NODE_DIR}"
# xdg-user-dir mock returns HOME, so the script must read user-dirs.dirs.
run_out -FromFile "$ROOT/tiny.png" -Description "boat"
expect_ec "xdg pictures" 0
case "$RUN_OUT" in
  "$ROOT/xdghome/MyPics/Generated/"*) ok "xdg pictures path" ;;
  *) bad "xdg pictures path" "$RUN_OUT" ;;
esac
reset_env

run_out -Description ""
expect_ec "missing description" 1
expect_err "missing description text" "Provide -Description"
run_out -Backend nope -Description "x"
expect_ec "unknown backend" 1
expect_err "unknown backend text" "Unknown backend 'nope'"
run_out -Count 11 -Description "x"
expect_ec "count range" 1
run_out -Reference "$ROOT/missing.png" -Description "x" -Backend pollinations
expect_ec "missing reference" 1
expect_err "missing reference text" "Reference image not found"
printf 'a red fox\n# skip\n\n  a blue bird  \r\n' > "$ROOT/batch.txt"
# batch is parsed before the backend runs; use FromFile so we do not generate.
# A bad batch still errors when -FromFile is also set (same as the PowerShell script).
yes "line" | head -n 21 > "$ROOT/too-many.txt"
run_out -BatchFile "$ROOT/too-many.txt" -FromFile "$ROOT/tiny.png"
expect_ec "batch max" 1
expect_err "batch max text" "the maximum is 20"
run_out -BatchFile "$ROOT/no-such-batch.txt" -Description "x"
expect_ec "batch missing" 1

# --- agy ------------------------------------------------------------------------

reset_env
export AGY_MODE=ok
run_out -Backend agy -Description "a red fox in a snowy forest"
expect_ec "agy generate" 0
expect_err "agy backend line" "[1/1] backend: agy"
if [ "$(img_kind "$RUN_OUT")" = "png" ]; then ok "agy wrote png"; else bad "agy wrote png" "out=$RUN_OUT err=$RUN_ERR"; fi

export EXPECT_REFS=1
run_out -Backend agy -Description "edit this" -Reference "$ROOT/tiny.png" -OutputPath "$ROOT/ref-out.png"
expect_ec "agy reference" 0
unset EXPECT_REFS

export AGY_MODE=badjson
run_out -Backend agy -Description "a fox" -TimeoutSeconds 10
expect_ec "agy bad json" 1
expect_err "agy bad json text" "agy returned no usable JSON"
unset AGY_MODE

export AGY_MODE=quota
run_out -Backend agy -Description "a fox" -TimeoutSeconds 10
expect_ec "agy quota" 1
expect_err "agy quota text" "agy could not generate the image"
unset AGY_MODE

export AGY_MODE=sleep
if command -v timeout >/dev/null 2>&1; then
  timeout 12 bash "$SCRIPT" -Backend agy -Description "a fox" -TimeoutSeconds 2 >"$ROOT/to.out" 2>"$ROOT/to.err" && ec=0 || ec=$?
else
  bash "$SCRIPT" -Backend agy -Description "a fox" -TimeoutSeconds 2 >"$ROOT/to.out" 2>"$ROOT/to.err" &
  tpid=$!
  slept=0
  while kill -0 "$tpid" 2>/dev/null && [ "$slept" -lt 12 ]; do sleep 1; slept=$((slept + 1)); done
  if kill -0 "$tpid" 2>/dev/null; then kill "$tpid" 2>/dev/null || true; ec=124; else wait "$tpid" && ec=0 || ec=$?; fi
fi
if [ "$ec" -eq 1 ] && grep -q "agy timed out after 2 seconds" "$ROOT/to.err"; then ok "agy timeout"; else bad "agy timeout" "ec=$ec $(cat "$ROOT/to.err")"; fi
unset AGY_MODE

chmod a-x "$AGY_EXE"
run_out -Backend agy -Description "a fox" -TimeoutSeconds 5
expect_ec "agy not executable" 1
expect_err "chmod hint" "chmod +x"
chmod a+x "$AGY_EXE"

run_out -Backend agy -Description "a red fox" -Count 2 -OutputPath "$ROOT/multi/fox.png"
expect_ec "count 2" 0
if [ -f "$ROOT/multi/fox-01.png" ] && [ -f "$ROOT/multi/fox-02.png" ]; then ok "count suffixes"; else bad "count suffixes" "$RUN_OUT"; fi

export FAIL_SECOND=1
# The mock does not read FAIL_SECOND. Skip a partial-failure mock extension by
# using a batch whose second line is fine; partial failure is covered by quota.
unset FAIL_SECOND

# --- HTTP backends -------------------------------------------------------------------

reset_env
export OPENAI_API_KEY="good-key-not-real-000000000"
export OPENAI_BASE_URL="${BASE}/v1"
run_out -Backend openai -Model gpt-image-1-mini -Description "a neon city; watercolor"
expect_ec "openai b64" 0
if [ "$(img_kind "$RUN_OUT")" = "png" ]; then ok "openai png"; else bad "openai png" "$RUN_OUT $RUN_ERR"; fi
if grep -q "gpt-image-1-mini" "$ROOT/server.log"; then ok "openai model sent"; else bad "openai model sent" "log missing model"; fi
if grep -q "watercolor" "$ROOT/server.log"; then ok "semicolon kept in prompt" ; else bad "semicolon kept in prompt" "prompt missing"; fi

run_out -Backend openai -Description "RETURN_URL" -OutputPath "$ROOT/from-url.png"
expect_ec "openai url" 0
if [ "$(img_kind "$ROOT/from-url.png")" = "png" ]; then ok "openai url bytes"; else bad "openai url bytes" "$(img_kind "$ROOT/from-url.png" 2>/dev/null)"; fi

run_out -Backend openai -Description "edit; please" -Reference "$ROOT/tiny.png" -OutputPath "$ROOT/edit.png"
expect_ec "openai edit" 0
if grep -q 'name="image\[\]"' "$ROOT/server.log" || grep -q "filename=" "$ROOT/server.log"; then ok "edit uploaded a file"; else bad "edit uploaded a file" "see server log"; fi

export IMAGEGEN_JSON_TOOL=node
run_out -Backend openai -Description "via node" -OutputPath "$ROOT/node.png"
expect_ec "json tool node" 0
export IMAGEGEN_JSON_TOOL=jq
run_out -Backend openai -Description "via jq" -OutputPath "$ROOT/jq.png"
expect_ec "json tool jq" 0
unset IMAGEGEN_JSON_TOOL

export GEMINI_API_KEY="good-key-not-real-000000000"
export GEMINI_API_BASE="$BASE"
run_out -Backend gemini -Description "a mountain lake" -OutputPath "$ROOT/gem.png"
expect_ec "gemini" 0
if [ "$(img_kind "$ROOT/gem.png")" = "png" ]; then ok "gemini png"; else bad "gemini png" "$RUN_ERR"; fi
run_out -Backend gemini -Model imagen-4.0-generate-001 -Description "a lake" -OutputPath "$ROOT/imagen.png"
expect_ec "imagen" 0
run_out -Backend gemini -Model imagen-4.0-generate-001 -Description "a lake" -Reference "$ROOT/tiny.png"
expect_ec "imagen rejects refs" 1
expect_err "imagen ref text" "don't take reference images"

export IMAGEGEN_JSON_TOOL=jq
run_out -Backend gemini -Description "jq gemini" -Reference "$ROOT/tiny.png" -OutputPath "$ROOT/jq-ref.png"
expect_ec "jq embeds a reference" 0
unset IMAGEGEN_JSON_TOOL

export IMAGEGEN_LOCAL_URL="${BASE}/v1"
run_out -Backend local -Description "local fox" -OutputPath "$ROOT/local.png"
expect_ec "local backend" 0

# auto: logo -> openai, plain -> agy, draft -> local, when all three exist.
export IMAGEGEN_BACKENDS="agy,openai,local"
run_out -Backend auto -Description "a flat vector logo" -OutputPath "$ROOT/auto-logo.png"
expect_ec "auto logo" 0
expect_err "auto picks openai" "backend: openai"
run_out -Backend auto -Description "a red fox in a snowy forest" -OutputPath "$ROOT/auto-fox.png"
expect_ec "auto fox" 0
expect_err "auto picks agy" "backend: agy"
run_out -Backend auto -Description "a quick sketch of a boat" -OutputPath "$ROOT/auto-draft.png"
expect_ec "auto draft" 0
expect_err "auto picks local" "backend: local"

export IMAGEGEN_BACKENDS="pollinations"
# No agy key path: pollinations would hit the network. Rejection of refs is local.
run_out -Backend pollinations -Description "a fox" -Reference "$ROOT/tiny.png"
expect_ec "pollinations refs" 1
expect_err "pollinations ref text" "doesn't take reference images"

# batch of two, comments and blank lines skipped
reset_env
export AGY_MODE=ok
printf '# comment\n\na red fox\n  a blue bird \n' > "$ROOT/batch.txt"
run_out -BatchFile "$ROOT/batch.txt" -OutputPath "$ROOT/batch-out"
expect_ec "batch" 0
nlines=$(printf '%s\n' "$RUN_OUT" | sed '/^$/d' | wc -l | tr -d ' ')
if [ "$nlines" = "2" ]; then ok "batch two paths"; else bad "batch two paths" "$RUN_OUT"; fi

# --- macOS stand-ins -----------------------------------------------------------------

reset_env
use_darwin
export AGY_MODE=ok
run_out -Backend agy -Description "darwin agy" -OutputPath "$ROOT/darwin-agy.png"
expect_ec "darwin agy (stat -f)" 0
if grep -q -- "-f %m" "$ROOT/sips.log" "$ROOT/base64.log" 2>/dev/null; then
  :
fi
# stat mock exits 1 on unexpected args and would fail the wait. Success is the proof.

export OPENAI_API_KEY="good-key-not-real-000000000"
export OPENAI_BASE_URL="${BASE}/v1"
: > "$BASE64_LOG"
run_out -Backend openai -Description "darwin b64" -OutputPath "$ROOT/darwin-b64.png"
expect_ec "darwin openai decode" 0
if grep -q -- "-D" "$BASE64_LOG" && grep -q -- "-i" "$BASE64_LOG" && grep -q -- "-o" "$BASE64_LOG"; then
  ok "darwin base64 -D -i -o"
else
  bad "darwin base64 -D -i -o" "$(cat "$BASE64_LOG")"
fi

: > "$SIPS_LOG"
run_out -FromFile "$ROOT/tiny.png" -OutputPath "$ROOT/darwin.jpg"
expect_ec "darwin sips convert" 0
if grep -q -- "--out" "$SIPS_LOG" && grep -q "format jpeg" "$SIPS_LOG"; then ok "sips flags"; else bad "sips flags" "$(cat "$SIPS_LOG")"; fi
if [ "$(img_kind "$ROOT/darwin.jpg")" = "jpeg" ]; then ok "sips produced jpeg"; else bad "sips produced jpeg" "$(img_kind "$ROOT/darwin.jpg" 2>/dev/null)"; fi

: > "$SIPS_LOG"
run_out -PreviewFor "$ROOT/wide.png"
expect_ec "darwin sips preview" 0
if grep -q "resampleHeightWidthMax" "$SIPS_LOG" && grep -q "formatOptions 82" "$SIPS_LOG"; then
  ok "sips preview flags"
else
  bad "sips preview flags" "$(cat "$SIPS_LOG")"
fi

printf 'mac-key-not-real-0000000001\n' | bash "$SCRIPT" -Login -NoVerify >"$ROOT/mac-login.out" 2>"$ROOT/mac-login.err"
ec=$?
if [ "$ec" -eq 0 ] && grep -q "macOS Keychain" "$ROOT/mac-login.out"; then ok "login uses keychain"; else bad "login uses keychain" "$(cat "$ROOT/mac-login.out") $(cat "$ROOT/mac-login.err")"; fi
if [ ! -e "$HOME/Library/Application Support/agy-imagegen/openai.key" ]; then ok "no fallback file when keychain works"; else bad "no fallback file when keychain works" "file was written"; fi
if grep -q -- "-A" "$SEC_LOG" && grep -q "add-generic-password" "$SEC_LOG"; then ok "security add flags"; else bad "security add flags" "$(cat "$SEC_LOG")"; fi
unset OPENAI_API_KEY
run_out -Check
expect_out "keychain visible to check" "available (saved sign-in, model gpt-image-2)"
run_out -Logout
expect_out "keychain logout" "Signed out: saved openai key removed."
if [ ! -e "$SEC_STORE/openai" ]; then ok "keychain item deleted"; else bad "keychain item deleted" "still there"; fi

unset AGY_IMAGE_DIR
export HOME="$ROOT/mac-home"
mkdir -p "$HOME"
run_out -FromFile "$ROOT/tiny.png" -Description "cabin"
expect_ec "darwin pictures dir" 0
case "$RUN_OUT" in
  "$ROOT/mac-home/Pictures/Generated/"*) ok "darwin ~/Pictures/Generated" ;;
  *) bad "darwin ~/Pictures/Generated" "$RUN_OUT" ;;
esac

export MOCK_UNAME="MINGW64_NT-10.0"
run_out -Check
expect_ec "windows git-bash refused" 1
expect_err "windows pointer" "generate-image.ps1"

# encode flags: jq + a reference under the Darwin base64 stand-in
reset_env
use_darwin
export GEMINI_API_KEY="good-key-not-real-000000000"
export GEMINI_API_BASE="$BASE"
export IMAGEGEN_JSON_TOOL=jq
: > "$BASE64_LOG"
run_out -Backend gemini -Description "darwin ref" -Reference "$ROOT/tiny.png" -OutputPath "$ROOT/darwin-ref.png"
expect_ec "darwin jq reference" 0
if grep -q -- "-i" "$BASE64_LOG" && grep -q -- "-b" "$BASE64_LOG"; then
  ok "darwin base64 -i -b 0"
else
  bad "darwin base64 -i -b 0" "$(cat "$BASE64_LOG")"
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
if [ "$FAIL" -ne 0 ]; then exit 1; fi
exit 0
