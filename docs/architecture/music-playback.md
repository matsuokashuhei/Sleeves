# 音楽再生・カタログ取得・権限の設計メモ

## 1. Apple Music 再生と MusicKit

- **アルバム・プレイリストの再生（MusicKit 統一）**:
  - アルバム・プレイリストともに MusicKit の `ApplicationMusicPlayer` で本アプリ内再生する（`PlaylistPlayer.play(_:)`）。
  - アルバムは `MusicCatalogResourceRequest<Album>(matching: \.id, equalTo: MusicItemID(entry.id))` でカタログから `Album` を取得し、`ApplicationMusicPlayer.Queue(for: [album])` で再生する。
  - プレイリストは `MusicCatalogResourceRequest<Playlist>(matching: \.id, equalTo: MusicItemID(entry.id))` でカタログから `Playlist` を取得し、`ApplicationMusicPlayer.Queue(for: [playlist])` で再生する。
  - 再生開始時には二重再生防止のため、外部の Music.app および Spotify.app が起動中であれば `NSAppleScript` で先に停止する。
  - 音声は本アプリプロセスから再生され、Now Playing は Control Center と本アプリ内のフローティングピルに表示される。
  - Mac App Store 審査（Guideline 2.4.5(i)）により `com.apple.shortcuts.events` 例外は使用できないため、Shortcuts 経由の再生経路は廃止済み。
- **外部 Music.app の監視・操作**:
  - ユーザーが Music.app 単体で再生している場合、`PlaybackEngine.nowPlayingInfo()`（`NSAppleScript`、`NSRunningApplication` 起動ガード付き）で状態とトラック情報を監視し、Now Playing ピルおよびジャケットクリックからの停止・操作も引き続き対応する。
  - `NowPlayingSource` で `.appleMusicInApp`（MusicKit アプリ内再生）と `.musicApp`（外部 Music.app）を明確に分離し、操作経路やアートワーク解決が混線しないようにしている。
- **macOS MusicKit の制約**:
  - macOS の MusicKit に `SystemMusicPlayer` は存在しない（iOS 専用、`@available(macOS, unavailable)`）。
  - `music://` ディープリンクは再生せずページを開くだけ（3 形式で実測）。
- **カタログ取得**:
  - iTunes Search/Lookup API は認証不要だがプレイリスト非対応。
  - プレイリストの検証は MusicKit カタログ API (`MusicCatalogResourceRequest<Playlist>(matching: \.id, equalTo: ...)`) で行う。カタログ読み取りにユーザー認可は不要。

### MusicKit の App Service・権限 (TCC)

- **entitlement ではなく runtime サービス**:
  - `com.apple.developer.musickit` という entitlement は存在しない。entitlements ファイルに書くとプロビジョニングで `"invalid entitlement"` エラーになるため**書いてはいけない**。
  - 必要な設定: developer.apple.com → Identifiers → App ID `com.cacheandbuffer.Sleeves` → **App Services タブで MusicKit を有効化**。
  - CLI / `-allowProvisioningUpdates` からは App ID サービスを有効化できない（pbxproj への `SystemCapabilities` 注入も無効）。
- **Usage Description**:
  - `NSAppleMusicUsageDescription` が無いと `MusicAuthorization.request()` 時に TCC が `SIGABRT` でアプリを即死させる（`apps/macos/project.yml` の `INFOPLIST_KEY_NSAppleMusicUsageDescription` + `InfoPlist.xcstrings` で対応済み）。
- **TCC と再生履歴**:
  - Apple Music 権限は `MusicAuthorization.request()` 1 つに集約され、macOS では `kTCCServiceMediaLibrary` (`itunescloudd.tcchelper` 経由) として「プライバシーとセキュリティ → メディアとApple Music」に表示される（内訳の個別 ON/OFF は不可）。
  - `ApplicationMusicPlayer.Queue.affectsListeningHistory` (macOS 26.4+) はユーザー方針により既定 `true`（履歴に残す）のまま。
  - `tccutil reset MediaLibrary <bundleID>` は TCC 側のみリセットし、`itunescloudd` 管理の MusicKit 認可は残るため再プロンプト検証には使えない。

## 2. Spotify 対応

- **モデル分岐**:
  - `MediaEntry.provider` (`appleMusic` / `spotify`、後方互換デコードでキー欠落・未知値は `appleMusic`) で分岐。
  - `MediaURLParser` は `open.spotify.com` の album/playlist (`intl-XX`・`?si=` 許容) と `spotify:<kind>:<id>` URI を受理する（ID は base62、track/artist 等は拒否）。
- **再生・監視**:
  - **App Sandbox 制約（`NSAppleScript` 自プロセス実行と明示タイムアウト）**: App Sandbox 下では `/usr/bin/osascript` 子プロセスからの AppleEvent 送信が `-10004` (`errAEPrivilegeError`) で拒否されるため、Apple Music（停止・状態監視）および Spotify（再生・停止・状態監視）の AppleScript はすべて自プロセスの `NSAppleScript` で実行する。`NSAppleScript`（Carbon OSA コンポーネント）はスレッドセーフではないため単一の直列 `DispatchQueue` 上で実行し、AppleScript の既定タイムアウト（120 秒）で操作が詰まるのを防ぐため `AppleScriptTimeoutWrapper` で全スクリプトに `with timeout of N seconds` を付与する（操作系 10 秒、2 秒ポーリング系 4 秒、Spotify 起動準備プローブ 3 秒）。
  - **未起動アプリへの配慮と Spotify コールドスタート**: 停止・状態監視経路は `NSRunningApplication.runningApplications(withBundleIdentifier:)`（`com.apple.Music` / `com.spotify.client`）で事前確認し、未起動なら AppleScript を実行せず即座に終了（監視は `stopped`）する。`playSpotify(_:)` 時に Spotify.app が未起動の場合は、いきなり `play track` を送らず `NSWorkspace.shared.urlForApplication(withBundleIdentifier:)` で存在確認後に `openApplication`（`activates = false`）で起動し、`get player state` プローブ（3 秒タイムアウト、0.5 秒間隔・最大 12 秒）で AppleEvent 応答準備が整ってから再生スクリプトを送る。TCC 拒否（`-1743`）や App Sandbox 権限エラー（`-10004`）等の非一時エラー時はリトライせず即座に本来のエラーを返す。
  - 再生: `SpotifyPlaybackScript.makePlayScript(uri:)` が生成するスクリプトで再生する（アルバム・プレイリスト両対応）。通常時は `play track "spotify:<kind>:<id>"`（戻り値 `"track-started"` → `.started`）を呼ぶが、Spotify 無料プランで広告（`id of current track` が `"spotify:ad:"` で始まる状態、`album` は空）が一時停止中の場合は `play track` が広告スキップ防止のためサイレント無視されるため、`try` で `id of current track` を確認し `spotify:ad:` なら `play` で広告を再開（戻り値 `"ad-resumed"` → `.spotifyAdResumed`）するフォールバックを行う。`.spotifyAdResumed` 時は `SpotifyPlaybackPolicy.resolveStart` で直前の Spotify `activeEntry` を維持して別エントリへのすり替えを防ぎ、停止状態からの再開時はアルバム名の仮代入をスキップする。
  - 停止: AppleScript の `pause`（`NSRunningApplication` + `is running` ガード付き）。
  - 監視: `player state` + `album of current track` (`PlaybackEngine.spotifyNowPlayingInfo`)。アルバムは通常タイトル一致で判定するが、広告再生中は `album` が空（`nil`）になるため `SpotifyPlaybackPolicy.isEntryPlayingNow` では `currentSpotifyAlbumTitle == nil && activeEntryID == entry.id` も再生中とみなす。また Spotify 側で別アルバムに切り替わったことを観測した場合は `SpotifyPlaybackPolicy.shouldClearActiveEntryForExternalAlbumChange` で古い `activeEntry` をクリアし、次の広告で旧アルバムが誤再点灯するのを防ぐ。プレイリストは AppleScript からコンテキストが取れないため `activeEntryID` 方式（アプリ内プレイリストと同様）。
  - ポーリングは開いているシェルフに Spotify エントリがあるときだけ実行する（2 秒おきの不要な AppleEvent 送信防止、`ShelfManager.anyOpenShelfHasSpotify`）。
- **メタデータ取得 (`SpotifyCatalogClient`)**:
  - 認証不要。oEmbed (`https://open.spotify.com/oembed?url=<canonical>`) でタイトル + サムネイルを取得し、ページ HTML の `og:description` からアーティスト名を抽出する。
  - `og:description` は `" · "` (U+00B7) 区切り:
    - アルバム: `"Pink Floyd · album · 1973 · 10 songs"` → 先頭セグメント
    - プレイリスト: `"Playlist · Spotify · 50 items · 33.6M saves"` → 先頭が `"Playlist"` なら 2 番目、以外は `"Spotify"`
  - `og` 取得失敗時は `artist = ""` で縮退。`og:title` は装飾付きのため使わず oEmbed を正とする。
  - **必須**: ページ取得は非ブラウザ User-Agent (`curl/8.0`) を使うこと（ブラウザ系 UA には `og` タグ無しの JS シェルが返る）。
  - `og` 解析の純ロジックは `SpotifyPageParser` (`apps/macos/Shared/MediaEntry.swift`、テストターゲットに含む)。
