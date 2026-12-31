#!/bin/bash
# 루프 제어 (macOS launchd)
#   loop/ctl.sh on          켜기: 지금 시작하고, 로그인할 때마다 시작한다
#   loop/ctl.sh off         끄기: 지금 바퀴를 마치고 멈춘다. 로그인해도 시작하지 않는다
#   loop/ctl.sh off --now   바로 끄기: 지금 바퀴를 끊는다
#   loop/ctl.sh status      상태 보기
#   loop/ctl.sh test [N]    시험: 읽기 전용으로 N바퀴(기본 2) 돌리고 로그를 보여 준다
#   loop/ctl.sh report      스튜디오모드: 치프의 최근 사이클 보고 보기
#   loop/ctl.sh probe       자동 실행 환경에서 폴더와 로그인이 되는지 확인
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)" || exit 1
cd "$ROOT" || exit 1
[ "$(uname -s)" = "Darwin" ] || { echo "macOS 전용입니다."; exit 3; }

# 프로젝트마다 다른 이름: 폴더 이름 + 경로 해시
SLUG="$(basename "$ROOT" | LC_ALL=C tr -cd 'A-Za-z0-9_-')"
LABEL="local.dev-loop.${SLUG:-project}.$(printf '%s' "$ROOT" | shasum | cut -c1-8)"
DOMAIN="gui/$(id -u)"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
# launchd가 직접 여는 로그는 ~/Documents 밖에 둔다. 폴더 접근이 막혀도 이유가 남는다.
OUT="$HOME/Library/Logs/dev-loop/$LABEL.log"
STOP="$ROOT/loop/STOP"

loaded() { launchctl print "$DOMAIN/$1" >/dev/null 2>&1; }
loop_pid() {
  local p; p="$(cat loop/state/lock/pid 2>/dev/null)"
  [ -n "$p" ] && ps -o command= -p "$p" 2>/dev/null | grep -q 'loop\.sh' && echo "$p"
}
xml() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

# 자동 실행은 터미널의 PATH를 물려받지 않는다. 지금 찾은 실행 파일의 폴더를 적어 둔다.
make_path() {
  local p="" d c
  for c in claude node git; do
    c="$(command -v "$c" 2>/dev/null)" || continue
    d="$(dirname "$c")"
    case ":$p:" in *":$d:"*) ;; *) p="$p:$d" ;; esac
  done
  for d in "$HOME/.local/bin" /opt/homebrew/bin /usr/local/bin /usr/bin /bin /usr/sbin /sbin; do
    case ":$p:" in *":$d:"*) ;; *) p="$p:$d" ;; esac
  done
  printf '%s' "${p#:}"
}

# write_plist <파일> <이름> <로그> <keep|once> [loop.sh 인자]
write_plist() {
  local extra="" keep=""
  [ -n "${5:-}" ] && extra="<string>$(xml "$5")</string>"
  [ "$4" = "keep" ] && keep="<key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>"
  cat > "$1" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$(xml "$2")</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$(xml "$ROOT/loop/loop.sh")</string>$extra</array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>$(xml "$(make_path)")</string>
    <key>LANG</key><string>en_US.UTF-8</string>
    <key>LOOP_LAUNCHD</key><string>1</string>
  </dict>
  <key>RunAtLoad</key><true/>
  $keep
  <key>ThrottleInterval</key><integer>60</integer>
  <key>StandardOutPath</key><string>$(xml "$3")</string>
  <key>StandardErrorPath</key><string>$(xml "$3")</string>
</dict>
</plist>
EOF
  plutil -lint -s "$1"
}

unload() {
  loaded "$1" || return 0
  launchctl bootout "$DOMAIN/$1" 2>/dev/null
  local i=0
  while loaded "$1" && [ "$i" -lt 30 ]; do sleep 1; i=$((i + 1)); done
  ! loaded "$1"
}

probe() {
  local tmp name="$LABEL.probe" i=0 ok=1
  tmp="$(mktemp -d)" || return 1
  mkdir -p "$(dirname "$OUT")"
  unload "$name"
  write_plist "$tmp/probe.plist" "$name" "$tmp/out.log" once --probe || { rm -rf "$tmp"; return 1; }
  if launchctl bootstrap "$DOMAIN" "$tmp/probe.plist"; then
    while [ "$i" -lt 40 ]; do
      grep -q 'PROBE OK' "$tmp/out.log" 2>/dev/null && { ok=0; break; }
      # 끝났는데 OK가 없으면 실패다
      [ "$i" -gt 2 ] && ! launchctl print "$DOMAIN/$name" 2>/dev/null | grep -q 'state = running' && break
      sleep 1; i=$((i + 1))
    done
  fi
  unload "$name"
  if [ "$ok" -eq 0 ]; then
    echo "자동 실행 환경 확인: 정상"
  else
    echo "자동 실행 환경 확인: 실패"
    [ -s "$tmp/out.log" ] && sed 's/^/  /' "$tmp/out.log"
    if grep -q 'Operation not permitted' "$tmp/out.log" 2>/dev/null || [ ! -s "$tmp/out.log" ]; then
      echo "  macOS는 자동 실행이 ~/Documents, ~/Desktop, ~/Downloads 안을 읽지 못하게 막습니다."
      echo "  - 자동 실행을 쓰려면: 프로젝트를 그 밖(예: ~/Projects)으로 옮기고 다시 켜세요."
      echo "  - 옮기지 않으려면: 터미널에서 loop/loop.sh 를 직접 실행하세요. 창을 닫으면 멈춥니다."
    fi
  fi
  rm -rf "$tmp"
  return "$ok"
}

case "${1:-}" in
  on)
    pid="$(loop_pid)"
    if [ -n "$pid" ]; then
      if [ -e "$STOP" ]; then
        echo "끄는 중입니다. 지금 바퀴(pid $pid)가 끝난 뒤 다시 켜세요."
      else
        echo "이미 돌고 있습니다 (pid $pid)."
      fi
      exit 1
    fi
    bash loop/loop.sh --check || exit 1
    usage="$(bash loop/loop.sh --usage)"; rc=$?
    echo "사용량: $usage"
    [ "$rc" -eq 1 ] && { echo "주간 한도에 이미 닿아 켜지 않습니다. 한도는 loop/env.sh의 LOOP_MAX_WEEKLY에서 바꿉니다."; exit 1; }
    probe || exit 1
    unload "$LABEL" || { echo "이전 등록을 내리지 못했습니다."; exit 1; }
    mkdir -p "$HOME/Library/LaunchAgents" "$(dirname "$OUT")"
    write_plist "$PLIST" "$LABEL" "$OUT" keep || { rm -f "$PLIST"; exit 1; }
    rm -f "$STOP"
    launchctl enable "$DOMAIN/$LABEL"
    if launchctl bootstrap "$DOMAIN" "$PLIST"; then
      echo "켰습니다. 끄기: loop/ctl.sh off"
    else
      rm -f "$PLIST"; echo "등록하지 못했습니다."; exit 1
    fi
    ;;
  off)
    touch "$STOP"
    rm -f "$PLIST"
    pid="$(loop_pid)"
    if [ "${2:-}" = "--now" ]; then
      unload "$LABEL"
      pid="$(loop_pid)"
      [ -n "$pid" ] && kill -TERM "$pid"
      echo "껐습니다."
    elif [ -n "$pid" ]; then
      echo "지금 바퀴를 마치고 멈춥니다 (pid $pid). 바로 끊으려면: loop/ctl.sh off --now"
    else
      unload "$LABEL"
      echo "껐습니다."
    fi
    ;;
  status)
    pid="$(loop_pid)"
    if [ -n "$pid" ]; then
      [ -e "$STOP" ] && echo "루프: 이번 바퀴를 마치고 멈출 예정 (pid $pid)" || echo "루프: 도는 중 (pid $pid)"
    else
      echo "루프: 멈춤"
    fi
    [ -e "$PLIST" ] && echo "로그인할 때 자동 시작: 예" || echo "로그인할 때 자동 시작: 아니요"
    [ -e "$STOP" ] && echo "loop/STOP: 있음 (켜면 지워집니다)"
    ready="$(bash loop/loop.sh --check)"; echo "준비: $ready"
    echo "사용량: $(bash loop/loop.sh --usage)"
    echo "등록 이름: $LABEL"
    last="$(ls -d logs/????-??-?? 2>/dev/null | tail -n 1)"
    if [ -n "$last" ]; then echo "최근 로그 ($last/loop.log):"; tail -n 5 "$last/loop.log" | sed 's/^/  /'; fi
    if [ -s "$OUT" ] && [ -z "$pid" ]; then echo "자동 실행 로그: $OUT"; fi
    ;;
  test)
    n="${2:-2}"
    case "$n" in ''|*[!0-9]*|0) echo "바퀴 수는 1 이상의 숫자여야 합니다."; exit 2 ;; esac
    [ -e "$STOP" ] && { echo "loop/STOP이 있어 시험할 수 없습니다. 지우고 다시 하세요: rm loop/STOP"; exit 1; }
    [ -n "$(loop_pid)" ] && { echo "루프가 돌고 있어 시험할 수 없습니다."; exit 1; }
    before="$(git status --porcelain; git rev-parse HEAD 2>/dev/null)"
    mark="$(mktemp)"
    echo "사용량: $(bash loop/loop.sh --usage)"
    LOOP_MAX_ROUNDS="$n" LOOP_PAUSE=1 LOOP_TIMEOUT=300 bash loop/loop.sh --smoke
    rc=$?
    find logs -name '[0-9]*.log' -newer "$mark" | sort | while read -r f; do echo; echo "===== $f"; cat "$f"; done
    rm -f "$mark"
    echo
    after="$(git status --porcelain; git rev-parse HEAD 2>/dev/null)"
    [ "$before" = "$after" ] || { echo "주의: 시험 중에 저장소가 바뀌었습니다."; rc=1; }
    [ "$rc" -eq 0 ] && echo "시험 통과 (${n}바퀴)" || echo "시험 실패"
    exit "$rc"
    ;;
  report)
    last="$(ls logs/????-??-??/report-*.md 2>/dev/null | tail -n 1)"
    [ -n "$last" ] || { echo "아직 사이클 보고가 없습니다."; exit 1; }
    echo "[$last]"; cat "$last"
    ;;
  probe) probe ;;
  *) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
