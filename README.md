# Author_name_check

OpenAlex の著者プロフィールを鵜呑みにせず、**論文1本ずつ「論文に印刷された著者名」で本人かどうかを確かめる**名寄せチェック用の R スクリプトです（openalexR 使用）。

## なぜ必要か
OpenAlex の著者プロフィールはアルゴリズムで自動的に作られるため、次のような誤りが起こります。

- **分裂**：1人の論文が複数のプロフィールに分かれる（漢字名のプロフィールが別になる等）
- **混入**：同じ論文の共著者の論文が紛れ込む
- **IDの誤紐付け**：無関係な人の ORCID がプロフィールに付く

本来は研究者本人が openalex.org でプロフィールをクレームして直すものですが、このスクリプトは **OpenAlex のデータ自体は直さずに、分析に使うデータの中で正しく名寄せ**します。

## 処理の流れ
1. 候補のプロフィール（複数可）から、指定期間の論文をまとめて取得
2. 各論文で、そのプロフィールに紐付いた著者が実際にどう書かれていたか（`raw_author_name`）を確認し、姓が一致すれば「本人」、しなければ「別人（除外）」と判定
3. 著者一覧が途中で切れて判定できない論文は「要確認」とし、1件ずつ取り直して再判定
4. 論文IDで重複を除いて集計し、CSV に保存

## 必要なもの
- R（4.x）と RStudio
- パッケージ：`openalexR`, `dplyr`, `tidyr`
- OpenAlex の API キー（無料。https://openalex.org/settings/api ）

```r
install.packages(c("openalexR", "dplyr", "tidyr"))
# ~/.Rprofile に次の1行を書いておく
options(openalexR.apikey = "YOUR_API_KEY")
```

## 使い方
1. `name_check.R` 冒頭の `researchers` に、研究者ごとの候補プロフィールID（`A` で始まる番号）と、論文上の名前のパターン（例：`"Eguchi|江口"`）を書く
2. 期間（`FROM`, `TO`）と保存先（`OUT`）を必要に応じて変更（R版の既定は `/Volumes/HDD2/openalex_analysis`、Python版は実行した場所の `output`）
3. RStudio で開き、全体を選択して実行（command / Ctrl + Enter）

候補プロフィールは次のように探せます。

```r
library(openalexR)
oa_fetch(entity = "authors", search = "Hidetoshi Eguchi",
         last_known_institutions.id = "I98285908")   # I98285908 = 大阪大学
```

## Python版（name_check.py）
同じ処理を Python でも実行できます。APIキーはコードに書かず、環境変数で渡します。

```bash
pip3 install requests pandas
export OPENALEX_API_KEY="YOUR_API_KEY"
python3 name_check.py
```

## 出力
| ファイル | 内容 |
|---|---|
| `name_check_profiles.csv` | 表1：プロフィールごとの判定結果（本人／除外の件数、除外した論文上の名前） |
| `name_check_summary.csv` | 表2：研究者ごとのまとめ（確認済み・除外・要確認の件数） |
| `name_check_by_year.csv` | 表3：確認済み論文数の年次推移 |
| `name_check_detail.csv` | 論文1本ごとの判定結果 |

## 動作確認（2024〜2026年、3名）
R版・Python版で同じ結果になることを確認しています。

| 研究者 | 候補プロフィール | 確認済みの論文 | メインのプロフィールのみ |
|---|---|---|---|
| A（医学） | 7 | 315 | 264（約16％を見落とす） |
| B（歯学） | 1 | 70 | 70 |
| C（工学） | 5 | 137 | 108（約21％を見落とす） |

メインのプロフィール1つだけで数えると、論文の2割近くを見落とす場合があります。

## 注意点
- 判定は「論文上の名前に姓が含まれるか」で行うため、同じ論文に**同姓の別人**がいる場合は見抜けません。最終確認は人の目で行ってください。
- 研究者個人の順位付けには使わないでください（DORA 宣言・ライデン声明の考え方）。
