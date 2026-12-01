# Mac App Store リリース・公開後アップデート自動化 引き継ぎメモ

Mac App Store（MAS）向けビルド構成、初回 1.0 審査提出時の設定、および公開後のアップデート自動化に向けた設計・手順をまとめる。

---

## 1. ビルドターゲット構成

`apps/macos/project.yml` は Mac App Store 配布向けの単一アプリターゲット `Sleeves`（および単体テスト `SleevesTests`）で構成する。

| 項目 | `Sleeves` |
|---|---|
| スキーム | `Sleeves` |
| Bundle ID / Product Name | `com.cacheandbuffer.Sleeves` / `Sleeves` |
| バージョン (`MARKETING_VERSION`) | `1.0`（プロジェクトベース継承） |
| 部分 `Info.plist` | `Sleeves/Info.plist` |
| App Sandbox / Entitlements | `Sleeves/Sleeves.entitlements` |
| ローカルビルド / アーカイブ | `make build` / `make archive`（`.build/`） |

### 守るべき不変条件
- **自己アップデート機構を入れない**: Mac App Store ガイドライン（2.4.5 / 2.5.2）に反するため、外部アップデートフレームワークや関連キーを含めない。
- **`com.apple.developer.musickit` は entitlements に絶対に書かない**: MusicKit は Apple Developer Portal の App ID → App Services で有効化する。
- **App Sandbox 権限**: `Sleeves.entitlements` には `app-sandbox`, `network.client`, `files.user-selected.read-only`, および `temporary-exception.apple-events`（`com.apple.Music`, `com.spotify.client`, `com.apple.shortcuts.events`）を設定済み。
- **輸出コンプライアンス**: `Info.plist` に `ITSAppUsesNonExemptEncryption = false` を設定済み（標準 HTTPS 通信のみ）。

---

## 2. 初回 1.0 審査提出時の設定・アセット

- **アプリアセット（`assets/screenshots/`、すべて `2560 × 1600 px`・PNG・透過なし）**:
  - 日本語: `appstore-ja-01-wood-ledges.png`, `appstore-ja-02-record-rack.png`
  - 英語: `appstore-en-01-wood-ledges.png`, `appstore-en-02-record-rack.png`
  - ※スクリーンショット内のアルバム・アーティスト・ジャケットはすべてオリジナル作成の架空素材。
- **URL 類**:
  - Privacy Policy URL: `https://sleeves.cacheandbuffer.com/privacy/`
  - Support URL: `https://sleeves.cacheandbuffer.com/support/`
  - Marketing URL: `https://sleeves.cacheandbuffer.com/`
- **App Privacy**: データ収集なし（`No, we do not collect data from this app`）。
- **App Review Information**: `Sign-in required` オフ。Notes に使い方と架空ジャケットの著作権非侵害を明記。

---

## 3. 公開後のアップデート自動化に向けた設計（次フェーズ）

初回（1.0）は App Store Connect Web UI から手動提出した。2 回目以降のアップデート（1.0.1 / 1.1.0 等）では、**App Store Connect API** を使ってビルドアップロード〜リリースノート反映〜審査提出まで段階的に自動化できる。

### Step A: App Store Connect API キーの発行と保管
1. App Store Connect → **ユーザーとアクセス → 統合（Integrations）→ App Store Connect API** でキーを発行（ロール: **App Manager**）。
2. 取得する 3 情報:
   - **Issuer ID**（UUID）
   - **Key ID**（10 桁）
   - **秘密鍵ファイル（`AuthKey_<KeyID>.p8`）** ※ダウンロードは 1 回限り
3. **厳重管理**:
   - リポジトリ・ログ・PR・スクリーンショットに絶対に含めない。
   - ローカル実行時は `~/.appstoreconnect/private_keys/AuthKey_<KeyID>.p8`（mode `600`）に配置。
   - GitHub Actions 連携時は Secrets に登録:
     - `ASC_ISSUER_ID`
     - `ASC_KEY_ID`
     - `ASC_PRIVATE_KEY`（`.p8` ファイルの中身）
     - 署名証明書（`Mac App Distribution` / `Mac Installer Distribution` の `.p12` + パスワード）およびプロビジョニングプロファイル

### Step B: ビルドの自動アーカイブ & アップロード
API キーを使えば 2FA や App 用パスワードなしでアップロード可能：

```bash
# 1. アーカイブ
make archive

# 2. ExportOptions.plist (method: app-store-connect, destination: upload) で
#    エクスポート＆アップロード、または .pkg 書き出し後に altool でアップロード
xcrun altool --upload-package path/to/Sleeves.pkg \
  --type macos \
  --apiKey "$ASC_KEY_ID" \
  --apiIssuer "$ASC_ISSUER_ID"
```

> **バージョン / ビルド番号の運用**:
> - `MARKETING_VERSION` は `apps/macos/project.yml` のベース設定で一元管理する。
> - `CURRENT_PROJECT_VERSION` は App Store Connect 上で同一バージョン内の単調増加整数が必要（CI 実行時は `${{ github.run_number }}` 等を `xcodebuild` 引数で渡す）。

### Step C: メタデータ更新・審査提出の自動化
アップロード自動化が安定したら、以下のいずれかで **What's New（リリースノート）更新・ビルド紐付け・審査提出** を自動化する：

- **案 1: `fastlane deliver`（定番・低メンテナンス）**
  - `app_store_connect_api_key` で `.p8` 認証し、`deliver` で日英 `release_notes.txt`・スクリーンショット・`submit_for_review` を一括反映。
  - `.agents/skills/app-store-changelog` で生成したリリースノートをそのまま流し込める。
- **案 2: 軽量スクリプトで App Store Connect REST API を直接呼ぶ**
  - 以下の 4 エンドポイントだけで最小構成が作れる（ES256 JWT を生成して `Authorization: Bearer <JWT>` で送信）：
    1. `GET /v1/builds` — `processingState == "VALID"` を待機
    2. `POST /v1/appStoreVersions` / `PATCH /v1/appStoreVersionLocalizations/{id}` — 新バージョン作成 & 日英 `whatsNew` 更新
    3. `PATCH /v1/appStoreVersions/{id}/relationships/build` — ビルド紐付け
    4. `POST /v1/reviewSubmissions` → `POST /v1/reviewSubmissionItems` → `PATCH /v1/reviewSubmissions/{id}` (`submitted: true`) — 審査提出

### Step D: GitHub Actions 統合イメージ
- 専用ワークフロー（例: `.github/workflows/release-mas.yml`）を作成し、タグ `v*`（または手動 `workflow_dispatch`）で `Sleeves` スキームをビルド・アーカイブ → App Store Connect アップロード（TestFlight / 提出準備状態）まで自動化する。
