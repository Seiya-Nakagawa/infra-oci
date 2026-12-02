#!/bin/bash
# 起動後に、ノード・Pod・データベースが復帰したことを確認する
# post-reboot-check.service から起動時に実行する。条件を満たさないまま制限時間に達した場合は失敗とする
set -uo pipefail

TIMEOUT_SEC="${TIMEOUT_SEC:-900}"
INTERVAL_SEC="${INTERVAL_SEC:-30}"
ADMIN_CONF="${ADMIN_CONF:-/etc/kubernetes/admin.conf}"

export KUBECONFIG="$ADMIN_CONF"
# systemd のサービスは HOME を持たない場合があるため、kubectl 向けに補う
export HOME="${HOME:-/root}"

# 満たさない条件を標準出力へ書く。すべて満たす場合は何も書かない
check() {
  local nodes pods
  # 標準エラーを混ぜない（該当なしのときの "No resources found" を異常と誤判定しないため）
  if ! nodes=$(kubectl get nodes --no-headers 2>/dev/null); then
    echo "ノード: API サーバへ接続できない"
    return
  fi
  [ -n "$nodes" ] || echo "ノード: 一覧が空"
  echo "$nodes" | awk '$2 != "Ready" {print "ノード: " $1 " が " $2}'

  if ! pods=$(kubectl get pods -A --no-headers --field-selector=status.phase!=Running,status.phase!=Succeeded 2>/dev/null); then
    echo "Pod: 取得に失敗"
  else
    echo "$pods" | awk 'NF {print "Pod: " $1 "/" $2 " が " $4}'
  fi

  systemctl is-active --quiet mysql || echo "MySQL: mysql.service が稼働していない"
}

START=$(date +%s)
while true; do
  PROBLEMS=$(check)
  if [ -z "$PROBLEMS" ]; then
    echo "再起動後の確認: 正常（ノード Ready、Pod 稼働または完了、MySQL 稼働）"
    exit 0
  fi
  if [ $(( $(date +%s) - START )) -ge "$TIMEOUT_SEC" ]; then
    echo "再起動後の確認: ${TIMEOUT_SEC} 秒以内に復帰しなかった" >&2
    echo "$PROBLEMS" >&2
    exit 1
  fi
  sleep "$INTERVAL_SEC"
done
