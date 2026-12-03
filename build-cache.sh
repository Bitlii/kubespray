#!/usr/bin/env bash
#
# build-cache.sh —— 按 files.list / images.list 生成 kubespray 的缓存目录
#
#   文件：完全按 files.list 里的 URL 下载（不增删改），保存名与 kubespray 中该 URL
#         对应的 download.dest basename 一致，并按 kubespray 的 checksum 做 sha256 校验。
#         文件名/校验值通过 ansible-playbook 从 kubespray 变量里实时算出。
#   镜像：按 images.list，逐个导出 linux/amd64 + linux/arm64 双平台 OCI archive，
#         文件名 = <repo>_<tag>.tar；导出用 ctr image export，导入用 nerdctl image load 实测。
#
# 依赖：bash 4+ / curl / tar / ansible-playbook / nerdctl / ctr（不需要 python3）
#
# 用法：
#   ./build-cache.sh -l <list 目录> -c <缓存目录> [选项]
#   例如：
#     ./build-cache.sh -l contrib/offline/temp -c kubespray_cache/
#
#   -l, --lists DIR        files.list 与 images.list 所在目录
#                          （默认：当前目录下 contrib/offline/temp）
#   -c, --cache DIR        缓存保存目录（默认：当前目录下 kubespray_cache）
#   -r, --repo DIR         kubespray 仓库根目录（默认：当前目录）
#   -i, --inventory PATH   inventory（默认：<repo>/inventory/my/host.yml，没有则 localhost,）
#   -e, --extra-vars STR   透传给 ansible-playbook（如 "kube_version=1.33.11"）
#       --ansible-playbook 指定 ansible-playbook 路径（不在 PATH 时）
#   -f, --files-only       只处理文件
#   -m, --images-only      只处理镜像
#   -n, --limit N          每部分最多 N 项（冒烟测试用）
#       --force            已存在也重新下载/导出
#       --verify-existing  对已存在的镜像包也做一次 nerdctl load 验证（不重新导出）
#       --no-checksum      不校验文件 sha256
#       --no-verify        跳过镜像的 nerdctl load 验证
#       --dry-run          只打印要做什么，不写磁盘
#   -h, --help
#
set -Eeuo pipefail

LISTS_DIR=""
CACHE_DIR=""
REPO_DIR=""
INVENTORY=""
EXTRA_VARS=""
ANSIBLE_BIN=""
DO_FILES=1
DO_IMAGES=1
LIMIT=0
FORCE=0
CHECKSUM=1
VERIFY=1
VERIFY_EXISTING=0
DRY_RUN=0
ARCHS=(amd64 arm64)
WORK=""
LOG=""
REPORT=""
declare -a ERRORS=()

log() { printf '%s %s\n' "$(date '+%H:%M:%S')" "$*"; }
warn() { printf '%s [WARN] %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
die() { warn "$*"; exit 2; }

usage() { sed -n '2,/^set -Eeuo/p' "${BASH_SOURCE[0]}" | grep '^#' | sed 's/^# \{0,1\}//'; exit 0; }
trap '[ -n "${WORK}" ] && rm -rf "${WORK}"' EXIT

# 校验 sha256：Linux 用 sha256sum，macOS 用 shasum
sha_ok() {
  local h=${1#sha256:} f=$2
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s  %s\n' "${h}" "${f}" | sha256sum -c --status -
  else
    printf '%s  %s\n' "${h}" "${f}" | shasum -a 256 -c >/dev/null 2>&1
  fi
}

while [ $# -gt 0 ]; do
  case "$1" in
    -l|--lists)         LISTS_DIR=$2; shift 2 ;;
    -c|--cache)         CACHE_DIR=$2; shift 2 ;;
    -r|--repo)          REPO_DIR=$2; shift 2 ;;
    -i|--inventory)     INVENTORY=$2; shift 2 ;;
    -e|--extra-vars)    EXTRA_VARS=$2; shift 2 ;;
    --ansible-playbook) ANSIBLE_BIN=$2; shift 2 ;;
    -f|--files-only)    DO_IMAGES=0; shift ;;
    -m|--images-only)   DO_FILES=0; shift ;;
    -n|--limit)         LIMIT=$2; shift 2 ;;
    --force)            FORCE=1; shift ;;
    --verify-existing)  VERIFY_EXISTING=1; shift ;;
    --no-checksum)      CHECKSUM=0; shift ;;
    --no-verify)        VERIFY=0; shift ;;
    --dry-run)          DRY_RUN=1; shift ;;
    -h|--help)          usage ;;
    *)                  die "未知参数: $1（-h 查看帮助）" ;;
  esac
done

REPO_DIR=${REPO_DIR:-${PWD}}
LISTS_DIR=${LISTS_DIR:-${REPO_DIR}/contrib/offline/temp}
CACHE_DIR=${CACHE_DIR:-${REPO_DIR}/kubespray_cache}
FILES_LIST="${LISTS_DIR}/files.list"
IMAGES_LIST="${LISTS_DIR}/images.list"

[ -d "${REPO_DIR}/roles/download" ] || die "${REPO_DIR} 不是 kubespray 仓库根目录（用 -r 指定）"
[ "${DO_FILES}" -eq 1 ] && [ ! -f "${FILES_LIST}" ] && die "找不到 ${FILES_LIST}"
[ "${DO_IMAGES}" -eq 1 ] && [ ! -f "${IMAGES_LIST}" ] && die "找不到 ${IMAGES_LIST}"
[ "${DO_IMAGES}" -eq 1 ] && { command -v nerdctl >/dev/null || die "缺少 nerdctl"; command -v ctr >/dev/null || die "缺少 ctr"; }

ANSIBLE_BIN=${ANSIBLE_BIN:-ansible-playbook}
if [ "${DO_FILES}" -eq 1 ] && ! command -v "${ANSIBLE_BIN}" >/dev/null; then
  die "找不到 ${ANSIBLE_BIN}（用 --ansible-playbook 指定）"
fi
[ -n "${INVENTORY}" ] || INVENTORY="${REPO_DIR}/inventory/my/host.yml"
[ -f "${INVENTORY}" ] || INVENTORY="localhost,"

mkdir -p "${CACHE_DIR}/images"
WORK=$(mktemp -d)
LOG="${CACHE_DIR}/build-cache.log"
REPORT="${CACHE_DIR}/build-cache-report.txt"
: >"${LOG}"

log "lists : ${LISTS_DIR}"
log "cache : ${CACHE_DIR}"
log "repo  : ${REPO_DIR}"
log "archs : ${ARCHS[*]}"

# ------------------------------------------------------------------ 文件名 + checksum
# 用 kubespray 自己的变量算出 URL -> 缓存文件名 / checksum（dest 里带 image_arch，故分架构算）
render_map() {
  cat >"${WORK}/dump.yml" <<'YAML'
---
- hosts: localhost
  gather_facts: true
  become: false
  roles:
    - {role: kubespray_defaults, when: false}
    - {role: download, when: false}
  tasks:
    - set_fact:
        image_arch: "{{ cache_arch }}"
        ansible_architecture: "{{ cache_ansible_arch }}"
        ansible_system: "Linux"
        download_localhost: true
    - template:
        src: "{{ cache_work }}/map.j2"
        dest: "{{ cache_work }}/map.{{ cache_arch }}"
YAML
  cat >"${WORK}/map.j2" <<'J2'
{% for _item in downloads | dict2items %}{% set _v = _item.value %}{% if _v.url is defined and _v.dest is defined %}{{ _v.url }}|{{ _v.dest | basename }}|{{ _v.checksum | default('', true) }}
{% endif %}{% endfor %}
J2

  local arch ansible_arch
  local -a xargs=()
  [ -n "${EXTRA_VARS}" ] && xargs=(-e "${EXTRA_VARS}")

  for arch in "${ARCHS[@]}"; do
    case "${arch}" in
      amd64) ansible_arch=x86_64 ;;
      arm64) ansible_arch=aarch64 ;;
    esac
    log "计算缓存文件名与 checksum (${arch})"
    ( cd "${REPO_DIR}" && "${ANSIBLE_BIN}" -i "${INVENTORY}" -c local \
        -e "cache_arch=${arch}" -e "cache_ansible_arch=${ansible_arch}" \
        -e "cache_work=${WORK}" ${xargs[@]+"${xargs[@]}"} \
        "${WORK}/dump.yml" ) >>"${LOG}" 2>&1 ||
      die "渲染 ${arch} 映射失败，见 ${LOG}"
    [ -s "${WORK}/map.${arch}" ] || die "${WORK}/map.${arch} 为空"
  done
}

# $1=url $2=字段(2=文件名 3=checksum)；-darwin- 是 macOS 上生成 list 的笔误，自动纠正
lookup() {
  local url=$1 field=$2 arch out u
  for u in "${url}" "${url//-darwin-/-linux-}"; do
    for arch in "${ARCHS[@]}"; do
      out=$(awk -F'|' -v u="${u}" '$1==u {print $'"${field}"'; exit}' "${WORK}/map.${arch}")
      [ -n "${out}" ] && { printf '%s' "${out}"; return 0; }
    done
  done
  return 1
}

# ------------------------------------------------------------------ 文件
download_files() {
  local url name cksum dest tmp n=0 total
  local -a urls=()
  declare -A seen=()

  while IFS= read -r url || [ -n "${url}" ]; do
    url=${url%$'\r'}
    url=${url#"${url%%[![:space:]]*}"}
    url=${url%"${url##*[![:space:]]}"}
    [ -z "${url}" ] && continue
    case "${url}" in \#*) continue ;; esac
    [ -n "${seen[${url}]:-}" ] && continue
    seen[${url}]=1
    urls+=("${url}")
  done <"${FILES_LIST}"

  total=${#urls[@]}
  log "files.list: ${total} 个 URL"
  [ "${total}" -eq 0 ] && return 0

  for url in ${urls[@]+"${urls[@]}"}; do
    [ "${LIMIT}" -gt 0 ] && [ "${n}" -ge "${LIMIT}" ] && break
    n=$((n + 1))

    if ! name=$(lookup "${url}" 2); then
      warn "kubespray 中不存在该 URL，无法确定缓存名: ${url}"
      ERRORS+=("unmapped: ${url}")
      continue
    fi
    cksum=$(lookup "${url}" 3 || true)
    dest="${CACHE_DIR}/${name}"
    tmp="${CACHE_DIR}/.${name}.part"

    if [ -s "${dest}" ] && [ "${FORCE}" -eq 0 ]; then
      if [ "${CHECKSUM}" -eq 1 ] && [ -n "${cksum}" ] && ! sha_ok "${cksum}" "${dest}"; then
        warn "checksum 不符，重新下载: ${name}"
      else
        log "skip: ${name}"
        continue
      fi
    fi

    log "${name}  <=  ${url}"
    [ "${DRY_RUN}" -eq 1 ] && continue

    if ! curl -fL --connect-timeout 20 --retry 3 --retry-delay 2 -o "${tmp}" "${url}" >>"${LOG}" 2>&1; then
      warn "下载失败: ${url}"
      ERRORS+=("download: ${url}")
      rm -f "${tmp}"
      continue
    fi
    if [ "${CHECKSUM}" -eq 1 ] && [ -n "${cksum}" ] && ! sha_ok "${cksum}" "${tmp}"; then
      warn "checksum 校验失败: ${name}（期望 ${cksum}）"
      ERRORS+=("checksum: ${url}")
      rm -f "${tmp}"
      continue
    fi
    mv -f "${tmp}" "${dest}"
  done
}

# ------------------------------------------------------------------ 镜像
image_filename() { printf '%s.tar' "${1//[\/:]/_}"; }

# 与 kubespray 的导入路径保持一致：nerdctl image load
verify_load() {
  local out=$1 img=$2
  [ "${VERIFY}" -eq 0 ] && return 0
  [ "${DRY_RUN}" -eq 1 ] && return 0
  if nerdctl -n k8s.io image load <"${out}" >>"${LOG}" 2>&1; then
    log "verify OK: $(basename "${out}")"
  else
    warn "nerdctl load 失败: $(basename "${out}")（可用 --force 重新导出）"
    ERRORS+=("load: ${img}")
  fi
}

build_images() {
  local img name out built n=0 total a
  local -a images=() pargs=()
  for a in "${ARCHS[@]}"; do pargs+=(--platform "linux/${a}"); done

  while IFS= read -r img || [ -n "${img}" ]; do
    img=${img%$'\r'}
    img=${img//[[:space:]]/}
    [ -z "${img}" ] && continue
    case "${img}" in \#*) continue ;; esac
    images+=("${img}")
  done <"${IMAGES_LIST}"

  total=${#images[@]}
  log "images.list: ${total} 个镜像"
  [ "${total}" -eq 0 ] && return 0

  for img in ${images[@]+"${images[@]}"}; do
    [ "${LIMIT}" -gt 0 ] && [ "${n}" -ge "${LIMIT}" ] && break
    n=$((n + 1))

    name=$(image_filename "${img}")
    out="${CACHE_DIR}/images/${name}"
    built=0

    if [ -s "${out}" ] && [ "${FORCE}" -eq 0 ]; then
      log "skip: images/${name}"
      # 默认不重复 load；加 --verify-existing 则对已有包也做一次导入验证
      [ "${VERIFY_EXISTING}" -eq 1 ] && verify_load "${out}" "${img}"
    else
      log "pull+export (${ARCHS[*]}): ${img}"
      [ "${DRY_RUN}" -eq 1 ] && continue
      # 两个平台都要拉到本地，export 时任一平台缺失会直接失败，等价于完整性校验
      if ! nerdctl -n k8s.io pull --quiet --unpack=false "${pargs[@]}" "${img}" >>"${LOG}" 2>&1; then
        warn "拉取失败（可能缺某个架构）: ${img}"
        ERRORS+=("pull: ${img}")
        continue
      fi
      if ! ctr -n k8s.io image export "${pargs[@]}" "${out}.part" "${img}" >>"${LOG}" 2>&1; then
        warn "导出失败: ${img}"
        ERRORS+=("export: ${img}")
        rm -f "${out}.part"
        continue
      fi
      mv -f "${out}.part" "${out}"
      built=1
    fi

    [ "${built}" -eq 1 ] && verify_load "${out}" "${img}"
    true
  done
}

# ------------------------------------------------------------------ main
if [ "${DO_FILES}" -eq 1 ]; then
  render_map
  download_files
fi
[ "${DO_IMAGES}" -eq 1 ] && build_images

{
  echo "===== summary ====="
  echo "cache  : ${CACHE_DIR}"
  echo "files  : $(find "${CACHE_DIR}" -maxdepth 1 -type f ! -name '.*.part' | wc -l)"
  echo "images : $(find "${CACHE_DIR}/images" -maxdepth 1 -name '*.tar' | wc -l)"
  echo "log    : ${LOG}"
  if [ "${#ERRORS[@]}" -gt 0 ]; then
    echo "result : FAILED"
    printf 'error  : %s\n' "${ERRORS[@]}"
  else
    echo "result : OK"
  fi
} | tee "${REPORT}"

[ "${#ERRORS[@]}" -eq 0 ] || exit 1
