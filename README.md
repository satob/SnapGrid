# SnapGrid

Windows 標準の PowerShell だけで動く、画面を **グリッド（既定 3×3）** に分割し、選んだウィンドウを指定区画に **ピタッと配置** する対話型ツールです。PowerToys や外部ツールは一切不要です。

## ✨ 特徴

- **依存ゼロ**：Windows 標準の PowerShell 5.1+ だけで動作（.NET の P/Invoke で Win32 API を直接呼び出し）
- **縦横の分割数を指定可能**：`-Columns` / `-Rows` で 3×3 以外のグリッド（例：横 4 × 縦 2）に分割できる
- **直感的な操作**：矢印キーで「配置先の区画」→「対象ウィンドウ」を順に選択
- **安全**：選択したウィンドウ以外のサイズ・位置は一切変更しません
- **マルチモニター対応**：`-MonitorIndex` で対象画面を指定可能
- **高 DPI 対応**：Per-Monitor DPI Aware v2 で物理ピクセル座標で正確に配置
- **確認用オプション**：`-ListWindows` で対象ウィンドウ一覧、`-Preview` でグリッドの文字プレビューを表示

## 🚀 クイックスタート

```powershell
# 基本的な使い方（プライマリモニターの作業領域を 3×3 に分割）
powershell -ExecutionPolicy Bypass -File .\SnapGrid.ps1

# 横 4 分割 × 縦 2 分割
powershell -ExecutionPolicy Bypass -File .\SnapGrid.ps1 -Columns 4 -Rows 2

# セカンダリモニター（インデックス 1）を画面全体で分割
powershell -ExecutionPolicy Bypass -File .\SnapGrid.ps1 -MonitorIndex 1 -WholeScreen

# 最小化済みウィンドウも選択肢に含める
powershell -ExecutionPolicy Bypass -File .\SnapGrid.ps1 -IncludeMinimized
```

## 📋 パラメータ

| パラメータ | 説明 |
|-----------|------|
| `-Columns` | 横方向の分割数（1〜20）。省略時は 3 |
| `-Rows` | 縦方向の分割数（1〜20）。省略時は 3 |
| `-MonitorIndex` | 使用するモニター番号（0 始まり）。省略時はプライマリモニター |
| `-WholeScreen` | タスクバーを含む画面全体を分割対象にする（既定は作業領域のみ） |
| `-IncludeMinimized` | 最小化中のウィンドウも選択肢に含める |
| `-ListWindows` | 対象になり得るウィンドウを一覧表示して終了（確認用） |
| `-Preview` | グリッドの文字プレビューを表示して終了（確認用） |

## 🎮 操作方法

### 区画選択フェーズ
```
┌─────────┬─────────┬─────────┐
│    1    │    2    │    3    │
├─────────┼─────────┼─────────┤
│    4    │    5    │    6    │  ← 矢印キーで移動、Enter で決定
├─────────┼─────────┼─────────┤
│    7    │    8    │    9    │
└─────────┴─────────┴─────────┘
```
- **矢印キー**：区画を移動
- **Space**：拡張選択モードへ（隣り合う区画をまたいだ矩形を指定可能）
  - 矢印キーで範囲を指定し、**Space / Enter** で決定
  - **Esc** で単一区画選択へ戻る
- **Enter**：決定してウィンドウ選択へ
- **Esc / Ctrl+C**：中止

> 分割数が多い場合（例: `-Columns 5 -Rows 6`）は、コンソールに収まるよう 1 セルの表示が自動的に縮小されます。収まりきらない場合は警告を表示して終了します。

### ウィンドウ選択フェーズ
```
  区画 5 にはめ込むウィンドウを選んでください

   1. メモ帳 - 無題 (notepad)
>  2. Google Chrome - GitHub (chrome)
   3. Visual Studio Code (Code)
   4. エクスプローラー (explorer)
```
- **↑/↓ / PgUp/PgDn / Home/End**：移動
- **Enter**：決定して配置実行
- **Esc**：区画選択へ戻る

## 🖥️ 実行例

```powershell
# ウィンドウ一覧を確認
powershell -ExecutionPolicy Bypass -File .\SnapGrid.ps1 -ListWindows

# グリッドプレビューを確認（分割数を指定した例）
powershell -ExecutionPolicy Bypass -File .\SnapGrid.ps1 -Preview
powershell -ExecutionPolicy Bypass -File .\SnapGrid.ps1 -Preview -Columns 4 -Rows 2

# 実行（対話型）
powershell -ExecutionPolicy Bypass -File .\SnapGrid.ps1
```

実行後の出力例：
```
配置しました。
  ウィンドウ  : メモ帳 - 無題
  区画        : 5  (行 2, 列 2)
  位置/サイズ : X=640  Y=360  W=640  H=360
  配置前      : (100,100) 800x600
  配置後      : (640,360) 640x360
```

## ⚙️ 動作要件

- Windows 10 / 11
- PowerShell 5.1 以上（Windows 標準搭載）
- 管理者権限は **不要**

## 📝 ライセンス

Apache License 2.0 — 詳細は [LICENSE](LICENSE) を参照してください。

## 🤝 コントリビューション

Issue や Pull Request を歓迎します！バグ報告、機能提案、コード改善などお気軽にどうぞ。