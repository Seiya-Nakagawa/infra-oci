#!/bin/bash
# アドオン（Flannel・local-path-provisioner・metrics-server・External Secrets Operator）と
# OCI CLI を、コードで指定したメジャーバージョン内の最新版へ更新する。
#
# 使い方:
#   addon-upgrade.sh                     日次の更新（addon-upgrade.timer から実行）
#   addon-upgrade.sh --dry-run           更新の有無と中止条件の判定のみ表示する
#   addon-upgrade.sh running <対象>       稼働中の版を表示する（未導入なら何も表示しない）
#   addon-upgrade.sh target <対象>        CD で適用する版を表示する（稼働中の版。未導入ならメジャーバージョン内の最新版）
#   addon-upgrade.sh render <対象> <版>   その版のマニフェストを標準出力へ書く
set -euo pipefail

CONF="${CONF:-/etc/addon-upgrade.conf}"
STATE_DIR="${STATE_DIR:-/var/lib/addon-upgrade}"
ADMIN_CONF="${ADMIN_CONF:-/etc/kubernetes/admin.conf}"
K8S_PATCH_FAILED="${K8S_PATCH_FAILED:-/var/lib/k8s-patch-upgrade/failed}"
BACKUP_ENV="${BACKUP_ENV:-/etc/mysql-backup.env}"
NOTIFY="${NOTIFY:-/usr/local/sbin/os-notify.sh}"
ROLLOUT_TIMEOUT="300s"

ADDONS=(flannel local-path-provisioner metrics-server external-secrets)

export KUBECONFIG="$ADMIN_CONF"
# systemd のサービスは HOME を持たない場合があるため、kubectl 向けに補う
export HOME="${HOME:-/root}"

# shellcheck source=/dev/null
source "$CONF"

log() { echo "$*"; }

# 対象ごとの定義 ----------------------------------------------------------

addon_repo() {
  case "$1" in
    flannel) echo "flannel-io/flannel" ;;
    local-path-provisioner) echo "rancher/local-path-provisioner" ;;
    metrics-server) echo "kubernetes-sigs/metrics-server" ;;
    external-secrets) echo "external-secrets/external-secrets" ;;
    *) echo "不明な対象: $1" >&2; return 1 ;;
  esac
}

addon_major() {
  case "$1" in
    flannel) echo "$FLANNEL_MAJOR" ;;
    local-path-provisioner) echo "$LOCAL_PATH_PROVISIONER_MAJOR" ;;
    metrics-server) echo "$METRICS_SERVER_MAJOR" ;;
    external-secrets) echo "$ESO_MAJOR" ;;
    *) echo "不明な対象: $1" >&2; return 1 ;;
  esac
}

# 稼働中のコンテナイメージ（タグ付き）を表示する。未導入の場合は何も表示しない
addon_image() {
  case "$1" in
    flannel)
      kubectl get ds -n kube-flannel kube-flannel-ds \
        -o jsonpath='{.spec.template.spec.containers[?(@.name=="kube-flannel")].image}' ;;
    local-path-provisioner)
      kubectl get deploy -n local-path-storage local-path-provisioner \
        -o jsonpath='{.spec.template.spec.containers[0].image}' ;;
    metrics-server)
      kubectl get deploy -n kube-system metrics-server \
        -o jsonpath='{.spec.template.spec.containers[0].image}' ;;
    external-secrets)
      kubectl get deploy -n default external-secrets \
        -o jsonpath='{.spec.template.spec.containers[0].image}' ;;
  esac 2> /dev/null || true
}

# 稼働中の版（先頭の v を除く）を表示する
addon_running() {
  local image
  image=$(addon_image "$1")
  [ -n "$image" ] || return 0
  echo "${image##*:}" | sed 's/^v//'
}

# 入れ替えの完了を待つ
addon_wait() {
  case "$1" in
    flannel)
      kubectl rollout status ds/kube-flannel-ds -n kube-flannel --timeout="$ROLLOUT_TIMEOUT" ;;
    local-path-provisioner)
      kubectl rollout status deploy/local-path-provisioner -n local-path-storage --timeout="$ROLLOUT_TIMEOUT" ;;
    metrics-server)
      kubectl rollout status deploy/metrics-server -n kube-system --timeout="$ROLLOUT_TIMEOUT" ;;
    external-secrets)
      local d
      for d in external-secrets external-secrets-webhook external-secrets-cert-controller; do
        kubectl rollout status "deploy/$d" -n default --timeout="$ROLLOUT_TIMEOUT"
      done ;;
  esac
}

# 指定の版のマニフェストを標準出力へ書く
render_manifest() {
  local name="$1" version="v${2#v}" dir
  case "$name" in
    flannel)
      curl -fsSL --retry 3 "https://github.com/flannel-io/flannel/releases/download/${version}/kube-flannel.yml" ;;
    local-path-provisioner)
      curl -fsSL --retry 3 "https://raw.githubusercontent.com/rancher/local-path-provisioner/${version}/deploy/local-path-storage.yaml" ;;
    external-secrets)
      curl -fsSL --retry 3 "https://github.com/external-secrets/external-secrets/releases/download/${version}/external-secrets.yaml" ;;
    metrics-server)
      # 上流のマニフェストに、kubelet の証明書検証を省略する引数を追加する
      dir=$(mktemp -d)
      cat > "$dir/kustomization.yaml" << EOF
resources:
  - https://github.com/kubernetes-sigs/metrics-server/releases/download/${version}/components.yaml
patches:
  - target:
      kind: Deployment
      name: metrics-server
    patch: |-
      - op: add
        path: /spec/template/spec/containers/0/args/-
        value: --kubelet-insecure-tls
EOF
      kubectl kustomize "$dir"
      rm -rf "$dir" ;;
    *) echo "不明な対象: $name" >&2; return 1 ;;
  esac
}

# 版の選び方 ---------------------------------------------------------------

# 配布元の正式リリースのうち、指定のメジャーバージョンの版を昇順で表示する（先頭の v を除く）
stable_versions() {
  local repo="$1" major="$2"
  curl -fsSL --retry 3 "https://api.github.com/repos/${repo}/releases?per_page=100" \
    | jq -r '.[] | select(.draft == false and .prerelease == false) | .tag_name' \
    | { grep -E "^v${major}\.[0-9]+\.[0-9]+$" || true; } \
    | sed 's/^v//' \
    | sort -V
}

# 標準入力の版の一覧（昇順）から、現在の版の次に適用する版を表示する。更新がない場合は何も表示しない
#   - マイナーバージョンは 1 回に 1 つだけ上げ、そのマイナーバージョンの最新パッチを適用する
#   - 上のマイナーバージョンがない場合は、現在のマイナーバージョンの最新パッチ
#   - 現在のメジャーバージョンが指定より小さい場合は、指定のメジャーバージョンの最小のマイナーバージョンの最新パッチ
next_version() {
  local current="$1" major="$2"
  awk -F. -v cur="$current" -v major="$major" '
    BEGIN { split(cur, c, ".") }
    { mi[NR] = $2 + 0; pa[NR] = $3 + 0 }
    END {
      if (c[1] + 0 > major + 0) exit
      lower = (c[1] + 0 < major + 0)
      target = -1
      for (i = 1; i <= NR; i++) {
        if (lower || mi[i] > c[2] + 0) {
          if (target < 0 || mi[i] < target) target = mi[i]
        }
      }
      if (target < 0) target = c[2] + 0
      best = -1
      for (i = 1; i <= NR; i++) if (mi[i] == target && pa[i] > best) best = pa[i]
      if (best < 0) exit
      if (!lower && target == c[2] + 0 && best <= c[3] + 0) exit
      print major "." target "." best
    }'
}

# 失敗の通知・記録 -----------------------------------------------------------

notify() {
  local title="$1" body="$2"
  "$NOTIFY" "$title" "$body" || log "通知の発行に失敗しました: $title"
}

marker_path() { echo "$STATE_DIR/failed-$1"; }

# 適用・成功の確認に失敗した場合のみ、記録を作る（取得・描画の失敗は対象を変更していないため作らない）
fail_with_marker() {
  local name="$1" detail="$2"
  mkdir -p "$STATE_DIR"
  echo "$(date '+%F %T') $detail" > "$(marker_path "$name")"
  notify "アドオン自動更新失敗: $name" \
    "$detail 原因に対処したうえで $(marker_path "$name") を削除するまで、この対象の自動更新を再開しません。ホスト上で journalctl -u addon-upgrade.service を確認してください。"
}

# 更新の処理 -----------------------------------------------------------------

upgrade_addon() {
  local name="$1" dry_run="$2"
  local repo major current versions target manifest

  repo=$(addon_repo "$name")
  major=$(addon_major "$name")

  if [ -e "$(marker_path "$name")" ]; then
    log "$name: 失敗の記録があるため更新しません（$(marker_path "$name")）"
    return 0
  fi

  current=$(addon_running "$name")
  if [ -z "$current" ]; then
    log "$name: 未導入のため更新しません（導入は CD が行います）"
    return 0
  fi

  if ! versions=$(stable_versions "$repo" "$major"); then
    log "$name: 配布元の版の取得に失敗しました"
    [ "$dry_run" = "1" ] || notify "アドオン自動更新失敗: $name" "配布元（${repo}）の版の取得に失敗しました。対象は変更していません。翌日に再実行します。"
    return 0
  fi

  target=$(echo "$versions" | next_version "$current" "$major")
  if [ -z "$target" ]; then
    log "$name: 最新です（$current）"
    return 0
  fi

  if [ "$dry_run" = "1" ]; then
    log "$name: $current → $target に更新します（--dry-run のため実行しません）"
    return 0
  fi

  manifest=$(mktemp)
  if ! render_manifest "$name" "$target" > "$manifest"; then
    rm -f "$manifest"
    log "$name: v$target のマニフェストの取得に失敗しました"
    notify "アドオン自動更新失敗: $name" "v${target} のマニフェストを取得できませんでした。対象は変更していません。翌日に再実行します。"
    return 0
  fi

  log "$name: $current → $target に更新します"
  if ! kubectl apply --server-side --force-conflicts -f "$manifest"; then
    rm -f "$manifest"
    fail_with_marker "$name" "${current} から ${target} への適用に失敗しました。"
    return 0
  fi
  rm -f "$manifest"

  if ! addon_wait "$name"; then
    fail_with_marker "$name" "${target} へ適用しましたが、入れ替えが ${ROLLOUT_TIMEOUT} 以内に完了しませんでした。"
    return 0
  fi
  log "$name: $target へ更新しました"
}

upgrade_oci_cli() {
  local dry_run="$1"
  local name="oci-cli" major="$OCI_CLI_MAJOR" pip current latest spec out

  # shellcheck source=/dev/null
  source "$BACKUP_ENV"
  pip="$(dirname "$OCI_CLI_BIN")/pip"
  spec="oci-cli>=${major},<$((major + 1))"

  if [ -e "$(marker_path "$name")" ]; then
    log "$name: 失敗の記録があるため更新しません（$(marker_path "$name")）"
    return 0
  fi

  current=$("$pip" show oci-cli 2> /dev/null | awk '/^Version:/ {print $2}') || true
  if [ -z "$current" ]; then
    log "$name: 未導入のため更新しません（導入は CD が行います）"
    return 0
  fi

  if [ "$dry_run" = "1" ]; then
    out=$("$pip" install --dry-run --upgrade --disable-pip-version-check "$spec" 2> /dev/null) || true
    latest=$(echo "$out" | sed -n 's/^Would install .*oci-cli-\([0-9][^ ]*\).*/\1/p')
    if [ -n "$latest" ]; then
      log "$name: $current → $latest に更新します（--dry-run のため実行しません）"
    else
      log "$name: 最新です（$current）"
    fi
    return 0
  fi

  if ! out=$("$pip" install --quiet --upgrade --disable-pip-version-check "$spec" 2>&1); then
    echo "$out" >&2
    fail_with_marker "$name" "OCI CLI の更新（pip install）に失敗しました。"
    return 0
  fi

  if ! "$OCI_CLI_BIN" --version > /dev/null 2>&1; then
    fail_with_marker "$name" "OCI CLI を更新しましたが、oci --version が実行できません。"
    return 0
  fi

  latest=$("$pip" show oci-cli | awk '/^Version:/ {print $2}')
  if [ "$latest" = "$current" ]; then
    log "$name: 最新です（$current）"
  else
    log "$name: $current → $latest へ更新しました"
  fi
}

# 更新を行ってよい状態かを確認する。満たさない場合は理由を表示して失敗を返す
check_preconditions() {
  local not_ready
  if [ -e "$K8S_PATCH_FAILED" ]; then
    log "Kubernetes のパッチ更新の失敗の記録があるため、更新しません（$K8S_PATCH_FAILED）"
    return 1
  fi
  not_ready=$(kubectl get nodes --no-headers | awk '$2 != "Ready" {print $1}')
  if [ -n "$not_ready" ]; then
    log "Ready でないノードがあるため、更新しません: $not_ready"
    return 1
  fi
}

daily() {
  local dry_run="$1" name
  if ! check_preconditions; then
    return 0
  fi
  for name in "${ADDONS[@]}"; do
    upgrade_addon "$name" "$dry_run"
  done
  upgrade_oci_cli "$dry_run"
}

case "${1:-}" in
  "") daily 0 ;;
  --dry-run) daily 1 ;;
  running) addon_running "${2:?対象を指定してください}" ;;
  target)
    name="${2:?対象を指定してください}"
    current=$(addon_running "$name")
    if [ -n "$current" ]; then
      echo "$current"
    else
      stable_versions "$(addon_repo "$name")" "$(addon_major "$name")" | tail -n 1
    fi ;;
  render) render_manifest "${2:?対象を指定してください}" "${3:?版を指定してください}" ;;
  *) echo "使い方: $0 [--dry-run | running <対象> | target <対象> | render <対象> <版>]" >&2; exit 2 ;;
esac
