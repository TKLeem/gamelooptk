# 새 판으로 올리기

> **상위:** [설치 순서](../SKILL.md)<br>
> **함께 읽을 문서:** 기본 규칙 표에 빈 항목이 생겼을 때: [기본 규칙](rules.md) · 스튜디오모드로 바꾸거나 준비가 덜 됐을 때: [스튜디오모드 준비](studio.md)

이 스킬로 설치한 예전 루프를 지금 스킬의 판으로 바꾼다. 사용자가 채운 값과 `docs/`는 건드리지 않는다.

1. **무엇이 바뀌는지 보기.** 아무것도 고치지 않는다.

   ```bash
   bash "${CLAUDE_SKILL_DIR}/scripts/setup.sh" --upgrade --check "<폴더>"
   ```

   `UP TO DATE`면 새 판이므로 여기서 끝낸다. `REFUSED`면 이유를 전한다.
2. **직접 고친 내용 찾기.** `REPLACE`인 파일과 `loop/PROMPT.md`의 ④⑤⑥은 새 판의 내용으로 바뀐다. 설치한 뒤 프로젝트에서 고친 것이
   있는지 `git log -p -- loop/`로 본다. 있으면 목록으로 보여 주고, 새 판에 다시 넣을지 묻는다.
3. **확인받기.** 바뀔 파일과 `REVIEW` 줄을 요약해 보여 주고 올릴지 묻는다. 루프가 돌고 있으면 `loop/ctl.sh off`를 부탁하고
   `loop/ctl.sh status`가 "멈춤"일 때까지 기다린다. 대신 끄지 않는다.
4. **올리기.** 같은 명령에서 `--check`를 뺀다. 바뀌는 파일은 먼저 `loop/state/upgrade-<시각>/`에 백업한다.
5. **옮기기.** 2번에서 다시 넣기로 한 것과, `REVIEW`에서 사용자가 좋다고 한 줄만 넣는다.
6. **확인.** `loop/loop.sh --check`를 돌린다. 기본 규칙이 비었다고 하면 [기본 규칙](rules.md)대로 묻는다. 그다음
   `loop/ctl.sh test 2`를 돌리고, 바뀐 파일을 알린 뒤 커밋할지 묻는다. 켜는 것은 사용자가 한다.

| 표시 | 파일 | 하는 일 |
|---|---|---|
| `REPLACE` | `loop/loop.sh`, `loop/ctl.sh`, `loop/PROMPT.smoke.md`, `loop/agents/`, 루프 설명서 | 새 판으로 바꾼다 |
| `MERGE` | `loop/PROMPT.md` | ①②③과 직접 더한 절은 남기고 나머지를 바꾼다. 기본 규칙 표에 없는 항목은 빈칸으로 더한다 |
| `MERGE` | `loop/env.sh`, `loop/studio.conf` | 있는 줄은 그대로 두고 새 설정만 끝에 더한다 |
| `REVIEW` | `loop/allowed-tools.txt`, `loop/disallowed-tools.txt` | 고치지 않고, 새 판에만 있는 줄을 알린다 |
| `ADD` | 예전 판에 없던 `loop/` 파일 | 새로 만든다 |
| 표시 없음 | `docs/`, 이미 있는 `loop/check.sh` | 건드리지 않는다 |

되돌리려면 루프를 끄고 백업 폴더의 파일을 제자리에 복사한다.
