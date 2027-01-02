# Kubernetes詳細設計書

## 1. 概要

本ドキュメントは、OCI上の Ubuntu 24.04 LTS インスタンスにおいて構築する Kubernetes (k8s) クラスターの詳細設計を定める。個人開発向けにリソース効率を重視し、シングルノード構成から開始しつつ、標準的なツールセットを備えた環境を実現する。

## 2. 構成・インストール

### 2.1. コンテナランタイム (containerd)

- **ランタイム**: `containerd`
- **設定方針**:
  - `SystemdCgroup = true` を有効化し、OS のリソース管理と統合。
  - 必要最小限のプラグインのみを有効化。

### 2.2. Kubernetes コンポーネント

- **構築ツール**: `kubeadm`, `kubelet`, `kubectl`
- **バージョン**: 最新の安定版（LTS またはその1つ前を推奨）
- **リポジトリ**: Google の公式 APT リポジトリを使用。
- **署名鍵**: 配布元の鍵には期限がある。Ansible の実適用時と、パッチ自動更新の毎日の実行時に配布元の鍵と照合し、異なる場合は置き換える。自動更新では指紋が同じ鍵のみを置き換える。

### 2.3. クラスター構成

- **ノード形態**: シングルノード（Control Plane と Worker を同一ノードに配置）。
- **Taint 解除**: `node-role.kubernetes.io/control-plane:NoSchedule` を解除し、マスターノード上での Pod 実行を許可する。

## 3. 詳細設計

### 3.1. クラスタ構成単位

本プロジェクトでは、リソース効率を最優先し、本来分離されるべきコントロールプレーンとワーカーノードを1つのインスタンスに集約する。

#### 3.1.1. 一般的なクラスタ構成 (マルチノード)

高可用性 (HA) を重視した構成では、コントロールプレーンを冗長化し、ワーカーノードを分離する。

```mermaid
graph TD
    subgraph "Control Plane (Master Nodes)"
        CP1[API Server / etcd / Scheduler]
        CP2[API Server / etcd / Scheduler]
    end

    subgraph "Worker Nodes"
        W1[Kubelet / Pods]
        W2[Kubelet / Pods]
        W3[Kubelet / Pods]
    end

    LB[External Load Balancer] --> CP1
    LB --> CP2
    CP1 -.-> W1
    CP1 -.-> W2
    CP1 -.-> W3
```

#### 3.1.2. 本プロジェクトの構成 (シングルノード)

個人開発・学習用として、1台のOCIインスタンスに全コンポーネントを配置する。

```mermaid
graph TD
    subgraph "OCI Instance (Ubuntu 24.04)"
        subgraph "Kubernetes Stack"
            CP[Control Plane Components]
            W[Worker Components / Kubelet]
            Pods[User Applications / Add-ons]
        end
        CP --- W
        W --- Pods
    end

    User((User)) -->|SSH/HTTPS| OCI[OCI Gateway / Security List]
    OCI --> CP
```

- **構成の差異**:
  - **可用性**: シングルノードのため、インスタンス障害時は全サービスが停止する。
  - **リソース**: マスターコンポーネントとアプリがメモリ/CPUを競合するため、適切な Resource Quota の設定が重要となる。
  - **運用**: `Taint` を解除することで、マスター上での Pod 実行を許可している（2.3項参照）。

### 3.2. Kubernetesクラスタ・コントロールプレーン構成

kubeadmを使用して構成されるコントロールプレーンの基本方針。

- **API Server**: 外部公開範囲の制限（OCI Security Listによる制御）。
- **Etcd**: ローカルストレージを使用したシングル構成。

#### 3.2.1. アクセス制御：RBAC & 認証

- **認証**: X.509証明書およびServiceAccountトークン。
- **認可**: RBAC (Role-Based Access Control) を基本とし、最小権限の原則を適用。

### 3.3. ワーカー構成

ワーカーとしてPodを実行するためのコンポーネント（kubelet）およびホストOSレベルの設計方針。

#### 3.3.1. Kubelet構成（ワーカーコンポーネント）

- **Cgroup Driver**: OS(systemd)との整合性を保つため `systemd` を使用。
- **Eviction閾値**: ディスク空き容量不足等の際のPod強制退避（Eviction）条件をデフォルト値から必要に応じて調整。

#### 3.3.2. ノード運用設定

- **カーネルパラメータ**: `br_netfilter` 等、k8sの動作に必要なネットワーク設定の有効化。

### 3.4. Kubernetes構成

#### 3.4.1. Kubernetes構成：Namespace

- **方針**: 全サービスのワークロードは共有Namespace（`app-prod`）に配置する。基盤コンポーネントは用途ごとに別Namespaceとする。環境分離（dev/staging）は行わず、本番のみの構成とする。
- **構成例**:
  - `app-prod`: 全サービスのワークロード、共有Gateway・HTTPRoute、共有TLS証明書
  - `envoy-gateway-system`: Envoy Gateway（コントローラーと、Gateway から作成される Envoy Proxy）
  - `monitoring`: 監視系（Metrics Server等）
- **Pod readiness gate**: LBなしのシングルノード構成のため使用しない。標準の `readinessProbe` で代替する。

#### 3.4.2. Kubernetes構成：Deployment

- **Graceful Shutdown対応**: `terminationGracePeriodSeconds` を適切に設定（デフォルト30秒、アプリ特性に応じ調整）。
- **Pod分散配置対応**: シングルノードのため現在は効果が限定的だが、`podAntiAffinity` 等の設定を標準化。

#### 3.4.3. Kubernetes構成：Job

- 定期バッチ処理や初期化処理に使用。`backoffLimit` を適切に設定。

#### 3.4.4. Kubernetes構成：DaemonSet

- ログ収集（Fluent-bit等）や監視エージェントに使用。

#### 3.4.5. Kubernetes構成：Service

- **Type**: `ClusterIP` を基本とし、外部公開は Gateway を経由。
- **DNS**: CoreDNSによる内部サービス解決。

#### 3.4.6. Kubernetes構成：Gateway

- **Gateway API 実装**: Envoy Gateway。Gateway API の CRD は Envoy Gateway の配布マニフェストに含まれるものを使う。cert-manager の起動時に CRD が存在するよう、先に導入する。
- **公開方式**: Envoy Proxy の `hostPort` でノードの 80/443 を受ける（シングルノード環境）。Envoy Proxy は 1024 以上の専用ポート（10080/10443）で待ち受け、`hostPort` の 80/443 を割り当てる。Envoy Proxy の起動方法は EnvoyProxy リソース（GatewayClass の `parametersRef` で指定）で定める。
- **外部アクセス**: OCIのセキュリティ・リストで 80/443 ポートを開放し、外部から Envoy Proxy に直接アクセスする（ホストOS上のNginxは使用しない）。Service は `ClusterIP` とし、LoadBalancer は使わない。
- **SSL/TLS 終端**: Gateway の HTTPS リスナーで SSL 終端を実施し、`cert-manager` による Let's Encrypt 証明書の自動管理を行う。HTTP-01 の検証は、cert-manager の `gatewayHTTPRoute` ソルバーが HTTP リスナーへ一時的な HTTPRoute を作成して行う。cert-manager は Gateway API の HTTP-01 に対応する版とし、Gateway API の対応を有効にする。
- **HTTP から HTTPS への転送**: HTTP リスナーに、全リクエストを HTTPS へリダイレクトする HTTPRoute を置く。HTTP-01 の検証用 HTTPRoute はこれより優先して一致する。
- **Gateway リソース**: 共有Namespace（`app-prod`）に1つだけ作成し、HTTP（80）と HTTPS（443）のリスナーを持つ。Ansible の kubernetes ロールで適用する。
- **HTTPRoute リソース**: 共有Namespace（`app-prod`）に作成し、全サービスのホスト名・パスのルーティングを集約する。パスプレフィックスで受けたリクエストは、プレフィックスを除去してバックエンドへ転送する（URLRewrite）。サービスの追加・削除時はこのルーティングを更新する。
- **リクエストボディの上限**: Gateway では設けず、各サービスのアプリケーションで制限する。
- **ホスト名**: メインのホスト（`technohonesty.com`、パスプレフィックスで振り分け）に加え、サブドメインのホストをルート（`/`）で公開できる。割り当ては[台帳](../02.design/99.appendix/ホスト名・パス割り当て台帳.md)に従う。
- **TLS 証明書**: 共有Gateway用の Certificate を基盤側で1つ管理し、全ホスト名を含める。HTTPS リスナーがこの Secret を参照する。各サービスは Gateway・HTTPRoute・Certificate を作成しない。

#### 3.4.7. Kubernetes構成：ConfigMap

- アプリケーション設定値の管理（ホストOS上のNginx関連定義ファイル等は管理しない）。

#### 3.4.8. Kubernetes構成：Secret

- 機密情報（パスワード、APIキー）の一次保管。k8s標準のSecretを使用。

#### 3.4.9. Kubernetes構成：SecretStore

- 外部シークレットマネージャー（OCI Vault等）との接続定義。

#### 3.4.10. Kubernetes構成：External Secret

- **役割**: `External Secrets Operator` を使用し、外部マネージャー（Vault）から k8s Secret へ自動同期。
- **Secret / SecretStore / External Secretの役割**:
  - `SecretStore`: 接続情報の定義。
  - `ExternalSecret`: どの値を同期するかの定義。
  - `Secret`: アプリが実際に参照するリソース。

#### 3.4.11. Kubernetes構成：Horizontal Pod Autoscaler (HPA)

- CPU/Memory使用率に基づくスケーリング。
- **stabilizationWindowSeconds**: スケーリングの頻度を抑え、フラッピングを防止するために設定。

#### 3.4.12. Kubernetes構成：ServiceAccount

- アプリケーションPodがAPIサーバーや他リソースにアクセスするための識別子。Namespaceごとに適切に管理。

#### 3.4.13. Kubernetes構成：Pod Disruption Budget (PDB)

- ノードメンテナンス時の最小可用Pod数を定義（シングルノードでは主に学習・定義目的）。

#### 3.4.14. Kubernetes構成：NodeClass

- ノード属性の定義。OCIインスタンスのシェイプやラベルの管理方針。

#### 3.4.15. Kubernetes構成：NodePool

- **Node Graceful Shutdown対応**: `kubelet` の設定により、OS終了時のPod安全停止を担保。

#### 3.4.16. Kubernetes構成：アドオン構成

- **CNI (Network)**: `Calico` または `Flannel` (Pod CIDR: 10.244.0.0/16)
- **CSI (Storage)**: `local-path-provisioner` (Rancher) による動的PVプロビジョニング。
- **Monitoring**: `Metrics Server` によるリソース監視。

## 4. セキュリティ・運用

- **API Server保護**: OCIセキュリティ・リストで特定IPのみ許可。
- **ログ管理**: `/var/log/pods/` のログをホスト側でローテーション、または収集ツールで転送。
- **バックアップ**: Etcd・PV は取得しない。クラスター構成は本リポジトリのコードから再構築して復旧する。データベースのデータは [MySQL詳細設計書](MySQL詳細設計書.md#42-バックアップ) のダンプで退避する。

### 4.1. パッチバージョンの自動更新

方式は [12章 12.4.3節](../02.design/12.lifecycle/12章_基本設計書_ライフサイクル管理方式.md#1243-パッチバージョンの自動更新) に従う。

| 項目 | 設定値 |
| ---- | ------ |
| スクリプト | `/usr/local/sbin/k8s-patch-upgrade.sh`（`--dry-run` で内容確認） |
| サービス | `k8s-patch-upgrade.service`（oneshot） |
| タイマー | `k8s-patch-upgrade.timer`（`OnCalendar=*-*-* 04:00:00`、`Persistent=false`）。時刻は `k8s_patch_upgrade_time` |
| 通知 | `k8s-patch-upgrade-notify.service`（サービスの `OnFailure` から起動）。通知先はバックアップ失敗と同じトピック |
| パッケージ一覧の取得 | 失敗した場合は 60 秒間隔で最大 5 回まで試行する（配布元のミラー同期中などの一時的な失敗への対処） |
| バックアップの成功判定 | `mysql-backup.service` の直近の実行結果が成功で、終了日時が当日であること |
| 失敗の記録 | `/var/lib/k8s-patch-upgrade/failed`。存在する間は更新しない |
| drain のタイムアウト | 300 秒 |
| サービスのタイムアウト | 30 分（超過は失敗） |
| マイナー更新との排他 | `upgrade.yml` が実行中のサービスの終了を待ち、更新の間はタイマーを停止する |

- ログは `journalctl -u k8s-patch-upgrade.service` で確認する
- 失敗の記録がある場合は、原因に対処したうえで記録ファイルを削除する

### 4.2. アドオンと OCI CLI の自動更新

方式は [12章 12.7節](../02.design/12.lifecycle/12章_基本設計書_ライフサイクル管理方式.md#127-アドオンと-oci-cli-の自動更新) に従う。

| 項目 | 設定値 |
| ---- | ------ |
| 対象 | Flannel、local-path-provisioner、metrics-server、External Secrets Operator、OCI CLI（`/opt/oci-cli` の仮想環境）。cert-manager と Envoy Gateway は対象外 |
| コードの版指定 | メジャーバージョンのみ（`flannel_major`、`local_path_provisioner_major`、`metrics_server_major`、`eso_major`、`oci_cli_major`）。Flannel・local-path-provisioner・metrics-server は `0` |
| 設定ファイル | `/etc/addon-upgrade.conf`（上記のメジャーバージョンを Ansible が配置する） |
| スクリプト | `/usr/local/sbin/addon-upgrade.sh`（`--dry-run` で更新の有無と中止条件の判定のみ表示） |
| サービス | `addon-upgrade.service`（oneshot） |
| タイマー | `addon-upgrade.timer`（`OnCalendar=*-*-* 04:30:00`、`Persistent=false`）。時刻は `addon_upgrade_time` |
| 稼働中の版の判定 | 対象のコンテナイメージのタグ。OCI CLI は仮想環境の導入済みの版 |
| 配布元の版の取得 | アドオンは GitHub の正式リリース（先行版・ドラフトを除く）。OCI CLI は PyPI（`pip`） |
| 適用方法 | アドオンは `kubectl apply --server-side --force-conflicts`。metrics-server は `--kubelet-insecure-tls` を追加する kustomize のパッチを当てる |
| 成功の確認 | Deployment・DaemonSet の `kubectl rollout status`（タイムアウト 300 秒）。OCI CLI は `oci --version` の実行 |
| 失敗の記録 | `/var/lib/addon-upgrade/failed-{対象}`。存在する間は、その対象のみ更新しない |
| 通知 | 失敗した対象ごとに、バックアップ失敗と同じトピックへ通知する。予期しない異常終了は `addon-upgrade-notify.service`（サービスの `OnFailure` から起動）が通知する |
| 中止条件 | ノードが Ready でない、または `/var/lib/k8s-patch-upgrade/failed` がある場合は、すべての対象を更新しない |
| サービスのタイムアウト | 60 分（超過は失敗） |
| CD での版の決定 | 稼働中の版があればその版、未導入であればメジャーバージョン内の最新版 |

- ログは `journalctl -u addon-upgrade.service` で確認する
- 取得・描画の失敗は、対象を変更していないため失敗の記録を作らず、翌日に再実行する。適用・成功の確認の失敗のみ記録を作る
- 失敗の記録がある場合は、原因に対処したうえで記録ファイルを削除する
- メジャーバージョンの指定を上げた場合、稼働中の版が古いメジャーバージョンのときは、新しいメジャーバージョンの最小のマイナーバージョンの最新パッチへ更新する

## 5. 確認コマンド

- **ノード状態**: `kubectl get nodes -o wide`
- **リソース確認**: `kubectl get all -A`
- **HPA確認**: `kubectl get hpa`
- **ExternalSecret確認**: `kubectl get externalsecrets`
