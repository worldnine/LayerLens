# LayerLens（worldnine フォーク版）

*[English](./README.md) / 日本語*

> **これは [FireBall1725/LayerLens](https://github.com/FireBall1725/LayerLens) を改変したフォーク版です。**
> 公式リリースではなく、上流の作者による推奨も受けていません。
> 何が違うかは[このフォークでの変更点](#このフォークでの変更点)を、
> 依存する前に[検証の範囲](#検証の範囲)を読んでください。キーボードに関わる追加機能は、
> たった1台のキーボードでしか検証していません。
>
> 改変されていない本家が欲しい場合は上流へどうぞ。

QMK / Vial キーボードのアクティブなレイヤーをリアルタイムに映す、macOS ネイティブのオーバーレイです。

LayerLens は [KeyPeek](https://github.com/srwi/keypeek)（Rust + egui）を Swift で書き直したもので、AppKit・IOKit/IOHIDManager・SwiftUI と密に統合するため macOS 専用になっています。

![デスクトップ上に浮かぶ LayerLens のオーバーレイ。アクティブなレイヤーがハイライトされたキーボードレイアウトが表示されている](docs/assets/screenshots/main-overlay.png)

## このフォークでの変更点

### ファームウェアモジュールなしでのレイヤー追従

上流は同梱の [`layerlens_notify`](./firmware/layerlens_notify) QMK モジュールを通じてレイヤーを映します。このモジュールはファームウェアのレイヤー状態を直接報告しますが、モジュールを動かせないキーボード（QMK 以外のファームウェア全般）はレイヤーを報告する手段が一切ありません。

このフォークは、レイヤー状態をホスト側で算出するフォールバックを追加します。VIA の `id_switch_matrix_state` が「どの物理スイッチが押されているか」を報告し、キーマップが「どの位置がレイヤーキーか」を教えてくれるので、この2つから QMK の `layer_state` を再構築できます。ファームウェアがレイヤーについて何も報告しなくても成立します。

ただし現実的な制約があります。

- **ホールド型のレイヤーキーのみ。** `MO` / `LT` / `LM` は押している間だけ有効なので、押下状態のスナップショットから復元できます。`TG` / `TO` / `DF` / `OSL` / `TT` は押した瞬間に状態が変わり、離した後も持続するため、スナップショットでは表現できません。これらは検出したうえで報告し、黙って誤った扱いをすることはありません。
- **ベースレイヤーのキーのみ。** 非ベースレイヤーにしか存在しないレイヤーキーは認識しません。
- **短いレイヤー滞在は取りこぼします。** マトリクスはポーリングで読んでおり、1往復にキーボードによって 30ms〜470ms 程度かかります。それより短い滞在は表示されません。レイヤーに一瞬入って1キー打って抜ける、という使い方はまず記録されません。
- **タップとホールドを区別できません。** `LT(1, Esc)` はタップなら Esc、ホールドならレイヤー1ですが、その判定はファームウェア側の tapping term で行われます。判定結果は報告されず、ホストからは「スイッチが押されている」ことしか見えません。そのためタップをポーリングが捉えると、実際には起きていないレイヤー移動が一瞬表示されます。
- **コンボ・タップダンス・マクロによるレイヤー切り替えは動きません。** 通常のキーが押されているようにしか見えないためです。
- **Vial のアンロックが必要**で、アンロック中のキーボードは、macOS の許可ダイアログを経ずに、要求してきたあらゆるプロセスに押下キーを報告します。デフォルトはオフです（設定 → Privacy）。

ファームウェアの外からレイヤー状態を再構築するのは回避策であって、同等品ではありません。[`layerlens_notify`](./firmware/layerlens_notify) モジュールを使える環境なら、そちらはファームウェアが実際に行ったことを報告するので、上記の制約はどれも当てはまりません。

### アプリ内からの Vial アンロック

上記の機能はアンロックされたキーボードを必要とするため、このフォークは Vial のアンロック手順そのものを実行できます。キーボードの電源が切れるたびに vial.rocks を開き直す必要はありません。必要なキーの組み合わせをファームウェアから読み取ってキー名で表示し、キーを押している間はキーボードフォーカスを奪って前面のアプリに文字が入らないようにし、アンロック中はメニューバーで警告し、終了時に再ロックします。

### グローバルホットキー

`⌃⌘L` でどのアプリからでもオーバーレイを開閉できます。Option を意図的に外してあります — タイル型ウィンドウマネージャは慣習的に `alt-` 空間を丸ごと使うためです。

### 上流にも当てはまる修正

- **パッケージした `.app` のリソース配置。** `Tools/build_app.sh` は SPM のリソースバンドルがフラットな構造だと仮定していましたが、現行のツールチェーンは macOS 標準の構造を使います。その結果リソースが1階層深く配置され、キーボード接続時にアプリがクラッシュしていました。上流に [PR #5](https://github.com/FireBall1725/LayerLens/pull/5) として提出済みです。
- **送信のタイムアウトが一度も発火していなかった問題。** `VIAClient.send` は各コマンドを非構造化 `Task` で実行し、キャンセルを転送せずに待っていました。そのため `sendWithTimeout` はそれを止められず、オペコードを無視するファームウェアに対して呼び出し元が永久に待ち続けていました。しかもこれは例外的な状況ではありません。接続のたびに送られる、通知モジュール検出用の `0xF1` 要求がまさにそれです。
- **Vial レイアウトのキャッシュが書かれるだけで読まれていなかった問題。** 接続のたびに定義を32バイトずつ取得し直していました。現在はファームウェアの keyboard UID で検証し、定義が変わったときだけ取得し直します。

## 検証の範囲

レイヤー推論と Vial アンロックの実装は、**Cornix** 1台（Vial、`E118:0001`、RMK ファームウェア、プロトコル v9、nRF52840 の無線分割キーボード）だけで開発・検証しました。それ以外は試していません。

実際上の意味は次の通りです。

- アンロックの組み合わせは決め打ちではなくファームウェアから読み取っており、パーサーは1キー・2キー・4キー、組み合わせなし、row 0 / column 0 を含む場合についてテストで固めてあります。ただし実機で確認できたのは2キーの場合だけです。
- そのキーボードでの往復レイテンシは、無線の状態により 30ms〜470ms でした。これがオーバーレイの追従速度を決めます。
- 可能な範囲はすべて `swift test` で覆っていますが、ハードウェアに接する部分の信頼性は、キーボード1台ぶんでしかありません。

## 機能

- レイヤー変更時に光る、HUD 風の半透明オーバーレイ
- 複数キーボード対応（デバイスごとの自動接続）
- VIA Raw HID プロトコル対応：キーマップビューア、カスタムラベル、ライティング制御（現行・レガシー両対応）
- [VIA keyboards リポジトリ](https://github.com/the-via/keyboards)から VID:PID でレイアウトを自動解決
- キーボードごとの Configure ウィンドウ（Keymap / Lighting / Connection タブ）
- プログラマ好みのテーマを内蔵 — Dracula、Tokyo Night、Solarized、Nord、Monokai、Gruvbox、One Dark。色の役割（通常キー、修飾キー、レイヤーキー、特殊キー、ラベル）ごとに個別編集できます
- オーバーレイのラベルにカスタムフォント・サイズを指定可能
- 設定画面からオーバーレイの配置・テーマ・フォントをライブプレビュー

![キーマップビューアとカスタムラベルを表示している、キーボードごとの Configure ウィンドウ](docs/assets/screenshots/keyboard-configuration.png)

## 動作要件

**Mac 側**
- Apple Silicon または Intel
- macOS 15 Sequoia 以降
- ディスク容量 約 14 MB

**キーボード側**
- QMK または Vial ファームウェア
- ライブなレイヤーイベントには、同梱の [`firmware/layerlens_notify`](./firmware/layerlens_notify) モジュールをファームウェアに組み込む必要があります。組み込まなくても静的なキーマップ閲覧は可能です。**あるいは、このフォークが追加したマトリクス推論を使う方法もあります**（[このフォークでの変更点](#このフォークでの変更点)を参照）
- Raw HID が露出している USB または無線接続

**開発する場合**
- Xcode 26 以降（同梱の Swift ツールチェーンのため）

## ビルド（開発用）

```sh
swift build           # デバッグビルド
swift test            # コアライブラリのテスト
swift run LayerLens   # ターミナルから起動
```

## 配布用の `.app` / `.dmg` を作る

```sh
Tools/build_app.sh 0.1.0           # dist/LayerLens.app を生成
codesign --deep --force --sign -   dist/LayerLens.app   # ad-hoc 署名（または Developer ID）
Tools/build_dmg.sh 0.1.0           # dist/LayerLens-0.1.0.dmg を生成
```

dmg には `LayerLens.app` と `/Applications` へのシンボリックリンクが入るので、開いたときに標準的なドラッグ＆ドロップでインストールできます。

## CI / リリース

[`.github/workflows/`](./.github/workflows) に3つの GitHub Actions ワークフローがあります。

- **`ci.yml`**: push と PR で `swift build` + `swift test`
- **`lint.yml`**: `Sources/` と `Tests/` に対する `swift format lint --strict`
- **`release.yml`**: `v*` タグの push でビルド・署名・公証を行い、dmg を GitHub Release に添付

release ワークフローが実際の署名と公証を行うには、以下のリポジトリシークレットが必要です。無い場合は ad-hoc 署名にフォールバックします（個人利用なら動作しますが、他の Mac では Gatekeeper に止められます）。

| シークレット | 取得元 |
| --- | --- |
| `MACOS_CERT_BASE64` | "Developer ID Application" 証明書を `.p12` で書き出し、`base64 -i cert.p12` したもの |
| `MACOS_CERT_PASSWORD` | `.p12` 書き出し時に設定したパスワード |
| `KEYCHAIN_PASSWORD` | 任意の文字列。CI の一時キーチェーンを保護します |
| `ASC_KEY_ID` | App Store Connect API キーの ID |
| `ASC_ISSUER_ID` | App Store Connect の issuer UUID |
| `ASC_PRIVATE_KEY` | App Store Connect の `.p8` 秘密鍵の中身 |

ローカルからリリースを切る場合：

```sh
git tag v0.1.0
git push origin v0.1.0
```

### コミットメッセージの書き方

リリースノートは git 履歴から `git-cliff` が生成します（[`cliff.toml`](./cliff.toml) 参照）。[Conventional Commits](https://www.conventionalcommits.org/) のプレフィックスでコミットを分類します。

| プレフィックス | セクション |
| --- | --- |
| `feat:` | Features |
| `fix:` | Bug Fixes |
| `perf:` | Performance |
| `refactor:` | Refactor |
| `docs:` | Documentation |
| `test:` | Tests |
| `build:` / `ci:` / `chore:` | Build / CI / Chore |

規約に沿わないコミットも "Other" に載るだけで、消えるわけではありません。`appcast:` と `Bump to v...` のコミットは完全に除外されます（リリースボットのノイズのため）。

## プライバシー

匿名の利用統計は**デフォルトでオフ**です。オンボーディングまたは設定 → Privacy から有効にできます。何が送られ、何が送られないか、なぜそうなのかというデータモデルの全体は [PRIVACY.md](./PRIVACY.md) にあります。

## ライセンス

GPL-3.0-only。[LICENSE](./LICENSE) を参照してください。

これは LayerLens を改変したバージョンです。変更点は[このフォークでの変更点](#このフォークでの変更点)に列挙してあり、このリポジトリの git 履歴にも残っています。ライセンスと元の著作権表示は変更していません。

## クレジット

LayerLens は Stephan Rumswinkel 氏による [KeyPeek](https://github.com/srwi/keypeek) の派生物であり、KeyPeek も同じく GPL-3.0-only です。KeyPeek 自体も [VIA プロジェクト](https://github.com/the-via/app)から一部を派生しています。

このフォークは FireBall1725 (Adaléa) 氏による [LayerLens](https://github.com/FireBall1725/LayerLens) の派生物です。上流のプロジェクトが本家であり、上記の変更点に含まれる不具合はすべてこのフォークの責任であって、上流の責任ではありません。
