<div align="center">
  <a href="https://github.com/MakeDieOrz/MacOver">
    <img src="images/logo.png" alt="MacOver Logo" width="96" height="96">
  </a>

  <h1>MacOver</h1>

  <p>
    <em>Fake it till you Mac it.</em><br />
    Apple Silicon Mac（macOS 26 以降）で復号済み ARM64 iOS アプリ・ゲームをネイティブ動作させるランチャー。
  </p>

  <p>
    <a href="https://github.com/MakeDieOrz/MacOver/actions/workflows/ci.yml">
      <img src="https://github.com/MakeDieOrz/MacOver/actions/workflows/ci.yml/badge.svg" alt="CI">
    </a>
    <a href="https://github.com/MakeDieOrz/MacOver/releases">
      <img src="https://img.shields.io/github/v/release/MakeDieOrz/MacOver?include_prereleases&label=Release" alt="Release">
    </a>
    <a href="./LICENSE">
      <img src="https://img.shields.io/badge/License-GPLv3%20%2B%20AGPLv3-blue.svg" alt="License">
    </a>
    <img src="https://img.shields.io/badge/macOS-26%2B%20Apple%20Silicon-black.svg" alt="macOS 26+ Apple Silicon">
  </p>

  <p>
    <a href="https://github.com/MakeDieOrz/MacOver/releases">Releases</a>
    ·
    <a href="https://github.com/MakeDieOrz/MacOver/issues">Issues</a>
    ·
    <a href="./docs/VPHONE_CONTAINERS.md">vphone コンテナ</a>
    ·
    <a href="./PlayTools/README.ja.md">PlayTools 技術ドキュメント</a>
    <br />
    <a href="./README.md">English</a>
    ·
    <a href="./README.zh-CN.md">简体中文</a>
    ·
    <strong>日本語</strong>
  </p>
</div>

MacOver は [PlayCover](https://github.com/PlayCover/PlayCover) および [PlayTools](https://github.com/PlayCover/PlayTools) を土台に、**Apple Silicon + macOS 26 Tahoe 以降**向けに UI・コンテナ分離・ランタイム仮想化・ビルド構成を全面的に作り直したフォークです。

CPU エミュレーションを使わず Mac Catalyst と注入ランタイム `PlayTools` で ARM64 バイナリをそのまま実行し、**MacOver 1.3** では任意の仮想化 iOS コンテナ（`MacOverVPhone` + 外部 `VPhone.bundle`）、内蔵自律ゲームエージェント（`Lumine 2`）、ローカル MCP 連携、シングルシェルの **Studio ワークスペース**、MITM ネットワークスタジオ、暗号化キーチェーン（`KeyCover` / `PlayChain`）、Sparkle + ローカル署名自動再署名を統合して提供します。

![MacOver ライトモード](./images/light.png#gh-light-mode-only)
![MacOver ダークモード](./images/dark.png#gh-dark-mode-only)

## Studio UI プレビュー

![MacOver Studio ワークスペース（ライト）](./images/studio-workspace-light.png#gh-light-mode-only)
![MacOver Studio ワークスペース（ダーク）](./images/studio-workspace-dark.png#gh-dark-mode-only)

| App Stage ワークベンチ | Network & MITM Studio |
| --- | --- |
| ![MacOver App Stage（ライト）](./images/studio-stage-light.png#gh-light-mode-only)![MacOver App Stage（ダーク）](./images/studio-stage-dark.png#gh-dark-mode-only) | ![MacOver Network Studio（ライト）](./images/studio-network-light.png#gh-light-mode-only)![MacOver Network Studio（ダーク）](./images/studio-network-dark.png#gh-dark-mode-only) |

## MacOver 1.3 の特徴と本家 PlayCover との違い

| 項目 | 本家 PlayCover | MacOver 1.3 |
| --- | --- | --- |
| **デュアルエンジン & vphone コンテナ** | Mac Catalyst の単一実行のみ（手動 `nvram` 案内） | ネイティブ Mac Catalyst＋任意の仮想化 iOS コンテナ（`MacOverVPhone` + 外部 `VPhone.bundle`、`MCIPASliceNormalizer` による 64-bit `arm64` 薄型化、`Coverfile` レイヤービルド、同梱 `macover-cli`、ネイティブ/コンテナ統合ライブラリ、起動時自動ロック解除、終了時グレースフル停止、読み取り専用 `MCHostPreflightView` による旧 PlaySign / `nvram` 変更の廃止） |
| **統合 Studio UI & 設定** | 旧 SwiftUI 分割レイアウト＋UI を止めるモーダル | macOS 26+ ネイティブ Liquid Glass によるシングルシェル **Studio**（`StudioRootView`、`StudioRail`、`StudioLiveDockHost`、`StudioCommandBar`、`StudioAppStageView`、`StudioCommandCenterView`、`StudioFleetMonitorView`、`NetworkStudioView`、`StudioStoreView`、`StudioDiagnosticsConsoleView`）。設定画面を左レールへ統合し 1.0 の旧分割 UI を廃止 |
| **内蔵 Lumine 2 & MCP エージェント連携** | AI / エージェント連携なし | 自律型内蔵ゲームエージェント（`PlayCoverLumine` + `StudioLumineAgentView`）：ロックフリー SHM 合成入力、`ScreenCaptureKit` キャプチャ、適応的推論制御、安全予算・決済ガード。さらに `127.0.0.1` + `0600` トークン保護されたローカル MCP サーバー（`PlayCoverMCP`、`macover-mcp`）、AX＋60Hz `CoverUseBridge`、アプリ別カスタム拡張（`agent-plugin/macover-cover-use`）を搭載 |
| **コントローラー・キーマップ・表示強化** | 固定ステップの簡易タッチ変換のみ | コントローラー・タッチ応答カーブと `CADisplayLink` フレーム同期入力（`PTCoordinateMath`）、合成ポインター／HID→Carbon 変換、アプリ別フレームレート・Metal HUD・ピクセル予算制御に対応 |
| **ネットワーク & MITM** | 基本的なホスト遮断のみ | アプリ別の HTTP/HTTPS/WebSocket MITM キャプチャ＆プロキシ（`PlayCoverNetwork` + `CPlayCoverNetRules`）、アプリ単位で分離された独自 Root CA、書き換え/Mock/リダイレクト/Map Remote/障害注入ルール、リクエスト Replay、Dry-Run テスター、cURL・HAR 1.2 エクスポート |
| **共存性とデータ分離** | `io.playcover.PlayCover` と共通パス `~/Library/Frameworks/PlayTools.framework` を占有 | `app.makedie.MacOver` 配下に完全分離。`PlayTools.framework` 同梱、AES-GCM 暗号化 `KeyCover` + `PlayChain` SQLite WAL、`SecureContainerFS`、個別サンドボックス権限設定、`app.makedie.MacOver.Helper` を別管理 |
| **仮想化と iOS 互換シム** | 基本的な `PlayTools` フック中心 | モジュール化された C/ObjC サブシステム（`PTFSVirtualizer`、`PTDyldVirtualizer`、`PTSystemSpoofer`、任意有効の ARM64 `svc #0x80` 捕捉 `PTSvcInterceptor`）、`DeviceCheck`/`AppAttest`・`StoreKit 2`・`ActivityKit` 互換シム、厳格エミュレーションモード、仮想カメラ、仮想位置情報、スレッドレス SHM 計測（`PTTelemetryShm` / `PlayCoverTelemetry`） |
| **アップデート・復旧・多言語・CI** | クラッシュ時は手動対処、翻訳は一部のみ | Sparkle（`Stable` / `Pre-release` チャンネル）＋ Plan C ローカル署名自動再署名（`macover local-sign`）＋ Homebrew Cask 連携、`PTSafeMode` 3 秒以内クラッシュ復旧、**全 21 言語**完全ローカライズ、`./ci/fast_check.sh --full`＋Clang 静的解析＋20 項目のヘッドレス実行ハーネス |

## インストール

### 動作環境

- **Apple Silicon Mac**（M1 以降）。Intel Mac は非対応です。
- **macOS 26.0 Tahoe 以降**。

### ダウンロード

[GitHub Releases](https://github.com/MakeDieOrz/MacOver/releases) から最新の `.dmg` をダウンロードし、`MacOver.app` を `/Applications` にドラッグしてください。

#### Homebrew によるインストール・アップデート

```sh
brew tap MakeDieOrz/tap
brew trust --cask MakeDieOrz/tap/macover   # Homebrew 7 以降では Cask の信頼設定が必要
brew install --cask MakeDieOrz/tap/macover

# 後続のアップデート
brew upgrade --cask MakeDieOrz/tap/macover
```

Homebrew が導入されている環境では、更新通知ダイアログからそのままアプリ内で Homebrew アップデートを実行できます（DMG から導入した場合もワンクリックで Homebrew 管理へ移行可能）。

#### MCP サーバーと Agent Skill（`cover-use`）の導入

`MacOver.app` には MCP サーバー（`/Applications/MacOver.app/Contents/MacOS/macover-mcp`）、`macover` CLI（`macover-cli`）、および `/Applications/MacOver.app/Contents/Resources/Skills/` 配下の `cover-use` Skill が同梱されています。

**設定 -> MCP** または **Studio -> MCP** の **Skill インストール指示をコピー** / **Skill をシンボリックリンク…** を使うか、次のプロンプトを AI エージェントへそのまま渡すことで、`MacOver.app` の更新に合わせて Skill も自動追従できます：

```text
Install the skill from the /Applications/MacOver.app/Contents/Resources/Skills/ directory using a symbolic link to ensure the skill can be updated along with the application bundle.
```

手動でシンボリックリンクを作成する場合：

```sh
ln -s /Applications/MacOver.app/Contents/Resources/Skills/cover-use ~/.agents/skills/cover-use
```

> **Ad-hoc 署名ビルドについて**: 配布 DMG は Apple 公証なしの Ad-hoc 署名です。初回起動時に「壊れている」「開発元を確認できない」と表示された場合は、DMG 同梱の `Fix-MacOver.command` を実行するか、隔離属性を外してから起動してください。
> ```sh
> xattr -cr /Applications/MacOver.app
> ```

### 既存の PlayCover との共存

アプリ本体・設定・キーマップ・`PlayChain`・`PlayTools.framework` はすべて `~/Library/Containers/app.makedie.MacOver/` 内に収まるため、MacOver を入れても既存の PlayCover や `~/Library/Frameworks/PlayTools.framework` を壊しません。

ただし macOS の仕様上、**同じ iOS の Bundle ID** はシステム側のサンドボックス（`~/Library/Containers/<BundleID>`）と LaunchServices 登録を共有します。同じアプリを PlayCover と MacOver の両方に入れて交互に起動するのは避けてください。

## ソースからのビルドとテスト

Xcode（macOS 26 SDK 以降）が必要です。ヘッドレス実行ハーネスを回す場合は Python 3 も用意してください。

`PlayCover.xcworkspace` を Xcode で開くか、リポジトリ直下で以下を実行します（`xcode-select` が CommandLineTools を向いている環境では `DEVELOPER_DIR` を付けたまま実行してください）。

```sh
# 0. フル CI 検証を一括実行（SwiftLint、C 単体テスト、SwiftPM テスト、Clang 静的解析、Xcode PlayCoverTests、RuntimeHarness）
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./ci/fast_check.sh --full

# 1. オフライン SwiftPM モジュールテスト（Packages/PlayCoverModules）
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --package-path Packages/PlayCoverModules

# 2. Xcode テストスイート全体（PlayCoverMachOTests / PlayCoverCoreTests / PlayToolsTests）
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -workspace PlayCover.xcworkspace \
  -scheme PlayCoverTests \
  -configuration Debug \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO \
  test

# 3. Release 版 MacOver.app のビルド（PlayCoverHelper・macover-mcp・macover-cli・PlayTools.framework を同梱）
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -workspace PlayCover.xcworkspace \
  -scheme PlayCover \
  -configuration Release \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGN_STYLE=Manual \
  build

# 4. PlayTools のフォーマット検証と Clang Static Analyzer
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./ci/run_static_analysis.sh --check-format

# 5. ビルド済み PlayTools.framework に対する Mac Catalyst 実機注入・Safe Mode 検証
python3 Tests/RuntimeHarness/run_runtime_harness.py \
  --playtools-framework <path/to/MacOver.app/Contents/Frameworks/PlayTools.framework> \
  --verbose
```

### 関連ドキュメント

- デュアルエンジン構成、`vphone` コンテナ、`Coverfile` 構文、`macover` CLI リファレンス：[docs/VPHONE_CONTAINERS.md](./docs/VPHONE_CONTAINERS.md)
- `PlayTools` のサブシステム・Safe Mode・`CoverUseBridge`・`PluginManifest.json`・`PLAYTOOLS_DEBUG_LOG=1` トレース：[PlayTools/README.ja.md](./PlayTools/README.ja.md)（[English](./PlayTools/README.md) · [简体中文](./PlayTools/README.zh-CN.md)）
- ホスト側ワークスペースとモジュール構成：[PlayCover/Documentation.docc/Documentation.md](./PlayCover/Documentation.docc/Documentation.md)

## ライセンス

本リポジトリは、上流 PlayCover 由来の互換性のある 2 つのコピーレフトライセンス構成を引き継いでいます。

- **ホストアプリ・SwiftPM モジュール（`MacOver`、[`PlayCover/PlayCover`](https://github.com/PlayCover/PlayCover) 派生）**：**GPL-3.0**（[LICENSE](./LICENSE)）
- **注入ランタイム（`PlayTools/`、[`PlayCover/PlayTools@e222ce0`](https://github.com/PlayCover/PlayTools) 派生）**：**AGPL-3.0**（[PlayTools/LICENSE](./PlayTools/LICENSE)）

`PlayTools.framework` を同梱した `MacOver.app` などの結合バイナリを再配布する場合は、GPL-3.0 第 13 条および AGPL-3.0 第 13 条に従います。

## クレジット・使用ライブラリ

本プロジェクトは [PlayCover](https://github.com/PlayCover/PlayCover) コミュニティの成果をベースにしています。

- Lucas Lee — playcover@lucas.icu
- Depal — depal@playcover.io
- PlayCover のオリジナル開発者 @iVoider 氏に感謝します。

使用している主なライブラリ：

- [PTFakeTouch](https://github.com/Ret70/PTFakeTouch)
- [Yams](https://github.com/jpsim/Yams)
- [Sparkle](https://github.com/sparkle-project/Sparkle)
- [inject](https://github.com/paradiseduo/inject) *（初期の Mach-O 注入設計の参考。MacOver では独自の `PlayCoverMachO` を使用）*
