# AI Hub `aihubshell` 버그 리포트

macOS에서 `aihubshell` 스크립트를 사용하여 데이터셋을 다운로드 할때 정상적으로 다운로드 되지 않는 문제가 발생하여 스크립트를 수정한다.

수정된 `aihubshell-fan.sh`를 원본과 동일하게 사용가능하다.

## 환경

- OS: macOS (Darwin 25.4.0, arm64)
- Shell: `/bin/bash` 3.2.57 (macOS 기본 bash)
- 스크립트: `aihubshell version 25.09.19 v0.6`
- 데이터셋 예: 행정법 LLM 사전학습 및 Instruction Tuning 데이터 (한글 포함 파일명)

---

## 1. 치명적 버그 — 한글 파일명을 가진 분할 파일의 데이터 손실

### 증상

`-mode d` 또는 `-mode pd`로 분할 다운로드 시, 한글 파일명을 가진 `.partN` 파일들이 다음 상태가 됨:

- 결과 `.zip` 파일이 **0바이트**로 생성됨
- 원본 `.part0` 파일들은 생성되고 나머지 원본 `.partN` 파일들은 삭제됨
- → **다운로드한 데이터가 영구 손실**

```text
03.행정법_LLM_사전학습_및_Instruction_Tuning_데이터
└── 3.개방데이터
    └── 1.데이터
        ├── Training
        │   ├── 01.원천데이터
        │   │   ├── TS_결정례.zip.part0
        │   │   ├── TS_법령.zip
        │   │   ├── TS_판결문.zip.part0
        │   │   └── TS_해석례.zip
        │   └── 02.라벨링데이터
        │       ├── TL_결정례_QA.zip.part0
        │       ├── TL_결정례_SUM.zip
        │       ├── TL_법령_QA.zip
        │       ├── TL_판결문_QA.zip
        │       ├── TL_판결문_SUM.zip.part0
        │       ├── TL_해석례_QA.zip.part0
        │       └── TL_해석례_SUM.zip.part0
        └── Validation
            ├── 01.원천데이터
            │   ├── VS_결정례.zip.part0
            │   ├── VS_법령.zip
            │   ├── VS_판결문.zip
            │   └── VS_해석례.zip.part0
            └── 02.라벨링데이터
                ├── VL_결정례_QA.zip.part0
                ├── VL_결정례_SUM.zip.part0
                ├── VL_법령_QA.zip
                ├── VL_판결문_QA.zip
                ├── VL_판결문_SUM.zip
                ├── VL_해석례_QA.zip.part0
                └── VL_해석례_SUM.zip.part0
```

### 재현 절차

```bash
# 한글 이름의 분할 파일이 있는 데이터셋을 다운로드
./aihubshell -mode d -datasetkey <한글파일명_포함_데이터셋> -aihubapikey XXX
# 다운로드 + tar 해제는 정상 진행되지만 merge 단계에서 데이터 파괴
ls -la 03.행정법_LLM_사전학습_및_Instruction_Tuning_데이터/3.개방데이터/1.데이터/Training/01.원천데이터/
# → TS_결정례.zip 0 bytes (원래 92MB짜리 파일이었음)
```

### 근본 원인 — 두 개의 버그가 합쳐서 데이터 파괴

#### 원인 A: `printf '%q'` + `find -name` 조합 (line 133)

```bash
escaped_prefix=$(printf '%q' "$prefix")
find "${target_dir}" -name "${escaped_prefix}.part*" -print0 | sort -z... | xargs -0 cat > "${target_dir}/${prefix}"
```

bash 3.2의 `printf '%q'`는 한글 같은 multi-byte 문자를 셸 이스케이프 시퀀스로 변환:

```shell
$ /bin/bash -c "printf '%q' '결정례.zip'"
$'결\225\200.zip'
```

이 문자열을 `find -name`에 넘기면 find는 셸 문법을 모르므로 **literal**로 매칭을 시도하고, 실제 파일명 `결정례.zip.part0`과 일치하지 않아 **find가 빈 결과를 반환**.

그러면 파이프라인은:

- `find` → 0건
- `xargs -0 cat`이 빈 stdin을 읽어 빈 출력
- `> "${target_dir}/${prefix}"` 리다이렉션이 **0바이트 파일을 생성**
- 다음 줄 `rm "${target_dir}/${prefix}".part*`는 bash glob이라 한글 처리 OK → **원본 part 파일 삭제**

→ 0바이트 파일이 만들어지면서 원본도 함께 사라짐.

#### 원인 B: macOS BSD `sort`의 한글 collation 버그 (line 131)

```bash
for prefix in $(ls "$target_dir" | grep '.*\.part[0-9]*$' | sed '...' | sort -u); do
```

macOS BSD sort는 기본 UTF-8 locale에서 서로 다른 한글 문자열을 같은 collation key로 처리:

```text
$ printf 'TS_결정례.zip\nTS_판결문.zip\n' | sort -u
TS_결정례.zip                # ← TS_판결문.zip 이 누락됨!

$ printf 'TS_결정례.zip\nTS_판결문.zip\n' | LC_ALL=C sort -u
TS_결정례.zip
TS_판결문.zip                # ← C locale 에서는 정상
```

→ 여러 한글 prefix 가 있어도 `sort -u` 가 하나로 합쳐버려, 첫 번째 prefix 만 처리되고 나머지는 누락. (이 영향으로 `.partN` 이 일부 디렉토리에 남고, 일부는 0바이트 zip 으로 덮어써짐)

---

## 2. 부차 버그 — `curl_exit_code` 캡처 위치 오류

### 위치

`down_func()` line 111~121

### 문제

```bash
http_response=$(curl -L -C - -o "download.tar" ... )    # line 111
http_status=$(echo "$http_response" | tail -n1)
http_body=$(echo "$http_response" | sed '$d')

if [ "$http_status" -eq 200 ]; then
    echo "Request successful with HTTP status $http_status."
    curl_exit_code=$?                                    # ← line 119: $? 는 echo 의 종료 코드 (항상 0)
    if [ $curl_exit_code -eq 0 ]; then
        ...
```

`$?` 는 **직전 명령어**의 종료 코드인데, line 119 시점의 직전 명령은 `echo` 입니다. curl 의 종료 코드는 line 111 직후에 캡처해야 의미가 있습니다.

### 영향

- curl 이 실제로 실패해도(네트워크 오류, 부분 다운로드 등) 항상 "성공"으로 판단
- 손상된 download.tar 에 대해 tar 해제 시도 → 의미 없는 에러 메시지

---

## 3. 부차 문제

| 항목 | 위치 | 내용 |
|---|---|---|
| API 키 미검증 | line 94 | `aihubapikey` 가 미설정이어도 빈 헤더로 요청을 보냄. 명시적 에러 출력 필요 |
| `-help` 위치 제한 | line 47 | `$1` 만 검사하므로 `-aihubapikey foo -help` 형태에서는 동작 안 함 |
| `grep -P` 비호환 | line 24 | macOS BSD grep 은 `-P` 미지원 → `-help` 시 빈 출력 |
| 디버그 메시지 잔존 | line 65, 197 | `"mode is pl. is it?? mode ::: $mode"` 등 |
| 변수 인용 누락 | line 24, 180, 222 | `$manual`, `$DOWNLOAD_URL` 등이 큰따옴표 없음 → 특수문자 포함 시 word-splitting |

---

## 4. 수정 패치 (핵심 변경)

### 4-1. `merge_parts()` 재작성 (line 127~144)

```bash
merge_parts() {
    local target_dir="$1"

    # .part* 파일에서 prefix 목록 추출 (LC_ALL=C 로 한글 sort 버그 회피)
    local prefixes
    prefixes=$(
        find "$target_dir" -maxdepth 1 -type f -name '*.part*' |
        while IFS= read -r f; do
            b="${f##*/}"
            printf '%s\n' "${b%.part*}"
        done | LC_ALL=C sort -u
    )
    [[ -z "$prefixes" ]] && return 0

    local prefix
    while IFS= read -r prefix; do
        [[ -z "$prefix" ]] && continue

        # part 번호 기준 숫자 정렬 (BSD sort 호환)
        local parts=()
        while IFS= read -r f; do
            [[ -n "$f" ]] && parts+=("$f")
        done < <(
            find "$target_dir" -maxdepth 1 -name "${prefix}.part*" |
            awk -F'.part' '{print $NF "\t" $0}' |
            LC_ALL=C sort -n |
            cut -f2-
        )

        if [[ ${#parts[@]} -eq 0 ]]; then
            echo "  [skip] No parts found for ${prefix}"
            continue
        fi

        echo "Merging ${prefix} (${#parts[@]} part) in ${target_dir}"

        # 임시 파일에 병합 → 크기 검증 → 성공 시에만 mv + part 삭제 (데이터 손실 방지)
        local tmp="${target_dir}/${prefix}.merging"
        if cat "${parts[@]}" > "$tmp" 2>/dev/null && [[ -s "$tmp" ]]; then
            mv -f "$tmp" "${target_dir}/${prefix}"
            rm -f "${parts[@]}"
        else
            rm -f "$tmp"
            echo "  [FAIL] Merge produced empty/failed result for ${prefix} — .part files kept"
        fi
    done <<< "$prefixes"
}
```

### 핵심 수정 포인트

1. **`printf '%q'` 제거** — bash 가 인자로 전달하는 큰따옴표만으로 한글이 안전하게 find 에 도달
2. **`LC_ALL=C sort`** — macOS BSD sort 의 한글 동일-collation 버그 우회
3. **임시 파일 + 크기 검증** — find/cat 이 어떤 이유로 실패하든 0바이트 파일이 생기지 않고 `.part` 도 보존되어 **데이터 무손실**
4. **BSD sort 호환** (`-V`, `-z` 미사용) — awk 로 part 번호 추출 후 `sort -n`

### 4-2. `curl_exit_code` 캡처 위치 수정

```bash
http_response=$(curl -L -o "download.tar" -H "apikey:$aihubapikey" -w "\n%{http_code}" "$DOWN_URL?fileSn=$filekeys")
curl_exit_code=$?            # ← curl 직후에 캡처
http_status=$(echo "$http_response" | tail -n1)

if [ $curl_exit_code -ne 0 ]; then
    echo "Download failed with curl exit code $curl_exit_code."
    [ -e download.tar ] && rm -f download.tar
    return 1
fi
if [ "$http_status" != "200" ]; then ...
```

---

## 5. 영향 범위

- macOS bash 3.2 사용자 + 한글 파일명 데이터셋 다운로드 시 **100% 데이터 손실**
- macOS bash 5.x 사용자: `printf %q` 가 locale-aware 라 부분적으로만 영향 (sort 버그는 여전히 존재)
- Linux 사용자: GNU sort 의 collation 동작이 다르고 GNU bash %q 도 정상이라 영향 없을 가능성 높음

→ **macOS 환경에서 한글 파일명 데이터셋을 받은 사용자가 모르는 사이 데이터를 잃을 수 있는 심각한 회귀**입니다.

---

## 6. 검증

수정본은 다음 시나리오에서 정상 동작 확인:

- 다중 part 파일 (`.part0`, `.part1`, `.part2`) → 순서대로 병합
- 단일 `.part0` 파일 → rename으로 처리
- `.part` 없는 단일 zip → 미수정
- 디렉토리 경로에 `.` 포함(`01.원천데이터`) → 정상
- 한글 파일명 다중 prefix → 모두 처리 (sort -u 누락 없음)
