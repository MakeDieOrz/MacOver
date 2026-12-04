# PlayTools (MacOver 1.1)

[English](./README.md) · [简体中文](./README.zh-CN.md) · **日本語**

`PlayTools` は、[MacOver](../README.ja.md) によって iOS アプリへ注入される Mac Catalyst（`arm64`）ランタイムフレームワークです（`PlayCover/PlayTools@e222ce0` 派生、**AGPL-3.0**）。Carthage や外部パッチを使わず `PlayCover.xcworkspace` 内で `AKInterface.bundle`・`CoverUseBridge` と共にネイティブビルドされ、表示スケーリング、入力変換、システム／ハードウェア仮想化、仮想カメラ／位置情報、セーフモード復旧、共有メモリ計測、ユーザー拡張プラグインを提供します。

## 主な機能

### 表示制御と AppKit ウィンドウブリッジ

アプリごとに表示・ウィンドウ挙動を細かく調整できます。

- 解像度プリセット（`1080p`・`1440p`・`4K`・カスタム解像度）
- アスペクト比とウィンドウスケーリング（`16:9`・`16:10`・`4:3`・等比フィット・自由リサイズ）
- スケール倍率（`1.0`・`1.5`・`2.0` など）と GPU ピクセル負荷バジェット計算
- フレームレート上限クランプ（`CADisplayLink` / `MTKView`）
- プレイ中の画面回転・向き切り替え
- アプリカテゴリ設定（`LSApplicationCategoryType`、スクリーンタイム向けの `game` 指定など）
- カスタム Discord Rich Presence とデバイスプロファイル偽装（`M1`/`M4`/`M5` iPad、`A12X`、`iPhone`）

`AKInterface.bundle` は `PTCoordinateMath` と連携し、最新の macOS における AppKit `NSWindow` ジオメトリ、ポインター捕捉、画面向き同期を橋渡しします。

### キーマッピングと入力変換

デスクトップ入力イベントを iOS マルチタッチイベントへ変換します（`PTFakeTouch` + `PTCoordinateMath`）。

- **対応デバイス**：キーボード、マウス、トラックパッド、ゲームコントローラー
- **対応アクション**：ボタン、ジョイスティック（固定 / フローティング WASD）、視点操作（マウスルック）、ドラッグ可能ボタン

### モジュール化されたサブシステム（`PlayTools/PlayTools/Subsystems/`）

ランタイムフックは役割別の C / Objective-C モジュールに分割されています。

- **ファイルシステム（`PTFSVirtualizer`、`PTFSVirtualizerObjC`、`PTFSOpenStat`、`PTFSAttrStatfs`、`PTFSMutatorsWalkers`、`PTFSProcDir`、`PTFSPathResolver`）**：サンドボックスパス仮想化、字句パス正規化、Root WorkDir マッピング、機密パス保護。
- **動的ローダー＆ランタイム（`PTDyldVirtualizer`、`PTDyldLoaders`、`PTObjCRuntimeVirtualizer`、`PTDetectionRules`）**：dyld イメージフィルタリングと `dlopen`/`dlsym`/`objc_*` 検出回避。
- **システム＆デバイス偽装（`PTSystemSpoofer`、`PTSystemSpooferObjC`、`PTSystemSpooferIdentity`、`PTSystemSpooferSysctl`、`PTSystemSpooferIOKitMG`、`PTSystemSpooferMachVM`、`PTSystemSpooferSyscallMIG`、`PTSystemSpooferEnvBundle`）**：デバイスモデル、macOS 26/27 向け `reportedIOSVersion`、`sysctl`/`uname`、`IOKit`/`MobileGestalt`、Mach VM、環境変数の仮想化。
- **インラインシステムコール捕捉（`PTSvcInterceptor`、`PTArm64StubMath`）**：厳格な整合性チェック向けに ARM64 `svc #0x80` を捕捉する実験的機能（セーフモード時は自動無効化）。
- **コード署名＆エンタイトルメント（`PTEntitlements`、`PTCodeSignParser`）**：`csops`、`ptrace`、エンタイトルメント問い合わせ互換。
- **ネットワーク＆MITM（`PTNetworkVirtualizer`、`PTNetworkRules`、`PTNetworkSocketIf`）**：アプリ単位のルールフィルタリング、プロキシ制御、アプリ分離型カスタム CA による SSL Pinning 互換バイパス。
- **グラフィックス＆仮想カメラ（`PTGraphicsVirtualizer`、`PTMetalLibRewriter`、`PTVirtualCameraFeed`、`PTMediaInputSpooferObjC`）**：Metal スケーリングフックおよび AVFoundation 仮想カメラ入力（画像、生成 QR コード、ループ MP4/MOV 動画）。
- **位置情報・センサー・WebKit（`PTLocationVirtualizer`、`PTCoreMotionVirtualizer`、`PTWebKitVirtualizer`、`PTWebKitScripts`）**：GNSS ドリフト付きライブ CoreLocation/WebView 位置情報上書き、モーションセンサー頻度制限、WebKit 互換スクリプト。
- **フレームワーク互換（`PTFrameworkCompatCloud`、`PTFrameworkCompatServices`）**：Mac Catalyst 上での iOS システム／クラウドフレームワーク互換シム。
- **計測・登録・トレース（`PTTelemetryShm`、`PTRegistration`、`PTDebugTrace`、`PTInterposeRegistry`）**：バックグラウンドスレッド不要の共有メモリ FPS/GPU/保護統計、動的隠蔽レジストリ、TLV セーフかつ再帰防止の `errno` 保存システムコールトレース。

### PlayChain と `KeyCover`（`PlayedAppleDB`）

`PlayedAppleDB` はキーチェーン権限エラーが起きるアプリ向けに、SIP や AMFI を無効化せず使えるアプリ単位の SQLite 代替ストア（WAL モード、`KeyCover` AES-GCM 暗号化対応）を提供します。スキーマ移行前には `PlayedAppleDBBackup` がアトミックに自動バックアップを作成し、認証情報の消失を防ぎます。

---

## セーフモード（`PTSafeMode`）

設定不備や非互換プラグインによる起動クラッシュループを防ぐため、次の自動復旧機構を備えています。

1. 起動時にアプリ専用の PlayTools キャッシュ配下へ `.launching_in_progress` パンくずを書き出し、起動ウィンドウ経過後に自動削除します。
2. 起動直後（3 秒未満）に異常終了した場合、次回起動は自動で **Safe Mode** になり、ホスト側へ通知します：
   - `UserPlugins/` のサードパーティプラグインをスキップ
   - カスタムネットワークルールとインラインシステムコール捕捉を無効化
   - フレーム上限と iOS バージョン上書きを無効化し、表示倍率（`customScaler`）を `1.0` に固定
3. 正常終了（または手動解除）でセーフモード状態がクリアされ、通常設定に戻ります。

---

## ユーザープラグインと自動化ブリッジ（`PTPluginContainer`、`CoverUseBridge`）

MacOver はインストール時および起動時同期（`PlayTools.syncUserPlugins`）で以下から対象アプリの `Frameworks/UserPlugins/` へプラグインを同期します。

```text
~/Library/Containers/app.makedie.MacOver/PlayTools/UserPlugins/<bundleID>/
```

ディレクトリ型プラグインまたは `<PluginName>.manifest.json` は `PTPluginManifest` スキーマに従います：

- `manifestVersion`：スキーマバージョン（例：`"1.0"`）
- `identifier`：逆 DNS 形式のプラグイン識別子
- `name`：表示名
- `version`：プラグインのセマンティックバージョン
- `minPlayToolsVersion`：最小互換 PlayTools バージョン（`"1.0.0"` または `"0.0.0"`）
- `targetBundleIdentifiers`：対象 Bundle ID 配列（または `["*"]`）
- `loadPriority`：読み込み優先度（小さいほど先に読込、既定 `100`）
- `capabilities`：宣言された機能タグ配列
- `entrypoint`：プラグインバンドル内のエントリ dylib ファイル名

プラグインは `PlayTools/PlayTools/Subsystems/PTRegistration.h` の C ABI を使って自身のイメージや Objective-C クラスをアプリ側の検査から動的に隠蔽できます：

- `pt_register_hidden_module(const char *image_name_fragment)`
- `pt_register_hidden_class(const char *objc_class_name)`
- `pt_register_hidden_image_header(const void *mach_header)`

**自動化ブリッジ（`PlayTools/CoverUseBridge`）**：MacOver / MCP 起動時に任意で有効化できるプロセス内ブリッジで、60Hz タッチジェスチャと遮蔽のないウィンドウキャプチャを提供します（`127.0.0.1` のみで待ち受け、`0600` セッショントークンで保護）。無効時は対象アプリへ一切コードが配置されません。

> `PTSafeMode` 有効時は `UserPlugins/` の読み込みが自動的にスキップされます。

---

## ランタイム診断トレース（`PLAYTOOLS_DEBUG_LOG=1`）

環境変数 `PLAYTOOLS_DEBUG_LOG=1` を設定すると、`PTDebugTrace` がデバッガ不要で TLV セーフ・再帰防止・`errno` 保持のトレースログを `stderr` へ出力します：

```text
[PlayTools] [<subsystem>] <function>: <message>
```

`spoofer`、`dyld`、`fs`、`entitlements`、`network`、`graphics`、`reg` などのイベントを追跡できます。

---

## 動作の仕組み

IPA インストール時に `PlayCoverMachO` が Mach-O スライスを検証し `LC_LOAD_DYLIB` で `PlayTools.framework` を埋め込みます。起動時には `PlayLoader` が Objective-C `+load` や dyld TLV 破棄の競合を避けてサブシステムを初期化し、`AKInterface.bundle` の読み込み、`PTSafeMode` / `PTPluginContainer` の適用、`PTTelemetryShm` の計測配信、入力・ウィンドウイベントの橋渡しを行います。

ローカライズは `PlayTools/PlayTools/Playtools.xcstrings` で **全 21 言語**（`ar, ca, da, de, en, es, fa, fr, hi, id, it, ja, ko, pt-BR, ro, ru, tr, uk, vi, zh-Hans, zh-Hant`）を完全網羅しており、対象アプリの `Localizable.strings` と衝突しないよう `PlayTools.strings` として出力されます。

---

## ビルドとテスト

`PlayTools` は `PlayCover.xcworkspace`（または単体 `PlayTools/PlayTools.xcodeproj`）から macOS 26.0+ 向けの **Mac Catalyst（`arm64`）** フレームワークとして直接ビルドできます。

### ワークスペース全体ビルド

リポジトリ直下で実行すると、`PlayTools.framework`、`AKInterface.bundle`、`CoverUseBridge` を自動ビルドして `MacOver.app` に同梱します：

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -workspace PlayCover.xcworkspace \
  -scheme PlayCover \
  -configuration Release \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  build
```

### PlayTools 単体ビルドとテスト

```sh
# Mac Catalyst (arm64) としてビルド
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project PlayTools/PlayTools.xcodeproj \
  -scheme PlayTools \
  -configuration Debug \
  -destination 'generic/platform=macOS,variant=Mac Catalyst' \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  build

# PlayToolsTests の実行
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -workspace PlayCover.xcworkspace \
  -scheme PlayCoverTests \
  -configuration Debug \
  -only-testing:PlayToolsTests \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  test
```

### CI・静的解析・実機ランタイムハーネス

```sh
# 一括検証（SwiftLint、C 単体テスト、SwiftPM、Clang 静的解析、PlayCoverTests、RuntimeHarness）
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./ci/fast_check.sh --full

# フォーマット検査（.clang-format / .clang-tidy）＋ Clang Static Analyzer（0 警告目標）
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./ci/run_static_analysis.sh --check-format

# Mac Catalyst 注入・Safe Mode・PluginManifest・PLAYTOOLS_DEBUG_LOG=1 検証
python3 Tests/RuntimeHarness/run_runtime_harness.py \
  --playtools-framework <path/to/PlayTools.framework> \
  --verbose
```

## 成果物

- **`PlayTools.framework`**：対象 iOS アプリへ注入される Mac Catalyst 用動的フレームワーク。
- **`AKInterface.bundle`**：`PlayTools.framework/PlugIns/AKInterface.bundle` に同梱される AppKit ブリッジバンドル。
- **`CoverUseBridge`**：有効化時のみ配置される 60Hz タッチ＆非遮蔽スクリーンショット連携プラグイン。
- **`PlayTools.strings`**：全 21 言語に対応したローカライズバンドル（`*.lproj/PlayTools.strings`）。
