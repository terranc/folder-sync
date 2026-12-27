#!/usr/bin/env bash
# Local-only regression tests. Run with: bash tests/regression.sh
# 远端用本地目录模拟：rsync 替身把 user@host:/path 映射到 $TEST_TMP/remote/path，
# 实际传输仍由真实的 GNU rsync 完成。
set -u

ROOT="$(CDPATH= cd "$(dirname "$0")/.." && pwd)"
TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/folder-sync-test.XXXXXX")" || exit 1
cleanup_test() {
  trap - EXIT
  local pid ppid
  ps -Ao pid=,ppid=,command= | grep -F "$TEST_TMP" | grep -v 'grep -F' | \
    while read -r pid ppid _; do
      [ "$pid" = "$$" ] && continue
      kill -KILL "$pid" 2>/dev/null || true
    done
  pkill -KILL -f "fswatch.*$TEST_TMP" 2>/dev/null || true
  rm -rf "$TEST_TMP"
}
trap cleanup_test EXIT
mkdir -p "$TEST_TMP/bin" "$TEST_TMP/home" "$TEST_TMP/remote" "$TEST_TMP/state" "$TEST_TMP/local"
: > "$TEST_TMP/known_hosts"

export HOME="$TEST_TMP/home"
export FOLDER_SYNC_CONFIG="$TEST_TMP/config.conf"
export FOLDER_SYNC_STATE="$TEST_TMP/state"
export RSYNC_REMOTE_ROOT="$TEST_TMP/remote"
export RSYNC_CALLS="$TEST_TMP/rsync.calls"
export SSH_CALLS="$TEST_TMP/ssh.calls"
export CHOWN_LOG="$TEST_TMP/chown.calls"
export TEST_TMP
export RSYNC_BIN="$TEST_TMP/bin/rsync"
# 测试中 launchctl / pkill 一律不执行：launchd 服务名按用户全局，临时目录隔离不了，不能碰本机正在跑的服务
export FOLDER_SYNC_NO_LAUNCHD=1
REAL_RSYNC=""
for c in /opt/homebrew/bin/rsync /usr/local/bin/rsync; do [ -x "$c" ] && { REAL_RSYNC="$c"; break; }; done
[ -n "$REAL_RSYNC" ] || { echo "需要 GNU rsync（brew install rsync）"; exit 1; }
export REAL_RSYNC
: > "$RSYNC_CALLS"; : > "$SSH_CALLS"; : > "$CHOWN_LOG"

cat > "$RSYNC_BIN" <<'STUB'
#!/usr/bin/env bash
[ -n "${FS_VERSION_PROBE:-}" ] && exec "$REAL_RSYNC" "$@"
printf '%s\n' "$*" >> "$RSYNC_CALLS"
if [ -n "${RSYNC_STUB_FAIL:-}" ]; then
  printf 'rsync stub failure %s\n' "$RSYNC_STUB_FAIL" >&2
  exit "$RSYNC_STUB_FAIL"
fi
# 模拟某条规则卡住：匹配到参数时一直挂着，直到被杀
if [ -n "${RSYNC_STUB_HANG_FOR:-}" ]; then
  case " $* " in *"$RSYNC_STUB_HANG_FOR"*) printf 'send|hang.bin\n'; exec /bin/sleep 60 ;; esac
fi
# 模拟大文件卡住：参数里没有排除它时，先报出文件名再挂住
if [ -n "${RSYNC_STUB_SLOW_FILE:-}" ]; then
  case " $* " in *"- /$RSYNC_STUB_SLOW_FILE"*) ;; *) printf 'send|%s\n' "$RSYNC_STUB_SLOW_FILE"; exec /bin/sleep 60 ;; esac
fi
args=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    -e) shift 2; continue ;;
    *@*:*) args+=( "$RSYNC_REMOTE_ROOT${1#*:}" ) ;;
    *) args+=( "$1" ) ;;
  esac
  shift
done
exec "$REAL_RSYNC" "${args[@]}"
STUB
chmod +x "$RSYNC_BIN"

cat > "$TEST_TMP/bin/chown" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CHOWN_LOG"
exit 0
STUB
chmod +x "$TEST_TMP/bin/chown"

cat > "$TEST_TMP/bin/ssh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SSH_CALLS"
if [ -n "${SSH_ENV_LOG:-}" ]; then
  printf 'USER=%s PASS=%s\n' "${FS_PROXY_USER:-}" "${FS_PROXY_PASS:-}" >> "$SSH_ENV_LOG"
fi
[ -n "${SSH_STUB_FAIL:-}" ] && exit "$SSH_STUB_FAIL"
case "$1" in -O) exit 1 ;; esac
# 模拟通过代理探测主机公钥（trust-host 用 ssh 写入临时 UserKnownHostsFile）
if [ -n "${SSH_STUB_HOSTKEY:-}" ]; then
  kh=""
  for a in "$@"; do
    case "$a" in UserKnownHostsFile=*) kh="${a#UserKnownHostsFile=}" ;; esac
  done
  if [ -n "$kh" ] && [ "$kh" != /dev/null ]; then
    printf 'example.invalid %s\n' "$(cut -d' ' -f1-2 "$SSH_STUB_HOSTKEY")" > "$kh"
    exit 255
  fi
fi
while [ $# -gt 1 ]; do shift; done
remote_cmd="$1"
case "$remote_cmd" in
  cd\ *)
    remote_dir="${remote_cmd#cd }"; remote_dir="${remote_dir%% &&*}"
    eval "remote_dir=$remote_dir"
    cd "${RSYNC_REMOTE_ROOT}${remote_dir}" || exit 1
    export PATH="$TEST_TMP/bin:$PATH"
    bash -c "${remote_cmd#*&& }"; exit $? ;;
  test\ -d*) echo DIR_OK; echo "rsync  version 3.4.1  protocol version 32"; exit 0 ;;
esac
exit 0
STUB
chmod +x "$TEST_TMP/bin/ssh"
PATH="$TEST_TMP/bin:$PATH"
export PATH

FS="$ROOT/folder-sync.sh"
passed=0; failed=0
run() {
  if /bin/bash "$FS" "$@" > "$TEST_TMP/output" 2>&1; then result=0; else result=$?; fi
}
pass() { printf 'ok - %s\n' "$1"; passed=$((passed + 1)); }
fail() { printf 'not ok - %s\n' "$1"; sed -n '1,25p' "$TEST_TMP/output"; failed=$((failed + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }
contains() { grep -Eq "$1" "$TEST_TMP/output"; }
valid_json() { python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$1" 2>/dev/null; }
json_get() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval("d"+sys.argv[2]))' "$1" "$2" 2>/dev/null; }
wait_for() { local i=0; while [ "$i" -lt "${2:-100}" ]; do eval "$1" && return 0; /bin/sleep 0.1; i=$((i+1)); done; return 1; }
wait_content() { local i=0; while [ "$i" -lt "${3:-100}" ]; do [ "$(cat "$1" 2>/dev/null)" = "$2" ] && return 0; /bin/sleep 0.1; i=$((i+1)); done; return 1; }

global_conf() {
  cat > "$FOLDER_SYNC_CONFIG" <<EOF
# 顶部注释要保留
[global]
known_hosts = $TEST_TMP/known_hosts
ssh_multiplex = false
debounce = 0.2
burst_full = 10
interval = 300
EOF
}
# rule <name> <local> <remote> [extra lines...]
rule() {
  local name="$1" l="$2" r="$3"; shift 3
  mkdir -p "$l" "$RSYNC_REMOTE_ROOT$r"
  {
    printf '\n[%s]\n# 规则内注释\nhost = example.invalid\nuser = tester\nlocal = %s\nremote = %s\n' "$name" "$l" "$r"
    for x in "$@"; do printf '%s\n' "$x"; done
  } >> "$FOLDER_SYNC_CONFIG"
}
L="$TEST_TMP/local"; R="$RSYNC_REMOTE_ROOT"

# ---------------------------------------------------------------- 校验
global_conf
printf '\n[nolocal]\nhost = h\nuser = u\nremote = /x\n' >> "$FOLDER_SYNC_CONFIG"
: > "$RSYNC_CALLS"; run sync nolocal
check "missing local is rejected before rsync" '[ "$result" -ne 0 ] && contains "缺少 local" && [ ! -s "$RSYNC_CALLS" ]'

global_conf; rule pullrule "$L/pullrule" /pullrule 'direction = remote'
run sync pullrule
check "direction = remote is no longer supported" '[ "$result" -ne 0 ] && contains "不再支持 direction = remote"'

# ---------------------------------------------------------------- 全量 + 删除开关
global_conf; rule site "$L/site" /site 'exclude = cache/**, *.log'
mkdir -p "$L/site/img/sub" "$R/site/cache"
echo a > "$L/site/a.txt"; echo n > "$L/site/img/sub/n.png"; echo x > "$L/site/skip.log"
echo old > "$R/site/old.txt"; echo c > "$R/site/cache/c"
run sync site
check "full sync copies files and honors exclude" '[ "$result" -eq 0 ] && [ -f "$R/site/a.txt" ] && [ -f "$R/site/img/sub/n.png" ] && [ ! -f "$R/site/skip.log" ]'
check "delete defaults to off (remote extras kept)" '[ -f "$R/site/old.txt" ]'
check "last result is valid JSON with file count" 'valid_json "$TEST_TMP/state/status/site.last.json" && [ "$(json_get "$TEST_TMP/state/status/site.last.json" "[\"files\"]")" = 2 ]'
check "history records the run" '[ "$(wc -l < "$TEST_TMP/state/history.jsonl" | tr -d " ")" -ge 1 ]'

global_conf; rule site "$L/site" /site 'exclude = cache/**, *.log' 'delete = true'
run sync site
check "delete = true removes remote extras without trash" '[ "$result" -eq 0 ] && [ ! -f "$R/site/old.txt" ] && [ ! -d "$R/site.folder-sync-trash" ]'
check "excluded paths are never deleted remotely" '[ -f "$R/site/cache/c" ]'
global_conf; rule site "$L/site" /site 'mode = mirror'
run list
check "legacy mode = mirror maps to delete" 'contains "site +启用 +是"'

# ---------------------------------------------------------------- 按文件夹同步删除
global_conf; rule partial "$L/partial" /partial 'delete = false' 'delete_paths = uploads'
mkdir -p "$L/partial/uploads/sub" "$L/partial/other" "$R/partial/uploads/sub" "$R/partial/other"
echo a > "$L/partial/uploads/a.txt"; echo o > "$L/partial/other/o.txt"
echo old > "$R/partial/uploads/old.txt"; echo deep > "$R/partial/uploads/sub/old2.txt"; echo keep > "$R/partial/other/keep.txt"
run sync partial
check "delete_paths removes remote extras only inside the path" \
  '[ "$result" -eq 0 ] && [ ! -f "$R/partial/uploads/old.txt" ] && [ ! -f "$R/partial/uploads/sub/old2.txt" ] && [ -f "$R/partial/other/keep.txt" ]'
check "delete_paths still uploads regular files" '[ -f "$R/partial/uploads/a.txt" ] && [ -f "$R/partial/other/o.txt" ]'
run list
check "list marks a rule with delete_paths as partial delete" 'contains "partial +启用 +部分"'
run rules
check "rules --json exposes delete_paths" 'python3 -c "import json,sys; d=json.load(open(sys.argv[1])); r=[x for x in d[\"rules\"] if x[\"name\"]==\"partial\"][0]; assert r[\"delete_paths\"]==[\"uploads\"]" "$TEST_TMP/output"'

global_conf; rule partialx "$L/partialx" /partialx 'delete = false' 'delete_paths = uploads' 'exclude = uploads/protected.txt'
mkdir -p "$L/partialx/uploads" "$R/partialx/uploads"
echo a > "$L/partialx/uploads/a.txt"; echo p > "$R/partialx/uploads/protected.txt"; echo old > "$R/partialx/uploads/old.txt"
run sync partialx
check "exclude still protects remote files inside delete_paths" \
  '[ "$result" -eq 0 ] && [ -f "$R/partialx/uploads/protected.txt" ] && [ ! -f "$R/partialx/uploads/old.txt" ]'

global_conf; rule wild "$L/wild" /wild 'delete = false' 'delete_paths = runtime/**, logs/*'
mkdir -p "$L/wild/runtime/a/b" "$L/wild/logs" "$L/wild/other"
mkdir -p "$R/wild/runtime/a/b" "$R/wild/logs/sub" "$R/wild/other"
echo k > "$L/wild/runtime/a/b/keep"; echo k > "$L/wild/logs/keep"; echo k > "$L/wild/other/keep"
echo x > "$R/wild/runtime/a/b/old"; echo x > "$R/wild/runtime/old2"
echo x > "$R/wild/logs/one"; echo x > "$R/wild/logs/sub/two"; echo x > "$R/wild/other/extra"
run sync wild
check "** in delete_paths covers multiple levels" '[ "$result" -eq 0 ] && [ ! -f "$R/wild/runtime/a/b/old" ] && [ ! -f "$R/wild/runtime/old2" ]'
check "single * in delete_paths only covers one level" '[ ! -f "$R/wild/logs/one" ] && [ -f "$R/wild/logs/sub/two" ]'
check "paths outside delete_paths keep remote extras" '[ -f "$R/wild/other/extra" ]'

# delete_paths 里的 [] 必须按字面量处理，不能被 rsync 当成字符类而扩大删除范围
global_conf; rule bracket "$L/bracket" /bracket 'delete = false' 'delete_paths = uploads[1]'
mkdir -p "$L/bracket" "$R/bracket/uploads1" "$R/bracket/uploads[1]"
echo x > "$R/bracket/uploads1/extra.txt"; echo x > "$R/bracket/uploads[1]/extra.txt"
run sync bracket
check "literal brackets in delete_paths do not widen the delete scope" \
  '[ "$result" -eq 0 ] && [ -f "$R/bracket/uploads1/extra.txt" ] && [ ! -f "$R/bracket/uploads[1]/extra.txt" ]'

global_conf; rule pushp "$L/pushp" /pushp 'delete = false' 'delete_paths = uploads'
mkdir -p "$L/pushp/uploads" "$R/pushp/uploads"
echo keep > "$R/pushp/uploads/gone.txt"
run push "$L/pushp/uploads/gone.txt"
check "manual push keeps its existing no-delete semantics" \
  '[ "$result" -eq 0 ] && [ -f "$R/pushp/uploads/gone.txt" ]'

global_conf; rule all "$L/all" /all 'delete = true' 'delete_paths = uploads'
mkdir -p "$L/all/uploads" "$L/all/other" "$R/all/uploads" "$R/all/other"
echo k > "$L/all/uploads/keep"; echo k > "$L/all/other/keep"
echo x > "$R/all/uploads/old"; echo x > "$R/all/other/old"
run sync all
check "delete = true ignores delete_paths and deletes everywhere" \
  '[ "$result" -eq 0 ] && [ ! -f "$R/all/uploads/old" ] && [ ! -f "$R/all/other/old" ]'

# ---------------------------------------------------------------- push / pull
global_conf; rule site "$L/site" /site
echo p1 > "$L/site/p1.txt"; echo p2 > "$L/site/p2.txt"
: > "$RSYNC_CALLS"; run push "$L/site/p1.txt"
check "push uploads only the given path" '[ "$result" -eq 0 ] && [ -f "$R/site/p1.txt" ] && [ ! -f "$R/site/p2.txt" ] && grep -q -- "--files-from" "$RSYNC_CALLS"'
RID="$(json_get "$TEST_TMP/state/status/site.last.json" '["run_id"]')"
run run-files "$RID"
check "run-files lists the uploaded file" 'python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert d[\"total\"]==1 and d[\"files\"][0]==dict(op=\"U\",path=\"p1.txt\")" "$TEST_TMP/output"'
check "history record carries a file sample" 'tail -1 "$TEST_TMP/state/history.jsonl" | grep -q "\"sample\":\[\"U\\\\tp1.txt\"\]"'
run push "$TEST_TMP/home"
check "path outside any rule is rejected" '[ "$result" -ne 0 ] && contains "不属于任何同步规则"'

echo remote-new > "$R/site/r-new.txt"; echo remote-ver > "$R/site/a.txt"; echo mine > "$L/site/local-only.txt"
run pull "$L/site" --preview
check "pull preview lists new and overwritten local files" '[ "$result" -eq 0 ] && python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert \"r-new.txt\" in d[\"new\"] and \"a.txt\" in d[\"overwrite\"]" "$TEST_TMP/output"'
check "preview does not change local files" '[ ! -f "$L/site/r-new.txt" ] && [ "$(cat "$L/site/a.txt")" = a ]'
run pull "$L/site" --yes
check "pull downloads and never deletes local files" '[ "$result" -eq 0 ] && [ -f "$L/site/r-new.txt" ] && [ "$(cat "$L/site/a.txt")" = remote-ver ] && [ -f "$L/site/local-only.txt" ]'

global_conf; rule ex "$L/ex" /ex 'exclude = workerman/**, *.log'
mkdir -p "$R/ex/workerman/sub" "$L/ex/workerman"; echo w > "$R/ex/workerman/sub/w.php"; echo l > "$R/ex/workerman/a.log"
run pull "$L/ex/workerman" --yes
check "manual pull ignores the rule's exclude patterns" '[ "$result" -eq 0 ] && [ -f "$L/ex/workerman/sub/w.php" ] && [ -f "$L/ex/workerman/a.log" ]'
echo z > "$L/ex/workerman/new.php"; : > "$RSYNC_CALLS"
run push "$L/ex/workerman/new.php"
check "manual push still honors exclude" '[ ! -f "$R/ex/workerman/new.php" ]'

# 排除目录不带 /**（如 /.claude、/sub/dir/）时，增量 --files-from 推送也不能穿透上传
global_conf; rule baredir "$L/baredir" /baredir 'exclude = /.claude, /sub/dir/, .codegraph'
mkdir -p "$L/baredir/.claude" "$L/baredir/sub/dir" "$L/baredir/pkg/.codegraph" "$L/baredir/src"
echo s > "$L/baredir/.claude/settings.json"
echo d > "$L/baredir/sub/dir/a.txt"
echo g > "$L/baredir/pkg/.codegraph/idx.db"
echo ok > "$L/baredir/src/ok.txt"
run push "$L/baredir/.claude/settings.json" "$L/baredir/sub/dir/a.txt" "$L/baredir/pkg/.codegraph/idx.db" "$L/baredir/src/ok.txt"
check "bare and trailing-slash directory excludes block nested files in incremental push" \
  '[ "$result" -eq 0 ] && [ ! -f "$R/baredir/.claude/settings.json" ] && [ ! -f "$R/baredir/sub/dir/a.txt" ] && [ ! -f "$R/baredir/pkg/.codegraph/idx.db" ] && [ -f "$R/baredir/src/ok.txt" ]'

# ---------------------------------------------------------------- mirror（同步到云端）
global_conf; rule mir "$L/mir" /mir 'enabled = false' 'delete = false' 'exclude = keep/**'
mkdir -p "$L/mir/sub" "$R/mir/sub" "$R/mir/keep"
echo new > "$L/mir/sub/new.txt"; echo old > "$R/mir/sub/old.txt"
echo k > "$R/mir/keep/k.txt"; echo stale > "$R/mir/root-only.txt"
: > "$RSYNC_CALLS"; run mirror "$L/mir"
check "mirror uploads and deletes remote extras regardless of enabled/delete" \
  '[ "$result" -eq 0 ] && [ -f "$R/mir/sub/new.txt" ] && [ ! -f "$R/mir/sub/old.txt" ] && [ ! -f "$R/mir/root-only.txt" ]'
check "mirror still protects excluded remote paths" '[ -f "$R/mir/keep/k.txt" ]'
check "mirror uses files-from together with delete" \
  'grep -q -- "--files-from" "$RSYNC_CALLS" && grep -Eq -- "(^| )--delete( |$)" "$RSYNC_CALLS"'

echo old2 > "$R/mir/sub/old2.txt"; echo keeproot > "$R/mir/root2.txt"
run mirror "$L/mir/sub"
check "mirror limits deletion to the selected folder" \
  '[ "$result" -eq 0 ] && [ ! -f "$R/mir/sub/old2.txt" ] && [ -f "$R/mir/root2.txt" ]'

global_conf; rule mirp "$L/mirp" /mirp 'delete = false' 'delete_paths = uploads'
mkdir -p "$L/mirp/other" "$R/mirp/other"
echo new > "$L/mirp/other/new.txt"; echo old > "$R/mirp/other/old.txt"
run mirror "$L/mirp/other"
check "mirror ignores delete_paths and still mirrors the selected folder" \
  '[ "$result" -eq 0 ] && [ -f "$R/mirp/other/new.txt" ] && [ ! -f "$R/mirp/other/old.txt" ]'

global_conf; rule rroot "$L/rroot" /
run mirror "$L/rroot"
check "mirror refuses a rule whose remote is the root directory" \
  '[ "$result" -ne 0 ] && contains "不能同步到云端"'

# ---------------------------------------------------------------- 失败 / ack
global_conf; rule site "$L/site" /site
RSYNC_STUB_FAIL=12 run sync site
F="$TEST_TMP/state/status/site.last.json"
check "failure is recorded unacknowledged with error kind" '[ "$result" -ne 0 ] && [ "$(json_get "$F" "[\"result\"]")" = failed ] && [ "$(json_get "$F" "[\"acked\"]")" = False ] && [ "$(json_get "$F" "[\"error_kind\"]")" = network ]'
RID="$(json_get "$F" '["run_id"]')"
run run-files "$RID"
check "failed run keeps its error output" 'grep -q "rsync stub failure 12" "$TEST_TMP/output"'
run ack site
check "ack marks the failure as seen" '[ "$(json_get "$F" "[\"acked\"]")" = True ]'
printf 'Permission denied (publickey).\n' > "$TEST_TMP/perm"
RSYNC_STUB_FAIL=255 run sync site
check "auth-like 255 is not retried endlessly" '[ "$result" -ne 0 ]'

# ---------------------------------------------------------------- remote_owner
global_conf; rule own "$L/own" /own 'remote_owner = www:www'
echo n > "$L/own/new.txt"; : > "$CHOWN_LOG"
run sync own
check "remote_owner chowns only transferred paths" '[ "$result" -eq 0 ] && grep -q "www:www new.txt" "$CHOWN_LOG"'
: > "$CHOWN_LOG"; run sync own
check "remote_owner skips chown when nothing transferred" '[ "$result" -eq 0 ] && [ ! -s "$CHOWN_LOG" ]'

# ---------------------------------------------------------------- 停止 / 正忙 / 跳过 / 并行
global_conf; rule hang "$L/hang" /hang; rule other "$L/other" /other
echo h > "$L/hang/h.txt"; echo o > "$L/other/o.txt"
RSYNC_STUB_HANG_FOR="/hang/" /bin/bash "$FS" sync hang > "$TEST_TMP/hang.out" 2>&1 &
HP=$!
wait_for '[ -f "$TEST_TMP/state/status/hang.run.json" ]' 50
check "running sync exposes live JSON state" 'valid_json "$TEST_TMP/state/status/hang.run.json"'
run sync other
check "another rule syncs while one is stuck (per-rule lock)" '[ "$result" -eq 0 ] && [ -f "$R/other/o.txt" ]'
run sync hang --no-wait
check "--no-wait returns 75 when the rule is busy" '[ "$result" -eq 75 ] && contains "正在同步中"'
run cancel hang
wait "$HP"; HRC=$?
check "cancel stops a stuck sync and records cancelled" '[ "$HRC" -eq 130 ] && [ "$(json_get "$TEST_TMP/state/status/hang.last.json" "[\"result\"]")" = cancelled ] && [ ! -f "$TEST_TMP/state/status/hang.run.json" ]'

global_conf; rule big "$L/big" /big
echo b > "$L/big/big.bin"; echo s > "$L/big/small.txt"
RSYNC_STUB_SLOW_FILE=big.bin /bin/bash "$FS" sync big > "$TEST_TMP/big.out" 2>&1 &
BP=$!
wait_for 'grep -q big.bin "$TEST_TMP/state/status/big.run.json" 2>/dev/null' 50
run skip big
wait "$BP"; BRC=$?
check "skip drops the stuck file and finishes the rest" '[ "$BRC" -eq 0 ] && [ -f "$R/big/small.txt" ] && [ ! -f "$R/big/big.bin" ] && grep -q "big.bin" "$TEST_TMP/state/status/big.last.json"'

# ---------------------------------------------------------------- 配置读写
global_conf; rule site "$L/site" /site 'exclude = a/**' 'exclude = b/**'
cp "$FOLDER_SYNC_CONFIG" "$TEST_TMP/before.conf"
run rule-set site delete=true exclude='x/**, y/**'
DIFF="$(diff "$TEST_TMP/before.conf" "$FOLDER_SYNC_CONFIG" | grep -E '^[<>]' | tr '\n' '|')"
check "rule-set edits only target lines and keeps comments" '[ "$result" -eq 0 ] && grep -q "# 顶部注释要保留" "$FOLDER_SYNC_CONFIG" && grep -q "# 规则内注释" "$FOLDER_SYNC_CONFIG" && grep -q "interval = 300" "$FOLDER_SYNC_CONFIG" && [ "$DIFF" = "< exclude = a/**|< exclude = b/**|> exclude = x/**, y/**|> delete = true|" ]'
cp "$FOLDER_SYNC_CONFIG" "$TEST_TMP/before2.conf"
run rule-set site local="$TEST_TMP/nope"
check "invalid value is rejected and config untouched" '[ "$result" -ne 0 ] && cmp -s "$TEST_TMP/before2.conf" "$FOLDER_SYNC_CONFIG"'
mkdir -p "$L/new2"
run rule-add new2 host=h user=u local="$L/new2" remote=/new2
run rules --json
check "rule-add + rules --json" 'python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert [r for r in d[\"rules\"] if r[\"name\"]==\"new2\" and r[\"delete\"] is False]" "$TEST_TMP/output"'
run rule-rename new2 new3; run rule-rm new3
check "rule-rename and rule-rm" '[ "$result" -eq 0 ] && ! grep -q "new[23]" "$FOLDER_SYNC_CONFIG" && grep -q "# 规则内注释" "$FOLDER_SYNC_CONFIG"'

# ---------------------------------------------------------------- 导出 / 导入配置
global_conf; rule site "$L/site" /site; rule blog "$L/blog" /blog
run export "$TEST_TMP/export.json"
check "export writes a 600 JSON backup of the whole config" '[ "$result" -eq 0 ] && [ "$(stat -f %Lp "$TEST_TMP/export.json")" = 600 ] && valid_json "$TEST_TMP/export.json"'
check "export records format, version and the full config text" 'python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert d[\"format\"]==\"folder-sync-config\" and d[\"format_version\"]==1 and d[\"exported_at\"] and \"[site]\" in d[\"config\"] and \"[blog]\" in d[\"config\"]" "$TEST_TMP/export.json"'

mkdir -p "$L/other-site"
cat > "$TEST_TMP/other.conf" <<EOF
# 本机已有配置
[global]
known_hosts = $TEST_TMP/known_hosts
debounce = 3

[site]
host = example.invalid
user = other
local = $L/other-site
remote = /other/site
EOF
cp "$TEST_TMP/other.conf" "$TEST_TMP/other.before"
FOLDER_SYNC_CONFIG="$TEST_TMP/other.conf" run import "$TEST_TMP/export.json" --preview
check "import --preview reports what merge would add" 'python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert d[\"ok\"] and d[\"mode\"]==\"merge\" and d[\"imported\"]==2 and d[\"added\"]==[\"blog\"] and d[\"skipped\"]==[\"site\"]" "$TEST_TMP/output"'
check "import --preview leaves the config untouched" 'cmp -s "$TEST_TMP/other.before" "$TEST_TMP/other.conf"'

FOLDER_SYNC_CONFIG="$TEST_TMP/other.conf" run import "$TEST_TMP/export.json"
check "import merges missing projects and keeps the local one" 'contains "新增项目: blog" && grep -q "remote = /blog" "$TEST_TMP/other.conf" && grep -q "remote = /other/site" "$TEST_TMP/other.conf"'
check "import keeps the local preamble and [global]" 'head -1 "$TEST_TMP/other.conf" | grep -qx "# 本机已有配置" && grep -q "^debounce = 3" "$TEST_TMP/other.conf" && ! grep -q "^debounce = 0.2" "$TEST_TMP/other.conf"'
check "import backs up the previous config" 'ls "$TEST_TMP"/other.conf.bak.* >/dev/null 2>&1'
check "imported config still parses (list shows both projects)" 'FOLDER_SYNC_CONFIG="$TEST_TMP/other.conf" /bin/bash "$FS" list 2>&1 | grep -q "blog"'

FOLDER_SYNC_CONFIG="$TEST_TMP/other.conf" run import "$TEST_TMP/export.json" --replace
check "import --replace takes the backup as is" '[ "$result" -eq 0 ] && grep -q "remote = /site" "$TEST_TMP/other.conf" && ! grep -q "/other/site" "$TEST_TMP/other.conf"'

FOLDER_SYNC_CONFIG="$TEST_TMP/fresh/config.conf" run import "$TEST_TMP/export.json"
check "import into a machine without config restores every project" '[ "$result" -eq 0 ] && grep -q "\[site\]" "$TEST_TMP/fresh/config.conf" && grep -q "\[blog\]" "$TEST_TMP/fresh/config.conf" && ! ls "$TEST_TMP/fresh"/config.conf.bak.* >/dev/null 2>&1'

printf 'not json at all\n' > "$TEST_TMP/bad.json"
cp "$FOLDER_SYNC_CONFIG" "$TEST_TMP/good.before"
run import "$TEST_TMP/bad.json"
check "a non-JSON file is rejected and the config is untouched" '[ "$result" -ne 0 ] && contains "备份文件不是有效的 JSON" && cmp -s "$TEST_TMP/good.before" "$FOLDER_SYNC_CONFIG"'
cat > "$TEST_TMP/foreign.json" <<'EOF'
{"format":"other-tool","format_version":1,"config":"[x]\nhost = h\n"}
EOF
run import "$TEST_TMP/foreign.json"
check "a foreign JSON file is rejected" '[ "$result" -ne 0 ] && contains "不是 FolderSync 导出的配置文件"'

# ---------------------------------------------------------------- 日志：分段读取 / 无变化不记录 / 自动清理
global_conf; rule logs "$L/logs" /logs
for i in $(seq 1 20); do echo "$i" > "$L/logs/f$i.txt"; done
run sync logs
LRID="$(json_get "$TEST_TMP/state/status/logs.last.json" '["run_id"]')"
run run-files "$LRID" 15 0
check "run-files returns the first page" 'python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert d[\"total\"]==20 and len(d[\"files\"])==15" "$TEST_TMP/output"'
run run-files "$LRID" 50 15
check "run-files returns the next page from an offset" 'python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert d[\"offset\"]==15 and len(d[\"files\"])==5" "$TEST_TMP/output"'
H="$TEST_TMP/state/history.jsonl"
N0="$(wc -l < "$H" | tr -d ' ')"
run sync logs
check "a no-change sync is not written to the log" '[ "$result" -eq 0 ] && [ "$(wc -l < "$H" | tr -d " ")" = "$N0" ] && grep -q "无变化" "$TEST_TMP/state/status/logs.last.json"'
printf '%s\n' '{"v":1,"rule":"logs","run_id":"legacy.1","trigger":"change","result":"ok","started_at":1,"finished_at":1,"duration_s":0,"files":0,"deleted":0,"skipped":[],"error_kind":"","error":"","summary":"无变化","dry_run":false,"acked":true}' >> "$H"
touch -t "$(date -v-5M +%Y%m%d%H%M.%S)" "$TEST_TMP/state/runs/orphan.1.tsv"
touch "$TEST_TMP/state/runs/inflight.1.tsv"
export FOLDER_SYNC_HISTORY_MAX=3
for i in 1 2 3 4; do echo "x$i" > "$L/logs/p$i.txt"; run push "$L/logs/p$i.txt"; done
unset FOLDER_SYNC_HISTORY_MAX
check "the log keeps only the newest N records and drops no-change ones" '[ "$(wc -l < "$H" | tr -d " ")" = 3 ] && ! grep -q "legacy.1" "$H"'
check "files of trimmed records and stale orphans are deleted; in-flight ones kept" '[ ! -e "$TEST_TMP/state/runs/orphan.1.tsv" ] && [ -e "$TEST_TMP/state/runs/inflight.1.tsv" ] && [ "$(ls "$TEST_TMP/state/runs" | grep -v "^inflight" | wc -l | tr -d " ")" = 3 ]'
KEEP="$(sed -nE 's/.*"run_id":"([^"]+)".*/\1/p' "$H" | sort | tr '\n' ' ')"
HAVE="$(ls "$TEST_TMP/state/runs" | grep -v '^inflight' | sed -E 's/\.(tsv|err)$//' | sort | tr '\n' ' ')"
check "every remaining record still has its file list" '[ "$KEEP" = "$HAVE" ]'
rm -f "$TEST_TMP/state/runs/inflight.1.tsv"

# 日志文件超过 2 MB 时就地截断（保持 inode 不变，且保留最新行）
python3 -c 'f=open(r"'"$TEST_TMP"'/state/folder-sync.log","w"); [f.write(f"line {i:06d} " + "x"*300 + "\n") for i in range(8000)]; f.close()'
INODE_BEFORE="$(stat -f '%i' "$TEST_TMP/state/folder-sync.log")"
echo trim > "$L/logs/trim.txt"
run push "$L/logs/trim.txt"
INODE_AFTER="$(stat -f '%i' "$TEST_TMP/state/folder-sync.log")"
LINES_AFTER="$(wc -l < "$TEST_TMP/state/folder-sync.log" | tr -d ' ')"
check "oversized log file is trimmed in place keeping inode and newest lines" \
  '[ "$INODE_BEFORE" = "$INODE_AFTER" ] && [ "$LINES_AFTER" -le 5010 ] && grep -q "line 007999" "$TEST_TMP/state/folder-sync.log" && ! grep -q "line 000001" "$TEST_TMP/state/folder-sync.log"'

# ---------------------------------------------------------------- 安装（应用调用，--dry-run 不碰 launchctl）/ 开机自启 / 自检
FAKEAPP="$TEST_TMP/Apps/FolderSync.app"
run install --dry-run --app-path "$FAKEAPP"
LA="$HOME/Library/LaunchAgents"
check "install --app-path writes the daemon and app login items" '[ "$result" -eq 0 ] && grep -q "$HOME/.local/bin/folder-sync" "$LA/com.local.folder-sync.plist" && grep -q "$FAKEAPP/Contents/MacOS/FolderSync" "$LA/com.local.folder-sync.app.plist" && cmp -s "$FS" "$HOME/.local/bin/folder-sync"'
run doctor --json --app-path "$FAKEAPP"
check "doctor reports a ready environment" 'python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert d[\"ok\"] and d[\"cli_current\"] and d[\"app_registered\"] and d[\"daemon_installed\"] and d[\"autostart\"]" "$TEST_TMP/output"'
run doctor --json --app-path /Volumes/FolderSync/FolderSync.app
check "doctor flags an app opened straight from the DMG" 'python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert d[\"app_location_ok\"] is False" "$TEST_TMP/output"'
run autostart off
check "autostart off moves login items out of LaunchAgents" '[ ! -e "$LA/com.local.folder-sync.plist" ] && [ -f "$TEST_TMP/state/launchd/com.local.folder-sync.plist" ] && [ -f "$TEST_TMP/state/launchd/com.local.folder-sync.app.plist" ]'
run rules --json
check "rules --json reports autostart off" 'python3 -c "import json,sys; assert json.load(open(sys.argv[1]))[\"autostart\"] is False" "$TEST_TMP/output"'
run install --dry-run --app-path "$FAKEAPP"
check "reinstall keeps autostart off" '[ ! -e "$LA/com.local.folder-sync.plist" ] && [ -f "$TEST_TMP/state/launchd/com.local.folder-sync.plist" ]'
run autostart on
check "autostart on moves login items back" '[ -f "$LA/com.local.folder-sync.plist" ] && [ -f "$LA/com.local.folder-sync.app.plist" ] && [ ! -e "$TEST_TMP/state/autostart.off" ]'
run install --app-path "$FAKEAPP"
check "install --app-path runs end to end (launchd calls stubbed out)" '[ "$result" -eq 0 ] && [ -f "$LA/com.local.folder-sync.plist" ] && [ -f "$LA/com.local.folder-sync.app.plist" ] && [ -x "$HOME/.local/bin/folder-sync" ]'
run autostart off
run uninstall --keep-app
check "uninstall removes login items (both places) and the CLI, keeps config and records" '[ "$result" -eq 0 ] && [ -z "$(ls "$LA" 2>/dev/null)" ] && [ -z "$(ls "$TEST_TMP/state/launchd" 2>/dev/null)" ] && [ ! -e "$TEST_TMP/state/autostart.off" ] && [ ! -e "$HOME/.local/bin/folder-sync" ] && [ -f "$FOLDER_SYNC_CONFIG" ] && [ -f "$TEST_TMP/state/history.jsonl" ]'
FOLDER_SYNC_CONFIG="$TEST_TMP/fresh.conf" run init
FOLDER_SYNC_CONFIG="$TEST_TMP/fresh.conf" run rules --json
check "a fresh config has no placeholder project" 'python3 -c "import json,sys; assert json.load(open(sys.argv[1]))[\"rules\"]==[]" "$TEST_TMP/output"'
check "a missing known_hosts is created empty instead of blocking everything" '[ -f "$HOME/.ssh/known_hosts" ] && [ ! -s "$HOME/.ssh/known_hosts" ]'

# ---------------------------------------------------------------- 信任服务器指纹（ssh-keyscan 用替身，指纹用真实 ssh-keygen 计算）
ssh-keygen -q -t ed25519 -N '' -f "$TEST_TMP/hostkey" >/dev/null
printf '#!/bin/bash\nprintf "example.invalid %%s\\n" "$(cut -d" " -f1-2 %s)"\n' "$TEST_TMP/hostkey.pub" > "$TEST_TMP/bin/ssh-keyscan"
chmod +x "$TEST_TMP/bin/ssh-keyscan"
: > "$TEST_TMP/known_hosts"
global_conf; rule th "$L/th" /th
run trust-host th --json
FP="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["fingerprints"][0]["fp"])' "$TEST_TMP/output" 2>/dev/null)"
check "trust-host --json returns the host fingerprint" '[ -n "$FP" ] && [ "$FP" = "$(ssh-keygen -lf "$TEST_TMP/hostkey.pub" | cut -d" " -f2)" ] && [ ! -s "$TEST_TMP/known_hosts" ]'
run trust-host th --yes SHA256:not-the-right-one
check "trust-host refuses keys that do not match the confirmed fingerprint" '[ "$result" -ne 0 ] && [ ! -s "$TEST_TMP/known_hosts" ]'
run trust-host th --yes "$FP"
check "trust-host writes the confirmed key to known_hosts" '[ "$result" -eq 0 ] && grep -q "^example.invalid ssh-ed25519 " "$TEST_TMP/known_hosts"'
: > "$TEST_TMP/known_hosts"; rm -f "$TEST_TMP/bin/ssh-keyscan"

# ---------------------------------------------------------------- 每项目独立代理（HTTP / SOCKS5 / SOCKS4）
global_conf
rule pxbad1 "$L/pxbad1" /pxbad1 'proxy = 127.0.0.1:7890'
run validate -p pxbad1
check "proxy without scheme is rejected" '[ "$result" -ne 0 ] && contains "proxy 须包含协议与端口"'

global_conf
rule pxbad2 "$L/pxbad2" /pxbad2 'proxy = http://127.0.0.1'
run validate -p pxbad2
check "proxy without port is rejected" '[ "$result" -ne 0 ] && contains "缺少端口号"'

global_conf
rule pxbad3 "$L/pxbad3" /pxbad3 'proxy = https://127.0.0.1:7890'
run validate -p pxbad3
check "https:// proxy scheme is rejected with hint" '[ "$result" -ne 0 ] && contains "暂不支持 https"'

global_conf
rule pxbad4 "$L/pxbad4" /pxbad4 'proxy = socks5://127.0.0.1:70000'
run validate -p pxbad4
check "out-of-range proxy port is rejected" '[ "$result" -ne 0 ] && contains "1-65535"'

global_conf
rule pxbad5 "$L/pxbad5" /pxbad5 'proxy = socks5://::1:7890'
run validate -p pxbad5
check "unbracketed IPv6 proxy is rejected" '[ "$result" -ne 0 ] && contains "方括号"'

global_conf
sed -i.bak 's/^ssh_multiplex = false$/ssh_multiplex = true/' "$FOLDER_SYNC_CONFIG" && rm -f "$FOLDER_SYNC_CONFIG.bak"
rule px_direct "$L/px_direct" /px_direct
rule px_http   "$L/px_http"   /px_http   'proxy = http://127.0.0.1:7890'
rule px_socks  "$L/px_socks"  /px_socks  'proxy = socket://alice:s3cr3t@127.0.0.1:7890'
rule px_socks4 "$L/px_socks4" /px_socks4 'proxy = socks4://127.0.0.1:1080'
rule px_ipv6   "$L/px_ipv6"   /px_ipv6   'proxy = socks5://[::1]:7890'
run validate
check "valid HTTP / SOCKS5 (socket alias) / SOCKS4 / IPv6 / auth proxies pass validate" '[ "$result" -eq 0 ]'

run rules --json
check "rules --json exposes per-project proxy" 'python3 -c "import json,sys; d=json.load(open(sys.argv[1])); m={r[\"name\"]:r[\"proxy\"] for r in d[\"rules\"]}; assert m[\"px_direct\"]==\"\" and m[\"px_http\"]==\"http://127.0.0.1:7890\" and m[\"px_socks\"]==\"socket://alice:s3cr3t@127.0.0.1:7890\"" "$TEST_TMP/output"'

run rule-set px_direct proxy=socks5://127.0.0.1:7891
check "rule-set can add proxy to a rule" '[ "$result" -eq 0 ] && grep -q "proxy = socks5://127.0.0.1:7891" "$FOLDER_SYNC_CONFIG"'
run rule-set px_direct proxy=
check "rule-set with empty proxy removes it" '[ "$result" -eq 0 ] && ! grep -q "7891" "$FOLDER_SYNC_CONFIG"'

: > "$SSH_CALLS"; : > "$TEST_TMP/ssh.env"
SSH_ENV_LOG="$TEST_TMP/ssh.env" run test px_direct
SSH_ENV_LOG="$TEST_TMP/ssh.env" run test px_http
SSH_ENV_LOG="$TEST_TMP/ssh.env" run test px_socks
check "each project gets its own ProxyCommand and isolated ControlPath without leaking credentials" 'python3 - <<PY
lines = open("$SSH_CALLS").read().splitlines()
envs = open("$TEST_TMP/ssh.env").read().splitlines()
assert len(lines) == 3, lines
assert "ProxyCommand=" not in lines[0]
assert "_proxy http 127.0.0.1 7890 %h %p" in lines[1]
assert "_proxy socks5 127.0.0.1 7890 %h %p" in lines[2]
assert "s3cr3t" not in lines[2] and "alice" not in lines[2]
assert envs[2] == "USER=alice PASS=s3cr3t", envs
import re
cps = [re.search(r"ControlPath=(\S+)", l).group(1) for l in lines]
assert len(set(cps)) == 3, cps
PY'

# rsync -e 对含空格的 ProxyCommand 正确转义
echo hi > "$L/px_http/f.txt"
: > "$RSYNC_CALLS"; run sync px_http
check "rsync sync with proxy succeeds and passes quoted ProxyCommand" '[ "$result" -eq 0 ] && [ -f "$R/px_http/f.txt" ] && grep -q "_proxy http 127.0.0.1 7890 %h %p" "$RSYNC_CALLS"'

# 代理项目的 trust-host 走 ssh ProxyCommand 而不是裸 ssh-keyscan
: > "$SSH_CALLS"; : > "$TEST_TMP/known_hosts"
SSH_STUB_HOSTKEY="$TEST_TMP/hostkey.pub" run trust-host px_http --json
PFP="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["fingerprints"][0]["fp"])' "$TEST_TMP/output" 2>/dev/null)"
check "proxied trust-host --json fetches host key via ProxyCommand" '[ "$result" -eq 0 ] && [ "$PFP" = "$(ssh-keygen -lf "$TEST_TMP/hostkey.pub" | cut -d" " -f2)" ] && grep -q "_proxy http 127.0.0.1 7890 %h %p" "$SSH_CALLS"'
SSH_STUB_HOSTKEY="$TEST_TMP/hostkey.pub" run trust-host px_http --yes "$PFP"
check "proxied trust-host --yes writes confirmed key to known_hosts" '[ "$result" -eq 0 ] && grep -q "^example.invalid ssh-ed25519 " "$TEST_TMP/known_hosts"'
: > "$TEST_TMP/known_hosts"

# 真实本地回环代理端到端测试：HTTP CONNECT / 认证 / coalesced payload / SOCKS5 / SOCKS5认证 / SOCKS4a / IPv6 / 超时 / 拒连
python3 - "$FS" <<'PY' > "$TEST_TMP/output" 2>&1
import base64, socket, struct, subprocess, sys, threading

fs = sys.argv[1]

def start_echo_server():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(('127.0.0.1', 0))
    srv.listen(8)
    port = srv.getsockname()[1]
    def loop():
        while True:
            try:
                c, _ = srv.accept()
            except OSError:
                break
            def handle(conn):
                try:
                    conn.sendall(b'SSH-2.0-MockTarget\r\n')
                    while True:
                        d = conn.recv(65536)
                        if not d:
                            break
                        conn.sendall(d)
                finally:
                    conn.close()
            threading.Thread(target=handle, args=(c,), daemon=True).start()
    threading.Thread(target=loop, daemon=True).start()
    return srv, port

def relay(a, b):
    def pipe(src, dst):
        try:
            while True:
                d = src.recv(65536)
                if not d:
                    break
                dst.sendall(d)
        except OSError:
            pass
        finally:
            try: dst.shutdown(socket.SHUT_WR)
            except OSError: pass
    t1 = threading.Thread(target=pipe, args=(a, b), daemon=True)
    t2 = threading.Thread(target=pipe, args=(b, a), daemon=True)
    t1.start(); t2.start()
    t1.join(); t2.join()
    a.close(); b.close()

echo_srv, echo_port = start_echo_server()

# 1. HTTP CONNECT proxy (supports optional Basic auth, coalesced response, and error simulation)
def start_http_proxy(host='127.0.0.1', family=socket.AF_INET, require_auth=None, coalesce=False, status=None):
    srv = socket.socket(family, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((host, 0))
    srv.listen(4)
    port = srv.getsockname()[1]
    seen = []
    def loop():
        while True:
            try: c, _ = srv.accept()
            except OSError: break
            def handle(conn):
                data = b''
                while b'\r\n\r\n' not in data:
                    ch = conn.recv(4096)
                    if not ch: conn.close(); return
                    data += ch
                hdr = data.decode('latin1')
                seen.append(hdr)
                if status:
                    conn.sendall(f'HTTP/1.1 {status}\r\n\r\n'.encode())
                    conn.close(); return
                if require_auth:
                    want = 'Proxy-Authorization: Basic ' + base64.b64encode(require_auth.encode()).decode()
                    if want not in hdr:
                        conn.sendall(b'HTTP/1.1 407 Proxy Auth Required\r\n\r\n')
                        conn.close(); return
                if coalesce:
                    conn.sendall(b'HTTP/1.1 200 Connection Established\r\n\r\nCOALESCED:')
                    conn.sendall(conn.recv(1024))
                    conn.close(); return
                up = socket.create_connection(('127.0.0.1', echo_port), timeout=5)
                conn.sendall(b'HTTP/1.1 200 Connection Established\r\n\r\n')
                relay(conn, up)
            threading.Thread(target=handle, args=(c,), daemon=True).start()
    threading.Thread(target=loop, daemon=True).start()
    return srv, port, seen

# 2. SOCKS5 proxy (supports optional user/pass auth + remote domain ATYP=3)
def start_socks5_proxy(require_auth=None, reject_rep=None):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(('127.0.0.1', 0))
    srv.listen(4)
    port = srv.getsockname()[1]
    seen = []
    def recv_exact(c, n):
        b = b''
        while len(b) < n:
            ch = c.recv(n - len(b))
            if not ch: raise EOFError()
            b += ch
        return b
    def loop():
        while True:
            try: c, _ = srv.accept()
            except OSError: break
            def handle(conn):
                try:
                    ver, nm = recv_exact(conn, 2)
                    methods = recv_exact(conn, nm)
                    assert ver == 5
                    if require_auth:
                        if 2 not in methods:
                            conn.sendall(b'\x05\xff'); conn.close(); return
                        conn.sendall(b'\x05\x02')
                        av, ul = recv_exact(conn, 2)
                        u = recv_exact(conn, ul).decode()
                        pl = recv_exact(conn, 1)[0]
                        p = recv_exact(conn, pl).decode()
                        if (u, p) != require_auth:
                            conn.sendall(b'\x01\x01'); conn.close(); return
                        conn.sendall(b'\x01\x00')
                    else:
                        conn.sendall(b'\x05\x00')
                    ver, cmd, rsv, atyp = recv_exact(conn, 4)
                    if atyp == 1:
                        target = socket.inet_ntoa(recv_exact(conn, 4))
                    elif atyp == 3:
                        dl = recv_exact(conn, 1)[0]
                        target = recv_exact(conn, dl).decode()
                    elif atyp == 4:
                        target = socket.inet_ntop(socket.AF_INET6, recv_exact(conn, 16))
                    tport = struct.unpack('!H', recv_exact(conn, 2))[0]
                    seen.append((atyp, target, tport))
                    if reject_rep:
                        conn.sendall(bytes([5, reject_rep, 0, 1, 0, 0, 0, 0, 0, 0]))
                        conn.close(); return
                    up = socket.create_connection(('127.0.0.1', echo_port), timeout=5)
                    conn.sendall(b'\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00')
                    relay(conn, up)
                except Exception:
                    conn.close()
            threading.Thread(target=handle, args=(c,), daemon=True).start()
    threading.Thread(target=loop, daemon=True).start()
    return srv, port, seen

# 3. SOCKS4a proxy
def start_socks4_proxy():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(('127.0.0.1', 0))
    srv.listen(4)
    port = srv.getsockname()[1]
    seen = []
    def read_z(c):
        b = b''
        while True:
            ch = c.recv(1)
            if not ch or ch == b'\x00': return b.decode()
            b += ch
    def loop():
        while True:
            try: c, _ = srv.accept()
            except OSError: break
            def handle(conn):
                try:
                    hdr = b''
                    while len(hdr) < 8: hdr += conn.recv(8 - len(hdr))
                    vn, cd, tport = struct.unpack('!BBH', hdr[:4])
                    ip = hdr[4:8]
                    user = read_z(conn)
                    host = read_z(conn) if ip[:3] == b'\x00\x00\x00' and ip[3] != 0 else socket.inet_ntoa(ip)
                    seen.append((vn, cd, host, tport, user))
                    up = socket.create_connection(('127.0.0.1', echo_port), timeout=5)
                    conn.sendall(b'\x00\x5a\x00\x00\x00\x00\x00\x00')
                    relay(conn, up)
                except Exception:
                    conn.close()
            threading.Thread(target=handle, args=(c,), daemon=True).start()
    threading.Thread(target=loop, daemon=True).start()
    return srv, port, seen

def run_proxy(ptype, phost, pport, thost, tport, payload=b'hello-proxy\n', env=None):
    e = dict(**(env or {}))
    return subprocess.run(
        ['/bin/bash', fs, '_proxy', ptype, phost, str(pport), thost, str(tport)],
        input=payload, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=10, env={**dict(__import__('os').environ), **e}
    )

# Test HTTP CONNECT (with Host header) + binary payload
hs, hp, hseen = start_http_proxy()
big = b'0123456789abcdef' * 4096
r = run_proxy('http', '127.0.0.1', hp, 'target.internal', echo_port, payload=big)
assert r.returncode == 0 and r.stdout == b'SSH-2.0-MockTarget\r\n' + big, (r.returncode, len(r.stdout), r.stderr)
assert f'CONNECT target.internal:{echo_port} HTTP/1.1' in hseen[0] and f'Host: target.internal:{echo_port}' in hseen[0]
hs.close()

# Test HTTP CONNECT coalesced banner right after headers
hs2, hp2, _ = start_http_proxy(coalesce=True)
r = run_proxy('http', '127.0.0.1', hp2, 'target.internal', 22, payload=b'ping')
assert r.returncode == 0 and r.stdout == b'COALESCED:ping', (r.returncode, r.stdout, r.stderr)
hs2.close()

# Test HTTP CONNECT Basic Auth (pass + 407 fail)
hs3, hp3, _ = start_http_proxy(require_auth='bob:p@ss')
r_fail = run_proxy('http', '127.0.0.1', hp3, 'target.internal', echo_port)
assert r_fail.returncode != 0 and 'HTTP 407' in r_fail.stderr.decode()
r_ok = run_proxy('http', '127.0.0.1', hp3, 'target.internal', echo_port, env={'FS_PROXY_USER': 'bob', 'FS_PROXY_PASS': 'p%40ss'})
assert r_ok.returncode == 0 and r_ok.stdout == b'SSH-2.0-MockTarget\r\nhello-proxy\n'
hs3.close()

# Test HTTP proxy over IPv6 [::1]
hs6, hp6, _ = start_http_proxy(host='::1', family=socket.AF_INET6)
r6 = run_proxy('http', '::1', hp6, 'target.internal', echo_port)
assert r6.returncode == 0 and r6.stdout == b'SSH-2.0-MockTarget\r\nhello-proxy\n', r6.stderr
hs6.close()

# Test SOCKS5 (remote DNS ATYP=3)
s5, p5, s5seen = start_socks5_proxy()
r5 = run_proxy('socks5', '127.0.0.1', p5, 'remote.internal', echo_port, payload=big)
assert r5.returncode == 0 and r5.stdout == b'SSH-2.0-MockTarget\r\n' + big
assert s5seen[0] == (3, 'remote.internal', echo_port), s5seen
s5.close()

# Test SOCKS5 with username/password auth (ok + fail)
s5a, p5a, _ = start_socks5_proxy(require_auth=('u1', 'sec!'))
r5_noauth = run_proxy('socks5', '127.0.0.1', p5a, 'remote.internal', echo_port)
assert r5_noauth.returncode != 0 and 'SOCKS5 代理需要认证' in r5_noauth.stderr.decode()
r5_bad = run_proxy('socks5', '127.0.0.1', p5a, 'remote.internal', echo_port, env={'FS_PROXY_USER': 'u1', 'FS_PROXY_PASS': 'wrong'})
assert r5_bad.returncode != 0 and 'SOCKS5 代理认证失败' in r5_bad.stderr.decode()
r5_ok = run_proxy('socks5', '127.0.0.1', p5a, 'remote.internal', echo_port, env={'FS_PROXY_USER': 'u1', 'FS_PROXY_PASS': 'sec!'})
assert r5_ok.returncode == 0 and r5_ok.stdout == b'SSH-2.0-MockTarget\r\nhello-proxy\n'
s5a.close()

# Test SOCKS5 error reply mapping (REP=5 connection refused)
s5e, p5e, _ = start_socks5_proxy(reject_rep=5)
r5e = run_proxy('socks5', '127.0.0.1', p5e, 'remote.internal', 22)
assert r5e.returncode != 0 and '目标拒绝连接' in r5e.stderr.decode()
s5e.close()

# Test SOCKS4a (remote domain)
s4, p4, s4seen = start_socks4_proxy()
r4 = run_proxy('socks4', '127.0.0.1', p4, 'remote4.internal', echo_port, env={'FS_PROXY_USER': 'me'})
assert r4.returncode == 0 and r4.stdout == b'SSH-2.0-MockTarget\r\nhello-proxy\n'
assert s4seen[0] == (4, 1, 'remote4.internal', echo_port, 'me'), s4seen
s4.close()

# Test hanging proxy times out cleanly
hang = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
hang.bind(('127.0.0.1', 0)); hang.listen(1)
hp_hang = hang.getsockname()[1]
r_to = run_proxy('http', '127.0.0.1', hp_hang, 'example.invalid', 22, env={'FS_PROXY_TIMEOUT': '1'})
hang.close()
assert r_to.returncode != 0 and '代理握手超时' in r_to.stderr.decode(), r_to.stderr.decode()

# Test connection refused reports clear error
closed = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
closed.bind(('127.0.0.1', 0)); closed_port = closed.getsockname()[1]; closed.close()
r_ref = run_proxy('socks5', '127.0.0.1', closed_port, 'example.invalid', 22)
assert r_ref.returncode != 0 and '代理连接失败' in r_ref.stderr.decode(), r_ref.stderr.decode()

echo_srv.close()
print('ALL_PROXY_OK')
PY
check "built-in _proxy tunnel handles HTTP CONNECT, SOCKS5, SOCKS4a, IPv6, auth, timeout and errors" 'grep -qx ALL_PROXY_OK "$TEST_TMP/output"'

# ---------------------------------------------------------------- 守护：改动即推送 / 即时删除 / 自动重载
if command -v fswatch >/dev/null 2>&1; then
  global_conf; rule live "$L/live" /live 'delete = true' 'exclude = runtime/**, *.pyc, /.claude'; rule keep "$L/keep" /keep
  rule partiallive "$L/partiallive" /partiallive 'delete = false' 'delete_paths = up'
  rule gitlive "$L/gitlive" /gitlive
  rule burst "$L/burst" /burst
  # 准备一个两分支的 git 仓库：切分支时 HEAD/reflog 变化必须触发全量
  git -C "$L/gitlive" init -q
  git -C "$L/gitlive" config user.email tester@example.invalid
  git -C "$L/gitlive" config user.name tester
  echo base > "$L/gitlive/a.txt"
  git -C "$L/gitlive" add -A && git -C "$L/gitlive" commit -qm base
  GIT_BASE_BRANCH="$(git -C "$L/gitlive" symbolic-ref --short HEAD)"
  git -C "$L/gitlive" checkout -qb other
  echo other > "$L/gitlive/a.txt"; echo new > "$L/gitlive/b.txt"
  git -C "$L/gitlive" add -A && git -C "$L/gitlive" commit -qm other
  git -C "$L/gitlive" checkout -q "$GIT_BASE_BRANCH"
  echo gone > "$R/live/untouched-extra.txt"
  /bin/bash "$FS" daemon > "$TEST_TMP/daemon.out" 2>&1 &
  DP=$!
  wait_for 'grep -q "监听 \[keep\]" "$TEST_TMP/daemon.out"' 50
  /bin/sleep 0.5
  : > "$RSYNC_CALLS"
  echo v1 > "$L/live/edit.txt"
  check "daemon pushes a changed file" 'wait_for "[ -f \"$R/live/edit.txt\" ]" 80'
  check "change push uses files-from (no full scan)" 'grep -q -- "--files-from" "$RSYNC_CALLS" && ! grep -q -- "--no-inc-recursive" "$RSYNC_CALLS"'
  check "change push compares checksums (same-size rewrites in one second)" 'grep -q -- "--checksum" "$RSYNC_CALLS"'
  check "daemon does not run a startup/periodic full sync" '[ -f "$R/live/untouched-extra.txt" ]'
  rm "$L/live/edit.txt"
  check "local delete is mirrored when delete = true" 'wait_for "[ ! -f \"$R/live/edit.txt\" ]" 80'
  echo k > "$L/keep/k.txt"; wait_for "[ -f \"$R/keep/k.txt\" ]" 80
  rm "$L/keep/k.txt"; /bin/sleep 2
  check "local delete is ignored when delete = false" '[ -f "$R/keep/k.txt" ]'
  mkdir -p "$L/partiallive/up" "$L/partiallive/other"
  echo f > "$L/partiallive/up/f.txt"; echo g > "$L/partiallive/other/g.txt"
  wait_for '[ -f "$R/partiallive/up/f.txt" ] && [ -f "$R/partiallive/other/g.txt" ]' 80
  rm "$L/partiallive/up/f.txt" "$L/partiallive/other/g.txt"
  check "local delete inside delete_paths is mirrored" 'wait_for "[ ! -f \"$R/partiallive/up/f.txt\" ]" 80'
  /bin/sleep 2
  check "local delete outside delete_paths is still ignored" '[ -f "$R/partiallive/other/g.txt" ]'
  mkdir -p "$L/live/runtime" "$L/live/node_modules" "$L/live/.claude"
  /bin/sleep 0.5
  : > "$RSYNC_CALLS"
  echo r > "$L/live/runtime/cache.txt"
  echo n > "$L/live/node_modules/pkg.js"
  echo c > "$L/live/.claude/local.json"
  echo p > "$L/live/temp.pyc"
  /bin/sleep 2
  check "watch_ignore and excluded paths/globs trigger zero rsync calls" \
    '[ ! -s "$RSYNC_CALLS" ] && [ ! -f "$R/live/runtime/cache.txt" ] && [ ! -f "$R/live/node_modules/pkg.js" ] && [ ! -f "$R/live/.claude/local.json" ] && [ ! -f "$R/live/temp.pyc" ]'
  echo ok > "$L/live/after.txt"
  wait_for "[ -f \"$R/live/after.txt\" ]" 80
  check "changes inside a rule-excluded dir are not pushed" '[ ! -f "$R/live/runtime/cache.txt" ]'

  # 多规则并发增量同步不应出现共享 PATDIR 的 No such file 报错
  ( echo c1 > "$L/live/conc1.txt" & echo c2 > "$L/keep/conc2.txt" & echo c3 > "$L/partiallive/conc3.txt" & wait )
  wait_for '[ -f "$R/live/conc1.txt" ] && [ -f "$R/keep/conc2.txt" ] && [ -f "$R/partiallive/conc3.txt" ]' 100
  check "concurrent multi-rule sync emits no PATDIR race errors" '! grep -q "pat\." "$TEST_TMP/daemon.out"'

  # 普通 git commit 不改动工作区，不应触发多余全量同步
  echo committed > "$L/gitlive/c.txt"
  wait_for '[ -f "$R/gitlive/c.txt" ]' 80
  : > "$RSYNC_CALLS"
  git -C "$L/gitlive" add c.txt && git -C "$L/gitlive" commit -qm "normal commit"
  /bin/sleep 3
  check "ordinary git commit does not trigger a full sync" '! grep -q -- "--no-inc-recursive" "$RSYNC_CALLS"'

  # 切分支：git 元数据变化应立即触发一次全量（不依赖逐文件事件）
  : > "$RSYNC_CALLS"
  git -C "$L/gitlive" checkout -q other
  check "switching git branch triggers a full sync" 'wait_for "grep -q -- \"--no-inc-recursive\" \"$RSYNC_CALLS\"" 200'
  check "branch switch pushes the new branch content" 'wait_content "$R/gitlive/a.txt" other 200 && [ -f "$R/gitlive/b.txt" ]'

  # 大批量写入：短时间事件数超过 burst_full 时改走全量
  : > "$RSYNC_CALLS"
  for i in $(seq 1 30); do echo "b$i" > "$L/burst/f$i.txt"; done
  check "a large batch switches to a full sync" 'wait_for "grep -q -- \"--no-inc-recursive\" \"$RSYNC_CALLS\"" 200'
  check "the batch full sync pushes every file" 'wait_for "[ -f \"$R/burst/f30.txt\" ]" 200'

  # 连续快速写入同一个文件：最终远端必须是最后一次内容
  echo race1 > "$L/live/race.txt"; /bin/sleep 0.05
  echo race2 > "$L/live/race.txt"; /bin/sleep 0.05
  echo race3 > "$L/live/race.txt"
  check "rapid successive writes converge to the last content" 'wait_content "$R/live/race.txt" race3'

  # 一次推送刚结束就立刻再写：队列可能刚好被取空，这次写入也必须被消费
  echo drain1 > "$L/live/drain.txt"
  wait_for '[ -f "$R/live/drain.txt" ]' 100
  echo drain2 > "$L/live/drain.txt"
  check "a write right after the queue drains is still consumed" 'wait_content "$R/live/drain.txt" drain2'

  # 空闲时不应产生"无变化"之外的额外运行记录（先等最后一批推送落盘）
  /bin/sleep 2
  before="$(wc -l < "$TEST_TMP/state/history.jsonl" 2>/dev/null || echo 0)"
  /bin/sleep 3
  after="$(wc -l < "$TEST_TMP/state/history.jsonl" 2>/dev/null || echo 0)"
  check "an idle daemon does not add history entries" '[ "$before" = "$after" ]'
  mkdir -p "$L/added"
  /bin/bash "$FS" rule-add added host=h user=u local="$L/added" remote=/added > /dev/null 2>&1
  mkdir -p "$R/added"
  wait_for 'grep -q "监听 \[added\]" "$TEST_TMP/daemon.out"' 100
  echo z > "$L/added/z.txt"
  check "config change is picked up without reload" 'wait_for "[ -f \"$R/added/z.txt\" ]" 100'
  /bin/bash "$FS" sync keep --bg > "$TEST_TMP/output" 2>&1
  check "sync --bg hands the full sync to the daemon" 'contains "已交给守护"'
  kill -TERM "$DP" 2>/dev/null; wait "$DP" 2>/dev/null
  /bin/sleep 1
  check "daemon exits cleanly on TERM (after a reload) without leaking fswatch" '! kill -0 "$DP" 2>/dev/null && [ ! -f "$TEST_TMP/state/daemon.pid" ] && ! pgrep -f "fswatch.*$TEST_TMP" >/dev/null'
else
  echo "# fswatch 未安装，跳过守护测试"
fi

printf '\n%d passed, %d failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
