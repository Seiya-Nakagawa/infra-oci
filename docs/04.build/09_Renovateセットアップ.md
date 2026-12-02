# 09 構築手順書 - Renovate セットアップ

## 目次

- [1. 概要](#1-概要)
- [2. 前提条件](#2-前提条件)
- [3. 手順](#3-手順)
  - [3.1. Renovate GitHub App のインストール](#31-renovate-github-app-のインストール)
  - [3.2. 動作確認](#32-動作確認)

## 1. 概要

Issue #176・#182 に対応する。手動で更新する版を Renovate が検知し、Pull Request で知らせる仕組みを有効化する。
方針は [12章 12.8節](../02.design/12.lifecycle/12章_基本設計書_ライフサイクル管理方式.md#128-手動で更新する版の検知) に従う。
設定は、リポジトリ直下の `renovate.json` と、`ansible/group_vars/all.yml`・`ansible/requirements.yml` の
`# renovate:` コメントで管理する。

## 2. 前提条件

- 本リポジトリの管理者権限を持つ GitHub アカウントでログインしていること

## 3. 手順

### 3.1. Renovate GitHub App のインストール

1. [Renovate の GitHub App](https://github.com/apps/renovate) を開き、「Configure」を選ぶ
2. インストール先に自分のアカウントを選び、「Only select repositories」で `infra-oci` のみを選択する
3. 「Save」でインストールを確定する

### 3.2. 動作確認

1. `infra-oci` の Issue 一覧に「Dependency Dashboard」が作成されることを確認する。
   `renovate.json` があるため、「Configure Renovate」の Pull Request は作られない
2. ダッシュボードで、次の対象が検出され、取得エラーがないことを確認する
   - GitHub Actions（`.github/workflows/`）
   - Terraform 本体と Provider（`terraform/versions.tf`）
   - Kubernetes とアドオン、OCI CLI（`ansible/group_vars/all.yml`）
   - Ansible コレクション 4 件（`ansible/requirements.yml`）
   - ansible-core と OCI CLI（ワークフローの `pip install`）
3. 作成される Pull Request が次のとおりであることを確認する
   - `ansible/group_vars/all.yml` で版を固定しているアドオンと OCI CLI: パッチは公開から 7 日経過後に、
     6 時から 22 時の間に自動マージされる。マイナーとメジャーは自動でマージされない。
     cert-manager は対象外（[Issue #174](https://github.com/Seiya-Nakagawa/infra-oci/issues/174)）
   - Kubernetes: マイナーバージョンの更新が作成され、自動でマージされない
   - その他: メジャーバージョンの更新だけが作成され、自動でマージされない
