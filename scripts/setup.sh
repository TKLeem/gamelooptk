#!/bin/bash
# 자율 개발 루프의 뼈대를 프로젝트 폴더에 설치한다. 있는 파일은 덮어쓰지 않는다.
#   setup.sh [--check] [--weekly N] [--session N] <프로젝트 폴더>
#   setup.sh --upgrade [--check] <프로젝트 폴더>   이 스킬로 설치한 예전 판을 새 판으로 올린다
#   --weekly, --session: 사용량 한도 % (0~100, 0은 한도 없음). loop/env.sh에 적는다
#   --check: 아무것도 바꾸지 않고 무엇을 할지만 보여 준다
# 종료 코드: 0 정상, 2 사용법, 3 지원하지 않는 OS, 4 설치하거나 올릴 수 없는 폴더, 5 기존 루프와 충돌
set -u

ASSETS="$(cd "$(dirname "$0")/../assets" && pwd)" || exit 1
CHECK=0
UPGRADE=0
WEEKLY=""
SESSION=""
usage() {
  echo "사용법: setup.sh [--check] [--weekly 0~100] [--session 0~100] <프로젝트 폴더>"
  echo "        setup.sh --upgrade [--check] <프로젝트 폴더>"
  exit 2
}
percent() { case "$1" in ''|*[!0-9]*|????*) usage ;; esac; [ "$1" -le 100 ] || usage; }
while [ $# -gt 0 ]; do
  case "$1" in
    --check) CHECK=1; shift ;;
    --upgrade) UPGRADE=1; shift ;;
    --weekly) percent "${2:-}"; WEEKLY="$2"; shift 2 ;;
    --session) percent "${2:-}"; SESSION="$2"; shift 2 ;;
    --*) usage ;;
    *) break ;;
  esac
done
[ $# -eq 1 ] && [ -n "$1" ] || usage
# 한도는 프로젝트의 loop/env.sh에 이미 있으므로 올릴 때는 받지 않는다.
[ "$UPGRADE" -eq 1 ] && [ -n "$WEEKLY$SESSION" ] && usage

if [ "$(uname -s)" != "Darwin" ]; then
  echo "UNSUPPORTED: 지금은 macOS만 지원합니다 ($(uname -s))."
  exit 3
fi

refuse() { echo "REFUSED: $1"; exit 4; }

# 폴더 확인 -------------------------------------------------------------
DIR="${1%/}"
if [ -d "$DIR" ]; then
  DIR="$(cd "$DIR" && pwd -P)"
else
  [ -e "$DIR" ] && refuse "폴더가 아닙니다: $DIR"
  parent="$(cd "$(dirname "$DIR")" 2>/dev/null && pwd -P)" || refuse "상위 폴더가 없습니다: $(dirname "$DIR")"
  DIR="$parent/$(basename "$DIR")"
fi

HOME_P="$(cd "$HOME" && pwd -P)"
case "$DIR" in
  /|"$HOME_P"|"$HOME_P/Documents"|"$HOME_P/Desktop"|"$HOME_P/Downloads"|"$HOME_P/.claude"|"$HOME_P/.claude/"*)
    refuse "프로젝트 폴더가 아닙니다: $DIR" ;;
esac

IS_REPO=0
if [ -d "$DIR" ]; then
  top="$(git -C "$DIR" rev-parse --show-toplevel 2>/dev/null)"
  if [ -n "$top" ]; then
    [ "$(cd "$top" && pwd -P)" = "$DIR" ] || refuse "다른 git 저장소의 하위 폴더입니다. 저장소 루트: $top"
    IS_REPO=1
  else
    for g in "$DIR"/*/.git; do
      [ -e "$g" ] && refuse "안에 다른 git 저장소가 있습니다(여러 프로젝트를 담은 폴더로 보임): $(dirname "$g")"
    done
  fi
else
  top="$(git -C "$(dirname "$DIR")" rev-parse --show-toplevel 2>/dev/null)"
  [ -n "$top" ] && refuse "다른 git 저장소 안입니다. 저장소 루트: $top"
fi

# macOS는 launchd로 뜬 프로세스가 이 폴더들을 읽지 못하게 막는다 (Operation not permitted).
case "$DIR" in
  "$HOME_P/Documents/"*|"$HOME_P/Desktop/"*|"$HOME_P/Downloads/"*)
    echo "WARN: 이 위치에서는 자동 실행(ctl.sh on)이 되지 않습니다. macOS가 폴더 접근을 막습니다." ;;
esac

# 설치 목록: 원본<TAB>대상 ------------------------------------------------
README_DST="README.md"
[ -e "$DIR/README.md" ] && README_DST="loop/README.md"
list() {
  printf '%s\t%s\n' \
    "macos/loop.sh" "loop/loop.sh" \
    "macos/ctl.sh" "loop/ctl.sh" \
    "macos/env.sh" "loop/env.sh" \
    "common/PROMPT.md" "loop/PROMPT.md" \
    "common/PROMPT.smoke.md" "loop/PROMPT.smoke.md" \
    "common/allowed-tools.txt" "loop/allowed-tools.txt" \
    "common/disallowed-tools.txt" "loop/disallowed-tools.txt" \
    "common/studio.conf" "loop/studio.conf" \
    "common/check.sh" "loop/check.sh" \
    "common/agents/chief.md" "loop/agents/chief.md" \
    "common/agents/sub.md" "loop/agents/sub.md" \
    "common/agents/system.md" "loop/agents/system.md" \
    "common/agents/art.md" "loop/agents/art.md" \
    "common/agents/story.md" "loop/agents/story.md" \
    "common/agents/sound.md" "loop/agents/sound.md" \
    "common/DESIGN.md" "docs/DESIGN.md" \
    "common/STATUS.md" "docs/STATUS.md" \
    "common/INBOX.md" "docs/feedback/INBOX.md" \
    "macos/README.md" "$README_DST"
}

# .gitignore: 새로 만들 때만 빌드 산출물을 넣는다. 기존 파일에는 루프가 쓰는 줄만 더한다.
update_gitignore() {
  local GI="$DIR/.gitignore" added line
  if [ ! -e "$GI" ]; then
    printf '%s\n' "# 시스템" ".DS_Store" "" "# 빌드 산출물" "build/" "dist/" "node_modules/" "__pycache__/" ".godot/" \
      "" "# 비밀 값" ".env" "" "# 자율 개발 루프" "logs/" "loop/state/" "loop/STOP" > "$GI"
    created+=(".gitignore")
    echo "CREATED: .gitignore"
  else
    added=0
    for line in "logs/" "loop/state/" "loop/STOP"; do
      grep -qxF -- "$line" "$GI" && continue
      # 마지막 줄에 줄바꿈이 없으면 붙어 버린다.
      [ -s "$GI" ] && [ -n "$(tail -c 1 "$GI")" ] && echo >> "$GI"
      echo "$line" >> "$GI"
      added=1
    done
    [ "$added" -eq 1 ] && { created+=(".gitignore"); echo "UPDATED: .gitignore"; }
  fi
}

# 이 스킬로 만든 루프인가
is_ours() { [ -f "$DIR/loop/loop.sh" ] && grep -q '^## ①' "$DIR/loop/PROMPT.md" 2>/dev/null && grep -q '^## ③' "$DIR/loop/PROMPT.md"; }

# 예전 판 올리기 ----------------------------------------------------------
# 스크립트와 에이전트 지시서는 새 판으로 바꾸고, 사용자가 채운 값은 남긴다. 바뀌는 파일은 먼저 백업한다.

# section <파일> <제목 앞부분...>: "## " 단위로 그 절만 출력한다. 끝의 빈 줄은 뺀다.
# 코드 블록 안의 제목은 세지 않는다.
section() {
  local f="$1"; shift
  awk -v want="$*" 'BEGIN{n=split(want,w," ")} /^```/{c=!c} !c && /^## /{f=0; for(i=1;i<=n;i++) if(index($0,"## " w[i])==1) f=1}
    !f {next} /^[[:space:]]*$/{b++; next} {while(b>0){print ""; b--} print}' "$f"
}

# 사용자의 ①②③(과 직접 더한 절)에 새 판의 나머지를 합친 PROMPT.md를 출력한다.
merge_prompt() {
  local old="$1" new="$ASSETS/common/PROMPT.md" rows="" k
  awk '/^## /{exit} {print}' "$new"
  section "$old" ①; echo
  if grep -q '^## ②' "$old"; then section "$old" ②; else section "$new" ②; fi; echo
  if section "$old" ③ | grep -q '^### 기본 규칙'; then
    for k in "퀄리티" "장르" "출시플랫폼" "판매방식" "게임 설명" "루프 작동방식"; do
      section "$old" ③ | grep -q "^|[[:space:]]*${k}[[:space:]]*|" || rows="${rows}| ${k} | |@"
    done
    # 빠진 항목은 기본 규칙 표의 끝에 더한다.
    section "$old" ③ | awk -v rows="$rows" '
      function add(){ if(rows!=""){gsub(/@/,"\n",rows); printf "%s",rows; rows=""} }
      /^### /{h=(index($0,"### 기본 규칙")==1)} h && t && !/^\|/{add(); t=0} h && /^\|/{t=1} {print} END{if(t)add()}'
  else
    section "$old" ③ | head -n 1; echo
    section "$new" ③ | awk '/^### 작업 규칙/{exit} /^### 기본 규칙/{f=1} f'
    section "$old" ③ | grep -q '^### 작업 규칙' || { echo "### 작업 규칙"; echo; }
    section "$old" ③ | awk 'NR>1 && (/[^[:space:]]/ || s){s=1; print}'
  fi
  echo
  section "$new" ④ ⑤ ⑥
  awk '/^```/{c=!c} !c && /^## /{f=($0 !~ /^## (①|②|③|④|⑤|⑥)/); if(f)print ""} f' "$old"
}

# 있는 설정은 그대로 두고, 새 판에만 있는 항목을 끝에 더한다. merge_conf <있는 파일> <새 판> <줄 형식(sed)>
merge_conf() {
  local name line first=1
  cat "$1"
  [ -s "$1" ] && [ -n "$(tail -c 1 "$1")" ] && echo
  while IFS= read -r line; do
    name="$(printf '%s\n' "$line" | sed -n "$3")"
    [ -n "$name" ] || continue
    grep -v '^[[:space:]]*#' "$1" | grep -q "\(^\|[^A-Za-z_]\)$name\([^A-Za-z_]\|\$\)" && continue
    [ "$first" -eq 1 ] && { echo; echo "# 새 판에서 더한 설정"; first=0; }
    printf '%s\n' "$line"
  done < "$2"
}

upgrade() {
  local pid src dst new cur bak n=0 k
  is_ours || refuse "이 스킬로 만든 루프가 없습니다 (loop/loop.sh와 loop/PROMPT.md의 ①, ③): $DIR"
  pid="$(cat "$DIR/loop/state/lock/pid" 2>/dev/null)"
  if [ -n "$pid" ] && ps -o command= -p "$pid" 2>/dev/null | grep -q 'loop\.sh'; then
    refuse "루프가 돌고 있습니다 (pid $pid). 먼저 끄세요: loop/ctl.sh off"
  fi
  # 설치할 때 루프의 설명서를 둔 자리: 프로젝트의 README.md이거나 loop/README.md
  if [ ! -e "$DIR/loop/README.md" ] && [ "$(head -n 1 "$DIR/README.md" 2>/dev/null)" = "# 자율 개발 루프" ]; then
    README_DST="README.md"
  else
    README_DST="loop/README.md"
  fi

  # 새 판을 임시 폴더에 모두 만든 뒤에만 프로젝트를 고친다.
  TMP="$(mktemp -d)" || exit 1
  trap 'rm -rf "$TMP"' EXIT
  while IFS="$(printf '\t')" read -r src dst; do
    cur="$DIR/$dst"; new="$TMP/$dst"
    mkdir -p "$(dirname "$new")"
    k="REPLACE"
    if [ ! -e "$cur" ]; then
      case "$dst" in docs/*) continue ;; esac   # 기획과 기록 문서는 건드리지 않는다
      k="ADD"; cp "$ASSETS/$src" "$new" || exit 1
    else
      case "$dst" in
        docs/*|loop/check.sh) continue ;;
        loop/allowed-tools.txt|loop/disallowed-tools.txt)
          # 사용자가 일부러 뺀 줄일 수 있어 더하지 않고 알리기만 한다.
          grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$ASSETS/$src" | grep -vxF -f "$cur" | sed "s|^|REVIEW: $dst에 없는 새 판의 줄: |"
          continue ;;
        loop/PROMPT.md) k="MERGE"; merge_prompt "$cur" > "$new" ;;
        loop/env.sh) k="MERGE"; merge_conf "$cur" "$ASSETS/$src" 's/^: "${\([A-Z_]*\):=.*/\1/p' > "$new" ;;
        loop/studio.conf) k="MERGE"; merge_conf "$cur" "$ASSETS/$src" 's/^\([a-z_]*\)=.*/\1/p' > "$new" ;;
        *) cp "$ASSETS/$src" "$new" || exit 1 ;;
      esac
    fi
    cmp -s "$cur" "$new" && continue
    n=$((n + 1))
    printf '%s\t%s\n' "$k" "$dst" >> "$TMP/plan"
    echo "$k: $dst"
    if [ "$CHECK" -eq 1 ] && [ "$k" != "ADD" ]; then
      case "$dst" in *loop.sh|*ctl.sh|*README.md) ;; *) diff -u "$cur" "$new" | tail -n +3 | sed 's/^/    /' ;; esac
    fi
  done <<EOF
$(list)
EOF
  for k in "퀄리티" "장르" "출시플랫폼" "판매방식" "게임 설명" "루프 작동방식"; do
    section "$TMP/loop/PROMPT.md" ③ | grep -q "^|[[:space:]]*${k}[[:space:]]*|" ||
      refuse "loop/PROMPT.md의 기본 규칙 표를 읽지 못해 합치지 못했습니다 (${k}). 아무것도 바꾸지 않았습니다."
  done
  if [ "$CHECK" -eq 1 ]; then
    [ "$n" -eq 0 ] && echo "UP TO DATE: 이미 새 판입니다: $DIR" || echo "OK: 새 판으로 올릴 수 있습니다 (파일 ${n}개): $DIR"
    exit 0
  fi

  created=()
  update_gitignore   # 백업이 커밋되지 않게 먼저 한다
  [ "$n" -eq 0 ] && { echo "UP TO DATE: 이미 새 판입니다: $DIR"; exit 0; }
  bak="loop/state/upgrade-$(date '+%Y%m%d-%H%M%S')"
  [ -e "$DIR/$bak" ] && bak="$bak-$$"
  while IFS="$(printf '\t')" read -r k dst; do
    [ -e "$DIR/$dst" ] || continue
    mkdir -p "$DIR/$bak/$(dirname "$dst")" && cp -p "$DIR/$dst" "$DIR/$bak/$dst" || { echo "백업하지 못해 멈춥니다: $dst"; exit 1; }
  done < "$TMP/plan"
  echo "BACKUP: $bak"
  while IFS="$(printf '\t')" read -r k dst; do
    mkdir -p "$(dirname "$DIR/$dst")" && cp "$TMP/$dst" "$DIR/$dst" || { echo "고치지 못했습니다: $dst (고치기 전 파일: $bak)"; exit 1; }
  done < "$TMP/plan"
  chmod +x "$DIR/loop/loop.sh" "$DIR/loop/ctl.sh"
  echo "NOT COMMITTED: 바뀐 파일을 확인하고 커밋하세요."
  echo "DONE: $DIR"
  exit 0
}

[ "$UPGRADE" -eq 1 ] && upgrade

# loop/ 안의 파일은 서로 맞물려 돌아서 일부만 섞이면 고장 난다. 하나라도 있으면 멈춘다.
conflict=0
while IFS="$(printf '\t')" read -r src dst; do
  [ -e "$DIR/$dst" ] || continue
  case "$dst" in
    loop/*) echo "CONFLICT: $dst"; conflict=1 ;;
    *)      echo "KEEP: $dst" ;;
  esac
done <<EOF
$(list)
EOF
[ -e "$DIR/loop/STOP" ] && { echo "CONFLICT: loop/STOP"; conflict=1; }
if [ "$conflict" -eq 1 ]; then
  is_ours && echo "UPGRADE: 이 스킬로 만든 루프입니다. 새 판으로 올리기: setup.sh --upgrade --check <폴더>"
  exit 5
fi

if [ "$CHECK" -eq 1 ]; then
  [ "$IS_REPO" -eq 1 ] && echo "GIT: 이미 저장소입니다" || echo "GIT: git init을 합니다"
  echo "OK: 설치할 수 있습니다: $DIR"
  exit 0
fi

# 설치 -------------------------------------------------------------------
mkdir -p "$DIR/loop/agents" "$DIR/docs/feedback" "$DIR/logs" || exit 1
created=()
while IFS="$(printf '\t')" read -r src dst; do
  [ -e "$DIR/$dst" ] && continue
  cp "$ASSETS/$src" "$DIR/$dst" || exit 1
  created+=("$dst")
  echo "CREATED: $dst"
done <<EOF
$(list)
EOF
chmod +x "$DIR/loop/loop.sh" "$DIR/loop/ctl.sh"
[ -n "$WEEKLY" ] && sed -i '' "s/LOOP_MAX_WEEKLY:=[0-9]*/LOOP_MAX_WEEKLY:=$WEEKLY/" "$DIR/loop/env.sh"
[ -n "$SESSION" ] && sed -i '' "s/LOOP_MAX_SESSION:=[0-9]*/LOOP_MAX_SESSION:=$SESSION/" "$DIR/loop/env.sh"

update_gitignore

if [ "$IS_REPO" -eq 0 ]; then
  git -C "$DIR" init -q || exit 1
  git -C "$DIR" add -- "${created[@]}" || exit 1
  if git -C "$DIR" commit -q -m "자율 개발 루프 뼈대 추가"; then
    echo "COMMITTED: $(git -C "$DIR" log -1 --format='%h %s')"
  else
    echo "WARNING: 커밋하지 못했습니다. git 사용자 이름과 이메일을 확인하세요."
  fi
  git -C "$DIR" status --porcelain | sed 's/^/UNTRACKED: /'
else
  echo "NOT COMMITTED: 기존 저장소라 커밋하지 않았습니다."
fi
echo "DONE: $DIR"
