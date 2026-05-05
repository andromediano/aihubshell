#!/bin/bash
#
# aihubshell-fan.sh — aihubshell.sh의 핵심 버그 수정 버전
#
# 원본 대비 변경점(최소한):
#   1) merge_parts: printf '%q' 제거. bash 3.2 에서 한글이 $'\xXX' 로 escape 되어
#      find -name 매칭이 실패 → cat 이 빈 stdin 으로 0바이트 파일 생성 →
#      .part 파일까지 삭제되어 원본 데이터 손실. 이 흐름을 차단.
#   2) 병합을 임시 파일에 먼저 쓰고 크기 검증 후 mv. 0바이트면 .part 보존.
#   3) part 정렬을 macOS BSD sort 호환 (awk 로 part 번호 추출 후 sort -n).
#

echo "=========================================="
echo "aihubshell version 25.09.19 v0.6 (fan-fixed)"
echo "=========================================="

# 상수정의
VER="0.6"
BASE_URL="https://api.aihub.or.kr"
LOGIN_URL="$BASE_URL/api/keyValidate.do"
BASE_DOWNLOAD_URL="$BASE_URL/down/$VER"
MANUAL_URL="$BASE_URL/info/api.do"
BASE_FILETREE_URL="$BASE_URL/info"
DATASET_URL="$BASE_URL/info/dataset.do"
DATAPCKAGE_URL="$BASE_URL/info/datapckage.do"
BASE_PCKAGETREE_URL="$BASE_URL/info/pckage"
BASE_PCKAGE_DOWNLOAD_URL="$BASE_URL/down/pckage/$VER"

# 사용법 출력 함수
print_usage() {
    manual=$(curl -s "$MANUAL_URL")

    echo "$manual" | grep -oE '"SJ":"[^"]+"' | head -n 1 | sed 's/"SJ":"//; s/"$//'
    echo -e '\n'
    echo -e "COMMAND\t\t OPTION\t\t\t\t DETAIL"

    echo "$manual" | awk -F'"' -v RS='},' '
    /ENGL_CMGG/ && /KOREAN_CMGG/ && /DETAIL_CN/ {
        for(i=1; i<=NF; i++) {
            if($i == "ENGL_CMGG") engl=$(i+2)
            if($i == "KOREAN_CMGG") korean=$(i+2)
            if($i == "DETAIL_CN") {
                detail=$(i+2)
                gsub(/\\n/, "\n", detail)
                gsub(/\\t/,"\t\t", detail)
                gsub(/\\/,"", detail)
            }
        }
        printf "%-10s\t %-15s\t|\t %s\n\n", engl, korean, detail
    }'
}

# -help 파라미터가 있는 경우 사용법 출력
if [[ "$1" == "-help" || "$1" == "--help" || "$1" == "-h" ]]; then
    print_usage
    exit 0
fi

# 파라미터 파싱
while [[ "$#" -gt 0 ]]; do
    case $1 in
        -aihubapikey) aihubapikey="$2"; shift ;;
        -mode)
            mode="$2";
            if [[ "$mode" == "l" ]]; then
                if [[ "$3" =~ ^[0-9]+$ ]]; then
                    datasetkey="$3";
                    shift;
                fi
            elif [[ "$mode" == "pl" ]]; then
                if [[ "$3" =~ ^[0-9]+$ ]]; then
                    datapckagekey="$3";
                    shift;
                fi
            fi
            shift;
            ;;
        -datasetkey) datasetkey="$2"; shift ;;
        -filekey) filekeys="$2"; shift ;;
        -datapckagekey) datapckagekey="$2"; shift ;;
        *) echo "Unknown parameter passed: $1"; exit 1 ;;
    esac
    shift
done

# 필수값 체크
if [[ "$mode" == "d" && -z "$datasetkey" ]]; then
    echo "Error: datasetkey is required when mode is 'd'";
    exit 1;
elif [[ "$mode" == "pd" && -z "$datapckagekey" ]]; then
    echo "Error: datapckagekey is required when mode is 'pd'";
    exit 1;
fi

# 환경 변수 폴백
aihubapikey=${aihubapikey:-$AIHUB_APIKEY}
filekeys=${filekeys:-"all"}

# 다운로드 모드일 때 API 키 필수
if [[ "$mode" == "d" || "$mode" == "pd" ]]; then
    if [[ -z "$aihubapikey" ]]; then
        echo "Error: aihubapikey 가 필요합니다. -aihubapikey 또는 환경변수 AIHUB_APIKEY 를 설정하세요."
        exit 1
    fi
fi

# 기존 다운로드 파일 정리
cleanup() {
    if [ -e "download.tar" ]; then
        rm "download.tar"
        echo -e "\n다운로드가 중단되었습니다."
    fi
    exit 1
}

# ---------- 수정된 merge_parts ----------
# 핵심 변경: printf '%q' 제거, prefix 를 그대로 -name 패턴에 사용.
# 빈 결과면 절대 .part 파일을 건드리지 않음.
merge_parts() {
    local target_dir="$1"

    # .part* 파일에서 prefix 목록을 추출 (한글-안전)
    # 주의: macOS BSD sort 는 기본 locale 에서 서로 다른 한글을 같은 것으로 보고
    # sort -u 가 합쳐버리는 버그가 있어 LC_ALL=C 로 바이트 정렬을 강제한다.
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

        # 같은 prefix 의 part 파일들을 part 번호 기준으로 숫자 정렬해 수집
        # macOS BSD sort 는 -V 가 없어 awk 로 part 번호를 추출해 -n 정렬.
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

        # 임시 파일에 병합 → 크기 검증 → 성공 시에만 원본 위치로 이동 + part 삭제
        local tmp="${target_dir}/${prefix}.merging"
        if cat "${parts[@]}" > "$tmp" 2>/dev/null && [[ -s "$tmp" ]]; then
            mv -f "$tmp" "${target_dir}/${prefix}"
            rm -f "${parts[@]}"
            echo "  [ok] ${#parts[@]} part(s) merged → ${prefix}"
        else
            rm -f "$tmp"
            echo "  [FAIL] Merge produced empty/failed result for ${prefix} — .part files kept intact"
        fi
    done <<< "$prefixes"
}

# 다운로드
down_func() {
    local DOWN_URL="$1"

    http_response=$(curl -L -o "download.tar" -H "apikey:$aihubapikey" -w "\n%{http_code}" "$DOWN_URL?fileSn=$filekeys")
    curl_exit_code=$?
    http_status=$(echo "$http_response" | tail -n1)

    if [ $curl_exit_code -ne 0 ]; then
        echo "Download failed with curl exit code $curl_exit_code."
        [ -e download.tar ] && rm -f download.tar
        return 1
    fi

    if [ "$http_status" != "200" ]; then
        echo "Download failed with HTTP status $http_status."
        echo "Error msg:"
        cat download.tar 2>/dev/null
        rm -f download.tar
        return 1
    fi

    echo "Request successful with HTTP status $http_status."
    echo "Download successful."

    if ! tar -xvf download.tar; then
        echo "tar 해제 실패. download.tar 를 그대로 보존합니다."
        return 1
    fi

    echo '잠시 기다려 주세요 병합중 입니다. '

    # 모든 하위 폴더를 탐색하며 .part 파일이 있는 경우에 merge_parts 호출
    find . -type d | while IFS= read -r dir; do
        if find "$dir" -maxdepth 1 -name '*.part*' -print -quit | grep -q .; then
            merge_parts "$dir"
        fi
    done

    echo '병합이 완료 되었습니다. '
    rm -f download.tar
}

# mode에 따른 로직 수행
case $mode in
    d)
        trap cleanup SIGINT

        if [ -e "download.tar" ]; then
            TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
            mv "download.tar" "download_$TIMESTAMP.tar"
            echo "msg : download.tar 파일이 존재하여 download_$TIMESTAMP.tar로 백업하였습니다."
        fi

        DOWNLOAD_URL="$BASE_DOWNLOAD_URL/$datasetkey.do"
        down_func "$DOWNLOAD_URL"
        ;;
    l)
        if [[ $datasetkey ]]; then
            FILETREE_URL="$BASE_FILETREE_URL/$datasetkey.do"
            echo "Fetching file tree structure..."
            curl -s "$FILETREE_URL"
            echo
        else
            echo "Fetching dataset information..."
            curl -s "$DATASET_URL"
            echo
        fi
        ;;
    pl)
        if [[ $datapckagekey ]]; then
            PCKAGETREE_URL="$BASE_PCKAGETREE_URL/$datapckagekey.do"
            echo "Fetching datapckage file tree structure..."
            curl -s "$PCKAGETREE_URL"
            echo
        else
            echo "Fetching datapckage information..."
            curl -s "$DATAPCKAGE_URL"
            echo
        fi
        ;;
    pd)
        trap cleanup SIGINT

        if [ -e "download.tar" ]; then
            TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
            mv "download.tar" "download_$TIMESTAMP.tar"
            echo "msg : download.tar 파일이 존재하여 download_$TIMESTAMP.tar로 백업하였습니다."
        fi

        PCKAGE_DOWNLOAD_URL="$BASE_PCKAGE_DOWNLOAD_URL/$datapckagekey.do"
        down_func "$PCKAGE_DOWNLOAD_URL"
        ;;
    *)
        echo "Invalid mode. Please use 'pd','pl' for datapckage list,'d', 'l' for dataset list, 'l [datasetkey]' for file tree"
        exit 1
        ;;
esac
