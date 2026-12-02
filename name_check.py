"""
研究者の名寄せ結果を確認するスクリプト（OpenAlex × Python）— name_check.R の Python 版

- 候補プロフィールから期間内の論文を取得し、論文に印刷された著者名（raw_author_name）で
  「本人」「別人（除外）」「要確認」を判定
- 著者一覧が途中で切れた論文は1件ずつ取り直して再判定
- 論文IDで重複を除いて集計し、CSV に保存

使い方:
  pip3 install requests pandas
  export OPENALEX_API_KEY="あなたのAPIキー"    # キーはコードに書かない
  python3 name_check.py
"""

import os
import re
import sys
import time

import pandas as pd
import requests

FROM, TO = "2024-01-01", "2026-12-31"
OUT = "output"  # 例: "/Volumes/HDD2/openalex_analysis"
API = "https://api.openalex.org"
API_KEY = os.environ.get("OPENALEX_API_KEY", "")

# 名寄せの候補（プロフィールID）と、論文上の名前のパターン
RESEARCHERS = {
    "Eguchi": {"ids": ["A5073472318", "A5103169151", "A5126971294", "A5160652577",
                       "A5146829690", "A5137221540", "A5037889237"],
               "name": r"Eguchi|江口"},
    "Ikebe":  {"ids": ["A5030387640"],
               "name": r"Ikebe|池邉|池邊|池辺"},
    "Nakano": {"ids": ["A5033485690", "A5085320533", "A5131482474",
                       "A5145539073", "A5041082056"],
               "name": r"Nakano|中野"},
}


def get(url, params=None):
    params = dict(params or {}, api_key=API_KEY)
    for _ in range(5):
        r = requests.get(url, params=params, timeout=60)
        if r.status_code == 429:
            time.sleep(10)
            continue
        r.raise_for_status()
        return r.json()
    r.raise_for_status()


def fetch_works(ids):
    """候補プロフィールの期間内の論文を全件取得（cursor ページング）"""
    params = {"filter": f"author.id:{'|'.join(ids)},"
                        f"from_publication_date:{FROM},to_publication_date:{TO}",
              "per_page": 200, "cursor": "*",
              "select": "id,publication_year,authorships"}
    works = []
    while True:
        data = get(f"{API}/works", params)
        works += data["results"]
        nxt = data["meta"].get("next_cursor")
        if not nxt or not data["results"]:
            return works
        params["cursor"] = nxt


def short(x):
    return (x or "").rsplit("/", 1)[-1]


def judge(work, ids, pattern):
    """1本の論文について、候補プロフィールに紐付いた著者の判定行を返す"""
    hits = [a for a in work.get("authorships", [])
            if short((a.get("author") or {}).get("id")) in ids]
    if not hits:
        return [{"profile_id": None, "printed_name": None,
                 "status": "要確認（著者一覧が途中で切れている）"}]
    rows = []
    for a in hits:
        nm = a.get("raw_author_name")
        ok = bool(nm) and re.search(pattern, nm, re.IGNORECASE)
        rows.append({"profile_id": short(a["author"]["id"]), "printed_name": nm,
                     "status": "本人" if ok else "別人（除外）"})
    return rows


def main():
    if not API_KEY:
        sys.exit('APIキーが未設定です。export OPENALEX_API_KEY="..." を実行してください。')
    os.makedirs(OUT, exist_ok=True)

    rows = []
    for who, r in RESEARCHERS.items():
        print("取得中:", who)
        for w in fetch_works(r["ids"]):
            res = judge(w, r["ids"], r["name"])
            if res[0]["status"].startswith("要確認"):
                # 1件ずつ取り直すと著者一覧が最後まで返る
                full = get(f"{API}/works/{short(w['id'])}")
                res = judge(full, r["ids"], r["name"])
            for x in res:
                rows.append({"researcher": who, "work_id": w["id"],
                             "year": w["publication_year"], **x})
    detail = pd.DataFrame(rows)

    # プロフィールの表示名・ORCID
    all_ids = [i for r in RESEARCHERS.values() for i in r["ids"]]
    meta = pd.DataFrame([
        {"profile_id": short(a["id"]), "display_name": a["display_name"],
         "orcid": short(a.get("orcid")), "全期間の論文数": a["works_count"]}
        for a in get(f"{API}/authors", {"filter": "id:" + "|".join(all_ids),
                                        "per_page": 100})["results"]])

    def uniq(df, status):
        return df.loc[df["status"] == status, "work_id"].nunique()

    # 表1：プロフィールごと
    t1 = []
    for (who, pid), g in detail.dropna(subset=["profile_id"]).groupby(["researcher", "profile_id"]):
        ex = g.loc[g["status"] == "別人（除外）", "printed_name"].value_counts().head(5)
        t1.append({"researcher": who, "profile_id": pid,
                   "期間内の論文": g["work_id"].nunique(),
                   "本人": uniq(g, "本人"), "別人除外": uniq(g, "別人（除外）"),
                   "除外した論文上の名前": "; ".join(ex.index)})
    t1 = pd.DataFrame(t1).merge(meta, on="profile_id", how="left")

    # 表2：研究者ごと
    t2 = pd.DataFrame([{"researcher": who,
                        "候補プロフィール数": g["profile_id"].nunique(),
                        "確認済みの論文": uniq(g, "本人"),
                        "別人として除外": uniq(g, "別人（除外）"),
                        "要確認": g.loc[g["status"].str.startswith("要確認"), "work_id"].nunique()}
                       for who, g in detail.groupby("researcher")])

    # 表3：確認済み論文数の推移
    t3 = (detail[detail["status"] == "本人"].drop_duplicates(["researcher", "work_id"])
          .pivot_table(index="researcher", columns="year", values="work_id",
                       aggfunc="count", fill_value=0))

    pd.set_option("display.width", 200, "display.max_columns", None)
    print("\n===== 表1：プロフィールごとの名寄せ結果 =====\n", t1.to_string(index=False))
    print("\n===== 表2：研究者ごとのまとめ =====\n", t2.to_string(index=False))
    print("\n===== 表3：確認済み論文数の推移 =====\n", t3.to_string())

    for name, df, idx in [("name_check_profiles.csv", t1, False), ("name_check_summary.csv", t2, False),
                          ("name_check_by_year.csv", t3, True), ("name_check_detail.csv", detail, False)]:
        df.to_csv(os.path.join(OUT, name), index=idx, encoding="utf-8-sig")
    print("\n結果を保存しました:", OUT)


if __name__ == "__main__":
    main()
