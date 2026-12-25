#!/bin/bash
# Запуск с Mac: ./scripts/publish.sh [--check]
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "Ошибка — $*" >&2; exit 1; }
[[ $# == 0 || ( $# == 1 && $1 == --check ) ]] || fail "Используйте ./scripts/publish.sh [--check]"
[[ -z ${GITHUB_ACTIONS:-} ]] || fail "Запустите скрипт локально на Mac."
changes=$(git status --porcelain -- . ':(exclude)scripts/publish.sh')
[[ -z $changes ]] || fail "Сначала зафиксируйте изменения и отправьте их в main."

version=$(python3 - <<'PY'
import json, re, subprocess
def spec(name):
    return json.loads(subprocess.check_output(['pod', 'ipc', 'spec', name + '.podspec']))
ext, sdk = spec('PushPlatformExtension'), spec('PushPlatformSDK')
version = sdk['version']
source = {'git': 'https://github.com/pushplatform/pushpilot-sdk-ios.git', 'tag': 'v' + version}
if not (re.fullmatch(r'\d+\.\d+\.\d+', version) and ext['version'] == version
        and ext['name'] == 'PushPlatformExtension' and sdk['name'] == 'PushPlatformSDK'
        and sdk['dependencies'].get(ext['name']) == [version]
        and ext['source'] == sdk['source'] == source):
    raise SystemExit('Проверьте версии, зависимость и тег в обоих podspec.')
print(version)
PY
)
tag="v$version"
head=$(git rev-parse HEAD)
echo "iOS SDK $version · $head"
case "$(git remote get-url --push origin)" in
    https://github.com/pushplatform/pushpilot-sdk-ios.git|git@github.com:pushplatform/pushpilot-sdk-ios.git) ;;
    *) fail "Проверьте адрес origin для pushpilot-sdk-ios." ;;
esac
refs=$(git ls-remote origin refs/heads/main "refs/tags/$tag" "refs/tags/$tag^{}")
ref_sha() { awk -v ref="$1" '$2 == ref { print $1 }' <<<"$refs"; }
[[ $(ref_sha refs/heads/main) == "$head" ]] || fail "HEAD должен совпадать с main на GitHub."
remote_tag=$(ref_sha "refs/tags/$tag^{}")
remote_tag=${remote_tag:-$(ref_sha "refs/tags/$tag")}
local_tag=$(git rev-parse -q --verify "refs/tags/$tag^{commit}" || true)
for sha in "$remote_tag" "$local_tag"; do
    [[ -z $sha || $sha == "$head" ]] || fail "Тег $tag уже указывает на другой коммит."
done

repo=pushplatform/pushpilot-sdk-ios
url="https://github.com/$repo"
export GH_HOST=github.com
check=${1:-}
grep -Fq "static let version = \"$version\"" Sources/PushPlatformSDK/Core/DiagnosticReporter.swift ||
    fail "Версия в SDK отличается от $version."
[[ -f Package.swift ]] || fail "Отсутствует Package.swift."

# Public checks do not require a GitHub login. The publish path uses the user's gh session.
api() {
    if [[ $check == --check ]]; then
        curl -fsSL --retry 2 --max-time 30 "https://api.github.com/repos/$repo/$1"
    else
        gh api "repos/$repo/$1"
    fi
}
if [[ $check != --check ]]; then
    command -v gh >/dev/null || fail "Установите GitHub CLI через brew install gh."
    if ! gh auth status --hostname github.com >/dev/null 2>&1; then
        echo "Подтвердите вход в GitHub в браузере для создания релиза."
        gh auth login --hostname github.com --web --git-protocol https
    fi
fi

release_state=$(api 'releases?per_page=100' | python3 -c '
import json,sys
for r in json.load(sys.stdin):
    if r["tag_name"] == sys.argv[1]:
        print("draft" if r["draft"] or r["prerelease"] else "published")
        break
' "$tag")
if [[ $release_state == published ]]; then
    [[ -n $remote_tag ]] || fail "У релиза отсутствует тег. Проверьте репозиторий."
    echo "Релиз уже опубликован — $url/releases/tag/$tag"
    exit 0
fi
[[ -z $release_state ]] || fail "У $tag есть черновик или предварительный релиз. Проверьте его на GitHub."

# Check the push for this exact ref and revision. Never publish on a failed or missing run.
check_ci() {
    local ref=$1 state attempt
    echo "Проверяю ios-sdk-ci для ${ref}…"
    for ((attempt=0; attempt<12; attempt++)); do
        state=$(api "actions/workflows/ci.yml/runs?branch=$ref&event=push&head_sha=$head&per_page=1" |
            python3 -c '
import json,sys
runs = json.load(sys.stdin)["workflow_runs"]
if runs:
    run = runs[0]
    if run["head_sha"] != sys.argv[1]:
        raise SystemExit("CI проверял другой коммит.")
    print(run["id"], run["conclusion"] or run["status"])
' "$head")
        [[ -z $state && $check != --check ]] || break
        sleep 5
    done
    [[ -n $state ]] || fail "Не найден запуск ios-sdk-ci для $ref. Повторите команду позже."
    case "${state#* }" in
        success) return 0 ;;
        queued|waiting|pending|requested|in_progress)
            if [[ $check == --check ]]; then
                echo "Проверки ещё идут — $url/actions/runs/${state%% *}"
                return 0
            fi
            gh run watch "${state%% *}" --repo "$repo" --interval 15 --exit-status ;;
        *) fail "Проверки $ref не прошли — $url/actions/runs/${state%% *}" ;;
    esac
}

check_ci main
if [[ -z $remote_tag ]]; then
    if [[ $check == --check ]]; then
        echo "При выпуске будет создан тег $tag."
    else
        [[ -n $local_tag ]] || git tag "$tag" "$head"
        git push origin "refs/tags/$tag"
    fi
else
    echo "Использую существующий тег $tag."
fi
if [[ -n $remote_tag || $check != --check ]]; then
    check_ci "$tag"
fi
if [[ $check == --check ]]; then
    echo "GitHub Release $tag пока не создан. Изменений нет."
    exit 0
fi

# Recheck the remote tag after waiting for CI, including annotated tags.
refs=$(git ls-remote origin "refs/tags/$tag" "refs/tags/$tag^{}")
target=$(ref_sha "refs/tags/$tag^{}")
[[ ${target:-$(ref_sha "refs/tags/$tag")} == "$head" ]] || fail "Тег $tag изменился."

notes=$(awk -v v="$version" '/^# / {active=($2==v); next} active && !/Выпуск проверяет тег и публикует обе библиотеки CocoaPods/ {print}' CHANGELOG.md)
gh release create "$tag" --repo "$repo" --verify-tag --title "PushPilot iOS SDK $version" --notes-file - <<NOTES
$notes

### Swift Package Manager
В Xcode добавьте пакет \`$url.git\` версии \`$version\`. Для приложения выберите PushPlatformSDK, для Notification Service Extension выберите PushPlatformExtension.

### CocoaPods из Git
Добавьте обе строки в target приложения в Podfile. Если есть отдельный target Notification Service Extension, добавьте в него только строку PushPlatformExtension с тем же тегом.

\`\`\`ruby
pod 'PushPlatformExtension', :git => '$url.git', :tag => '$tag'
pod 'PushPlatformSDK', :git => '$url.git', :tag => '$tag'
\`\`\`
NOTES
echo "Готово — $url/releases/tag/$tag"
