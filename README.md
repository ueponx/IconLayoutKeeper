# IconLayoutKeeper

Windowsのデスクトップのアイコン位置を保存して、あとから元の位置に戻すPowerShellスクリプトです。
インストール不要で、Windowsに最初から入っているWindows PowerShell 5.1だけで動きます。

外部モニターを外したときなどに崩れたアイコンの並びを、保存しておいた配置に一発で戻せます。

## ファイル

| ファイル | 役割 |
|---|---|
| `IconLayoutKeeper.ps1` | 画面から保存と復元を操作できる版。配置に名前を付けて複数保存できる |
| `SaveIconLayout.ps1` | 今のアイコン位置を`icons.json`に保存する |
| `RestoreIconLayout.ps1` | `icons.json`を読み込んで、保存した位置にアイコンを戻す |

どのスクリプトも単体で動きます。使いたいものだけをダウンロードしてもかまいません。

## 動作環境

* Windows 10 / Windows 11（64bit）
* Windows PowerShell 5.1（64bit版）

Windows 11 Enterprise 25H2で動作を確認しています。

## 使い方

スクリプトを置いたフォルダーでPowerShellを開き、最初にそのウィンドウだけ実行ポリシーを緩めます。ウィンドウを閉じれば元に戻ります。

```powershell
# 以下のコマンドを実行して、スクリプトを実行できるようにします（必須）
Set-ExecutionPolicy -Scope Process Bypass
```

### 保存と復元を分けて使う

```powershell
# 今の配置を保存する
.\SaveIconLayout.ps1

# 保存した配置に戻す
.\RestoreIconLayout.ps1

# 保存先を指定する
.\SaveIconLayout.ps1 -Path D:\work.json
.\RestoreIconLayout.ps1 -Path D:\work.json
```

### 画面から使う

```powershell
.\IconLayoutKeeper.ps1
```

名前を付けて【今の配置を保存】ボタンで保存し、一覧から選んで【選んだ配置に戻す】ボタンで復元します。保存した配置は`layouts`フォルダーに残ります。

コマンドで操作することもできます。

```powershell
.\IconLayoutKeeper.ps1 -Mode Save -Name monitor
.\IconLayoutKeeper.ps1 -Mode Restore -Name monitor
.\IconLayoutKeeper.ps1 -Mode List
```

## 注意点

* デスクトップの右クリックメニューで【表示】の【アイコンの自動整列】がオンだと、位置は戻りません
* 保存したときと解像度やモニター構成が違うと、位置がずれることがあります。マルチディスプレイの状態も保存したときと同じにしてください
* アイコンは名前で照合します。保存後に名前を変えたアイコンは戻りません
* エクスプローラーの内部構造に依存した非公式な方法です。Windowsの更新で動かなくなる可能性があります
* エクスプローラーのメモリを読み書きするため、セキュリティ製品に検知される可能性があります。職場で使う場合は、事前に情報システム部門へ確認してください
* 保存したJSONファイルには、デスクトップにあるファイル名が含まれます。人に渡すときは中身に注意してください

## 仕組み

処理の中身は、次のブログ記事で解説しています。

* [デスクトップのアイコン位置を保存して元に戻すツールをPowerShellで作ってみた](https://uepon.hatenadiary.com/entry/XXXX/XX/XX/XXXXXX)
