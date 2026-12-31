#!/bin/bash
# 자율 개발 루프. 한 바퀴마다 기억 없는 새 세션(claude -p)을 연다. 대화는 이어 붙이지 않는다.
# 기억은 docs/feedback/INBOX.md, docs/STATUS.md, docs/DESIGN.md로만 이어진다.
#
#   loop/loop.sh           시작 (보통은 loop/ctl.sh on 을 쓴다)
#   loop/loop.sh --check   시작할 수 있는지만 확인
#   loop/loop.sh --usage   지금 사용량과 한도 보기 (주간 한도에 닿았으면 종료 코드 1)
#   loop/loop.sh --smoke   시험용 지시서로 읽기 전용 실행 (loop/ctl.sh test 가 쓴다)
#   touch loop/STOP        지금 바퀴를 마치고 멈추기
#
# 설정: loop/env.sh   로그: logs/<날짜>/
# macOS 기본 bash 3.2에서 돌아야 한다.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)" || exit 1
cd "$ROOT" || exit 1
. "$ROOT/loop/env.sh" || exit 1

MODE="${1:-run}"
STOP="$ROOT/loop/STOP"
LOCK="$ROOT/loop/state/lock"
ROLES="system art story sound"
child=""
kids=""
checker=""
# 스튜디오모드: 역할마다 따로 쓰는 작업 폴더 (git worktree)
WT="$(dirname "$ROOT")/.$(basename "$ROOT")-studio"

log() {
  local d="$ROOT/logs/$(date '+%Y-%m-%d')"
  mkdir -p "$d"
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$d/loop.log"
}

# 다시 시작해도 나아지지 않는 문제. launchd가 되살리지 않도록 자동 실행에서는 정상 종료로 끝낸다.
give_up() {
  log "시작하지 않음: $*"
  [ -n "${LOOP_LAUNCHD:-}" ] && exit 0
  exit 2
}

# 주석과 제목을 뺀 본문
body() { sed -e 's/<!--.*-->//g' -e '/<!--/,/-->/d' "$1" 2>/dev/null; }
has_text() { grep -v '^[[:space:]]*#' | grep -q '[^[:space:]]'; }

# 사용량을 읽어 WEEK, FIVE에 정수 %로 넣는다. /usage는 토큰을 쓰지 않는다.
read_usage() {
  local out i=0
  WEEK=""; FIVE=""
  out="$(mktemp)" || return 1
  claude -p "/usage" --no-session-persistence < /dev/null > "$out" 2>&1 &
  child=$!
  while kill -0 "$child" 2>/dev/null && [ "$i" -lt 60 ]; do sleep 1; i=$((i + 1)); done
  kill "$child" 2>/dev/null
  wait "$child" 2>/dev/null
  child=""
  WEEK="$(LC_ALL=C sed -n 's/^Current week (all models): \([0-9][0-9]*\)[.0-9]*% used.*/\1/p' "$out" | head -n 1)"
  FIVE="$(LC_ALL=C sed -n 's/^Current session: \([0-9][0-9]*\)[.0-9]*% used.*/\1/p' "$out" | head -n 1)"
  rm -f "$out"
  [ -n "$WEEK" ] && [ -n "$FIVE" ]
}
usage_text() {
  local w="한도 없음" f="한도 없음"
  [ "$LOOP_MAX_WEEKLY" -gt 0 ] && w="${LOOP_MAX_WEEKLY}%에서 끝냄"
  [ "$LOOP_MAX_SESSION" -gt 0 ] && f="${LOOP_MAX_SESSION}%에서 쉼"
  echo "주간 ${WEEK}% ($w), 5시간 ${FIVE}% ($f)"
}

# 바퀴를 시작해도 되면 0, 루프를 끝내야 하면 1. 5시간 한도에서는 풀릴 때까지 안에서 기다린다.
usage_gate() {
  local tries=0 waiting=0
  [ "$LOOP_MAX_WEEKLY" -eq 0 ] && [ "$LOOP_MAX_SESSION" -eq 0 ] && return 0
  while [ ! -e "$STOP" ]; do
    if ! read_usage; then
      # 모르는 채로 돌면 한도를 넘길 수 있다. 몇 번 더 읽어 보고 안 되면 끝낸다.
      tries=$((tries + 1))
      if [ "$tries" -ge 3 ]; then
        log "사용량을 읽지 못해 끝냅니다. 한도 없이 돌리려면 loop/env.sh의 LOOP_MAX_WEEKLY와 LOOP_MAX_SESSION을 0으로 두세요"
        return 1
      fi
      log "사용량을 읽지 못했습니다 ($tries/3). ${LOOP_USAGE_RETRY:-60}초 뒤 다시 확인합니다"
      nap "${LOOP_USAGE_RETRY:-60}"
      continue
    fi
    tries=0
    if [ "$LOOP_MAX_WEEKLY" -gt 0 ] && [ "$WEEK" -ge "$LOOP_MAX_WEEKLY" ]; then
      log "주간 사용량 한도에 닿아 끝냅니다: $(usage_text)"
      return 1
    fi
    if [ "$LOOP_MAX_SESSION" -eq 0 ] || [ "$FIVE" -lt "$LOOP_MAX_SESSION" ]; then
      log "사용량: $(usage_text)"
      return 0
    fi
    [ "$waiting" -eq 0 ] && log "5시간 사용량 한도에 닿아 풀릴 때까지 쉽니다: $(usage_text)"
    waiting=1
    nap "${LOOP_USAGE_WAIT:-600}"
  done
  return 0
}

# ③ 기본 규칙 표에서 항목 하나의 "정한 값"을 출력한다.
rule_value() {
  body loop/PROMPT.md | awk '/^## ③/{f=1;next} /^## /{f=0} f' | grep "^|[[:space:]]*${1}[[:space:]]*|" \
    | head -n 1 | cut -d'|' -f3 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

# ③ 기본 규칙 가운데 비어 있거나 "미정"인 항목을 쉼표로 이어 출력한다.
missing_rules() {
  local k v out=""
  for k in "퀄리티" "장르" "출시플랫폼" "판매방식" "게임 설명" "루프 작동방식"; do
    v="$(rule_value "$k")"
    case "$v" in ''|'-'|'미정'|'(미정)') out="${out}, ${k}" ;; esac
  done
  printf '%s' "${out#, }"
}

# 검사 명령(loop/check.sh)이 적혀 있으면 0
has_check() { grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' -e '^[[:space:]]*set ' loop/check.sh 2>/dev/null | grep -q .; }

# 퀄리티 수준: 1 단순실행, 2 개인용(그 밖의 답도), 3 상업용
quality() {
  case "$(rule_value "퀄리티")" in *상업*) echo 3 ;; *단순*) echo 1 ;; *) echo 2 ;; esac
}

# 스튜디오모드 -------------------------------------------------------------
conf_value() { sed -n "s/^${1}=//p" loop/studio.conf 2>/dev/null | head -n 1 | sed 's/[[:space:]]*$//'; }
role_name() {
  case "$1" in
    chief) echo "치프" ;; system) echo "시스템" ;; art) echo "아트" ;; story) echo "스토리" ;; sound) echo "사운드" ;;
  esac
}
active_roles() {
  local r
  for r in $ROLES; do [ "$(conf_value "$r")" = "on" ] && echo "$r"; done
  return 0
}
check_studio() {
  local design r n=0
  [ -f loop/studio.conf ] || { echo "loop/studio.conf가 없습니다."; return 1; }
  design="$(conf_value design)"
  case "$design" in
    ''|/*|*..*|*[,\(\)*]*) echo "loop/studio.conf의 design은 프로젝트 안의 문서 경로여야 합니다: '$design'"; return 1 ;;
  esac
  body "$design" | has_text || { echo "게임디자인 최종안이 비어 있습니다: $design"; return 1; }
  [ "$(conf_value design_final)" = "yes" ] || { echo "게임디자인 최종안이 확정되지 않았습니다 (loop/studio.conf의 design_final)."; return 1; }
  [ "$(conf_value first_build)" = "done" ] || { echo "첫 빌드가 없습니다 (loop/studio.conf의 first_build)."; return 1; }
  [ -f loop/agents/chief.md ] && [ -f loop/agents/sub.md ] || { echo "loop/agents/의 지시서가 없습니다."; return 1; }
  for r in $ROLES; do
    case "$(conf_value "$r")" in
      on) n=$((n + 1)) ;;
      off) continue ;;
      *) echo "loop/studio.conf의 ${r}은 on 또는 off여야 합니다."; return 1 ;;
    esac
    [ -f "loop/agents/$r.md" ] || { echo "지시서가 없습니다: loop/agents/$r.md"; return 1; }
    body "docs/studio/briefs/$r.md" | has_text || { echo "역할 문서가 비어 있습니다: docs/studio/briefs/$r.md"; return 1; }
  done
  [ "$n" -gt 0 ] || { echo "켜져 있는 서브에이전트가 없습니다 (loop/studio.conf)."; return 1; }
  has_check || { echo "loop/check.sh에 빌드와 테스트 명령이 없습니다. 합치기 전에 검사할 명령을 적으세요."; return 1; }
  # 서브에이전트는 각자의 작업 폴더에서 커밋된 파일만 본다.
  [ -z "$(git status --porcelain -- .gitignore loop/PROMPT.md loop/agents loop/studio.conf loop/check.sh docs/studio/briefs "$design" 2>&1)" ] || {
    echo "루프 지시서나 기획 문서에 커밋하지 않은 변경이 있습니다. loop/, docs/studio/, ${design}을 커밋하세요."; return 1; }
}

# 최종안, 역할 문서, 설정이 세션 중에 바뀌면 되돌린다. 바뀐 판은 logs/에 남긴다.
guarded() { conf_value design; echo docs/studio/briefs; echo loop/studio.conf; echo loop/agents; echo loop/check.sh; }
guard_save() {
  local p g="$ROOT/loop/state/guard"
  rm -rf "$g"; mkdir -p "$g"
  guarded > "$g/list"
  git rev-parse HEAD > "$g/head" 2>/dev/null
  while read -r p; do
    [ -e "$p" ] || continue
    mkdir -p "$g/files/$(dirname "$p")" && cp -Rp "$p" "$g/files/$p"
  done < "$g/list"
}
guard_check() {
  local p g="$ROOT/loop/state/guard" keep changed=0
  keep="$ROOT/logs/$(date '+%Y-%m-%d')/reverted-$(date '+%H%M%S')-$1"
  while read -r p; do
    [ -e "$p" ] || [ -e "$g/files/$p" ] || continue
    diff -r "$p" "$g/files/$p" >/dev/null 2>&1 && continue
    changed=1
    log "$(role_name "$1") 에이전트가 고칠 수 없는 문서를 바꿔 되돌립니다: $p"
    if [ -e "$p" ]; then mkdir -p "$keep/$(dirname "$p")"; mv "$p" "$keep/$p"; fi
    if [ -e "$g/files/$p" ]; then mkdir -p "$(dirname "$p")"; cp -Rp "$g/files/$p" "$p"; fi
    # 바뀐 판이 커밋까지 됐으면 되돌린 판도 커밋한다.
    if [ "$(git rev-parse HEAD 2>/dev/null)" != "$(cat "$g/head")" ] && ! git diff --quiet "$(cat "$g/head")" HEAD -- "$p" 2>/dev/null; then
      git add -A -- "$p" && git commit -q -m "고칠 수 없는 문서를 되돌림: $p" -- "$p" >/dev/null 2>&1
    fi
  done < "$g/list"
  return "$changed"
}

check_ready() {
  local v missing
  for v in "$LOOP_MAX_WEEKLY" "$LOOP_MAX_SESSION"; do
    case "$v" in ''|*[!0-9]*) echo "loop/env.sh의 사용량 한도는 0~100의 정수여야 합니다: '$v'"; return 1 ;; esac
    [ "$v" -le 100 ] || { echo "loop/env.sh의 사용량 한도는 0~100의 정수여야 합니다: '$v'"; return 1; }
  done
  command -v claude >/dev/null 2>&1 || { echo "claude 실행 파일을 찾지 못했습니다. PATH=$PATH"; return 1; }
  body loop/PROMPT.md | awk '/^## ①/{f=1;next} /^## /{f=0} f' | has_text || {
    echo "loop/PROMPT.md의 ① 합격 기준이 비어 있습니다."; return 1; }
  missing="$(missing_rules)"
  [ -z "$missing" ] || {
    echo "loop/PROMPT.md의 ③ 기본 규칙이 정해지지 않았습니다: ${missing}"; return 1; }
  case "$(rule_value "루프 작동방식")" in
    에이전트모드|스튜디오모드) ;;
    *) echo "loop/PROMPT.md의 루프 작동방식은 에이전트모드 또는 스튜디오모드여야 합니다."; return 1 ;;
  esac
  if [ "$(rule_value "루프 작동방식")" = "스튜디오모드" ]; then check_studio; return $?; fi
  local f
  for f in docs/DESIGN.md docs/STATUS.md docs/feedback/INBOX.md; do
    body "$f" | has_text && return 0
  done
  echo "docs/DESIGN.md, docs/STATUS.md, docs/feedback/INBOX.md가 모두 비어 있어 할 일을 알 수 없습니다."
  return 1
}

case "$MODE" in
  --check) check_ready && echo "시작할 수 있습니다."; exit $? ;;
  --usage)
    read_usage || { echo "사용량을 읽지 못했습니다."; exit 2; }
    usage_text
    [ "$LOOP_MAX_WEEKLY" -gt 0 ] && [ "$WEEK" -ge "$LOOP_MAX_WEEKLY" ] && exit 1
    exit 0 ;;
  --probe) # launchd 환경에서 폴더, git, 로그인이 되는지 확인한다 (ctl.sh probe)
    ls "$ROOT/docs" >/dev/null && git status --short >/dev/null || exit 1
    claude auth status 2>/dev/null | grep -q '"loggedIn": *true' || { echo "claude 로그인을 확인하지 못했습니다."; exit 1; }
    echo "PROBE OK"; exit 0 ;;
  run|--smoke) ;;
  *) echo "모르는 옵션: $MODE"; exit 2 ;;
esac

if [ -e "$STOP" ]; then
  log "loop/STOP이 있어 시작하지 않습니다. 켜려면: loop/ctl.sh on"
  exit 0
fi
if [ "$MODE" = "run" ]; then
  why="$(check_ready)" || give_up "$why"
else
  command -v claude >/dev/null 2>&1 || give_up "claude 실행 파일을 찾지 못했습니다."
fi

# 두 개가 동시에 돌지 않게 한다. 비정상 종료로 남은 잠금은 정리한다.
mkdir -p "$ROOT/loop/state"
if ! mkdir "$LOCK" 2>/dev/null; then
  old="$(cat "$LOCK/pid" 2>/dev/null)"
  if [ -n "$old" ] && ps -o command= -p "$old" 2>/dev/null | grep -q 'loop\.sh'; then
    give_up "이미 루프가 돌고 있습니다 (pid $old)."
  fi
  mkdir -p "$LOCK"
fi
echo $$ > "$LOCK/pid"
trap 'rm -f "$LOCK/pid"; rmdir "$LOCK" 2>/dev/null' EXIT
trap 'log "중단 신호를 받아 끝냅니다"; [ -n "$child" ] && kill -TERM "$child" 2>/dev/null; for k in $kids; do kill -TERM "$k" 2>/dev/null; done; [ -n "$checker" ] && kill -TERM -- "-$checker" 2>/dev/null; exit 143' INT TERM HUP

# 목록 파일(한 줄에 하나, # 주석)을 쉼표로 잇는다.
read_list() { grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$1" | paste -sd, -; }

# STOP이 생기면 바로 깨어난다.
nap() {
  local left="$1"
  while [ "$left" -gt 0 ] && [ ! -e "$STOP" ]; do sleep 1; left=$((left - 1)); done
}

# 세션 하나에는 에이전트 1명만 일한다. 스튜디오모드에서는 최종안, 역할 문서, 설정도 막는다.
blocked_tools() {
  local l role="${1:-}"
  l="$(read_list loop/disallowed-tools.txt)"
  l="${l:+${l},}Agent,Edit(loop/check.sh),Edit(loop/studio.conf),Edit(loop/agents/**)"
  [ -n "$role" ] && l="${l},Edit($(conf_value design)),Edit(docs/studio/briefs/**)"
  [ -n "$role" ] && [ "$role" != "chief" ] && l="${l},Bash(touch loop/STOP)"
  printf '%s' "$l"
}

run_session() {
  local logf="$1" sid="$2" role="${3:-}" waited=0 rc
  local args model="" ask="loop/PROMPT.md 를 읽고 그 지시대로 한 바퀴만 일해라.${TASK:+ $TASK}"
  [ -n "$role" ] && ask="너는 스튜디오의 $(role_name "$role") 에이전트다. loop/agents/${role}.md 를 읽고 ${TASK:-그 지시대로 한 바퀴만 일해라.}"
  if [ "$MODE" = "--smoke" ]; then
    args=(-p "loop/PROMPT.smoke.md 를 읽고 그대로 해라." --max-turns 15
      --allowedTools "Read,Glob,Grep"
      --disallowedTools "Edit,Write,NotebookEdit,Bash,Agent,WebFetch,WebSearch")
  elif [ -n "${PLAN:-}" ]; then
    args=(-p "$ask" --max-turns 30
      --allowedTools "Read,Glob,Grep"
      --disallowedTools "Edit,Write,NotebookEdit,Bash,Agent,WebFetch,WebSearch")
  else
    args=(-p "$ask" --max-turns "$LOOP_MAX_TURNS"
      --permission-mode acceptEdits
      --allowedTools "$(read_list loop/allowed-tools.txt)${role:+,Bash(git merge:*)},Bash(bash loop/check.sh)"
      --disallowedTools "$(blocked_tools "$role")")
  fi
  args+=(--session-id "$sid")
  [ -n "$role" ] && model="$(conf_value "model_$role")"
  model="${model:-$LOOP_MODEL}"
  [ -n "$model" ] && args+=(--model "$model")

  ( cd "${WORKDIR:-$ROOT}" && exec claude "${args[@]}" ) < /dev/null > "$logf" 2>&1 &
  child=$!
  while kill -0 "$child" 2>/dev/null; do
    if [ "$waited" -ge "$LOOP_TIMEOUT" ]; then
      kill -TERM "$child" 2>/dev/null; sleep 5; kill -9 "$child" 2>/dev/null
      wait "$child" 2>/dev/null
      child=""
      return 124
    fi
    sleep 1
    waited=$((waited + 1))
  done
  wait "$child"; rc=$?
  child=""
  return "$rc"
}

last_line() { grep -v -e '^[[:space:]]*$' -e '^```' "$1" | tail -n 1; }

# 실패가 이어지면 쉬는 시간을 두 배씩 늘린다.
cool_down() {
  local wait_s=60 i
  fails=$((fails + 1))
  for ((i = 1; i < fails && wait_s < LOOP_BACKOFF_MAX; i++)); do wait_s=$((wait_s * 2)); done
  [ "$wait_s" -gt "$LOOP_BACKOFF_MAX" ] && wait_s="$LOOP_BACKOFF_MAX"
  log "연속 실패 ${fails}회. ${wait_s}초 쉬고 다시 시작합니다"
  nap "$wait_s"
}

# run_check <폴더> <로그>: 그 폴더에서 loop/check.sh를 돌린다. 시간을 넘기면 끊고 124.
run_check() {
  local waited=0 rc
  set -m   # 검사가 띄운 프로그램까지 한꺼번에 끝낼 수 있게 묶는다
  ( cd "$1" && exec bash "$ROOT/loop/check.sh" ) < /dev/null > "$2" 2>&1 &
  checker=$!
  set +m
  while kill -0 "$checker" 2>/dev/null; do
    if [ "$waited" -ge "${LOOP_CHECK_TIMEOUT:-900}" ]; then
      kill -TERM -- "-$checker" 2>/dev/null; sleep 2; kill -9 -- "-$checker" 2>/dev/null
      wait "$checker" 2>/dev/null; checker=""
      echo "검사가 ${LOOP_CHECK_TIMEOUT:-900}초를 넘겨 끊었습니다." >> "$2"
      return 124
    fi
    sleep 1; waited=$((waited + 1))
  done
  wait "$checker"; rc=$?; checker=""
  return "$rc"
}

# 다음 바퀴의 지시에 넣을 로그 끝부분
excerpt() { tail -n 30 "$1" | cut -c1-300 | iconv -f UTF-8 -t UTF-8 -c 2>/dev/null; }

# keep_shots <작업 폴더> <이름> [기준 파일]: logs/shots/의 스크린샷을 날짜 폴더로 옮기고 새 위치를 출력한다.
# 기준 파일을 주면 그보다 나중에 저장된 것만 옮긴다. 전부터 있던 스크린샷은 그 자리에 둔다.
keep_shots() {
  local f d to
  d="logs/$(date '+%Y-%m-%d')/shots-$(date '+%H%M%S')-$2"
  for f in "$1"/logs/shots/*; do
    [ -f "$f" ] || continue
    [ -z "${3:-}" ] || [ "$f" -nt "$3" ] || continue
    mkdir -p "$ROOT/$d"
    to="$d/$(basename "$f" | sed 's/[][ ()]/_/g')"
    mv "$f" "$ROOT/$to" && echo "$to"
  done
}

# 에이전트모드: 바퀴가 남긴 것을 확인한다. 검사에 실패하면 다음 바퀴가 그것부터 고친다.
verify_round() {
  local n shots lf="${logf%.log}-check.log"
  n="$(git rev-list --count "$1..HEAD" 2>/dev/null)"
  [ "${n:-0}" -gt 0 ] || log "커밋이 없어 끝난 일로 치지 않습니다"
  shots="$(keep_shots "$ROOT" "$round" "$STATE/round.start")"
  [ -n "$shots" ] && log "스크린샷: $(echo "$shots" | tr '\n' ' ')"
  has_check || return 0
  if run_check "$ROOT" "$lf"; then rm -f "$STATE/agent.fix"; log "검사 통과"
  else
    log "검사 실패. 다음 바퀴가 먼저 고칩니다 (${lf#"$ROOT"/})"
    echo "지난 바퀴 뒤의 검사(bash loop/check.sh)가 실패했다. 다른 일보다 먼저 고쳐라. 출력의 끝부분: $(excerpt "$lf")" > "$STATE/agent.fix"
  fi
}

# 세션 하나를 돌린다. $1은 스튜디오모드의 역할. 결과는 rc와 logf에 남는다.
one_round() {
  local role="${1:-}" who="" dir sid
  [ -n "$role" ] && who=" $(role_name "$role")"
  dir="$ROOT/logs/$(date '+%Y-%m-%d')"
  mkdir -p "$dir"
  logf="$dir/$(date '+%H%M%S')-${round}${role:+-$role}.log"
  sid="$(uuidgen | tr 'A-Z' 'a-z')"
  log "바퀴 ${round}${who} 시작 (새 세션 $sid, ${logf#"$ROOT"/})"
  run_session "$logf" "$sid" "$role"
  rc=$?
  log "바퀴 ${round}${who} 끝 (종료 코드 $rc): $(last_line "$logf")"
  [ -n "$role" ] && guard_check "$role"

  if [ "$rc" -eq 0 ]; then
    fails=0
    nap "$LOOP_PAUSE"
  elif grep -q 'Reached max turns' "$logf"; then
    # 일이 길었을 뿐 고장이 아니다. 다음 바퀴가 커밋과 진행 기록을 보고 이어받는다.
    log "최대 턴 수에 닿아 끊겼습니다. 다음 바퀴가 이어받습니다"
    fails=0
    nap "$LOOP_PAUSE"
  else
    # 사용량 한도나 로그인 문제로 바로 실패할 때 빠르게 반복하지 않는다.
    [ "$MODE" = "--smoke" ] && { log "시험 실패"; exit 1; }
    cool_down
  fi
}

# 역할의 작업 폴더를 만들고, 본 폴더의 최신 커밋을 합친다.
wt_sync() {
  local r="$1" w="$WT/$1" head
  rm -f "$STATE/$r.conflict"
  if [ ! -e "$w/.git" ]; then
    git worktree prune; mkdir -p "$WT"
    if git show-ref -q --verify "refs/heads/dev-loop/$r"; then git worktree add "$w" "dev-loop/$r" >/dev/null 2>&1
    else git worktree add -b "dev-loop/$r" "$w" HEAD >/dev/null 2>&1; fi
    [ -e "$w/.git" ] || { log "$(role_name "$r") 작업 폴더를 만들지 못했습니다: $w"; return 1; }
  fi
  head="$(git rev-parse HEAD)"
  if git -C "$w" rev-parse -q --verify MERGE_HEAD >/dev/null; then
    echo "$head" > "$STATE/$r.conflict"   # 지난 바퀴가 풀다 만 충돌은 이어서 풀게 둔다
  elif ! git -C "$w" merge -q --no-edit "$head" >/dev/null 2>&1; then
    git -C "$w" merge --abort 2>/dev/null
    echo "$head" > "$STATE/$r.conflict"
  fi
  return 0
}

# 작업 폴더에서 최종안, 역할 문서, 설정이 바뀌었으면 본 폴더의 판으로 되돌린다.
wt_guard() {
  local r="$1" w="$WT/$1" p f base keep
  base="$(git rev-parse HEAD)"
  keep="$ROOT/logs/$(date '+%Y-%m-%d')/reverted-$(date '+%H%M%S')-$r"
  guarded | while read -r p; do
    git -C "$w" add -A -- "$p" 2>/dev/null
    git -C "$w" -c core.quotePath=false diff --cached --name-only "$base" -- "$p" | while read -r f; do
      log "$(role_name "$r") 에이전트가 고칠 수 없는 문서를 바꿔 되돌립니다: $f"
      if [ -e "$w/$f" ]; then mkdir -p "$keep/$(dirname "$f")"; cp -p "$w/$f" "$keep/$f"; fi
      if git cat-file -e "$base:$f" 2>/dev/null; then git -C "$w" checkout -q "$base" -- "$f"
      else git -C "$w" rm -qf -- "$f"; fi
      git -C "$w" diff --quiet HEAD -- "$f" 2>/dev/null ||
        git -C "$w" commit -q -m "고칠 수 없는 문서를 되돌림: $f" -- "$f" >/dev/null 2>&1
    done
  done
}

# 두 커밋의 차이가 기록 문서와 루프 파일뿐이면 0 (검사를 다시 하지 않아도 된다)
same_code() {
  [ -n "$1" ] && git diff --quiet "$1" "$2" -- . ':(exclude)docs/studio' ':(exclude)docs/feedback' ':(exclude)loop' 2>/dev/null
}

# 검사 전용 작업 폴더를 본 폴더의 최신 커밋으로 맞춘다. 설치된 라이브러리처럼 git이 무시하는 파일은 남긴다.
check_tree() {
  local w="$WT/check"
  if [ ! -e "$w/.git" ]; then
    git worktree prune; mkdir -p "$WT"
    git worktree add --detach "$w" HEAD >/dev/null 2>&1 || { log "검사 폴더를 만들지 못했습니다: $w"; return 1; }
  fi
  git -C "$w" merge --abort 2>/dev/null
  git -C "$w" checkout -q -f --detach "$(git rev-parse HEAD)" 2>/dev/null && git -C "$w" clean -fdq
}

# 본 폴더가 이미 검사에 실패하는 상태면 시스템(꺼져 있으면 첫 역할)에게 먼저 고치게 한다.
check_base() {
  local head r lf
  head="$(git rev-parse HEAD)"
  same_code "$(cat "$STATE/check.ok" 2>/dev/null)" "$head" && return 0
  check_tree || return 0
  lf="$ROOT/logs/$(date '+%Y-%m-%d')/$(date '+%H%M%S')-${round}-check-base.log"
  mkdir -p "$(dirname "$lf")"
  if run_check "$WT/check" "$lf"; then echo "$head" > "$STATE/check.ok"; return 0; fi
  r="${1%% *}"; case " $1 " in *" system "*) r="system" ;; esac
  log "본 폴더가 이미 검사에 실패합니다. $(role_name "$r")이(가) 먼저 고칩니다 (${lf#"$ROOT"/})"
  echo "본 폴더가 이미 검사에 실패한다. 다른 일보다 먼저 bash loop/check.sh 가 통과하게 고쳐라. 출력의 끝부분: $(excerpt "$lf")" > "$STATE/$r.fix"
  { echo "사이클을 시작할 때 본 폴더가 이미 검사에 실패했다. $(role_name "$r")에게 먼저 고치게 했다."; excerpt "$lf"; } > "$STATE/cycle/check-base.md"
}

# hold <역할> <이유> <다음 바퀴에 줄 지시> [다시 시도]: 본 폴더에 넣지 않고 미룬다.
hold() {
  WHY="$2"
  log "$(role_name "$1") 작업을 합치지 않았습니다: $2"
  if [ -n "$3" ]; then echo "$3" > "$STATE/$1.fix"; fi
  rm -f "$STATE/$1.retry"
  if [ -n "${4:-}" ]; then git rev-parse HEAD > "$STATE/$1.retry"; fi
  return 1
}

# 역할의 커밋을 검사 폴더에서 먼저 합쳐 검사하고, 통과한 것만 본 폴더에 넣는다. 결과는 WHY에 남긴다.
land() {
  local r="$1" w="$WT/check" lf sha
  if git merge-base --is-ancestor "dev-loop/$r" HEAD 2>/dev/null; then
    WHY="합칠 것 없음"; rm -f "$STATE/$r.retry"; return 0
  fi
  if git rev-parse -q --verify MERGE_HEAD >/dev/null; then
    hold "$r" "본 폴더에 끝나지 않은 병합이 있음" "" again; return 1
  fi
  check_tree || { hold "$r" "검사 폴더를 준비하지 못함" "" again; return 1; }
  if ! git -C "$w" merge -q --no-ff --no-edit -m "스튜디오: $(role_name "$r") 작업 합치기" "dev-loop/$r" >/dev/null 2>&1; then
    git -C "$w" merge --abort 2>/dev/null
    hold "$r" "본 폴더와 겹침. 다음 바퀴에 이 역할이 푼다" ""; return 1
  fi
  sha="$(git -C "$w" rev-parse HEAD)"
  lf="$ROOT/logs/$(date '+%Y-%m-%d')/$(date '+%H%M%S')-${round}-${r}-check.log"
  mkdir -p "$(dirname "$lf")"
  if ! run_check "$w" "$lf"; then
    hold "$r" "합친 결과가 검사에 실패함 (${lf#"$ROOT"/})" "지난 작업은 본 폴더와 합친 뒤 검사(bash loop/check.sh)에 실패해 아직 들어가지 않았다. 다른 일보다 먼저 고쳐라. 출력의 끝부분: $(excerpt "$lf")" again
    return 1
  fi
  if ! git merge -q --ff-only "$sha" >/dev/null 2>&1; then
    hold "$r" "본 폴더에 커밋하지 않은 변경이 있거나 그사이 바뀜" "" again; return 1
  fi
  echo "$sha" > "$STATE/check.ok"
  rm -f "$STATE/$r.fix" "$STATE/$r.retry"
  WHY="합침 (검사 통과)"
}

# 상업용: 합치기 전에 치프가 변경 내용을 검토한다. 통과한 커밋은 다시 검토하지 않는다.
review() {
  local r sha need="" out="$STATE/cycle" keep v
  for r in "$@"; do
    sha="$(git rev-parse -q --verify "dev-loop/$r")" || continue
    git merge-base --is-ancestor "$sha" HEAD && continue
    [ "$(cat "$STATE/$r.reviewed" 2>/dev/null)" = "$sha" ] && continue
    git diff -U10 "HEAD...dev-loop/$r" > "$out/review-$r.diff"
    rm -f "$STATE/$r.verdict"; need="$need $r"
  done
  [ -n "$need" ] || return 0
  usage_gate || exit 0
  [ -e "$STOP" ] && return 0
  keep="$ROOT/logs/$(date '+%Y-%m-%d')"; mkdir -p "$keep"
  keep="$keep/$(date '+%H%M%S')-${round}-chief-review.log"
  log "바퀴 ${round} 치프 검토 시작:$need (${keep#"$ROOT"/})"
  PLAN=1; TASK="'검토하기'만 해라. 검토할 역할:$need."
  if run_session "$keep" "$(uuidgen | tr 'A-Z' 'a-z')" chief; then
    for r in $need; do
      v="$(sed -e 's/[*`]//g' -e "s/판정 *$(role_name "$r")/판정 $r/" "$keep" | sed -n "s/^[[:space:]-]*판정 *$r:[[:space:]]*//p" | tail -n 1)"
      [ -n "$v" ] && echo "$v" > "$STATE/$r.verdict"
      case "$v" in 통과*) git rev-parse "dev-loop/$r" > "$STATE/$r.reviewed" ;; esac
    done
  fi
  PLAN=""; TASK=""
  log "바퀴 ${round} 치프 검토 끝: $(last_line "$keep")"
}

# land_stage <역할...>: 한 단계가 끝난 역할들의 작업을 검토, 검사, 합치기 순서로 처리한다.
# 넣지 못한 역할은 HELD에 더하고, 루프가 직접 확인한 사실을 보고에 붙인다.
land_stage() {
  local r f n files dirty shots v out="$STATE/cycle"
  for r in "$@"; do
    [ -e "$WT/$r/.git" ] || continue
    git -C "$WT/$r" rev-parse -q --verify MERGE_HEAD >/dev/null || wt_guard "$r"
  done
  [ "$(quality)" -eq 3 ] && review "$@"
  for r in "$@"; do
    f="$out/$r.md"; WHY=""
    if [ ! -e "$WT/$r/.git" ]; then
      HELD="$HELD $(role_name "$r")"; echo "작업 폴더를 만들지 못해 일하지 못했다." >> "$f"; continue
    fi
    n="$(git rev-list --count "$(cat "$STATE/$r.before" 2>/dev/null)..dev-loop/$r" "^HEAD" 2>/dev/null)"; n="${n:-0}"
    files="$(git diff --name-only "HEAD...dev-loop/$r" 2>/dev/null | wc -l | tr -d ' ')"
    dirty="$(git -C "$WT/$r" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
    v="$(cat "$STATE/$r.verdict" 2>/dev/null)"
    if [ "$(quality)" -eq 3 ] && ! git merge-base --is-ancestor "dev-loop/$r" HEAD &&
       [ "$(cat "$STATE/$r.reviewed" 2>/dev/null)" != "$(git rev-parse "dev-loop/$r")" ]; then
      if [ -n "$v" ]; then hold "$r" "검토에서 고칠 점이 나옴: $v" "지난 작업은 치프의 검토를 통과하지 못해 아직 들어가지 않았다. 다른 일보다 먼저 고쳐라. 검토 의견: $v"
      else hold "$r" "검토를 끝내지 못함" "" again; fi
    else
      land "$r"
    fi || HELD="$HELD $(role_name "$r")"
    shots="$(keep_shots "$WT/$r" "${round}-$r")"
    [ -n "$shots" ] && echo "$shots" | sed "s/^/$r /" >> "$out/shots.txt"
    {
      echo; echo "## 루프가 확인한 것"
      if [ "$n" -gt 0 ]; then echo "- 이번 바퀴의 커밋: ${n}개 (합칠 파일 ${files}개)"
      else echo "- 이번 바퀴의 커밋: 없음. 끝난 일로 치지 않는다"; fi
      [ "$dirty" -gt 0 ] && echo "- 커밋하지 않고 남긴 파일: ${dirty}개"
      echo "- 합치기: $WHY"
      echo "- 스크린샷: $(if [ -n "$shots" ]; then echo "$shots" | tr '\n' ' '; else echo "없음"; fi)"
    } >> "$f"
  done
}

# 지난 사이클에 남의 탓이나 사정으로 못 합친 작업은, 그 뒤 본 폴더가 바뀌었으면 다시 시도한다.
land_retry() {
  local r
  for r in "$@"; do
    [ -e "$STATE/$r.retry" ] && [ -e "$WT/$r/.git" ] || continue
    [ -s "$STATE/$r.fix" ] && same_code "$(cat "$STATE/$r.retry")" HEAD && continue
    if [ "$(quality)" -eq 3 ] && [ "$(cat "$STATE/$r.reviewed" 2>/dev/null)" != "$(git rev-parse "dev-loop/$r")" ]; then continue; fi
    land "$r" && log "미뤄 둔 $(role_name "$r") 작업을 합쳤습니다"
  done
}

# 공통 이름·수치 목록(docs/studio/shared/)에서 두 역할이 함께 정한 이름을 찾는다.
shared_clash() {
  local r
  for r in $ROLES; do
    sed -n 's/^|[[:space:]]*\([^|]*[^|[:space:]]\)[[:space:]]*|.*/\1/p' "docs/studio/shared/$r.md" 2>/dev/null |
      grep -v -e '^-*$' -e '^:*-*:*$' -e '^이름$' | LC_ALL=C sort -u
  done | LC_ALL=C sort | LC_ALL=C uniq -d
}

# run_parallel <plan|work> <역할...>: 여러 서브에이전트를 동시에 돌리고 모두 끝날 때까지 기다린다.
run_parallel() {
  local kind="$1" r lf dir rc any=1 name="작업"
  shift
  [ "$kind" = "plan" ] && name="작업 전 확인"
  dir="$ROOT/logs/$(date '+%Y-%m-%d')"
  mkdir -p "$dir"
  kids=""
  for r in "$@"; do
    lf="$dir/$(date '+%H%M%S')-${round}-${r}-${kind}.log"
    echo "$lf" > "$STATE/$r.log"; rm -f "$STATE/$r.rc"
    log "바퀴 ${round} $(role_name "$r") ${name} 시작 (${lf#"$ROOT"/})"
    (
      trap - EXIT
      trap '[ -n "$child" ] && kill -TERM "$child" 2>/dev/null; exit 143' INT TERM HUP
      WORKDIR="$WT/$r"
      if [ "$kind" = "plan" ]; then
        PLAN=1; TASK="'작업 전 확인'만 해라. 아직 작업하지 마라."
        [ -s "$STATE/$r.fix" ] && TASK="${TASK} 이번에 할 일은 아래를 고치는 것이다. $(cat "$STATE/$r.fix")"
      else
        TASK="그 지시대로 한 바퀴만 일해라. 이번 사이클의 순서: ${ORDER}."
        [ -n "$HELD" ] && TASK="${TASK} 앞 순서에서 아직 본 폴더에 들어오지 못한 역할:${HELD}. 그 결과가 있어야 하는 일은 하지 말고 다른 일을 해라."
        [ -s "$STATE/$r.fix" ] && TASK="${TASK} $(cat "$STATE/$r.fix")"
        [ -e "$STATE/$r.conflict" ] && TASK="${TASK} 먼저 git merge $(cat "$STATE/$r.conflict") 로 본 폴더의 변경을 합치고, 겹친 부분을 풀어 커밋해라."
      fi
      run_session "$lf" "$(uuidgen | tr 'A-Z' 'a-z')" "$r"
      echo "$?" > "$STATE/$r.rc"
    ) &
    kids="$kids $!"
  done
  wait $kids
  kids=""
  for r in "$@"; do
    lf="$(cat "$STATE/$r.log")"; rc="$(cat "$STATE/$r.rc" 2>/dev/null)"; rc="${rc:-1}"
    log "바퀴 ${round} $(role_name "$r") ${name} 끝 (종료 코드 $rc): $(last_line "$lf")"
    if [ "$rc" -eq 0 ] || grep -q 'Reached max turns' "$lf"; then any=0; fi
  done
  if [ "$any" -eq 0 ]; then fails=0; nap "$LOOP_PAUSE"; else cool_down; fi
}

# 작업 전 확인에서 겹치는 일이 있거나 합격 기준이 없다고 했거나, 확인을 못 했으면 0
has_overlap() {
  local v
  v="$(sed 's/[*`]//g' "$1" 2>/dev/null | sed -n 's/^[[:space:]-]*합격 기준:[[:space:]]*//p' | tail -n 1)"
  case "$v" in 없음*) return 0 ;; esac
  v="$(sed 's/[*`]//g' "$1" 2>/dev/null | sed -n 's/^[[:space:]-]*중복:[[:space:]]*//p' | tail -n 1)"
  case "$v" in 없음*) return 1 ;; esac
  return 0
}

# 치프의 마지막 "순서:" 줄을 "story>art+system>sound" 꼴로 읽는다. 빠진 역할은 맨 뒤에 붙인다.
read_order() {
  local line stage r part out="" seen=" " active=" $2 "
  line="$(sed 's/[*`]//g' "$1" | sed -n 's/.*순서:[[:space:]]*//p' | tail -n 1 |
    sed -e 's/시스템/system/g' -e 's/아트/art/g' -e 's/스토리/story/g' -e 's/사운드/sound/g' -e 's/→/>/g' | LC_ALL=C tr -cd 'a-z>+')"
  for stage in $(echo "$line" | tr '>' ' ') $DEFAULT_ORDER; do
    part=""
    for r in $(echo "$stage" | tr '+' ' '); do
      case "$active" in *" $r "*) ;; *) continue ;; esac
      case "$seen" in *" $r "*) continue ;; esac
      seen="$seen$r "; part="${part:+$part+}$r"
    done
    [ -n "$part" ] && out="${out:+$out>}$part"
  done
  echo "$out"
}

# 진행 기록의 "다음에 할 것"에 끝나지 않은 일이 있으면 0. 기록이나 그 절이 없으면 알 수 없으므로 0으로 본다.
has_todo() {
  local f="docs/studio/status/$1.md"
  body "$f" | grep -q '^#.*다음에 할 것' || return 0
  body "$f" | awk '
    /^#/ { match($0, /^#+/); if ($0 ~ /다음에 할 것/) f = RLENGTH; else if (RLENGTH <= f) f = 0; done = -1; next }
    !f || /^[ \t]*$/ { next }
    { match($0, /^[ \t]*/); n = RLENGTH }
    done >= 0 && n > done { next }          # 끝난 일에 딸린 합격 기준
    { done = -1 }
    /^[ \t]*[-*] \[[xX]\]/ { done = n; next }
    { sub(/^[ \t]*([-*]|[0-9]+\.)?[ \t]*(\[ \])?[ \t]*/, ""); sub(/[ \t]+$/, "") }
    /^[(]?(할 일(이)? ?)?(없음|없다|없습니다)[.]?[)]?([ ]*[(:,].*)?$/ || /^-*$/ { next }
    { found = 1 }
    END { exit !found }'
}

# 의견 수집 중인 수정 요청에 이 역할의 의견이 아직 없으면 0
needs_opinion() {
  local q
  for q in docs/studio/requests/*.md; do
    [ -f "$q" ] || continue
    sed 's/[*`]//g' "$q" | grep -q '^[[:space:]-]*상태:[[:space:]]*의견 수집' || continue
    sed 's/[*`]//g' "$q" | grep -q "^[[:space:]]*-[[:space:]]*$(role_name "$1"):[[:space:]]*[^[:space:]]" || return 0
  done
  return 1
}

# 이 역할이 이번 사이클에 할 일: work(작업), opinion(의견만), 없으면 빈 줄. 세션을 열지 않고 파일만 본다.
role_need() {
  local r="$1"
  if git show-ref -q --verify "refs/heads/dev-loop/$r" && ! git merge-base --is-ancestor "dev-loop/$r" HEAD; then
    echo work; return   # 아직 본 폴더에 넣지 못한 작업이 있다
  fi
  if [ -s "$STATE/$r.fix" ]; then
    # 넣을 작업도 없고 본 폴더도 검사를 통과했으면 이미 풀린 지시다.
    if same_code "$(cat "$STATE/check.ok" 2>/dev/null)" HEAD; then rm -f "$STATE/$r.fix"; else echo work; return; fi
  fi
  if has_todo "$r"; then echo work
  elif needs_opinion "$r"; then echo opinion; fi
}

# 켜져 있는 역할을 이번에 일할 역할(BUSY)과 그중 작업이 있는 역할(WORKERS), 쉴 역할(IDLE)로 나눈다.
sort_roles() {
  local r
  BUSY=""; WORKERS=""; IDLE=""
  for r in "$@"; do
    case "$(role_need "$r")" in
      work) BUSY="${BUSY:+$BUSY }$r"; WORKERS="${WORKERS:+$WORKERS }$r" ;;
      opinion) BUSY="${BUSY:+$BUSY }$r" ;;
      *) IDLE="${IDLE:+$IDLE }$r" ;;
    esac
  done
}

chief_round() {
  TASK="$1"
  guard_save
  one_round chief
  TASK=""
  # 서브에이전트는 커밋된 기록만 보므로 치프가 빠뜨린 커밋을 채운다.
  if [ -n "$(git status --porcelain -- docs/studio 2>/dev/null)" ]; then
    git add -A -- docs/studio && git commit -q -m "스튜디오: 치프 기록" -- docs/studio >/dev/null 2>&1
  fi
  return "$rc"
}

# 한 사이클: 모두 동시에 작업 전 확인 → 겹치면 치프가 나누고 순서를 정함 → 작업 → 치프가 취합
studio_cycle() {
  local r out="$STATE/cycle" report roles stage lf src overlap=0 clash f
  mkdir -p "$out"; rm -f "$out"/plan-*.md "$out/order.md" "$out/idle.md"
  roles="$(active_roles | tr '\n' ' ')"; roles="${roles% }"
  usage_gate || exit 0
  [ -e "$STOP" ] && return 0
  rm -f "$out"/review-* "$out/check-base.md" "$out/shared.md"
  HELD=""
  check_base "$roles"
  land_retry $roles

  # 할 일이 없는 역할은 세션을 열지 않는다. 작업할 역할이 둘 이상일 때만 겹치는지 확인한다.
  sort_roles $roles
  if [ "${WORKERS#* }" != "$WORKERS" ]; then
    for r in $WORKERS; do wt_sync "$r"; done
    run_parallel plan $WORKERS
    for r in $WORKERS; do
      cp "$(cat "$STATE/$r.log")" "$out/plan-$r.md"
      has_overlap "$out/plan-$r.md" && overlap=1
    done
    if [ "$overlap" -eq 1 ]; then
      usage_gate || exit 0
      [ -e "$STOP" ] && return 0
      if chief_round "'겹치는 일 나누기'만 해라. 보고 취합은 하지 마라."; then src="$logf"; else src=/dev/null; fi
      sort_roles $roles   # 치프가 쉬던 역할에게 일을 나눠 줬을 수 있다
      ORDER="$(read_order "$src" "$BUSY")"
    fi
  fi
  [ "$overlap" -eq 1 ] || ORDER="$(echo "$BUSY" | tr ' ' '+')"
  if [ -n "$IDLE" ]; then
    f=""; for r in $IDLE; do f="${f:+$f, }$(role_name "$r")"; done
    log "할 일이 없어 세션을 열지 않는 역할: $f"
    echo "이번 사이클에 할 일이 없어 세션을 열지 않은 역할: $f" > "$out/idle.md"
  fi
  log "사이클 $round 순서: ${ORDER:-없음} (+는 동시에, >는 차례로)"
  echo "순서: ${ORDER:-없음}" > "$out/order.md"

  for stage in $(echo "$ORDER" | tr '>' ' '); do
    usage_gate || exit 0
    [ -e "$STOP" ] && return 0
    stage="$(echo "$stage" | tr '+' ' ')"
    for r in $stage; do wt_sync "$r" && git -C "$WT/$r" rev-parse HEAD > "$STATE/$r.before"; done
    run_parallel work $stage
    for r in $stage; do
      lf="$(cat "$STATE/$r.log")"; src="$(cat "$STATE/$r.rc" 2>/dev/null)"
      if [ "$src" = "0" ]; then cp "$lf" "$out/$r.md"
      else { echo "이번 바퀴를 끝내지 못했다 (종료 코드 ${src:-없음}). 마지막 출력:"; tail -n 5 "$lf"; } > "$out/$r.md"; fi
    done
    land_stage $stage
  done

  clash="$(shared_clash)"
  [ -n "$clash" ] && { echo "docs/studio/shared/에서 두 역할이 함께 정한 이름이다. 주인 하나만 남긴다."; echo "$clash"; } > "$out/shared.md"

  usage_gate || exit 0
  [ -e "$STOP" ] && return 0
  if chief_round "'할 일'과 '사용자에게 보고하기'를 해라."; then
    report="$(dirname "$logf")/report-$(date '+%H%M%S')-${round}.md"
    cp "$logf" "$report"
    if [ -s "$out/shots.txt" ]; then
      { echo; echo "## 스크린샷"
        while read -r r f; do echo "![$(role_name "$r") $(basename "$f")](${f#logs/*/})"; done < "$out/shots.txt"; } >> "$report"
    fi
    rm -rf "$out"
    log "사이클 $round 보고: ${report#"$ROOT"/} (보기: loop/ctl.sh report)"
    # 치프가 취합한 뒤에도 아무에게도 할 일이 없으면 치프만 계속 돌게 되므로 멈춘다.
    sort_roles $roles
    if [ -z "$BUSY" ] && ! body docs/feedback/INBOX.md | grep -q '^[[:space:]]*- \[ \]'; then
      log "모든 역할에 할 일이 없어 멈춥니다. INBOX에 지시를 적고 다시 켜세요: loop/ctl.sh on"
      touch "$STOP"
    fi
  else
    log "치프가 취합하지 못했습니다. 보고는 남겨 두고 다음 사이클에 취합합니다"
  fi
}

STATE="$ROOT/loop/state"
DEFAULT_ORDER="story art system sound"
ORDER=""
TASK=""
HELD=""
BUSY=""
WORKERS=""
IDLE=""
WHY=""
STUDIO=0
[ "$MODE" = "run" ] && [ "$(rule_value "루프 작동방식")" = "스튜디오모드" ] && STUDIO=1
log "루프 시작 (pid $$, 최대 ${LOOP_MAX_ROUNDS}바퀴, 0은 끝없이)"
round=0
fails=0
while [ ! -e "$STOP" ]; do
  if [ "$LOOP_MAX_ROUNDS" -gt 0 ] && [ "$round" -ge "$LOOP_MAX_ROUNDS" ]; then
    log "${LOOP_MAX_ROUNDS}바퀴를 마쳐 끝냅니다"
    [ "$fails" -gt 0 ] && [ "$MODE" = "--smoke" ] && exit 1
    exit 0
  fi
  if [ "$STUDIO" -eq 1 ]; then
    round=$((round + 1))
    studio_cycle
    continue
  fi
  if [ "$MODE" = "run" ]; then
    usage_gate || exit 0
    [ -e "$STOP" ] && break
  fi
  round=$((round + 1))
  if [ "$MODE" = "run" ]; then
    before="$(git rev-parse HEAD 2>/dev/null)"
    TASK="$(cat "$STATE/agent.fix" 2>/dev/null)"
    : > "$STATE/round.start"
    one_round
    verify_round "$before"
  else
    one_round
  fi
done
log "loop/STOP이 있어 멈춥니다"
