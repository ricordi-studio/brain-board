# brain-board

メモ帳、アイデアスケッチ用の iPad アプリ。
フリーボード風のキャンバスに、閲覧モードと長方形の拡大窓を加えたもの。

## 構成

- `Sources/ContentView.swift` アプリ本体（Swift Playground にそのまま貼っても動く1ファイル）
- `Sources/BrainBoardApp.swift` 起動用
- `Sources/ja.lproj/` 日本語対応の宣言（長押しメニューやペンのパレットを日本語にする）
- `project.yml` XcodeGen の設定（Xcode プロジェクトはビルド時に自動生成）
- `.github/workflows/build.yml` 送信のたびにコンパイル確認

## 注意

Swift Playground のプレビューは、自作クラスを継承してメソッドを上書きする書き方でエラーになる。
自作クラス同士の継承は使わない。

## 自動テスト

- `Tests/` には、ZIP とパワーポイント形式を作る部分だけを取り出して動かすテストがある
- `Sources/ContentView.swift` の `BEGIN-ARCHIVE`〜`END-ARCHIVE` の区間は Foundation だけで動くように保つ
